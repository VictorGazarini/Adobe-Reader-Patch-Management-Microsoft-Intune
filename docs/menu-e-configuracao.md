# Menu e configuração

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
Remediation         : 18240 OK | 312 com problema | 290 corrigidos | 9 Recurred | 0 falhas | 0 pendentes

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

## Configuração

1. Copie `config\settings.psd1` para `config\settings.local.psd1`
2. Preencha no `settings.local.psd1`: grupo piloto, grupos do relatório e o nome da Remediation
3. Rode `.\Start-AdobeReaderMenu.ps1`

O `settings.local.psd1` tem prioridade e fica **fora do Git** (`.gitignore`), para que nomes de grupos e IDs do ambiente nunca vão para o repositório.

[← Voltar ao README](../README.md)
