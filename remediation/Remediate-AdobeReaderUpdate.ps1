<#
.SYNOPSIS
    Intune Remediation - REMEDIATION - Restores the Adobe Reader update mechanism (ARM)
    and forces an update check.
.DESCRIPTION
    - Re-enables the "Adobe Acrobat Update Task" scheduled task
    - Sets the AdobeARMservice service to Automatic and starts it
    - Runs AdobeARM.exe to force an immediate check/installation
    Does not change the bUpdater policy (owned by the ADMX profile).
    Run as SYSTEM, 64-bit PowerShell.
#>

$log = @()

# --- 1) Scheduled task ---
$task = Get-ScheduledTask -TaskName "Adobe Acrobat Update Task" -ErrorAction SilentlyContinue
if ($task) {
    if ($task.State -eq 'Disabled') {
        try {
            Enable-ScheduledTask -TaskName "Adobe Acrobat Update Task" -ErrorAction Stop | Out-Null
            $log += "Update task re-enabled"
        } catch { $log += "Failed to re-enable update task: $($_.Exception.Message)" }
    }
} else {
    $log += "Update task missing (Reader/ARM reinstall may be required)"
}

# --- 2) ARM service ---
$svc = Get-Service -Name AdobeARMservice -ErrorAction SilentlyContinue
if ($svc) {
    try {
        if ($svc.StartType -ne 'Automatic') {
            Set-Service -Name AdobeARMservice -StartupType Automatic -ErrorAction Stop
            $log += "ARM service set to Automatic"
        }
        if ($svc.Status -ne 'Running') {
            Start-Service -Name AdobeARMservice -ErrorAction Stop
            $log += "ARM service started"
        }
    } catch { $log += "ARM service failure: $($_.Exception.Message)" }
} else {
    $log += "ARM service missing"
}

# --- 3) Force an update check ---
$arm = "${env:ProgramFiles(x86)}\Common Files\Adobe\ARM\1.0\AdobeARM.exe"
if (-not (Test-Path $arm)) {
    $arm = "$env:ProgramFiles\Common Files\Adobe\ARM\1.0\AdobeARM.exe"
}

if (Test-Path $arm) {
    try {
        Start-Process -FilePath $arm -ErrorAction Stop
        $log += "AdobeARM.exe started"
    } catch { $log += "Failed to start AdobeARM.exe: $($_.Exception.Message)" }
} else {
    $log += "AdobeARM.exe not found"
}

if ($log.Count -eq 0) { $log += "Nothing to fix in the update mechanism; check not started" }

Write-Output ($log -join " | ")
exit 0
