# Adobe Reader Patch Management for Microsoft Intune

![PowerShell](https://img.shields.io/badge/PowerShell-5.1%2B-5391FE?logo=powershell&logoColor=white)
![Microsoft Intune](https://img.shields.io/badge/Microsoft%20Intune-Win32%20%7C%20Remediations-0078D4?logo=microsoft&logoColor=white)
![Microsoft Graph](https://img.shields.io/badge/Microsoft%20Graph-API-0078D4?logo=microsoft&logoColor=white)
![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)

**English** | [Português (Brasil)](README.pt-BR.md)

A self-sustaining update lifecycle for Adobe Acrobat Reader DC on large Windows fleets managed by Microsoft Intune. The solution detects new releases directly from Adobe, builds and publishes Win32 packages in deployment rings, audits every device daily and isolates only the exceptions that require manual action, each one with its root cause.

No hardcoded versions, no additional licensing (it does not depend on Intune Suite / Enterprise App Management) and PowerShell only, so it runs in environments with strict hardening policies.

---

## Problem

In fleets of tens of thousands of endpoints, Adobe Reader is typically covered by a custom installation image, an ADMX policy and Adobe's own updater (ARM). None of these layers provides **assurance** that devices are actually up to date:

- **ARM is slow and silent.** When it fails, nothing is reported.
- **Part of the fleet cannot reach Adobe** (authenticated proxies, network segments without internet egress). These devices stay outdated for months, in some cases for more than 200 days.
- **Hundreds of devices end up as "Recurred"** in Intune Remediations, with no clear cause and no possible action.
- **Every new release requires manual work:** download the patch, build the package, distribute it.
- **Mismatched packages break installations:** a multilingual (MUI) patch applied over a single-language installation fails with `0x8007066A`.

## Solution

A closed loop in which each component has a single responsibility and feeds the next one. Once exceptions are remediated the fleet is compliant, and the cycle restarts automatically with the next release.

<p align="center">
  <img src="docs/img/cycle.svg" alt="Update cycle: Adobe release, packaging, ring delivery, Remediation, reporting, full package and back to the start" width="760">
</p>

| When | Component | What happens |
|---|---|---|
| Day 0 | ARM (Adobe) | Starts updating every device that can reach Adobe |
| Day 0 | Packaging | Creates the patch package in Intune; the **pilot ring** receives it immediately |
| Day 7 | Intune | **Fleet group** ring becomes available and installs only where the version is still outdated. Content is delivered from the Microsoft CDN with Delivery Optimization, so it also reaches devices without access to Adobe |
| Daily | Remediation | Audits each device; flags it as non-compliant only after both ARM **and** Intune have had their chance |
| Weekly | Reporting | Places genuine failures into an exceptions group, with error code and root cause |
| Continuous | Full package | Assigned to the exceptions group: removes non-standard installations and reinstalls the baseline from scratch |

**Outcome:** instead of chasing hundreds of devices with no explanation, operations handle only the real exceptions, already classified.

## Technical highlights

- **Dynamic version baseline** from the Adobe Reader Download Center API, with an offline fallback based on binary age when the API is unreachable.
- **Deployment rings:** immediate pilot and a delayed fleet ring targeting a configurable group (safe for tenants shared across countries or business units), with the deployments moved from the previous packages to the new one.
- **Aligned grace period:** the Remediation detection fails a device only after the ring deadline, eliminating false *Recurred* states (the remediation triggers the updater, but installation takes minutes).
- **Idempotent packaging:** scripts can run on a schedule; if the version already exists in Intune, nothing happens.
- **Automatic supersedence** with a short chain, keeping well within Intune limits.
- **Graph at scale:** built for groups of tens of thousands of devices: Reader-only inventory through `detectedApps` (with `AppInvRawData` streaming as fallback), install status through a single export job, group adds of 400 devices per `$batch` call, retry queue honoring `Retry-After`, and per-step timings.
- **Exception queue with diagnostics:** MSI and Intune error codes translated into actions (`1603`, `1642`, `1618`, `3010`, installed but not detected, stale sync).
- **Locale-safe:** works around the IntuneWin32App date-parsing failure on non-English Windows.
- **Safe for public repositories:** group names, IDs and internal paths live in a `settings.local.psd1` file excluded from Git.

## Components

| Component | Runs on | Responsibility |
|---|---|---|
| [`Start-AdobeReaderMenu.ps1`](Start-AdobeReaderMenu.ps1) | Admin workstation | Status dashboard and single entry point |
| [`remediation/`](docs/remediation.md) | Endpoints (daily) | Audits version and updater health; repairs the update mechanism |
| [`packaging/New-AdobeReaderIntunePackage.ps1`](docs/packaging.md) | Admin workstation | **Patch package:** MSP as Win32 app, deployed in rings |
| [`packaging/New-AdobeReaderFullPackage.ps1`](docs/packaging.md#full-package-exceptions-and-new-devices) | Admin workstation | **Full package:** baseline + latest MSP, for exceptions and new devices |
| [`packaging/full/`](docs/packaging.md#endpoint-scripts-packagingfull) | Endpoints | Full install and uninstall, with CMTrace logging |
| [`reporting/Get-AdobeReaderGroupReport.ps1`](docs/reporting.md) | Admin workstation | Compliance report, package install status and exception queue |

## Quick start

```powershell
# 1. Modules (admin workstation)
Install-Module Microsoft.Graph.Authentication, IntuneWin32App -Scope CurrentUser

# 2. Local configuration (excluded from Git)
Copy-Item .\config\settings.psd1 .\config\settings.local.psd1
notepad .\config\settings.local.psd1   # pilot group, report groups, full package source

# 3. Menu
.\Start-AdobeReaderMenu.ps1
```

Menu dashboard (illustrative values):

```
Latest Adobe version : 26.003.22110 (API OK)
Intune package       : 26.003.22110 - created 2026-12-01
   Pilot-AdobeReader    required  available: immediately       deadline: immediately
   Workstations-Country required  available: 2026-12-08 08:00  deadline: 2026-12-10 08:00
Remediation          : 18240 OK | 312 with issues | 290 fixed | 9 recurred
```

## Documentation

- [Architecture](docs/architecture.md)
- [Menu and configuration](docs/menu-and-configuration.md)
- [Licensed Acrobat devices](docs/licensing.md)
- [Remediation: detection and remediation](docs/remediation.md)
- [Packaging: patch and full package](docs/packaging.md)
- [Reporting and exception queue](docs/reporting.md)

## Requirements

- Windows PowerShell 5.1 or PowerShell 7
- An Intune role allowed to create apps and read reports (e.g. Intune Administrator)
- Delegated Microsoft Graph permissions: `DeviceManagementApps.ReadWrite.All`, `DeviceManagementManagedDevices.Read.All`, `DeviceManagementConfiguration.Read.All`, `Device.Read.All`, `GroupMember.Read.All` (`ReadWrite` to update groups)
- Interactive sign-in using the public *Microsoft Graph Command Line Tools* client ID (no app registration required)

## Known limitations and roadmap

- The `rdc.adobe.io` API usually lags days behind a release. In `Auto` mode the admin scripts also read the release notes page and use its version once the MSP is on Adobe's server; any version can be forced with `-Version` (see [Adobe version](docs/menu-and-configuration.md#adobe-version-api-x-release-notes)). The endpoint Remediation keeps using the API only.
- The `rdc.adobe.io` endpoint belongs to Adobe but is **not officially documented**. If it changes, detection falls back to binary age and the dashboard reports it; the current endpoint can be checked in the [Evergreen](https://github.com/aaronparker/evergreen) project.
- The patch must match the installation (architecture and language). The default is 32-bit, single-language Reader (`x86` / `Single`).
- **Next:** non-interactive authentication (certificate or managed identity) to schedule packaging and reporting, closing the loop without manual intervention.
- **Later:** generalize the lifecycle to other third-party applications.

## License

Copyright (C) 2026 Victor Gazarini

Licensed under the [GNU General Public License v3.0](LICENSE). Anyone may use, study, modify and redistribute this project, provided that derivative works are also distributed under the GPL-3.0 with their source code available, so the project and its derivatives remain open source.
