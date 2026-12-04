<#
.SYNOPSIS
  Adobe Reader compliance report for the devices of an Entra ID group.

.DESCRIPTION
  1. Validates the Adobe API (rdc.adobe.io) and gets the latest published version.
  2. Reads the group's devices (nested groups included).
  3. Matches them with Intune managed devices and reads their detected apps.
  4. Classifies: UpToDate / Outdated / NoReader / NotInIntune / WrongObjectInGroup
     (the group holds a stale Entra object while another object with the same
     name is the one managed by Intune).
  5. Reads the install status of the Win32 patch package (created by
     New-AdobeReaderIntunePackage.ps1) and flags EXCEPTIONS: outdated devices
     where the package failed (with error code and reason) or that have not
     synced for many days.
  6. Prints a summary and exports a CSV.
  7. (Optional) Updates two Entra groups through Graph $batch
     (adds: 20 devices per request x 20 requests per call = 400 per call;
      removals: 20 per call; per-item status, honors Retry-After):
       - Outdated: every device below the latest version (tracking)
       - Exceptions: only devices that require manual action
     and, when enabled, removes devices that no longer qualify.

  Inventory (built for groups with tens of thousands of devices):
    DetectedApps (default): only the Reader entries of the tenant "Discovered apps"
                            list and their devices - a few dozen requests.
    Export:                 AppInvRawData export, streamed and pre-filtered.
    PerDevice:              detectedApps of each device via $batch (small groups).
  Each source falls back to the next one if it fails or returns incomplete data.
  Intune devices: DevicesWithInventory export job (one request, no throttling),
                  falling back to paged managedDevices.
  Query group:    full read on the first run; afterwards Graph group delta (only
                  members that joined or left), cached in <project>\reports\cache.
  Every step prints the elapsed time, so the slow phase is visible.

  Compatible with Windows PowerShell 5.1.

  Requires the Microsoft.Graph.Authentication module.
  Delegated permissions: DeviceManagementManagedDevices.Read.All,
                         DeviceManagementApps.Read.All,
                         Device.Read.All, GroupMember.Read.All
                         (GroupMember.ReadWrite.All when updating groups)

  Usage: edit the default values in param() below and press F5 in the ISE,
         or call it from the menu / with parameters.
#>

# =====================================================================
#  PARAMETERS - in the ISE, edit the defaults here and press F5.
#  The menu (Start-AdobeReaderMenu.ps1) passes these same parameters.
# =====================================================================
param(
    [string]$QueryGroup        = "",   # name or ObjectId of the group to analyze
    [string]$OutdatedGroup     = "",   # receives ALL outdated devices ("" = not updated)
    [string]$ExceptionsGroup   = "",   # receives only EXCEPTIONS: package failed or stale sync ("" = not updated)

    [bool]$Simulate            = $true,    # $true = only shows what would change in the groups | $false = applies
    [bool]$RemoveCompliant     = $false,   # $true = removes devices that no longer qualify from each group
    [bool]$ValidateApiOnly     = $false,   # $true = only tests the Adobe API and stops

    [bool]$ReadPackageStatus   = $true,    # $true = reads the install status of the Win32 patch package
    [string]$PackagePrefix     = "Adobe Acrobat Reader Update",   # start of the app name created by the packaging script
    [int]$StaleSyncDays        = 14,       # outdated and no sync for longer than this = exception

    [ValidateSet("DetectedApps", "Export", "PerDevice")]
    [string]$InventorySource   = "DetectedApps", # "DetectedApps" = only Reader entries and their devices (fastest)
                                                 # "Export" = AppInvRawData report, streamed
                                                 # "PerDevice" = detectedApps of each device via $batch
    [string]$OutputFolder      = "",       # "" = <project>\reports\<yyyy-MM-dd>

    [bool]$UseGroupDelta       = $true,    # $true = after the first run, reads only the members that joined/left the query group
    [int]$GroupDeltaMaxAgeDays = 7         # full re-read of the query group after this many days (refreshes names)
)

$ErrorActionPreference = "Stop"
$script:Clock = [System.Diagnostics.Stopwatch]::StartNew()

function Write-Step {
    # prints the total elapsed time before each step: the gap between two lines is the step duration
    param([string]$Message)
    Write-Host ("[{0}] {1}" -f $script:Clock.Elapsed.ToString("hh\:mm\:ss"), $Message) -ForegroundColor DarkCyan
}

