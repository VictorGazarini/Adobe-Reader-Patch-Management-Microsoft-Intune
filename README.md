# Intune – Gestão de atualização do Adobe Acrobat Reader DC

Estratégia em **três camadas** para manter o Adobe Acrobat Reader DC atualizado em um parque Windows gerenciado pelo Microsoft Intune, sem versões hardcoded e com visibilidade de conformidade.

| Camada | Responsável | Papel |
|---|---|---|
| 1. Instalação | Imagem customizada (Adobe Customization Wizard) | Instala o Reader sem bloatware, com o ARM em modo de atualização automática (`Mode = 3`) |
| 2. Configuração | Perfil ADMX no Intune | Trava `bUpdater = 1` em `HKLM\SOFTWARE\Policies\Adobe\Acrobat Reader\DC\FeatureLockDown` |
| 3. Auditoria e correção | Intune Remediation (este repositório) | Verifica diariamente versão e saúde do ARM, corrige o mecanismo e reporta |

Para as máquinas que não se atualizam sozinhas, um script de empacotamento gera o patch (MSP) mais recente como app Win32 no Intune e o implanta em anéis. Um relatório separa as exceções que precisam de ação.

## Como as peças se encaixam

Quando a Adobe publica uma versão nova:

| Quando | Quem age | O que acontece |
|---|---|---|
| Dia 0 | ARM (Adobe) | Começa a atualizar sozinho onde alcança a Adobe |
| Dia 0 | Empacotamento | Cria o pacote MSP no Intune. **Anel 0 (piloto)** recebe na hora |
| Dia 7 | Intune | **Anel 1 (All Devices)** fica disponível; instala só onde a versão ainda é antiga (prazo: dia 9) |
| Diário | Remediation | Audita cada máquina; só marca **não conforme** após 10 dias (ARM + Intune já tiveram a chance) |
| Semanal | Relatório | Gera o CSV e coloca no grupo de **exceções** quem falhou de verdade, com o motivo |
| Contínuo | Pacote completo | Atribuído ao grupo de exceções: remove versões fora do padrão e reinstala base + MSP |

O ARM resolve quem ele consegue, o Intune entrega para o resto (inclusive máquinas sem acesso à Adobe, pois o conteúdo vem da Microsoft com Delivery Optimization) e só as exceções chegam até você.

## Início rápido: o menu

`Start-AdobeReaderMenu.ps1` é a porta de entrada da solução. Ao abrir, mostra um painel de situação e oferece as ações do dia a dia:

```
==========================================================
   Adobe Reader - Gestão de atualização
==========================================================
Última versão Adobe : 26.3.22110 (API OK)
Pacote no Intune    : 26.3.22110 - criado em 01/12/2026
   Piloto-Adobe                        required  disponível: imediato         prazo: imediato
   All Devices                         required  disponível: 08/12/2026 08:00 prazo: 10/12/2026 08:00
   Exclui: Piloto-Adobe                exclude   disponível: imediato         prazo: imediato
Remediation         : 7021 OK | 624 com problema | 4 corrigidos | 620 Recurred | 2 falhas | 0 pendentes

[1] Atualizar painel
[2] Criar pacote de patch da versão nova (anéis)
[7] Criar pacote completo (exceções / máquinas novas)
[3] Relatório de um grupo (simulação)
[4] Relatório e atualizar grupos (aplica)
[5] Testar API da Adobe
[6] Ver/editar configuração
[0] Sair
```

- O menu **só orquestra**: chama os scripts abaixo com os parâmetros da configuração. Os scripts continuam funcionando sozinhos (e poderão ser agendados).
- Ações que alteram algo (criar pacote, aplicar nos grupos) pedem confirmação digitando `SIM`. O relatório pela opção 3 é sempre simulação.
- O painel é somente leitura (Graph). O empacotamento usa o módulo IntuneWin32App, que tem login próprio: na primeira vez podem aparecer dois logins.

### Configuração

1. Copie `config\settings.psd1` para `config\settings.local.psd1`
2. Preencha no `settings.local.psd1`: grupo piloto, grupos do relatório e o nome da Remediation
3. Rode `.\Start-AdobeReaderMenu.ps1`

O `settings.local.psd1` tem prioridade e fica **fora do Git** (`.gitignore`), para que nomes de grupos e IDs do ambiente nunca vão para o repositório.

