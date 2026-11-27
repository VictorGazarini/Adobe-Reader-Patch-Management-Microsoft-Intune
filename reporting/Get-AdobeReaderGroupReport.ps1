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
  6. (Opcional) Adiciona os DESATUALIZADOS num grupo de destino do Entra
     via Graph $batch (20 operações por chamada, status por item, respeita
     Retry-After) e, se ativado, remove do destino quem já atualizou.

  Inventário: por padrão usa o export AppInvRawData do Intune (uma única
  requisição para o tenant todo). Se o export falhar, cai para a consulta
  por dispositivo automaticamente.

  Requer o módulo Microsoft.Graph.Authentication.
  Permissões (delegadas): DeviceManagementManagedDevices.Read.All,
                          DeviceManagementApps.Read.All,
                          Device.Read.All, GroupMember.Read.All
                          (GroupMember.ReadWrite.All quando altera o destino)

  Uso: edite as variáveis abaixo e aperte F5 no ISE.
#>

# =====================================================================
#  VARIÁVEIS — edite só aqui
# =====================================================================
$GrupoConsulta = ""                                       # nome ou ObjectId do grupo que será analisado
$GrupoDestino  = ""                                       # nome ou ObjectId do grupo que recebe os desatualizados ("" = não alimenta)

$Simular                 = $true    # $true = só mostra o que faria no destino | $false = aplica
$RemoverQuemAtualizou    = $false   # $true = tira do destino quem já está atualizado
$SomenteValidarApi       = $false   # $true = só testa a API da Adobe e para

$FonteInventario         = "Export" # "Export" = relatório AppInvRawData do Intune (rápido p/ volume massivo)
                                    # "PorDispositivo" = detectedApps de cada máquina via $batch

# =====================================================================

$ErrorActionPreference = "Stop"