function Get-ScriptConfig {
    $writes = ($OutdatedGroup -or $ExceptionsGroup) -and -not $Simulate
    [pscustomobject]@{
        AdobeApi     = "https://rdc.adobe.io/reader/products?lang=mui&site=enterprise&os=Windows%2011&api_key=dc-get-adobereader-cdn"
        # Regex for the app name in the Intune inventory
        AppFilter    = '^Adobe Acrobat( Reader)?( DC)?( \(64-bit\))?( - .+)?$|^Adobe Acrobat Reader'
        # Regex for what is NOT Reader (avoids counting legacy Pro/Standard)
        AppExclude   = '\bPro\b|Standard|Customization|Language Pack|Update'
        # Default: reports\<date> inside the project folder (one folder per day)
        OutputFolder = if ($OutputFolder) { $OutputFolder } else {
            Join-Path (Split-Path $PSScriptRoot -Parent) ("reports\" + (Get-Date -Format "yyyy-MM-dd"))
        }
        Scopes       = @("DeviceManagementManagedDevices.Read.All", "DeviceManagementApps.Read.All", "Device.Read.All",
                         $(if ($writes) { "GroupMember.ReadWrite.All" } else { "GroupMember.Read.All" }))
    }
}

# =====================================================================
#  1. ADOBE API
# =====================================================================
function Test-AdobeApi {
    param([Parameter(Mandatory)] [string]$Url)

    Write-Host "`nValidating the Adobe API..." -ForegroundColor Cyan
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    try {
        $resp = Invoke-RestMethod -Uri $Url -TimeoutSec 20 -UseBasicParsing
    } catch {
        Write-Host "API UNAVAILABLE: $($_.Exception.Message)" -ForegroundColor Red
        return $null
    }

    $raw = $resp.products.reader[0].version
    if (-not $raw) {
        Write-Host "The API responded without 'products.reader[0].version'. The format may have changed." -ForegroundColor Red
        return $null
    }

    try { $ver = [version]$raw } catch {
        Write-Host "Unexpected version format: $raw" -ForegroundColor Red
        return $null
    }

    Write-Host "API OK - latest Reader version: $raw" -ForegroundColor Green
    [pscustomobject]@{ Text = $raw; Version = $ver }
}

# =====================================================================
#  2. GRAPH helpers
# =====================================================================
function Connect-GraphIfNeeded {
    param([string[]]$Scopes)

    if (-not (Get-Module -ListAvailable Microsoft.Graph.Authentication)) {
        throw "Microsoft.Graph.Authentication module not found."
    }
    $ctx = Get-MgContext
    $missing = $Scopes
    if ($ctx) { $missing = @($Scopes | Where-Object { $ctx.Scopes -notcontains $_ }) }
    if ($missing) {
        Connect-MgGraph -Scopes $Scopes -NoWelcome
    }
    Write-Host "Connected to Graph as $((Get-MgContext).Account)" -ForegroundColor Green
}

function Invoke-GraphRequestRetry {
    # One Graph request. When Graph throttles it (429 / "Too many retries") or returns a
    # transient error, waits and tries again. Other errors (400, 403, 404, 410) are thrown at once.
    # HashTable output: much faster than PSObject on Windows PowerShell 5.1 for large results.
    param(
        [Parameter(Mandatory)] [string]$Uri,
        [string]$Method     = "GET",
        [string]$Body,
        [string]$OutputType = "HashTable",
        [string]$Label      = "request",
        [int]$MaxAttempts   = 8
    )

    for ($attempt = 1; ; $attempt++) {
        try {
            $p = @{ Method = $Method; Uri = $Uri; OutputType = $OutputType }
            if ($Body) { $p.Body = $Body; $p.ContentType = "application/json" }
            return Invoke-MgGraphRequest @p
        } catch {
            $msg  = "$($_.Exception.Message)"
            $code = 0
            try { $code = [int]$_.Exception.Response.StatusCode } catch { }
            $transient = ($code -eq 429) -or ($code -ge 500) -or
                         ($msg -match 'Too many retries|TooManyRequests|429|throttl|timed out|timeout|temporarily|ServiceUnavailable|GatewayTimeout|BadGateway')
            if (-not $transient -or $attempt -ge $MaxAttempts) { throw }
            $wait = [Math]::Min(30 * $attempt, 120)
            Write-Host ("Graph throttled {0} (attempt {1} of {2}). Waiting {3} s and retrying the same request..." -f $Label, $attempt, $MaxAttempts, $wait) -ForegroundColor Yellow
            Start-Sleep -Seconds $wait
        }
    }
}

function Invoke-GraphPaged {
    # Follows @odata.nextLink; a throttled page is retried on its own (the listing does not start over).
    param(
        [Parameter(Mandatory)] [string]$Uri,
        [string]$Activity = "Reading from Graph"
    )

    $items = [System.Collections.Generic.List[object]]::new()
    $page = 0
    while ($Uri) {
        $page++
        $r = Invoke-GraphRequestRetry -Uri $Uri -Label "page $page"
        if ($r.value) { $items.AddRange([object[]]$r.value) }
        Write-Progress -Activity $Activity -Status ("page {0} | {1:N0} item(s)" -f $page, $items.Count)
        $Uri = $r.'@odata.nextLink'
    }
    Write-Progress -Activity $Activity -Completed
    $items
}

function Invoke-GraphBatch {
    # Takes a list of relative URLs and returns a hashtable URL -> body
    param(
        [Parameter(Mandatory)] [string[]]$Urls,
        [string]$ApiVersion = "beta",
        [int]$MaxAttempts = 4,
        [string]$Activity = "Reading detected apps"
    )

    $results = @{}
    $pending = [ordered]@{}
    for ($i = 0; $i -lt $Urls.Count; $i++) { $pending["$i"] = $Urls[$i] }

    $attempt = 0
    while ($pending.Count -gt 0 -and $attempt -lt $MaxAttempts) {
        $attempt++
        $ids = @($pending.Keys)
        $failed = [ordered]@{}
        $wait = 0

        for ($p = 0; $p -lt $ids.Count; $p += 20) {
            $chunk = $ids[$p..([Math]::Min($p + 19, $ids.Count - 1))]
            $body = @{ requests = @($chunk | ForEach-Object { @{ id = $_; method = "GET"; url = $pending[$_] } }) } |
                    ConvertTo-Json -Depth 5

            $done = [Math]::Min($p + 20, $ids.Count)
            Write-Progress -Activity $Activity `
                -Status "$done of $($ids.Count) (attempt $attempt)" `
                -PercentComplete ([int](($done / $ids.Count) * 100))

            $r = Invoke-MgGraphRequest -Method POST -Uri "https://graph.microsoft.com/$ApiVersion/`$batch" `
                 -Body $body -ContentType "application/json" -OutputType PSObject

            foreach ($resp in $r.responses) {
                if ($resp.status -eq 200) {
                    $results[$resp.id] = $resp.body
                } else {
                    $failed[$resp.id] = $pending[$resp.id]
                    if ($resp.status -eq 429 -and $resp.headers.'Retry-After') {
                        $wait = [Math]::Max($wait, [int]$resp.headers.'Retry-After')
                    }
                }
            }
        }
        Write-Progress -Activity $Activity -Completed

        $pending = $failed
        if ($pending.Count -gt 0 -and $attempt -lt $MaxAttempts) {
            $wait = [Math]::Max($wait, 5 * $attempt)
            Write-Host "$($pending.Count) request(s) failed. Retrying in $wait s..." -ForegroundColor Yellow
            Start-Sleep -Seconds $wait
        }
    }

    if ($pending.Count -gt 0) {
        Write-Host "$($pending.Count) device(s) could not be queried." -ForegroundColor Yellow
    }

    # map the index back to the original URL
    $output = @{}
    foreach ($k in $results.Keys) { $output[$Urls[[int]$k]] = $results[$k] }
    $output
}

# =====================================================================
#  3. GROUPS AND DEVICES
# =====================================================================
function Get-EntraGroup {
    param([Parameter(Mandatory)] [string]$Group)

    if ($Group -match '^[0-9a-fA-F-]{36}$') {
        return Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/groups/$Group`?`$select=id,displayName,groupTypes,onPremisesSyncEnabled" -OutputType PSObject
    }
    $name = $Group -replace "'", "''"
    $g = @(Invoke-GraphPaged -Uri "https://graph.microsoft.com/v1.0/groups?`$filter=displayName eq '$name'&`$select=id,displayName,groupTypes,onPremisesSyncEnabled")
    if ($g.Count -eq 0) { throw "Group '$Group' not found." }
    if ($g.Count -gt 1) { throw "More than one group named '$Group'. Use the ObjectId." }
    $g[0]
}

function Get-GroupDevicesFull {
    param([Parameter(Mandatory)] [string]$GroupId)
    $uri = "https://graph.microsoft.com/v1.0/groups/$GroupId/transitiveMembers/microsoft.graph.device?`$select=id,deviceId,displayName&`$top=999"
    @(Invoke-GraphPaged -Uri $uri -Activity "Query group members")
}

function Save-GroupCache {
    param($Members, [string]$CsvPath, [string]$LinkPath, [string]$DeltaLink)
    $Members | ForEach-Object { [pscustomobject]@{ id = $_.id; deviceId = $_.deviceId; displayName = $_.displayName } } |
        Export-Csv -Path $CsvPath -NoTypeInformation -Encoding UTF8
    Set-Content -Path $LinkPath -Value $DeltaLink -Encoding ASCII     # written last: only a complete cache gets a token
}

function Get-GroupDevices {
    # Devices of the query group.
    # First run (or cache older than -GroupDeltaMaxAgeDays): full read of all members.
    # Next runs: Graph group delta returns only the members that joined or left since the
    # last run; the member list is kept in <project>\reports\cache. Any problem with the
    # delta (expired token, nested groups, unresolved device) falls back to the full read.
    param([Parameter(Mandatory)] [string]$GroupId)

    if (-not $UseGroupDelta) { return Get-GroupDevicesFull -GroupId $GroupId }

    # group delta only tracks DIRECT members: with nested groups, always read everything
    $nested = Invoke-GraphRequestRetry -Uri "https://graph.microsoft.com/v1.0/groups/$GroupId/members/microsoft.graph.group?`$select=id&`$top=1"
    if ($nested.value) {
        Write-Host "The query group contains nested groups: delta disabled, reading all members." -ForegroundColor Yellow
        return Get-GroupDevicesFull -GroupId $GroupId
    }

    $dir = Join-Path (Split-Path $PSScriptRoot -Parent) "reports\cache"
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $csvPath  = Join-Path $dir "group_$GroupId.csv"
    $linkPath = Join-Path $dir "group_$GroupId.delta.txt"

    $cacheOk = (Test-Path $csvPath) -and (Test-Path $linkPath) -and
               ((Get-Item $linkPath).LastWriteTime -gt (Get-Date).AddDays(-$GroupDeltaMaxAgeDays))
    if ($cacheOk) {
        try {
            $map = @{}
            foreach ($m in (Import-Csv -Path $csvPath -Encoding UTF8)) { $map[$m.id] = $m }

            $added   = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            $removed = 0
            $newLink = $null
            $uri = (Get-Content -Path $linkPath -Raw).Trim()
            while ($uri) {
                $r = Invoke-GraphRequestRetry -Uri $uri -Label "group delta"
                foreach ($g in @($r.value)) {
                    if (-not $g) { continue }
                    foreach ($m in @($g.'members@delta')) {
                        if (-not $m) { continue }
                        if ($m.'@removed') {
                            if ($map.ContainsKey($m.id)) { $map.Remove($m.id); $removed++ }
                            [void]$added.Remove($m.id)
                        } elseif ("$($m.'@odata.type')" -match 'device') {
                            [void]$added.Add($m.id)
                        }
                    }
                }
                if ($r.'@odata.deltaLink') { $newLink = $r.'@odata.deltaLink' }
                $uri = $r.'@odata.nextLink'
            }
            if (-not $newLink) { throw "the delta did not return a new token" }

            $toResolve = @($added | Where-Object { -not $map.ContainsKey($_) })
            if ($toResolve) {
                $urls = @($toResolve | ForEach-Object { "/devices/$_`?`$select=id,deviceId,displayName" })
                $resp = Invoke-GraphBatch -Urls $urls -ApiVersion "v1.0" -Activity "New group members"
                if ($resp.Count -lt $urls.Count) { throw "$($urls.Count - $resp.Count) new member(s) could not be read" }
                foreach ($b in $resp.Values) {
                    $map[$b.id] = [pscustomobject]@{ id = $b.id; deviceId = $b.deviceId; displayName = $b.displayName }
                }
            }

            Save-GroupCache -Members $map.Values -CsvPath $csvPath -LinkPath $linkPath -DeltaLink $newLink
            Write-Host ("Group delta: +{0} / -{1} member(s) since the last run (cache from {2:yyyy-MM-dd HH:mm})." -f `
                $toResolve.Count, $removed, (Get-Item $csvPath).LastWriteTime) -ForegroundColor Green
            return @($map.Values)
        } catch {
            Write-Host "Group delta unavailable ($($_.Exception.Message)). Reading all members." -ForegroundColor Yellow
        }
    }

    # Full read. The delta token is taken BEFORE the read, so changes made during the read
    # are replayed on the next run (adding or removing twice is harmless).
    $latest = $null
    try {
        $uri = "https://graph.microsoft.com/v1.0/groups/delta?`$filter=id eq '$GroupId'&`$select=members&`$deltaToken=latest"
        for ($i = 0; $uri -and -not $latest -and $i -lt 50; $i++) {
            $r = Invoke-GraphRequestRetry -Uri $uri -Label "group delta token"
            $latest = $r.'@odata.deltaLink'
            $uri = $r.'@odata.nextLink'
        }
    } catch {
        Write-Host "Unable to start the group delta ($($_.Exception.Message)). The next run will read all members again." -ForegroundColor Yellow
    }

    $members = Get-GroupDevicesFull -GroupId $GroupId
    if ($latest) {
        Save-GroupCache -Members $members -CsvPath $csvPath -LinkPath $linkPath -DeltaLink $latest
        Write-Host "Group cache saved: the next runs read only the changes." -ForegroundColor Green
    } else {
        Remove-Item -Path $linkPath -Force -ErrorAction SilentlyContinue
    }
    $members
}

