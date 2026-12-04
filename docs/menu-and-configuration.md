# Menu and configuration

[`Start-AdobeReaderMenu.ps1`](../Start-AdobeReaderMenu.ps1) is the entry point of the solution. It shows a status dashboard and the day-to-day actions:

```
==========================================================
   Adobe Reader - Update lifecycle
==========================================================
Adobe versions:
  Adobe API (Download Center) : 26.003.22110
  Release notes (HTML)        : 26.003.22182 (MSP available)
  Version in use              : 26.003.22182 (from release notes, mode Auto)  <- newer than the API

Intune package       : 26.003.22182 - created 2026-12-03
   Pilot-AdobeReader                   required  available: immediately      deadline: immediately
   Workstations-Country                required  available: 2026-12-08 08:00 deadline: 2026-12-10 08:00
Remediation          : 18240 OK | 312 with issues | 290 fixed | 9 recurred | 0 failed | 0 pending

[1] Refresh dashboard
[2] Create patch package for the new version (rings)
[3] Group report (simulation)
[4] Group report and update groups (apply)
[5] Adobe versions (API x release notes)
[6] View/edit configuration
[7] Create full package (exceptions / new devices)
[0] Exit
```

*(illustrative values)*

- The menu **only orchestrates**: it calls the scripts with the parameters from the configuration. The scripts keep working on their own (and can be scheduled).
- Actions that change something (creating packages, applying group changes) require typing `YES`. Option 3 always runs the report in simulation mode.
- Options 2, 3, 4 and 7 show the Adobe versions and ask which one to use: **Enter** keeps the suggested version, or type another one (e.g. `26.003.22182`). A typed version is accepted only if its MSP exists on Adobe's server.

## Adobe version: API x release notes

Adobe publishes a release in two places, not at the same time:

| Source | What it is | Behavior |
|---|---|---|
| API | Reader Download Center (`rdc.adobe.io`) | Stable JSON, usually **days behind** a release |
| Release notes | Acrobat/Reader release notes page (Continuous track) | Shows the release on **day 0**, but it is HTML: if Adobe changes the page, the reading fails and the API is used |

`Adobe.VersionSource` defines the reference:

- `Auto` (default): highest version between the two. The release-notes version is used **only when its MSP already exists** on `ardownload2.adobe.com` (HEAD request to the exact file the package will download).
- `Api`: API only.
- `ReleaseNotes`: release notes only.

The scripts also accept `-Version 26.003.22182` (explicit version, always wins) and `-VersionSource`.
- The dashboard is read-only (Graph). Packaging uses the IntuneWin32App module, which has its own sign-in: the first run may prompt twice.

## Configuration

1. Copy `config\settings.psd1` to `config\settings.local.psd1`
2. Fill in `settings.local.psd1`: pilot group, report groups, full package baseline folder and the Remediation name
3. Run `.\Start-AdobeReaderMenu.ps1`

`settings.local.psd1` takes precedence and is **excluded from Git** (`.gitignore`), so group names and environment IDs never reach the repository.

| Section | Key | Purpose |
|---|---|---|
| `Adobe` | `Arch`, `Language`, `VersionSource` | Reader installation used across the fleet (`x86` / `Single` by default) and where the reference version comes from (`Auto`, `Api`, `ReleaseNotes`) |
| `Rings` | `PilotGroup`, `FleetGroup`, `RingDelayDays`, `DeadlineDays` | Patch package deployment rings. `FleetGroup` is the ring 1 group (your own scope). In tenants shared with other countries or teams, never use All Devices; `'AllDevices'` is accepted only for tenants managed by a single team |
| `Package` | `Prefix`, `WorkDir` | App name prefix in Intune and local working folder |
| `FullPackage` | `SourceDir`, `ProductCode`, `TargetGroups`, `LogDir`, `MarkerKey` | Full package baseline, detection and assignment |
| `Report` | `QueryGroup`, `OutdatedGroup`, `ExceptionsGroup`, `RemoveCompliant`, `StaleSyncDays`, `InventorySource`, `OutputFolder` | Report defaults |
| `Remediation` | `Name` | Remediation shown on the dashboard |

[← Back to README](../README.md)
