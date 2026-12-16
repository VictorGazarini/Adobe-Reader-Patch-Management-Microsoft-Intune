# Licensed Acrobat devices

The Reader **full package** removes any product with the Reader product code before installing, and that includes a licensed Adobe Acrobat (64-bit). Devices used by licensed users must be **excluded** from it.

Script: [`licensing/Sync-AdobeLicensedDevices.ps1`](../licensing/Sync-AdobeLicensedDevices.ps1). It is standalone (not in the menu): it only builds the group.

## How it works

1. Licensed users. With `-UsersGroup` (recommended), an Entra **user group** is the source of truth (nested groups included). If `licensing\licensed-users.txt` exists, its users are **added** to that group first (only added, never removed), then the group members are used. Without `-UsersGroup`, only the file is used. File format: one per line; `#` = comment. Each line is matched against, in order: with `@`, UPN, `mail`, `proxyAddresses` (aliases) and `otherMails`; without `@`, UPN prefix, `mailNickname`, `onPremisesSamAccountName` and `displayName`. An e-mail that differs from the UPN is found by `mail`/`proxyAddresses`. Users not found are listed with the reason; licensed users with no Windows device found are listed as `NO DEVICE FOUND` (they are not protected). Start from [`licensed-users.example.txt`](../licensing/licensed-users.example.txt); the real file is in `.gitignore`.
2. For each user, finds the Windows devices in Intune where the user is the **primary user** and, by default, where the user **signed in** within the last 30 days (`usersLoggedOn`). The license follows the user, so every device they use is protected.
3. Shows the Adobe products detected on each device (Acrobat x Reader) for review.
4. Adds the missing devices to an **assigned** group. `-RemoveStale $true` also removes members no listed user uses anymore.
5. Writes `reports\<yyyy-MM-dd>\LicensedDevices_<time>.csv` (`;` separated).

Simulation by default.

## Interactive menu

Run the script without `-Group` to open a small menu:

```powershell
.\licensing\Sync-AdobeLicensedDevices.ps1
```

```
==================== Adobe Acrobat - licensed devices ====================
  Account       : admin@contoso.com | tenant <tenant ID>
  Users group   : <users group name> (<ObjectId>)
  Devices group : <devices group name> (<ObjectId>)
  Users file    : 30 user(s) - ...\licensing\licensed-users.txt
  Sign-ins      : yes, last 30 days
  Remove stale  : no
--------------------------------------------------------------------------
[1] Simulate (nothing is changed)
[2] Apply (adds users from the file to the users group, updates the devices group)
[3] Set the users group
[4] Set the devices group
[5] Options (sign-ins, days, remove stale)
[6] Open the last CSV
[7] Switch account / tenant
[0] Exit
```

- Every step prints the elapsed time (`[hh:mm:ss] step`).
- **Apply** asks for `YES`.
- Groups are always set by **ObjectId**; the menu shows the name next to it.
- **[7]** signs out and opens the account picker; optionally type a tenant ID or domain. Groups are saved **per signed-in account + tenant** (an ObjectId only exists in one tenant), so switching back restores them. The profile key in the file is a SHA-256 hash of `account|tenant`: neither the account nor the tenant ID is stored in plain text. `-TenantId` does the same on the command line.
- Devices are only found in the tenant you are connected to. A device managed by another tenant is not reached by this tenant's full package either; protect it with the groups and the full package of that tenant.
- Groups and options are remembered in `licensing\licensing.settings.json` (not versioned).

## Parameters

```powershell
# review (users from a user group)
.\licensing\Sync-AdobeLicensedDevices.ps1 -UsersGroup "<users group ObjectId>" -Group "<devices group ObjectId>"

# apply
.\licensing\Sync-AdobeLicensedDevices.ps1 -UsersGroup "<users group ObjectId>" -Group "<devices group ObjectId>" -Simulate $false

# users from licensed-users.txt instead of a group
.\licensing\Sync-AdobeLicensedDevices.ps1 -Group "<devices group ObjectId>"
```

The user group is only the **source**: it is never used as an exclusion. Intune does not evaluate user-to-device relationships, so a user group excluded from a device-group assignment may not be honored. The exclusion is always the **device** group this script builds.

| Parameter | Default | |
|---|---|---|
| `-Group` | `""` (= menu) | ObjectId of an assigned, cloud-only device group |
| `-UsersGroup` | `""` | ObjectId of the user group with the licensed users (recommended) |
| `-UsersFile` | `licensed-users.txt` next to the script | Used only without `-UsersGroup` |
| `-Simulate` | `$true` | `$false` changes the group |
| `-IncludeLoggedOn` | `$true` | Also devices where the user signed in recently |
| `-LoggedOnDays` | `30` | |
| `-RemoveStale` | `$false` | Removes members that no listed user uses anymore |
| `-TenantId` | `""` | Tenant ID or domain to sign in to (`""` = the account chosen at sign-in) |

## Use the group

- **Full package:** add the group as an **exclusion** on its assignment. A device group exclusion overrides the inclusion, so a licensed device never receives the full package, even if it lands in the exceptions group.
- **Patch package:** optional; its requirement rule already needs `AcroRd32.exe` (32-bit Reader).
- Run the script again from time to time: users change devices.

Permissions: `User.Read.All`, `DeviceManagementManagedDevices.Read.All`, `Device.Read.All`, `GroupMember.Read.All` (simulation) or `GroupMember.ReadWrite.All`.

[← Back to README](../README.md)
