<#
.SYNOPSIS
    Builds an Entra device group with the machines of the users who hold an Adobe Acrobat
    license, so they can be EXCLUDED from the Reader full package (which removes Acrobat).

.DESCRIPTION
    1. Licensed users:
         -UsersGroup   an Entra USER group, the source of truth (nested groups included).
                       If licensed-users.txt exists, its users are ADDED to this group first
                       (only added, never removed), then the group members are used.
         Without -UsersGroup, only the text file is used.
         Text file (next to this script, one per line):
           user@company.com   full UPN
           user               UPN prefix (matches "user@<any domain>") or mailNickname
           # comment          ignored
    2. Reads the Windows devices of the tenant once and matches them locally:
         PrimaryUser  devices where the user is the primary user
         LoggedOn     devices where the user signed in within -LoggedOnDays
                      (the license follows the user, not the device)
       Users without devices (guests included) are reported as NO DEVICE FOUND.
    3. Shows the Adobe products detected on each device (Acrobat x Reader) for review.
    4. Adds the devices to an ASSIGNED group (only the missing ones). With -RemoveStale,
       also removes members that no longer belong to any listed user.
    5. Writes a CSV to <project>\reports\<yyyy-MM-dd>\LicensedDevices_<time>.csv

    Simulation by default: nothing is changed until -Simulate $false.
    Without -Group, opens an interactive menu (groups and options are remembered in
    licensing.settings.json next to this script, which is not versioned).
    Compatible with Windows PowerShell 5.1.

.EXAMPLE
    # Interactive menu
    .\licensing\Sync-AdobeLicensedDevices.ps1

.EXAMPLE
    # Review only, users from an Entra user group
    .\licensing\Sync-AdobeLicensedDevices.ps1 -UsersGroup "<users group ObjectId>" -Group "<devices group ObjectId>"

.EXAMPLE
    # Review only, users from licensed-users.txt
    .\licensing\Sync-AdobeLicensedDevices.ps1 -Group "<devices group ObjectId>"

.EXAMPLE
    # Apply
    .\licensing\Sync-AdobeLicensedDevices.ps1 -Group "<group ObjectId>" -Simulate $false
#>
param(
    [string]$Group        = "",              # ObjectId of the ASSIGNED device group ("" = menu)
    [string]$UsersGroup   = "",              # ObjectId of the USER group with the licensed users
    [string]$UsersFile    = "",              # used only without -UsersGroup. "" = licensed-users.txt next to this script
    [bool]$Simulate       = $true,           # $true = report only, no group change
    [bool]$IncludeLoggedOn = $true,          # $true = also devices where the user signed in recently
    [int]$LoggedOnDays    = 30,
    [bool]$RemoveStale    = $false,          # $true = remove members that no listed user uses anymore
    [string]$OutputFolder = "",              # "" = <project>\reports\<yyyy-MM-dd>
    [string]$TenantId     = ""               # tenant ID or domain ("" = the account chosen at sign-in)
)

