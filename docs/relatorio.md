# Relatório e fila de exceções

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

## Configuração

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

## Tratando as exceções

| Motivo | Ação sugerida |
|---|---|
| 1603 – falha MSI | Se repetir: o **pacote completo** (atribuído ao grupo de exceções) reinstala do zero |
| 1642 – patch incompatível | Máquina fora do padrão (MUI ou versão antiga): o **pacote completo** remove e instala o padrão |
| 1618 – outra instalação | Nenhuma: o Intune tenta de novo |
| 3010 – aguardando reinício | Nenhuma: atualiza após reiniciar |
| Instalou mas não detectou | Conferir a regra de detecção/versão do pacote |
| Sem sync | Não é problema do Adobe: máquina desligada ou fora da rede |

## Pré-requisitos

- Módulo `Microsoft.Graph.Authentication`
- Permissões delegadas: `DeviceManagementManagedDevices.Read.All`, `DeviceManagementApps.Read.All` (também cobre o status do pacote), `Device.Read.All`, `GroupMember.Read.All`
- O modo `Export` baixa o relatório de um blob do Azure (`*.blob.core.windows.net`). Se o proxy bloquear, o script cai para `PorDispositivo`.
  (`GroupMember.ReadWrite.All` quando `$Simular = $false` e há grupo de destino)
- Antes de atribuir o anel All Devices, confirme numa estação que o Delivery Optimization está ativo (`Get-DOConfig` → `DownloadMode: Lan`)

## Observações do relatório

- O filtro do nome do app fica em `Get-ScriptConfig` (`FiltroApp` / `ExcluirApp`). Confira a coluna `AppDetectado` do CSV no primeiro uso.
- O inventário de apps detectados do Intune não é em tempo real: uma máquina recém-atualizada pode aparecer como desatualizada até o próximo inventário.
- Apenas membros do tipo dispositivo entram no relatório.

[← Voltar ao README](../README.md)