function Get-ScriptConfig {
    $escrita = $GrupoDestino -and -not $Simular
    [pscustomobject]@{
        AdobeApi   = "https://rdc.adobe.io/reader/products?lang=mui&site=enterprise&os=Windows%2011&api_key=dc-get-adobereader-cdn"
        # Regex do nome do app no inventário do Intune
        FiltroApp  = '^Adobe Acrobat( Reader)?( DC)?( \(64-bit\))?( - .+)?$|^Adobe Acrobat Reader'
        # Regex do que NÃO é Reader (evita contar o Pro/Standard antigo)
        ExcluirApp = '\bPro\b|Standard|Customization|Language Pack|Update'
        PastaSaida = Join-Path $env:USERPROFILE "Desktop"
        Scopes     = @("DeviceManagementManagedDevices.Read.All", "DeviceManagementApps.Read.All", "Device.Read.All",
                       $(if ($escrita) { "GroupMember.ReadWrite.All" } else { "GroupMember.Read.All" }))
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
    $faltando = $Scopes
    if ($ctx) { $faltando = @($Scopes | Where-Object { $ctx.Scopes -notcontains $_ }) }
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
        return Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/groups/$Grupo`?`$select=id,displayName,groupTypes,onPremisesSyncEnabled" -OutputType PSObject
    }
    $nome = $Grupo -replace "'", "''"
    $g = @(Invoke-GraphPaged -Uri "https://graph.microsoft.com/v1.0/groups?`$filter=displayName eq '$nome'&`$select=id,displayName,groupTypes,onPremisesSyncEnabled")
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

function Get-GroupDirectDeviceIds {
    # membros DIRETOS do tipo dispositivo (ObjectId do Entra)
    param([Parameter(Mandatory)] [string]$GroupId)

    $uri = "https://graph.microsoft.com/v1.0/groups/$GroupId/members/microsoft.graph.device?`$select=id&`$top=999"
    $set = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($m in (Invoke-GraphPaged -Uri $uri)) { [void]$set.Add($m.id) }
    , $set
}

function Assert-GrupoEditavel {
    param([Parameter(Mandatory)] $Grupo)

    if ($Grupo.groupTypes -contains 'DynamicMembership') {
        throw "O grupo de destino '$($Grupo.displayName)' é dinâmico. Use um grupo atribuído (assigned)."
    }
    if ($Grupo.onPremisesSyncEnabled) {
        throw "O grupo de destino '$($Grupo.displayName)' vem do AD on-premises e não pode ser alterado pelo Graph."
    }
}

# =====================================================================
#  BULK — adicionar e remover membros
# =====================================================================
function Invoke-GroupMembershipBatch {
    # Adiciona ou remove dispositivos de um grupo via Graph $batch.
    # 20 operações por chamada, status individual por item,
    # 429 volta para a fila respeitando o Retry-After.
    param(
        [Parameter(Mandatory)] [string]$GroupId,
        [Parameter(Mandatory)] [string[]]$ObjectIds,
        [Parameter(Mandatory)] [ValidateSet("Adicionar", "Remover")] [string]$Operacao,
        [int]$MaxRodadas = 6
    )

    $ok = 0
    $erros = [System.Collections.Generic.List[string]]::new()
    $fila = @($ObjectIds)
    $total = $fila.Count

    for ($rodada = 1; $rodada -le $MaxRodadas -and $fila.Count -gt 0; $rodada++) {
        $reenviar = [System.Collections.Generic.List[string]]::new()
        $espera = 0

        for ($i = 0; $i -lt $fila.Count; $i += 20) {
            $lote = @($fila[$i..([Math]::Min($i + 19, $fila.Count - 1))])
            $feitos = [Math]::Min($i + 20, $fila.Count)
            Write-Progress -Activity "$Operacao no grupo de destino" `
                -Status "$feitos de $($fila.Count) (rodada $rodada) | ok: $ok" `
                -PercentComplete ([int](($feitos / $fila.Count) * 100))

            $reqs = for ($k = 0; $k -lt $lote.Count; $k++) {
                if ($Operacao -eq "Adicionar") {
                    @{
                        id      = "$k"
                        method  = "POST"
                        url     = "/groups/$GroupId/members/`$ref"
                        headers = @{ "Content-Type" = "application/json" }
                        body    = @{ "@odata.id" = "https://graph.microsoft.com/v1.0/directoryObjects/$($lote[$k])" }
                    }
                } else {
                    @{ id = "$k"; method = "DELETE"; url = "/groups/$GroupId/members/$($lote[$k])/`$ref" }
                }
            }
            $body = @{ requests = @($reqs) } | ConvertTo-Json -Depth 6

            try {
                $r = Invoke-MgGraphRequest -Method POST -Uri "https://graph.microsoft.com/v1.0/`$batch" `
                     -Body $body -ContentType "application/json" -OutputType PSObject
            } catch {
                # a chamada $batch inteira falhou (rede/429 no envelope): lote volta para a fila
                $lote | ForEach-Object { $reenviar.Add($_) }
                $espera = [Math]::Max($espera, 15)
                continue
            }

            foreach ($resp in $r.responses) {
                $id  = $lote[[int]$resp.id]
                $msg = "$($resp.body.error.message)"
                switch ($resp.status) {
                    { $_ -in 200, 204 } { $ok++; break }
                    429 {
                        $reenviar.Add($id)
                        $ra = 0; [int]::TryParse("$($resp.headers.'Retry-After')", [ref]$ra) | Out-Null
                        $espera = [Math]::Max($espera, [Math]::Max($ra, 5))
                        break
                    }
                    { $_ -ge 500 } { $reenviar.Add($id); $espera = [Math]::Max($espera, 10); break }
                    400 {
                        # já era membro conta como sucesso
                        if ($Operacao -eq "Adicionar" -and $msg -match 'already exist') { $ok++ }
                        else { $erros.Add("$id : HTTP 400 $msg") }
                        break
                    }
                    404 {
                        # ao remover, "não é membro" conta como sucesso
                        if ($Operacao -eq "Remover") { $ok++ } else { $erros.Add("$id : HTTP 404 (objeto não existe) $msg") }
                        break
                    }
                    default { $erros.Add("$id : HTTP $($resp.status) $msg") }
                }
            }
        }

        $fila = @($reenviar)
        if ($fila.Count -gt 0 -and $rodada -lt $MaxRodadas) {
            Write-Host "$($fila.Count) item(ns) com throttling/erro temporário. Nova rodada em $espera s..." -ForegroundColor Yellow
            Start-Sleep -Seconds $espera
        }
    }
    Write-Progress -Activity "$Operacao no grupo de destino" -Completed

    foreach ($id in $fila) { $erros.Add("$id : não concluído após $MaxRodadas rodadas") }
    [pscustomobject]@{ Total = $total; Sucesso = $ok; Erros = $erros }
}

function Show-ErrosBatch {
    # mostra até 10 erros na tela e salva todos num arquivo (útil em volume massivo)
    param($Resultado, [string]$Pasta, [string]$Prefixo)
    if (-not $Resultado.Erros.Count) { return }
    $Resultado.Erros | Select-Object -First 10 | ForEach-Object { Write-Host "  ERRO $_" -ForegroundColor Red }
    $arq = Join-Path $Pasta ("AdobeReader_Erros_{0}_{1}.txt" -f $Prefixo, (Get-Date -Format "yyyyMMdd_HHmm"))
    $Resultado.Erros | Set-Content -Path $arq -Encoding UTF8
    Write-Host "  Lista completa de erros: $arq" -ForegroundColor Yellow
}

# =====================================================================
#  INVENTÁRIO VIA EXPORT (AppInvRawData)
# =====================================================================
function Get-AppInventoryExport {
    # Gera o relatório "Discovered apps" do tenant todo numa única requisição,
    # baixa o CSV e devolve hashtable IntuneDeviceId -> apps que batem no filtro.
    param(
        [Parameter(Mandatory)] [string]$Filtro,
        [Parameter(Mandatory)] [string]$Excluir,
        [int]$TimeoutMin = 20
    )

    $body = @{
        reportName = "AppInvRawData"
        format     = "csv"
        select     = @("DeviceId", "DeviceName", "ApplicationName", "ApplicationVersion", "Platform")
    } | ConvertTo-Json

    Write-Host "Solicitando export AppInvRawData ao Intune..."
    $job = Invoke-MgGraphRequest -Method POST -Uri "https://graph.microsoft.com/beta/deviceManagement/reports/exportJobs" `
           -Body $body -ContentType "application/json" -OutputType PSObject

    $limite = (Get-Date).AddMinutes($TimeoutMin)
    do {
        Start-Sleep -Seconds 5
        $job = Invoke-MgGraphRequest -Method GET -OutputType PSObject `
               -Uri "https://graph.microsoft.com/beta/deviceManagement/reports/exportJobs('$($job.id)')"
        Write-Progress -Activity "Export AppInvRawData" -Status "Status: $($job.status)"
        if ($job.status -eq 'failed') { throw "Export do Intune retornou 'failed'." }
        if ((Get-Date) -gt $limite)   { throw "Export não terminou em $TimeoutMin minutos." }
    } while ($job.status -ne 'completed')
    Write-Progress -Activity "Export AppInvRawData" -Completed

    $tmp = Join-Path $env:TEMP ("AppInv_" + [guid]::NewGuid())
    New-Item -ItemType Directory -Path $tmp | Out-Null
    try {
        $zip = Join-Path $tmp "export.zip"
        Write-Host "Baixando export..."
        Invoke-WebRequest -Uri $job.url -OutFile $zip -UseBasicParsing
        Expand-Archive -Path $zip -DestinationPath $tmp -Force
        $csv = Get-ChildItem -Path $tmp -Filter *.csv | Select-Object -First 1
        if (-not $csv) { throw "O export não trouxe CSV." }

        Write-Host "Lendo inventário ($([Math]::Round($csv.Length / 1MB, 1)) MB)..."
        $mapa = @{}
        # streaming: só guarda as linhas do Reader
        Import-Csv -Path $csv.FullName -Encoding UTF8 |
            Where-Object { $_.ApplicationName -match $Filtro -and $_.ApplicationName -notmatch $Excluir } |
            ForEach-Object {
                $id = $_.DeviceId
                if (-not $mapa.ContainsKey($id)) { $mapa[$id] = [System.Collections.Generic.List[object]]::new() }
                $mapa[$id].Add([pscustomobject]@{ displayName = $_.ApplicationName; version = $_.ApplicationVersion })
            }
        Write-Host "Dispositivos com Reader no inventário do tenant: $($mapa.Count)" -ForegroundColor Green
        $mapa
    } finally {
        Remove-Item -Path $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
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

    if (-not $GrupoConsulta) { Write-Host "Preencha `$GrupoConsulta no topo do script." -ForegroundColor Red; return }

    Connect-GraphSeNecessario -Scopes $cfg.Scopes

    # valida o destino ANTES de gastar tempo com a consulta
    $dest = $null
    if ($GrupoDestino) {
        $dest = Get-EntraGroup -Grupo $GrupoDestino
        Assert-GrupoEditavel -Grupo $dest
        Write-Host "Grupo de destino: $($dest.displayName)" -ForegroundColor Cyan
    }

    $g = Get-EntraGroup -Grupo $GrupoConsulta
    if ($dest -and $dest.id -eq $g.id) { throw "O grupo de destino não pode ser o mesmo grupo de consulta." }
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

    # ---- Inventário de apps ----
    $appsPorDevice = $null
    if ($FonteInventario -eq "Export") {
        try {
            $appsPorDevice = Get-AppInventoryExport -Filtro $cfg.FiltroApp -Excluir $cfg.ExcluirApp
        } catch {
            Write-Host "Export falhou ($($_.Exception.Message)). Usando consulta por dispositivo." -ForegroundColor Yellow
        }
    }
    $respostas = @{}
    if (-not $appsPorDevice) {
        $urls = @($noIntune | ForEach-Object { "/deviceManagement/managedDevices/$($_.Intune.id)?`$expand=detectedApps" })
        if ($urls) { $respostas = Invoke-GraphBatch -Urls $urls }
    }

    $relatorio = foreach ($p in $pares) {
        $linha = [ordered]@{
            Dispositivo     = $p.Entra.displayName
            EntraObjectId   = $p.Entra.id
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
            if ($appsPorDevice) {
                $apps = $appsPorDevice[$p.Intune.id]      # sem entrada = sem Reader no inventário
                $consultou = $true
            } else {
                $body = $respostas["/deviceManagement/managedDevices/$($p.Intune.id)?`$expand=detectedApps"]
                $apps = $body.detectedApps
                $consultou = [bool]$body
            }

            if (-not $consultou) {
                $linha.Status = "Erro na consulta"
            } else {
                $r = Get-ReaderFromDetectedApps -Apps $apps -Filtro $cfg.FiltroApp -Excluir $cfg.ExcluirApp
                if (-not $r) {
                    $linha.Status = "Sem Reader"
                } else {
                    $linha.VersaoInstalada = $r.Texto
                    $linha.AppDetectado    = $r.Nome
                    if (-not $r.Versao)                   { $linha.Status = "Versão ilegível" }
                    elseif ($r.Versao -lt $latest.Versao) { $linha.Status = "Desatualizado" }
                    else                                  { $linha.Status = "Atualizado" }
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

    # ---- Alimenta o grupo de destino ----
    if ($dest) {
        Write-Host "`n===== GRUPO DE DESTINO - $($dest.displayName) =====" -ForegroundColor Cyan
        $atuais = Get-GroupDirectDeviceIds -GroupId $dest.id

        $adicionar = @($desat | Where-Object { -not $atuais.Contains($_.EntraObjectId) })
        $remover = @()
        if ($RemoverQuemAtualizou) {
            $remover = @($relatorio | Where-Object { $_.Status -eq 'Atualizado' -and $atuais.Contains($_.EntraObjectId) })
        }

        Write-Host "Membros atuais (dispositivos): $($atuais.Count)"
        Write-Host "Desatualizados já no destino:  $($desat.Count - $adicionar.Count)"
        Write-Host "A adicionar:                   $($adicionar.Count)" -ForegroundColor Yellow
        if ($RemoverQuemAtualizou) { Write-Host "A remover (já atualizados):    $($remover.Count)" -ForegroundColor Yellow }

        if ($Simular) {
            if ($adicionar) { Write-Host "`nSeriam adicionados (até 20):"; $adicionar | Select-Object -First 20 Dispositivo, VersaoInstalada | Format-Table -AutoSize | Out-Host }
            if ($remover)   { Write-Host "Seriam removidos (até 20):";     $remover   | Select-Object -First 20 Dispositivo, VersaoInstalada | Format-Table -AutoSize | Out-Host }
            Write-Host "SIMULAÇÃO: nada foi alterado. Troque `$Simular para `$false para aplicar." -ForegroundColor Yellow
        } else {
            if ($adicionar) {
                $r = Invoke-GroupMembershipBatch -GroupId $dest.id -ObjectIds @($adicionar.EntraObjectId) -Operacao Adicionar
                Write-Host "Adicionados: $($r.Sucesso) de $($r.Total) | Erros: $($r.Erros.Count)" -ForegroundColor Green
                Show-ErrosBatch -Resultado $r -Pasta $cfg.PastaSaida -Prefixo "Adicionar"
            }
            if ($remover) {
                $r = Invoke-GroupMembershipBatch -GroupId $dest.id -ObjectIds @($remover.EntraObjectId) -Operacao Remover
                Write-Host "Removidos: $($r.Sucesso) de $($r.Total) | Erros: $($r.Erros.Count)" -ForegroundColor Green
                Show-ErrosBatch -Resultado $r -Pasta $cfg.PastaSaida -Prefixo "Remover"
            }
            if (-not $adicionar -and -not $remover) { Write-Host "Nada a alterar no destino." -ForegroundColor Green }
        }
    }
}
catch {
    Write-Host "Erro: $($_.Exception.Message)" -ForegroundColor Red
}