$ErrorActionPreference = "Stop"
$script:Clock = [System.Diagnostics.Stopwatch]::new()
$script:LastCsv = $null
function Write-Step {
    param([string]$Message)
    Write-Host ("[{0}] {1}" -f $script:Clock.Elapsed.ToString("hh\:mm\:ss"), $Message) -ForegroundColor DarkCyan
}
$ProjectRoot = Split-Path $PSScriptRoot -Parent
if (-not $UsersFile)    { $UsersFile = Join-Path $PSScriptRoot "licensed-users.txt" }
if (-not $OutputFolder) { $OutputFolder = Join-Path $ProjectRoot ("reports\" + (Get-Date -Format "yyyy-MM-dd")) }

# =====================================================================
#  Graph helpers
# =====================================================================
function Invoke-GraphRetry {
    # One request; waits and retries on throttling / transient errors
    param([Parameter(Mandatory)] [string]$Uri, [string]$Method = "GET", [string]$Body, [hashtable]$Headers, [int]$MaxAttempts = 6)
    for ($attempt = 1; ; $attempt++) {
        try {
            $p = @{ Method = $Method; Uri = $Uri; OutputType = "HashTable" }
            if ($Body) { $p.Body = $Body; $p.ContentType = "application/json" }
            if ($Headers) { $p.Headers = $Headers }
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

function Test-GroupId {
    param([string]$Value)
    $Value -match '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
}

function Get-GroupByValue {
    # ObjectId -> group (groups are always referenced by ObjectId)
    param([Parameter(Mandatory)] [string]$Value)
    $Value = $Value.Trim()
    if (-not (Test-GroupId $Value)) { throw "'$Value' is not a group ObjectId. Copy the Object ID from the group overview in Entra." }
    try {
        Invoke-GraphRetry -Uri "https://graph.microsoft.com/v1.0/groups/$Value`?`$select=id,displayName,groupTypes,onPremisesSyncEnabled"
    } catch {
        throw "Group $Value not found or not readable: $($_.Exception.Message)"
    }
}

function Get-TargetGroup {
    # ObjectId -> group that the script can write to (assigned, cloud-only)
    param([Parameter(Mandatory)] [string]$Value)
    $g = Get-GroupByValue -Value $Value
    if ($g.groupTypes -contains 'DynamicMembership') { throw "Group '$($g.displayName)' is dynamic. Use an ASSIGNED group." }
    if ($g.onPremisesSyncEnabled) { throw "Group '$($g.displayName)' is synced from AD and cannot be changed through Graph." }
    $g
}

function Find-Users {
    # One user query; returns the matches ($null on error, with the reason in $script:LookupError)
    param([Parameter(Mandatory)] [string]$Filter, [switch]$Advanced)
    $sel = "id,userPrincipalName,displayName,mail"
    $uri = "https://graph.microsoft.com/v1.0/users?`$filter=$([uri]::EscapeDataString($Filter))&`$select=$sel"
    $h = $null
    if ($Advanced) { $uri += "&`$count=true"; $h = @{ ConsistencyLevel = "eventual" } }
    try {
        $r = Invoke-GraphRetry -Uri $uri -Headers $h
        return ,@($r.value)
    } catch {
        $script:LookupError = "$($_.Exception.Message)"
        return $null
    }
}

function Resolve-LicensedUser {
    # Accepts what the license team usually has: UPN, e-mail, alias, login or display name.
    # Tries, in order, until exactly one user matches:
    #   with "@": UPN -> mail -> proxyAddresses (aliases) -> otherMails
    #   without : UPN prefix -> mailNickname -> onPremisesSamAccountName -> displayName
    # Returns @{ User; By } or $null (the reason is written on screen).
    param([Parameter(Mandatory)] [string]$Entry)
    $v = ($Entry -replace '[​-‍﻿]', '').Trim()   # invisible characters from Excel / Teams copies
    $q = $v -replace "'", "''"
    $script:LookupError = $null

    if ($v -match '@') {
        try {
            $u = Invoke-GraphRetry -Uri "https://graph.microsoft.com/v1.0/users/$([uri]::EscapeDataString($v))?`$select=id,userPrincipalName,displayName,mail"
            if ($u) { return @{ User = $u; By = "UPN" } }
        } catch {
            if ("$($_.Exception.Message)" -notmatch '404|NotFound|does not exist') { $script:LookupError = "$($_.Exception.Message)" }
        }
        $tries = @(
            @{ By = "mail";           F = "mail eq '$q'";                         A = $false },
            @{ By = "proxyAddresses"; F = "proxyAddresses/any(p:p eq 'smtp:$q')"; A = $true  },
            @{ By = "otherMails";     F = "otherMails/any(m:m eq '$q')";          A = $true  }
        )
    } else {
        $tries = @(
            @{ By = "UPN prefix";               F = "startswith(userPrincipalName,'$q@')"; A = $false },
            @{ By = "mailNickname";             F = "mailNickname eq '$q'";                A = $false },
            @{ By = "onPremisesSamAccountName"; F = "onPremisesSamAccountName eq '$q'";    A = $true  },
            @{ By = "displayName";              F = "displayName eq '$q'";                 A = $false }
        )
    }

    foreach ($t in $tries) {
        $found = Find-Users -Filter $t.F -Advanced:$t.A
        if ($null -eq $found) { continue }
        if ($found.Count -eq 1) { return @{ User = $found[0]; By = $t.By } }
        if ($found.Count -gt 1) {
            Write-Host "  '$v' matches $($found.Count) users by $($t.By): $(@($found | ForEach-Object { $_.userPrincipalName }) -join ', '). Use the UPN." -ForegroundColor Yellow
            return $null
        }
    }
    $why = if ($script:LookupError) { " (last error: $script:LookupError)" } else { " (no match by: $(@($tries | ForEach-Object { $_.By }) -join ', '))" }
    Write-Host "  User not found: '$v'$why" -ForegroundColor Yellow
    $null
}

# =====================================================================
#  Sync (one run with the current values of the parameters)
# =====================================================================
function Connect-LicensingGraph {
    # -Force: signs out first, so the account picker shows up (another account / tenant)
    param([switch]$Write, [switch]$Force)
    $scopes = @("User.Read.All", "DeviceManagementManagedDevices.Read.All", "Device.Read.All",
                $(if ($Write) { "GroupMember.ReadWrite.All" } else { "GroupMember.Read.All" }))
    $ctx = Get-MgContext
    $otherTenant = $ctx -and $script:TenantId -and (Test-GroupId $script:TenantId) -and ($ctx.TenantId -ne $script:TenantId)
    if ($Force -or $otherTenant) {
        try { Disconnect-MgGraph -ErrorAction SilentlyContinue | Out-Null } catch { }
        $ctx = $null
    }
    if (-not $ctx -or @($scopes | Where-Object { $ctx.Scopes -notcontains $_ })) {
        $p = @{ Scopes = $scopes; NoWelcome = $true }
        if ($script:TenantId) { $p.TenantId = $script:TenantId }
        Connect-MgGraph @p
    }
    $ctx = Get-MgContext
    $script:TenantId = "$($ctx.TenantId)"       # keep the GUID, even if a domain was typed
    Write-Host "Connected to Graph as $($ctx.Account) (tenant $($ctx.TenantId))" -ForegroundColor Green
}

function Invoke-LicensedSync {
    $script:Clock.Restart()
    $entries = @()
    if (Test-Path $UsersFile) {
        $entries = @(Get-Content -Path $UsersFile -Encoding UTF8 |
            ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') } | Select-Object -Unique)
        Write-Host "Users listed in the file: $($entries.Count) ($UsersFile)" -ForegroundColor Cyan
    } elseif (-not $UsersGroup) {
        throw "Users file not found: $UsersFile`nUse -UsersGroup, or create the file with one user per line (see licensed-users.example.txt)."
    }
    if (-not $UsersGroup -and -not $entries) { throw "No users in $UsersFile." }

    Connect-LicensingGraph -Write:(-not $Simulate)

    Write-Step "Checking the groups..."
    $target = Get-TargetGroup -Value $Group
    Write-Host "Target group: $($target.displayName) ($($target.id))" -ForegroundColor Cyan

    # ---- 1) Users ----
    Write-Step "Reading the licensed users..."
    $users = @{}      # userId -> user
    $rows  = [System.Collections.Generic.List[object]]::new()
    function Resolve-FileEntries {
        # file lines -> users (adds a "not found" row for each miss)
        $resolved = @{}
        foreach ($e in $entries) {
            $m = Resolve-LicensedUser -Entry $e
            if ($m) {
                $resolved["$($m.User.id)"] = $m.User
                if ($m.By -ne "UPN") { Write-Host "  $e -> $($m.User.userPrincipalName) (found by $($m.By))" -ForegroundColor DarkGray }
            } else {
                $rows.Add([pscustomobject]@{ ListedAs = $e; User = ""; Device = ""; Source = "USER NOT FOUND"; LastSync = ""; LastLogon = ""; AdobeApps = ""; EntraObjectId = ""; Action = "" })
            }
        }
        $resolved
    }

    if ($UsersGroup) {
        $src = Get-GroupByValue -Value $UsersGroup
        Write-Host "Licensed users group: $($src.displayName) ($($src.id))" -ForegroundColor Cyan
        if ($src.id -eq $target.id) { throw "-UsersGroup and -Group must be different groups (users group x devices group)." }

        # current members (source of truth)
        $list = @(Invoke-GraphPaged -Uri "https://graph.microsoft.com/v1.0/groups/$($src.id)/transitiveMembers/microsoft.graph.user?`$select=id,userPrincipalName,displayName&`$top=999" -Activity "Licensed users")
        foreach ($u in $list) { $users["$($u.id)"] = $u }
        Write-Host "Users already in the group: $($users.Count)"

        # 1a) file -> user group (add only)
        if ($entries) {
            $fromFile = Resolve-FileEntries
            $newUsers = @($fromFile.Values | Where-Object { -not $users.ContainsKey("$($_.id)") })
            if ($newUsers) {
                Write-Host "Users from the file NOT in the group yet: $($newUsers.Count)" -ForegroundColor Cyan
                $newUsers | ForEach-Object { Write-Host "  + $($_.userPrincipalName)" }
                if ($Simulate) {
                    Write-Host "  (simulation: they would be added to '$($src.displayName)')" -ForegroundColor Yellow
                } else {
                    if ($src.groupTypes -contains 'DynamicMembership') { throw "Users group '$($src.displayName)' is dynamic: users cannot be added to it." }
                    if ($src.onPremisesSyncEnabled) { throw "Users group '$($src.displayName)' is synced from AD: add the users there." }
                    foreach ($u in $newUsers) {
                        try {
                            $body = @{ "@odata.id" = "https://graph.microsoft.com/v1.0/directoryObjects/$($u.id)" } | ConvertTo-Json
                            Invoke-GraphRetry -Method POST -Uri "https://graph.microsoft.com/v1.0/groups/$($src.id)/members/`$ref" -Body $body | Out-Null
                            Write-Host "  Added to the users group: $($u.userPrincipalName)" -ForegroundColor Green
                        } catch {
                            if ("$($_.Exception.Message)" -notmatch 'already exist') { Write-Host "  Failed to add $($u.userPrincipalName): $($_.Exception.Message)" -ForegroundColor Red }
                        }
                    }
                }
                # the devices of these users are included in this run too (also in simulation)
                foreach ($u in $newUsers) { $users["$($u.id)"] = $u }
            } else {
                Write-Host "All users from the file are already in the group." -ForegroundColor Green
            }
        }
        if ($users.Count -eq 0) { throw "The group '$($src.displayName)' has no users and the file added none." }
        $entries = @($users.Values | ForEach-Object { $_.userPrincipalName })
    } else {
        $users = Resolve-FileEntries
    }
    Write-Host "Users resolved: $($users.Count) of $($entries.Count)" -ForegroundColor Green
    if ($users.Count -eq 0) { throw "No licensed user resolved." }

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

    # One pass over the Windows devices of the tenant, matched locally:
    #   PrimaryUser = userId of the device | LoggedOn = usersLoggedOn within -LoggedOnDays
    # (no per-user call: users without Intune devices, guests included, return 404 there)
    $devSel = "id,deviceName,azureADDeviceId,userPrincipalName,userId,lastSyncDateTime,operatingSystem"
    $limit  = (Get-Date).AddDays(-$LoggedOnDays)
    $all    = $null
    if ($IncludeLoggedOn) {
        Write-Step "Reading the Windows devices with primary user and recent sign-ins (a few minutes on large tenants)..."
        try {
            $all = @(Invoke-GraphPaged -Activity "Windows devices" -Uri "https://graph.microsoft.com/beta/deviceManagement/managedDevices?`$filter=operatingSystem eq 'Windows'&`$select=$devSel,usersLoggedOn&`$top=1000")
        } catch {
            Write-Host "Unable to read usersLoggedOn ($($_.Exception.Message)). Using primary user only." -ForegroundColor Yellow
        }
    }
    if ($null -eq $all) {
        Write-Step "Reading the Windows devices with primary user..."
        $all = @(Invoke-GraphPaged -Activity "Windows devices" -Uri "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?`$filter=operatingSystem eq 'Windows'&`$select=$devSel&`$top=1000")
    }
    Write-Host ("Windows devices read: {0:N0}" -f $all.Count)

    foreach ($d in $all) {
        $primary = "$($d.userId)"
        if ($primary -and $users.ContainsKey($primary)) { Add-Found -Dev $d -User $users[$primary] -Source "PrimaryUser" }
        foreach ($l in @($d.usersLoggedOn)) {
            if (-not $l -or -not $users.ContainsKey("$($l.userId)")) { continue }
            $when = $null; try { $when = [datetime]$l.lastLogOnDateTime } catch { }
            if ($when -and $when -lt $limit) { continue }
            Add-Found -Dev $d -User $users["$($l.userId)"] -Source "LoggedOn" -LastLogon $when
        }
    }
    Write-Host "Devices of licensed users: $($devices.Count)" -ForegroundColor Green

    # licensed users with no device found are NOT protected: report them
    $covered = @{}
    foreach ($x in $devices.Values) { foreach ($upn in $x.Users) { $covered[$upn] = $true } }
    $noDevice = @($users.Values | Where-Object { -not $covered.ContainsKey("$($_.userPrincipalName)") })
    foreach ($u in $noDevice) {
        Write-Host "  No Windows device found for $($u.userPrincipalName) (not protected)" -ForegroundColor Yellow
        $rows.Add([pscustomobject]@{ ListedAs = $u.userPrincipalName; User = $u.userPrincipalName; Device = ""; Source = "NO DEVICE FOUND"; LastSync = ""; LastLogon = ""; AdobeApps = ""; EntraObjectId = ""; Action = "" })
    }

    # ---- 3) Entra object + Adobe products of each device ----
    Write-Step "Checking each device (Entra object and Adobe products)..."
    $entraIds = @{}     # Intune id -> Entra object id
    $i = 0
    foreach ($k in @($devices.Keys)) {
        $i++
        $d = $devices[$k].Device
        Write-Progress -Activity "Checking devices" -Status "$i of $($devices.Count): $($d.deviceName)" -PercentComplete ([int]($i / [Math]::Max($devices.Count, 1) * 100))
        if ($d.azureADDeviceId -and $d.azureADDeviceId -ne '00000000-0000-0000-0000-000000000000') {
            try {
                $e = @(Invoke-GraphPaged -Uri "https://graph.microsoft.com/v1.0/devices?`$filter=deviceId eq '$($d.azureADDeviceId)'&`$select=id")
                if ($e.Count -ge 1) { $entraIds[$k] = $e[0].id }
            } catch {
                Write-Host "  Unable to read the Entra object of $($d.deviceName): $($_.Exception.Message)" -ForegroundColor Yellow
            }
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
    Write-Step "Comparing with the devices group..."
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
    $script:LastCsv = $csv

    $rows | Where-Object { $_.Device } | Sort-Object User, Device |
        Format-Table User, Device, Source, LastSync, AdobeApps, Action -AutoSize | Out-Host
    Write-Host ("Users: {0} | without device: {1} | not found: {2} | devices found: {3} | to add: {4} | to remove: {5}" -f `
        $users.Count, $noDevice.Count, @($rows | Where-Object { $_.Source -eq 'USER NOT FOUND' }).Count, $devices.Count, $toAdd.Count, $toRemove.Count) -ForegroundColor Cyan
    Write-Host "CSV: $csv" -ForegroundColor Green

    if ($Simulate) {
        Write-Host "SIMULATION - the group was not changed. Run again with -Simulate `$false to apply." -ForegroundColor Yellow
        return
    }

    Write-Step "Updating the devices group..."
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
    Write-Step "Finished."

}

# =====================================================================
#  Entry point: parameters -> one run | no -Group -> menu
# =====================================================================
if ($Group) {
    Write-Host "Sign in to Microsoft Graph (choose the account)..." -ForegroundColor Cyan
    Connect-LicensingGraph -Force -Write:(-not $Simulate)
    Invoke-LicensedSync
    return
}

# Settings (local file, not versioned):
#   options       global
#   groups        per signed-in ACCOUNT + TENANT (an ObjectId only exists in one tenant)
#   profile key   SHA-256 of "account|tenant": neither the account nor the tenant ID is
#                 written in plain text
$settingsPath = Join-Path $PSScriptRoot "licensing.settings.json"
function Get-ProfileKey {
    $ctx = Get-MgContext
    if (-not $ctx) { return $null }
    $text  = ("{0}|{1}" -f $ctx.Account, $ctx.TenantId).ToLowerInvariant()
    $sha   = [System.Security.Cryptography.SHA256]::Create()
    try   { $bytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($text)) }
    finally { $sha.Dispose() }
    (($bytes | ForEach-Object { $_.ToString("x2") }) -join "").Substring(0, 16)
}
$script:TenantGroups = @{}
$legacyGroups = $null
if (Test-Path $settingsPath) {
    try {
        $saved = Get-Content -Path $settingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -ne $saved.IncludeLoggedOn) { $IncludeLoggedOn = [bool]$saved.IncludeLoggedOn }
        if ($saved.LoggedOnDays)              { $LoggedOnDays = [int]$saved.LoggedOnDays }
        if ($null -ne $saved.RemoveStale)     { $RemoveStale = [bool]$saved.RemoveStale }
        if ($saved.Profiles) {
            foreach ($t in $saved.Profiles.PSObject.Properties) {
                $script:TenantGroups[$t.Name] = @{ UsersGroup = "$($t.Value.UsersGroup)"; Group = "$($t.Value.Group)" }
            }
        } elseif ($saved.Tenants) {
            # previous format (per tenant ID, in plain text): applied to the first account signed in
            $first = @($saved.Tenants.PSObject.Properties)[0]
            if ($first) { $legacyGroups = @{ UsersGroup = "$($first.Value.UsersGroup)"; Group = "$($first.Value.Group)" } }
        } elseif ((Test-GroupId "$($saved.UsersGroup)") -or (Test-GroupId "$($saved.Group)")) {
            # first format (no tenant): applied to the first account signed in
            $legacyGroups = @{ UsersGroup = "$($saved.UsersGroup)"; Group = "$($saved.Group)" }
        }
    } catch { Write-Host "Unable to read $settingsPath - starting with defaults." -ForegroundColor Yellow }
}

function Save-MenuSettings {
    $key = Get-ProfileKey
    if ($key) {
        $script:TenantGroups[$key] = @{ UsersGroup = $script:UsersGroup; Group = $script:Group }
    }
    @{
        IncludeLoggedOn = $script:IncludeLoggedOn; LoggedOnDays = $script:LoggedOnDays; RemoveStale = $script:RemoveStale
        Profiles        = $script:TenantGroups
    } | ConvertTo-Json -Depth 4 | Set-Content -Path $settingsPath -Encoding UTF8
}

function Use-TenantGroups {
    # loads the groups saved for the connected tenant (parameters given on the command line win)
    param([switch]$Reset)
    $key = Get-ProfileKey
    $g = if ($key) { $script:TenantGroups[$key] } else { $null }
    if (-not $g -and $legacyGroups) { $g = $legacyGroups; $script:legacyGroups = $null }
    if ($Reset) { $script:UsersGroup = ""; $script:Group = "" }
    if ($g) {
        if (-not $script:UsersGroup -and (Test-GroupId $g.UsersGroup)) { $script:UsersGroup = $g.UsersGroup }
        if (-not $script:Group -and (Test-GroupId $g.Group))           { $script:Group = $g.Group }
    }
}

# group names shown next to the ObjectId
$script:GroupNames = @{}
function Get-GroupLabel {
    param([string]$Id, [string]$Empty)
    if (-not $Id) { return $Empty }
    if (-not $script:GroupNames.ContainsKey($Id)) {
        try { $script:GroupNames[$Id] = (Get-GroupByValue -Value $Id).displayName }
        catch { $script:GroupNames[$Id] = "NOT FOUND" }
    }
    "$($script:GroupNames[$Id]) ($Id)"
}
function Read-GroupId {
    param([string]$Prompt)
    $v = (Read-Host $Prompt).Trim()
    if (-not $v) { return $null }
    if ($v -eq '-') { return '' }
    if (-not (Test-GroupId $v)) { Write-Host "Invalid ObjectId. Copy the Object ID from the group overview in Entra." -ForegroundColor Red; return $null }
    try {
        $g = Get-GroupByValue -Value $v
        $script:GroupNames[$v] = $g.displayName
        Write-Host "Group found: $($g.displayName) ($v)" -ForegroundColor Green
        return $v
    } catch {
        Write-Host $_.Exception.Message -ForegroundColor Red
        return $null
    }
}

# Always sign in at start: Connect-MgGraph shows the native account picker
# (accounts already signed in on this machine), so you choose the account / tenant
Write-Host "Sign in to Microsoft Graph (choose the account)..." -ForegroundColor Cyan
try {
    Connect-LicensingGraph -Force
    Use-TenantGroups
    Save-MenuSettings
} catch { Write-Host "Unable to connect to Graph: $($_.Exception.Message)" -ForegroundColor Red }

while ($true) {
    $fileInfo = if (Test-Path $UsersFile) {
        $n = @(Get-Content -Path $UsersFile -Encoding UTF8 | Where-Object { $_.Trim() -and -not $_.Trim().StartsWith('#') }).Count
        "$n user(s) - $UsersFile"
    } else { "not found (optional with a users group)" }

    Write-Host ""
    Write-Host "==================== Adobe Acrobat - licensed devices ====================" -ForegroundColor Cyan
    $ctx = Get-MgContext
    Write-Host ("  Account       : {0}" -f $(if ($ctx) { "$($ctx.Account) | tenant $($ctx.TenantId)" } else { "(not connected - option 7)" }))
    Write-Host ("  Users group   : {0}" -f (Get-GroupLabel -Id $UsersGroup -Empty "(not set - file only)"))
    Write-Host ("  Devices group : {0}" -f (Get-GroupLabel -Id $Group -Empty "(not set)"))
    Write-Host ("  Users file    : {0}" -f $fileInfo)
    Write-Host ("  Sign-ins      : {0}" -f $(if ($IncludeLoggedOn) { "yes, last $LoggedOnDays days" } else { "no (primary user only)" }))
    Write-Host ("  Remove stale  : {0}" -f $(if ($RemoveStale) { "yes" } else { "no" }))
    Write-Host "--------------------------------------------------------------------------"
    Write-Host "[1] Simulate (nothing is changed)"
    Write-Host "[2] Apply (adds users from the file to the users group, updates the devices group)"
    Write-Host "[3] Set the users group"
    Write-Host "[4] Set the devices group"
    Write-Host "[5] Options (sign-ins, days, remove stale)"
    Write-Host "[6] Open the last CSV"
    Write-Host "[7] Switch account / tenant"
    Write-Host "[0] Exit"
    $op = Read-Host "Option"

    switch ($op) {
        '1' {
            if (-not $Group) { Write-Host "Set the devices group first (option 4)." -ForegroundColor Red; break }
            $Simulate = $true
            try { Invoke-LicensedSync } catch { Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red }
        }
        '2' {
            if (-not $Group) { Write-Host "Set the devices group first (option 4)." -ForegroundColor Red; break }
            $what = "update the devices group '$(Get-GroupLabel -Id $Group)'"
            if ($UsersGroup -and (Test-Path $UsersFile)) { $what = "add the file users to '$(Get-GroupLabel -Id $UsersGroup)' and $what" }
            if ($RemoveStale) { $what += " (also REMOVING devices no listed user uses)" }
            Write-Host "This will $what." -ForegroundColor Yellow
            if ((Read-Host "Type YES to confirm") -cne 'YES') { Write-Host "Cancelled."; break }
            $Simulate = $false
            try { Invoke-LicensedSync } catch { Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red }
            $Simulate = $true
        }
        '3' {
            $v = Read-GroupId -Prompt "Users group ObjectId (Enter = keep, - = none)"
            if ($null -ne $v) { $UsersGroup = $v; Save-MenuSettings }
        }
        '4' {
            $v = Read-GroupId -Prompt "Devices group ObjectId (Enter = keep)"
            if ($v) { $Group = $v; Save-MenuSettings }
        }
        '5' {
            $v = (Read-Host "Include recent sign-ins? (Y/N, Enter = keep)").Trim()
            if ($v -match '^[YySs]') { $IncludeLoggedOn = $true } elseif ($v -match '^[Nn]') { $IncludeLoggedOn = $false }
            $v = (Read-Host "Sign-in window in days [$LoggedOnDays]").Trim()
            if ($v -match '^\d+$') { $LoggedOnDays = [int]$v }
            $v = (Read-Host "Remove devices no listed user uses anymore? (Y/N, Enter = keep)").Trim()
            if ($v -match '^[YySs]') { $RemoveStale = $true } elseif ($v -match '^[Nn]') { $RemoveStale = $false }
            Save-MenuSettings
        }
        '6' {
            if ($script:LastCsv -and (Test-Path $script:LastCsv)) { Invoke-Item $script:LastCsv }
            else { Write-Host "No CSV generated in this session yet." -ForegroundColor Yellow }
        }
        '7' {
            Write-Host "Tenant ID or domain (e.g. contoso.onmicrosoft.com). Enter = choose at sign-in." -ForegroundColor DarkGray
            $v = (Read-Host "Tenant").Trim()
            $script:TenantId = $v
            try {
                Connect-LicensingGraph -Force
                Use-TenantGroups -Reset
                Save-MenuSettings
                if (-not $Group) { Write-Host "No groups saved for this tenant: set them with options 3 and 4." -ForegroundColor Yellow }
            } catch { Write-Host "Unable to connect: $($_.Exception.Message)" -ForegroundColor Red }
        }
        '0' { return }
        default { Write-Host "Invalid option." -ForegroundColor Yellow }
    }
}
