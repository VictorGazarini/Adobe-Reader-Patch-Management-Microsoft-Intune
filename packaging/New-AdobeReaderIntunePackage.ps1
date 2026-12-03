#Requires -Modules IntuneWin32App
<#
.SYNOPSIS
    Baixa o MSP mais recente do Adobe Acrobat Reader DC, cria o Win32 app no Intune
    e configura supersedence sobre a versao anterior.
.DESCRIPTION
    - Consulta a ultima versao na API do Reader Download Center (rdc.adobe.io)
    - Idempotente: se a versao ja existir no Intune, nao faz nada
    - Cria o app com comando de instalacao, regra de deteccao e requisitos
    - Supersedence (Update) sobre o pacote anterior, mantendo a cadeia curta
    - Implantacao em aneis:
        Anel 0 (piloto)   : Required, disponivel na hora
        Anel 1 (parque)   : Required para All Devices (piloto excluido),
                            disponivel apos -RingDelayDays (janela para o ARM atualizar sozinho)
    - Remove as atribuicoes do pacote anterior (o novo ja o substitui)
    - Limpeza de pacotes antigos e opcional
.EXAMPLE
    # So cria o pacote (sem atribuir)
    .\New-AdobeReaderIntunePackage.ps1
.EXAMPLE
    # Cria e implanta em aneis: piloto na hora, parque apos 7 dias
    .\New-AdobeReaderIntunePackage.ps1 -PilotGroupId "<group-id>"
.EXAMPLE
    # Reader 64 bits MUI
    .\New-AdobeReaderIntunePackage.ps1 -Arch x64 -Language MUI
#>
param(
    # Padrao do parque: Reader 32 bits de idioma unico (pt-BR)
    [ValidateSet('x64','x86')]
    [string]$Arch       = 'x86',
    # MUI = instalacao multilingue | Single = idioma unico (ex.: pt-BR). Single so existe para x86.
    [ValidateSet('MUI','Single')]
    [string]$Language   = 'Single',
    # Padrao: "organizations" = o tenant vem da conta usada no login.
    [string]$TenantId   = "organizations",
    # Padrao: app "Microsoft Graph Command Line Tools", o mesmo usado pelo Connect-MgGraph.
    # Autentica com o seu usuario, sem precisar criar app registration.
    [string]$ClientId   = "14d82eec-204b-4c2f-b7e8-296a70dab67e",
    [string]$WorkDir    = "C:\Temp\AdobeReaderPkg",
    # Aneis. Sem -PilotGroupId o pacote e criado sem nenhuma atribuicao.
    [string]$PilotGroupId   = "",    # ObjectId do grupo piloto (anel 0)
    [int]$RingDelayDays     = 7,     # dias ate o parque receber (janela do ARM). Alinhar com a carencia da deteccao.
    [int]$DeadlineDays      = 2,     # dias extras, apos a disponibilidade, ate o prazo final de instalacao
    [switch]$NoAllDevices,           # so atribui ao piloto (nao cria o anel do parque)
    [switch]$CleanupOld              # opcional: apaga pacotes antigos, mantem os 2 ultimos
)

$ErrorActionPreference = 'Stop'
# A barra de progresso deixa o Invoke-WebRequest/RestMethod MUITO mais lento no PowerShell 5.1
# (inclusive no upload em blocos feito pelo modulo).
$ProgressPreference = 'SilentlyContinue'
$timer = [Diagnostics.Stopwatch]::StartNew()
function Write-Step($msg) { Write-Host ("[{0:mm\:ss}] {1}" -f $timer.Elapsed, $msg) }
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$namePrefix = "Adobe Acrobat Reader Update"
$nameSuffix = "($Arch $Language)"

if ($Arch -eq 'x64' -and $Language -eq 'Single') {
    throw "O Reader 64 bits so e distribuido como MUI. Use -Language MUI ou -Arch x86."
}
$mspSuffix = if ($Language -eq 'MUI') { "_MUI" } else { "" }

# O modulo IntuneWin32App faz parse de datas no formato en-US (Test-AccessToken).
# Em Windows pt-BR isso falha com "Parse com 3 argumentos". Forca en-US durante a execucao.
$originalCulture   = [Threading.Thread]::CurrentThread.CurrentCulture
$originalUICulture = [Threading.Thread]::CurrentThread.CurrentUICulture
$enUS = [Globalization.CultureInfo]::GetCultureInfo("en-US")
[Threading.Thread]::CurrentThread.CurrentCulture   = $enUS
[Threading.Thread]::CurrentThread.CurrentUICulture = $enUS

