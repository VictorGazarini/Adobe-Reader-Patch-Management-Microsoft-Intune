#Requires -Modules IntuneWin32App
<#
.SYNOPSIS
    Gera o pacote COMPLETO do Adobe Acrobat Reader DC (base + MSP mais recente) e cria
    o app Win32 no Intune.
.DESCRIPTION
    Diferenca para o New-AdobeReaderIntunePackage.ps1:
      - Patch (New-AdobeReaderIntunePackage.ps1): so o MSP, aplica sobre o Reader existente.
        Uso: atualizacao mensal do parque, em aneis.
      - Completo (este script): MSI base + MST + MSP mais recente + scripts de instalacao.
        Remove versoes antigas/fora do padrao (MUI, Reader antigos) e instala o padrao do zero.
        Uso: tratamento de EXCECOES (1603/1642 do patch) e maquinas novas.

    Etapas:
      1. Consulta a ultima versao na Adobe (rdc.adobe.io)
      2. Idempotente: se a versao ja existir no Intune, nao faz nada
      3. Copia a base (-SourceDir: AcroRead.msi, AcroRead.mst, Data1.cab...) para uma pasta de montagem
      4. Baixa o MSP mais recente (reaproveita o download do script de patch, se existir)
      5. Junta os scripts packaging\full\Install-AdobeReader.ps1 e Uninstall-AdobeReader.ps1
      6. Empacota e cria o Win32 com:
           Deteccao : registro Uninstall\<codigo de produto>\DisplayVersion >= ultima versao
                      (mesma logica da regra do SCCM)
           Requisito: Windows 64 bits (instala do zero, nao exige Reader)
      7. Supersedence (Update) sobre o pacote completo anterior
      8. Atribui como Required aos grupos-alvo (ex.: grupo de excecoes) e tira as
         atribuicoes do pacote anterior
.EXAMPLE
    .\New-AdobeReaderFullPackage.ps1 -SourceDir "\\servidor\origem\AdobeReaderBase"
.EXAMPLE
    .\New-AdobeReaderFullPackage.ps1 -SourceDir "C:\Pacotes\AdobeReaderBase" -TargetGroupIds "<id-grupo-excecoes>"
