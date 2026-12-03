<#
.SYNOPSIS
    Instalacao COMPLETA do Adobe Acrobat Reader DC (base + MSP mais recente).
    Roda no endpoint (Intune Win32 ou SCCM), como SYSTEM.
.DESCRIPTION
    1. Remove versoes antigas e fora do padrao (lista de codigos de produto)
    2. Fecha Reader e ARM
    3. Instala AcroRead.msi + AcroRead.mst + o MSP mais recente da pasta AdobeReader
    4. Liga o servico de atualizacao (AdobeARMservice)
    5. (Opcional) Grava um marcador no registro
    Log em formato CMTrace.

    Estrutura esperada ao lado do script:
        AdobeReader\AcroRead.msi
        AdobeReader\AcroRead.mst
        AdobeReader\Data1.cab (e demais arquivos da base)
        AdobeReader\AcroRdrDCUpd<versao>[_MUI].msp

    Codigos de saida: 0 = sucesso | 3010 = sucesso, reinicio pendente | 1 = erro
.PARAMETER LogDir
    Pasta do log. Se nao existir, usa -FallbackLogDir.
.PARAMETER MarkerKey
    Chave de registro do marcador (ex.: HKLM:\SOFTWARE\Empresa\AdobeReader). Vazio = nao grava.
#>
param(
    [string]$LogDir          = "$env:ProgramData\Microsoft\IntuneManagementExtension\Logs",
    [string]$FallbackLogDir  = "$env:ProgramData\AdobeReaderDeploy",
    [string]$MarkerKey       = "",
    [string]$MarkerValueName = "InstalledPatch"
)

$ErrorActionPreference = "Stop"
$script:HasError     = $false
$script:RebootNeeded = $false

# =========================
# LOG (CMTrace)
# =========================
if (Test-Path $LogDir) {
    $logBaseDir = $LogDir
} else {
    $logBaseDir = $FallbackLogDir
    if (-not (Test-Path $logBaseDir)) { New-Item -Path $logBaseDir -ItemType Directory -Force | Out-Null }
}
$cmLog  = Join-Path $logBaseDir "AdobeReaderDeploy.log"
$msiLog = Join-Path $logBaseDir "AdobeReader_MSI.log"
$LogContext = try { [Security.Principal.WindowsIdentity]::GetCurrent().Name } catch { "UNKNOWN" }

function Write-Log {
    param([Parameter(Mandatory)][string]$Message, [int]$Severity = 1)
    $time = Get-Date -Format "HH:mm:ss.fff"
    $date = Get-Date -Format "MM-dd-yyyy"
    $line = "<![LOG[$Message]LOG]!><time=`"$time`" date=`"$date`" component=`"AdobeReader`" context=`"$LogContext`" type=`"$Severity`" thread=`"$PID`">"
    Add-Content -Path $cmLog -Value $line -Encoding Unicode
}

Write-Log "==== Inicio da instalacao do Adobe Reader ===="
Write-Log "Logs em: $logBaseDir"

# =========================
# CODIGOS DE PRODUTO A REMOVER
# (Reader antigos, MUI e o proprio Reader DC pt-BR: a instalacao e sempre limpa)
# =========================
$targetGuids = @(
    "{AC76BA86-1033-FF00-7760-BC15014EA700}", "{AC76BA86-1033-FFFF-7760-BC15014EA700}",
    "{AC76BA86-1046-1033-7760-BC15014EA700}", "{AC76BA86-7AD7-1046-7B44-AC0F074E4100}",
    "{6113B635-133B-416C-B9C7-44455B086F93}", "{CD581354-1D14-4044-BD4F-B9D6C33A0B81}",
    "{AC76BA86-7AD7-1046-7B44-A91000000001}", "{AC76BA86-7AD7-1046-7B44-AA0000000001}",
    "{AC76BA86-7AD7-FFFF-7B44-AB0000000001}", "{AC76BA86-7AD7-1046-7B44-AB0000000001}",
    "{AC76BA86-7AD7-0000-0000-BC15014EA700}", "{AC76BA86-7AD7-0000-0000-BC16014E7500}",
    "{AC76BA86-7AD7-0000-0000-BC17084FC500}", "{AC76BA86-7AD7-2530-0000-AC17084FC500}",
    "{AC76BA86-7AD7-2530-0000-A00000000049}"
)

function Invoke-MsiUninstall {
    # Desinstala um codigo de produto com novas tentativas para o 1618 (MSI ocupado).
    # Devolve o ultimo codigo de saida.
    param([Parameter(Mandatory)][string]$Guid, [int]$MaxAttempts = 4)

    $delay = 3
    $exit  = $null
    # Rotulo: dentro do switch, "break" sozinho sai so do switch. "break tentativas" sai do laco.
    :tentativas for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        $proc = Start-Process "msiexec.exe" -ArgumentList "/x $Guid /qn /norestart REBOOT=ReallySuppress" -Wait -PassThru
        $exit = $proc.ExitCode
        switch ($exit) {
            0       { Write-Log "GUID $Guid removido com sucesso"; break tentativas }
            3010    { Write-Log "GUID $Guid removido (reinicio pendente)" -Severity 2; $script:RebootNeeded = $true; break tentativas }
            1605    { Write-Log "GUID $Guid nao estava instalado (1605)" -Severity 2; break tentativas }
            1618    {
                Write-Log "MSI ocupado (1618), tentativa $attempt/$MaxAttempts" -Severity 2
                if ($attempt -lt $MaxAttempts) { Start-Sleep -Seconds $delay; $delay = [Math]::Min($delay * 2, 30) }
            }
            default { Write-Log "Erro ao remover GUID $Guid (ExitCode $exit)" -Severity 3; break tentativas }
        }
    }
    $exit
}