try {

# --- 1) Ultima versao na Adobe ---
$api    = "https://rdc.adobe.io/reader/products?lang=mui&site=enterprise&os=Windows%2011&api_key=dc-get-adobereader-cdn"
$latest = (Invoke-RestMethod -Uri $api -UseBasicParsing).products.reader[0].version   # ex: 25.001.20756
$verNum = $latest -replace '\.', ''                                                    # ex: 2500120756
$detVer = ([version]$latest).ToString()                                                # ex: 25.1.20756
Write-Step "Ultima versao Adobe: $latest"

# --- 2) Conecta no Intune e checa se ja existe ---
Connect-MSIntuneGraph -TenantID $TenantId -ClientID $ClientId -Interactive
$displayName = "$namePrefix $latest $nameSuffix"

Write-Step "Conectado ao Intune"

# Uma unica consulta: serve para checar duplicidade e achar as versoes anteriores
$existingApps = @(Get-IntuneWin32App -DisplayName $namePrefix -WarningAction SilentlyContinue |
    Where-Object { $_.displayName -like "$namePrefix * $nameSuffix" })

if ($existingApps | Where-Object { $_.displayName -eq $displayName }) {
    Write-Step "Ja existe no Intune: $displayName - nada a fazer."
    return
}

# Pacotes anteriores (mesmo padrao de nome, arquitetura e idioma), do mais novo para o mais antigo
$previousApps = @($existingApps | Where-Object { $_.displayVersion } |
    Sort-Object { [version]$_.displayVersion } -Descending)

# --- 3) Baixa o MSP ---
if ($Arch -eq 'x64') {
    $mspName = "AcroRdrDCx64Upd$verNum`_MUI.msp"
    $mspUrl  = "https://ardownload2.adobe.com/pub/adobe/acrobat/win/AcrobatDC/$verNum/$mspName"
    $exeDir  = "C:\Program Files\Adobe\Acrobat DC\Acrobat"
    $exeName = "Acrobat.exe"
} else {
    $mspName = "AcroRdrDCUpd$verNum$mspSuffix.msp"
    $mspUrl  = "https://ardownload2.adobe.com/pub/adobe/reader/win/AcrobatDC/$verNum/$mspName"
    $exeDir  = "C:\Program Files (x86)\Adobe\Acrobat Reader DC\Reader"
    $exeName = "AcroRd32.exe"
}

# Pastas separadas por versao + arquitetura + idioma (evita misturar MSPs no mesmo pacote)
$pkgKey  = "$verNum-$Arch-$Language"
$srcDir  = Join-Path $WorkDir "Source\$pkgKey"
$outDir  = Join-Path $WorkDir "Output\$pkgKey"
$mspPath = Join-Path $srcDir $mspName
New-Item -ItemType Directory -Path $srcDir, $outDir -Force | Out-Null

# Reaproveita o MSP se ja foi baixado numa execucao anterior
if ((Test-Path $mspPath) -and (Get-Item $mspPath).Length -gt 0) {
    Write-Step "MSP ja baixado, reaproveitando: $mspPath"
} else {
    Write-Step "Baixando $mspUrl"
    Remove-Item "$mspPath.part" -Force -ErrorAction SilentlyContinue
    try {
        # BITS e bem mais rapido que Invoke-WebRequest para arquivos grandes
        Start-BitsTransfer -Source $mspUrl -Destination "$mspPath.part" -ErrorAction Stop
    } catch {
        Write-Step "BITS indisponivel ($($_.Exception.Message)); usando Invoke-WebRequest"
        Invoke-WebRequest -Uri $mspUrl -OutFile "$mspPath.part" -UseBasicParsing
    }
    # So vira .msp depois de completo: um download interrompido nunca e reaproveitado
    Move-Item "$mspPath.part" $mspPath -Force
    Write-Step ("Download concluido ({0:N0} MB)" -f ((Get-Item $mspPath).Length / 1MB))
}

# --- 4) Empacota ---
# Usa o IntuneWinAppUtil.exe da pasta do script, se existir; senao o modulo baixa sozinho.
$pkgParams = @{ SourceFolder = $srcDir; SetupFile = $mspName; OutputFolder = $outDir }
$localUtil = Join-Path $PSScriptRoot "IntuneWinAppUtil.exe"
if (Test-Path $localUtil) {
    $pkgParams.IntuneWinAppUtilPath = $localUtil
    Write-Host "Usando $localUtil"
}
# Remove .intunewin de execucoes anteriores que falharam no upload
Get-ChildItem $outDir -Filter *.intunewin -ErrorAction SilentlyContinue | Remove-Item -Force
Write-Step "Empacotando"
$pkg = New-IntuneWin32AppPackage @pkgParams
Write-Step ("Pacote gerado: " + $pkg.Path)

# --- 5) Regras ---
# Deteccao: versao do executavel >= ultima versao
$detection = New-IntuneWin32AppDetectionRuleFile -Version `
    -Path $exeDir -FileOrFolder $exeName `
    -Operator greaterThanOrEqual -VersionValue $detVer `
    -Check32BitOn64System $false

# Requisito base: arquitetura do WINDOWS (nao do Reader). O Reader 32 bits roda em
# Windows 64 bits, entao usar $Arch aqui bloquearia o pacote x86 em todo o parque.
$requirement = New-IntuneWin32AppRequirementRule -Architecture "x64" `
    -MinimumSupportedWindowsRelease "W10_21H2"

# Requisito extra: so aplica onde o Reader ja existe (nunca instala do zero)
$reqReader = New-IntuneWin32AppRequirementRuleFile -Existence `
    -Path $exeDir -FileOrFolder $exeName `
    -DetectionType exists -Check32BitOn64System $false

# --- 6) Cria o app no Intune ---
# Log do msiexec na pasta de logs do Intune: sai junto no "Collect diagnostics"
$msiLog = "C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\AdobeReaderMSP_$verNum.log"
Write-Step "Enviando para o Intune (upload + commit)"

$app = Add-IntuneWin32App -FilePath $pkg.Path `
    -DisplayName $displayName `
    -Description "Patch cumulativo do Adobe Acrobat Reader DC $latest (Continuous). Gerado automaticamente." `
    -Publisher "Adobe" `
    -AppVersion $latest `
    -InstallExperience system `
    -RestartBehavior suppress `
    -DetectionRule $detection `
    -RequirementRule $requirement `
    -AdditionalRequirementRule $reqReader `
    -InstallCommandLine "msiexec.exe /p `"$mspName`" /qn /norestart REBOOT=ReallySuppress /L*v `"$msiLog`"" `
    -UninstallCommandLine "cmd.exe /c exit 0"

Write-Step "App criado: $($app.id)"

# --- 7) Supersedence sobre a versao anterior ---
if ($previousApps.Count -gt 0) {
    $prev = $previousApps[0]
    Write-Host "Configurando supersedence: $displayName substitui $($prev.displayName)"

    $sup = New-IntuneWin32AppSupersedence -ID $prev.id -SupersedenceType "Update"
    Add-IntuneWin32AppSupersedence -ID $app.id -Supersedence $sup

    # Mantem a cadeia curta: o anterior deixa de substituir o mais antigo
    try {
        Remove-IntuneWin32AppSupersedence -ID $prev.id -ErrorAction Stop
        Write-Host "Supersedence antiga removida de $($prev.displayName)"
    } catch {
        Write-Host "Sem supersedence antiga em $($prev.displayName) (ok)"
    }
} else {
    Write-Host "Nenhuma versao anterior encontrada - sem supersedence."
}

# --- 8) Aneis de implantacao ---
if ($PilotGroupId) {
    # Anel 0 - piloto: disponivel e com prazo imediatos
    Add-IntuneWin32AppAssignmentGroup -Include -ID $app.id -GroupID $PilotGroupId `
        -Intent required -Notification showReboot -DeliveryOptimizationPriority notConfigured
    Write-Step "Anel 0 (piloto): $PilotGroupId - imediato"

    if (-not $NoAllDevices) {
        # Anel 1 - parque: so depois da janela do ARM. Horario local de cada maquina.
        $available = (Get-Date).Date.AddDays($RingDelayDays).AddHours(8)
        $deadline  = $available.AddDays($DeadlineDays)

        Add-IntuneWin32AppAssignmentAllDevices -ID $app.id -Intent required -Notification showReboot `
            -AvailableTime $available -DeadlineTime $deadline -UseLocalTime $true `
            -DeliveryOptimizationPriority notConfigured

        # O piloto ja recebeu no anel 0: excluido do anel do parque
        Add-IntuneWin32AppAssignmentGroup -Exclude -ID $app.id -GroupID $PilotGroupId

        Write-Step ("Anel 1 (All Devices): disponivel em {0:dd/MM/yyyy HH:mm}, prazo {1:dd/MM/yyyy HH:mm}" -f $available, $deadline)
    }

    # O pacote anterior foi substituido: tira as atribuicoes dele para nao ficarem
    # dois Required ativos (maquinas antigas iriam instalar a versao anterior primeiro)
    if ($previousApps.Count -gt 0) {
        try {
            Remove-IntuneWin32AppAssignment -ID $previousApps[0].id -ErrorAction Stop
            Write-Step "Atribuicoes removidas de $($previousApps[0].displayName)"
        } catch {
            Write-Step "Nao foi possivel remover atribuicoes de $($previousApps[0].displayName): $($_.Exception.Message)"
        }
    }
} else {
    Write-Step "Sem -PilotGroupId: pacote criado SEM atribuicoes."
}

# --- 9) Limpeza opcional: mantem so o novo + o anterior ---
if ($CleanupOld -and $previousApps.Count -gt 1) {
    foreach ($old in $previousApps[1..($previousApps.Count - 1)]) {
        Write-Host "Removendo pacote antigo: $($old.displayName)"
        Remove-IntuneWin32App -ID $old.id
    }
}

} finally {
    [Threading.Thread]::CurrentThread.CurrentCulture   = $originalCulture
    [Threading.Thread]::CurrentThread.CurrentUICulture = $originalUICulture
}
