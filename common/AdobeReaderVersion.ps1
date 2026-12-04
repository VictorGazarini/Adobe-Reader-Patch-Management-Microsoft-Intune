<#
.SYNOPSIS
  Shared functions: which Adobe Reader version to use as the reference.

.DESCRIPTION
  Adobe publishes a new release in two places, not at the same time:

    API           Reader Download Center (rdc.adobe.io). Stable JSON, but it usually
                  lags days behind a release.
    Release notes Acrobat/Reader release notes page (Continuous track). Shows the
                  release on day 0, but it is HTML: if Adobe changes the page, the
                  reading fails and the API is used.

  A release-notes version is only accepted when its MSP already exists on Adobe's
  download server (HEAD request to the exact file the package will download).

  Resolution (-Source):
    Auto          highest version between the API and the release notes (MSP verified)
    Api           API only (previous behavior)
    ReleaseNotes  release notes only (MSP verified)
  An explicit -Override (e.g. "26.003.22182") always wins.

  Dot-sourced by the menu, the packaging scripts and the report.
  Compatible with Windows PowerShell 5.1.
#>

function ConvertTo-AdobeVersion {
    # "26.003.22182" -> [version] 26.3.22182 (or $null)
    param([string]$Text)
    if ($Text -notmatch '^\d+\.\d+\.\d+$') { return $null }
    try { [version]$Text } catch { $null }
}

function Get-AdobeMspInfo {
    # File name and URL of the cumulative MSP for a version / architecture / language
    param(
        [Parameter(Mandatory)] [string]$Version,
        [string]$Arch     = 'x86',
        [string]$Language = 'Single'
    )
    $verNum = $Version -replace '\.', ''
    if ($Arch -eq 'x64') {
        $name = "AcroRdrDCx64Upd${verNum}_MUI.msp"
        $url  = "https://ardownload2.adobe.com/pub/adobe/acrobat/win/AcrobatDC/$verNum/$name"
    } else {
        $suffix = if ($Language -eq 'MUI') { "_MUI" } else { "" }
        $name = "AcroRdrDCUpd$verNum$suffix.msp"
        $url  = "https://ardownload2.adobe.com/pub/adobe/reader/win/AcrobatDC/$verNum/$name"
    }
    [pscustomobject]@{ Name = $name; Url = $url }
}

function Test-AdobeMspAvailable {
    # $true when the MSP exists on Adobe's server (HEAD request, nothing is downloaded)
    param([Parameter(Mandatory)] [string]$Url)
    try {
        $ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
        $r = Invoke-WebRequest -Uri $Url -Method Head -UseBasicParsing -TimeoutSec 20 -UserAgent $ua
        return ($r.StatusCode -eq 200)
    } catch {
        return $false
    }
}

function Get-AdobeApiVersion {
    $url = "https://rdc.adobe.io/reader/products?lang=mui&site=enterprise&os=Windows%2011&api_key=dc-get-adobereader-cdn"
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $r = Invoke-RestMethod -Uri $url -TimeoutSec 20 -UseBasicParsing
        $t = "$($r.products.reader[0].version)"
        if (-not (ConvertTo-AdobeVersion $t)) { throw "unexpected response (format changed?): '$t'" }
        [pscustomobject]@{ Text = $t; Error = $null }
    } catch {
        [pscustomobject]@{ Text = $null; Error = $_.Exception.Message }
    }
}

function Get-AdobeReleaseNotesVersion {
    # Highest Continuous-track version listed on the release notes page.
    # Continuous builds are 2xxxx (e.g. 26.003.22182); Classic builds are 3xxxx and are ignored.
    $url = "https://www.adobe.com/devnet-docs/acrobatetk/tools/ReleaseNotesDC/index.html"
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        # adobe.com rejects the default PowerShell user agent with 403 (bot protection):
        # identify as a regular browser
        $headers = @{
            "Accept"          = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
            "Accept-Language" = "en-US,en;q=0.9"
        }
        $ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36 Edg/131.0.0.0"
        try {
            $html = (Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 30 -UserAgent $ua -Headers $headers).Content
        } catch {
            $code = 0
            try { $code = [int]$_.Exception.Response.StatusCode } catch { }
            if ($code -eq 403) {
                throw "HTTP 403 - blocked by Adobe's site or by the corporate proxy. Open $url in the browser of this machine: if it opens there, report it; if not, the proxy blocks it"
            }
            throw
        }
        $found = [regex]::Matches($html, '(?<![\d.])(\d{2})\.(\d{3})\.(2\d{4})(?![\d])') | ForEach-Object { $_.Value } | Select-Object -Unique
        if (-not $found) { throw "no Continuous version found on the page (layout changed?)" }
        $best = $found | Sort-Object { [version]$_ } -Descending | Select-Object -First 1
        [pscustomobject]@{ Text = $best; Error = $null }
    } catch {
        [pscustomobject]@{ Text = $null; Error = $_.Exception.Message }
    }
}