function Add-IntuneDevice {
    # on duplicates (same Entra device), keep the most recently synced record
    param($Map, $Device)
    $current = $Map[$Device.azureADDeviceId]
    if (-not $current -or [datetime]$Device.lastSyncDateTime -gt [datetime]$current.lastSyncDateTime) {
        $Map[$Device.azureADDeviceId] = $Device
    }
}

function Get-IntuneWindowsDevicesExport {
    # Intune device list through the DevicesWithInventory export: one job instead of
    # dozens of pages (which is where Intune throttles on large tenants).
    $cols = @("DeviceId", "DeviceName", "ReferenceId", "LastContact", "UPN", "OS")
    try {
        $zip = Invoke-IntuneExportJob -ReportName "DevicesWithInventory" -Select $cols
    } catch {
        Write-Host "Device export with column selection failed ($($_.Exception.Message)). Retrying with all columns..." -ForegroundColor Yellow
        $zip = Invoke-IntuneExportJob -ReportName "DevicesWithInventory"
    }
    try {
        $rows = @(Read-ExportCsv -ZipPath $zip)
        if (-not $rows) { throw "the device export is empty" }

        $names = @($rows[0].PSObject.Properties.Name)
        $pick  = { param([string[]]$c) foreach ($x in $c) { if ($names -contains $x) { return $x } } }
        $cId   = & $pick 'DeviceId', 'Device ID'
        $cName = & $pick 'DeviceName', 'Device name', 'ManagedDeviceName'
        $cAad  = & $pick 'ReferenceId', 'AzureADDeviceId', 'Azure AD Device ID', 'Microsoft Entra Device ID'
        $cSync = & $pick 'LastContact', 'Last check-in', 'LastSyncDateTime'
        $cUpn  = & $pick 'UPN', 'PrimaryUserUPN', 'Primary user UPN', 'UserPrincipalName'
        $cOs   = & $pick 'OS', 'Platform', 'OperatingSystem'
        if (-not $cId -or -not $cAad -or -not $cSync) {
            throw "the device export does not have the expected columns (found: $($names -join ', '))"
        }

        $map = @{}
        $badDates = 0; $total = 0
        $inv = [Globalization.CultureInfo]::InvariantCulture
        $sty = [Globalization.DateTimeStyles]::AssumeUniversal
        foreach ($row in $rows) {
            if ($cOs -and "$($row.$cOs)" -notmatch 'Windows') { continue }
            $aad = "$($row.$cAad)".Trim().ToLower()
            if (-not $aad -or $aad -eq '00000000-0000-0000-0000-000000000000') { continue }
            $total++
            $t = [datetime]::MinValue
            if (-not [datetime]::TryParse("$($row.$cSync)", $inv, $sty, [ref]$t)) { $badDates++ }
            Add-IntuneDevice -Map $map -Device ([pscustomobject]@{
                id                = "$($row.$cId)".Trim().ToLower()
                deviceName        = $(if ($cName) { "$($row.$cName)" } else { "" })
                azureADDeviceId   = $aad
                userPrincipalName = $(if ($cUpn) { "$($row.$cUpn)" } else { "" })
                lastSyncDateTime  = $t
            })
        }
        if ($map.Count -eq 0) { throw "no Windows devices in the export" }
        if ($badDates -gt ($total / 2)) { throw "unreadable last check-in dates in the export ($badDates of $total)" }
        Write-Host ("Intune Windows devices (export): {0:N0}" -f $map.Count) -ForegroundColor Green
        $map
    } finally {
        Remove-Item -Path $zip -Force -ErrorAction SilentlyContinue
    }
}

