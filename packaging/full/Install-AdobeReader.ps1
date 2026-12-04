<#
.SYNOPSIS
    FULL installation of Adobe Acrobat Reader DC (baseline + latest MSP).
    Runs on the endpoint (Intune Win32 or ConfigMgr) as SYSTEM.
.DESCRIPTION
    1. Removes old and non-standard versions (list of product codes)
    2. Closes Reader and ARM
    3. Installs AcroRead.msi + AcroRead.mst + the latest MSP from the AdobeReader folder
    4. Enables the update service (AdobeARMservice)
    5. (Optional) Writes a registry marker
    Logs in CMTrace format.

    Expected layout next to this script:
        AdobeReader\AcroRead.msi
        AdobeReader\AcroRead.mst
        AdobeReader\Data1.cab (and the remaining baseline files)
        AdobeReader\AcroRdrDCUpd<version>[_MUI].msp

    Exit codes: 0 = success | 3010 = success, reboot pending | 1 = error
.PARAMETER LogDir
    Log folder. If it does not exist, -FallbackLogDir is used.
.PARAMETER MarkerKey
    Registry key for the marker (e.g. HKLM:\SOFTWARE\Contoso\AdobeReader). Empty = not written.
#>
param(
    [string]$LogDir          = "$env:ProgramData\Microsoft\IntuneManagementExtension\Logs",
    [string]$FallbackLogDir  = "$env:ProgramData\AdobeReaderDeploy",
    [string]$MarkerKey       = "",
    [string]$MarkerValueName = "InstalledPatch"
)

# Intune runs Win32 install commands from a 32-bit process. In 32-bit PowerShell,
# HKLM:\SOFTWARE\...\Uninstall is redirected to WOW6432Node, so 64-bit products
# (e.g. "Adobe Acrobat (64-bit)") are invisible. Relaunch in 64-bit PowerShell.
if ($env:PROCESSOR_ARCHITEW6432 -eq "AMD64" -and $PSCommandPath) {
    $ps64 = Join-Path $env:WINDIR "SysNative\WindowsPowerShell\v1.0\powershell.exe"
    if (Test-Path $ps64) {
        $relaunch = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$PSCommandPath`"")
        foreach ($p in $PSBoundParameters.GetEnumerator()) { $relaunch += "-$($p.Key)"; $relaunch += "`"$($p.Value)`"" }
        $proc = Start-Process -FilePath $ps64 -ArgumentList $relaunch -Wait -PassThru -NoNewWindow
        exit $proc.ExitCode
    }
}

$ErrorActionPreference = "Stop"
$script:HasError     = $false
$script:RebootNeeded = $false

# =========================
# LOGGING (CMTrace)
# =========================
if (Test-Path $LogDir) {
    $logBaseDir = $LogDir
} else {
    $logBaseDir = $FallbackLogDir
    if (-not (Test-Path $logBaseDir)) { New-Item -Path $logBaseDir -ItemType Directory -Force | Out-Null }
}
$cmLog  = Join-Path $logBaseDir "AdobeReaderDeploy.log"
$msiLog = Join-Path $logBaseDir "AdobeReader_MSI.log"
$LogContext = try { [Security.Principal.WindowsIdentity]::GetCurrent().Name } catch { "UNKNOWN" }

function Write-Log {
    param([Parameter(Mandatory)][string]$Message, [int]$Severity = 1)
    $time = Get-Date -Format "HH:mm:ss.fff"
    $date = Get-Date -Format "MM-dd-yyyy"
    $line = "<![LOG[$Message]LOG]!><time=`"$time`" date=`"$date`" component=`"AdobeReader`" context=`"$LogContext`" type=`"$Severity`" thread=`"$PID`">"
    Add-Content -Path $cmLog -Value $line -Encoding Unicode
}

Write-Log "==== Adobe Reader installation started ===="
Write-Log "Log folder: $logBaseDir"

# =========================
# PRODUCT CODES TO REMOVE
# (legacy Reader versions, MUI and Reader DC pt-BR itself: installation is always clean)
# =========================
$targetGuids = @(
    "{AC76BA86-1033-FF00-7760-BC15014EA700}", "{AC76BA86-1033-FFFF-7760-BC15014EA700}",
    "{AC76BA86-1046-1033-7760-BC15014EA700}", "{AC76BA86-7AD7-1046-7B44-AC0F074E4100}",
    "{6113B635-133B-416C-B9C7-44455B086F93}", "{CD581354-1D14-4044-BD4F-B9D6C33A0B81}",
    "{AC76BA86-7AD7-1046-7B44-A91000000001}", "{AC76BA86-7AD7-1046-7B44-AA0000000001}",
    "{AC76BA86-7AD7-FFFF-7B44-AB0000000001}", "{AC76BA86-7AD7-1046-7B44-AB0000000001}",
    "{AC76BA86-7AD7-0000-0000-BC15014EA700}", "{AC76BA86-7AD7-0000-0000-BC16014E7500}",
    "{AC76BA86-7AD7-0000-0000-BC17084FC500}", "{AC76BA86-7AD7-2530-0000-AC17084FC500}",
    "{AC76BA86-7AD7-2530-0000-A00000000049}"
)

