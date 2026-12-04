#Requires -Modules IntuneWin32App
<#
.SYNOPSIS
    Builds the FULL Adobe Acrobat Reader DC package (baseline + latest MSP) and creates
    the Win32 app in Intune.
.DESCRIPTION
    Difference from New-AdobeReaderIntunePackage.ps1:
      - Patch (New-AdobeReaderIntunePackage.ps1): MSP only, applied over the existing Reader.
        Use: monthly fleet updates, in rings.
      - Full (this script): baseline MSI + MST + latest MSP + install scripts.
        Removes old/non-standard versions (MUI, legacy Reader) and installs the standard build from scratch.
        Use: EXCEPTION handling (patch errors 1603/1642) and new devices.

    Steps:
      1. Resolves the version: highest between the Adobe API and the release notes
         (MSP verified on Adobe's server), or -Version
      2. Idempotent: if the version already exists in Intune, nothing happens
      3. Copies the baseline (-SourceDir: AcroRead.msi, AcroRead.mst, Data1.cab...) into a staging folder
      4. Downloads the latest MSP (reuses the patch script download when available)
      5. Adds packaging\full\Install-AdobeReader.ps1 and Uninstall-AdobeReader.ps1
      6. Packages and creates the Win32 app with:
           Detection  : registry Uninstall\<product code>\DisplayVersion >= latest version
                        (same logic as a typical ConfigMgr detection rule)
           Requirement: 64-bit Windows (installs from scratch, Reader not required)
      7. Supersedence (Update) over the previous full package
      8. Assigns as Required to the target groups (e.g. the exceptions group) and removes
         the previous package's assignments
.EXAMPLE
    .\New-AdobeReaderFullPackage.ps1 -SourceDir "\\server\source\AdobeReaderBaseline"
.EXAMPLE
    .\New-AdobeReaderFullPackage.ps1 -SourceDir "C:\Packages\AdobeReaderBaseline" -TargetGroupIds "<exceptions-group-id>"
#>
param(
    # Baseline folder: AcroRead.msi, AcroRead.mst, Data1.cab (and the rest). Old MSP/zip files are ignored.
    [Parameter(Mandatory)]
    [string]$SourceDir,

    # 32-bit Reader only for now (AcroRead.msi). MUI or Single defines which MSP is downloaded.
    [ValidateSet('x86')]
    [string]$Arch        = 'x86',
    [ValidateSet('MUI','Single')]
    [string]$Language    = 'Single',

    # Product code used for detection (default: Reader DC pt-BR)
    [string]$ProductCode = "{AC76BA86-7AD7-1046-7B44-AC0F074E4100}",

    [string]$TenantId    = "organizations",
    [string]$ClientId    = "14d82eec-204b-4c2f-b7e8-296a70dab67e",
    [string]$WorkDir     = "C:\Temp\AdobeReaderPkg",

    # Version. "" = automatic. Example: -Version 26.003.22182
    [string]$Version       = "",
    [ValidateSet('Auto','Api','ReleaseNotes')]
    [string]$VersionSource = 'Auto',

    # Groups that receive the package as Required (e.g. exceptions, new devices). Empty = no assignment.
    [string[]]$TargetGroupIds = @(),

    # Passed through to the endpoint install/uninstall scripts
    [string]$LogDir          = "",
    [string]$MarkerKey       = "",
    [string]$MarkerValueName = "InstalledPatch",

    [switch]$CleanupOld      # delete old full packages, keep the latest 2
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$timer = [Diagnostics.Stopwatch]::StartNew()
function Write-Step($msg) { Write-Host ("[{0:mm\:ss}] {1}" -f $timer.Elapsed, $msg) }
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$namePrefix = "Adobe Acrobat Reader Full"
$nameSuffix = "($Arch $Language)"
$mspSuffix  = if ($Language -eq 'MUI') { "_MUI" } else { "" }
$fullDir    = Join-Path $PSScriptRoot "full"

# Validate before any sign-in or download
foreach ($f in "AcroRead.msi", "AcroRead.mst") {
    if (-not (Test-Path (Join-Path $SourceDir $f))) { throw "Missing baseline file: $(Join-Path $SourceDir $f)" }
}
foreach ($f in "Install-AdobeReader.ps1", "Uninstall-AdobeReader.ps1") {
    if (-not (Test-Path (Join-Path $fullDir $f))) { throw "Missing script: $(Join-Path $fullDir $f)" }
}

# The IntuneWin32App module parses dates in en-US; on non-English Windows this fails.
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
Write-Step "Version to package: $latest"

# --- 2) Connect and check whether it already exists ---
Connect-MSIntuneGraph -TenantID $TenantId -ClientID $ClientId -Interactive
Write-Step "Connected to Intune"
$displayName = "$namePrefix $latest $nameSuffix"

$existingApps = @(Get-IntuneWin32App -DisplayName $namePrefix -WarningAction SilentlyContinue |
    Where-Object { $_.displayName -like "$namePrefix * $nameSuffix" })
if ($existingApps | Where-Object { $_.displayName -eq $displayName }) {
    Write-Step "Already exists in Intune: $displayName - nothing to do."
    return
}
$previousApps = @($existingApps | Where-Object { $_.displayVersion } |
    Sort-Object { try { [version]$_.displayVersion } catch { [version]'0.0' } } -Descending)

# --- 3) MSP (reuses the patch script download) ---
$mspName  = "AcroRdrDCUpd$verNum$mspSuffix.msp"
$mspUrl   = "https://ardownload2.adobe.com/pub/adobe/reader/win/AcrobatDC/$verNum/$mspName"
$cacheDir = Join-Path $WorkDir "Source\$verNum-$Arch-$Language"
$mspCache = Join-Path $cacheDir $mspName
New-Item -ItemType Directory -Path $cacheDir -Force | Out-Null

if ((Test-Path $mspCache) -and (Get-Item $mspCache).Length -gt 0) {
    Write-Step "MSP already downloaded, reusing: $mspCache"
} else {
    Write-Step "Downloading $mspUrl"
    Remove-Item "$mspCache.part" -Force -ErrorAction SilentlyContinue
    try {
        Start-BitsTransfer -Source $mspUrl -Destination "$mspCache.part" -ErrorAction Stop
    } catch {
        Write-Step "BITS unavailable ($($_.Exception.Message)); falling back to Invoke-WebRequest"
        Invoke-WebRequest -Uri $mspUrl -OutFile "$mspCache.part" -UseBasicParsing
    }
    Move-Item "$mspCache.part" $mspCache -Force
    Write-Step ("Download completed ({0:N0} MB)" -f ((Get-Item $mspCache).Length / 1MB))
}

# --- 4) Stage the package ---
#   <stage>\Install-AdobeReader.ps1
#   <stage>\Uninstall-AdobeReader.ps1
#   <stage>\AdobeReader\ (baseline + new MSP)  -> no zip: .intunewin is already compressed
$stage  = Join-Path $WorkDir "Full\$verNum-$Arch-$Language\Stage"
$outDir = Join-Path $WorkDir "Full\$verNum-$Arch-$Language\Output"
if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
New-Item -ItemType Directory -Path (Join-Path $stage "AdobeReader"), $outDir -Force | Out-Null

Write-Step "Copying baseline from $SourceDir"
Get-ChildItem -Path $SourceDir -File | Where-Object { $_.Extension -notin '.msp', '.zip' } |
    Copy-Item -Destination (Join-Path $stage "AdobeReader")
Copy-Item $mspCache -Destination (Join-Path $stage "AdobeReader")
Copy-Item (Join-Path $fullDir "Install-AdobeReader.ps1"), (Join-Path $fullDir "Uninstall-AdobeReader.ps1") -Destination $stage

# --- 5) Package ---
$pkgParams = @{ SourceFolder = $stage; SetupFile = "Install-AdobeReader.ps1"; OutputFolder = $outDir }
$localUtil = Join-Path $PSScriptRoot "IntuneWinAppUtil.exe"
if (Test-Path $localUtil) { $pkgParams.IntuneWinAppUtilPath = $localUtil }
Get-ChildItem $outDir -Filter *.intunewin -ErrorAction SilentlyContinue | Remove-Item -Force
Write-Step "Packaging (baseline + MSP, this may take a while)"
$pkg = New-IntuneWin32AppPackage @pkgParams
Write-Step ("Package created: " + $pkg.Path)

# --- 6) Rules ---
# Detection: product DisplayVersion >= latest version.
# The MSP (from the patch package or from ARM) updates DisplayVersion, so a device updated
# through any path is detected as installed and is not reinstalled.
$detection = New-IntuneWin32AppDetectionRuleRegistry -VersionComparison `
    -KeyPath "HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\$ProductCode" `
    -ValueName "DisplayVersion" `
    -VersionComparisonOperator greaterThanOrEqual -VersionComparisonValue $latest `
    -Check32BitOn64System $true

$requirement = New-IntuneWin32AppRequirementRule -Architecture "x64" -MinimumSupportedWindowsRelease "W10_21H2"

# Parameters passed to the endpoint scripts
$extra = ""
if ($LogDir)    { $extra += " -LogDir `"$LogDir`"" }
if ($MarkerKey) { $extra += " -MarkerKey `"$MarkerKey`"" }
$installCmd   = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `".\Install-AdobeReader.ps1`"$extra"
if ($MarkerKey) { $installCmd += " -MarkerValueName `"$MarkerValueName`"" }
$uninstallCmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `".\Uninstall-AdobeReader.ps1`" -ProductCode `"$ProductCode`"$extra"

# --- 7) Create the app ---
Write-Step "Uploading to Intune (upload + commit)"
$app = Add-IntuneWin32App -FilePath $pkg.Path `
    -DisplayName $displayName `
    -Description "Full installation of Adobe Acrobat Reader DC $latest ($Arch $Language): removes old/non-standard versions and installs baseline + MSP. Generated automatically." `
    -Publisher "Adobe" `
    -AppVersion $latest `
    -InstallExperience system `
    -RestartBehavior basedOnReturnCode `
    -DetectionRule $detection `
    -RequirementRule $requirement `
    -InstallCommandLine $installCmd `
    -UninstallCommandLine $uninstallCmd
Write-Step "App created: $($app.id)"

# --- 8) Supersedence over the previous full package ---
if ($previousApps.Count -gt 0) {
    $prev = $previousApps[0]
    Write-Step "Supersedence: $displayName supersedes $($prev.displayName)"
    $sup = New-IntuneWin32AppSupersedence -ID $prev.id -SupersedenceType "Update"
    Add-IntuneWin32AppSupersedence -ID $app.id -Supersedence $sup
    try { Remove-IntuneWin32AppSupersedence -ID $prev.id -ErrorAction Stop } catch { }
}

# --- 9) Assignments ---
if ($TargetGroupIds) {
    foreach ($gid in $TargetGroupIds) {
        Add-IntuneWin32AppAssignmentGroup -Include -ID $app.id -GroupID $gid `
            -Intent required -Notification showReboot -DeliveryOptimizationPriority notConfigured
        Write-Step "Assigned (Required) to group $gid"
    }
    if ($previousApps.Count -gt 0) {
        try {
            Remove-IntuneWin32AppAssignment -ID $previousApps[0].id -ErrorAction Stop
            Write-Step "Assignments removed from $($previousApps[0].displayName)"
        } catch {
            Write-Step "Unable to remove assignments from $($previousApps[0].displayName): $($_.Exception.Message)"
        }
    }
} else {
    Write-Step "No -TargetGroupIds: package created WITHOUT assignments."
}

# --- 10) Optional cleanup ---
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
