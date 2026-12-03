# Adobe Reader Patch Management com Microsoft Intune

![PowerShell](https://img.shields.io/badge/PowerShell-5.1%2B-5391FE?logo=powershell&logoColor=white)
![Microsoft Intune](https://img.shields.io/badge/Microsoft%20Intune-Win32%20%7C%20Remediations-0078D4?logo=microsoft&logoColor=white)
![Microsoft Graph](https://img.shields.io/badge/Microsoft%20Graph-API-0078D4?logo=microsoft&logoColor=white)
![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)

[English](README.md) | **Português (Brasil)**

Ciclo de atualização **auto-sustentável** do Adobe Acrobat Reader DC para parques Windows de grande escala: detecta a versão nova direto na Adobe, gera e publica os pacotes no Intune em anéis, audita cada máquina diariamente e isola apenas as exceções que precisam de ação humana, com o motivo de cada uma.

Sem versão fixa no código, sem licença extra (não depende do Intune Suite/Enterprise App Management) e feito só com PowerShell, para funcionar em ambientes com hardening rígido.

---

## Problema

Em parques de dezenas de milhares de estações, o Reader costuma contar com uma imagem de instalação customizada, uma política ADMX e o updater da própria Adobe (ARM). Nenhuma dessas camadas oferece **garantia** de que as máquinas estão de fato atualizadas:

- **O updater da Adobe (ARM) é lento e silencioso:** quando falha, ninguém fica sabendo.
- **Parte do parque não alcança a Adobe** (proxy autenticado, segmentos sem saída para a internet). Essas máquinas ficam **meses** desatualizadas, em alguns casos por mais de 200 dias.
- **Centenas de máquinas ficam como "Recurred"** na Remediation, sem causa clara e sem ação possível.
- **Cada versão nova exige trabalho manual:** baixar o patch, montar o pacote e distribuir.
- **Pacote incompatível quebra a instalação:** patch multilíngue (MUI) aplicado sobre instalação de idioma único falha com `0x8007066A`.

## Solução

Um ciclo fechado em que cada peça tem um papel e alimenta a seguinte. Quando as exceções são resolvidas, o parque fica em dia e o ciclo recomeça sozinho na próxima versão:

<p align="center">
  <img src="docs/img/ciclo.svg" alt="Ciclo de atualização: Adobe publica, empacotamento, entrega em anéis, Remediation, relatório, pacote completo e de volta ao início" width="680">
</p>

| Quando | Quem age | O que acontece |
|---|---|---|
| Dia 0 | ARM (Adobe) | Começa a atualizar onde alcança a Adobe |
| Dia 0 | Empacotamento | Cria o patch no Intune; o **piloto** recebe na hora |
| Dia 7 | Intune | **All Devices** recebe, só onde a versão ainda é antiga. O conteúdo vem da CDN da Microsoft com Delivery Optimization, então chega também às máquinas sem acesso à Adobe |
| Diário | Remediation | Audita cada máquina; só marca não conforme depois que o ARM **e** o Intune tiveram a chance |
| Semanal | Relatório | Coloca no grupo de exceções quem falhou de verdade, com o código e o motivo |
| Contínuo | Pacote completo | Atribuído às exceções: remove o que está fora do padrão e reinstala do zero |

**Resultado:** em vez de perseguir centenas de máquinas sem saber o porquê, a operação trata apenas as exceções reais, já classificadas.

## Destaques técnicos

- **Versão dinâmica:** a referência vem da API do Reader Download Center, com fallback offline pela idade do binário quando a API está inacessível.
- **Implantação em anéis:** piloto imediato e parque com atraso configurável, com o piloto excluído do anel geral e as atribuições do pacote anterior removidas.
- **Carência alinhada:** a detecção da Remediation só reprova depois do prazo dos anéis, o que elimina o falso *Recurred* (a remediação dispara o update, mas a instalação leva minutos).
- **Idempotente:** os scripts de empacotamento podem rodar agendados; se a versão já existe no Intune, não fazem nada.
- **Supersedence automática** com cadeia curta, para não estourar o limite do Intune.
- **Graph em escala:** export `AppInvRawData` para inventário do tenant inteiro numa requisição, `$batch` de 20 operações com fila e respeito ao `Retry-After`, e leitura do status de instalação por dispositivo.
- **Fila de exceções com diagnóstico:** códigos MSI traduzidos em ação (`1603`, `1642`, `1618`, `3010`, instalado mas não detectado, sem sync).
- **Robusto em pt-BR:** contorna o erro de parse de data do módulo IntuneWin32App em Windows não inglês.
- **Seguro para repositório público:** grupos, IDs e caminhos internos ficam num `settings.local.psd1` fora do Git.

## Componentes

| Componente | Onde roda | Papel |
|---|---|---|
| [`Start-AdobeReaderMenu.ps1`](Start-AdobeReaderMenu.ps1) | Estação do admin | Painel de situação e porta de entrada única |
| [`remediation/`](docs/remediation.md) | Endpoints (diário) | Audita versão e saúde do ARM; corrige o mecanismo |
| [`packaging/New-AdobeReaderIntunePackage.ps1`](docs/empacotamento.md) | Estação do admin | **Patch**: MSP como Win32, em anéis |
| [`packaging/New-AdobeReaderFullPackage.ps1`](docs/empacotamento.md#pacote-completo-exceções-e-máquinas-novas) | Estação do admin | **Completo**: base + MSP, para exceções e máquinas novas |
| [`packaging/full/`](docs/empacotamento.md#scripts-do-endpoint-packagingfull) | Endpoints | Instalação e remoção completas, com log CMTrace |
| [`reporting/Get-AdobeReaderGroupReport.ps1`](docs/relatorio.md) | Estação do admin | Relatório, status do pacote e fila de exceções |

## Início rápido

```powershell
# 1. Módulos (estação do admin)
Install-Module Microsoft.Graph.Authentication, IntuneWin32App -Scope CurrentUser

# 2. Configuração local (fica fora do Git)
Copy-Item .\config\settings.psd1 .\config\settings.local.psd1
notepad .\config\settings.local.psd1   # grupo piloto, grupos do relatório, base do pacote completo

# 3. Menu
.\Start-AdobeReaderMenu.ps1
```

Painel do menu (valores ilustrativos):

```
Última versão Adobe : 26.3.22110 (API OK)
Pacote no Intune    : 26.3.22110 - criado em 01/12/2026
   Piloto-Adobe        required  disponível: imediato          prazo: imediato
   All Devices         required  disponível: 08/12/2026 08:00  prazo: 10/12/2026 08:00
Remediation         : 18240 OK | 312 com problema | 290 corrigidos | 9 Recurred

[1] Atualizar painel        [2] Criar pacote de patch (anéis)   [7] Criar pacote completo
[3] Relatório (simulação)   [4] Relatório e atualizar grupos    [5] Testar API   [6] Configuração
```

## Documentação

- [Menu e configuração](docs/menu-e-configuracao.md)
- [Remediation: detecção e remediação](docs/remediation.md)
- [Empacotamento: patch e pacote completo](docs/empacotamento.md)
- [Relatório e fila de exceções](docs/relatorio.md)

## Requisitos

- Windows PowerShell 5.1 ou PowerShell 7
- Papel no Intune que permita criar apps e ler relatórios (ex.: Intune Administrator)
- Permissões delegadas do Graph: `DeviceManagementApps.ReadWrite.All`, `DeviceManagementManagedDevices.Read.All`, `DeviceManagementConfiguration.Read.All`, `Device.Read.All`, `GroupMember.Read.All` (`ReadWrite` para alimentar grupos)
- Autenticação com o próprio usuário, pelo client ID público do *Microsoft Graph Command Line Tools* (sem app registration)

## Limitações conhecidas e próximos passos

- A API `rdc.adobe.io` é da Adobe, mas **não é documentada**. Se mudar, a detecção cai no fallback e o painel mostra o aviso; o endpoint atual pode ser conferido no projeto [Evergreen](https://github.com/aaronparker/evergreen).
- O patch precisa bater com a instalação (arquitetura e idioma). O padrão é Reader 32 bits pt-BR (`x86` / `Single`).
- **Próximo passo:** autenticação não interativa (certificado ou managed identity) para agendar empacotamento e relatório, fechando o ciclo sem intervenção.
- **Depois:** abstrair o ciclo para outros aplicativos de terceiros.

## Licença

Copyright (C) 2026 Victor Gazarini

Distribuído sob a [GNU General Public License v3.0](LICENSE). Qualquer pessoa pode usar, estudar, modificar e redistribuir o projeto, desde que trabalhos derivados também sejam distribuídos sob a GPL-3.0 com o código-fonte disponível, de forma que o projeto e seus derivados permaneçam open source.
