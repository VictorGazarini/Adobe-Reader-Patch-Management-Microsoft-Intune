<#
.SYNOPSIS
  Interactive menu for the Adobe Acrobat Reader update lifecycle.

.DESCRIPTION
  Single entry point of the solution. Shows a status dashboard and calls the
  repository scripts with the parameters from the configuration file:

    packaging\New-AdobeReaderIntunePackage.ps1   (creates the patch package and the rings)
    packaging\New-AdobeReaderFullPackage.ps1     (creates the full package: exceptions and new devices)
    reporting\Get-AdobeReaderGroupReport.ps1     (report and target groups)

  The menu only ORCHESTRATES: all logic lives in the scripts, which can still
  run on their own (and be scheduled later).

  Configuration: config\settings.local.psd1 (if present) or config\settings.psd1.

  Dashboard (read-only, through Microsoft Graph):
    - Adobe versions: API (Download Center) x release notes (HTML) x version in use
    - package for that version in Intune and its rings (availability / deadline)
    - Remediation summary (when its name is set in the configuration)

  Requires the Microsoft.Graph.Authentication module. Packaging also uses the
  IntuneWin32App module, which has its own sign-in.
#>

$ErrorActionPreference = "Stop"
$Root = $PSScriptRoot

$Scripts = @{
    Patch  = Join-Path $Root "packaging\New-AdobeReaderIntunePackage.ps1"
    Full   = Join-Path $Root "packaging\New-AdobeReaderFullPackage.ps1"
    Report = Join-Path $Root "reporting\Get-AdobeReaderGroupReport.ps1"
}

# shared version logic (API x release notes)
. (Join-Path $Root "common\AdobeReaderVersion.ps1")

# READ scopes used by the dashboard and by the report in simulation mode
$ReadScopes = @(
    "DeviceManagementApps.Read.All",
    "DeviceManagementConfiguration.Read.All",
    "DeviceManagementManagedDevices.Read.All",
    "Device.Read.All",
    "GroupMember.Read.All"
)

# =====================================================================
#  CONFIGURATION
# =====================================================================
function Get-MenuConfig {
    $local    = Join-Path $Root "config\settings.local.psd1"
    $template = Join-Path $Root "config\settings.psd1"
    $file = if (Test-Path $local) { $local } else { $template }
    $cfg = Import-PowerShellDataFile -Path $file
    $cfg.File = $file
    $cfg
}

# =====================================================================
#  GRAPH (read-only)
# =====================================================================
function Connect-GraphRead {
    if (-not (Get-Module -ListAvailable Microsoft.Graph.Authentication)) {
        throw "Microsoft.Graph.Authentication module not found. Install it with: Install-Module Microsoft.Graph.Authentication -Scope CurrentUser"
    }
    $ctx = Get-MgContext
    $missing = $ReadScopes
    if ($ctx) { $missing = @($ReadScopes | Where-Object { $ctx.Scopes -notcontains $_ }) }
    if ($missing) { Connect-MgGraph -Scopes $ReadScopes -NoWelcome }
}

function Invoke-GraphGet {
    param([Parameter(Mandatory)] [string]$Uri)
    $items = [System.Collections.Generic.List[object]]::new()
    while ($Uri) {
        $r = Invoke-MgGraphRequest -Method GET -Uri $Uri -OutputType PSObject
        if ($null -ne $r.value) { if ($r.value) { $items.AddRange([object[]]$r.value) } }
        else { return $r }   # single object
        $Uri = $r.'@odata.nextLink'
    }
    $items
}

$GroupNameCache = @{}
function Get-GroupName {
    param([string]$Id)
    if (-not $Id) { return "" }
    if (-not $GroupNameCache.ContainsKey($Id)) {
        try {
            $g = Invoke-GraphGet -Uri "https://graph.microsoft.com/v1.0/groups/$Id`?`$select=displayName"
            $GroupNameCache[$Id] = $g.displayName
        } catch { $GroupNameCache[$Id] = $Id }
    }
    $GroupNameCache[$Id]
}

function Resolve-GroupId {
    # accepts a name or an ObjectId; returns the ObjectId
    param([Parameter(Mandatory)] [string]$Group)
    if ($Group -match '^[0-9a-fA-F-]{36}$') { return $Group }
    $name = $Group -replace "'", "''"
    $g = @(Invoke-GraphGet -Uri "https://graph.microsoft.com/v1.0/groups?`$filter=displayName eq '$name'&`$select=id,displayName")
    if ($g.Count -eq 0) { throw "Group '$Group' not found." }
    if ($g.Count -gt 1) { throw "More than one group named '$Group'. Use the ObjectId in the configuration." }
    $g[0].id
}