## Estrutura

```
Start-AdobeReaderMenu.ps1          # menu interativo (porta de entrada)
config/
  settings.psd1                    # modelo de configuração (versionado)
  settings.local.psd1              # sua configuração (fora do Git)
remediation/
  Detect-AdobeReaderUpdate.ps1     # script de detecção
  Remediate-AdobeReaderUpdate.ps1  # script de remediação
packaging/
  New-AdobeReaderIntunePackage.ps1 # patch: baixa o MSP e cria o Win32 em anéis
  New-AdobeReaderFullPackage.ps1   # completo: base + MSP, para exceções e máquinas novas
  full/
    Install-AdobeReader.ps1        # instalação completa no endpoint
    Uninstall-AdobeReader.ps1      # remoção no endpoint
reporting/
  Get-AdobeReaderGroupReport.ps1   # relatório de versão do Reader por grupo do Entra
```

## Remediation

### Detecção

1. **Versão:** compara a versão instalada com a última publicada pela Adobe, consultando a API do Reader Download Center (`rdc.adobe.io`). Nenhuma versão fica fixa no código.
2. **Período de carência:** quando sai uma versão nova, a máquina tem `$GraceDays` (padrão: 10) antes de ser considerada não conforme. O valor é alinhado com os anéis do empacotamento (`RingDelayDays` 7 + `DeadlineDays` 2 + 1 dia de folga): antes disso quem atualiza é o ARM e, a partir do dia 7, o pacote Win32. O estado fica em `HKLM\SOFTWARE\IntuneRemediations\AdobeReaderUpdate`. Isso evita o falso **Recurred**: a remediação dispara o ARM, mas a instalação leva minutos, e a detecção pós-remediação roda logo em seguida.
3. **Fallback offline:** se a API não responder (proxy, bloqueio, mudança no endpoint), a detecção usa a idade do executável (`$MaxAgeDays`, padrão: 45).
4. **Saúde do mecanismo:** tarefa agendada `Adobe Acrobat Update Task`, serviço `AdobeARMservice` e política `bUpdater`.

Saídas possíveis (coluna *Pre-remediation detection output*):

| Saída | Significado |
|---|---|
| `OK \| Instalado: X \| Ultima: Y` | Em dia |
| `OK \| ... \| Aguardando ARM (n/10 dias)` | Versão nova disponível; ARM/Intune ainda dentro do prazo |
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
   - **Log do msiexec** em `C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\AdobeReaderMSP_<versão>.log` (sai no *Collect diagnostics*)
5. Configurar **supersedence** (Update) sobre o pacote anterior, mantendo a cadeia com 2 apps
6. Com `-PilotGroupId`, implantar em **anéis**:
   - **Anel 0 – piloto:** Required, disponível na hora
   - **Anel 1 – All Devices** (piloto excluído): Required, disponível após `-RingDelayDays` (padrão 7) às 08:00 no horário local, prazo `-DeadlineDays` (padrão 2) depois
   - Remove as atribuições do pacote anterior, para não ficarem dois Required ativos
   - `-NoAllDevices` atribui só ao piloto
7. Opcional: remover pacotes antigos (`-CleanupOld`)

Padrões: `-Arch x86 -Language Single` (Reader 32 bits pt-BR). Para Reader 64 bits use `-Arch x64 -Language MUI`.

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
# Só cria o pacote + supersedence (sem atribuir)
.\packaging\New-AdobeReaderIntunePackage.ps1

# Cria e implanta em anéis: piloto na hora, parque após 7 dias
.\packaging\New-AdobeReaderIntunePackage.ps1 -PilotGroupId "<group-id>"

