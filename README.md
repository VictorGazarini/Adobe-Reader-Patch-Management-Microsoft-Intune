# Intune – Gestão de atualização do Adobe Acrobat Reader DC

Estratégia em **três camadas** para manter o Adobe Acrobat Reader DC atualizado em um parque Windows gerenciado pelo Microsoft Intune, sem versões hardcoded e com visibilidade de conformidade.

| Camada | Responsável | Papel |
|---|---|---|
| 1. Instalação | Imagem customizada (Adobe Customization Wizard) | Instala o Reader sem bloatware, com o ARM em modo de atualização automática (`Mode = 3`) |
| 2. Configuração | Perfil ADMX no Intune | Trava `bUpdater = 1` em `HKLM\SOFTWARE\Policies\Adobe\Acrobat Reader\DC\FeatureLockDown` |
| 3. Auditoria e correção | Intune Remediation (este repositório) | Verifica diariamente versão e saúde do ARM, corrige o mecanismo e reporta |

Para as máquinas que não se atualizam sozinhas, um script de empacotamento gera o patch (MSP) mais recente como app Win32 no Intune.

## Estrutura

```
remediation/
  Detect-AdobeReaderUpdate.ps1     # script de detecção
  Remediate-AdobeReaderUpdate.ps1  # script de remediação
packaging/
  New-AdobeReaderIntunePackage.ps1 # baixa o MSP e cria o Win32 app no Intune
reporting/
  Get-AdobeReaderGroupReport.ps1   # relatório de versão do Reader por grupo do Entra
```

## Remediation

### Detecção

1. **Versão:** compara a versão instalada com a última publicada pela Adobe, consultando a API do Reader Download Center (`rdc.adobe.io`). Nenhuma versão fica fixa no código.
2. **Período de carência:** quando sai uma versão nova, a máquina tem `$GraceDays` (padrão: 5) para o ARM atualizar sozinho antes de ser considerada não conforme. O estado fica em `HKLM\SOFTWARE\IntuneRemediations\AdobeReaderUpdate`. Isso evita o falso **Recurred**: a remediação dispara o ARM, mas a instalação leva minutos, e a detecção pós-remediação roda logo em seguida.
3. **Fallback offline:** se a API não responder (proxy, bloqueio, mudança no endpoint), a detecção usa a idade do executável (`$MaxAgeDays`, padrão: 45).
4. **Saúde do mecanismo:** tarefa agendada `Adobe Acrobat Update Task`, serviço `AdobeARMservice` e política `bUpdater`.

Saídas possíveis (coluna *Pre-remediation detection output*):

| Saída | Significado |
|---|---|
| `OK \| Instalado: X \| Ultima: Y` | Em dia |
| `OK \| ... \| Aguardando ARM (n/5 dias)` | Versão nova disponível; ARM ainda dentro do prazo |
| `OK \| ... \| API off, binario com n dias` | API indisponível; binário recente |
| `NAO CONFORME \| ... \| Desatualizado ha n dias` | ARM não atualizou dentro do prazo |
| `NAO CONFORME \| ... \| Task desativada / Servico ARM parado` | Mecanismo de update quebrado |
| `... \| Politica bUpdater ausente` | Perfil ADMX não chegou na máquina (informativo) |

### Remediação

- Reativa a tarefa agendada do ARM
- Coloca o serviço `AdobeARMservice` em Automático e inicia
- Executa o `AdobeARM.exe` para forçar a checagem imediata

Ela não altera a política `bUpdater`, que é responsabilidade do perfil ADMX.

### Configuração no Intune

- Run this script using the logged-on credentials: **No** (SYSTEM)
- Run script in 64-bit PowerShell: **Yes**
- Enforce script signature check: **No** (ou **Yes**, se os scripts forem assinados)
- Schedule: **Daily**

## Empacotamento do patch

