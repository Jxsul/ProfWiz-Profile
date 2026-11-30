# ProfWiz PowerShell scripts

PowerShell scripts for automating user profile migrations with ForensiT's User Profile Wizard (`Profwiz.exe`).

| Script | What it does |
| --- | --- |
| [`Save-AzureADUser.ps1`](#save-azureaduserps1) | Exports your Entra ID (Azure AD) users to `ForensiTAzureID.xml`, which User Profile Wizard uses to match users to their Entra ID accounts. |
| [`Migrate-All.ps1`](#migrate-allps1) | Runs a migration on a device using the settings in `Profwiz.config`. |
| [`Migrate-LastLoggedOnUser.ps1`](#migrate-lastloggedonuserps1) | Migrates the profile of the last user who signed in to the device. |
| [`Migrate-BySid.ps1`](#migrate-bysidps1) | Migrates every profile on the device that matches a filter: local, domain or Entra ID accounts. |

## Getting the scripts

**ZIP download:** use **Code → Download ZIP** on GitHub. 

## Running a script

Open PowerShell in the folder containing the script and run:

```powershell
powershell -ExecutionPolicy Bypass -File .\Save-AzureADUser.ps1
```

`-ExecutionPolicy Bypass` applies to that one run only. It doesn't change the PC's settings.

Optionally, you can run the script as an administrator. This will give you the option to install the Microsoft Graph dependencies on all user profiles, which is not strictly required for .\Save-AzureADUser.ps1

---

## Save-AzureADUser.ps1

Signs in to Microsoft Graph and writes every user in your tenant to `ForensiTAzureID.xml` in the current folder. The script installs anything it needs, shows progress at each step and confirms the tenant before it exports anything.

### Requirements

- Windows PowerShell 5.1 or PowerShell 7.
- An account in the tenant you're exporting that can grant or use the delegated Microsoft Graph permissions **User.Read.All** and **Organization.Read.All**. The first time these are used in a tenant, an administrator may need to consent to them.
- Access to the PowerShell Gallery the first time you run it, and whenever modules need updating.

### What it installs

Only the three Microsoft Graph modules the script uses, rather than the whole Microsoft Graph SDK (around 40 modules):

| Module | Used for |
| --- | --- |
| `Microsoft.Graph.Authentication` | Signing in and out |
| `Microsoft.Graph.Users` | Reading users |
| `Microsoft.Graph.Identity.DirectoryManagement` | Reading tenant details |

The three are always kept at the same version, which avoids the "Assembly with same name is already loaded" error. If the faster PSResourceGet installer is available it's used; otherwise the script uses the standard `Install-Module`.

### Options

| Parameter | Effect |
| --- | --- |
| `-SkipUpdateCheck` | Don't check the PowerShell Gallery for newer modules. Missing modules are still installed. Useful for quick repeat runs or on a slow connection. |

```powershell
powershell -ExecutionPolicy Bypass -File .\Save-AzureADUser.ps1 -SkipUpdateCheck
```

### What happens when you run it

1. **Dependency check.** A spinner shows while it looks for the modules and checks the PowerShell Gallery for updates. A summary then lists each module as up to date, update available or not installed.
2. **Install or update, if needed.** This depends on how PowerShell is running:
   - **As administrator:** you're asked whether to install for all users on the PC.
   - **Not as administrator:** you're given a menu:
     - **[1] Install for my user profile only.** No admin needed. A warning appears if your Documents folder is synced by OneDrive, as that can cause problems with these modules.
     - **[2] Install for all users.** Shows how to re-run the script as administrator, then exits.
     - **[3] Skip the update.** Only offered when the modules are installed but out of date. Continues with the installed version.
     - **[Q] Quit.**

   Each install shows a spinner with a running timer and, where the installer reports it, download progress. Large modules can take a few minutes, so don't close the window.
3. **Loading modules.** Each module shows a spinner while it loads.
4. **Sign-in.** A Microsoft sign-in window opens **every time**. The sign-in only lasts for that run and is never saved, so a later run can't silently reuse it. The window can open behind PowerShell, so check the taskbar if you can't see it.
5. **Tenant confirmation.** The script shows the account and tenant you signed in to and asks you to confirm. Windows lists the PC's own work account first in the sign-in window, so this stops you exporting the wrong tenant by mistake. Answer **n** to sign out without creating a file.
6. **Export.** Users are fetched with a spinner (large tenants can take a few minutes), `ForensiTAzureID.xml` is written and the script signs out.

### Output

`ForensiTAzureID.xml` is written to the folder you run the script from. Downstream tools depend on its exact format, so it must not be changed:

```xml
<?xml version="1.0" encoding="utf-8"?>
<?xml-stylesheet type='text/xsl' href='style.xsl'?>
<ForensiTAzureID ObjectId="<tenant id>" Name="contoso.com contoso.onmicrosoft.com" DisplayName="Contoso Ltd">
    <User>
        <UserPrincipalName>jane.smith@contoso.com</UserPrincipalName>
        <ObjectId><user object id></ObjectId>
        <DisplayName>Jane Smith</DisplayName>
    </User>
    ...
</ForensiTAzureID>
```

`Name` lists the tenant's verified domains, separated by spaces.

### Troubleshooting

| Problem | Fix |
| --- | --- |
| "Administrator permissions are needed…" | Choose **[1]** to install for your own profile, or run PowerShell as administrator (see [Running a script](#running-a-script)). |
| The sign-in window doesn't appear | It has probably opened behind PowerShell. Check the taskbar. |
| You signed in to the wrong tenant | Answer **n** at the confirmation prompt and run the script again. |
| You're asked to install the NuGet provider | Answer **Y**. Older versions of PowerShell need it to download modules. |
| "The PowerShell Gallery could not be reached" | Check the PC's internet or proxy access to `www.powershellgallery.com`. If the modules are already installed, the script carries on without updating. |
| "Assembly with same name is already loaded" | Another version of the Graph modules is already loaded in this window. Close PowerShell, open a new window and run the script again. |

---

> [!WARNING]
> The scripts below have not been reviewed or modified. I don't use them, and they were forked directly from the upstream repo.
>
> I may update them at a later date, but for now please consult the ProfWiz docs directly if you intend to use them.


## Migrate-All.ps1

Runs User Profile Wizard on the device using the settings in `Profwiz.config`.

**Needs, in the same folder:** `Profwiz.exe`, `Profwiz.config`, and any files the config refers to.

1. Copies `Profwiz.exe` to `C:\ProgramData\ForensiT\Migrate`, along with any files referenced in `Profwiz.config` by `UserLookupFile`, `MachineLookupFile`, `RunAs` and `AzureObjectIDFile`. For example, `AzureObjectIDFile` would point to the `ForensiTAzureID.xml` from `Save-AzureADUser.ps1`. It writes a copy of the config with those paths changed to the local copies.
2. Runs `Profwiz.exe /REBOOTDELAY 30`.
3. If the migration succeeds, writes a flag file so the script doesn't run twice.
4. Deletes the local copy in `C:\ProgramData\ForensiT\Migrate`.

**Settings at the top of the script:**

| Setting | Default | Meaning |
| --- | --- | --- |
| `$MachineFlagName` | `ForensiTMigrated` | Name of the flag file, created in the AppData\Roaming folder of the account running the script. |
| `$Debug` | `$true` | If the flag file exists, ask whether to delete it and run again. Set to `$false` for unattended use, so the script just exits. |

## Migrate-LastLoggedOnUser.ps1

Migrates the profile of the last user who signed in to the device.

**Needs, in the same folder:** `Profwiz.exe`.

1. Reads the last signed-in user from the registry. A local account shown as `.\username` is changed to `COMPUTERNAME\username`.
2. Runs `Profwiz.exe /LOCALACCOUNT <user>`.
3. If the migration succeeds, writes the same flag file as `Migrate-All.ps1`. `$MachineFlagName` and `$Debug` work the same way.

## Migrate-BySid.ps1

Migrates every profile on the device that matches a filter, then restarts the device if any migration succeeded.

**Needs, in the same folder:** `Profwiz.exe`, and a lookup file if you use one.

**You must edit the script before running it.** It stops with a warning until a filter is set. In the settings section at the top:

| Setting | Meaning |
| --- | --- |
| `$Filter` | Uncomment one: `LocalSids` (local accounts on this device), `DomainSids` (accounts from one Active Directory domain) or `AzureSids` (Entra ID accounts). |
| `$DomainRID` | Required with `DomainSids`: your domain's SID prefix, for example `S-1-5-21-2010793018-3992016981`. |
| `$LookupFile` | Optional CSV for renaming users, with two columns: old name, new name. Without it, each profile is migrated to an account with the same name. |
| `$PassByFolderName` | Leave as `$True`. `$False` isn't supported yet. |

**What it does:**

1. Lists the profiles in the registry, skipping system accounts and built-in Administrator accounts.
2. For each profile that matches the filter, works out the target account name: the profile folder name without any `.SUFFIX`, or its match in the lookup file.
3. Runs `Profwiz.exe /SOURCEPROFILE <folder> /TARGETACCOUNT <name> /NOREBOOT` for each profile.
4. **Restarts the device straight away** if at least one migration succeeded. Save any work before running it.
