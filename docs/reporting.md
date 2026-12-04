# Reporting and exception queue

[`reporting/Get-AdobeReaderGroupReport.ps1`](../reporting/Get-AdobeReaderGroupReport.ps1) shows, for the devices of an Entra ID group, which ones have Reader, which ones are outdated and which ones are **exceptions** (require manual action). It always produces a report and can optionally update two groups.

1. Validates the Adobe API (`rdc.adobe.io`) and gets the latest version
2. Reads the devices of the query group (nested groups included)
3. Matches them with Intune managed devices (`azureADDeviceId`) and reads the app inventory:
   - `Export` (default): Intune `AppInvRawData` report, a single request for the whole tenant. Suited for large tenants.
   - `PerDevice`: `detectedApps` of each device in batches of 20 via `$batch`. Used automatically if the export fails.
4. Classifies each device: `UpToDate`, `Outdated`, `NoReader`, `NotInIntune`, `WrongObjectInGroup` or `QueryError`
5. Reads the **install status of the Win32 patch package** (`getDeviceInstallStatusReport`) and flags an outdated device as an **exception** when:
   - the package **failed** (with the code and a translated reason: 1603, 1642, 1618, 3010, installed but not detected...), or
   - it has **not synced** for more than `-StaleSyncDays` days (powered off or off-network)
6. Prints a summary by status, by version and by exception reason, and exports a full CSV to `reports\<yyyy-MM-dd>` inside the project folder
7. Optionally updates through Graph `$batch` (20 operations per call):
   - **`-OutdatedGroup`:** every device below the latest version (tracking)
   - **`-ExceptionsGroup`:** exceptions only (action queue)

   With `-RemoveCompliant`, devices that no longer qualify are removed from each group. Each item has its own status: 429 and 5xx go back to the queue honoring `Retry-After`; "already a member" counts as success. Errors are written to a `.txt` file in the same reports folder.

## Parameters

Defaults live in the script's `param()` block: open it in the PowerShell ISE, adjust the defaults and press **F5**, call it with parameters, or use the menu.

```powershell
-QueryGroup        "<name or ObjectId>"   # group to analyze
-OutdatedGroup     ""                     # receives every outdated device ("" = not updated)
-ExceptionsGroup   ""                     # receives exceptions only ("" = not updated)

-Simulate          $true    # $true = only shows what would change in the groups
-RemoveCompliant   $false   # $true = removes devices that no longer qualify from each group
-ValidateApiOnly   $false   # $true = only tests the Adobe API
-InventorySource   "Export" # "Export" or "PerDevice"

-ReadPackageStatus $true    # reads the install status of the Win32 patch package
-PackagePrefix     "Adobe Acrobat Reader Update"
-StaleSyncDays     14       # outdated and no sync for longer than this = exception
-OutputFolder      ""       # "" = <project>\reports\<yyyy-MM-dd>
```

```powershell
# Report only
.\reporting\Get-AdobeReaderGroupReport.ps1 -QueryGroup "All-Windows-Devices"

# Report and update the exceptions group
.\reporting\Get-AdobeReaderGroupReport.ps1 -QueryGroup "All-Windows-Devices" -ExceptionsGroup "AdobeReader-Exceptions" -Simulate $false
```

Target groups must be **assigned**, cloud-only and different from each other. Dynamic or on-premises synced groups are rejected. Removal only considers devices of the query group evaluated in the current run; other group members are never removed.

## Device statuses

| Status | Meaning |
|---|---|
| `UpToDate` | Reader at the latest version or newer |
| `Outdated` | Reader below the latest version |
| `NoReader` | Device in Intune, no Reader in the app inventory |
| `NotInIntune` | No Intune-managed Windows device for this Entra object or name: not enrolled, stale object or non-Windows. These devices receive nothing from Intune (Remediation or packages) |
| `WrongObjectInGroup` | The group holds a stale Entra object (e.g. ConfigMgr-only), while another object with the **same name** is the one managed by Intune. Common in hybrid environments after reimaging or re-joining. The `Note` column shows both device IDs: replace the group member with the Intune-managed object |
| `QueryError` | The device inventory could not be read |

Co-managed devices are enrolled in Intune and are classified normally. Whether they actually receive Intune apps depends on the co-management **Client apps** workload (Intune or Pilot Intune).

## Reports folder

Each run writes to `reports\<yyyy-MM-dd>\` inside the project folder (created automatically, excluded from Git):

```
reports\
  2026-12-04\
    AdobeReader_<group>_20261204_1512.csv
    AdobeReader_Errors_Add_EXCEPTIONS_20261204_1513.txt   (only when group updates fail)
```

`-OutputFolder` (or `Report.OutputFolder` in the configuration) overrides the location.

## Handling exceptions

| Reason | Suggested action |
|---|---|
| 1603 – MSI failure | If it repeats: the **full package** (assigned to the exceptions group) reinstalls from scratch |
| 1642 – patch does not match | Non-standard device (MUI or legacy version): the **full package** removes it and installs the standard build |
| 1618 – another installation | None: Intune retries |
| 3010 – waiting for reboot | None: updates after the reboot |
| Installed but not detected | Check the package detection rule / version |
| No sync | Not an Adobe issue: device powered off or off-network |

## Prerequisites

- `Microsoft.Graph.Authentication` module
- Delegated permissions: `DeviceManagementManagedDevices.Read.All`, `DeviceManagementApps.Read.All` (also covers the package status), `Device.Read.All`, `GroupMember.Read.All` (`GroupMember.ReadWrite.All` when `-Simulate $false` and a target group is set)
- The `Export` mode downloads the report from an Azure blob (`*.blob.core.windows.net`). If the proxy blocks it, the script falls back to `PerDevice`.
- Before assigning the All Devices ring, confirm on a workstation that Delivery Optimization is active (`Get-DOConfig` → `DownloadMode: Lan`)

## Notes

- The app name filter lives in `Get-ScriptConfig` (`AppFilter` / `AppExclude`). Check the `DetectedApp` CSV column on the first run.
- The Intune detected-apps inventory is not real time: a recently updated device can show as outdated until the next inventory cycle.
- Only device members are included in the report.

[← Back to README](../README.md)
