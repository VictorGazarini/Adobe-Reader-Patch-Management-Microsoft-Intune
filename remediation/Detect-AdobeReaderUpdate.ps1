<#
.SYNOPSIS
    Intune Remediation - DETECCAO - Adobe Acrobat Reader atualizado e ARM saudavel.
.DESCRIPTION
    Exit 0 = conforme | Exit 1 = nao conforme (dispara remediacao)
    1) Compara a versao instalada com a ultima publicada pela Adobe (API rdc.adobe.io),
       com periodo de carencia para o ARM atualizar sozinho.
    2) Se a API falhar, fallback offline: idade do binario.
    3) Valida a saude do mecanismo de update (task + servico ARM + politica bUpdater).
    Executar como SYSTEM, 64 bits.
#>

# Dias ate a maquina ser considerada NAO CONFORME apos sair uma versao nova.
# Alinhado com os aneis do empacotamento: RingDelayDays (7) + DeadlineDays (2) + 1 dia de folga.
# Antes disso, quem atualiza e o ARM e, a partir do dia 7, o pacote Win32 do Intune.
$GraceDays  = 10
$MaxAgeDays = 45   # fallback offline: dias sem update
$ApiUrl     = "https://rdc.adobe.io/reader/products?lang=mui&site=enterprise&os=Windows%2011&api_key=dc-get-adobereader-cdn"
$StateKey   = "HKLM:\SOFTWARE\IntuneRemediations\AdobeReaderUpdate"
$PolicyKey  = "HKLM:\SOFTWARE\Policies\Adobe\Acrobat Reader\DC\FeatureLockDown"

$issues = @()
$info   = @()

# --- Localiza o executavel (Reader 64 bits unificado / Reader 32 bits) ---
$exe = @(
    "$env:ProgramFiles\Adobe\Acrobat DC\Acrobat\Acrobat.exe",
    "${env:ProgramFiles(x86)}\Adobe\Acrobat Reader DC\Reader\AcroRd32.exe"
) | Where-Object { Test-Path $_ } | Select-Object -First 1

if (-not $exe) { Write-Output "Reader nao instalado - ignorado"; exit 0 }

$item = Get-Item $exe
try {
    $installed = [version]($item.VersionInfo.ProductVersion -replace '[^\d\.]', '')
} catch {
    Write-Output "Nao foi possivel ler a versao de $exe"; exit 1
}

# --- 1) Ultima versao da Adobe ---
$latest = $null
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $resp   = Invoke-RestMethod -Uri $ApiUrl -TimeoutSec 15 -UseBasicParsing -ErrorAction Stop
    $latest = [version]$resp.products.reader[0].version
} catch { $latest = $null }

if ($latest) {
    if ($installed -lt $latest) {
        # Registra desde quando esta desatualizado para ESTA versao alvo
        if (-not (Test-Path $StateKey)) { New-Item -Path $StateKey -Force | Out-Null }
        $state = Get-ItemProperty -Path $StateKey -ErrorAction SilentlyContinue

        if ($state.TargetVersion -ne $latest.ToString() -or -not $state.OutdatedSince) {
            Set-ItemProperty -Path $StateKey -Name TargetVersion -Value $latest.ToString()
            Set-ItemProperty -Path $StateKey -Name OutdatedSince -Value (Get-Date).ToString('o')
            $since = Get-Date
        } else {
            $since = [datetime]::ParseExact($state.OutdatedSince, 'o',
                     [Globalization.CultureInfo]::InvariantCulture,
                     [Globalization.DateTimeStyles]::RoundtripKind)
        }

        $days = [int]((Get-Date) - $since).TotalDays
        if ($days -ge $GraceDays) {
            $issues += "Desatualizado ha $days dias: $installed < $latest"
        } else {
            $info += "Aguardando ARM ($days/$GraceDays dias): $installed < $latest"
        }
    } else {
        # Em dia: limpa o estado
        if (Test-Path $StateKey) { Remove-Item -Path $StateKey -Force -ErrorAction SilentlyContinue }
    }
} else {
    $age = [int]((Get-Date) - $item.LastWriteTime).TotalDays
    if ($age -gt $MaxAgeDays) { $issues += "Sem update ha $age dias (API indisponivel)" }
    else { $info += "API off, binario com $age dias" }
}

# --- 2) Saude do mecanismo de update ---
$task = Get-ScheduledTask -TaskName "Adobe Acrobat Update Task" -ErrorAction SilentlyContinue
if (-not $task)                     { $issues += "Task ausente" }
elseif ($task.State -eq 'Disabled') { $issues += "Task desativada" }

$svc = Get-Service -Name AdobeARMservice -ErrorAction SilentlyContinue
if (-not $svc)                         { $issues += "Servico ARM ausente" }
elseif ($svc.StartType -eq 'Disabled') { $issues += "Servico ARM desabilitado" }
elseif ($svc.Status -ne 'Running')     { $issues += "Servico ARM parado" }

# --- 3) Politica bUpdater (perfil ADMX) ---
$bUpdater = (Get-ItemProperty -Path $PolicyKey -Name bUpdater -ErrorAction SilentlyContinue).bUpdater
if ($null -eq $bUpdater)  { $info   += "Politica bUpdater ausente (perfil ADMX nao aplicado)" }
elseif ($bUpdater -eq 0)  { $issues += "Politica bUpdater = 0 (updater bloqueado)" }

# --- Resultado ---
if ($issues.Count -gt 0) {
    Write-Output ("NAO CONFORME | Instalado: $installed | " + (($issues + $info) -join " | "))
    exit 1
}

$ref = if ($info) { $info -join " | " } else { "Ultima: $latest" }
Write-Output "OK | Instalado: $installed | $ref"
exit 0
