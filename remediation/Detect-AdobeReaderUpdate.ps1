<#
.SYNOPSIS
    Intune Remediation - DETECTION - Adobe Acrobat Reader is up to date and the updater (ARM) is healthy.
.DESCRIPTION
    Exit 0 = compliant | Exit 1 = non-compliant (triggers remediation)
    1) Compares the installed version with the latest version published by Adobe (rdc.adobe.io API),
       with a grace period that gives ARM and the Intune deployment rings time to update the device.
       The grace period counts from the FIRST day the device was found outdated: a newer release
       does not restart it (otherwise a device whose updater is broken could stay "OK" forever
       when Adobe ships releases less than GraceDays apart).
    2) If the API is unreachable, falls back to an offline check: age of the binary.
    3) Validates the update mechanism: scheduled task, ARM service, ARM mode, bUpdater policy.

    Output: "<RESULT> | <CODES> | Installed: x | details"
      RESULT  OK or NON-COMPLIANT
      CODES   fixed codes, easy to count in the Remediation export:
              OUTDATED, OUTDATED_GRACE, NO_UPDATE_OFFLINE, API_UNAVAILABLE,
              TASK_MISSING, TASK_DISABLED, ARM_MISSING, ARM_DISABLED, ARM_STOPPED,
              ARM_MODE, POLICY_BLOCKED, POLICY_MISSING, VERSION_UNREADABLE
    Run as SYSTEM, 64-bit PowerShell. Compatible with Windows PowerShell 5.1.
#>

# Days until a device is considered NON-COMPLIANT after it is found outdated.
# Aligned with the packaging rings: RingDelayDays (7) + DeadlineDays (2) + 1 day of margin.
$GraceDays  = 10
$MaxAgeDays = 45   # offline fallback: days without an update
$ApiUrl     = "https://rdc.adobe.io/reader/products?lang=mui&site=enterprise&os=Windows%2011&api_key=dc-get-adobereader-cdn"
$StateKey   = "HKLM:\SOFTWARE\IntuneRemediations\AdobeReaderUpdate"
$PolicyKey  = "HKLM:\SOFTWARE\Policies\Adobe\Acrobat Reader\DC\FeatureLockDown"
# ARM update mode for Reader: 3 = download and install automatically (expected), 0 = manual.
# Main setting: iCheckReader in ...\Adobe ARM\1.0\ARM. Per-product Mode in ...\Legacy\Reader\{code}.
# Each one is checked only where it exists.
$ArmModeValues = @(
    @{ Key = "HKLM:\SOFTWARE\WOW6432Node\Adobe\Adobe ARM\1.0\ARM"; Name = "iCheckReader" },
    @{ Key = "HKLM:\SOFTWARE\Adobe\Adobe ARM\1.0\ARM";             Name = "iCheckReader" },
    @{ Key = "HKLM:\SOFTWARE\WOW6432Node\Adobe\Adobe ARM\Legacy\Reader\{AC76BA86-7AD7-1046-7B44-AC0F074E4100}"; Name = "Mode" },
    @{ Key = "HKLM:\SOFTWARE\Adobe\Adobe ARM\Legacy\Reader\{AC76BA86-7AD7-1046-7B44-AC0F074E4100}";             Name = "Mode" }
)

$codes  = [System.Collections.Generic.List[string]]::new()
$issues = [System.Collections.Generic.List[string]]::new()
$info   = [System.Collections.Generic.List[string]]::new()

function Add-Issue { param([string]$Code, [string]$Text) $codes.Add($Code); $issues.Add($Text) }
function Add-Info  { param([string]$Code, [string]$Text) if ($Code) { $codes.Add($Code) }; $info.Add($Text) }

# --- Locate the executable (unified 64-bit Reader / 32-bit Reader) ---
$exe = @(
    "$env:ProgramFiles\Adobe\Acrobat DC\Acrobat\Acrobat.exe",
    "${env:ProgramFiles(x86)}\Adobe\Acrobat Reader DC\Reader\AcroRd32.exe"
) | Where-Object { Test-Path $_ } | Select-Object -First 1

if (-not $exe) { Write-Output "OK | NOT_INSTALLED | Reader not installed - skipped"; exit 0 }

$item = Get-Item $exe
try {
    $installed = [version]($item.VersionInfo.ProductVersion -replace '[^\d\.]', '')
} catch {
    Write-Output "NON-COMPLIANT | VERSION_UNREADABLE | Unable to read the version of $exe"; exit 1
}

