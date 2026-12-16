# Licensed Acrobat devices

The Reader **full package** removes any product with the Reader product code before installing, and that includes a licensed Adobe Acrobat (64-bit). Devices used by licensed users must be **excluded** from it.

Script: [`licensing/Sync-AdobeLicensedDevices.ps1`](../licensing/Sync-AdobeLicensedDevices.ps1). It is standalone (not in the menu): it only builds the group.

## How it works

1. Reads the licensed users from `licensing\licensed-users.txt` (one per line: full UPN, UPN prefix or mailNickname; `#` = comment). Start from [`licensed-users.example.txt`](../licensing/licensed-users.example.txt). The real file is in `.gitignore`.
2. For each user, finds the Windows devices in Intune where the user is the **primary user** and, by default, where the user **signed in** within the last 30 days (`usersLoggedOn`). The license follows the user, so every device they use is protected.
3. Shows the Adobe products detected on each device (Acrobat x Reader) for review.
4. Adds the missing devices to an **assigned** group. `-RemoveStale $true` also removes members no listed user uses anymore.
5. Writes `reports\<yyyy-MM-dd>\LicensedDevices_<time>.csv` (`;` separated).

Simulation by default.

```powershell
# review
.\licensing\Sync-AdobeLicensedDevices.ps1 -Group "Adobe Acrobat - Licensed devices"

# apply
.\licensing\Sync-AdobeLicensedDevices.ps1 -Group "<group ObjectId>" -Simulate $false
```

| Parameter | Default | |
|---|---|---|
| `-Group` | (required) | Name or ObjectId of an assigned, cloud-only device group |
| `-UsersFile` | `licensed-users.txt` next to the script | |
| `-Simulate` | `$true` | `$false` changes the group |
| `-IncludeLoggedOn` | `$true` | Also devices where the user signed in recently |
| `-LoggedOnDays` | `30` | |
| `-RemoveStale` | `$false` | Removes members that no listed user uses anymore |

## Use the group

- **Full package:** add the group as an **exclusion** on its assignment. A device group exclusion overrides the inclusion, so a licensed device never receives the full package, even if it lands in the exceptions group.
- **Patch package:** optional; its requirement rule already needs `AcroRd32.exe` (32-bit Reader).
- Run the script again from time to time: users change devices.

Permissions: `User.Read.All`, `DeviceManagementManagedDevices.Read.All`, `Device.Read.All`, `GroupMember.Read.All` (simulation) or `GroupMember.ReadWrite.All`.

[← Back to README](../README.md)
