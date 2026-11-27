<#
.SYNOPSIS
  Relatório do Adobe Reader nos dispositivos de um grupo do Entra ID.

.DESCRIPTION
  1. Valida a API da Adobe (rdc.adobe.io) e obtém a última versão publicada.
  2. Lê os dispositivos do grupo (inclui grupos aninhados).
  3. Cruza com os dispositivos gerenciados do Intune e consulta os apps
     detectados de cada um (Graph $batch, 20 por requisição).
  4. Classifica: Atualizado / Desatualizado / Sem Reader / Fora do Intune.
  5. Mostra o resumo e exporta CSV.

  Requer o módulo Microsoft.Graph.Authentication.
  Permissões (delegadas): DeviceManagementManagedDevices.Read.All,
                          GroupMember.Read.All, Device.Read.All

.EXAMPLE
  .\Get-AdobeReaderGroupReport.ps1 -Grupo "GRP-Intune-Windows-Piloto"

.EXAMPLE
  .\Get-AdobeReaderGroupReport.ps1 -SomenteValidarApi
#>
[CmdletBinding()]
param(
    [string]$Grupo,                 # nome ou ObjectId do grupo
    [switch]$SomenteValidarApi
)

$ErrorActionPreference = "Stop"

# =====================================================================
#  CONFIGURAÇÃO — edite só aqui
# =====================================================================
function Get-ScriptConfig {
    [pscustomobject]@{
        AdobeApi   = "https://rdc.adobe.io/reader/products?lang=mui&site=enterprise&os=Windows%2011&api_key=dc-get-adobereader-cdn"
        # Regex do nome do app no inventário do Intune
        FiltroApp  = '^Adobe Acrobat( Reader)?( DC)?( \(64-bit\))?( - .+)?$|^Adobe Acrobat Reader'
        # Regex do que NÃO é Reader (evita contar o Pro/Standard antigo)
        ExcluirApp = '\bPro\b|Standard|Customization|Language Pack|Update'
        PastaSaida = Join-Path $env:USERPROFILE "Desktop"
        Scopes     = @("DeviceManagementManagedDevices.Read.All", "GroupMember.Read.All", "Device.Read.All")
    }
}

# =====================================================================
#  1. API DA ADOBE
# =====================================================================
function Test-AdobeApi {
    param([Parameter(Mandatory)] [string]$Url)

    Write-Host "`nValidando API da Adobe..." -ForegroundColor Cyan
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    try {
        $resp = Invoke-RestMethod -Uri $Url -TimeoutSec 20 -UseBasicParsing
    } catch {
        Write-Host "API INDISPONÍVEL: $($_.Exception.Message)" -ForegroundColor Red
        return $null
    }

    $raw = $resp.products.reader[0].version
    if (-not $raw) {
        Write-Host "API respondeu, mas sem 'products.reader[0].version'. O formato pode ter mudado." -ForegroundColor Red
        return $null
    }

    try { $ver = [version]$raw } catch {
        Write-Host "Versão em formato inesperado: $raw" -ForegroundColor Red
        return $null
    }

    Write-Host "API OK - última versão do Reader: $raw" -ForegroundColor Green
    [pscustomobject]@{ Texto = $raw; Versao = $ver }
}

# =====================================================================
#  2. GRAPH — helpers
# =====================================================================
function Connect-GraphSeNecessario {
    param([string[]]$Scopes)

    if (-not (Get-Module -ListAvailable Microsoft.Graph.Authentication)) {
        throw "Módulo Microsoft.Graph.Authentication não encontrado."
    }
    $ctx = Get-MgContext
    $faltando = if ($ctx) { $Scopes | Where-Object { $ctx.Scopes -notcontains $_ } } else { $Scopes }
    if ($faltando) {
        Connect-MgGraph -Scopes $Scopes -NoWelcome
    }
    Write-Host "Conectado ao Graph como $((Get-MgContext).Account)" -ForegroundColor Green
}

function Invoke-GraphPaged {
    param([Parameter(Mandatory)] [string]$Uri)

    $itens = [System.Collections.Generic.List[object]]::new()
    while ($Uri) {
        $r = Invoke-MgGraphRequest -Method GET -Uri $Uri -OutputType PSObject
        if ($r.value) { $itens.AddRange([object[]]$r.value) }
        $Uri = $r.'@odata.nextLink'
    }
    $itens
}

