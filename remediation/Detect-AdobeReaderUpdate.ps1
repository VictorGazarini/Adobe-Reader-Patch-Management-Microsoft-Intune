<#
.SYNOPSIS
    Intune Remediation - DETECTION - Adobe Acrobat Reader is up to date and the updater (ARM) is healthy.
.DESCRIPTION
    Exit 0 = compliant | Exit 1 = non-compliant (triggers remediation)
    1) Compares the installed version with the latest version published by Adobe (rdc.adobe.io API),
       with a grace period that gives ARM and the Intune deployment rings time to update the device.
    2) If the API is unreachable, falls back to an offline check: age of the binary.
    3) Validates the update mechanism (scheduled task + ARM service + bUpdater policy).
    Run as SYSTEM, 64-bit PowerShell.
#>

# Days until a device is considered NON-COMPLIANT after a new version is released.
# Aligned with the packaging rings: RingDelayDays (7) + DeadlineDays (2) + 1 day of margin.
# Before that, ARM updates the device and, from day 7 on, the Intune Win32 patch package does.
$GraceDays  = 10
$MaxAgeDays = 45   # offline fallback: days without an update
$ApiUrl     = "https://rdc.adobe.io/reader/products?lang=mui&site=enterprise&os=Windows%2011&api_key=dc-get-adobereader-cdn"
$StateKey   = "HKLM:\SOFTWARE\IntuneRemediations\AdobeReaderUpdate"
$PolicyKey  = "HKLM:\SOFTWARE\Policies\Adobe\Acrobat Reader\DC\FeatureLockDown"

$issues = @()
$info   = @()

# --- Locate the executable (unified 64-bit Reader / 32-bit Reader) ---
$exe = @(
    "$env:ProgramFiles\Adobe\Acrobat DC\Acrobat\Acrobat.exe",
    "${env:ProgramFiles(x86)}\Adobe\Acrobat Reader DC\Reader\AcroRd32.exe"
) | Where-Object { Test-Path $_ } | Select-Object -First 1

if (-not $exe) { Write-Output "Reader not installed - skipped"; exit 0 }

$item = Get-Item $exe
try {
    $installed = [version]($item.VersionInfo.ProductVersion -replace '[^\d\.]', '')
} catch {
    Write-Output "Unable to read the version of $exe"; exit 1
}

# --- 1) Latest version from Adobe ---
$latest = $null
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $resp   = Invoke-RestMethod -Uri $ApiUrl -TimeoutSec 15 -UseBasicParsing -ErrorAction Stop
    $latest = [version]$resp.products.reader[0].version
} catch { $latest = $null }

if ($latest) {
    if ($installed -lt $latest) {
        # Record since when the device has been outdated for THIS target version
        if (-not (Test-Path $StateKey)) { New-Item -Path $StateKey -Force | Out-Null }
        $state = Get-ItemProperty -Path $StateKey -ErrorAction SilentlyContinue

        if ($state.TargetVersion -ne $latest.ToString() -or -not $state.OutdatedSince) {
            Set-ItemProperty -Path $StateKey -Name TargetVersion -Value $latest.ToString()
            Set-ItemProperty -Path $StateKey -Name OutdatedSince -Value (Get-Date).ToString('o')
            $since = Get-Date
        } else {
            $since = [datetime]::ParseExact($state.OutdatedSince, 'o',
                     [Globalization.CultureInfo]::InvariantCulture,
                     [Globalization.DateTimeStyles]::RoundtripKind)
        }

        $days = [int]((Get-Date) - $since).TotalDays
        if ($days -ge $GraceDays) {
            $issues += "Outdated for $days days: $installed < $latest"
        } else {
            $info += "Waiting for update ($days/$GraceDays days): $installed < $latest"
        }
    } else {
        # Up to date: clear the state
        if (Test-Path $StateKey) { Remove-Item -Path $StateKey -Force -ErrorAction SilentlyContinue }
    }
} else {
    $age = [int]((Get-Date) - $item.LastWriteTime).TotalDays
    if ($age -gt $MaxAgeDays) { $issues += "No update for $age days (API unavailable)" }
    else { $info += "API unavailable, binary is $age days old" }
}

# --- 2) Update mechanism health ---
$task = Get-ScheduledTask -TaskName "Adobe Acrobat Update Task" -ErrorAction SilentlyContinue
if (-not $task)                     { $issues += "Update task missing" }
elseif ($task.State -eq 'Disabled') { $issues += "Update task disabled" }

$svc = Get-Service -Name AdobeARMservice -ErrorAction SilentlyContinue
if (-not $svc)                         { $issues += "ARM service missing" }
elseif ($svc.StartType -eq 'Disabled') { $issues += "ARM service disabled" }
elseif ($svc.Status -ne 'Running')     { $issues += "ARM service stopped" }

# --- 3) bUpdater policy (ADMX profile) ---
$bUpdater = (Get-ItemProperty -Path $PolicyKey -Name bUpdater -ErrorAction SilentlyContinue).bUpdater
if ($null -eq $bUpdater)  { $info   += "bUpdater policy missing (ADMX profile not applied)" }
elseif ($bUpdater -eq 0)  { $issues += "bUpdater policy = 0 (updater blocked)" }

# --- Result ---
if ($issues.Count -gt 0) {
    Write-Output ("NON-COMPLIANT | Installed: $installed | " + (($issues + $info) -join " | "))
    exit 1
}

$ref = if ($info) { $info -join " | " } else { "Latest: $latest" }
Write-Output "OK | Installed: $installed | $ref"
exit 0
