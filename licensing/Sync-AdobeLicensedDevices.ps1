<#
.SYNOPSIS
    Builds an Entra device group with the machines of the users who hold an Adobe Acrobat
    license, so they can be EXCLUDED from the Reader full package (which removes Acrobat).

.DESCRIPTION
    1. Reads the licensed users from a text file (one per line, next to this script):
         user@company.com   full UPN
         user               UPN prefix (matches "user@<any domain>") or mailNickname
         # comment          ignored
    2. For each user, finds their Windows devices in Intune:
         PrimaryUser  devices where the user is the primary user
         LoggedOn     devices where the user signed in within -LoggedOnDays
                      (the license follows the user, not the device)
    3. Shows the Adobe products detected on each device (Acrobat x Reader) for review.
    4. Adds the devices to an ASSIGNED group (only the missing ones). With -RemoveStale,
       also removes members that no longer belong to any listed user.
    5. Writes a CSV to <project>\reports\<yyyy-MM-dd>\LicensedDevices_<time>.csv

    Simulation by default: nothing is changed until -Simulate $false.
    Compatible with Windows PowerShell 5.1.

.EXAMPLE
    # Review only
    .\licensing\Sync-AdobeLicensedDevices.ps1 -Group "Adobe Acrobat - Licensed devices"

.EXAMPLE
    # Apply
    .\licensing\Sync-AdobeLicensedDevices.ps1 -Group "<group ObjectId>" -Simulate $false
#>
param(
    [Parameter(Mandatory)]
    [string]$Group,                          # name or ObjectId of the ASSIGNED device group
    [string]$UsersFile    = "",              # "" = licensed-users.txt next to this script
    [bool]$Simulate       = $true,           # $true = report only, no group change
    [bool]$IncludeLoggedOn = $true,          # $true = also devices where the user signed in recently
    [int]$LoggedOnDays    = 30,
    [bool]$RemoveStale    = $false,          # $true = remove members that no listed user uses anymore
    [string]$OutputFolder = ""               # "" = <project>\reports\<yyyy-MM-dd>
)

