<#
.SYNOPSIS
  Menu interativo da gestão de atualização do Adobe Acrobat Reader.

.DESCRIPTION
  Porta de entrada única da solução. Mostra um painel de situação e chama
  os scripts do repositório com os parâmetros da configuração:

    packaging\New-AdobeReaderIntunePackage.ps1   (cria o pacote de patch e os anéis)
    packaging\New-AdobeReaderFullPackage.ps1     (cria o pacote completo: exceções e máquinas novas)
    reporting\Get-AdobeReaderGroupReport.ps1     (relatório e grupos)

  O menu só ORQUESTRA: toda a lógica fica nos scripts, que continuam
  podendo ser executados sozinhos (e agendados no futuro).

  Configuração: config\settings.local.psd1 (se existir) ou config\settings.psd1.

  Painel (somente leitura, via Microsoft Graph):
    - última versão publicada pela Adobe
    - pacote da versão no Intune e seus anéis (datas de disponibilidade/prazo)
    - resumo da Remediation (se o nome estiver na configuração)

  Requer o módulo Microsoft.Graph.Authentication. O empacotamento usa
  também o módulo IntuneWin32App, que tem login próprio.
#>

$ErrorActionPreference = "Stop"
$Raiz = $PSScriptRoot

$Scripts = @{
    Pacote    = Join-Path $Raiz "packaging\New-AdobeReaderIntunePackage.ps1"
    Completo  = Join-Path $Raiz "packaging\New-AdobeReaderFullPackage.ps1"
    Relatorio = Join-Path $Raiz "reporting\Get-AdobeReaderGroupReport.ps1"
}

$AdobeApi = "https://rdc.adobe.io/reader/products?lang=mui&site=enterprise&os=Windows%2011&api_key=dc-get-adobereader-cdn"

# escopos de LEITURA usados pelo painel e pelo relatório em simulação
$EscoposLeitura = @(
    "DeviceManagementApps.Read.All",
    "DeviceManagementConfiguration.Read.All",
    "DeviceManagementManagedDevices.Read.All",
    "Device.Read.All",
    "GroupMember.Read.All"
)

# =====================================================================
#  CONFIGURAÇÃO
# =====================================================================
function Get-MenuConfig {
    $local  = Join-Path $Raiz "config\settings.local.psd1"
    $modelo = Join-Path $Raiz "config\settings.psd1"
    $arq = if (Test-Path $local) { $local } else { $modelo }
    $cfg = Import-PowerShellDataFile -Path $arq
    $cfg.Arquivo = $arq
    $cfg
}

# =====================================================================
#  GRAPH (somente leitura)
# =====================================================================
function Connect-GraphLeitura {
    if (-not (Get-Module -ListAvailable Microsoft.Graph.Authentication)) {
        throw "Módulo Microsoft.Graph.Authentication não encontrado. Instale com: Install-Module Microsoft.Graph.Authentication -Scope CurrentUser"
    }
    $ctx = Get-MgContext
    $faltando = $EscoposLeitura
    if ($ctx) { $faltando = @($EscoposLeitura | Where-Object { $ctx.Scopes -notcontains $_ }) }
    if ($faltando) { Connect-MgGraph -Scopes $EscoposLeitura -NoWelcome }
}

function Invoke-GraphGet {
    param([Parameter(Mandatory)] [string]$Uri)
    $itens = [System.Collections.Generic.List[object]]::new()
    while ($Uri) {
        $r = Invoke-MgGraphRequest -Method GET -Uri $Uri -OutputType PSObject
        if ($null -ne $r.value) { if ($r.value) { $itens.AddRange([object[]]$r.value) } }
        else { return $r }   # objeto único
        $Uri = $r.'@odata.nextLink'
    }
    $itens
}

