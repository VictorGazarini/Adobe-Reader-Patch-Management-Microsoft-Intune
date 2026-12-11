# Remediation

An Intune Remediation (detection + remediation script pair) runs daily on every device. It audits the installed Reader version and the health of Adobe's update mechanism, repairs the mechanism when possible and reports the result for each device.

Scripts: [`remediation/Detect-AdobeReaderUpdate.ps1`](../remediation/Detect-AdobeReaderUpdate.ps1) and [`remediation/Remediate-AdobeReaderUpdate.ps1`](../remediation/Remediate-AdobeReaderUpdate.ps1).

## Detection

1. **Version:** compares the installed version with the latest version published by Adobe, queried from the Reader Download Center API (`rdc.adobe.io`). No version is hardcoded.
2. **Grace period:** a device found outdated has `$GraceDays` (default: 10) before it is considered non-compliant. The value is aligned with the packaging rings (`RingDelayDays` 7 + `DeadlineDays` 2 + 1 day of margin): until then, ARM updates the device and, from day 7 on, the Win32 patch package does. The clock starts the **first** day the device is found outdated and restarts only when its installed version changes (the device made progress). A newer Adobe release does **not** restart it: otherwise a device with a broken updater could stay compliant forever when releases come less than 10 days apart. The state is stored in `HKLM\SOFTWARE\IntuneRemediations\AdobeReaderUpdate`. This also prevents false **Recurred** results: the remediation triggers the updater, but installation takes minutes and the post-remediation detection runs right after.
3. **Offline fallback:** if the API is unreachable (proxy, firewall, endpoint change), detection falls back to the age of the executable (`$MaxAgeDays`, default: 45) and reports `API_UNAVAILABLE`. Scripts run as SYSTEM, which often does not use the user's proxy: count this code to know how many devices are judged by the fallback.
4. **Update mechanism health:** the `Adobe Acrobat Update Task` scheduled task, the `AdobeARMservice` service, the ARM update mode (`iCheckReader` = 3, automatic, in `HKLM\SOFTWARE\WOW6432Node\Adobe\Adobe ARM\1.0\ARM`, plus the per-product `Mode` in `...\Adobe ARM\Legacy\Reader\{product code}`; each value is checked only where it exists) and the `bUpdater` policy.

Output format (*Pre-remediation detection output* column): `RESULT | CODES | Installed: X | details`. The codes are fixed, so the Remediation export can be counted with a pivot table:

| Code | Result | Meaning |
|---|---|---|
| `HEALTHY` | OK | Up to date, update mechanism healthy |
| `OUTDATED_GRACE` | OK | Outdated, still within the grace period |
| `API_UNAVAILABLE` | OK / NON-COMPLIANT | API unreachable; judged by the binary age |
| `NOT_INSTALLED` | OK | Reader not installed |
| `OUTDATED` | NON-COMPLIANT | Not updated within the grace period |
| `NO_UPDATE_OFFLINE` | NON-COMPLIANT | API unreachable and binary older than `$MaxAgeDays` |
| `TASK_MISSING` / `TASK_DISABLED` | NON-COMPLIANT | ARM scheduled task missing or disabled |
| `ARM_MISSING` / `ARM_DISABLED` / `ARM_STOPPED` | NON-COMPLIANT | ARM service missing, disabled or stopped |
| `ARM_MODE` | NON-COMPLIANT | ARM not in automatic mode (3) |
| `POLICY_BLOCKED` | NON-COMPLIANT | `bUpdater` = 0 |
| `POLICY_MISSING` | informational | ADMX profile not applied to the device |
| `VERSION_UNREADABLE` | NON-COMPLIANT | Version of the executable could not be read |

## Remediation

- Re-enables the ARM scheduled task
- Sets the `AdobeARMservice` service to Automatic and starts it
- Sets `iCheckReader` / `Mode` back to 3 where they exist with another value
- Starts the `Adobe Acrobat Update Task` (as Adobe configured it); runs `AdobeARM.exe` directly only when the task cannot be started

It does not change the `bUpdater` policy, which is owned by the ADMX profile.

## Intune settings

- Run this script using the logged-on credentials: **No** (SYSTEM)
- Run script in 64-bit PowerShell: **Yes**
- Enforce script signature check: **No** (or **Yes**, when the scripts are signed)
- Schedule: **Daily**

[← Back to README](../README.md)