# Prazo diferente para o parque
.\packaging\New-AdobeReaderIntunePackage.ps1 -PilotGroupId "<group-id>" -RingDelayDays 5
```

## Pacote completo (exceções e máquinas novas)

`New-AdobeReaderFullPackage.ps1` gera o pacote de **instalação completa** no Intune. Enquanto o pacote de patch só aplica o MSP sobre o Reader existente, este remove versões antigas e fora do padrão (MUI, Reader antigos) e instala o padrão do zero: `AcroRead.msi` + `AcroRead.mst` + o MSP mais recente.

| | Patch | Completo |
|---|---|---|
| Conteúdo | Só o MSP | Base (MSI + MST) + MSP + scripts |
| Precisa do Reader instalado | Sim | Não |
| Uso | Atualização do parque, em anéis | Exceções (1603/1642) e máquinas novas |
| Atribuição típica | Piloto + All Devices | Grupo de exceções |

O script:

1. Consulta a última versão na Adobe e para sem fazer nada se o pacote dessa versão já existir
2. Copia a base de `-SourceDir` (ignora MSP e zip antigos)
3. Baixa o MSP mais recente (reaproveita o download do script de patch)
4. Monta o pacote **sem zip** (o `.intunewin` já é compactado; evita o `Expand-Archive` lento no endpoint)
5. Cria o Win32:
   - **Instalação:** `Install-AdobeReader.ps1` (códigos de saída 0 / 3010 / 1)
   - **Desinstalação:** `Uninstall-AdobeReader.ps1`
   - **Detecção:** `Uninstall\<código de produto>\DisplayVersion` **maior ou igual** à última versão (mesma lógica da regra do SCCM). O MSP, venha do patch ou do ARM, atualiza o `DisplayVersion`, então máquina atualizada por qualquer caminho não reinstala.
   - **Requisito:** Windows 64 bits
6. Supersedence sobre o pacote completo anterior e atribuição como Required aos `-TargetGroupIds`

```powershell
.\packaging\New-AdobeReaderFullPackage.ps1 -SourceDir "\\servidor\origem\AdobeReaderBase" -TargetGroupIds "<id-grupo-excecoes>"
```

A base (`AcroRead.msi`, `AcroRead.mst`, `Data1.cab`...) **não vai para o repositório**: a MST é a sua customização e o MSI é distribuído pela Adobe. Ela fica numa pasta interna, informada em `Completo.Origem` na configuração.

### Scripts do endpoint (`packaging/full`)

- **Instalação:** remove os códigos de produto da lista (com novas tentativas para o 1618), instala base + MSP mais recente (escolhido pela **versão no nome**, não pela data do arquivo), liga o `AdobeARMservice` e, se `-MarkerKey` for informado, grava um marcador no registro.
- **Remoção:** desinstala o produto. A chave de Uninstall só é apagada quando é **órfã** (o MSI responde 1605). Se o msiexec falhar por outro motivo, a chave fica e o script termina com erro: apagar só a chave esconderia a falha e deixaria o Windows Installer inconsistente.
- Log em formato CMTrace. Padrão: pasta de logs do Intune (sai no *Collect diagnostics*); `-LogDir` muda o destino.

## Relatório por grupo

`Get-AdobeReaderGroupReport.ps1` mostra, para os dispositivos de um grupo do Entra ID, quais têm o Reader, quais estão desatualizados e quais são **exceções** (precisam de ação humana). Sempre gera o relatório; opcionalmente alimenta dois grupos.

1. Valida a API da Adobe (`rdc.adobe.io`) e obtém a última versão
2. Lê os dispositivos do grupo de consulta (inclui grupos aninhados)
3. Cruza com os dispositivos gerenciados do Intune (`azureADDeviceId`) e lê o inventário de apps:
   - `Export` (padrão): relatório `AppInvRawData` do Intune, uma única requisição para o tenant todo. Indicado para volume massivo.
   - `PorDispositivo`: `detectedApps` de cada máquina em lotes de 20 via `$batch`. Usado automaticamente se o export falhar.
4. Classifica cada máquina: `Atualizado`, `Desatualizado`, `Sem Reader`, `Fora do Intune` ou `Erro na consulta`
5. Lê o **status de instalação do pacote Win32** do patch (relatório `getDeviceInstallStatusReport`) e marca como **exceção** a máquina desatualizada em que:
   - o pacote **falhou** (com o código e o motivo traduzido: 1603, 1642, 1618, 3010, não detectado...), ou
   - está **sem sync** há mais de `$DiasSemSync` dias (desligada ou fora da rede)
6. Mostra o resumo por status, por versão e por motivo de exceção, e exporta um CSV completo na Área de Trabalho
7. Opcional: alimenta via Graph `$batch` (20 operações por chamada):
   - **`$GrupoDesatualizados`:** todos abaixo da última versão (acompanhamento)
   - **`$GrupoExcecoes`:** só as exceções (fila de ação)

   Com `$RemoverQuemAtualizou`, tira de cada grupo quem não se encaixa mais. Cada item tem status próprio: 429 e 5xx voltam para a fila respeitando o `Retry-After`; "já é membro" conta como sucesso. Os erros vão para um `.txt` na Área de Trabalho.

### Configuração

Parâmetros (com os valores padrão):

```powershell
$GrupoConsulta       = "<nome ou ObjectId>"   # grupo analisado
$GrupoDesatualizados = ""                     # recebe todos os desatualizados ("" = não alimenta)
$GrupoExcecoes       = ""                     # recebe só as exceções ("" = não alimenta)

