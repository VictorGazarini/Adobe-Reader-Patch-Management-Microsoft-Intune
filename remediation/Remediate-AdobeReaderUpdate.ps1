<#
.SYNOPSIS
    Intune Remediation - REMEDIATION - Restores the Adobe Reader update mechanism (ARM)
    and forces an update check.
.DESCRIPTION
    - Re-enables the "Adobe Acrobat Update Task" scheduled task
    - Sets the AdobeARMservice service to Automatic and starts it
    - Sets the ARM mode back to 3 (automatic) when the ARM key exists and holds another value
    - Starts the "Adobe Acrobat Update Task" (as Adobe configured it); falls back to
      running AdobeARM.exe directly when the task cannot be started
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

# --- 3) ARM mode (3 = download and install automatically) ---
$armKey = @(
    "HKLM:\SOFTWARE\WOW6432Node\Adobe\Adobe ARM\Legacy\Reader\{AC76BA86-7AD7-1046-7B44-AC0F074E4100}",
    "HKLM:\SOFTWARE\Adobe\Adobe ARM\Legacy\Reader\{AC76BA86-7AD7-1046-7B44-AC0F074E4100}"
) | Where-Object { Test-Path $_ } | Select-Object -First 1
if ($armKey) {
    $mode = (Get-ItemProperty -Path $armKey -Name Mode -ErrorAction SilentlyContinue).Mode
    if ($null -ne $mode -and $mode -ne 3) {
        try {
            Set-ItemProperty -Path $armKey -Name Mode -Value 3 -Type DWord -ErrorAction Stop
            $log += "ARM mode $mode -> 3"
        } catch { $log += "Failed to set ARM mode: $($_.Exception.Message)" }
    }
}

# --- 4) Force an update check: the scheduled task first, AdobeARM.exe as fallback ---
$started = $false
if ($task) {
    try {
        Start-ScheduledTask -TaskName "Adobe Acrobat Update Task" -ErrorAction Stop
        $log += "Update task started"
        $started = $true
    } catch { $log += "Unable to start the update task: $($_.Exception.Message)" }
}
if (-not $started) {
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
}

if ($log.Count -eq 0) { $log += "Nothing to fix in the update mechanism; check not started" }

Write-Output ($log -join " | ")
exit 0
