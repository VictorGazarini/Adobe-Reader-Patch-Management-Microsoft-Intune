# Remediation

## Detecção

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

## Remediação

- Reativa a tarefa agendada do ARM
- Coloca o serviço `AdobeARMservice` em Automático e inicia
- Executa o `AdobeARM.exe` para forçar a checagem imediata

Ela não altera a política `bUpdater`, que é responsabilidade do perfil ADMX.

## Configuração no Intune

- Run this script using the logged-on credentials: **No** (SYSTEM)
- Run script in 64-bit PowerShell: **Yes**
- Enforce script signature check: **No** (ou **Yes**, se os scripts forem assinados)
- Schedule: **Daily**

[← Voltar ao README](../README.md)