function Get-IntuneWindowsDevices {
    try {
        return Get-IntuneWindowsDevicesExport
    } catch {
        Write-Host "Device export unavailable ($($_.Exception.Message)). Using the paged device list." -ForegroundColor Yellow
    }
    $sel = "id,deviceName,azureADDeviceId,userPrincipalName,lastSyncDateTime,operatingSystem"
    $uri = "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?`$filter=operatingSystem eq 'Windows'&`$select=$sel&`$top=1000"
    $map = @{}
    foreach ($d in (Invoke-GraphPaged -Uri $uri -Activity "Intune Windows devices")) {
        if ($d.azureADDeviceId -and $d.azureADDeviceId -ne '00000000-0000-0000-0000-000000000000') {
            Add-IntuneDevice -Map $map -Device $d
        }
    }
    $map
}

function Get-GroupDirectDeviceIds {
    # DIRECT device members (Entra ObjectId)
    param([Parameter(Mandatory)] [string]$GroupId)

    $uri = "https://graph.microsoft.com/v1.0/groups/$GroupId/members/microsoft.graph.device?`$select=id&`$top=999"
    $set = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($m in (Invoke-GraphPaged -Uri $uri)) { [void]$set.Add($m.id) }
    , $set
}

function Assert-GroupWritable {
    param([Parameter(Mandatory)] $Group)

    if ($Group.groupTypes -contains 'DynamicMembership') {
        throw "Target group '$($Group.displayName)' is dynamic. Use an assigned group."
    }
    if ($Group.onPremisesSyncEnabled) {
        throw "Target group '$($Group.displayName)' is synced from on-premises AD and cannot be changed through Graph."
    }
}