$ErrorActionPreference = "Stop"
$ProjectRoot = Split-Path $PSScriptRoot -Parent
if (-not $UsersFile)    { $UsersFile = Join-Path $PSScriptRoot "licensed-users.txt" }
if (-not $OutputFolder) { $OutputFolder = Join-Path $ProjectRoot ("reports\" + (Get-Date -Format "yyyy-MM-dd")) }

# =====================================================================
#  Graph helpers
# =====================================================================
function Invoke-GraphRetry {
    # One request; waits and retries on throttling / transient errors
    param([Parameter(Mandatory)] [string]$Uri, [string]$Method = "GET", [string]$Body, [int]$MaxAttempts = 6)
    for ($attempt = 1; ; $attempt++) {
        try {
            $p = @{ Method = $Method; Uri = $Uri; OutputType = "HashTable" }
            if ($Body) { $p.Body = $Body; $p.ContentType = "application/json" }
            return Invoke-MgGraphRequest @p
        } catch {
            $msg = "$($_.Exception.Message)"
            $code = 0; try { $code = [int]$_.Exception.Response.StatusCode } catch { }
            $transient = ($code -eq 429) -or ($code -ge 500) -or ($msg -match 'Too many retries|TooManyRequests|429|throttl|timed out|timeout|ServiceUnavailable')
            if (-not $transient -or $attempt -ge $MaxAttempts) { throw }
            $wait = [Math]::Min(30 * $attempt, 120)
            Write-Host "Graph throttled the request (attempt $attempt of $MaxAttempts). Waiting $wait s..." -ForegroundColor Yellow
            Start-Sleep -Seconds $wait
        }
    }
}

function Invoke-GraphPaged {
    param([Parameter(Mandatory)] [string]$Uri, [string]$Activity = "Reading from Graph")
    $items = [System.Collections.Generic.List[object]]::new()
    $page = 0
    while ($Uri) {
        $page++
        $r = Invoke-GraphRetry -Uri $Uri
        if ($r.value) { $items.AddRange([object[]]$r.value) }
        Write-Progress -Activity $Activity -Status ("page {0} | {1:N0} item(s)" -f $page, $items.Count)
        $Uri = $r.'@odata.nextLink'
    }
    Write-Progress -Activity $Activity -Completed
    $items
}

function Get-TargetGroup {
    param([Parameter(Mandatory)] [string]$Value)
    $sel = "`$select=id,displayName,groupTypes,onPremisesSyncEnabled"
    if ($Value -match '^[0-9a-fA-F-]{36}$') {
        $g = Invoke-GraphRetry -Uri "https://graph.microsoft.com/v1.0/groups/$Value`?$sel"
    } else {
        $name = $Value -replace "'", "''"
        $list = @(Invoke-GraphPaged -Uri "https://graph.microsoft.com/v1.0/groups?`$filter=displayName eq '$name'&$sel")
        if ($list.Count -eq 0) { throw "Group '$Value' not found." }
        if ($list.Count -gt 1) { throw "More than one group named '$Value'. Use the ObjectId." }
        $g = $list[0]
    }
    if ($g.groupTypes -contains 'DynamicMembership') { throw "Group '$($g.displayName)' is dynamic. Use an ASSIGNED group." }
    if ($g.onPremisesSyncEnabled) { throw "Group '$($g.displayName)' is synced from AD and cannot be changed through Graph." }
    $g
}

function Resolve-LicensedUser {
    # UPN, UPN prefix or mailNickname -> Entra user (or $null)
    param([Parameter(Mandatory)] [string]$Entry)
    $sel = "`$select=id,userPrincipalName,displayName"
    if ($Entry -match '@') {
        try { return Invoke-GraphRetry -Uri "https://graph.microsoft.com/v1.0/users/$([uri]::EscapeDataString($Entry))?$sel" }
        catch { return $null }
    }
    $e = $Entry -replace "'", "''"
    $found = @(Invoke-GraphPaged -Uri "https://graph.microsoft.com/v1.0/users?`$filter=startswith(userPrincipalName,'$e@')&$sel")
    if ($found.Count -eq 0) {
        $found = @(Invoke-GraphPaged -Uri "https://graph.microsoft.com/v1.0/users?`$filter=mailNickname eq '$e'&$sel")
    }
    if ($found.Count -gt 1) {
        Write-Host "  '$Entry' matches more than one user ($(@($found | ForEach-Object { $_.userPrincipalName }) -join ', ')). Use the full UPN." -ForegroundColor Yellow
        return $null
    }
    if ($found.Count -eq 1) { return $found[0] }
    $null
}

# =====================================================================
#  Execution
# =====================================================================
if (-not (Test-Path $UsersFile)) {
    throw "Users file not found: $UsersFile`nCreate it with one user per line (see licensed-users.example.txt)."
}
$entries = @(Get-Content -Path $UsersFile -Encoding UTF8 |
    ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') } | Select-Object -Unique)
if (-not $entries) { throw "No users in $UsersFile." }
Write-Host "Licensed users listed: $($entries.Count)" -ForegroundColor Cyan

$scopes = @("User.Read.All", "DeviceManagementManagedDevices.Read.All", "Device.Read.All",
            $(if ($Simulate) { "GroupMember.Read.All" } else { "GroupMember.ReadWrite.All" }))
$ctx = Get-MgContext
if (-not $ctx -or @($scopes | Where-Object { $ctx.Scopes -notcontains $_ })) { Connect-MgGraph -Scopes $scopes -NoWelcome }
Write-Host "Connected to Graph as $((Get-MgContext).Account)" -ForegroundColor Green

$target = Get-TargetGroup -Value $Group
Write-Host "Target group: $($target.displayName) ($($target.id))" -ForegroundColor Cyan

# ---- 1) Users ----
$users = @{}      # userId -> user
$rows  = [System.Collections.Generic.List[object]]::new()
foreach ($e in $entries) {
    $u = Resolve-LicensedUser -Entry $e
    if ($u) {
        $users[$u.id] = $u
    } else {
        Write-Host "  User not found: $e" -ForegroundColor Yellow
        $rows.Add([pscustomobject]@{ ListedAs = $e; User = ""; Device = ""; Source = "USER NOT FOUND"; LastSync = ""; LastLogon = ""; AdobeApps = ""; EntraObjectId = ""; Action = "" })
    }
}
Write-Host "Users resolved: $($users.Count) of $($entries.Count)" -ForegroundColor Green

# ---- 2) Devices per user ----
# key = Intune device id -> @{ Device; Users (list); Sources (set); LastLogon }
$devices = @{}
function Add-Found {
    param($Dev, $User, [string]$Source, $LastLogon)
    if ("$($Dev.operatingSystem)" -and "$($Dev.operatingSystem)" -notmatch 'Windows') { return }
    $k = "$($Dev.id)"
    if (-not $devices.ContainsKey($k)) {
        $devices[$k] = @{ Device = $Dev; Users = [System.Collections.Generic.List[string]]::new(); Sources = @{}; LastLogon = $null }
    }
    if (-not $devices[$k].Users.Contains($User.userPrincipalName)) { $devices[$k].Users.Add($User.userPrincipalName) }
    $devices[$k].Sources[$Source] = $true
    if ($LastLogon) { $devices[$k].LastLogon = $LastLogon }
}

$devSel = "id,deviceName,azureADDeviceId,userPrincipalName,lastSyncDateTime,operatingSystem"
foreach ($u in $users.Values) {
    $list = @(Invoke-GraphPaged -Uri "https://graph.microsoft.com/v1.0/users/$($u.id)/managedDevices?`$select=$devSel" -Activity "Devices of $($u.userPrincipalName)")
    foreach ($d in $list) { Add-Found -Dev $d -User $u -Source "PrimaryUser" }
}
Write-Host "Devices by primary user: $($devices.Count)"

if ($IncludeLoggedOn) {
    # usersLoggedOn is only on the beta endpoint and cannot be filtered server-side:
    # reads the Windows devices once (a few dozen pages) and matches locally
    Write-Host "Reading recent sign-ins on Windows devices (usersLoggedOn)..."
    try {
        $limit = (Get-Date).AddDays(-$LoggedOnDays)
        $uri = "https://graph.microsoft.com/beta/deviceManagement/managedDevices?`$filter=operatingSystem eq 'Windows'&`$select=$devSel,usersLoggedOn&`$top=1000"
        foreach ($d in (Invoke-GraphPaged -Uri $uri -Activity "Windows devices (sign-ins)")) {
            foreach ($l in @($d.usersLoggedOn)) {
                if (-not $l -or -not $users.ContainsKey("$($l.userId)")) { continue }
                $when = $null; try { $when = [datetime]$l.lastLogOnDateTime } catch { }
                if ($when -and $when -lt $limit) { continue }
                Add-Found -Dev $d -User $users["$($l.userId)"] -Source "LoggedOn" -LastLogon $when
            }
        }
        Write-Host "Devices including recent sign-ins: $($devices.Count)"
    } catch {
        Write-Host "Unable to read usersLoggedOn ($($_.Exception.Message)). Using primary user only." -ForegroundColor Yellow
    }
}

# ---- 3) Entra object + Adobe products of each device ----
$entraIds = @{}     # Intune id -> Entra object id
$i = 0
foreach ($k in @($devices.Keys)) {
    $i++
    $d = $devices[$k].Device
    Write-Progress -Activity "Checking devices" -Status "$i of $($devices.Count): $($d.deviceName)" -PercentComplete ([int]($i / [Math]::Max($devices.Count, 1) * 100))
    if ($d.azureADDeviceId -and $d.azureADDeviceId -ne '00000000-0000-0000-0000-000000000000') {
        $e = @(Invoke-GraphPaged -Uri "https://graph.microsoft.com/v1.0/devices?`$filter=deviceId eq '$($d.azureADDeviceId)'&`$select=id")
        if ($e.Count -ge 1) { $entraIds[$k] = $e[0].id }
    }
    $apps = ""
    try {
        $det = @(Invoke-GraphPaged -Uri "https://graph.microsoft.com/beta/deviceManagement/managedDevices/$k/detectedApps?`$select=displayName,version")
        $apps = (@($det | Where-Object { $_.displayName -match 'Adobe Acrobat' } |
                  ForEach-Object { "$($_.displayName) $($_.version)" }) -join "; ")
    } catch { $apps = "(unavailable)" }
    $devices[$k].Apps = $apps
}
Write-Progress -Activity "Checking devices" -Completed

# ---- 4) Group membership ----
$members = @{}
foreach ($m in (Invoke-GraphPaged -Uri "https://graph.microsoft.com/v1.0/groups/$($target.id)/members/microsoft.graph.device?`$select=id,displayName&`$top=999")) {
    $members["$($m.id)"] = $m.displayName
}
$wanted = @{}
foreach ($k in $entraIds.Keys) { $wanted[$entraIds[$k]] = $true }

$toAdd    = @($wanted.Keys | Where-Object { -not $members.ContainsKey($_) })
$toRemove = if ($RemoveStale) { @($members.Keys | Where-Object { -not $wanted.ContainsKey($_) }) } else { @() }

foreach ($k in $devices.Keys) {
    $x = $devices[$k]; $d = $x.Device
    $oid = $entraIds[$k]
    $action = if (-not $oid) { "NO ENTRA OBJECT" } elseif ($toAdd -contains $oid) { "ADD" } else { "already member" }
    $rows.Add([pscustomobject]@{
        ListedAs      = ($x.Users -join "; ")
        User          = ($x.Users -join "; ")
        Device        = $d.deviceName
        Source        = (@($x.Sources.Keys | Sort-Object) -join "+")
        LastSync      = $(try { ([datetime]$d.lastSyncDateTime).ToString("yyyy-MM-dd") } catch { "" })
        LastLogon     = $(if ($x.LastLogon) { $x.LastLogon.ToString("yyyy-MM-dd") } else { "" })
        AdobeApps     = $x.Apps
        EntraObjectId = $oid
        Action        = $action
    })
}
foreach ($oid in $toRemove) {
    $rows.Add([pscustomobject]@{ ListedAs = ""; User = ""; Device = $members[$oid]; Source = "no listed user"; LastSync = ""; LastLogon = ""; AdobeApps = ""; EntraObjectId = $oid; Action = "REMOVE" })
}

# ---- 5) Output ----
New-Item -ItemType Directory -Path $OutputFolder -Force | Out-Null
$csv = Join-Path $OutputFolder ("LicensedDevices_{0}.csv" -f (Get-Date -Format "HHmmss"))
$rows | Export-Csv -Path $csv -NoTypeInformation -Encoding UTF8 -Delimiter ';'

$rows | Where-Object { $_.Device } | Sort-Object User, Device |
    Format-Table User, Device, Source, LastSync, AdobeApps, Action -AutoSize | Out-Host
Write-Host ("Devices found: {0} | to add: {1} | to remove: {2} | users not found: {3}" -f `
    $devices.Count, $toAdd.Count, $toRemove.Count, ($entries.Count - $users.Count)) -ForegroundColor Cyan
Write-Host "CSV: $csv" -ForegroundColor Green

if ($Simulate) {
    Write-Host "SIMULATION - the group was not changed. Run again with -Simulate `$false to apply." -ForegroundColor Yellow
    return
}

$errors = 0
foreach ($oid in $toAdd) {
    try {
        $body = @{ "@odata.id" = "https://graph.microsoft.com/v1.0/directoryObjects/$oid" } | ConvertTo-Json
        Invoke-GraphRetry -Method POST -Uri "https://graph.microsoft.com/v1.0/groups/$($target.id)/members/`$ref" -Body $body | Out-Null
    } catch {
        if ("$($_.Exception.Message)" -notmatch 'already exist') { $errors++; Write-Host "  Add failed $oid : $($_.Exception.Message)" -ForegroundColor Red }
    }
}
foreach ($oid in $toRemove) {
    try {
        Invoke-GraphRetry -Method DELETE -Uri "https://graph.microsoft.com/v1.0/groups/$($target.id)/members/$oid/`$ref" | Out-Null
    } catch { $errors++; Write-Host "  Remove failed $oid : $($_.Exception.Message)" -ForegroundColor Red }
}
Write-Host ("Group updated: +{0} / -{1} | errors: {2}" -f $toAdd.Count, $toRemove.Count, $errors) -ForegroundColor $(if ($errors) { "Yellow" } else { "Green" })
