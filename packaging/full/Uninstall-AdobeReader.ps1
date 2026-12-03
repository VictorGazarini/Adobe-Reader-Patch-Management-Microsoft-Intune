<#
.SYNOPSIS
    Desinstalacao do Adobe Acrobat Reader DC. Roda no endpoint como SYSTEM.
.DESCRIPTION
    1. Fecha Reader e ARM
    2. Desinstala o codigo de produto (padrao: Reader DC pt-BR) com novas tentativas para o 1618
    3. Limpa a chave de Uninstall SOMENTE se ela for orfa (o MSI respondeu 1605 =
       produto nao registrado, mas a chave ainda existe). Se o msiexec falhar por
       outro motivo, a chave NAO e apagada e o script termina com erro: apagar so
       a chave esconderia a falha e deixaria o Windows Installer inconsistente.
    4. (Opcional) Remove o marcador de registro gravado pela instalacao

    Codigos de saida: 0 = sucesso | 3010 = sucesso, reinicio pendente | 1 = erro
#>
param(
    [string]$ProductCode    = "{AC76BA86-7AD7-1046-7B44-AC0F074E4100}",
    [string]$LogDir         = "$env:ProgramData\Microsoft\IntuneManagementExtension\Logs",
    [string]$FallbackLogDir = "$env:ProgramData\AdobeReaderDeploy",
    [string]$MarkerKey      = ""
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
$cmLog = Join-Path $logBaseDir "AdobeReader_Uninstall.log"
$LogContext = try { [Security.Principal.WindowsIdentity]::GetCurrent().Name } catch { "UNKNOWN" }

function Write-Log {
    param([Parameter(Mandatory)][string]$Message, [int]$Severity = 1)
    $time = Get-Date -Format "HH:mm:ss.fff"
    $date = Get-Date -Format "MM-dd-yyyy"
    $line = "<![LOG[$Message]LOG]!><time=`"$time`" date=`"$date`" component=`"AdobeReader`" context=`"$LogContext`" type=`"$Severity`" thread=`"$PID`">"
    Add-Content -Path $cmLog -Value $line -Encoding Unicode
}

Write-Log "==== Inicio da desinstalacao do Adobe Reader ===="

$regPathsBase = @(
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
    "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall"
)
$arpKeys = @($regPathsBase | ForEach-Object { Join-Path $_ $ProductCode } | Where-Object { Test-Path $_ })

if (-not $arpKeys) {
    Write-Log "Produto $ProductCode nao encontrado. Nada a desinstalar."
} else {
    Write-Log "Produto $ProductCode encontrado. Iniciando desinstalacao..."
    Get-Process -Name "AcroRd32", "Acrobat", "AdobeARM" -ErrorAction SilentlyContinue | Stop-Process -Force

    # =========================
    # DESINSTALACAO COM NOVAS TENTATIVAS
    # Rotulo: dentro do switch, "break" sozinho sai so do switch.
    # =========================
    $delay = 3
    $maxAttempts = 4
    $exit = $null
    :tentativas for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        $proc = Start-Process "msiexec.exe" -ArgumentList "/x $ProductCode /qn /norestart REBOOT=ReallySuppress" -Wait -PassThru
        $exit = $proc.ExitCode
        switch ($exit) {
            0       { Write-Log "Produto removido com sucesso"; break tentativas }
            3010    { Write-Log "Produto removido (reinicio pendente)" -Severity 2; $script:RebootNeeded = $true; break tentativas }
            1605    { Write-Log "O Windows Installer nao tem o produto registrado (1605)" -Severity 2; break tentativas }
            1618    {
                Write-Log "MSI ocupado (1618), tentativa $attempt/$maxAttempts" -Severity 2
                if ($attempt -lt $maxAttempts) { Start-Sleep -Seconds $delay; $delay = [Math]::Min($delay * 2, 30) }
            }
            default { Write-Log "Erro no msiexec (ExitCode $exit)" -Severity 3; break tentativas }
        }
    }

    if ($exit -notin 0, 3010, 1605) {
        $script:HasError = $true
        Write-Log "Desinstalacao falhou (ExitCode $exit). A chave de registro NAO foi apagada para nao esconder a falha." -Severity 3
    }

    # =========================
    # LIMPEZA DE CHAVE ORFA (so quando o MSI nao conhece o produto)
    # =========================
    if ($exit -eq 1605) {
        foreach ($k in $regPathsBase | ForEach-Object { Join-Path $_ $ProductCode } | Where-Object { Test-Path $_ }) {
            try {
                Remove-Item -Path $k -Recurse -Force -ErrorAction Stop
                Write-Log "Chave orfa removida: $k"
            } catch {
                Write-Log "Falha ao remover chave orfa $k : $($_.Exception.Message)" -Severity 3
                $script:HasError = $true
            }
        }
    }
}

# =========================
# MARCADOR (opcional)
# =========================
if ($MarkerKey -and (Test-Path $MarkerKey)) {
    try {
        Remove-Item -Path $MarkerKey -Recurse -Force -ErrorAction Stop
        Write-Log "Marcador removido: $MarkerKey"
    } catch {
        Write-Log "Falha ao remover o marcador: $($_.Exception.Message)" -Severity 3
        $script:HasError = $true
    }
}

if ($script:HasError) {
    Write-Log "Desinstalacao finalizada com ERROS" -Severity 3
    exit 1
}
if ($script:RebootNeeded) {
    Write-Log "Desinstalacao finalizada com SUCESSO (reinicio pendente)"
    exit 3010
}
Write-Log "Desinstalacao finalizada com SUCESSO"
exit 0