$CacheGrupos = @{}
function Get-NomeGrupo {
    param([string]$Id)
    if (-not $Id) { return "" }
    if (-not $CacheGrupos.ContainsKey($Id)) {
        try {
            $g = Invoke-GraphGet -Uri "https://graph.microsoft.com/v1.0/groups/$Id`?`$select=displayName"
            $CacheGrupos[$Id] = $g.displayName
        } catch { $CacheGrupos[$Id] = $Id }
    }
    $CacheGrupos[$Id]
}

function Resolve-GrupoId {
    # aceita nome ou ObjectId; devolve o ObjectId
    param([Parameter(Mandatory)] [string]$Grupo)
    if ($Grupo -match '^[0-9a-fA-F-]{36}$') { return $Grupo }
    $nome = $Grupo -replace "'", "''"
    $g = @(Invoke-GraphGet -Uri "https://graph.microsoft.com/v1.0/groups?`$filter=displayName eq '$nome'&`$select=id,displayName")
    if ($g.Count -eq 0) { throw "Grupo '$Grupo' não encontrado." }
    if ($g.Count -gt 1) { throw "Mais de um grupo com o nome '$Grupo'. Use o ObjectId na configuração." }
    $g[0].id
}

# =====================================================================
#  COLETA DO PAINEL
# =====================================================================
function Get-AdobeLatest {
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $r = Invoke-RestMethod -Uri $AdobeApi -TimeoutSec 15 -UseBasicParsing
        $v = $r.products.reader[0].version
        if ($v) { return [pscustomobject]@{ Ok = $true; Versao = $v; Erro = $null } }
        [pscustomobject]@{ Ok = $false; Versao = $null; Erro = "resposta sem versão (formato mudou?)" }
    } catch {
        [pscustomobject]@{ Ok = $false; Versao = $null; Erro = $_.Exception.Message }
    }
}

function Get-PacoteInfo {
    param($Cfg, [string]$Latest)

    $sufixo = "($($Cfg.Adobe.Arch) $($Cfg.Adobe.Language))"
    $p = $Cfg.Pacote.Prefixo -replace "'", "''"
    $uri = "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps?`$filter=startswith(displayName,'$p')&`$select=id,displayName,displayVersion,createdDateTime"
    $apps = @(Invoke-GraphGet -Uri $uri | Where-Object { $_.displayName -like "* $sufixo" })
    if (-not $apps) { return $null }

    $app = $apps | Sort-Object { try { [version]$_.displayVersion } catch { [version]'0.0' } } -Descending | Select-Object -First 1
    $atribs = @(Invoke-GraphGet -Uri "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps/$($app.id)/assignments")

    $aneis = foreach ($a in $atribs) {
        $tipo = $a.target.'@odata.type'
        $alvo = switch ($tipo) {
            '#microsoft.graph.allDevicesAssignmentTarget'       { "All Devices" }
            '#microsoft.graph.allLicensedUsersAssignmentTarget' { "All Users" }
            '#microsoft.graph.exclusionGroupAssignmentTarget'   { "Exclui: " + (Get-NomeGrupo $a.target.groupId) }
            '#microsoft.graph.groupAssignmentTarget'            { Get-NomeGrupo $a.target.groupId }
            default                                             { $tipo }
        }
        $t = $a.settings.installTimeSettings
        [pscustomobject]@{
            Alvo       = $alvo
            Intencao   = $a.intent
            Disponivel = if ($t.startDateTime)    { ([datetime]$t.startDateTime).ToString("dd/MM/yyyy HH:mm") }    else { "imediato" }
            Prazo      = if ($t.deadlineDateTime) { ([datetime]$t.deadlineDateTime).ToString("dd/MM/yyyy HH:mm") } else { "imediato" }
        }
    }

    [pscustomobject]@{
        Nome       = $app.displayName
        Versao     = $app.displayVersion
        Criado     = if ($app.createdDateTime) { ([datetime]$app.createdDateTime).ToString("dd/MM/yyyy") } else { "" }
        EmDia      = ($Latest -and $app.displayVersion -eq $Latest)
        Aneis      = @($aneis)
    }
}