# --- 1) Latest version from Adobe ---
$latest = $null
$apiError = $null
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $resp   = Invoke-RestMethod -Uri $ApiUrl -TimeoutSec 15 -UseBasicParsing -ErrorAction Stop
    $latest = [version]$resp.products.reader[0].version
} catch {
    $latest = $null
    $apiError = $_.Exception.Message
}

if ($latest) {
    if ($installed -lt $latest) {
        if (-not (Test-Path $StateKey)) { New-Item -Path $StateKey -Force | Out-Null }
        $state = Get-ItemProperty -Path $StateKey -ErrorAction SilentlyContinue

        $since = $null
        # the clock restarts only when the device made progress (its installed version changed):
        # a device that updates but lags one release behind is not treated as broken
        if ($state.InstalledVersion -ne $installed.ToString()) {
            Set-ItemProperty -Path $StateKey -Name InstalledVersion -Value $installed.ToString()
        } elseif ($state.OutdatedSince) {
            try {
                $since = [datetime]::ParseExact($state.OutdatedSince, 'o',
                         [Globalization.CultureInfo]::InvariantCulture,
                         [Globalization.DateTimeStyles]::RoundtripKind)
            } catch { $since = $null }
        }
        if (-not $since) {
            # first time outdated: start the clock
            $since = Get-Date
            Set-ItemProperty -Path $StateKey -Name OutdatedSince -Value $since.ToString('o')
        }
        # the target is informational only: a newer release does NOT restart the clock
        Set-ItemProperty -Path $StateKey -Name TargetVersion -Value $latest.ToString()

        $days = [int]((Get-Date) - $since).TotalDays
        if ($days -ge $GraceDays) {
            Add-Issue "OUTDATED" "Outdated for $days days: $installed < $latest"
        } else {
            Add-Info "OUTDATED_GRACE" "Waiting for update ($days/$GraceDays days): $installed < $latest"
        }
    } else {
        # Up to date: clear the state
        if (Test-Path $StateKey) { Remove-Item -Path $StateKey -Force -ErrorAction SilentlyContinue }
    }
} else {
    # SYSTEM often does not use the user's proxy: count these to know how many devices
    # are judged by the offline fallback instead of the real version
    $age = [int]((Get-Date) - $item.LastWriteTime).TotalDays
    if ($age -gt $MaxAgeDays) { Add-Issue "NO_UPDATE_OFFLINE" "No update for $age days" }
    Add-Info "API_UNAVAILABLE" "API unavailable ($apiError), binary is $age days old"
}

# --- 2) Update mechanism health ---
$task = Get-ScheduledTask -TaskName "Adobe Acrobat Update Task" -ErrorAction SilentlyContinue
if (-not $task)                     { Add-Issue "TASK_MISSING"  "Update task missing" }
elseif ($task.State -eq 'Disabled') { Add-Issue "TASK_DISABLED" "Update task disabled" }

$svc = Get-Service -Name AdobeARMservice -ErrorAction SilentlyContinue
if (-not $svc)                         { Add-Issue "ARM_MISSING"  "ARM service missing" }
elseif ($svc.StartType -eq 'Disabled') { Add-Issue "ARM_DISABLED" "ARM service disabled" }
elseif ($svc.Status -ne 'Running')     { Add-Issue "ARM_STOPPED"  "ARM service stopped" }

# ARM mode: only checked where the value exists (written by the installer / customization)
foreach ($m in $ArmModeValues) {
    if (-not (Test-Path $m.Key)) { continue }
    $mode = (Get-ItemProperty -Path $m.Key -Name $m.Name -ErrorAction SilentlyContinue).($m.Name)
    if ($null -ne $mode -and $mode -ne 3) {
        Add-Issue "ARM_MODE" "$($m.Name) = $mode (expected 3 = automatic)"
    }
}

# --- 3) bUpdater policy (ADMX profile) ---
$bUpdater = (Get-ItemProperty -Path $PolicyKey -Name bUpdater -ErrorAction SilentlyContinue).bUpdater
if ($null -eq $bUpdater) { Add-Info  "POLICY_MISSING" "bUpdater policy missing (ADMX profile not applied)" }
elseif ($bUpdater -eq 0) { Add-Issue "POLICY_BLOCKED" "bUpdater policy = 0 (updater blocked)" }

# --- Result ---
$codeText = if ($codes.Count -gt 0) { ($codes | Select-Object -Unique) -join "," } else { "HEALTHY" }

if ($issues.Count -gt 0) {
    Write-Output ("NON-COMPLIANT | $codeText | Installed: $installed | " + ((@($issues) + @($info)) -join " | "))
    exit 1
}

$ref = if ($info.Count -gt 0) { $info -join " | " } else { "Latest: $latest" }
Write-Output "OK | $codeText | Installed: $installed | $ref"
exit 0
