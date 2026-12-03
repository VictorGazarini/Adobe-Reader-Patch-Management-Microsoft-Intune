<#
.SYNOPSIS
  Relatório do Adobe Reader nos dispositivos de um grupo do Entra ID.

.DESCRIPTION
  1. Valida a API da Adobe (rdc.adobe.io) e obtém a última versão publicada.
  2. Lê os dispositivos do grupo (inclui grupos aninhados).
  3. Cruza com os dispositivos gerenciados do Intune e consulta os apps
     detectados de cada um (Graph $batch, 20 por requisição).
  4. Classifica: Atualizado / Desatualizado / Sem Reader / Fora do Intune.
  5. Lê o status de instalação do pacote Win32 do patch (criado pelo
     New-AdobeReaderIntunePackage.ps1) e marca as EXCEÇÕES: máquinas
     desatualizadas em que o pacote falhou (com o código e o motivo)
     ou que estão sem sync há muitos dias.
  6. Mostra o resumo e exporta CSV.
  7. (Opcional) Alimenta dois grupos do Entra via Graph $batch
     (20 operações por chamada, status por item, respeita Retry-After):
       - Desatualizados: todos abaixo da última versão (acompanhamento)
       - Exceções: só quem precisa de ação humana
     e, se ativado, remove de cada grupo quem não se encaixa mais.

  Inventário: por padrão usa o export AppInvRawData do Intune (uma única
  requisição para o tenant todo). Se o export falhar, cai para a consulta
  por dispositivo automaticamente.

  Requer o módulo Microsoft.Graph.Authentication.
  Permissões (delegadas): DeviceManagementManagedDevices.Read.All,
                          DeviceManagementApps.Read.All,
                          Device.Read.All, GroupMember.Read.All
                          (GroupMember.ReadWrite.All quando altera o destino)

  Uso: edite os valores padrão do param() abaixo e aperte F5 no ISE,
       ou chame pelo menu / com parâmetros.
#>

# =====================================================================
#  PARÂMETROS — no ISE, edite os valores padrão aqui e aperte F5.
#  O menu (Start-AdobeReaderMenu.ps1) passa esses mesmos parâmetros.
# =====================================================================
param(
    [string]$GrupoConsulta        = "",   # nome ou ObjectId do grupo que será analisado
    [string]$GrupoDesatualizados  = "",   # recebe TODOS os desatualizados ("" = não alimenta)
    [string]$GrupoExcecoes        = "",   # recebe só as EXCEÇÕES: pacote falhou ou sem sync ("" = não alimenta)

    [bool]$Simular                = $true,    # $true = só mostra o que faria nos grupos | $false = aplica
    [bool]$RemoverQuemAtualizou   = $false,   # $true = tira de cada grupo quem não se encaixa mais
    [bool]$SomenteValidarApi      = $false,   # $true = só testa a API da Adobe e para

    [bool]$LerStatusPacote        = $true,    # $true = lê o status de instalação do pacote Win32 do patch
    [string]$PrefixoPacote        = "Adobe Acrobat Reader Update",   # início do nome do app criado pelo empacotamento
    [int]$DiasSemSync             = 14,       # desatualizado e sem sync há mais que isso = exceção

    [ValidateSet("Export", "PorDispositivo")]
    [string]$FonteInventario      = "Export", # "Export" = relatório AppInvRawData (rápido p/ volume massivo)
                                              # "PorDispositivo" = detectedApps de cada máquina via $batch
    [string]$PastaSaida           = ""        # "" = Área de Trabalho
)

$ErrorActionPreference = "Stop"

