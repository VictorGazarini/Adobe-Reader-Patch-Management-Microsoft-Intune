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
     (20 operations per call, per-item status, honors Retry-After):
       - Outdated: every device below the latest version (tracking)
       - Exceptions: only devices that require manual action
     and, when enabled, removes devices that no longer qualify.

  Inventory: by default uses the Intune AppInvRawData export (a single request
  for the whole tenant). If the export fails, it falls back to per-device queries.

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

    [ValidateSet("Export", "PerDevice")]
    [string]$InventorySource   = "Export", # "Export" = AppInvRawData report (fast for large tenants)
                                           # "PerDevice" = detectedApps of each device via $batch
    [string]$OutputFolder      = ""        # "" = <project>\reports\<yyyy-MM-dd>
)

$ErrorActionPreference = "Stop"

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

function Invoke-GraphPaged {
    param([Parameter(Mandatory)] [string]$Uri)

    $items = [System.Collections.Generic.List[object]]::new()
    while ($Uri) {
        $r = Invoke-MgGraphRequest -Method GET -Uri $Uri -OutputType PSObject
        if ($r.value) { $items.AddRange([object[]]$r.value) }
        $Uri = $r.'@odata.nextLink'
    }
    $items
}

function Invoke-GraphBatch {
    # Takes a list of relative URLs and returns a hashtable URL -> body
    param(
        [Parameter(Mandatory)] [string[]]$Urls,
        [string]$ApiVersion = "beta",
        [int]$MaxAttempts = 4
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
            Write-Progress -Activity "Reading detected apps" `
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
        Write-Progress -Activity "Reading detected apps" -Completed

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

function Get-GroupDevices {
    param([Parameter(Mandatory)] [string]$GroupId)

    $uri = "https://graph.microsoft.com/v1.0/groups/$GroupId/transitiveMembers/microsoft.graph.device?`$select=id,deviceId,displayName&`$top=999"
    @(Invoke-GraphPaged -Uri $uri)
}

function Get-IntuneWindowsDevices {
    $sel = "id,deviceName,azureADDeviceId,userPrincipalName,lastSyncDateTime,operatingSystem"
    $uri = "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?`$filter=operatingSystem eq 'Windows'&`$select=$sel&`$top=1000"
    $map = @{}
    foreach ($d in (Invoke-GraphPaged -Uri $uri)) {
        if ($d.azureADDeviceId -and $d.azureADDeviceId -ne '00000000-0000-0000-0000-000000000000') {
            # on duplicates, keep the most recently synced record
            $current = $map[$d.azureADDeviceId]
            if (-not $current -or [datetime]$d.lastSyncDateTime -gt [datetime]$current.lastSyncDateTime) {
                $map[$d.azureADDeviceId] = $d
            }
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
    # Adds or removes devices from a group through Graph $batch.
    # 20 operations per call, individual status per item,
    # 429 goes back to the queue honoring Retry-After.
    param(
        [Parameter(Mandatory)] [string]$GroupId,
        [Parameter(Mandatory)] [string[]]$ObjectIds,
        [Parameter(Mandatory)] [ValidateSet("Add", "Remove")] [string]$Operation,
        [int]$MaxRounds = 6
    )

    $ok = 0
    $errors = [System.Collections.Generic.List[string]]::new()
    $queue = @($ObjectIds)
    $total = $queue.Count

    for ($round = 1; $round -le $MaxRounds -and $queue.Count -gt 0; $round++) {
        $retry = [System.Collections.Generic.List[string]]::new()
        $wait = 0

        for ($i = 0; $i -lt $queue.Count; $i += 20) {
            $chunk = @($queue[$i..([Math]::Min($i + 19, $queue.Count - 1))])
            $done = [Math]::Min($i + 20, $queue.Count)
            Write-Progress -Activity "$Operation in target group" `
                -Status "$done of $($queue.Count) (round $round) | ok: $ok" `
                -PercentComplete ([int](($done / $queue.Count) * 100))

            $reqs = for ($k = 0; $k -lt $chunk.Count; $k++) {
                if ($Operation -eq "Add") {
                    @{
                        id      = "$k"
                        method  = "POST"
                        url     = "/groups/$GroupId/members/`$ref"
                        headers = @{ "Content-Type" = "application/json" }
                        body    = @{ "@odata.id" = "https://graph.microsoft.com/v1.0/directoryObjects/$($chunk[$k])" }
                    }
                } else {
                    @{ id = "$k"; method = "DELETE"; url = "/groups/$GroupId/members/$($chunk[$k])/`$ref" }
                }
            }
            $body = @{ requests = @($reqs) } | ConvertTo-Json -Depth 6

            try {
                $r = Invoke-MgGraphRequest -Method POST -Uri "https://graph.microsoft.com/v1.0/`$batch" `
                     -Body $body -ContentType "application/json" -OutputType PSObject
            } catch {
                # the whole $batch call failed (network / 429 on the envelope): chunk goes back to the queue
                $chunk | ForEach-Object { $retry.Add($_) }
                $wait = [Math]::Max($wait, 15)
                continue
            }

            foreach ($resp in $r.responses) {
                $id  = $chunk[[int]$resp.id]
                $msg = "$($resp.body.error.message)"
                switch ($resp.status) {
                    { $_ -in 200, 204 } { $ok++; break }
                    429 {
                        $retry.Add($id)
                        $ra = 0; [int]::TryParse("$($resp.headers.'Retry-After')", [ref]$ra) | Out-Null
                        $wait = [Math]::Max($wait, [Math]::Max($ra, 5))
                        break
                    }
                    { $_ -ge 500 } { $retry.Add($id); $wait = [Math]::Max($wait, 10); break }
                    400 {
                        # already a member counts as success
                        if ($Operation -eq "Add" -and $msg -match 'already exist') { $ok++ }
                        else { $errors.Add("$id : HTTP 400 $msg") }
                        break
                    }
                    404 {
                        # on removal, "not a member" counts as success
                        if ($Operation -eq "Remove") { $ok++ } else { $errors.Add("$id : HTTP 404 (object does not exist) $msg") }
                        break
                    }
                    default { $errors.Add("$id : HTTP $($resp.status) $msg") }
                }
            }
        }

        $queue = @($retry)
        if ($queue.Count -gt 0 -and $round -lt $MaxRounds) {
            Write-Host "$($queue.Count) item(s) throttled or with transient errors. Next round in $wait s..." -ForegroundColor Yellow
            Start-Sleep -Seconds $wait
        }
    }
    Write-Progress -Activity "$Operation in target group" -Completed

    foreach ($id in $queue) { $errors.Add("$id : not completed after $MaxRounds rounds") }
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
#  INVENTORY THROUGH EXPORT (AppInvRawData)
# =====================================================================
function Get-AppInventoryExport {
    # Generates the tenant-wide "Discovered apps" report in a single request,
    # downloads the CSV and returns a hashtable IntuneDeviceId -> matching apps.
    param(
        [Parameter(Mandatory)] [string]$Filter,
        [Parameter(Mandatory)] [string]$Exclude,
        [int]$TimeoutMin = 20
    )

    $body = @{
        reportName = "AppInvRawData"
        format     = "csv"
        select     = @("DeviceId", "DeviceName", "ApplicationName", "ApplicationVersion", "Platform")
    } | ConvertTo-Json

    Write-Host "Requesting the AppInvRawData export from Intune..."
    $job = Invoke-MgGraphRequest -Method POST -Uri "https://graph.microsoft.com/beta/deviceManagement/reports/exportJobs" `
           -Body $body -ContentType "application/json" -OutputType PSObject

    $limit = (Get-Date).AddMinutes($TimeoutMin)
    do {
        Start-Sleep -Seconds 5
        $job = Invoke-MgGraphRequest -Method GET -OutputType PSObject `
               -Uri "https://graph.microsoft.com/beta/deviceManagement/reports/exportJobs('$($job.id)')"
        Write-Progress -Activity "AppInvRawData export" -Status "Status: $($job.status)"
        if ($job.status -eq 'failed') { throw "The Intune export returned 'failed'." }
        if ((Get-Date) -gt $limit)    { throw "The export did not finish within $TimeoutMin minutes." }
    } while ($job.status -ne 'completed')
    Write-Progress -Activity "AppInvRawData export" -Completed

    $tmp = Join-Path $env:TEMP ("AppInv_" + [guid]::NewGuid())
    New-Item -ItemType Directory -Path $tmp | Out-Null
    try {
        $zip = Join-Path $tmp "export.zip"
        Write-Host "Downloading the export..."
        Invoke-WebRequest -Uri $job.url -OutFile $zip -UseBasicParsing
        Expand-Archive -Path $zip -DestinationPath $tmp -Force
        $csv = Get-ChildItem -Path $tmp -Filter *.csv | Select-Object -First 1
        if (-not $csv) { throw "The export did not contain a CSV file." }

        Write-Host "Reading inventory ($([Math]::Round($csv.Length / 1MB, 1)) MB)..."
        $map = @{}
        # streaming: keeps only the Reader rows
        Import-Csv -Path $csv.FullName -Encoding UTF8 |
            Where-Object { $_.ApplicationName -match $Filter -and $_.ApplicationName -notmatch $Exclude } |
            ForEach-Object {
                $id = $_.DeviceId
                if (-not $map.ContainsKey($id)) { $map[$id] = [System.Collections.Generic.List[object]]::new() }
                $map[$id].Add([pscustomobject]@{ displayName = $_.ApplicationName; version = $_.ApplicationVersion })
            }
        Write-Host "Devices with Reader in the tenant inventory: $($map.Count)" -ForegroundColor Green
        $map
    } finally {
        Remove-Item -Path $tmp -Recurse -Force -ErrorAction SilentlyContinue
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

function Get-PatchInstallStatus {
    # Per-device install status of the app (same data as the "Device install status" blade).
    # Returns a hashtable IntuneDeviceId -> @{ State; Failed; Hex; Reason }
    param([Parameter(Mandatory)] [string]$AppId)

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
                $state = "$(& $get $row 'AppInstallState_loc','InstallState_loc','InstallState','AppInstallState')"
                $hex   = "$(& $get $row 'HexErrorCode')"
                if (-not $hex) {
                    $code = & $get $row 'ErrorCode'
                    if ($code) { $hex = '0x{0:X8}' -f ([int64]$code -band [int64]4294967295) }   # handles negative or positive codes
                }
                if ($hex -eq '0x00000000') { $hex = '' }
                # localized state text: matches English and Portuguese tenants
                $failed = $state -match 'fail|falh|erro|error'
                $map[$id] = [pscustomobject]@{ State = $state; Failed = $failed; Hex = $hex; Reason = Get-ErrorReason -Hex $hex }
            }
            $skip += @($r.Values).Count
        } while (@($r.Values).Count -gt 0 -and $skip -lt [int]$r.TotalRowCount)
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
        Write-Host "Outdated group: $($outdatedTarget.displayName)" -ForegroundColor Cyan
    }
    if ($ExceptionsGroup) {
        $exceptionsTarget = Get-EntraGroup -Group $ExceptionsGroup
        Assert-GroupWritable -Group $exceptionsTarget
        Write-Host "Exceptions group: $($exceptionsTarget.displayName)" -ForegroundColor Cyan
    }
    if ($outdatedTarget -and $exceptionsTarget -and $outdatedTarget.id -eq $exceptionsTarget.id) {
        throw "The outdated and exceptions groups must be different."
    }

    $g = Get-EntraGroup -Group $QueryGroup
    if (($outdatedTarget -and $outdatedTarget.id -eq $g.id) -or ($exceptionsTarget -and $exceptionsTarget.id -eq $g.id)) {
        throw "Target groups cannot be the query group."
    }
    Write-Host "Group: $($g.displayName)" -ForegroundColor Cyan

    $members = Get-GroupDevices -GroupId $g.id
    Write-Host "Devices in the group: $($members.Count)"
    if ($members.Count -eq 0) {
        Write-Host "The group has no devices (user-only groups are not supported)." -ForegroundColor Yellow
        return
    }

    Write-Host "Loading Windows devices from Intune..."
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
    if ($InventorySource -eq "Export") {
        try {
            $appsByDevice = Get-AppInventoryExport -Filter $cfg.AppFilter -Exclude $cfg.AppExclude
        } catch {
            Write-Host "Export failed ($($_.Exception.Message)). Falling back to per-device queries." -ForegroundColor Yellow
        }
    }
    $responses = @{}
    if (-not $appsByDevice) {
        $urls = @($inIntune | ForEach-Object { "/deviceManagement/managedDevices/$($_.Intune.id)?`$expand=detectedApps" })
        if ($urls) { $responses = Invoke-GraphBatch -Urls $urls }
    }

    # ---- Win32 patch package status ----
    $packageStatus = @{}
    $package = $null
    if ($ReadPackageStatus) {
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
        # outdated: devices below the latest version join; devices that updated leave
        Sync-TargetGroup -Group $outdatedTarget -Label "OUTDATED" `
            -Include $outdated `
            -Exclude @($report | Where-Object Status -eq 'UpToDate')
    }
    if ($exceptionsTarget) {
        # exceptions: devices that need action join; devices evaluated and no longer exceptions leave
        Sync-TargetGroup -Group $exceptionsTarget -Label "EXCEPTIONS" `
            -Include $exceptions `
            -Exclude @($report | Where-Object { $_.Exception -eq 'No' -and $_.Status -in 'UpToDate', 'Outdated' })
    }
}
catch {
    Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
}