function Invoke-GraphBatch {
    # Recebe uma lista de URLs relativas e devolve hashtable id -> body
    param(
        [Parameter(Mandatory)] [string[]]$Urls,
        [string]$Versao = "beta",
        [int]$MaxTentativas = 4
    )

    $resultados = @{}
    $pendentes  = [ordered]@{}
    for ($i = 0; $i -lt $Urls.Count; $i++) { $pendentes["$i"] = $Urls[$i] }

    $tentativa = 0
    while ($pendentes.Count -gt 0 -and $tentativa -lt $MaxTentativas) {
        $tentativa++
        $ids = @($pendentes.Keys)
        $falhas = [ordered]@{}
        $espera = 0

        for ($p = 0; $p -lt $ids.Count; $p += 20) {
            $lote = $ids[$p..([Math]::Min($p + 19, $ids.Count - 1))]
            $body = @{ requests = @($lote | ForEach-Object { @{ id = $_; method = "GET"; url = $pendentes[$_] } }) } |
                    ConvertTo-Json -Depth 5

            $feitos = [Math]::Min($p + 20, $ids.Count)
            Write-Progress -Activity "Consultando apps detectados" `
                -Status "$feitos de $($ids.Count) (tentativa $tentativa)" `
                -PercentComplete ([int](($feitos / $ids.Count) * 100))

            $r = Invoke-MgGraphRequest -Method POST -Uri "https://graph.microsoft.com/$Versao/`$batch" `
                 -Body $body -ContentType "application/json" -OutputType PSObject

            foreach ($resp in $r.responses) {
                if ($resp.status -eq 200) {
                    $resultados[$resp.id] = $resp.body
                } else {
                    $falhas[$resp.id] = $pendentes[$resp.id]
                    if ($resp.status -eq 429 -and $resp.headers.'Retry-After') {
                        $espera = [Math]::Max($espera, [int]$resp.headers.'Retry-After')
                    }
                }
            }
        }
        Write-Progress -Activity "Consultando apps detectados" -Completed

        $pendentes = $falhas
        if ($pendentes.Count -gt 0 -and $tentativa -lt $MaxTentativas) {
            $espera = [Math]::Max($espera, 5 * $tentativa)
            Write-Host "$($pendentes.Count) requisição(ões) falharam. Nova tentativa em $espera s..." -ForegroundColor Yellow
            Start-Sleep -Seconds $espera
        }
    }

    if ($pendentes.Count -gt 0) {
        Write-Host "$($pendentes.Count) dispositivo(s) não puderam ser consultados." -ForegroundColor Yellow
    }

    # converte índice de volta para a URL original
    $saida = @{}
    foreach ($k in $resultados.Keys) { $saida[$Urls[[int]$k]] = $resultados[$k] }
    $saida
}

# =====================================================================
#  3. GRUPO E DISPOSITIVOS
# =====================================================================
function Get-EntraGroup {
    param([Parameter(Mandatory)] [string]$Grupo)

    if ($Grupo -match '^[0-9a-fA-F-]{36}$') {
        return Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/groups/$Grupo`?`$select=id,displayName" -OutputType PSObject
    }
    $nome = $Grupo -replace "'", "''"
    $g = @(Invoke-GraphPaged -Uri "https://graph.microsoft.com/v1.0/groups?`$filter=displayName eq '$nome'&`$select=id,displayName")
    if ($g.Count -eq 0) { throw "Grupo '$Grupo' não encontrado." }
    if ($g.Count -gt 1) { throw "Mais de um grupo com o nome '$Grupo'. Use o ObjectId." }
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
    $mapa = @{}
    foreach ($d in (Invoke-GraphPaged -Uri $uri)) {
        if ($d.azureADDeviceId -and $d.azureADDeviceId -ne '00000000-0000-0000-0000-000000000000') {
            # se houver duplicado, fica o que sincronizou por último
            $atual = $mapa[$d.azureADDeviceId]
            if (-not $atual -or [datetime]$d.lastSyncDateTime -gt [datetime]$atual.lastSyncDateTime) {
                $mapa[$d.azureADDeviceId] = $d
            }
        }
    }
    $mapa
}

# =====================================================================
#  4. CLASSIFICAÇÃO
# =====================================================================
function Get-ReaderFromDetectedApps {
    param($Apps, [string]$Filtro, [string]$Excluir)

    $reader = @($Apps | Where-Object { $_.displayName -match $Filtro -and $_.displayName -notmatch $Excluir })
    if (-not $reader) { return $null }

    # se houver mais de uma entrada, pega a maior versão
    $reader | ForEach-Object {
        $v = $null
        try { $v = [version](($_.version -replace '[^\d\.]', '').Trim('.')) } catch { }
        [pscustomobject]@{ Nome = $_.displayName; Texto = $_.version; Versao = $v }
    } | Sort-Object Versao -Descending | Select-Object -First 1
}

# =====================================================================
#  EXECUÇÃO
#  (usa "return" em vez de "exit" para não fechar o ISE)
# =====================================================================
try {
    $cfg = Get-ScriptConfig

    $latest = Test-AdobeApi -Url $cfg.AdobeApi
    if ($SomenteValidarApi) { return }
    if (-not $latest) { Write-Host "Sem a versão de referência não dá para comparar. Encerrando." -ForegroundColor Red; return }

    if (-not $Grupo) { $Grupo = Read-Host "`nNome ou ObjectId do grupo" }
    if (-not $Grupo) { return }

    Connect-GraphSeNecessario -Scopes $cfg.Scopes

    $g = Get-EntraGroup -Grupo $Grupo
    Write-Host "Grupo: $($g.displayName)" -ForegroundColor Cyan

    $membros = Get-GroupDevices -GroupId $g.id
    Write-Host "Dispositivos no grupo: $($membros.Count)"
    if ($membros.Count -eq 0) {
        Write-Host "O grupo não tem dispositivos (grupos só de usuários não são suportados)." -ForegroundColor Yellow
        return
    }

    Write-Host "Carregando dispositivos Windows do Intune..."
    $intune = Get-IntuneWindowsDevices

    $pares = foreach ($m in $membros) {
        [pscustomobject]@{ Entra = $m; Intune = $intune[$m.deviceId] }
    }
    $noIntune = @($pares | Where-Object { $_.Intune })

    $urls = @($noIntune | ForEach-Object { "/deviceManagement/managedDevices/$($_.Intune.id)?`$expand=detectedApps" })
    $respostas = if ($urls) { Invoke-GraphBatch -Urls $urls } else { @{} }

    $relatorio = foreach ($p in $pares) {
        $linha = [ordered]@{
            Dispositivo     = $p.Entra.displayName
            Usuario         = $null
            UltimoSync      = $null
            Status          = $null
            VersaoInstalada = $null
            UltimaVersao    = $latest.Texto
            AppDetectado    = $null
        }

        if (-not $p.Intune) {
            $linha.Status = "Fora do Intune"
        } else {
            $linha.Usuario    = $p.Intune.userPrincipalName
            $linha.UltimoSync = ([datetime]$p.Intune.lastSyncDateTime).ToString("dd/MM/yyyy HH:mm")
            $body = $respostas["/deviceManagement/managedDevices/$($p.Intune.id)?`$expand=detectedApps"]

            if (-not $body) {
                $linha.Status = "Erro na consulta"
            } else {
                $r = Get-ReaderFromDetectedApps -Apps $body.detectedApps -Filtro $cfg.FiltroApp -Excluir $cfg.ExcluirApp
                if (-not $r) {
                    $linha.Status = "Sem Reader"
                } else {
                    $linha.VersaoInstalada = $r.Texto
                    $linha.AppDetectado    = $r.Nome
                    $linha.Status = if (-not $r.Versao) { "Versão ilegível" }
                                    elseif ($r.Versao -lt $latest.Versao) { "Desatualizado" }
                                    else { "Atualizado" }
                }
            }
        }
        [pscustomobject]$linha
    }

    # ---- Resumo ----
    Write-Host "`n===== RESUMO - $($g.displayName) =====" -ForegroundColor Cyan
    Write-Host "Última versão Adobe: $($latest.Texto)"
    $relatorio | Group-Object Status | Sort-Object Count -Descending |
        Select-Object @{n = 'Status'; e = { $_.Name } }, Count | Format-Table -AutoSize | Out-Host

    $comReader = @($relatorio | Where-Object { $_.Status -in 'Atualizado', 'Desatualizado' })
    if ($comReader) {
        Write-Host "Versões encontradas:" -ForegroundColor Cyan
        $comReader | Group-Object VersaoInstalada | Sort-Object Count -Descending |
            Select-Object @{n = 'Versao'; e = { $_.Name } }, Count | Format-Table -AutoSize | Out-Host
    }

    $desat = @($relatorio | Where-Object Status -eq 'Desatualizado')
    if ($desat) {
        Write-Host "Desatualizados (até 20):" -ForegroundColor Yellow
        $desat | Select-Object -First 20 Dispositivo, VersaoInstalada, UltimoSync, Usuario | Format-Table -AutoSize | Out-Host
    }

    # ---- Exporta ----
    $nomeArq = "AdobeReader_{0}_{1}.csv" -f ($g.displayName -replace '[\\/:*?"<>|\s]', '_'), (Get-Date -Format "yyyyMMdd_HHmm")
    $csv = Join-Path $cfg.PastaSaida $nomeArq
    $relatorio | Export-Csv -Path $csv -NoTypeInformation -Delimiter ";" -Encoding UTF8
    Write-Host "Relatório completo: $csv" -ForegroundColor Green
}
catch {
    Write-Host "Erro: $($_.Exception.Message)" -ForegroundColor Red
}