# =====================================================================
#  BULK - add and remove members
# =====================================================================
function Invoke-GroupMembershipBatch {
    # Add:    PATCH /groups/{id} with "members@odata.bind" (up to 20 devices per request)
    #         and 20 requests per $batch = up to 400 devices per HTTP call.
    #         A request rejected with 400/404 (e.g. one device already a member) is split
    #         and retried device by device, so one bad item never blocks the other 19.
    # Remove: Graph has no bulk removal; one DELETE per device, 20 per $batch.
    # 429 / 409 / 412 / 5xx go back to the queue honoring Retry-After.
    param(
        [Parameter(Mandatory)] [string]$GroupId,
        [Parameter(Mandatory)] [string[]]$ObjectIds,
        [Parameter(Mandatory)] [ValidateSet("Add", "Remove")] [string]$Operation,
        [int]$MaxRounds = 8
    )

    $ok     = 0
    $errors = [System.Collections.Generic.List[string]]::new()
    $total  = $ObjectIds.Count
    $size   = if ($Operation -eq "Add") { 20 } else { 1 }

    # each queue item is a chunk (string[]) handled by ONE request inside the $batch
    $queue = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $total; $i += $size) {
        $queue.Add([string[]]$ObjectIds[$i..([Math]::Min($i + $size - 1, $total - 1))])
    }

    for ($round = 1; $round -le $MaxRounds -and $queue.Count -gt 0; $round++) {
        $retry = [System.Collections.Generic.List[object]]::new()
        $wait  = 0

        for ($i = 0; $i -lt $queue.Count; $i += 20) {
            $last = [Math]::Min($i + 19, $queue.Count - 1)
            Write-Progress -Activity "$Operation in target group" `
                -Status ("requests {0} of {1} (round {2}) | devices ok: {3} of {4}" -f ($last + 1), $queue.Count, $round, $ok, $total) `
                -PercentComplete ([int]((($last + 1) / $queue.Count) * 100))

            $reqs = for ($k = $i; $k -le $last; $k++) {
                $chunk = $queue[$k]
                if ($Operation -eq "Add") {
                    @{
                        id      = "$k"
                        method  = "PATCH"
                        url     = "/groups/$GroupId"
                        headers = @{ "Content-Type" = "application/json" }
                        body    = @{ "members@odata.bind" = @($chunk | ForEach-Object { "https://graph.microsoft.com/v1.0/directoryObjects/$_" }) }
                    }
                } else {
                    @{ id = "$k"; method = "DELETE"; url = "/groups/$GroupId/members/$($chunk[0])/`$ref" }
                }
            }
            $body = @{ requests = @($reqs) } | ConvertTo-Json -Depth 6

            try {
                $r = Invoke-MgGraphRequest -Method POST -Uri "https://graph.microsoft.com/v1.0/`$batch" `
                     -Body $body -ContentType "application/json" -OutputType PSObject
            } catch {
                # the whole $batch call failed (network / 429 on the envelope): all its chunks go back to the queue
                for ($k = $i; $k -le $last; $k++) { $retry.Add($queue[$k]) }
                $wait = [Math]::Max($wait, 15)
                continue
            }

            foreach ($resp in $r.responses) {
                $chunk  = [string[]]$queue[[int]$resp.id]
                $msg    = "$($resp.body.error.message)"
                $status = [int]$resp.status

                if ($status -in 200, 204) { $ok += $chunk.Count; continue }

                if ($status -eq 429 -or $status -eq 409 -or $status -eq 412 -or $status -ge 500) {
                    $retry.Add($chunk)
                    $ra = 0; [int]::TryParse("$($resp.headers.'Retry-After')", [ref]$ra) | Out-Null
                    $wait = [Math]::Max($wait, [Math]::Max($ra, 5))
                    continue
                }

                if ($chunk.Count -gt 1) {
                    # one item spoiled the whole request: retry each device on its own
                    foreach ($id in $chunk) { $retry.Add([string[]]@($id)) }
                    continue
                }

                $id = $chunk[0]
                if ($status -eq 400 -and $Operation -eq "Add" -and $msg -match 'already exist') { $ok++ }       # already a member
                elseif ($status -eq 404 -and $Operation -eq "Remove") { $ok++ }                                    # not a member
                elseif ($status -eq 404) { $errors.Add("$id : HTTP 404 (object does not exist) $msg") }
                else { $errors.Add("$id : HTTP $status $msg") }
            }
        }

        $queue = $retry
        if ($queue.Count -gt 0 -and $round -lt $MaxRounds) {
            $pendingIds = 0; foreach ($c in $queue) { $pendingIds += $c.Count }
            Write-Host "$pendingIds device(s) pending (throttled, transient error or split for retry). Next round in $wait s..." -ForegroundColor Yellow
            if ($wait -gt 0) { Start-Sleep -Seconds $wait }
        }
    }
    Write-Progress -Activity "$Operation in target group" -Completed

    foreach ($c in $queue) { foreach ($id in $c) { $errors.Add("$id : not completed after $MaxRounds rounds") } }
    [pscustomobject]@{ Total = $total; Succeeded = $ok; Errors = $errors }
}

function Show-BatchErrors {
    # shows up to 10 errors on screen and saves all of them to a file (useful at scale)
    param($Result, [string]$Folder, [string]$Prefix)
    if (-not $Result.Errors.Count) { return }
    $Result.Errors | Select-Object -First 10 | ForEach-Object { Write-Host "  ERROR $_" -ForegroundColor Red }
    $file = Join-Path $Folder ("AdobeReader_Errors_{0}_{1}.txt" -f $Prefix, (Get-Date -Format "yyyyMMdd_HHmm"))
    $Result.Errors | Set-Content -Path $file -Encoding UTF8
    Write-Host "  Full error list: $file" -ForegroundColor Yellow
}

function Sync-TargetGroup {
    # Adds/removes devices in a target group. Only removes devices that belong to the
    # query group and were classified in this run: other members are never touched.
    param(
        [Parameter(Mandatory)] $Group,
        [Parameter(Mandatory)] [string]$Label,
        [object[]]$Include = @(),
        [object[]]$Exclude = @()
    )

    Write-Host "`n===== $Label GROUP - $($Group.displayName) =====" -ForegroundColor Cyan
    $current = Get-GroupDirectDeviceIds -GroupId $Group.id

    $toAdd = @($Include | Where-Object { -not $current.Contains($_.EntraObjectId) })
    $toRemove = @()
    if ($RemoveCompliant) {
        $toRemove = @($Exclude | Where-Object { $current.Contains($_.EntraObjectId) })
    }

    Write-Host "Current members (devices): $($current.Count)"
    Write-Host "To add:                    $($toAdd.Count)" -ForegroundColor Yellow
    if ($RemoveCompliant) { Write-Host "To remove:                 $($toRemove.Count)" -ForegroundColor Yellow }

    if ($Simulate) {
        if ($toAdd)    { Write-Host "`nWould be added (up to 20):"; $toAdd    | Select-Object -First 20 Device, InstalledVersion, ExceptionReason | Format-Table -AutoSize | Out-Host }
        if ($toRemove) { Write-Host "Would be removed (up to 20):";   $toRemove | Select-Object -First 20 Device, InstalledVersion | Format-Table -AutoSize | Out-Host }
        Write-Host "SIMULATION: nothing was changed. Set `$Simulate to `$false to apply." -ForegroundColor Yellow
        return
    }

    if ($toAdd) {
        $r = Invoke-GroupMembershipBatch -GroupId $Group.id -ObjectIds @($toAdd.EntraObjectId) -Operation Add
        Write-Host "Added: $($r.Succeeded) of $($r.Total) | Errors: $($r.Errors.Count)" -ForegroundColor Green
        Show-BatchErrors -Result $r -Folder $cfg.OutputFolder -Prefix "Add_$Label"
    }
    if ($toRemove) {
        $r = Invoke-GroupMembershipBatch -GroupId $Group.id -ObjectIds @($toRemove.EntraObjectId) -Operation Remove
        Write-Host "Removed: $($r.Succeeded) of $($r.Total) | Errors: $($r.Errors.Count)" -ForegroundColor Green
        Show-BatchErrors -Result $r -Folder $cfg.OutputFolder -Prefix "Remove_$Label"
    }
    if (-not $toAdd -and -not $toRemove) { Write-Host "Nothing to change." -ForegroundColor Green }
}

# =====================================================================
#  INTUNE EXPORT JOBS (shared by inventory and package status)
# =====================================================================
function Invoke-IntuneExportJob {
    # Creates an Intune report export job, waits for it and downloads the zip.
    # Returns the path of the downloaded zip (the caller deletes it).
    param(
        [Parameter(Mandatory)] [string]$ReportName,
        [string[]]$Select,
        [string]$Filter,
        [int]$TimeoutMin = 30
    )

    $req = @{ reportName = $ReportName; format = "csv" }
    if ($Select) { $req.select = $Select }
    if ($Filter) { $req.filter = $Filter }

    $job = Invoke-MgGraphRequest -Method POST -Uri "https://graph.microsoft.com/beta/deviceManagement/reports/exportJobs" `
           -Body ($req | ConvertTo-Json) -ContentType "application/json" -OutputType PSObject

    $limit = (Get-Date).AddMinutes($TimeoutMin)
    $delay = 3
    do {
        Start-Sleep -Seconds $delay
        $delay = [Math]::Min($delay + 2, 15)
        $job = Invoke-MgGraphRequest -Method GET -OutputType PSObject `
               -Uri "https://graph.microsoft.com/beta/deviceManagement/reports/exportJobs('$($job.id)')"
        Write-Progress -Activity "$ReportName export" -Status "Status: $($job.status)"
        if ($job.status -eq 'failed') { throw "The Intune export '$ReportName' returned 'failed'." }
        if ((Get-Date) -gt $limit)    { throw "The export '$ReportName' did not finish within $TimeoutMin minutes." }
    } while ($job.status -ne 'completed')
    Write-Progress -Activity "$ReportName export" -Completed

    # WebClient: no progress bar overhead (Invoke-WebRequest is very slow on PowerShell 5.1)
    $zip = Join-Path $env:TEMP ("{0}_{1}.zip" -f $ReportName, [guid]::NewGuid())
    $wc = New-Object System.Net.WebClient
    if ($wc.Proxy) { $wc.Proxy.Credentials = [System.Net.CredentialCache]::DefaultNetworkCredentials }
    try { $wc.DownloadFile($job.url, $zip) } finally { $wc.Dispose() }
    Write-Host ("Export '{0}' downloaded ({1:N1} MB compressed)." -f $ReportName, ((Get-Item $zip).Length / 1MB))
    $zip
}

function Read-ExportCsv {
    # Streams the CSV inside the export zip without extracting it to disk.
    # -Contains: keeps only the lines that contain one of these strings (case-insensitive)
    # BEFORE parsing, so millions of unrelated rows are never converted into objects.
    param([Parameter(Mandatory)] [string]$ZipPath, [string[]]$Contains)

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        $entry = $zip.Entries | Where-Object { $_.Name -like '*.csv' } | Select-Object -First 1
        if (-not $entry) { throw "The export did not contain a CSV file." }

        $kept  = [System.Collections.Generic.List[string]]::new()
        $total = 0
        $reader = New-Object System.IO.StreamReader($entry.Open(), [System.Text.Encoding]::UTF8, $true)
        try {
            $header = $reader.ReadLine()
            if (-not $header) { return @() }
            $columns = @($header.Split(',') | ForEach-Object { $_.Trim().Trim('"') })

            while ($null -ne ($line = $reader.ReadLine())) {
                $total++
                if ($Contains) {
                    $hit = $false
                    foreach ($c in $Contains) {
                        if ($line.IndexOf($c, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $hit = $true; break }
                    }
                    if (-not $hit) { continue }
                }
                $kept.Add($line)
            }
        } finally { $reader.Dispose() }

        Write-Host ("CSV lines read: {0:N0} | kept for parsing: {1:N0}" -f $total, $kept.Count)
        if ($kept.Count -eq 0) { return @() }
        $kept | ConvertFrom-Csv -Header $columns
    } finally {
        $zip.Dispose()
    }
}

# =====================================================================
#  INVENTORY
# =====================================================================
function Add-InventoryEntry {
    param($Map, [string]$DeviceId, [string]$Name, [string]$Version)
    if (-not $DeviceId) { return }
    if (-not $Map.ContainsKey($DeviceId)) { $Map[$DeviceId] = [System.Collections.Generic.List[object]]::new() }
    $Map[$DeviceId].Add([pscustomobject]@{ displayName = $Name; version = $Version })
}

function Get-AppInventoryDetectedApps {
    # Asks Intune only for the Reader entries of the tenant-wide "Discovered apps" list
    # and, for each Reader version, which devices have it. A few dozen requests instead of
    # downloading the inventory of every app on every device.
    # Self-check: the devices returned must match the deviceCount Intune reports for each
    # entry; if they do not, it throws and the caller falls back to the export.
    param([Parameter(Mandatory)] [string]$Filter, [Parameter(Mandatory)] [string]$Exclude)

    $base = "https://graph.microsoft.com/beta/deviceManagement/detectedApps"
    $sel  = "id,displayName,version,deviceCount"
    $apps = $null; $lastError = $null
    foreach ($u in @("$base`?`$filter=startswith(displayName,'Adobe Acrobat')&`$select=$sel&`$top=999",
                     "$base`?`$filter=startswith(displayName,'Adobe Acrobat')&`$select=$sel")) {
        try { $apps = @(Invoke-GraphPaged -Uri $u); break } catch { $lastError = $_.Exception.Message }
    }
    if ($null -eq $apps) { throw "detectedApps did not accept the name filter ($lastError)" }

    $reader = @($apps | Where-Object { $_.displayName -match $Filter -and $_.displayName -notmatch $Exclude })
    if (-not $reader) { throw "detectedApps returned no Reader entries." }
    $expected = 0
    foreach ($a in $reader) { if ($a.deviceCount) { $expected += [int]$a.deviceCount } }
    Write-Host "Reader entries in the tenant: $($reader.Count) (devices reported by Intune: $expected)"

    $map = @{}
    $fetched = 0
    for ($n = 0; $n -lt $reader.Count; $n++) {
        $a = $reader[$n]
        Write-Progress -Activity "Reader devices per version" -Status "$($a.displayName) $($a.version) ($($n + 1) of $($reader.Count))" `
            -PercentComplete ([int](($n + 1) / $reader.Count * 100))
        $devs = $null
        foreach ($u in @("$base/$($a.id)/managedDevices?`$select=id&`$top=999", "$base/$($a.id)/managedDevices?`$select=id")) {
            try { $devs = @(Invoke-GraphPaged -Uri $u); break } catch { $lastError = $_.Exception.Message }
        }
        if ($null -eq $devs) { throw "Unable to list the devices of '$($a.displayName) $($a.version)' ($lastError)" }
        foreach ($d in $devs) { Add-InventoryEntry -Map $map -DeviceId $d.id -Name $a.displayName -Version $a.version }
        $fetched += $devs.Count
    }
    Write-Progress -Activity "Reader devices per version" -Completed

    if ($expected -gt 0 -and $fetched -lt [Math]::Floor($expected * 0.95)) {
        throw "detectedApps returned $fetched device links but Intune reports $expected (incomplete paging)."
    }
    Write-Host "Devices with Reader in the tenant inventory: $($map.Count)" -ForegroundColor Green
    $map
}

