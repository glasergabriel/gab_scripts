# Set-ServiceAccountPassword

Finds where domain accounts are used on a list of servers (Windows services,
IIS application pools, scheduled tasks), resets their passwords in Active
Directory, updates the servers and keeps the new passwords in KeePass 2.x.

**Without `-Apply` it only reports.**

## Needs

On the computer you run it from:

- Windows PowerShell 5.1
- KeePass 2.x (not needed for a report or with `-CsvPath` only)
- access to the domain, with the right to reset the passwords of these accounts
- PowerShell remoting (WinRM) to the servers, with local admin rights there

## First run

1. Make `users.txt` and `servers.txt`, one name per line (`#` starts a comment).
2. Report, and check that every place you expect is listed:

   ```powershell
   .\Set-ServiceAccountPassword.ps1 -Users .\users.txt -Servers .\servers.txt
   ```

3. Try the change with **one test account on one server**:

   ```powershell
   .\Set-ServiceAccountPassword.ps1 -Users CONTOSO\svc_test -Servers SRV01 -KeePassDatabase D:\it.kdbx -Apply
   ```

4. Check the entry in KeePass (group `Service Accounts`) and that the service
   runs. Then use the full lists.

### Users and servers from AD

Instead of the two text files, give an OU (its sub OUs are included):

```powershell
.\Set-ServiceAccountPassword.ps1 -UserOU 'OU=Service Accounts,DC=contoso,DC=com' -ServerOU 'OU=Servers,DC=contoso,DC=com'
```

To leave users out, add `-ExcludeUsers svc_backup,svc_sql` or
`-ExcludeUsers .\ignore.txt`. A name there that matches no user is reported.

Only enabled accounts are taken, and the report starts with their names. With
`-Apply`, every user from the OU that is found on a server gets a new password,
so read the report first. An enabled computer account of a machine that no
longer exists cannot be checked, and stops `-Apply`.

Close the database in KeePass before running with `-Apply`.

## What `-Apply` does

It stops before changing anything if a server cannot be checked, a user is not
in AD or the password store cannot be written. Then, one user at a time:

1. generates a 20 character password (upper, lower, digit, symbol; symbols
   `!#*+-=?@_`)
2. saves it in KeePass and/or the CSV file
3. resets it in AD (if that fails, the KeePass password is put back)
4. sets it on every service, application pool and task
5. restarts running services (and the services that depend on them) and
   recycles started application pools
6. unlocks the account if it got locked meanwhile

A user found on none of the servers is not changed. The script refuses to
change the account it runs with.

## Report and debug bundle

Every run, also a report-only one, writes a folder under
`C:\ProgramData\ServiceAccountPassword\Runs` (change with `-ReportDir`):

```
2026-12-16_1530_CHANGE\
  LOCAL_ONLY_real_names\    report.html (opens at the end), run.log, alias_map.csv,
                            passwords_PREVIEW.csv (report-only runs)
  debug_bundle\             report.html, run.log, sanitizer_check.txt - names replaced
2026-12-16_1530_CHANGE_debug_bundle.zip      <- the only thing to share
```

In the bundle, servers, users, services, pools, tasks, the domain, addresses,
SIDs and file paths given on the command line are shown as `<server-1>`,
`<user-1>` and so on; `alias_map.csv` says which is which. The bundle is checked
before it is zipped; if a name is left in it, there is no zip and no mail.
Passwords are in neither folder.

The check knows the names the script has seen. A name that appears only inside
a Windows error message (a domain controller's short name, a person's display
name) can stay, so **read `debug_bundle\run.log` once before you share it**.

### Mail the bundle: `-Debug`

Copy `Set-ServiceAccountPassword.settings.example.psd1` to
`Set-ServiceAccountPassword.settings.psd1`, fill in the mail server and
addresses, and add `-Debug` to a run. The three bundle files are attached. What
happened is printed and written to `LOCAL_ONLY_real_names\debug_mail_result.txt`.

A run without `-Apply` ends with **what `-Apply` would do**: which passwords
would be reset in AD and what happens on each server. `passwords_PREVIEW.csv`
shows how the password file will look; its passwords start with `DEMO-` and are
set nowhere. Do not import it. The script does not test in advance that you are
allowed to reset these passwords.

## Parameters

| Parameter | Meaning |
|-----------|---------|
| `-Users`, `-Servers` | Names separated by commas, or a text file |
| `-ExcludeUsers` | Users to leave alone (commas or a text file), domain not needed |
| `-UserOU`, `-ServerOU` | Distinguished name of an OU, in quotes: its enabled users / computers |
| `-Apply` | Really change (asks once) |
| `-KeePassDatabase` | `.kdbx` to write into |
| `-KeyFile`, `-UseWindowsAccount`, `-NoMasterPassword` | How the database is protected |
| `-KeePassGroup` | Default `Service Accounts` |
| `-KeePassExePath` | If KeePass is not in the standard folder |
| `-CsvPath` | New CSV for KeePass import (plain text) |
| `-UpdateOnly` | With `-Apply`: no AD reset, put the KeePass passwords on the servers |
| `-NoRestart` | No restarts or recycles |
| `-GrantLogonAsService` | The scan always checks the "Log on as a service" right of service accounts and warns where it is missing. With this switch, before a service restart, give the account the "Log on as a service" right on that server if it lacks it (off by default; a Group Policy can remove it again). Without it, a failed start says when the right is missing |
| `-IgnoreUnreachable` | Continue although a server could not be checked |
| `-Credential` | Account for the servers and AD |
| `-ReportDir` | Where the run folders go |
| `-NoOpenReport` | Do not open the report at the end |
| `-Debug` | Mail the debug bundle |
| `-LogPath` | Default `C:\ProgramData\ServiceAccountPassword\ServiceAccountPassword.log` |

## CSV import

In KeePass: File > Import > Generic CSV Importer. Separator `,`, text
qualifier `"`, **untick "Interpret `\` as an escape character"** (user names
contain `\`), skip the first row, and map the columns `Title, UserName,
Password, URL, Notes`. Then delete the CSV file.

## If something fails

The summary lists what was not updated. Fix the cause and run again with
`-Apply -UpdateOnly -KeePassDatabase <file>`: it reuses the saved password. The script first
asks AD whether that password is the current one, and leaves the servers alone
if it is not. It updates and restarts every place the user is found, so narrow
`-Servers` to the failed ones if you do not want the others restarted again.
With `-CsvPath` only, import the CSV first, or run a normal `-Apply` again,
which makes a new password. A server that was skipped with
`-IgnoreUnreachable` needs an `-UpdateOnly` run later.

## Exit codes

`0` done, `1` something failed to change, `2` script error or a check failed,
`3` a server could not be checked.

## Not covered

Local accounts, gMSA, IIS "Connect as" credentials, SQL Server internals,
cluster resources, COM+, mapped drives, stored credentials.

`Test-Functions.ps1` checks the parts that need no server.
