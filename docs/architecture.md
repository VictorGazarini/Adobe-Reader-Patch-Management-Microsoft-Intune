# Architecture

<p align="center">
  <img src="img/architecture.svg" alt="Architecture: Adobe services, admin workstation scripts, Microsoft Intune / Entra ID and the Windows endpoint, with the data flows between them" width="900">
</p>

Blue components belong to the automated update path; orange components handle exceptions.

## Layers

| Layer | Components | Responsibility |
|---|---|---|
| **Adobe** | `rdc.adobe.io` API, release notes page, `ardownload2.adobe.com`, ARM update service | Source of truth for the latest version, MSP downloads, native updater |
| **Admin workstation** | Menu, patch and full packaging scripts, report | Orchestration: builds packages, configures rings and groups, reads status |
| **Microsoft Intune / Entra ID** | Win32 apps, Remediation, Entra groups, reports | Delivery, compliance auditing and targeting |
| **Windows endpoint** | Custom image, ADMX profile, ARM, Delivery Optimization, endpoint scripts | Installation baseline, update mechanism and local execution |

## Data flows

1. **Version and content:** the admin scripts read the latest version from the Adobe API and download the MSP.
2. **Publishing:** packages, assignments (rings) and group memberships are created in Intune through Microsoft Graph (IntuneWin32App module and Graph `$batch`).
3. **Delivery:** devices receive Win32 content from the Microsoft CDN, shared locally through Delivery Optimization. Devices that can reach Adobe are also updated by ARM.
4. **Telemetry:** Remediation output and Win32 install state flow back to Intune and are read by the dashboard and the report (`AppInvRawData`, device install status, Remediation run summary).
5. **Exceptions:** the report places failing devices into the exceptions group, which receives the full package; the Remediation re-audits them on the next run.

## Baseline layers on the endpoint

| Layer | Owner | Role |
|---|---|---|
| Custom image (MSI + MST) | ConfigMgr / full package | Installs the standard build without bloatware, ARM in automatic mode (`Mode = 3`) |
| ADMX profile | Intune | Locks `bUpdater = 1` so the updater cannot be disabled |
| ARM | Adobe | First update attempt, wherever Adobe is reachable |
| Remediation | Intune | Daily audit and repair of the update mechanism |

[← Back to README](../README.md)
