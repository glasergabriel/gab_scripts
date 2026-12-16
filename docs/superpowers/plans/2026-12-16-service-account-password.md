# Set-ServiceAccountPassword Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Find where domain accounts are used on a list of servers, reset their passwords in AD, update services, app pools and tasks, and store the passwords in KeePass 2.x.

**Architecture:** One self-contained script, run on an admin computer. Server work is sent as scriptblocks over `Invoke-Command`; AD work uses `System.DirectoryServices.AccountManagement`; KeePass work loads `KeePass.exe` as a library.

**Tech Stack:** Windows PowerShell 5.1, WinRM, KeePass 2.x. No modules to install.

**Spec:** `docs/superpowers/specs/2026-12-16-service-account-password-design.md`

## Global Constraints

- Report only unless `-Apply`.
- Password: 20 characters, upper, lower, digit and safe symbol each at least once, cryptographic random source, not containing the user name. Safe symbols: `!#*+-=?@_`
- Passwords never reach the console or the log; they go to servers as `SecureString`.
- Exit codes: 0 done, 1 something failed to update, 2 script error or a check failed, 3 server unreachable.
- Domain accounts only.
- Script file is ASCII (PowerShell 5.1 reads BOM-less files as ANSI).
- No real domain, server or user names in the repository.

## Review Focus

- A user or server file with blank lines, `#` comments, spaces or duplicates: ignored or merged.
- The same account written `DOMAIN\user`, `user@domain` or `user`: one account, all places found.
- A same-named local account (`.\user`, `SERVER\user`): not matched.
- The CSV file already exists from an earlier run: it is not overwritten; the run stops before any change.
- One server drops out between find and update: the others still get the password, the failure is listed, exit 1, and `-UpdateOnly` is suggested.

## File Structure

- `Set-ServiceAccountPassword/Set-ServiceAccountPassword.ps1` - the script.
- `Set-ServiceAccountPassword/Test-Functions.ps1` - checks for the parts that need no server; no Pester.
- `Set-ServiceAccountPassword/README.md`, root `README.md` row.

The script takes a hidden `-FunctionsOnly` switch that returns after the function definitions, so the test file can dot-source it.

---

### Task 1: Input, names and passwords

**Interfaces - Produces:**
- `Read-NameList([string[]]$Value) -> string[]` (each value is a name, a comma list or a file path)
- `New-AccountPassword([string]$UserName, [int]$Length = 20) -> SecureString`
- `Test-AccountMatch([string]$Found, [string]$FoundSid, [string]$TargetSid) -> bool`
- `ConvertTo-PlainText([SecureString]$Secure) -> string`

- [ ] Write `Test-Functions.ps1`: 500 passwords all 20 long with all four classes, no user name, no two equal; `Read-NameList` drops blanks, comments and duplicates (any case) and reads a file; `Test-AccountMatch` is true only for an equal SID and false for `.\user`.
- [ ] Run `powershell -File .\Set-ServiceAccountPassword\Test-Functions.ps1`; expect failure (no script).
- [ ] Implement the parameters and the four functions; rerun until all pass; commit.

### Task 2: Find and report

**Interfaces - Produces:** `Find-AccountUsage([string[]]$Server, $Account, [pscredential]$Credential)` returning `Usage` (objects: `User, Server, Type` (Service|AppPool|Task), `Name, State, CanUpdate`) and `Unreachable`. `$Account` objects carry `Name, DomainUser, Sid`.

- [ ] Implement `Resolve-DomainAccount` (AccountManagement; missing user stops the run with `-Apply`, is a warning otherwise).
- [ ] Implement the remote scan: `Win32_Service.StartName`; `WebAdministration` pools with `identityType` SpecificUser; `Get-ScheduledTask` principal, `CanUpdate` only for `LogonType` Password. Each found name is translated to a SID on the server.
- [ ] Print the report and the unreachable list; parse check and tests pass; commit.

### Task 3: Password stores

**Interfaces - Produces:** `Open-KeePassStore(...)`, `Set-KeePassPassword($Store, $UserName, [SecureString]$Password, [string]$Notes)` returning an undo action, `Get-KeePassPassword($Store, $UserName) -> SecureString`, `Add-CsvPassword($Path, $UserName, [SecureString]$Password, $Notes)`, `Set-CsvStatus($Path, $UserName, $Status)`.

- [ ] KeePass: load `-KeePassExePath` (default `$env:ProgramFiles\KeePass Password Safe 2\KeePass.exe`), composite key from prompt / `-KeyFile` / `-UseWindowsAccount`, group `Service Accounts`, `CreateBackup` before changing an entry, save, warn if KeePass is running.
- [ ] CSV: columns `Title,UserName,Password,URL,Notes`; refuse an existing file; ACL for the current user only.
- [ ] Add a CSV round-trip check to `Test-Functions.ps1`; run; commit.

### Task 4: Apply and UpdateOnly

**Interfaces - Consumes:** everything above.

- [ ] Pre-checks (unreachable, store opens and saves, all users in AD), then `ShouldProcess` once (`ConfirmImpact='High'`).
- [ ] Per user in the order of the spec: password, store, `SetPassword` (on failure undo the store and skip), remote update (`Win32_Service` `Change`; `processModel.password`; `Set-ScheduledTask`), restart running services with their running dependents and recycle started pools unless `-NoRestart`, `UnlockAccount`.
- [ ] `-UpdateOnly`: password from KeePass, no AD reset. Summary and exit code. Log file.
- [ ] Parse check, tests, and a report run on this PC against an unreachable server name (expect exit 3, nothing changed); commit.

### Task 5: Documentation

- [ ] `README.md` with requirements, examples, first-run steps with one test account, exit codes; root table row; commit.
