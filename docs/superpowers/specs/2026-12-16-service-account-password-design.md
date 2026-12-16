# Set-ServiceAccountPassword - design

## Intent

Change the password of a list of domain accounts that are used on a list of
servers by Windows services, IIS application pools and scheduled tasks: find
every place each account is used, reset the password in Active Directory, put
the new password in each place, and keep it in KeePass 2.x.

## Goals

- Input: a list of users and a list of servers (files or command line).
- Report only by default: show where each user is used. `-Apply` changes things.
- Generate a different random password for every user.
- Store it in KeePass: write into the `.kdbx`, and/or export a CSV to import.
- No password is lost if a run stops halfway.

## Not in scope

Local accounts, gMSA accounts, IIS "Connect as" credentials, SQL Server
internals, cluster resources, COM+, mapped drives, stored credentials.

## Approaches

Reaching the servers:

1. **PowerShell remoting (WinRM)** - picked. One connection covers services,
   IIS and tasks; same method as Remove-OldProfiles. Needs WinRM and local
   admin on the servers.
2. Remote tools from the admin PC (sc.exe, schtasks, appcmd). No WinRM needed
   for some parts, but passwords go on command lines and IIS still needs
   remoting.

Storing the passwords:

1. **Write into the `.kdbx`** with the KeePass 2.x library (KeePass.exe).
   No plain text on disk.
2. **CSV export** for KeePass import. Simple, but plain text until deleted.

Both are built, as you asked. Choose with `-KeePassDatabase` or `-CsvPath`
(at least one is required with `-Apply`).

## Behaviour

Runs on an admin computer (Windows PowerShell 5.1) with KeePass 2.x, access to
the domain, and WinRM to the servers. The ActiveDirectory module is not needed.

### 1. Find (always)

On every server, in parallel:

- services: the "Log On As" account
- application pools with a custom account (skipped without IIS)
- scheduled tasks running as the user

Names are compared by account SID, so `DOMAIN\user`, `user@domain` and `user`
all match. Tasks that store no password ("only when logged on") are listed but
not changed. The report shows user, server, type, name and state.

### 2. Apply (`-Apply`)

It stops before changing anything if a server cannot be reached
(`-IgnoreUnreachable` overrides), KeePass cannot be opened and saved, or a
user is not found in AD. It asks for confirmation once (`-Confirm:$false`
skips it).

Then one user at a time:

1. Generate a password: 20 characters, always with upper case, lower case,
   digits and symbols (safe symbols only), from a cryptographic random source,
   and not containing the user name.
2. Save it to KeePass / CSV.
3. Reset it in AD. If that fails, put the previous KeePass password back and
   skip the user.
4. Update each service, application pool and task.
5. Restart services that were running and recycle started pools
   (`-NoRestart` skips this). Tasks are not started.
6. Unlock the account if it got locked meanwhile.

A user found on none of the servers is reported and not changed.

### 3. Retry (`-UpdateOnly`)

Takes the password already in the `.kdbx` and only updates the servers, with no
AD reset. For a server that was down or an update that failed. It needs
`-KeePassDatabase`.

## KeePass details

- Master password prompted; `-KeyFile` and `-UseWindowsAccount` supported.
- Group `Service Accounts` (`-KeePassGroup`), one entry per user, matched by
  user name. An existing entry is updated and the old password stays in its
  history. Notes list where the account is used.
- Close the database in KeePass before running; the script warns if KeePass
  is running.

## Safety

- Passwords never go to the console or the log, and travel to the servers as
  SecureString over WinRM.
- The CSV is readable only by you and the script reminds you to delete it.
- Exit codes: 0 done, 1 something failed to update, 2 script error or a check
  failed, 3 server unreachable.

## Testing

Parse check and tests of the parts that need no server (name matching,
password generation, list reading) here. This PC has no KeePass or servers, so
the KeePass write, AD reset and server updates are tested by you: report run
first, then `-Apply` with one test account on one server.

## Files

`Set-ServiceAccountPassword/Set-ServiceAccountPassword.ps1`, its `README.md`,
and a row in the root `README.md`.
