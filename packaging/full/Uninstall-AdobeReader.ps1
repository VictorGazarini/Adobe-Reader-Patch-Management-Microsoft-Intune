<#
.SYNOPSIS
    Uninstalls Adobe Acrobat Reader DC. Runs on the endpoint as SYSTEM.
.DESCRIPTION
    1. Closes Reader and ARM
    2. Uninstalls the product code (default: Reader DC pt-BR), retrying on 1618
    3. Removes the Uninstall registry key ONLY when it is orphaned (Windows Installer
       returned 1605 = product not registered, but the key still exists). If msiexec
       fails for any other reason, the key is NOT deleted and the script exits with an
       error: deleting only the key would hide the failure and leave Windows Installer
       in an inconsistent state.
    4. (Optional) Removes the registry marker written by the installation

    Exit codes: 0 = success | 3010 = success, reboot pending | 1 = error
#>
param(
    [string]$ProductCode    = "{AC76BA86-7AD7-1046-7B44-AC0F074E4100}",
    [string]$LogDir         = "$env:ProgramData\Microsoft\IntuneManagementExtension\Logs",
    [string]$FallbackLogDir = "$env:ProgramData\AdobeReaderDeploy",
    [string]$MarkerKey      = ""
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
$cmLog = Join-Path $logBaseDir "AdobeReader_Uninstall.log"
$LogContext = try { [Security.Principal.WindowsIdentity]::GetCurrent().Name } catch { "UNKNOWN" }

function Write-Log {
    param([Parameter(Mandatory)][string]$Message, [int]$Severity = 1)
    $time = Get-Date -Format "HH:mm:ss.fff"
    $date = Get-Date -Format "MM-dd-yyyy"
    $line = "<![LOG[$Message]LOG]!><time=`"$time`" date=`"$date`" component=`"AdobeReader`" context=`"$LogContext`" type=`"$Severity`" thread=`"$PID`">"
    Add-Content -Path $cmLog -Value $line -Encoding Unicode
}

Write-Log "==== Adobe Reader uninstallation started ===="

$regPathsBase = @(
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
    "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall"
)
$arpKeys = @($regPathsBase | ForEach-Object { Join-Path $_ $ProductCode } | Where-Object { Test-Path $_ })

if (-not $arpKeys) {
    Write-Log "Product $ProductCode not found. Nothing to uninstall."
} else {
    Write-Log "Product $ProductCode found. Uninstalling..."
    Get-Process -Name "AcroRd32", "Acrobat", "AdobeARM" -ErrorAction SilentlyContinue | Stop-Process -Force

    # =========================
    # UNINSTALL WITH RETRIES
    # Label: inside a switch, a bare "break" only leaves the switch.
    # =========================
    $delay = 3
    $maxAttempts = 4
    $exit = $null
    :attempts for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        $proc = Start-Process "msiexec.exe" -ArgumentList "/x $ProductCode /qn /norestart REBOOT=ReallySuppress" -Wait -PassThru
        $exit = $proc.ExitCode
        switch ($exit) {
            0       { Write-Log "Product removed successfully"; break attempts }
            3010    { Write-Log "Product removed (reboot pending)" -Severity 2; $script:RebootNeeded = $true; break attempts }
            1605    { Write-Log "Windows Installer has no record of the product (1605)" -Severity 2; break attempts }
            1618    {
                Write-Log "Windows Installer busy (1618), attempt $attempt/$maxAttempts" -Severity 2
                if ($attempt -lt $maxAttempts) { Start-Sleep -Seconds $delay; $delay = [Math]::Min($delay * 2, 30) }
            }
            default { Write-Log "msiexec error (ExitCode $exit)" -Severity 3; break attempts }
        }
    }

    if ($exit -notin 0, 3010, 1605) {
        $script:HasError = $true
        Write-Log "Uninstallation failed (ExitCode $exit). The registry key was NOT deleted so the failure is not hidden." -Severity 3
    }

    # =========================
    # ORPHANED KEY CLEANUP (only when Windows Installer does not know the product)
    # =========================
    if ($exit -eq 1605) {
        foreach ($k in $regPathsBase | ForEach-Object { Join-Path $_ $ProductCode } | Where-Object { Test-Path $_ }) {
            try {
                Remove-Item -Path $k -Recurse -Force -ErrorAction Stop
                Write-Log "Orphaned key removed: $k"
            } catch {
                Write-Log "Failed to remove orphaned key $k : $($_.Exception.Message)" -Severity 3
                $script:HasError = $true
            }
        }
    }
}

# =========================
# MARKER (optional)
# =========================
if ($MarkerKey -and (Test-Path $MarkerKey)) {
    try {
        Remove-Item -Path $MarkerKey -Recurse -Force -ErrorAction Stop
        Write-Log "Marker removed: $MarkerKey"
    } catch {
        Write-Log "Failed to remove the marker: $($_.Exception.Message)" -Severity 3
        $script:HasError = $true
    }
}

if ($script:HasError) {
    Write-Log "Uninstallation finished with ERRORS" -Severity 3
    exit 1
}
if ($script:RebootNeeded) {
    Write-Log "Uninstallation finished SUCCESSFULLY (reboot pending)"
    exit 3010
}
Write-Log "Uninstallation finished SUCCESSFULLY"
exit 0
