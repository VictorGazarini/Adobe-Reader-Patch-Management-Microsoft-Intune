# =====================================================================
#  Menu configuration (Start-AdobeReaderMenu.ps1)
#
#  This file is the TEMPLATE tracked in Git: keep the groups empty.
#  For your environment, copy it to config\settings.local.psd1 and fill it there.
#  settings.local.psd1 takes precedence and is excluded from Git (.gitignore),
#  so group names and internal IDs never reach the repository.
# =====================================================================
@{
    # Reader installation used across the fleet
    Adobe = @{
        Arch     = 'x86'      # x86 = 32-bit Reader | x64 = 64-bit Reader
        Language = 'Single'   # Single = single language (e.g. pt-BR) | MUI = multilingual
        # Where the reference version comes from:
        #   Auto         = highest between the API and the release notes (MSP checked on Adobe's server)
        #   Api          = Reader Download Center API only (usually days behind a release)
        #   ReleaseNotes = release notes page only
        VersionSource = 'Auto'
    }

    # Win32 patch package deployment rings
    Rings = @{
        PilotGroup    = ''    # name or ObjectId of the pilot group (ring 0)
        FleetGroup    = ''    # name or ObjectId of the fleet group (ring 1) - your own scope, e.g. all workstations of your country
                              # 'AllDevices' = tenant-wide All Devices (only if the tenant is managed by a single team)
        RingDelayDays = 7     # days until the fleet group receives it
        DeadlineDays  = 2     # extra days until the installation deadline
    }

    # Packaging
    Package = @{
        Prefix  = 'Adobe Acrobat Reader Update'   # start of the app name in Intune
        WorkDir = 'C:\Temp\AdobeReaderPkg'         # download and packaging folder
    }

    # FULL package (baseline + MSP): exceptions and new devices
    FullPackage = @{
        SourceDir    = ''    # baseline folder: AcroRead.msi, AcroRead.mst, Data1.cab... (e.g. \\server\source\AdobeReaderBaseline)
        ProductCode  = '{AC76BA86-7AD7-1046-7B44-AC0F074E4100}'   # Reader DC pt-BR (used for detection and removal)
        TargetGroups = @()   # names or ObjectIds that receive it as Required (e.g. the exceptions group)
        LogDir       = ''    # log folder on the endpoint ('' = Intune logs)
        MarkerKey    = ''    # registry marker key ('' = not written)
    }

    # Reporting
    Report = @{
        QueryGroup      = ''        # default group to analyze
        OutdatedGroup   = ''        # receives every outdated device ('' = not updated)
        ExceptionsGroup = ''        # receives exceptions only ('' = not updated)
        RemoveCompliant = $false    # removes devices that no longer qualify from each group
        StaleSyncDays   = 14        # outdated and no sync for longer than this = exception
        InventorySource = 'DetectedApps'  # DetectedApps (fastest) | Export | PerDevice
        OutputFolder    = ''        # '' = <project>\reports\<yyyy-MM-dd>
    }

    # Remediation (dashboard only)
    Remediation = @{
        Name = ''   # exact name of the Remediation in Intune ('' = hidden from the dashboard)
    }
}