# =====================================================================
#  DASHBOARD DATA
# =====================================================================
function Get-VersionSource {
    param($Cfg)
    if ($Cfg.Adobe.VersionSource -in 'Auto', 'Api', 'ReleaseNotes') { $Cfg.Adobe.VersionSource } else { 'Auto' }
}

function Get-AdobeVersions {
    param($Cfg, [string]$Override = "")
    Resolve-AdobeReaderVersion -Arch $Cfg.Adobe.Arch -Language $Cfg.Adobe.Language `
        -Source (Get-VersionSource $Cfg) -Override $Override
}

function Select-AdobeVersion {
    # Shows API x release notes and asks which version to use.
    # Enter = suggested version; typing another version checks that its MSP exists.
    # Returns the version text, or $null when cancelled.
    param($Cfg, [string]$Purpose = "use")

    Write-Host ""
    Write-Host "Adobe Reader versions:" -ForegroundColor Cyan
    $res = Get-AdobeVersions -Cfg $Cfg
    Show-AdobeVersionTable -Resolved $res -ShowUrl

    $default = $res.Text
    $prompt  = if ($default) { "Version to $Purpose [Enter = $default | type another version | 0 = cancel]" }
               else          { "Version to $Purpose [type a version, e.g. 26.003.22182 | 0 = cancel]" }
    $typed = (Read-Host $prompt).Trim()
    if ($typed -eq '0') { return $null }
    if (-not $typed) {
        if (-not $default) { Write-Host "No version available." -ForegroundColor Red; return $null }
        return $default
    }

    if (-not (ConvertTo-AdobeVersion $typed)) { Write-Host "Invalid format. Use e.g. 26.003.22182." -ForegroundColor Red; return $null }
    $msp = Get-AdobeMspInfo -Version $typed -Arch $Cfg.Adobe.Arch -Language $Cfg.Adobe.Language
    Write-Host "Checking $($msp.Url) ..." -ForegroundColor DarkGray
    if (-not (Test-AdobeMspAvailable -Url $msp.Url)) {
        Write-Host "The MSP for $typed does not exist on Adobe's server (yet). Nothing was changed." -ForegroundColor Red
        return $null
    }
    Write-Host "MSP found: $($msp.Name)" -ForegroundColor Green
    $typed
}

function Get-PackageInfo {
    param($Cfg, [string]$Latest)

    $suffix = "($($Cfg.Adobe.Arch) $($Cfg.Adobe.Language))"
    # Intune only supports a limited set of filters on mobileApps (startswith is rejected with 400),
    # so list the Win32 apps and filter by name on the client side.
    $uri = "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps?`$filter=isof('microsoft.graph.win32LobApp')"
    $apps = @(Invoke-GraphGet -Uri $uri | Where-Object { $_.displayName -like "$($Cfg.Package.Prefix)*" -and $_.displayName -like "* $suffix" })
    if (-not $apps) { return $null }

    $app = $apps | Sort-Object { try { [version]$_.displayVersion } catch { [version]'0.0' } } -Descending | Select-Object -First 1
    $assignments = @(Invoke-GraphGet -Uri "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps/$($app.id)/assignments")

    $rings = foreach ($a in $assignments) {
        $type = $a.target.'@odata.type'
        $target = switch ($type) {
            '#microsoft.graph.allDevicesAssignmentTarget'       { "All Devices" }
            '#microsoft.graph.allLicensedUsersAssignmentTarget' { "All Users" }
            '#microsoft.graph.exclusionGroupAssignmentTarget'   { "Excluded: " + (Get-GroupName $a.target.groupId) }
            '#microsoft.graph.groupAssignmentTarget'            { Get-GroupName $a.target.groupId }
            default                                             { $type }
        }
        $t = $a.settings.installTimeSettings
        [pscustomobject]@{
            Target    = $target
            Intent    = $a.intent
            Available = if ($t.startDateTime)    { ([datetime]$t.startDateTime).ToString("yyyy-MM-dd HH:mm") }    else { "immediately" }
            Deadline  = if ($t.deadlineDateTime) { ([datetime]$t.deadlineDateTime).ToString("yyyy-MM-dd HH:mm") } else { "immediately" }
        }
    }

    [pscustomobject]@{
        Name     = $app.displayName
        Version  = $app.displayVersion
        Created  = if ($app.createdDateTime) { ([datetime]$app.createdDateTime).ToString("yyyy-MM-dd") } else { "" }
        Current  = ($Latest -and $app.displayVersion -eq $Latest)
        Rings    = @($rings)
    }
}

