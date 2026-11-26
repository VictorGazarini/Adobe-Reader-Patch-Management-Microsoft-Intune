<#
.SYNOPSIS
    Intune Remediation - REMEDIACAO - Restaura o mecanismo de update do Adobe Reader (ARM)
    e forca uma checagem de atualizacao.
.DESCRIPTION
    - Reativa a tarefa agendada "Adobe Acrobat Update Task"
    - Coloca o servico AdobeARMservice em Automatico e inicia
    - Executa o AdobeARM.exe para forcar a busca/instalacao imediata
    Nao altera a politica bUpdater (ela e responsabilidade do perfil ADMX).
    Executar como SYSTEM, 64 bits.
#>

$log = @()

# --- 1) Tarefa agendada ---
$task = Get-ScheduledTask -TaskName "Adobe Acrobat Update Task" -ErrorAction SilentlyContinue
if ($task) {
    if ($task.State -eq 'Disabled') {
        try {
            Enable-ScheduledTask -TaskName "Adobe Acrobat Update Task" -ErrorAction Stop | Out-Null
            $log += "Task reativada"
        } catch { $log += "Falha ao reativar task: $($_.Exception.Message)" }
    }
} else {
    $log += "Task ausente (reinstalacao do Reader/ARM pode ser necessaria)"
}

# --- 2) Servico ARM ---
$svc = Get-Service -Name AdobeARMservice -ErrorAction SilentlyContinue
if ($svc) {
    try {
        if ($svc.StartType -ne 'Automatic') {
            Set-Service -Name AdobeARMservice -StartupType Automatic -ErrorAction Stop
            $log += "Servico ARM -> Automatico"
        }
        if ($svc.Status -ne 'Running') {
            Start-Service -Name AdobeARMservice -ErrorAction Stop
            $log += "Servico ARM iniciado"
        }
    } catch { $log += "Falha no servico ARM: $($_.Exception.Message)" }
} else {
    $log += "Servico ARM ausente"
}

# --- 3) Forca checagem de update ---
$arm = "${env:ProgramFiles(x86)}\Common Files\Adobe\ARM\1.0\AdobeARM.exe"
if (-not (Test-Path $arm)) {
    $arm = "$env:ProgramFiles\Common Files\Adobe\ARM\1.0\AdobeARM.exe"
}

if (Test-Path $arm) {
    try {
        Start-Process -FilePath $arm -ErrorAction Stop
        $log += "AdobeARM.exe executado"
    } catch { $log += "Falha ao executar AdobeARM.exe: $($_.Exception.Message)" }
} else {
    $log += "AdobeARM.exe nao encontrado"
}

if ($log.Count -eq 0) { $log += "Nada a corrigir no mecanismo; checagem nao executada" }

Write-Output ($log -join " | ")
exit 0