function Get-AppInventoryExport {
    # Tenant-wide "Discovered apps" raw report (AppInvRawData) in a single export job.
    # Returns a hashtable IntuneDeviceId -> matching apps.
    param([Parameter(Mandatory)] [string]$Filter, [Parameter(Mandatory)] [string]$Exclude)

    Write-Host "Requesting the AppInvRawData export from Intune..."
    $zip = Invoke-IntuneExportJob -ReportName "AppInvRawData" `
           -Select @("DeviceId", "DeviceName", "ApplicationName", "ApplicationVersion", "Platform")
    try {
        $map = @{}
        # every Reader name contains "Acrobat": only those lines are parsed
        foreach ($row in (Read-ExportCsv -ZipPath $zip -Contains @("Acrobat"))) {
            if ($row.ApplicationName -notmatch $Filter -or $row.ApplicationName -match $Exclude) { continue }
            Add-InventoryEntry -Map $map -DeviceId $row.DeviceId -Name $row.ApplicationName -Version $row.ApplicationVersion
        }
        Write-Host "Devices with Reader in the tenant inventory: $($map.Count)" -ForegroundColor Green
        $map
    } finally {
        Remove-Item -Path $zip -Force -ErrorAction SilentlyContinue
    }
}

# =====================================================================
#  WIN32 PATCH PACKAGE STATUS
# =====================================================================
function Get-PatchApp {
    # Finds the Win32 patch app for the latest version (or the newest one, if it does not exist yet)
    param([Parameter(Mandatory)] [string]$Prefix, [Parameter(Mandatory)] $Latest)

    # Intune only supports a limited set of filters on mobileApps (startswith is rejected with 400),
    # so list the Win32 apps and filter by name on the client side.
    $uri = "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps?`$filter=isof('microsoft.graph.win32LobApp')"
    $apps = @(Invoke-GraphPaged -Uri $uri | Where-Object { $_.displayName -like "$Prefix*" })
    if (-not $apps) { return $null }

    $exact = @($apps | Where-Object { $_.displayVersion -eq $Latest.Text })
    if ($exact.Count -gt 1) { Write-Host "More than one package for $($Latest.Text): using $($exact[0].displayName)" -ForegroundColor Yellow }
    if ($exact) { return $exact[0] }

    Write-Host "No package for version $($Latest.Text) in Intune. Using the newest one." -ForegroundColor Yellow
    $apps | Sort-Object { try { [version]$_.displayVersion } catch { [version]'0.0' } } -Descending | Select-Object -First 1
}

function New-InstallStatus {
    param([string]$State, [string]$StateText, [string]$Hex, $Code)
    $Hex = "$Hex".Trim()
    if ($Hex -and $Hex -notmatch '^0x') { $Hex = "0x$Hex" }
    if (-not $Hex -and "$Code" -and "$Code" -ne '0') {
        try { $Hex = '0x{0:X8}' -f ([int64]"$Code" -band [int64]4294967295) } catch { }   # handles negative or positive codes
    }
    if ($Hex -eq '0x00000000') { $Hex = '' }
    # localized state text: matches English and Portuguese tenants
    [pscustomobject]@{ State = $State; Failed = ("$State $StateText" -match 'fail|falh|erro|error'); Hex = $Hex; Reason = Get-ErrorReason -Hex $Hex }
}