#>
param(
    # Pasta com a base: AcroRead.msi, AcroRead.mst, Data1.cab (e demais). MSP/zip antigos sao ignorados.
    [Parameter(Mandatory)]
    [string]$SourceDir,

    # Por enquanto so o Reader 32 bits (AcroRead.msi). MUI ou idioma unico define qual MSP baixar.
    [ValidateSet('x86')]
    [string]$Arch        = 'x86',
    [ValidateSet('MUI','Single')]
    [string]$Language    = 'Single',

    # Codigo de produto usado na deteccao (padrao: Reader DC pt-BR)
    [string]$ProductCode = "{AC76BA86-7AD7-1046-7B44-AC0F074E4100}",

    [string]$TenantId    = "organizations",
    [string]$ClientId    = "14d82eec-204b-4c2f-b7e8-296a70dab67e",
    [string]$WorkDir     = "C:\Temp\AdobeReaderPkg",

    # Grupos que recebem o pacote como Required (ex.: excecoes, maquinas novas). Vazio = sem atribuicao.
    [string[]]$TargetGroupIds = @(),

    # Repassados aos scripts de instalacao/desinstalacao no endpoint
    [string]$LogDir          = "",
    [string]$MarkerKey       = "",
    [string]$MarkerValueName = "InstalledPatch",

    [switch]$CleanupOld      # apaga pacotes completos antigos, mantem os 2 ultimos
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$timer = [Diagnostics.Stopwatch]::StartNew()
function Write-Step($msg) { Write-Host ("[{0:mm\:ss}] {1}" -f $timer.Elapsed, $msg) }
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$namePrefix = "Adobe Acrobat Reader Completo"
$nameSuffix = "($Arch $Language)"
$mspSuffix  = if ($Language -eq 'MUI') { "_MUI" } else { "" }
$fullDir    = Join-Path $PSScriptRoot "full"

# Validacoes antes de qualquer login/download
foreach ($f in "AcroRead.msi", "AcroRead.mst") {
    if (-not (Test-Path (Join-Path $SourceDir $f))) { throw "Arquivo ausente na base: $(Join-Path $SourceDir $f)" }
}
foreach ($f in "Install-AdobeReader.ps1", "Uninstall-AdobeReader.ps1") {
    if (-not (Test-Path (Join-Path $fullDir $f))) { throw "Script ausente: $(Join-Path $fullDir $f)" }
}

# O modulo IntuneWin32App faz parse de datas em en-US; em Windows pt-BR isso quebra.
$originalCulture   = [Threading.Thread]::CurrentThread.CurrentCulture
$originalUICulture = [Threading.Thread]::CurrentThread.CurrentUICulture
$enUS = [Globalization.CultureInfo]::GetCultureInfo("en-US")
[Threading.Thread]::CurrentThread.CurrentCulture   = $enUS
[Threading.Thread]::CurrentThread.CurrentUICulture = $enUS

try {

# --- 1) Ultima versao na Adobe ---
$api    = "https://rdc.adobe.io/reader/products?lang=mui&site=enterprise&os=Windows%2011&api_key=dc-get-adobereader-cdn"
$latest = (Invoke-RestMethod -Uri $api -UseBasicParsing).products.reader[0].version   # ex: 26.003.22110
$verNum = $latest -replace '\.', ''                                                    # ex: 2600322110
Write-Step "Ultima versao Adobe: $latest"

# --- 2) Conecta e checa se ja existe ---
Connect-MSIntuneGraph -TenantID $TenantId -ClientID $ClientId -Interactive
Write-Step "Conectado ao Intune"
$displayName = "$namePrefix $latest $nameSuffix"

$existingApps = @(Get-IntuneWin32App -DisplayName $namePrefix -WarningAction SilentlyContinue |
    Where-Object { $_.displayName -like "$namePrefix * $nameSuffix" })
if ($existingApps | Where-Object { $_.displayName -eq $displayName }) {
    Write-Step "Ja existe no Intune: $displayName - nada a fazer."
    return
}
$previousApps = @($existingApps | Where-Object { $_.displayVersion } |
    Sort-Object { try { [version]$_.displayVersion } catch { [version]'0.0' } } -Descending)

# --- 3) MSP (reaproveita o download do script de patch) ---
$mspName  = "AcroRdrDCUpd$verNum$mspSuffix.msp"
$mspUrl   = "https://ardownload2.adobe.com/pub/adobe/reader/win/AcrobatDC/$verNum/$mspName"
$cacheDir = Join-Path $WorkDir "Source\$verNum-$Arch-$Language"
$mspCache = Join-Path $cacheDir $mspName
New-Item -ItemType Directory -Path $cacheDir -Force | Out-Null

if ((Test-Path $mspCache) -and (Get-Item $mspCache).Length -gt 0) {
    Write-Step "MSP ja baixado, reaproveitando: $mspCache"
} else {
    Write-Step "Baixando $mspUrl"
    Remove-Item "$mspCache.part" -Force -ErrorAction SilentlyContinue
    try {
        Start-BitsTransfer -Source $mspUrl -Destination "$mspCache.part" -ErrorAction Stop
    } catch {
        Write-Step "BITS indisponivel ($($_.Exception.Message)); usando Invoke-WebRequest"
        Invoke-WebRequest -Uri $mspUrl -OutFile "$mspCache.part" -UseBasicParsing
    }
    Move-Item "$mspCache.part" $mspCache -Force
    Write-Step ("Download concluido ({0:N0} MB)" -f ((Get-Item $mspCache).Length / 1MB))
}

# --- 4) Monta a pasta do pacote ---
#   <stage>\Install-AdobeReader.ps1
#   <stage>\Uninstall-AdobeReader.ps1
#   <stage>\AdobeReader\ (base + MSP novo)  -> sem zip: o .intunewin ja e compactado
$stage  = Join-Path $WorkDir "Full\$verNum-$Arch-$Language\Stage"
$outDir = Join-Path $WorkDir "Full\$verNum-$Arch-$Language\Output"
if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
New-Item -ItemType Directory -Path (Join-Path $stage "AdobeReader"), $outDir -Force | Out-Null

Write-Step "Copiando a base de $SourceDir"
Get-ChildItem -Path $SourceDir -File | Where-Object { $_.Extension -notin '.msp', '.zip' } |
    Copy-Item -Destination (Join-Path $stage "AdobeReader")
Copy-Item $mspCache -Destination (Join-Path $stage "AdobeReader")
Copy-Item (Join-Path $fullDir "Install-AdobeReader.ps1"), (Join-Path $fullDir "Uninstall-AdobeReader.ps1") -Destination $stage

# --- 5) Empacota ---
$pkgParams = @{ SourceFolder = $stage; SetupFile = "Install-AdobeReader.ps1"; OutputFolder = $outDir }
$localUtil = Join-Path $PSScriptRoot "IntuneWinAppUtil.exe"
if (Test-Path $localUtil) { $pkgParams.IntuneWinAppUtilPath = $localUtil }
Get-ChildItem $outDir -Filter *.intunewin -ErrorAction SilentlyContinue | Remove-Item -Force
Write-Step "Empacotando (base + MSP, pode demorar)"
$pkg = New-IntuneWin32AppPackage @pkgParams
Write-Step ("Pacote gerado: " + $pkg.Path)

# --- 6) Regras ---
# Deteccao: mesma logica do SCCM. DisplayVersion do produto >= ultima versao.
# O MSP (do pacote de patch ou do ARM) atualiza o DisplayVersion, entao maquina atualizada
# por qualquer caminho e detectada como instalada e nao reinstala.
$detection = New-IntuneWin32AppDetectionRuleRegistry -VersionComparison `
    -KeyPath "HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\$ProductCode" `
    -ValueName "DisplayVersion" `
    -VersionComparisonOperator greaterThanOrEqual -VersionComparisonValue $latest `
    -Check32BitOn64System $true

$requirement = New-IntuneWin32AppRequirementRule -Architecture "x64" -MinimumSupportedWindowsRelease "W10_21H2"

# Parametros repassados aos scripts do endpoint
$extra = ""
if ($LogDir)    { $extra += " -LogDir `"$LogDir`"" }
if ($MarkerKey) { $extra += " -MarkerKey `"$MarkerKey`"" }
$installCmd   = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `".\Install-AdobeReader.ps1`"$extra"
if ($MarkerKey) { $installCmd += " -MarkerValueName `"$MarkerValueName`"" }
$uninstallCmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `".\Uninstall-AdobeReader.ps1`" -ProductCode `"$ProductCode`"$extra"

# --- 7) Cria o app ---
Write-Step "Enviando para o Intune (upload + commit)"
$app = Add-IntuneWin32App -FilePath $pkg.Path `
    -DisplayName $displayName `
    -Description "Instalacao completa do Adobe Acrobat Reader DC $latest ($Arch $Language): remove versoes antigas/fora do padrao e instala base + MSP. Gerado automaticamente." `
    -Publisher "Adobe" `
    -AppVersion $latest `
    -InstallExperience system `
    -RestartBehavior basedOnReturnCode `
    -DetectionRule $detection `
    -RequirementRule $requirement `
    -InstallCommandLine $installCmd `
    -UninstallCommandLine $uninstallCmd
Write-Step "App criado: $($app.id)"

# --- 8) Supersedence sobre o completo anterior ---
if ($previousApps.Count -gt 0) {
    $prev = $previousApps[0]
    Write-Step "Supersedence: $displayName substitui $($prev.displayName)"
    $sup = New-IntuneWin32AppSupersedence -ID $prev.id -SupersedenceType "Update"
    Add-IntuneWin32AppSupersedence -ID $app.id -Supersedence $sup
    try { Remove-IntuneWin32AppSupersedence -ID $prev.id -ErrorAction Stop } catch { }
}

# --- 9) Atribuicoes ---
if ($TargetGroupIds) {
    foreach ($gid in $TargetGroupIds) {
        Add-IntuneWin32AppAssignmentGroup -Include -ID $app.id -GroupID $gid `
            -Intent required -Notification showReboot -DeliveryOptimizationPriority notConfigured
        Write-Step "Atribuido (Required) ao grupo $gid"
    }
    if ($previousApps.Count -gt 0) {
        try {
            Remove-IntuneWin32AppAssignment -ID $previousApps[0].id -ErrorAction Stop
            Write-Step "Atribuicoes removidas de $($previousApps[0].displayName)"
        } catch {
            Write-Step "Nao foi possivel remover atribuicoes de $($previousApps[0].displayName): $($_.Exception.Message)"
        }
    }
} else {
    Write-Step "Sem -TargetGroupIds: pacote criado SEM atribuicoes."
}

# --- 10) Limpeza opcional ---
if ($CleanupOld -and $previousApps.Count -gt 1) {
    foreach ($old in $previousApps[1..($previousApps.Count - 1)]) {
        Write-Step "Removendo pacote antigo: $($old.displayName)"
        Remove-IntuneWin32App -ID $old.id
    }
}

} finally {
    [Threading.Thread]::CurrentThread.CurrentCulture   = $originalCulture
    [Threading.Thread]::CurrentThread.CurrentUICulture = $originalUICulture
}