try {
    # =========================
    # REMOCAO DO QUE EXISTIR
    # =========================
    Write-Log "Iniciando varredura de GUIDs instalados"
    $regPaths = @(
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
    )
    $installedGuids   = Get-ChildItem -Path $regPaths -ErrorAction SilentlyContinue | Select-Object -ExpandProperty PSChildName
    $foundToUninstall = @($targetGuids | Where-Object { $installedGuids -contains $_ } | Select-Object -Unique)

    if ($foundToUninstall.Count -eq 0) {
        Write-Log "Nenhuma versao anterior do Adobe encontrada"
    } else {
        Write-Log "Encontrados $($foundToUninstall.Count) GUID(s) para desinstalacao"
        Get-Process -Name "AcroRd32", "Acrobat", "AdobeARM" -ErrorAction SilentlyContinue | Stop-Process -Force
        foreach ($guid in $foundToUninstall) {
            $code = Invoke-MsiUninstall -Guid $guid
            if ($code -notin 0, 3010, 1605) { $script:HasError = $true }
        }
    }

    # =========================
    # INSTALACAO
    # =========================
    Get-Process -Name "AcroRd32", "Acrobat", "AdobeARM" -ErrorAction SilentlyContinue | Stop-Process -Force

    $base = Join-Path $PSScriptRoot "AdobeReader"
    $msi  = Join-Path $base "AcroRead.msi"
    $mst  = Join-Path $base "AcroRead.mst"
    if (-not (Test-Path $msi)) { throw "Arquivo ausente: $msi" }
    if (-not (Test-Path $mst)) { throw "Arquivo ausente: $mst" }

    # MSP mais recente pela VERSAO do nome (AcroRdrDCUpd2600322110.msp -> 2600322110), nao pela data do arquivo
    $msp = Get-ChildItem -Path $base -Filter "*.msp" -File |
        Sort-Object { [decimal]("0" + ($_.BaseName -replace '\D', '')) } -Descending |
        Select-Object -First 1
    if (-not $msp) { throw "Nenhum arquivo MSP encontrado em $base" }
    $mspVersion = $msp.BaseName -replace '\D', ''
    Write-Log "MSP selecionado: $($msp.Name) | versao extraida: $mspVersion"

    Write-Log "Iniciando instalacao do Adobe Reader"
    $msiArgs = "/i `"$msi`" TRANSFORMS=`"$mst`" PATCH=`"$($msp.FullName)`" /qn /norestart REBOOT=ReallySuppress /L*v `"$msiLog`""
    $proc = Start-Process "msiexec.exe" -ArgumentList $msiArgs -Wait -PassThru

    switch ($proc.ExitCode) {
        0       { Write-Log "Instalacao concluida com sucesso" }
        3010    { Write-Log "Instalacao concluida (reinicio pendente)" -Severity 2; $script:RebootNeeded = $true }
        1641    { Write-Log "Instalacao concluida (reinicio iniciado pelo instalador)" -Severity 2; $script:RebootNeeded = $true }
        default { throw "Falha na instalacao (ExitCode $($proc.ExitCode)). Veja $msiLog" }
    }

    # =========================
    # SERVICO DE ATUALIZACAO
    # =========================
    try {
        Set-Service -Name "AdobeARMservice" -StartupType Automatic -ErrorAction Stop
        Start-Service -Name "AdobeARMservice" -ErrorAction Stop
        Write-Log "Servico AdobeARMservice em Automatico e iniciado"
    } catch {
        Write-Log "Aviso: nao foi possivel configurar o AdobeARMservice: $($_.Exception.Message)" -Severity 2
    }

    # =========================
    # MARCADOR NO REGISTRO (opcional)
    # Atencao: registra so o MSP que ESTE pacote instalou. Depois que o ARM ou o
    # pacote de patch atualizarem a maquina, ele fica desatualizado. Para deteccao,
    # use a versao do executavel.
    # =========================
    if ($MarkerKey) {
        try {
            if (-not (Test-Path $MarkerKey)) { New-Item -Path $MarkerKey -Force | Out-Null }
            New-ItemProperty -Path $MarkerKey -Name $MarkerValueName -Value $mspVersion -PropertyType String -Force | Out-Null
            Write-Log "Marcador gravado: $MarkerKey | $MarkerValueName = $mspVersion"
        } catch {
            Write-Log "Falha ao gravar o marcador: $($_.Exception.Message)" -Severity 3
            $script:HasError = $true
        }
    }
} catch {
    Write-Log ("Erro na instalacao: " + $_.Exception.Message) -Severity 3
    $script:HasError = $true
}

# =========================
# FINALIZACAO
# =========================
if ($script:HasError) {
    Write-Log "Script finalizado com ERROS" -Severity 3
    exit 1
}
if ($script:RebootNeeded) {
    Write-Log "Script finalizado com SUCESSO (reinicio pendente)"
    exit 3010
}
Write-Log "Script finalizado com SUCESSO"
exit 0