function Get-PatchInstallStatus {
    # Per-device install status of the app (same data as the "Device install status" blade).
    # Returns a hashtable IntuneDeviceId -> @{ State; Failed; Hex; Reason }
    # 1st choice: DeviceInstallStatusByApp export (one job for every device).
    # Fallback:   paged getDeviceInstallStatusReport (50 rows per call - slow on large groups).
    param([Parameter(Mandatory)] [string]$AppId)

    $stateCols = @('AppInstallState_loc', 'InstallState_loc', 'AppInstallState', 'InstallState')

    try {
        $zip = Invoke-IntuneExportJob -ReportName "DeviceInstallStatusByApp" -Filter "(ApplicationId eq '$AppId')"
        try {
            $rows = @(Read-ExportCsv -ZipPath $zip)
            $map = @{}
            if ($rows.Count -gt 0) {
                $present = @($rows[0].PSObject.Properties.Name)
                $cols = @($stateCols | Where-Object { $present -contains $_ })
                foreach ($row in $rows) {
                    $id = "$($row.DeviceId)".ToLower()
                    if (-not $id) { continue }
                    $state = ''; $all = ''
                    foreach ($c in $cols) { $v = "$($row.$c)"; if ($v) { if (-not $state) { $state = $v }; $all += " $v" } }
                    $map[$id] = New-InstallStatus -State $state -StateText $all -Hex $row.HexErrorCode -Code $row.ErrorCode
                }
            }
            Write-Host "Package status read for $($map.Count) device(s) (export)." -ForegroundColor Green
            return $map
        } finally {
            Remove-Item -Path $zip -Force -ErrorAction SilentlyContinue
        }
    } catch {
        Write-Host "Install status export unavailable ($($_.Exception.Message)). Using the paged report." -ForegroundColor Yellow
    }

    $map  = @{}
    $skip = 0
    $tmp  = Join-Path $env:TEMP ("AppStatus_" + [guid]::NewGuid() + ".json")
    try {
        do {
            $body = @{ filter = "(ApplicationId eq '$AppId')"; skip = $skip; top = 50; orderBy = @() } | ConvertTo-Json
            Invoke-MgGraphRequest -Method POST -Body $body -ContentType "application/json" -OutputFilePath $tmp `
                -Uri "https://graph.microsoft.com/beta/deviceManagement/reports/getDeviceInstallStatusReport"
            $r = Get-Content -Path $tmp -Raw -Encoding UTF8 | ConvertFrom-Json

            # columns come in the Schema; find each one by name, regardless of order
            $col = @{}
            for ($i = 0; $i -lt $r.Schema.Count; $i++) { $col[$r.Schema[$i].Column] = $i }
            $get = { param($row, [string[]]$names) foreach ($n in $names) { if ($col.ContainsKey($n)) { return $row[$col[$n]] } } }

            foreach ($row in $r.Values) {
                $id    = "$(& $get $row 'DeviceId')".ToLower()
                $state = "$(& $get $row $stateCols)"
                $map[$id] = New-InstallStatus -State $state -Hex "$(& $get $row 'HexErrorCode')" -Code (& $get $row 'ErrorCode')
            }
            $skip += @($r.Values).Count
            Write-Progress -Activity "Package install status" -Status "$skip of $($r.TotalRowCount)"
        } while (@($r.Values).Count -gt 0 -and $skip -lt [int]$r.TotalRowCount)
        Write-Progress -Activity "Package install status" -Completed
    } finally {
        Remove-Item -Path $tmp -Force -ErrorAction SilentlyContinue
    }
    Write-Host "Package status read for $($map.Count) device(s)." -ForegroundColor Green
    $map
}

function Get-ErrorReason {
    # Translates the most common patch error codes into an action
    param([string]$Hex)
    switch ($Hex.ToUpper()) {
        ''           { '' }
        '0X80070643' { '1603 - MSI failure (Reader open, pending reboot or corrupted MSI cache)' }
        '0X8007066A' { '1642 - patch does not match the installation (MUI, 64-bit or another track)' }
        '0X80070652' { '1618 - another installation in progress (Intune retries)' }
        '0X80070BC2' { '3010 - installed, waiting for reboot' }
        '0X87D1041C' { 'Installed but not detected (check detection rule / version)' }
        default      { "Error $Hex" }
    }
}

# =====================================================================
#  4. CLASSIFICATION
# =====================================================================
function Get-ReaderFromDetectedApps {
    param($Apps, [string]$Filter, [string]$Exclude)

    $reader = @($Apps | Where-Object { $_.displayName -match $Filter -and $_.displayName -notmatch $Exclude })
    if (-not $reader) { return $null }

    # if there is more than one entry, take the highest version
    $reader | ForEach-Object {
        $v = $null
        try { $v = [version](($_.version -replace '[^\d\.]', '').Trim('.')) } catch { }
        [pscustomobject]@{ Name = $_.displayName; Text = $_.version; Version = $v }
    } | Sort-Object Version -Descending | Select-Object -First 1
}

# =====================================================================
#  EXECUTION
#  (uses "return" instead of "exit" so the ISE is not closed)
# =====================================================================
try {
    $cfg = Get-ScriptConfig
    New-Item -ItemType Directory -Path $cfg.OutputFolder -Force | Out-Null

    $latest = Test-AdobeApi -Url $cfg.AdobeApi
    if ($ValidateApiOnly) { return }
    if (-not $latest) { Write-Host "Without the reference version there is nothing to compare. Exiting." -ForegroundColor Red; return }

    if (-not $QueryGroup) { Write-Host "Set -QueryGroup (or its default value at the top of the script)." -ForegroundColor Red; return }

    Connect-GraphIfNeeded -Scopes $cfg.Scopes

    # validate target groups BEFORE spending time on the query
    $outdatedTarget = $null; $exceptionsTarget = $null
    if ($OutdatedGroup) {
        $outdatedTarget = Get-EntraGroup -Group $OutdatedGroup
        Assert-GroupWritable -Group $outdatedTarget
        Write-Host "Outdated group:   $($outdatedTarget.displayName) ($($outdatedTarget.id))" -ForegroundColor Cyan
    }
    if ($ExceptionsGroup) {
        $exceptionsTarget = Get-EntraGroup -Group $ExceptionsGroup
        Assert-GroupWritable -Group $exceptionsTarget
        Write-Host "Exceptions group: $($exceptionsTarget.displayName) ($($exceptionsTarget.id))" -ForegroundColor Cyan
    }
    if ($outdatedTarget -and $exceptionsTarget -and $outdatedTarget.id -eq $exceptionsTarget.id) {
        throw "The outdated and exceptions groups must be different."
    }

    $g = Get-EntraGroup -Group $QueryGroup
    if (($outdatedTarget -and $outdatedTarget.id -eq $g.id) -or ($exceptionsTarget -and $exceptionsTarget.id -eq $g.id)) {
        throw "Target groups cannot be the query group."
    }
    Write-Host "Query group:      $($g.displayName) ($($g.id))" -ForegroundColor Cyan

    Write-Step "Reading the devices of the query group..."
    $members = Get-GroupDevices -GroupId $g.id
    Write-Host "Devices in the group: $($members.Count)"
    if ($members.Count -eq 0) {
        Write-Host "The group has no devices (user-only groups are not supported)." -ForegroundColor Yellow
        return
    }

    Write-Step "Loading Windows devices from Intune..."
    $intune = Get-IntuneWindowsDevices

    # Name index of Intune devices: detects groups holding a stale Entra object
    # (e.g. a ConfigMgr-only object) while another object with the same name is in Intune
    $intuneByName = @{}
    foreach ($d in $intune.Values) {
        if (-not $d.deviceName) { continue }
        $k = $d.deviceName.ToUpper()
        $cur = $intuneByName[$k]
        if (-not $cur -or [datetime]$d.lastSyncDateTime -gt [datetime]$cur.lastSyncDateTime) { $intuneByName[$k] = $d }
    }

    $pairs = foreach ($m in $members) {
        [pscustomobject]@{ Entra = $m; Intune = $intune[$m.deviceId] }
    }
    $inIntune = @($pairs | Where-Object { $_.Intune })

    # ---- App inventory ----
    $appsByDevice = $null
    if ($InventorySource -eq "DetectedApps") {
        Write-Step "Reading the Reader inventory (detectedApps)..."
        try {
            $appsByDevice = Get-AppInventoryDetectedApps -Filter $cfg.AppFilter -Exclude $cfg.AppExclude
        } catch {
            Write-Host "detectedApps failed ($($_.Exception.Message)). Falling back to the export." -ForegroundColor Yellow
        }
    }
    if (-not $appsByDevice -and $InventorySource -ne "PerDevice") {
        Write-Step "Reading the Reader inventory (AppInvRawData export)..."
        try {
            $appsByDevice = Get-AppInventoryExport -Filter $cfg.AppFilter -Exclude $cfg.AppExclude
        } catch {
            Write-Host "Export failed ($($_.Exception.Message)). Falling back to per-device queries." -ForegroundColor Yellow
        }
    }
    $responses = @{}
    if (-not $appsByDevice) {
        Write-Step "Reading detected apps device by device ($($inIntune.Count) devices)..."
        $urls = @($inIntune | ForEach-Object { "/deviceManagement/managedDevices/$($_.Intune.id)?`$expand=detectedApps" })
        if ($urls) { $responses = Invoke-GraphBatch -Urls $urls }
    }

    # ---- Win32 patch package status ----
    $packageStatus = @{}
    $package = $null
    if ($ReadPackageStatus) {
        Write-Step "Reading the patch package install status..."
        try {
            $package = Get-PatchApp -Prefix $PackagePrefix -Latest $latest
            if ($package) {
                Write-Host "Patch package: $($package.displayName)" -ForegroundColor Cyan
                $packageStatus = Get-PatchInstallStatus -AppId $package.id
            } else {
                Write-Host "No '$PackagePrefix*' package found in Intune. Exceptions based on stale sync only." -ForegroundColor Yellow
            }
        } catch {
            Write-Host "Unable to read the package status ($($_.Exception.Message)). Continuing without it." -ForegroundColor Yellow
        }
    }
    $syncLimit = (Get-Date).AddDays(-$StaleSyncDays)
    Write-Step "Classifying $($pairs.Count) devices..."

    $report = foreach ($p in $pairs) {
        $row = [ordered]@{
            Device           = $p.Entra.displayName
            EntraObjectId    = $p.Entra.id
            User             = $null
            LastSync         = $null
            Status           = $null
            InstalledVersion = $null
            LatestVersion    = $latest.Text
            DetectedApp      = $null
            PackageStatus    = $null
            PackageError     = $null
            Exception        = "No"
            ExceptionReason  = $null
            Note             = $null
        }

        if (-not $p.Intune) {
            $twin = if ($p.Entra.displayName) { $intuneByName[$p.Entra.displayName.ToUpper()] } else { $null }
            if ($twin) {
                # Same name, different Entra object: the group holds the wrong (stale) object
                $row.Status   = "WrongObjectInGroup"
                $row.User     = $twin.userPrincipalName
                $row.LastSync = ([datetime]$twin.lastSyncDateTime).ToString("yyyy-MM-dd HH:mm")
                $row.Note     = "Group member deviceId $($p.Entra.deviceId) is not in Intune; the Intune-managed object for this name uses deviceId $($twin.azureADDeviceId). Replace the group member."
            } else {
                $row.Status = "NotInIntune"
                $row.Note   = "No Intune-managed Windows device with this Entra object or name (not enrolled, stale object or non-Windows)"
            }
        } else {
            $row.User     = $p.Intune.userPrincipalName
            $row.LastSync = ([datetime]$p.Intune.lastSyncDateTime).ToString("yyyy-MM-dd HH:mm")
            if ($appsByDevice) {
                $apps = $appsByDevice[$p.Intune.id]      # no entry = no Reader in the inventory
                $queried = $true
            } else {
                $body = $responses["/deviceManagement/managedDevices/$($p.Intune.id)?`$expand=detectedApps"]
                $apps = $body.detectedApps
                $queried = [bool]$body
            }

            if (-not $queried) {
                $row.Status = "QueryError"
            } else {
                $r = Get-ReaderFromDetectedApps -Apps $apps -Filter $cfg.AppFilter -Exclude $cfg.AppExclude
                if (-not $r) {
                    $row.Status = "NoReader"
                } else {
                    $row.InstalledVersion = $r.Text
                    $row.DetectedApp      = $r.Name
                    if (-not $r.Version)                    { $row.Status = "UnreadableVersion" }
                    elseif ($r.Version -lt $latest.Version) { $row.Status = "Outdated" }
                    else                                    { $row.Status = "UpToDate" }
                }
            }

            # ---- Package status and exceptions ----
            $st = $packageStatus["$($p.Intune.id)".ToLower()]
            if ($st) {
                $row.PackageStatus = $st.State
                $row.PackageError  = $st.Hex
            }
            if ($row.Status -eq "Outdated") {
                if ($st -and $st.Failed) {
                    $row.Exception       = "Yes"
                    $row.ExceptionReason = if ($st.Reason) { $st.Reason } else { "Package failed ($($st.State))" }
                } elseif ($p.Intune.lastSyncDateTime -and [datetime]$p.Intune.lastSyncDateTime -lt $syncLimit) {
                    $row.Exception       = "Yes"
                    $row.ExceptionReason = "No sync for more than $StaleSyncDays days (powered off or off-network)"
                }
            }
        }
        [pscustomobject]$row
    }

    # ---- Summary ----
    Write-Step "Classification done."
    Write-Host "`n===== SUMMARY - $($g.displayName) =====" -ForegroundColor Cyan
    Write-Host "Latest Adobe version: $($latest.Text)"
    $report | Group-Object Status | Sort-Object Count -Descending |
        Select-Object @{n = 'Status'; e = { $_.Name } }, Count | Format-Table -AutoSize | Out-Host

    $withReader = @($report | Where-Object { $_.Status -in 'UpToDate', 'Outdated' })
    if ($withReader) {
        Write-Host "Versions found:" -ForegroundColor Cyan
        $withReader | Group-Object InstalledVersion | Sort-Object Count -Descending |
            Select-Object @{n = 'Version'; e = { $_.Name } }, Count | Format-Table -AutoSize | Out-Host
    }

    $outdated   = @($report | Where-Object Status -eq 'Outdated')
    $exceptions = @($report | Where-Object Exception -eq 'Yes')
    Write-Host ("Outdated: {0} | Exceptions (action required): {1}" -f $outdated.Count, $exceptions.Count) -ForegroundColor Cyan
    if ($exceptions) {
        Write-Host "Exceptions by reason:" -ForegroundColor Yellow
        $exceptions | Group-Object ExceptionReason | Sort-Object Count -Descending |
            Select-Object @{n = 'Reason'; e = { $_.Name } }, Count | Format-Table -AutoSize | Out-Host
        Write-Host "Exceptions (up to 20):" -ForegroundColor Yellow
        $exceptions | Select-Object -First 20 Device, InstalledVersion, PackageError, ExceptionReason | Format-Table -AutoSize | Out-Host
    }

    # ---- Export ----
    $fileName = "AdobeReader_{0}_{1}.csv" -f ($g.displayName -replace '[\\/:*?"<>|\s]', '_'), (Get-Date -Format "yyyyMMdd_HHmm")
    $csv = Join-Path $cfg.OutputFolder $fileName
    $report | Export-Csv -Path $csv -NoTypeInformation -Delimiter ";" -Encoding UTF8
    Write-Host "Full report: $csv" -ForegroundColor Green

    $wrong = @($report | Where-Object Status -eq 'WrongObjectInGroup')
    if ($wrong) {
        Write-Host ("{0} device(s) in the group point to a stale Entra object while another object with the same name is in Intune (see the Note column)." -f $wrong.Count) -ForegroundColor Yellow
    }

    # ---- Update target groups ----
    if ($outdatedTarget) {
        Write-Step "Updating the outdated group..."
        # outdated: devices below the latest version join; devices that updated leave
        Sync-TargetGroup -Group $outdatedTarget -Label "OUTDATED" `
            -Include $outdated `
            -Exclude @($report | Where-Object Status -eq 'UpToDate')
    }
    if ($exceptionsTarget) {
        Write-Step "Updating the exceptions group..."
        # exceptions: devices that need action join; devices evaluated and no longer exceptions leave
        Sync-TargetGroup -Group $exceptionsTarget -Label "EXCEPTIONS" `
            -Include $exceptions `
            -Exclude @($report | Where-Object { $_.Exception -eq 'No' -and $_.Status -in 'UpToDate', 'Outdated' })
    }
    Write-Step "Finished."
}
catch {
    Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
}
