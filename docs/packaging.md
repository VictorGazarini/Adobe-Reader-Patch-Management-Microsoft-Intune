# Packaging

Two Win32 packages are generated automatically: the **patch** package (fleet updates, in rings) and the **full** package (exceptions and new devices).

| | Patch | Full |
|---|---|---|
| Content | MSP only | Baseline (MSI + MST) + MSP + scripts |
| Requires Reader installed | Yes | No |
| Use | Fleet updates, in rings | Exceptions (1603/1642) and new devices |
| Typical assignment | Pilot + fleet group | Exceptions group |

## Patch package

[`packaging/New-AdobeReaderIntunePackage.ps1`](../packaging/New-AdobeReaderIntunePackage.ps1) uses the [IntuneWin32App](https://github.com/MSEndpointMgr/IntuneWin32App) module to:

1. Query the latest version from the Adobe API
2. Stop without changes if that version already exists in Intune (safe to schedule)
3. Download the cumulative MSP (Continuous track), reusing a previous download when available
4. Package it as `.intunewin` and create the Win32 app with:
   - **Install:** `msiexec /p <msp> /qn /norestart`, with a verbose log in `C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\AdobeReaderMSP_<version>.log` (collected by *Collect diagnostics*)
   - **Detection:** executable version **greater than or equal to** the latest version
   - **Requirement:** Reader already installed (patch only, never installs from scratch)
5. Configure **supersedence** (Update) over the previous package, keeping the chain at 2 apps
6. With `-PilotGroupId`, deploy in **rings**:
   - **Ring 0 – pilot:** Required, available immediately
   - **Ring 1 – fleet group** (`-FleetGroupId`): Required, available after `-RingDelayDays` (default 7) at 08:00 device local time, deadline `-DeadlineDays` (default 2) later. Use a group of your own scope (e.g. all workstations of your country): in a tenant shared with other countries or teams, All Devices would reach them too. `-FleetGroupId AllDevices` is accepted for tenants managed by a single team. Without `-FleetGroupId`, only the pilot is assigned
   - The pilot is not excluded from ring 1: in Intune an exclusion overrides the inclusion of the same group and would cancel ring 0. Pilot devices are already up to date by day 7, so the detection rule skips them
   - **Moves the deployments** when the fleet ring is created: every previous package of the same series (same name pattern, architecture and language) loses its assignments, and any extra group it had besides the pilot and fleet groups is moved to the new package (required on the fleet schedule, available as available, exclusions as exclusions). Tenant-wide targets (All Devices / All Users) are never moved. So there are never two versions deployed at the same time
   - Pilot-only runs leave the previous package deployed to the fleet until the new one gets its fleet ring
   - `-NoFleet` assigns to the pilot only
7. Optionally remove old packages (`-CleanupOld`)

Defaults: `-Arch x86 -Language Single` (32-bit, single-language Reader). For 64-bit Reader use `-Arch x64 -Language MUI`.

```powershell
# Create the package + supersedence only (no assignments)
.\packaging\New-AdobeReaderIntunePackage.ps1

# Create and deploy in rings: pilot immediately, fleet after 7 days
.\packaging\New-AdobeReaderIntunePackage.ps1 -PilotGroupId "<pilot-id>" -FleetGroupId "<fleet-id>"

# Different fleet delay
.\packaging\New-AdobeReaderIntunePackage.ps1 -PilotGroupId "<pilot-id>" -FleetGroupId "<fleet-id>" -RingDelayDays 5
```

## Full package (exceptions and new devices)

[`packaging/New-AdobeReaderFullPackage.ps1`](../packaging/New-AdobeReaderFullPackage.ps1) builds the **full installation** package. While the patch package only applies the MSP over the existing Reader, this one removes old and non-standard versions (MUI, legacy Reader) and installs the standard build from scratch: `AcroRead.msi` + `AcroRead.mst` + the latest MSP.

The script:

1. Queries the latest version from Adobe and stops without changes if the package for that version already exists
2. Copies the baseline from `-SourceDir` (ignores old MSP and zip files)
3. Downloads the latest MSP (reuses the patch script download)
4. Stages the package **without a zip** (the `.intunewin` is already compressed; avoids the slow `Expand-Archive` on the endpoint)
5. Creates the Win32 app:
   - **Install:** `Install-AdobeReader.ps1` (exit codes 0 / 3010 / 1)
   - **Uninstall:** `Uninstall-AdobeReader.ps1`
   - **Detection:** `Uninstall\<product code>\DisplayVersion` **greater than or equal to** the latest version (same logic as a typical ConfigMgr detection rule). The MSP, whether delivered by the patch package or by ARM, updates `DisplayVersion`, so a device updated through any path is not reinstalled.
   - **Requirement:** 64-bit Windows
6. Configures supersedence over the previous full package and assigns it as Required to `-TargetGroupIds`

```powershell
.\packaging\New-AdobeReaderFullPackage.ps1 -SourceDir "\\server\source\AdobeReaderBaseline" -TargetGroupIds "<exceptions-group-id>"
```

The baseline (`AcroRead.msi`, `AcroRead.mst`, `Data1.cab`...) is **not stored in the repository**: the MST is an organization-specific customization and the MSI is distributed by Adobe. It lives in an internal folder, set in `FullPackage.SourceDir` in the configuration.

### Endpoint scripts (`packaging/full`)

- **Install:** removes the product codes in the list (retrying on 1618), installs baseline + latest MSP (selected by the **version in the file name**, not by file date), enables `AdobeARMservice` and, when `-MarkerKey` is provided, writes a registry marker.
- **Uninstall:** removes the product. The Uninstall registry key is deleted only when it is **orphaned** (Windows Installer returns 1605). If msiexec fails for any other reason, the key is kept and the script exits with an error: deleting only the key would hide the failure and leave Windows Installer inconsistent.
- CMTrace-format logs. Default: Intune logs folder (collected by *Collect diagnostics*); `-LogDir` changes the destination.

## Prerequisites

- `Install-Module IntuneWin32App` on the admin workstation
- `IntuneWinAppUtil.exe` ([Microsoft-Win32-Content-Prep-Tool](https://github.com/microsoft/Microsoft-Win32-Content-Prep-Tool)) in the `packaging` folder. If it is missing, the module tries to download it.
- An Intune role allowed to create apps (e.g. Intune Administrator)
- Consent for the delegated `DeviceManagementApps.ReadWrite.All` permission on the **Microsoft Graph Command Line Tools** app (the same used by `Connect-MgGraph`). If not granted yet, run once:
  ```powershell
  Connect-MgGraph -Scopes "DeviceManagementApps.ReadWrite.All"
  ```

By default the scripts sign in with your own account (the tenant comes from the account itself) using the public Microsoft Graph Command Line Tools client ID (`14d82eec-204b-4c2f-b7e8-296a70dab67e`). No app registration is required. To use your own app registration, pass `-ClientId`.

## Notes

- The patch must match the installation: architecture (`-Arch`) and language (`-Language`). A MUI patch over a single-language installation fails with `0x8007066A` (error 1642, patch target not found). Check the product code under `Uninstall`: `...-FFFF-...` is MUI; `...-1046-...` is pt-BR (single language).
- Validate the MSP URL pattern and the detection version format before the first production run.

[← Back to README](../README.md)
