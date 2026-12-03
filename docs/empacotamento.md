# Empacotamento

Dois pacotes Win32 gerados automaticamente: o **patch** (atualização do parque, em anéis) e o **completo** (exceções e máquinas novas).

## Pacote de patch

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

[← Voltar ao README](../README.md)
