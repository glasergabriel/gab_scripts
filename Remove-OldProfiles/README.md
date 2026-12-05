# Remove-OldProfiles

Deletes local Windows user profiles that have not been used for a given
number of days (default 90). Windows PowerShell 5.1. Made to run on the
computer itself, for example as a PDQ Deploy PowerShell step, or from an
admin PC against remote computers with `-ComputerName`.

**Without `-Delete` the script only reports** what it would delete.

## Usage

```powershell
# Report only
.\Remove-OldProfiles.ps1 -Days 90

# Delete, but never touch svc_* and kiosk
.\Remove-OldProfiles.ps1 -Days 90 -Delete -ExcludeUser 'svc_*,kiosk'

# Report on remote computers (PowerShell remoting / WinRM)
.\Remove-OldProfiles.ps1 -ComputerName PC01,PC02
.\Remove-OldProfiles.ps1 -ComputerName (Get-Content .\pcs.txt) -Delete
```

| Parameter      | Default                                            | Meaning                                                       |
|----------------|----------------------------------------------------|---------------------------------------------------------------|
| `-Days`        | 90                                                 | Delete profiles last used more than this many days ago        |
| `-Delete`      | off                                                | Really delete; without it the script only reports             |
| `-ExcludeUser` | none                                               | Names never deleted; wildcards, array or comma separated text |
| `-LogPath`     | `C:\ProgramData\ProfileCleanup\ProfileCleanup.log` | Log file, renamed to `.old` above 5 MB                        |
| `-ComputerName` | none (local)                                     | Run on these computers through WinRM, in parallel             |
| `-Credential`  | current user                                       | Account for the remote computers                              |

### PDQ Deploy

1. New package, add a **PowerShell** step, add `Remove-OldProfiles.ps1`.
2. Parameters: `-Days 90` first (report only), check the output.
3. Then `-Days 90 -Delete`.
4. Run As: Deploy User or Local System.

### Remote computers

`-ComputerName` runs the same script on each computer through PowerShell
remoting (`Invoke-Command`), all in parallel, and prints the output
computer by computer, then a summary line per computer. Nothing is done to
the local computer. Each target writes its own log; the combined output also
goes to the log on the admin PC.

Needs WinRM on the targets (on by default on servers; on clients via Group
Policy or `winrm quickconfig`) and an account that is admin there.

## How "last used" is found

1. The logon and logoff times Windows writes to
   `HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\<SID>`
   (`LocalProfileLoadTime*` / `LocalProfileUnloadTime*`, Windows 10 1903+,
   Windows 11, Server 2019+). The newer of the two is used.
2. Otherwise the last write time of `NTUSER.DAT`. This can only make a
   profile look newer than it is, never older, so in doubt it is kept.

`Win32_UserProfile.LastUseTime` is not used: Windows Update, antivirus and
backup software keep it recent. The same problem is why the Group Policy
"Delete user profiles older than a specified number of days" often removes
nothing on current Windows versions.

## Never deleted

- System profiles (only `S-1-5-21-*` and Entra ID `S-1-12-1-*` SIDs are considered)
- Loaded profiles (checked again right before each delete)
- The built-in Administrator (RID 500)
- Names matching `-ExcludeUser`
- Profiles where no last-use time can be found

Profiles are deleted through `Win32_UserProfile`, which removes the folder
and the ProfileList registry key. Deleting only the folder would give the
user a TEMP profile at the next logon.

## Output and exit codes

One short line per user profile, oldest first, on the console (PDQ output)
and in the log file. The log contains user names; computer names only in remote mode.
At the end: free space on the system drive before and after.

| Exit code | Meaning                                                       |
|-----------|---------------------------------------------------------------|
| 0         | Done: report only, nothing to delete, or all deleted          |
| 1         | At least one profile could not be (fully) deleted - see log   |
| 2         | Script error, or `-Delete` without admin rights               |
| 3         | `-ComputerName`: a computer could not be reached              |

With `-ComputerName` the exit code is the highest of all computers.