function Resolve-AdobeReaderVersion {
    # Returns the version to use, plus everything that was found (for display).
    param(
        [string]$Arch     = 'x86',
        [string]$Language = 'Single',
        [ValidateSet('Auto', 'Api', 'ReleaseNotes')]
        [string]$Source   = 'Auto',
        [string]$Override = ""
    )

    $res = [pscustomobject]@{
        ApiText        = $null; ApiError   = $null
        NotesText      = $null; NotesError = $null; NotesMsp = $null
        OverrideText   = $null; OverrideMsp = $null
        Text           = $null; Version    = $null; Chosen = $null
        Source         = $Source
        Msp            = $null
    }

    if ($Source -in 'Auto', 'Api') {
        $a = Get-AdobeApiVersion
        $res.ApiText = $a.Text; $res.ApiError = $a.Error
    }
    if ($Source -in 'Auto', 'ReleaseNotes') {
        $n = Get-AdobeReleaseNotesVersion
        $res.NotesText = $n.Text; $res.NotesError = $n.Error
        if ($n.Text) {
            # only checks the server when the release notes are ahead of the API
            if ($Source -eq 'ReleaseNotes' -or -not $res.ApiText -or ([version]$n.Text -gt [version]$res.ApiText)) {
                $res.NotesMsp = Test-AdobeMspAvailable -Url (Get-AdobeMspInfo -Version $n.Text -Arch $Arch -Language $Language).Url
            } else {
                $res.NotesMsp = $true    # same or older than the API: already published there
            }
        }
    }

    if ($Override) {
        if (-not (ConvertTo-AdobeVersion $Override)) { throw "Invalid version '$Override'. Use the format 26.003.22182." }
        $res.OverrideText = $Override
        $res.OverrideMsp  = Test-AdobeMspAvailable -Url (Get-AdobeMspInfo -Version $Override -Arch $Arch -Language $Language).Url
        $res.Text   = $Override
        $res.Chosen = "explicit -Version"
    } else {
        $candidates = @()
        if ($res.ApiText) { $candidates += [pscustomobject]@{ Text = $res.ApiText; From = "API" } }
        if ($res.NotesText -and $res.NotesMsp) { $candidates += [pscustomobject]@{ Text = $res.NotesText; From = "release notes" } }
        if ($candidates) {
            $best = $candidates | Sort-Object { [version]$_.Text } -Descending | Select-Object -First 1
            $res.Text   = $best.Text
            $res.Chosen = $best.From
        }
    }

    if ($res.Text) {
        $res.Version = ConvertTo-AdobeVersion $res.Text
        $res.Msp     = Get-AdobeMspInfo -Version $res.Text -Arch $Arch -Language $Language
    }
    $res
}

function Show-AdobeVersionTable {
    # Prints API x release notes x version in use
    param([Parameter(Mandatory)] $Resolved, [switch]$ShowUrl)

    $api = if ($Resolved.ApiText) { $Resolved.ApiText } elseif ($Resolved.ApiError) { "unavailable - $($Resolved.ApiError)" } else { "(not queried)" }
    Write-Host ("  Adobe API (Download Center) : {0}" -f $api) -ForegroundColor $(if ($Resolved.ApiText) { "Gray" } else { "Red" })

    if ($Resolved.NotesText) {
        $msp = if ($Resolved.NotesMsp) { "MSP available" } else { "MSP NOT on the server yet - ignored" }
        Write-Host ("  Release notes (HTML)        : {0} ({1})" -f $Resolved.NotesText, $msp) -ForegroundColor $(if ($Resolved.NotesMsp) { "Gray" } else { "Yellow" })
    } elseif ($Resolved.NotesError) {
        Write-Host ("  Release notes (HTML)        : unavailable - {0}" -f $Resolved.NotesError) -ForegroundColor Yellow
    } else {
        Write-Host  "  Release notes (HTML)        : (not queried)" -ForegroundColor DarkGray
    }

    if ($Resolved.OverrideText) {
        $msp = if ($Resolved.OverrideMsp) { "MSP available" } else { "MSP NOT FOUND on the server" }
        Write-Host ("  Manual version              : {0} ({1})" -f $Resolved.OverrideText, $msp) -ForegroundColor $(if ($Resolved.OverrideMsp) { "Gray" } else { "Red" })
    }

    if ($Resolved.Text) {
        $note = ""
        if (-not $Resolved.OverrideText -and $Resolved.ApiText -and $Resolved.Text -ne $Resolved.ApiText) { $note = "  <- newer than the API" }
        Write-Host ("  Version in use              : {0} (from {1}, mode {2}){3}" -f $Resolved.Text, $Resolved.Chosen, $Resolved.Source, $note) -ForegroundColor Green
        if ($ShowUrl) { Write-Host ("  MSP                         : {0}" -f $Resolved.Msp.Url) -ForegroundColor DarkGray }
    } else {
        Write-Host "  Version in use              : NONE - no source returned a usable version" -ForegroundColor Red
    }
}