function Invoke-MsiUninstall {
    # Uninstalls a product code, retrying on 1618 (another installation in progress).
    # Returns the last exit code.
    param([Parameter(Mandatory)][string]$Guid, [int]$MaxAttempts = 4)

    $delay = 3
    $exit  = $null
    # Label: inside a switch, a bare "break" only leaves the switch. "break attempts" leaves the loop.
    :attempts for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        $proc = Start-Process "msiexec.exe" -ArgumentList "/x $Guid /qn /norestart REBOOT=ReallySuppress" -Wait -PassThru
        $exit = $proc.ExitCode
        switch ($exit) {
            0       { Write-Log "GUID $Guid removed successfully"; break attempts }
            3010    { Write-Log "GUID $Guid removed (reboot pending)" -Severity 2; $script:RebootNeeded = $true; break attempts }
            1605    { Write-Log "GUID $Guid was not installed (1605)" -Severity 2; break attempts }
            1618    {
                Write-Log "Windows Installer busy (1618), attempt $attempt/$MaxAttempts" -Severity 2
                if ($attempt -lt $MaxAttempts) { Start-Sleep -Seconds $delay; $delay = [Math]::Min($delay * 2, 30) }
            }
            default { Write-Log "Failed to remove GUID $Guid (ExitCode $exit)" -Severity 3; break attempts }
        }
    }
    $exit
}

try {
    # =========================
    # REMOVE EXISTING VERSIONS
    # =========================
    Write-Log "Scanning installed product codes"
    $regPaths = @(
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
    )
    $installedGuids   = Get-ChildItem -Path $regPaths -ErrorAction SilentlyContinue | Select-Object -ExpandProperty PSChildName
    $foundToUninstall = @($targetGuids | Where-Object { $installedGuids -contains $_ } | Select-Object -Unique)

    if ($foundToUninstall.Count -eq 0) {
        Write-Log "No previous Adobe version found"
    } else {
        Write-Log "Found $($foundToUninstall.Count) product code(s) to uninstall"
        Get-Process -Name "AcroRd32", "Acrobat", "AdobeARM" -ErrorAction SilentlyContinue | Stop-Process -Force
        foreach ($guid in $foundToUninstall) {
            $code = Invoke-MsiUninstall -Guid $guid
            if ($code -notin 0, 3010, 1605) { $script:HasError = $true }
        }
    }

    # =========================
    # INSTALLATION
    # =========================
    Get-Process -Name "AcroRd32", "Acrobat", "AdobeARM" -ErrorAction SilentlyContinue | Stop-Process -Force

    $base = Join-Path $PSScriptRoot "AdobeReader"
    $msi  = Join-Path $base "AcroRead.msi"
    $mst  = Join-Path $base "AcroRead.mst"
    if (-not (Test-Path $msi)) { throw "Missing file: $msi" }
    if (-not (Test-Path $mst)) { throw "Missing file: $mst" }

    # Latest MSP by the VERSION in its name (AcroRdrDCUpd2600322110.msp -> 2600322110), not by file date
    $msp = Get-ChildItem -Path $base -Filter "*.msp" -File |
        Sort-Object { [decimal]("0" + ($_.BaseName -replace '\D', '')) } -Descending |
        Select-Object -First 1
    if (-not $msp) { throw "No MSP file found in $base" }
    $mspVersion = $msp.BaseName -replace '\D', ''
    Write-Log "Selected MSP: $($msp.Name) | extracted version: $mspVersion"

    Write-Log "Installing Adobe Reader"
    $msiArgs = "/i `"$msi`" TRANSFORMS=`"$mst`" PATCH=`"$($msp.FullName)`" /qn /norestart REBOOT=ReallySuppress /L*v `"$msiLog`""
    $proc = Start-Process "msiexec.exe" -ArgumentList $msiArgs -Wait -PassThru

    switch ($proc.ExitCode) {
        0       { Write-Log "Installation completed successfully" }
        3010    { Write-Log "Installation completed (reboot pending)" -Severity 2; $script:RebootNeeded = $true }
        1641    { Write-Log "Installation completed (reboot initiated by the installer)" -Severity 2; $script:RebootNeeded = $true }
        default { throw "Installation failed (ExitCode $($proc.ExitCode)). See $msiLog" }
    }

    # =========================
    # UPDATE SERVICE
    # =========================
    try {
        Set-Service -Name "AdobeARMservice" -StartupType Automatic -ErrorAction Stop
        Start-Service -Name "AdobeARMservice" -ErrorAction Stop
        Write-Log "AdobeARMservice set to Automatic and started"
    } catch {
        Write-Log "Warning: unable to configure AdobeARMservice: $($_.Exception.Message)" -Severity 2
    }

    # =========================
    # REGISTRY MARKER (optional)
    # Note: records only the MSP installed by THIS package. Once ARM or the patch
    # package update the device, it becomes stale. For detection, use the product
    # DisplayVersion or the executable version.
    # =========================
    if ($MarkerKey) {
        try {
            if (-not (Test-Path $MarkerKey)) { New-Item -Path $MarkerKey -Force | Out-Null }
            New-ItemProperty -Path $MarkerKey -Name $MarkerValueName -Value $mspVersion -PropertyType String -Force | Out-Null
            Write-Log "Marker written: $MarkerKey | $MarkerValueName = $mspVersion"
        } catch {
            Write-Log "Failed to write the marker: $($_.Exception.Message)" -Severity 3
            $script:HasError = $true
        }
    }
} catch {
    Write-Log ("Installation error: " + $_.Exception.Message) -Severity 3
    $script:HasError = $true
}

# =========================
# FINALIZATION
# =========================
if ($script:HasError) {
    Write-Log "Script finished with ERRORS" -Severity 3
    exit 1
}
if ($script:RebootNeeded) {
    Write-Log "Script finished SUCCESSFULLY (reboot pending)"
    exit 3010
}
Write-Log "Script finished SUCCESSFULLY"
exit 0
