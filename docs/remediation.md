# Remediation

An Intune Remediation (detection + remediation script pair) runs daily on every device. It audits the installed Reader version and the health of Adobe's update mechanism, repairs the mechanism when possible and reports the result for each device.

Scripts: [`remediation/Detect-AdobeReaderUpdate.ps1`](../remediation/Detect-AdobeReaderUpdate.ps1) and [`remediation/Remediate-AdobeReaderUpdate.ps1`](../remediation/Remediate-AdobeReaderUpdate.ps1).

## Detection

1. **Version:** compares the installed version with the latest version published by Adobe, queried from the Reader Download Center API (`rdc.adobe.io`). No version is hardcoded.
2. **Grace period:** when a new version is released, the device has `$GraceDays` (default: 10) before it is considered non-compliant. The value is aligned with the packaging rings (`RingDelayDays` 7 + `DeadlineDays` 2 + 1 day of margin): until then, ARM updates the device and, from day 7 on, the Win32 patch package does. The state is stored in `HKLM\SOFTWARE\IntuneRemediations\AdobeReaderUpdate`. This prevents false **Recurred** results: the remediation triggers the updater, but installation takes minutes and the post-remediation detection runs right after.
3. **Offline fallback:** if the API is unreachable (proxy, firewall, endpoint change), detection falls back to the age of the executable (`$MaxAgeDays`, default: 45).
4. **Update mechanism health:** the `Adobe Acrobat Update Task` scheduled task, the `AdobeARMservice` service and the `bUpdater` policy.

Possible outputs (*Pre-remediation detection output* column):

| Output | Meaning |
|---|---|
| `OK \| Installed: X \| Latest: Y` | Up to date |
| `OK \| ... \| Waiting for update (n/10 days)` | New version available; ARM / Intune still within the window |
| `OK \| ... \| API unavailable, binary is n days old` | API unreachable; recent binary |
| `NON-COMPLIANT \| ... \| Outdated for n days` | Not updated within the window |
| `NON-COMPLIANT \| ... \| Update task disabled / ARM service stopped` | Update mechanism broken |
| `... \| bUpdater policy missing` | ADMX profile not applied to the device (informational) |

## Remediation

- Re-enables the ARM scheduled task
- Sets the `AdobeARMservice` service to Automatic and starts it
- Runs `AdobeARM.exe` to force an immediate check

It does not change the `bUpdater` policy, which is owned by the ADMX profile.

## Intune settings

- Run this script using the logged-on credentials: **No** (SYSTEM)
- Run script in 64-bit PowerShell: **Yes**
- Enforce script signature check: **No** (or **Yes**, when the scripts are signed)
- Schedule: **Daily**

[← Back to README](../README.md)