function Get-RemediationInfo {
    param([string]$Nome)
    if (-not $Nome) { return $null }

    $scripts = @(Invoke-GraphGet -Uri "https://graph.microsoft.com/beta/deviceManagement/deviceHealthScripts?`$select=id,displayName")
    $s = $scripts | Where-Object { $_.displayName -eq $Nome } | Select-Object -First 1
    if (-not $s) { return [pscustomobject]@{ Encontrada = $false } }

    $r = Invoke-GraphGet -Uri "https://graph.microsoft.com/beta/deviceManagement/deviceHealthScripts/$($s.id)/runSummary"
    [pscustomobject]@{
        Encontrada = $true
        SemProblema = $r.noIssueDetectedDeviceCount
        ComProblema = $r.issueDetectedDeviceCount
        Corrigidos  = $r.issueRemediatedDeviceCount
        Recorrentes = $r.issueReoccurredDeviceCount
        Falhas      = [int]$r.detectionScriptErrorDeviceCount + [int]$r.remediationScriptErrorDeviceCount
        Pendentes   = $r.detectionScriptPendingDeviceCount
    }
}

# =====================================================================
#  PAINEL
# =====================================================================
function Show-Painel {
    param($Cfg)

    Clear-Host
    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host "   Adobe Reader - Gestão de atualização" -ForegroundColor Cyan
    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host ("Configuração : {0}" -f $Cfg.Arquivo) -ForegroundColor DarkGray
    Write-Host ("Instalação   : {0} {1}" -f $Cfg.Adobe.Arch, $Cfg.Adobe.Language) -ForegroundColor DarkGray
    Write-Host ""

    $adobe = Get-AdobeLatest
    if ($adobe.Ok) { Write-Host ("Última versão Adobe : {0} (API OK)" -f $adobe.Versao) -ForegroundColor Green }
    else           { Write-Host ("Última versão Adobe : API INDISPONÍVEL - {0}" -f $adobe.Erro) -ForegroundColor Red }

    try {
        Connect-GraphLeitura

        $pac = Get-PacoteInfo -Cfg $Cfg -Latest $adobe.Versao
        if (-not $pac) {
            Write-Host "Pacote no Intune    : nenhum encontrado" -ForegroundColor Yellow
        } else {
            $cor = if ($pac.EmDia) { "Green" } else { "Yellow" }
            $obs = if ($pac.EmDia) { "" } elseif ($adobe.Ok) { "  <- ainda não existe pacote da versão $($adobe.Versao)" } else { "" }
            Write-Host ("Pacote no Intune    : {0} - criado em {1}{2}" -f $pac.Versao, $pac.Criado, $obs) -ForegroundColor $cor
            if ($pac.Aneis) {
                foreach ($a in $pac.Aneis) {
                    Write-Host ("   {0,-35} {1,-9} disponível: {2,-16} prazo: {3}" -f $a.Alvo, $a.Intencao, $a.Disponivel, $a.Prazo)
                }
            } else {
                Write-Host "   (sem atribuições)" -ForegroundColor Yellow
            }
        }

        $rem = Get-RemediationInfo -Nome $Cfg.Remediation.Nome
        if (-not $rem) {
            Write-Host "Remediation         : (defina Remediation.Nome na configuração)" -ForegroundColor DarkGray
        } elseif (-not $rem.Encontrada) {
            Write-Host ("Remediation         : '{0}' não encontrada" -f $Cfg.Remediation.Nome) -ForegroundColor Yellow
        } else {
            Write-Host ("Remediation         : {0} OK | {1} com problema | {2} corrigidos | {3} Recurred | {4} falhas | {5} pendentes" -f `
                $rem.SemProblema, $rem.ComProblema, $rem.Corrigidos, $rem.Recorrentes, $rem.Falhas, $rem.Pendentes)
        }
    } catch {
        Write-Host ("Painel do Intune indisponível: {0}" -f $_.Exception.Message) -ForegroundColor Red
    }
}

# =====================================================================
#  AÇÕES
# =====================================================================
function Confirm-Acao {
    param([string]$Mensagem)
    Write-Host ""
    Write-Host $Mensagem -ForegroundColor Yellow
    (Read-Host "Digite SIM para continuar") -eq "SIM"
}

function Invoke-CriarPacote {
    param($Cfg)

    $piloto = $Cfg.Aneis.GrupoPiloto
    if (-not $piloto) {
        Write-Host "Defina Aneis.GrupoPiloto na configuração antes de criar o pacote." -ForegroundColor Red
        return
    }

    Write-Host ""
    Write-Host "[1] Só piloto (anel 0) - recomendado no primeiro uso"
    Write-Host ("[2] Piloto + parque (All Devices após {0} dias, prazo +{1})" -f $Cfg.Aneis.RingDelayDays, $Cfg.Aneis.DeadlineDays)
    Write-Host "[3] Só criar o pacote, sem atribuir"
    Write-Host "[0] Voltar"
    $op = Read-Host "Opção"
    if ($op -notin '1', '2', '3') { return }

    $params = @{
        Arch     = $Cfg.Adobe.Arch
        Language = $Cfg.Adobe.Language
        WorkDir  = $Cfg.Pacote.WorkDir
    }
    if ($op -in '1', '2') {
        Connect-GraphLeitura
        $params.PilotGroupId  = Resolve-GrupoId -Grupo $piloto
        $params.RingDelayDays = $Cfg.Aneis.RingDelayDays
        $params.DeadlineDays  = $Cfg.Aneis.DeadlineDays
        if ($op -eq '1') { $params.NoAllDevices = $true }
    }

    $resumo = switch ($op) {
        '1' { "Criar o pacote e atribuir SÓ ao piloto '$piloto'." }
        '2' { "Criar o pacote, atribuir ao piloto '$piloto' e ao PARQUE INTEIRO (All Devices) com início em $($Cfg.Aneis.RingDelayDays) dias." }
        '3' { "Criar o pacote SEM atribuições." }
    }
    if (-not (Confirm-Acao $resumo)) { Write-Host "Cancelado." ; return }

    & $Scripts.Pacote @params
}

function Invoke-CriarCompleto {
    param($Cfg)

    $c = $Cfg.Completo
    if (-not $c.Origem) {
        Write-Host "Defina Completo.Origem (pasta com AcroRead.msi e AcroRead.mst) na configuração." -ForegroundColor Red
        return
    }

    $params = @{
        SourceDir   = $c.Origem
        Language    = $Cfg.Adobe.Language
        ProductCode = $c.ProductCode
        WorkDir     = $Cfg.Pacote.WorkDir
    }
    if ($c.LogDir)    { $params.LogDir    = $c.LogDir }
    if ($c.MarkerKey) { $params.MarkerKey = $c.MarkerKey }

    $grupos = @($c.GruposAlvo | Where-Object { $_ })
    if ($grupos) {
        Connect-GraphLeitura
        $params.TargetGroupIds = @($grupos | ForEach-Object { Resolve-GrupoId -Grupo $_ })
        $msg = "Criar o pacote COMPLETO (base + MSP mais recente) e atribuir como Required a: $($grupos -join ', ')."
    } else {
        $msg = "Criar o pacote COMPLETO (base + MSP mais recente) SEM atribuições."
    }
    if (-not (Confirm-Acao $msg)) { Write-Host "Cancelado."; return }

    & $Scripts.Completo @params
}

function Invoke-Relatorio {
    param($Cfg, [bool]$Aplicar)

    $r = $Cfg.Relatorio
    $grupo = $r.GrupoConsulta
    $digitado = Read-Host ("Grupo a analisar [{0}]" -f $(if ($grupo) { $grupo } else { "obrigatório" }))
    if ($digitado) { $grupo = $digitado }
    if (-not $grupo) { Write-Host "Nenhum grupo informado." -ForegroundColor Red; return }

    $params = @{
        GrupoConsulta        = $grupo
        GrupoDesatualizados  = $r.GrupoDesatualizados
        GrupoExcecoes        = $r.GrupoExcecoes
        Simular              = (-not $Aplicar)
        RemoverQuemAtualizou = [bool]$r.RemoverQuemAtualizou
        PrefixoPacote        = $Cfg.Pacote.Prefixo
        DiasSemSync          = [int]$r.DiasSemSync
        FonteInventario      = $r.FonteInventario
        PastaSaida           = $r.PastaSaida
    }

    if ($Aplicar) {
        if (-not $r.GrupoDesatualizados -and -not $r.GrupoExcecoes) {
            Write-Host "Nenhum grupo de destino na configuração: não há o que aplicar. Rode a simulação." -ForegroundColor Yellow
            return
        }
        $alvos = @($r.GrupoDesatualizados, $r.GrupoExcecoes | Where-Object { $_ }) -join " e "
        if (-not (Confirm-Acao "Gerar o relatório de '$grupo' e ALTERAR os grupos: $alvos.")) { Write-Host "Cancelado."; return }
    }

    & $Scripts.Relatorio @params
}

function Show-Config {
    param($Cfg)
    Write-Host ""
    Write-Host "Arquivo: $($Cfg.Arquivo)" -ForegroundColor Cyan
    Get-Content -Path $Cfg.Arquivo | Where-Object { $_ -notmatch '^\s*#' -and $_.Trim() } | Out-Host
    if ($Cfg.Arquivo -notlike "*settings.local.psd1") {
        Write-Host ""
        Write-Host "Dica: copie para config\settings.local.psd1 e preencha os grupos lá (fica fora do Git)." -ForegroundColor Yellow
    }
    $op = Read-Host "Abrir no Bloco de Notas? (s/N)"
    if ($op -eq 's') { notepad.exe $Cfg.Arquivo }
}

# =====================================================================
#  LOOP DO MENU
# =====================================================================
$cfg = Get-MenuConfig
Show-Painel -Cfg $cfg

while ($true) {
    Write-Host ""
    Write-Host "----------------------------------------------------------" -ForegroundColor DarkGray
    Write-Host "[1] Atualizar painel"
    Write-Host "[2] Criar pacote de patch da versão nova (anéis)"
    Write-Host "[7] Criar pacote completo (exceções / máquinas novas)"
    Write-Host "[3] Relatório de um grupo (simulação)"
    Write-Host "[4] Relatório e atualizar grupos (aplica)"
    Write-Host "[5] Testar API da Adobe"
    Write-Host "[6] Ver/editar configuração"
    Write-Host "[0] Sair"
    $op = Read-Host "Opção"

    try {
        switch ($op) {
            '1' { $cfg = Get-MenuConfig; Show-Painel -Cfg $cfg }
            '2' { Invoke-CriarPacote -Cfg $cfg }
            '7' { Invoke-CriarCompleto -Cfg $cfg }
            '3' { Invoke-Relatorio -Cfg $cfg -Aplicar $false }
            '4' { Invoke-Relatorio -Cfg $cfg -Aplicar $true }
            '5' {
                $a = Get-AdobeLatest
                if ($a.Ok) { Write-Host "API OK - última versão: $($a.Versao)" -ForegroundColor Green }
                else       { Write-Host "API INDISPONÍVEL: $($a.Erro)" -ForegroundColor Red }
            }
            '6' { Show-Config -Cfg $cfg; $cfg = Get-MenuConfig }
            '0' { return }
            default { Write-Host "Opção inválida." -ForegroundColor Yellow }
        }
    } catch {
        Write-Host "Erro: $($_.Exception.Message)" -ForegroundColor Red
    }
}
