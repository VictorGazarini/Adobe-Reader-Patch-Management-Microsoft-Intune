#Requires -Modules IntuneWin32App
<#
.SYNOPSIS
    Downloads the latest Adobe Acrobat Reader DC MSP, creates the Win32 app in Intune
    and configures supersedence over the previous version.
.DESCRIPTION
    - Version: highest between the Reader Download Center API (rdc.adobe.io) and the
      release notes page (only when its MSP is already on Adobe's server), or -Version
    - Idempotent: if the version already exists in Intune, nothing happens
    - Creates the app with install command, detection rule and requirements
    - Supersedence (Update) over the previous package, keeping the chain short
    - Ring deployment:
        Ring 0 (pilot) : Required, available immediately
        Ring 1 (fleet) : Required for the fleet group (-FleetGroupId),
                         available after -RingDelayDays (window for ARM to update on its own).
                         Use a group of your own scope: in a tenant shared with other
                         countries or business units, "All Devices" would reach them too.
    - Moves the deployments: when the fleet ring is created, every previous package of
      the same series loses its assignments and any extra group it had (besides the
      pilot and fleet groups) is moved to the new package, on the fleet schedule.
      Pilot-only runs leave the previous package deployed to the fleet.
    - Cleanup of old packages is optional
.EXAMPLE
    # Create the package only (no assignments)
    .\New-AdobeReaderIntunePackage.ps1
.EXAMPLE
    # Create and deploy in rings: pilot immediately, fleet group after 7 days
    .\New-AdobeReaderIntunePackage.ps1 -PilotGroupId "<pilot-id>" -FleetGroupId "<fleet-id>"
.EXAMPLE
    # 64-bit MUI Reader
    .\New-AdobeReaderIntunePackage.ps1 -Arch x64 -Language MUI
#>
param(
    # Fleet default: 32-bit, single-language Reader (e.g. pt-BR)
    [ValidateSet('x64','x86')]
    [string]$Arch       = 'x86',
    # MUI = multilingual installation | Single = single language. Single exists only for x86.
    [ValidateSet('MUI','Single')]
    [string]$Language   = 'Single',
    # Default "organizations": the tenant comes from the account used to sign in.
    [string]$TenantId   = "organizations",
    # Default: "Microsoft Graph Command Line Tools", the same app used by Connect-MgGraph.
    # Signs in with your own account, no app registration required.
    [string]$ClientId   = "14d82eec-204b-4c2f-b7e8-296a70dab67e",
    [string]$WorkDir    = "C:\Temp\AdobeReaderPkg",
    # Version. "" = automatic. Example: -Version 26.003.22182 (the MSP must exist on Adobe's server)
    [string]$Version       = "",
    # Auto = highest between API and release notes | Api = API only | ReleaseNotes = release notes only
    [ValidateSet('Auto','Api','ReleaseNotes')]
    [string]$VersionSource = 'Auto',
    # Rings. Without -PilotGroupId the package is created without any assignment.
    [string]$PilotGroupId   = "",    # ObjectId of the pilot group (ring 0)
    # ObjectId of the fleet group (ring 1). "" = no fleet ring.
    # "AllDevices" = tenant-wide All Devices (only for tenants managed by a single team).
    [string]$FleetGroupId   = "",
    [int]$RingDelayDays     = 7,     # days until the fleet receives it (ARM window). Keep aligned with the detection grace period.
    [int]$DeadlineDays      = 2,     # extra days, after availability, until the installation deadline
    [Alias('NoAllDevices')]
    [switch]$NoFleet,                # assign to the pilot only (no fleet ring)
    [switch]$CleanupOld              # optional: delete old packages, keep the latest 2
)

$ErrorActionPreference = 'Stop'
# The progress bar makes Invoke-WebRequest/RestMethod MUCH slower on Windows PowerShell 5.1.
$ProgressPreference = 'SilentlyContinue'
$timer = [Diagnostics.Stopwatch]::StartNew()
function Write-Step($msg) { Write-Host ("[{0:mm\:ss}] {1}" -f $timer.Elapsed, $msg) }
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$namePrefix = "Adobe Acrobat Reader Update"
$nameSuffix = "($Arch $Language)"

if ($Arch -eq 'x64' -and $Language -eq 'Single') {
    throw "64-bit Reader is only distributed as MUI. Use -Language MUI or -Arch x86."
}
$mspSuffix = if ($Language -eq 'MUI') { "_MUI" } else { "" }

# The IntuneWin32App module parses dates in en-US format (Test-AccessToken).
# On non-English Windows this fails with "Parse with 3 arguments". Force en-US while running.
$originalCulture   = [Threading.Thread]::CurrentThread.CurrentCulture
$originalUICulture = [Threading.Thread]::CurrentThread.CurrentUICulture
$enUS = [Globalization.CultureInfo]::GetCultureInfo("en-US")
[Threading.Thread]::CurrentThread.CurrentCulture   = $enUS
[Threading.Thread]::CurrentThread.CurrentUICulture = $enUS

try {

# --- 1) Version to package (API x release notes, or -Version) ---
. (Join-Path (Split-Path $PSScriptRoot -Parent) "common\AdobeReaderVersion.ps1")
$resolved = Resolve-AdobeReaderVersion -Arch $Arch -Language $Language -Source $VersionSource -Override $Version
Write-Host "Adobe Reader versions:" -ForegroundColor Cyan
Show-AdobeVersionTable -Resolved $resolved -ShowUrl
if (-not $resolved.Text) { throw "No usable Adobe version (API and release notes failed). Use -Version." }
if ($resolved.OverrideText -and -not $resolved.OverrideMsp) { throw "The MSP for version $Version does not exist on Adobe's server: $($resolved.Msp.Url)" }
$latest = $resolved.Text                                                               # e.g. 26.003.22182
$verNum = $latest -replace '\.', ''                                                    # e.g. 2600322182
$detVer = ([version]$latest).ToString()                                                # e.g. 26.3.22182
Write-Step "Version to package: $latest"

# --- 2) Connect to Intune and check whether it already exists ---
Connect-MSIntuneGraph -TenantID $TenantId -ClientID $ClientId -Interactive
$displayName = "$namePrefix $latest $nameSuffix"
Write-Step "Connected to Intune"

# A single query: checks for duplicates and finds previous versions
$existingApps = @(Get-IntuneWin32App -DisplayName $namePrefix -WarningAction SilentlyContinue |
    Where-Object { $_.displayName -like "$namePrefix * $nameSuffix" })

if ($existingApps | Where-Object { $_.displayName -eq $displayName }) {
    Write-Step "Already exists in Intune: $displayName - nothing to do."
    return
}

# Previous packages (same name pattern, architecture and language), newest first
$previousApps = @($existingApps | Where-Object { $_.displayVersion } |
    Sort-Object { [version]$_.displayVersion } -Descending)

# --- 3) Download the MSP ---
if ($Arch -eq 'x64') {
    $mspName = "AcroRdrDCx64Upd$verNum`_MUI.msp"
    $mspUrl  = "https://ardownload2.adobe.com/pub/adobe/acrobat/win/AcrobatDC/$verNum/$mspName"
    $exeDir  = "C:\Program Files\Adobe\Acrobat DC\Acrobat"
    $exeName = "Acrobat.exe"
} else {
    $mspName = "AcroRdrDCUpd$verNum$mspSuffix.msp"
    $mspUrl  = "https://ardownload2.adobe.com/pub/adobe/reader/win/AcrobatDC/$verNum/$mspName"
    $exeDir  = "C:\Program Files (x86)\Adobe\Acrobat Reader DC\Reader"
    $exeName = "AcroRd32.exe"
}

# Separate folders per version + architecture + language (never mixes MSPs in one package)
$pkgKey  = "$verNum-$Arch-$Language"
$srcDir  = Join-Path $WorkDir "Source\$pkgKey"
$outDir  = Join-Path $WorkDir "Output\$pkgKey"
$mspPath = Join-Path $srcDir $mspName
New-Item -ItemType Directory -Path $srcDir, $outDir -Force | Out-Null

# Reuse the MSP if it was downloaded by a previous run
if ((Test-Path $mspPath) -and (Get-Item $mspPath).Length -gt 0) {
    Write-Step "MSP already downloaded, reusing: $mspPath"
} else {
    Write-Step "Downloading $mspUrl"
    Remove-Item "$mspPath.part" -Force -ErrorAction SilentlyContinue
    try {
        # BITS is much faster than Invoke-WebRequest for large files
        Start-BitsTransfer -Source $mspUrl -Destination "$mspPath.part" -ErrorAction Stop
    } catch {
        Write-Step "BITS unavailable ($($_.Exception.Message)); falling back to Invoke-WebRequest"
        Invoke-WebRequest -Uri $mspUrl -OutFile "$mspPath.part" -UseBasicParsing
    }
    # Renamed to .msp only when complete: an interrupted download is never reused
    Move-Item "$mspPath.part" $mspPath -Force
    Write-Step ("Download completed ({0:N0} MB)" -f ((Get-Item $mspPath).Length / 1MB))
}

# --- 4) Package ---
# Uses IntuneWinAppUtil.exe from the script folder when present; otherwise the module downloads it.
$pkgParams = @{ SourceFolder = $srcDir; SetupFile = $mspName; OutputFolder = $outDir }
$localUtil = Join-Path $PSScriptRoot "IntuneWinAppUtil.exe"
if (Test-Path $localUtil) {
    $pkgParams.IntuneWinAppUtilPath = $localUtil
    Write-Step "Using $localUtil"
}
# Remove .intunewin files left by previous runs that failed during upload
Get-ChildItem $outDir -Filter *.intunewin -ErrorAction SilentlyContinue | Remove-Item -Force
Write-Step "Packaging"
$pkg = New-IntuneWin32AppPackage @pkgParams
Write-Step ("Package created: " + $pkg.Path)

# --- 5) Rules ---
# Detection: executable version >= latest version
$detection = New-IntuneWin32AppDetectionRuleFile -Version `
    -Path $exeDir -FileOrFolder $exeName `
    -Operator greaterThanOrEqual -VersionValue $detVer `
    -Check32BitOn64System $false

# Base requirement: WINDOWS architecture (not Reader's). 32-bit Reader runs on 64-bit
# Windows, so using $Arch here would block the x86 package across the whole fleet.
$requirement = New-IntuneWin32AppRequirementRule -Architecture "x64" `
    -MinimumSupportedWindowsRelease "W10_21H2"

# Additional requirement: apply only where Reader is already installed (never installs from scratch)
$reqReader = New-IntuneWin32AppRequirementRuleFile -Existence `
    -Path $exeDir -FileOrFolder $exeName `
    -DetectionType exists -Check32BitOn64System $false

# --- 6) Create the app in Intune ---
# msiexec log in the Intune logs folder: collected by "Collect diagnostics"
$msiLog = "C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\AdobeReaderMSP_$verNum.log"
Write-Step "Uploading to Intune (upload + commit)"

$app = Add-IntuneWin32App -FilePath $pkg.Path `
    -DisplayName $displayName `
    -Description "Cumulative patch for Adobe Acrobat Reader DC $latest (Continuous track). Generated automatically." `
    -Publisher "Adobe" `
    -AppVersion $latest `
    -InstallExperience system `
    -RestartBehavior suppress `
    -DetectionRule $detection `
    -RequirementRule $requirement `
    -AdditionalRequirementRule $reqReader `
    -InstallCommandLine "msiexec.exe /p `"$mspName`" /qn /norestart REBOOT=ReallySuppress /L*v `"$msiLog`"" `
    -UninstallCommandLine "cmd.exe /c exit 0"

Write-Step "App created: $($app.id)"

# --- 7) Supersedence over the previous version ---
if ($previousApps.Count -gt 0) {
    $prev = $previousApps[0]
    Write-Step "Configuring supersedence: $displayName supersedes $($prev.displayName)"

    $sup = New-IntuneWin32AppSupersedence -ID $prev.id -SupersedenceType "Update"
    Add-IntuneWin32AppSupersedence -ID $app.id -Supersedence $sup

    # Keep the chain short: the previous app no longer supersedes the older one
    try {
        Remove-IntuneWin32AppSupersedence -ID $prev.id -ErrorAction Stop
        Write-Step "Old supersedence removed from $($prev.displayName)"
    } catch {
        Write-Step "No old supersedence on $($prev.displayName) (ok)"
    }
} else {
    Write-Step "No previous version found - no supersedence."
}

# --- 8) Deployment rings ---
if ($PilotGroupId) {
    # Ring 0 - pilot: immediate availability and deadline
    Add-IntuneWin32AppAssignmentGroup -Include -ID $app.id -GroupID $PilotGroupId `
        -Intent required -Notification showReboot -DeliveryOptimizationPriority notConfigured
    Write-Step "Ring 0 (pilot): $PilotGroupId - immediate"

    if ($NoFleet) {
        Write-Step "Ring 1 (fleet): skipped (-NoFleet)."
    } elseif (-not $FleetGroupId) {
        Write-Step "Ring 1 (fleet): not assigned - no -FleetGroupId."
    } else {
        # Ring 1 - fleet: only after the ARM window. Device local time.
        $available = (Get-Date).Date.AddDays($RingDelayDays).AddHours(8)
        $deadline  = $available.AddDays($DeadlineDays)

        # The pilot is NOT excluded: in Intune an exclusion overrides the inclusion of the
        # same group, so it would cancel ring 0. Pilot devices are already up to date by
        # day 7, so the detection rule skips them.
        if ($FleetGroupId -eq 'AllDevices') {
            Add-IntuneWin32AppAssignmentAllDevices -ID $app.id -Intent required -Notification showReboot `
                -AvailableTime $available -DeadlineTime $deadline -UseLocalTime $true `
                -DeliveryOptimizationPriority notConfigured
            $fleetLabel = "All Devices"
        } else {
            Add-IntuneWin32AppAssignmentGroup -Include -ID $app.id -GroupID $FleetGroupId `
                -Intent required -Notification showReboot `
                -AvailableTime $available -DeadlineTime $deadline -UseLocalTime $true `
                -DeliveryOptimizationPriority notConfigured
            $fleetLabel = $FleetGroupId
        }
        Write-Step ("Ring 1 (fleet {0}): available {1:yyyy-MM-dd HH:mm}, deadline {2:yyyy-MM-dd HH:mm}" -f $fleetLabel, $available, $deadline)
    }

    # Move the deployments from the previous packages to the new one.
    # Only when the fleet ring was created: in a pilot-only run the fleet keeps the
    # previous package until the new one is promoted.
    if ($previousApps.Count -eq 0) {
        Write-Step "No previous package: no deployment to move."
    } elseif ($NoFleet -or -not $FleetGroupId) {
        Write-Step "Pilot only: previous packages keep their assignments (fleet stays on the previous version)."
    } else {
        $ringGroups = @($PilotGroupId, $FleetGroupId)
        $moved = @{}
        foreach ($prev in $previousApps) {
            $assignments = @(Get-IntuneWin32AppAssignment -ID $prev.id -WarningAction SilentlyContinue)
            if (-not $assignments) { continue }

            foreach ($a in $assignments) {
                $type  = "$($a.Type)"
                $gid   = "$($a.GroupID)"
                $label = if ($a.GroupName) { "$($a.GroupName) ($gid)" } else { $gid }

                if ($type -match 'allDevices|allLicensedUsers') {
                    Write-Step "  [$($prev.displayName)] '$type' NOT moved (tenant-wide target - assign it by hand if really needed)"
                    continue
                }
                if (-not $gid -or $ringGroups -contains $gid -or $moved.ContainsKey($gid)) { continue }

                if ($type -match 'exclusion' -or "$($a.GroupMode)" -eq 'Exclude') {
                    Add-IntuneWin32AppAssignmentGroup -Exclude -ID $app.id -GroupID $gid
                    Write-Step "  Moved exclusion: $label"
                } elseif ($a.Intent -eq 'required') {
                    Add-IntuneWin32AppAssignmentGroup -Include -ID $app.id -GroupID $gid `
                        -Intent required -Notification showReboot `
                        -AvailableTime $available -DeadlineTime $deadline -UseLocalTime $true `
                        -DeliveryOptimizationPriority notConfigured
                    Write-Step "  Moved required: $label (fleet schedule)"
                } elseif ($a.Intent -eq 'available') {
                    Add-IntuneWin32AppAssignmentGroup -Include -ID $app.id -GroupID $gid `
                        -Intent available -Notification showAll -DeliveryOptimizationPriority notConfigured
                    Write-Step "  Moved available: $label"
                } else {
                    Write-Step "  [$($prev.displayName)] intent '$($a.Intent)' for $label NOT moved"
                    continue
                }
                $moved[$gid] = $true
            }

            try {
                Remove-IntuneWin32AppAssignment -ID $prev.id -ErrorAction Stop
                Write-Step "Assignments removed from $($prev.displayName)"
            } catch {
                Write-Host "Unable to remove the assignments of $($prev.displayName): $($_.Exception.Message)" -ForegroundColor Red
                Write-Host "Remove them by hand in Intune, or two versions stay deployed." -ForegroundColor Red
            }
        }
    }
} else {
    Write-Step "No -PilotGroupId: package created WITHOUT assignments."
}

# --- 9) Optional cleanup: keep only the new + the previous package ---
if ($CleanupOld -and $previousApps.Count -gt 1) {
    foreach ($old in $previousApps[1..($previousApps.Count - 1)]) {
        Write-Step "Removing old package: $($old.displayName)"
        Remove-IntuneWin32App -ID $old.id
    }
}

} finally {
    [Threading.Thread]::CurrentThread.CurrentCulture   = $originalCulture
    [Threading.Thread]::CurrentThread.CurrentUICulture = $originalUICulture
}