function Get-ScriptConfig {
    $escrita = ($GrupoDesatualizados -or $GrupoExcecoes) -and -not $Simular
    [pscustomobject]@{
        AdobeApi   = "https://rdc.adobe.io/reader/products?lang=mui&site=enterprise&os=Windows%2011&api_key=dc-get-adobereader-cdn"
        # Regex do nome do app no inventário do Intune
        FiltroApp  = '^Adobe Acrobat( Reader)?( DC)?( \(64-bit\))?( - .+)?$|^Adobe Acrobat Reader'
        # Regex do que NÃO é Reader (evita contar o Pro/Standard antigo)
        ExcluirApp = '\bPro\b|Standard|Customization|Language Pack|Update'
        PastaSaida = if ($PastaSaida) { $PastaSaida } else { Join-Path $env:USERPROFILE "Desktop" }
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

function Sync-GrupoDestino {
    # Adiciona/remove dispositivos de um grupo de destino. Só remove quem pertence ao
    # grupo de consulta e foi classificado nesta execução: outros membros nunca são tocados.
    param(
        [Parameter(Mandatory)] $Grupo,
        [Parameter(Mandatory)] [string]$Rotulo,
        [object[]]$Entrar = @(),
        [object[]]$Sair = @()
    )

    Write-Host "`n===== GRUPO $Rotulo - $($Grupo.displayName) =====" -ForegroundColor Cyan
    $atuais = Get-GroupDirectDeviceIds -GroupId $Grupo.id

    $adicionar = @($Entrar | Where-Object { -not $atuais.Contains($_.EntraObjectId) })
    $remover = @()
    if ($RemoverQuemAtualizou) {
        $remover = @($Sair | Where-Object { $atuais.Contains($_.EntraObjectId) })
    }

    Write-Host "Membros atuais (dispositivos): $($atuais.Count)"
    Write-Host "A adicionar:                   $($adicionar.Count)" -ForegroundColor Yellow
    if ($RemoverQuemAtualizou) { Write-Host "A remover:                     $($remover.Count)" -ForegroundColor Yellow }

    if ($Simular) {
        if ($adicionar) { Write-Host "`nSeriam adicionados (até 20):"; $adicionar | Select-Object -First 20 Dispositivo, VersaoInstalada, MotivoExcecao | Format-Table -AutoSize | Out-Host }
        if ($remover)   { Write-Host "Seriam removidos (até 20):";     $remover   | Select-Object -First 20 Dispositivo, VersaoInstalada | Format-Table -AutoSize | Out-Host }
        Write-Host "SIMULAÇÃO: nada foi alterado. Troque `$Simular para `$false para aplicar." -ForegroundColor Yellow
        return
    }

    if ($adicionar) {
        $r = Invoke-GroupMembershipBatch -GroupId $Grupo.id -ObjectIds @($adicionar.EntraObjectId) -Operacao Adicionar
        Write-Host "Adicionados: $($r.Sucesso) de $($r.Total) | Erros: $($r.Erros.Count)" -ForegroundColor Green
        Show-ErrosBatch -Resultado $r -Pasta $cfg.PastaSaida -Prefixo "Adicionar_$Rotulo"
    }
    if ($remover) {
        $r = Invoke-GroupMembershipBatch -GroupId $Grupo.id -ObjectIds @($remover.EntraObjectId) -Operacao Remover
        Write-Host "Removidos: $($r.Sucesso) de $($r.Total) | Erros: $($r.Erros.Count)" -ForegroundColor Green
        Show-ErrosBatch -Resultado $r -Pasta $cfg.PastaSaida -Prefixo "Remover_$Rotulo"
    }
    if (-not $adicionar -and -not $remover) { Write-Host "Nada a alterar." -ForegroundColor Green }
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
#  STATUS DO PACOTE WIN32 DO PATCH
# =====================================================================
function Get-PatchApp {
    # Acha o app Win32 do patch da última versão (ou o mais novo, se ainda não existir)
    param([Parameter(Mandatory)] [string]$Prefixo, [Parameter(Mandatory)] $Latest)

    $p = $Prefixo -replace "'", "''"
    $uri = "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps?`$filter=startswith(displayName,'$p')&`$select=id,displayName,displayVersion"
    $apps = @(Invoke-GraphPaged -Uri $uri | Where-Object { $_.'@odata.type' -eq '#microsoft.graph.win32LobApp' -or -not $_.'@odata.type' })
    if (-not $apps) { return $null }

    $exato = @($apps | Where-Object { $_.displayVersion -eq $Latest.Texto })
    if ($exato.Count -gt 1) { Write-Host "Mais de um pacote para $($Latest.Texto): usando $($exato[0].displayName)" -ForegroundColor Yellow }
    if ($exato) { return $exato[0] }

    Write-Host "Nenhum pacote da versão $($Latest.Texto) no Intune. Usando o mais recente." -ForegroundColor Yellow
    $apps | Sort-Object { try { [version]$_.displayVersion } catch { [version]'0.0' } } -Descending | Select-Object -First 1
}

function Get-PatchInstallStatus {
    # Relatório de instalação por dispositivo do app (mesmo dado da aba "Device install status").
    # Devolve hashtable IntuneDeviceId -> @{ Estado; Falhou; Hex; Motivo }
    param([Parameter(Mandatory)] [string]$AppId)

    $mapa = @{}
    $skip = 0
    $tmp  = Join-Path $env:TEMP ("AppStatus_" + [guid]::NewGuid() + ".json")
    try {
        do {
            $body = @{ filter = "(ApplicationId eq '$AppId')"; skip = $skip; top = 50; orderBy = @() } | ConvertTo-Json
            Invoke-MgGraphRequest -Method POST -Body $body -ContentType "application/json" -OutputFilePath $tmp `
                -Uri "https://graph.microsoft.com/beta/deviceManagement/reports/getDeviceInstallStatusReport"
            $r = Get-Content -Path $tmp -Raw -Encoding UTF8 | ConvertFrom-Json

            # as colunas vêm no Schema; acha cada uma pelo nome, sem depender da ordem
            $col = @{}
            for ($i = 0; $i -lt $r.Schema.Count; $i++) { $col[$r.Schema[$i].Column] = $i }
            $get = { param($row, [string[]]$nomes) foreach ($n in $nomes) { if ($col.ContainsKey($n)) { return $row[$col[$n]] } } }

            foreach ($row in $r.Values) {
                $id     = "$(& $get $row 'DeviceId')".ToLower()
                $estado = "$(& $get $row 'AppInstallState_loc','InstallState_loc','InstallState','AppInstallState')"
                $hex    = "$(& $get $row 'HexErrorCode')"
                if (-not $hex) {
                    $code = & $get $row 'ErrorCode'
                    if ($code) { $hex = '0x{0:X8}' -f ([int64]$code -band [int64]4294967295) }   # cobre código negativo ou positivo
                }
                if ($hex -eq '0x00000000') { $hex = '' }
                $falhou = $estado -match 'fail|falh|erro|error'
                $mapa[$id] = [pscustomobject]@{ Estado = $estado; Falhou = $falhou; Hex = $hex; Motivo = Get-MotivoErro -Hex $hex }
            }
            $skip += @($r.Values).Count
        } while (@($r.Values).Count -gt 0 -and $skip -lt [int]$r.TotalRowCount)
    } finally {
        Remove-Item -Path $tmp -Force -ErrorAction SilentlyContinue
    }
    Write-Host "Status do pacote lido para $($mapa.Count) dispositivo(s)." -ForegroundColor Green
    $mapa
}

function Get-MotivoErro {
    # Traduz os códigos mais comuns do patch para uma ação
    param([string]$Hex)
    switch ($Hex.ToUpper()) {
        ''           { '' }
        '0X80070643' { '1603 - falha MSI (Reader aberto, reinício pendente ou cache MSI corrompido)' }
        '0X8007066A' { '1642 - patch incompatível com a instalação (MUI, 64 bits ou outra trilha)' }
        '0X80070652' { '1618 - outra instalação em andamento (Intune tenta de novo)' }
        '0X80070BC2' { '3010 - instalado, aguardando reinício' }
        '0X87D1041C' { 'Instalou mas não detectou (conferir regra de detecção/versão)' }
        default      { "Erro $Hex" }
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

    # valida os destinos ANTES de gastar tempo com a consulta
    $destDesat = $null; $destExc = $null
    if ($GrupoDesatualizados) {
        $destDesat = Get-EntraGroup -Grupo $GrupoDesatualizados
        Assert-GrupoEditavel -Grupo $destDesat
        Write-Host "Grupo de desatualizados: $($destDesat.displayName)" -ForegroundColor Cyan
    }
    if ($GrupoExcecoes) {
        $destExc = Get-EntraGroup -Grupo $GrupoExcecoes
        Assert-GrupoEditavel -Grupo $destExc
        Write-Host "Grupo de exceções: $($destExc.displayName)" -ForegroundColor Cyan
    }
    if ($destDesat -and $destExc -and $destDesat.id -eq $destExc.id) {
        throw "Os grupos de desatualizados e de exceções precisam ser diferentes."
    }

    $g = Get-EntraGroup -Grupo $GrupoConsulta
    if (($destDesat -and $destDesat.id -eq $g.id) -or ($destExc -and $destExc.id -eq $g.id)) {
        throw "Os grupos de destino não podem ser o mesmo grupo de consulta."
    }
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

    # ---- Status do pacote Win32 do patch ----
    $statusPacote = @{}
    $pacote = $null
    if ($LerStatusPacote) {
        try {
            $pacote = Get-PatchApp -Prefixo $PrefixoPacote -Latest $latest
            if ($pacote) {
                Write-Host "Pacote do patch: $($pacote.displayName)" -ForegroundColor Cyan
                $statusPacote = Get-PatchInstallStatus -AppId $pacote.id
            } else {
                Write-Host "Nenhum pacote '$PrefixoPacote*' encontrado no Intune. Exceções só por falta de sync." -ForegroundColor Yellow
            }
        } catch {
            Write-Host "Não foi possível ler o status do pacote ($($_.Exception.Message)). Seguindo sem ele." -ForegroundColor Yellow
        }
    }
    $limiteSync = (Get-Date).AddDays(-$DiasSemSync)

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
            PacoteStatus    = $null
            PacoteErro      = $null
            Excecao         = "Não"
            MotivoExcecao   = $null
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

            # ---- Status do pacote e exceções ----
            $st = $statusPacote["$($p.Intune.id)".ToLower()]
            if ($st) {
                $linha.PacoteStatus = $st.Estado
                $linha.PacoteErro   = $st.Hex
            }
            if ($linha.Status -eq "Desatualizado") {
                if ($st -and $st.Falhou) {
                    $linha.Excecao       = "Sim"
                    $linha.MotivoExcecao = if ($st.Motivo) { $st.Motivo } else { "Pacote falhou ($($st.Estado))" }
                } elseif ($p.Intune.lastSyncDateTime -and [datetime]$p.Intune.lastSyncDateTime -lt $limiteSync) {
                    $linha.Excecao       = "Sim"
                    $linha.MotivoExcecao = "Sem sync há mais de $DiasSemSync dias (desligada ou fora da rede)"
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
    $exc   = @($relatorio | Where-Object Excecao -eq 'Sim')
    Write-Host ("Desatualizados: {0} | Exceções (precisam de ação): {1}" -f $desat.Count, $exc.Count) -ForegroundColor Cyan
    if ($exc) {
        Write-Host "Exceções por motivo:" -ForegroundColor Yellow
        $exc | Group-Object MotivoExcecao | Sort-Object Count -Descending |
            Select-Object @{n = 'Motivo'; e = { $_.Name } }, Count | Format-Table -AutoSize | Out-Host
        Write-Host "Exceções (até 20):" -ForegroundColor Yellow
        $exc | Select-Object -First 20 Dispositivo, VersaoInstalada, PacoteErro, MotivoExcecao | Format-Table -AutoSize | Out-Host
    }

    # ---- Exporta ----
    $nomeArq = "AdobeReader_{0}_{1}.csv" -f ($g.displayName -replace '[\\/:*?"<>|\s]', '_'), (Get-Date -Format "yyyyMMdd_HHmm")
    $csv = Join-Path $cfg.PastaSaida $nomeArq
    $relatorio | Export-Csv -Path $csv -NoTypeInformation -Delimiter ";" -Encoding UTF8
    Write-Host "Relatório completo: $csv" -ForegroundColor Green

    # ---- Alimenta os grupos de destino ----
    if ($destDesat) {
        # desatualizados: entra quem está abaixo da versão; sai quem atualizou
        Sync-GrupoDestino -Grupo $destDesat -Rotulo "DESATUALIZADOS" `
            -Entrar $desat `
            -Sair @($relatorio | Where-Object Status -eq 'Atualizado')
    }
    if ($destExc) {
        # exceções: entra quem precisa de ação; sai quem foi avaliado e não é mais exceção
        Sync-GrupoDestino -Grupo $destExc -Rotulo "EXCEÇÕES" `
            -Entrar $exc `
            -Sair @($relatorio | Where-Object { $_.Excecao -eq 'Não' -and $_.Status -in 'Atualizado', 'Desatualizado' })
    }
}
catch {
    Write-Host "Erro: $($_.Exception.Message)" -ForegroundColor Red
}