function Get-RemediationInfo {
    param([string]$Name)
    if (-not $Name) { return $null }

    $scripts = @(Invoke-GraphGet -Uri "https://graph.microsoft.com/beta/deviceManagement/deviceHealthScripts?`$select=id,displayName")
    $s = $scripts | Where-Object { $_.displayName -eq $Name } | Select-Object -First 1
    if (-not $s) { return [pscustomobject]@{ Found = $false } }

    $r = Invoke-GraphGet -Uri "https://graph.microsoft.com/beta/deviceManagement/deviceHealthScripts/$($s.id)/runSummary"
    [pscustomobject]@{
        Found      = $true
        NoIssues   = $r.noIssueDetectedDeviceCount
        WithIssues = $r.issueDetectedDeviceCount
        Fixed      = $r.issueRemediatedDeviceCount
        Recurred   = $r.issueReoccurredDeviceCount
        Failed     = [int]$r.detectionScriptErrorDeviceCount + [int]$r.remediationScriptErrorDeviceCount
        Pending    = $r.detectionScriptPendingDeviceCount
    }
}

# =====================================================================
#  DASHBOARD
# =====================================================================
function Show-Dashboard {
    param($Cfg)

    Clear-Host
    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host "   Adobe Reader - Update lifecycle" -ForegroundColor Cyan
    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host ("Configuration : {0}" -f $Cfg.File) -ForegroundColor DarkGray
    Write-Host ("Installation  : {0} {1}" -f $Cfg.Adobe.Arch, $Cfg.Adobe.Language) -ForegroundColor DarkGray
    Write-Host ""

    Write-Host "Adobe versions:" -ForegroundColor Cyan
    $adobe = Get-AdobeVersions -Cfg $Cfg
    Show-AdobeVersionTable -Resolved $adobe
    Write-Host ""

    try {
        Connect-GraphRead
    } catch {
        Write-Host ("Graph sign-in failed: {0}" -f $_.Exception.Message) -ForegroundColor Red
        return
    }

    try {
        $pkg = Get-PackageInfo -Cfg $Cfg -Latest $adobe.Text
        if (-not $pkg) {
            Write-Host "Intune package       : none found" -ForegroundColor Yellow
        } else {
            $color = if ($pkg.Current) { "Green" } else { "Yellow" }
            $note  = if ($pkg.Current) { "" } elseif ($adobe.Text) { "  <- no package for version $($adobe.Text) yet (option 2)" } else { "" }
            Write-Host ("Intune package       : {0} - created {1}{2}" -f $pkg.Version, $pkg.Created, $note) -ForegroundColor $color
            if ($pkg.Rings) {
                foreach ($a in $pkg.Rings) {
                    Write-Host ("   {0,-35} {1,-9} available: {2,-16} deadline: {3}" -f $a.Target, $a.Intent, $a.Available, $a.Deadline)
                }
            } else {
                Write-Host "   (no assignments)" -ForegroundColor Yellow
            }
        }
    } catch {
        Write-Host ("Intune package       : unavailable - {0}" -f $_.Exception.Message) -ForegroundColor Red
    }

    try {
        $rem = Get-RemediationInfo -Name $Cfg.Remediation.Name
        if (-not $rem) {
            Write-Host "Remediation          : (set Remediation.Name in the configuration)" -ForegroundColor DarkGray
        } elseif (-not $rem.Found) {
            Write-Host ("Remediation          : '{0}' not found" -f $Cfg.Remediation.Name) -ForegroundColor Yellow
        } else {
            Write-Host ("Remediation          : {0} OK | {1} with issues | {2} fixed | {3} recurred | {4} failed | {5} pending" -f `
                $rem.NoIssues, $rem.WithIssues, $rem.Fixed, $rem.Recurred, $rem.Failed, $rem.Pending)
        }
    } catch {
        Write-Host ("Remediation          : unavailable - {0}" -f $_.Exception.Message) -ForegroundColor Red
    }
}

# =====================================================================
#  ACTIONS
# =====================================================================
function Confirm-Action {
    param([string]$Message)
    Write-Host ""
    Write-Host $Message -ForegroundColor Yellow
    (Read-Host "Type YES to continue") -eq "YES"
}

function Invoke-CreatePatchPackage {
    param($Cfg)

    $pilot = $Cfg.Rings.PilotGroup
    if (-not $pilot) {
        Write-Host "Set Rings.PilotGroup in the configuration before creating the package." -ForegroundColor Red
        return
    }

    Write-Host ""
    Write-Host "[1] Pilot only (ring 0) - recommended for the first run"
    $fleet = $Cfg.Rings.FleetGroup
    $fleetText = if (-not $fleet) { "Rings.FleetGroup NOT SET" } elseif ($fleet -eq 'AllDevices') { "All Devices" } else { $fleet }
    Write-Host ("[2] Pilot + fleet ({0} after {1} days, deadline +{2})" -f $fleetText, $Cfg.Rings.RingDelayDays, $Cfg.Rings.DeadlineDays)
    Write-Host "[3] Create the package only, without assignments"
    Write-Host "[0] Back"
    $op = Read-Host "Option"
    if ($op -notin '1', '2', '3') { return }
    if ($op -eq '2' -and -not $fleet) {
        Write-Host "Set Rings.FleetGroup (name or ObjectId of the group of your scope) in the configuration first." -ForegroundColor Red
        return
    }

    $ver = Select-AdobeVersion -Cfg $Cfg -Purpose "package"
    if (-not $ver) { Write-Host "Cancelled."; return }

    $params = @{
        Arch     = $Cfg.Adobe.Arch
        Language = $Cfg.Adobe.Language
        WorkDir  = $Cfg.Package.WorkDir
        Version  = $ver
    }
    if ($op -in '1', '2') {
        Connect-GraphRead
        $params.PilotGroupId  = Resolve-GroupId -Group $pilot
        $params.RingDelayDays = $Cfg.Rings.RingDelayDays
        $params.DeadlineDays  = $Cfg.Rings.DeadlineDays
        if ($op -eq '1') { $params.NoFleet = $true }
        if ($op -eq '2') {
            $params.FleetGroupId = if ($fleet -eq 'AllDevices') { 'AllDevices' } else { Resolve-GroupId -Group $fleet }
            if ($params.FleetGroupId -eq $params.PilotGroupId) {
                Write-Host "Rings.FleetGroup and Rings.PilotGroup must be different groups." -ForegroundColor Red
                return
            }
        }
    }

    $summary = switch ($op) {
        '1' { "Create the package $ver and assign it ONLY to the pilot group '$pilot'." }
        '2' { "Create the package $ver and assign it to the pilot '$pilot' and to the fleet group '$fleetText' starting in $($Cfg.Rings.RingDelayDays) days." }
        '3' { "Create the package $ver WITHOUT assignments." }
    }
    if (-not (Confirm-Action $summary)) { Write-Host "Cancelled."; return }

    & $Scripts.Patch @params
}

function Invoke-CreateFullPackage {
    param($Cfg)

    $c = $Cfg.FullPackage
    if (-not $c.SourceDir) {
        Write-Host "Set FullPackage.SourceDir (folder with AcroRead.msi and AcroRead.mst) in the configuration." -ForegroundColor Red
        return
    }

    $ver = Select-AdobeVersion -Cfg $Cfg -Purpose "package"
    if (-not $ver) { Write-Host "Cancelled."; return }

    $params = @{
        Version     = $ver
        SourceDir   = $c.SourceDir
        Language    = $Cfg.Adobe.Language
        ProductCode = $c.ProductCode
        WorkDir     = $Cfg.Package.WorkDir
    }
    if ($c.LogDir)    { $params.LogDir    = $c.LogDir }
    if ($c.MarkerKey) { $params.MarkerKey = $c.MarkerKey }

    $groups = @($c.TargetGroups | Where-Object { $_ })
    if ($groups) {
        Connect-GraphRead
        $params.TargetGroupIds = @($groups | ForEach-Object { Resolve-GroupId -Group $_ })
        $msg = "Create the FULL package $ver (baseline + MSP) and assign it as Required to: $($groups -join ', ')."
    } else {
        $msg = "Create the FULL package $ver (baseline + MSP) WITHOUT assignments."
    }
    if (-not (Confirm-Action $msg)) { Write-Host "Cancelled."; return }

    & $Scripts.Full @params
}

function Invoke-Report {
    param($Cfg, [bool]$Apply)

    $r = $Cfg.Report
    $group = $r.QueryGroup

    # show the configured groups with their names (the ID alone is hard to recognize)
    $show = {
        param([string]$Value)
        if (-not $Value) { return "(not set)" }
        if ($Value -notmatch '^[0-9a-fA-F-]{36}$') { return $Value }
        $name = Get-GroupName -Id $Value
        if ($name -and $name -ne $Value) { "$name ($Value)" } else { $Value }
    }
    try { Connect-GraphRead } catch { }
    Write-Host ""
    Write-Host ("Query group (default): {0}" -f (& $show $group)) -ForegroundColor Cyan
    Write-Host ("Outdated group:        {0}" -f (& $show $r.OutdatedGroup)) -ForegroundColor Cyan
    Write-Host ("Exceptions group:      {0}" -f (& $show $r.ExceptionsGroup)) -ForegroundColor Cyan
    $typed = Read-Host "Group to analyze (Enter = default, or type a name / ObjectId)"
    if ($typed) { $group = $typed }
    if (-not $group) { Write-Host "No group provided." -ForegroundColor Red; return }

    # devices below this version are "Outdated"
    $ver = Select-AdobeVersion -Cfg $Cfg -Purpose "compare against"
    if (-not $ver) { Write-Host "Cancelled."; return }

    $params = @{
        QueryGroup      = $group
        OutdatedGroup   = $r.OutdatedGroup
        ExceptionsGroup = $r.ExceptionsGroup
        Simulate        = (-not $Apply)
        RemoveCompliant = [bool]$r.RemoveCompliant
        PackagePrefix   = $Cfg.Package.Prefix
        StaleSyncDays   = [int]$r.StaleSyncDays
        InventorySource = $r.InventorySource
        OutputFolder    = $r.OutputFolder
        Version         = $ver
        Arch            = $Cfg.Adobe.Arch
        Language        = $Cfg.Adobe.Language
    }

    if ($Apply) {
        if (-not $r.OutdatedGroup -and -not $r.ExceptionsGroup) {
            Write-Host "No target group in the configuration: nothing to apply. Run the simulation instead." -ForegroundColor Yellow
            return
        }
        $targets = @($r.OutdatedGroup, $r.ExceptionsGroup | Where-Object { $_ }) -join " and "
        if (-not (Confirm-Action "Generate the report for '$group' against version $ver and CHANGE the groups: $targets.")) { Write-Host "Cancelled."; return }
    }

    & $Scripts.Report @params
}

function Show-Config {
    param($Cfg)
    Write-Host ""
    Write-Host "File: $($Cfg.File)" -ForegroundColor Cyan
    Get-Content -Path $Cfg.File | Where-Object { $_ -notmatch '^\s*#' -and $_.Trim() } | Out-Host
    if ($Cfg.File -notlike "*settings.local.psd1") {
        Write-Host ""
        Write-Host "Tip: copy it to config\settings.local.psd1 and fill in the groups there (excluded from Git)." -ForegroundColor Yellow
    }
    $op = Read-Host "Open in Notepad? (y/N)"
    if ($op -eq 'y') { notepad.exe $Cfg.File }
}

# =====================================================================
#  MENU LOOP
# =====================================================================
$cfg = Get-MenuConfig
Show-Dashboard -Cfg $cfg

while ($true) {
    Write-Host ""
    Write-Host "----------------------------------------------------------" -ForegroundColor DarkGray
    Write-Host "[1] Refresh dashboard"
    Write-Host "[2] Create patch package for the new version (rings)"
    Write-Host "[3] Group report (simulation)"
    Write-Host "[4] Group report and update groups (apply)"
    Write-Host "[5] Adobe versions (API x release notes)"
    Write-Host "[6] View/edit configuration"
    Write-Host "[7] Create full package (exceptions / new devices)"
    Write-Host "[0] Exit"
    $op = Read-Host "Option"

    try {
        switch ($op) {
            '1' { $cfg = Get-MenuConfig; Show-Dashboard -Cfg $cfg }
            '2' { Invoke-CreatePatchPackage -Cfg $cfg }
            '3' { Invoke-Report -Cfg $cfg -Apply $false }
            '4' { Invoke-Report -Cfg $cfg -Apply $true }
            '5' {
                Write-Host ""
                Write-Host ("Adobe Reader versions (mode {0}, {1} {2}):" -f (Get-VersionSource $cfg), $cfg.Adobe.Arch, $cfg.Adobe.Language) -ForegroundColor Cyan
                Show-AdobeVersionTable -Resolved (Get-AdobeVersions -Cfg $cfg) -ShowUrl
                Write-Host ""
                Write-Host "API = Reader Download Center (usually days behind a release)." -ForegroundColor DarkGray
                Write-Host "Release notes = Adobe page (day 0); used only when the MSP is already on the server." -ForegroundColor DarkGray
                Write-Host "Mode: Adobe.VersionSource in the configuration (Auto | Api | ReleaseNotes)." -ForegroundColor DarkGray
            }
            '6' { Show-Config -Cfg $cfg; $cfg = Get-MenuConfig }
            '7' { Invoke-CreateFullPackage -Cfg $cfg }
            '0' { return }
            default { Write-Host "Invalid option." -ForegroundColor Yellow }
        }
    } catch {
        Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
    }
}