`New-AdobeReaderIntunePackage.ps1` usa o módulo [IntuneWin32App](https://github.com/MSEndpointMgr/IntuneWin32App) para:

1. Consultar a última versão na API da Adobe
2. Parar sem fazer nada se essa versão já existir no Intune (seguro para agendar)
3. Baixar o MSP cumulativo (track Continuous)
4. Empacotar em `.intunewin` e criar o app Win32 com:
   - **Instalação:** `msiexec /p <msp> /qn /norestart`
   - **Detecção:** versão do executável maior ou igual à última
   - **Requisito:** Reader já instalado (apenas aplica patch, nunca instala do zero)
5. Configurar **supersedence** (Update) sobre o pacote anterior, mantendo a cadeia com 2 apps
6. Opcional: atribuir a um grupo (`-GroupId`) e remover pacotes antigos (`-CleanupOld`)

### Pré-requisitos

- `Install-Module IntuneWin32App` na estação de administração
- `IntuneWinAppUtil.exe` ([Microsoft-Win32-Content-Prep-Tool](https://github.com/microsoft/Microsoft-Win32-Content-Prep-Tool)) na mesma pasta do script. Se não estiver lá, o módulo tenta baixar sozinho.
- Conta com papel no Intune que permita criar apps (ex.: Intune Administrator)
- Consentimento da permissão delegada `DeviceManagementApps.ReadWrite.All` para o app **Microsoft Graph Command Line Tools** (o mesmo do `Connect-MgGraph`). Se ainda não houver, rode uma vez:
  ```powershell
  Connect-MgGraph -Scopes "DeviceManagementApps.ReadWrite.All"
  ```

Por padrão o script autentica com o seu usuário (o tenant vem da própria conta do login) usando o client ID público do Microsoft Graph Command Line Tools (`14d82eec-204b-4c2f-b7e8-296a70dab67e`). Não é preciso criar app registration. Para usar um app registration próprio, passe `-ClientId`.

### Uso

```powershell
# Cria o pacote + supersedence
.\packaging\New-AdobeReaderIntunePackage.ps1

# Cria e atribui ao grupo das máquinas atrasadas
.\packaging\New-AdobeReaderIntunePackage.ps1 -GroupId "<group-id>"

# Reader 32 bits instalado a partir de um pacote de idioma unico (ex.: pt-BR)
.\packaging\New-AdobeReaderIntunePackage.ps1 -Arch x86 -Language Single
```

## Relatório por grupo

`Get-AdobeReaderGroupReport.ps1` mostra, para os dispositivos de um grupo do Entra ID, quais têm o Reader e quais estão desatualizados, e pode colocar os desatualizados num grupo de destino.

1. Valida a API da Adobe (`rdc.adobe.io`) e obtém a última versão
2. Lê os dispositivos do grupo de consulta (inclui grupos aninhados)
3. Cruza com os dispositivos gerenciados do Intune (`azureADDeviceId`) e lê o inventário de apps:
   - `Export` (padrão): relatório `AppInvRawData` do Intune, uma única requisição para o tenant todo. Indicado para volume massivo.
   - `PorDispositivo`: `detectedApps` de cada máquina em lotes de 20 via `$batch`. Usado automaticamente se o export falhar.
4. Classifica cada máquina: `Atualizado`, `Desatualizado`, `Sem Reader`, `Fora do Intune` ou `Erro na consulta`
5. Mostra o resumo por status e por versão e exporta um CSV completo na Área de Trabalho
6. Opcional: adiciona os desatualizados no **grupo de destino** via Graph `$batch` (20 `POST members/$ref` por chamada) e, se ativado, remove do destino quem já atualizou. Cada item tem status próprio: 429 e 5xx voltam para a fila respeitando o `Retry-After`; "já é membro" conta como sucesso. Os erros vão para um `.txt` na Área de Trabalho.

### Configuração

Tudo fica em variáveis no topo do script:

```powershell
$GrupoConsulta = "<nome ou ObjectId>"   # grupo analisado
$GrupoDestino  = ""                     # recebe os desatualizados ("" = não alimenta)

$Simular              = $true    # $true = só mostra o que faria no destino
$RemoverQuemAtualizou = $false   # $true = tira do destino quem já atualizou
$SomenteValidarApi    = $false   # $true = só testa a API da Adobe
$FonteInventario      = "Export" # "Export" ou "PorDispositivo"
```

Abra no PowerShell ISE, ajuste as variáveis e aperte **F5**.

O grupo de destino precisa ser **atribuído** (assigned) e de nuvem. Grupos dinâmicos ou sincronizados do AD são recusados.
A remoção só considera dispositivos do grupo de consulta classificados como `Atualizado`. Outros membros do destino nunca são removidos.

### Pré-requisitos

- Módulo `Microsoft.Graph.Authentication`
- Permissões delegadas: `DeviceManagementManagedDevices.Read.All`, `DeviceManagementApps.Read.All`, `Device.Read.All`, `GroupMember.Read.All`
- O modo `Export` baixa o relatório de um blob do Azure (`*.blob.core.windows.net`). Se o proxy bloquear, o script cai para `PorDispositivo`.
  (`GroupMember.ReadWrite.All` quando `$Simular = $false` e há grupo de destino)

### Observações do relatório

- O filtro do nome do app fica em `Get-ScriptConfig` (`FiltroApp` / `ExcluirApp`). Confira a coluna `AppDetectado` do CSV no primeiro uso.
- O inventário de apps detectados do Intune não é em tempo real: uma máquina recém-atualizada pode aparecer como desatualizada até o próximo inventário.
- Apenas membros do tipo dispositivo entram no relatório.

## Observações

- A API `rdc.adobe.io` é da Adobe, mas **não é documentada oficialmente**. Ela pode mudar sem aviso. Se o relatório começar a mostrar o fallback em massa, verifique o endpoint atual no código do módulo [Evergreen](https://github.com/aaronparker/evergreen).
- Valide o padrão de URL do MSP e o formato da versão na regra de detecção antes do primeiro uso.
- O patch precisa bater com a instalação: arquitetura (`-Arch`) e idioma (`-Language`). Patch MUI sobre uma instalação de idioma único falha com `0x8007066A` (erro 1642, patch target not found). Confira o código de produto em `Uninstall`: `...-FFFF-...` é MUI; `...-1046-...` é pt-BR (idioma único).
- Teste sempre em um grupo piloto antes de expandir para todo o parque.
