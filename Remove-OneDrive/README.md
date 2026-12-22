# Remove-OneDrive

Removes OneDrive from Windows 11 for every user profile and blocks file sync
by policy. Windows PowerShell 5.1, 64-bit, run as SYSTEM or elevated (for
example as a PDQ Deploy PowerShell step).

Before changing anything it checks all profiles, and stops if one has folders
redirected into OneDrive, online-only files, or settings it cannot read.
Users' OneDrive folders are never deleted.

**Status:** the safety check has been tested only against a simulated registry
and profiles. The script has not been run on Windows yet; try one test PC first.

## Usage

```powershell
# Safety check only, changes nothing
.\Remove-OneDrive.ps1 -CheckOnly

# Remove and block
.\Remove-OneDrive.ps1
```

| Parameter    | Meaning                                                    |
|--------------|------------------------------------------------------------|
| `-CheckOnly` | Run the safety check and exit                              |
| `-Force`     | Remove even if the safety check reports problems           |

| Exit code | Meaning                                               |
|-----------|-------------------------------------------------------|
| 0         | Success                                               |
| 1         | Removal incomplete, or not run as 64-bit administrator |
| 2         | Blocked by the safety check                           |

If a user is blocked: turn off OneDrive folder backup, set their files to
"Always keep on this device" and let sync finish, then run again.
