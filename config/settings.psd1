# =====================================================================
#  Configuração do menu (Start-AdobeReaderMenu.ps1)
#
#  Este arquivo é o MODELO versionado no Git: deixe os grupos em branco.
#  Para o seu ambiente, copie para config\settings.local.psd1 e preencha lá.
#  O settings.local.psd1 tem prioridade e fica fora do Git (.gitignore),
#  assim nomes de grupos e IDs internos nunca vão para o repositório.
# =====================================================================
@{
    # Instalação do Reader no parque
    Adobe = @{
        Arch     = 'x86'      # x86 = Reader 32 bits | x64 = Reader 64 bits
        Language = 'Single'   # Single = idioma único (ex.: pt-BR) | MUI = multilíngue
    }

    # Anéis de implantação do pacote Win32
    Aneis = @{
        GrupoPiloto   = ''    # nome ou ObjectId do grupo piloto (anel 0)
        RingDelayDays = 7     # dias até o parque (All Devices) receber
        DeadlineDays  = 2     # dias extras até o prazo final de instalação
    }

    # Empacotamento
    Pacote = @{
        Prefixo = 'Adobe Acrobat Reader Update'   # início do nome do app no Intune
        WorkDir = 'C:\Temp\AdobeReaderPkg'         # pasta de download e empacotamento
    }

    # Pacote COMPLETO (base + MSP): exceções e máquinas novas
    Completo = @{
        Origem       = ''    # pasta com a base: AcroRead.msi, AcroRead.mst, Data1.cab... (ex.: \\servidor\origem\AdobeReaderBase)
        ProductCode  = '{AC76BA86-7AD7-1046-7B44-AC0F074E4100}'   # Reader DC pt-BR (usado na detecção e na remoção)
        GruposAlvo   = @()   # nomes ou ObjectIds que recebem como Required (ex.: o grupo de exceções)
        LogDir       = ''    # pasta de log no endpoint ('' = logs do Intune)
        MarkerKey    = ''    # chave do marcador no registro ('' = não grava)
    }

    # Relatório
    Relatorio = @{
        GrupoConsulta        = ''        # grupo analisado por padrão
        GrupoDesatualizados  = ''        # recebe todos os desatualizados ('' = não alimenta)
        GrupoExcecoes        = ''        # recebe só as exceções ('' = não alimenta)
        RemoverQuemAtualizou = $false    # tira de cada grupo quem não se encaixa mais
        DiasSemSync          = 14        # desatualizado e sem sync há mais que isso = exceção
        FonteInventario      = 'Export'  # Export | PorDispositivo
        PastaSaida           = ''        # '' = Área de Trabalho
    }

    # Remediation (só para o painel)
    Remediation = @{
        Nome = ''   # nome exato da Remediation no Intune ('' = não mostra no painel)
    }
}