$Simular              = $true    # $true = só mostra o que faria nos grupos
$RemoverQuemAtualizou = $false   # $true = tira de cada grupo quem não se encaixa mais
$SomenteValidarApi    = $false   # $true = só testa a API da Adobe
$FonteInventario      = "Export" # "Export" ou "PorDispositivo"

$LerStatusPacote      = $true    # lê o status de instalação do pacote Win32 do patch
$PrefixoPacote        = "Adobe Acrobat Reader Update"
$DiasSemSync          = 14       # desatualizado e sem sync há mais que isso = exceção
```

Os valores ficam no bloco `param()` do script: abra no PowerShell ISE, ajuste os padrões e aperte **F5**, chame com parâmetros (`-GrupoConsulta "X" -Simular $false`) ou use o menu.

Os grupos de destino precisam ser **atribuídos** (assigned), de nuvem e diferentes entre si. Grupos dinâmicos ou sincronizados do AD são recusados.
A remoção só considera dispositivos do grupo de consulta avaliados nesta execução. Outros membros dos grupos nunca são removidos.

### Tratando as exceções

| Motivo | Ação sugerida |
|---|---|
| 1603 – falha MSI | Se repetir: o **pacote completo** (atribuído ao grupo de exceções) reinstala do zero |
| 1642 – patch incompatível | Máquina fora do padrão (MUI ou versão antiga): o **pacote completo** remove e instala o padrão |
| 1618 – outra instalação | Nenhuma: o Intune tenta de novo |
| 3010 – aguardando reinício | Nenhuma: atualiza após reiniciar |
| Instalou mas não detectou | Conferir a regra de detecção/versão do pacote |
| Sem sync | Não é problema do Adobe: máquina desligada ou fora da rede |

### Pré-requisitos

- Módulo `Microsoft.Graph.Authentication`
- Permissões delegadas: `DeviceManagementManagedDevices.Read.All`, `DeviceManagementApps.Read.All` (também cobre o status do pacote), `Device.Read.All`, `GroupMember.Read.All`
- O modo `Export` baixa o relatório de um blob do Azure (`*.blob.core.windows.net`). Se o proxy bloquear, o script cai para `PorDispositivo`.
  (`GroupMember.ReadWrite.All` quando `$Simular = $false` e há grupo de destino)
- Antes de atribuir o anel All Devices, confirme numa estação que o Delivery Optimization está ativo (`Get-DOConfig` → `DownloadMode: Lan`)

### Observações do relatório

- O filtro do nome do app fica em `Get-ScriptConfig` (`FiltroApp` / `ExcluirApp`). Confira a coluna `AppDetectado` do CSV no primeiro uso.
- O inventário de apps detectados do Intune não é em tempo real: uma máquina recém-atualizada pode aparecer como desatualizada até o próximo inventário.
- Apenas membros do tipo dispositivo entram no relatório.

## Observações

- A API `rdc.adobe.io` é da Adobe, mas **não é documentada oficialmente**. Ela pode mudar sem aviso. Se o relatório começar a mostrar o fallback em massa, verifique o endpoint atual no código do módulo [Evergreen](https://github.com/aaronparker/evergreen).
- Valide o padrão de URL do MSP e o formato da versão na regra de detecção antes do primeiro uso.
- O patch precisa bater com a instalação: arquitetura (`-Arch`) e idioma (`-Language`). Patch MUI sobre uma instalação de idioma único falha com `0x8007066A` (erro 1642, patch target not found). Confira o código de produto em `Uninstall`: `...-FFFF-...` é MUI; `...-1046-...` é pt-BR (idioma único).
- Teste sempre em um grupo piloto antes de expandir para todo o parque.
