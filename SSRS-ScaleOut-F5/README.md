# SSRS-ScaleOut-F5

Runbook: fix `rsExecutionNotFound` ("The report execution ... has expired or cannot be found") for an
SSRS 2022 native-mode scale-out behind an F5 BIG-IP LTM virtual server.

Goal: a user opens or configures a report, sits idle for up to 2 hours, and carries on without the error.

Teams: SSRS/DBA, AD/Windows, Network/F5. Window: 60-90 minutes, rolling restarts, no VIP downtime
(drain each node in the F5 pool before touching it).

Names used below are examples. Replace them with yours:

| Example | Meaning |
|---|---|
| `vs_ssrs` | F5 virtual server for SSRS |
| `http_ssrs`, `clientssl_ssrs`, `oneconnect_ssrs`, `serverssl`, `tcp_ssrs` | Profiles already on that virtual server (HTTP, client SSL, OneConnect, server SSL, TCP) |
| `<vip-fqdn>`, `<vip-shortname>` | DNS names of the VIP |
| `<DOMAIN>\<ssrs-svc>` | Shared SSRS service account |

All PowerShell here is for Windows PowerShell 5.1 (`powershell.exe`, the version built into Windows Server). It was
run under 5.1 against a sample config file. Run it elevated on the SSRS nodes.

## Step 0: read the current configuration first (changes nothing)

Two read-only collectors gather everything the phases below look at. Run them before any change, review the
reports, and keep them as the "before" record.

**SSRS nodes and catalog:** [`Get-SsrsNlbConfig.ps1`](Get-SsrsNlbConfig.ps1) (Windows PowerShell 5.1)

```powershell
powershell.exe -ExecutionPolicy Bypass -File .\Get-SsrsNlbConfig.ps1 -ComputerName <node1>,<node2> -VipFqdn <vip-fqdn>
```

- Run it as an account that is local admin on the nodes and can read the catalog databases.
- Remote nodes are read over WinRM. Alternatively, run it on each node without `-ComputerName`.
- The catalog server, database and service account are taken from the first node's WMI. Override them with
  `-SqlInstance`, `-ReportServerDb` and `-ServiceAccount`.
- It writes `SsrsNlbConfig-<timestamp>.txt` (to read) and `.json` (complete data) to the current folder, or to
  `-OutputFolder`.

What it reads:

| Area | Details |
|---|---|
| Per node (WMI, service, registry) | SSRS version, catalog server and database, service account and state, `BackConnectionHostNames`, `DisableLoopbackCheck` |
| Per node (`RSReportServer.config`) | `InstallationID`, MachineKey (a short hash and key lengths, never the keys), `Hostname`, `UrlRoot`, `ReportServerUrl`, authentication types, Extended Protection, URL reservations, read-only flag, existing backups |
| Across nodes | Side-by-side comparison; flags duplicate InstallationIDs |
| Catalog | Server properties (`SessionTimeout`, `SessionAccessTimeout`, `CleanupCycleMinutes`, ...), scale-out members from `dbo.Keys` (without key material) |
| Execution log | Executions per node and status counts for the last 7 days (`-Days`), renders over 300 and 900 seconds, top 10 longest |
| ReportServerTempDB | File sizes and growth settings, space per table, recovery model |
| Kerberos | DNS for the VIP; `setspn -Q` for `HTTP/<vip-fqdn>` and the short name; `setspn -L` for the service account |

**The reports are anonymized.** Every identifying value is replaced with a token:

| Value | Token |
|---|---|
| SSRS nodes, SQL host, SQL instance, VIP | `NODE1`, `SQLHOST1`, `SQLINSTANCE1`, `VIP1` |
| Domains, accounts, UPNs | `DOMAIN1`, `ACCOUNT1`, `UPN1` |
| AD paths (`CN=...,OU=...,DC=...`) | `DN1` |
| Other hosts in URLs, UNC paths, SPNs or DNS names | `HOST1` |
| IPv4 and IPv6 addresses | `IP1` |
| InstallationIDs | `GUID1` |
| Report paths | `REPORT1` |

The same value always gets the same token. That keeps the reports comparable: two nodes with the same MachineKey
hash match, and a duplicate InstallationID shows up as the same `GUID` token twice.

The real values go into a separate `...-MAP-PRIVATE.csv` next to the report. Keep that file and share only the
`.txt` (or `.json`). Use `-ShowNames` only for a report that stays inside your organization. No keys or passwords
are collected in either mode.

**F5 virtual server:** [`Get-F5SsrsConfig.sh`](Get-F5SsrsConfig.sh), run in the BIG-IP bash shell

```
bash Get-F5SsrsConfig.sh vs_ssrs
bash Get-F5SsrsConfig.sh vs_ssrs --show-names    # internal use only, not anonymized
```

It uses only `tmsh list` and `tmsh show`, so it changes nothing. It captures:
- the virtual server with all properties
- every attached profile with all properties, including the TCP idle timeout, OneConnect and NTLM settings
- the persistence profiles
- the pool, its members' status and its monitors
- SNAT and iRules
- connection statistics
- the BIG-IP version and sync status

Passwords, passphrases, secrets and descriptions are replaced with `<redacted>`. Names and addresses are anonymized
the same way as the SSRS report (using Perl, which is part of BIG-IP):
- the virtual server, pool, nodes, devices, device groups, SNAT pools and virtual addresses become `VS1`, `POOL1`,
  `NODE1`, `DEVICE1`, `DEVGROUP1`, `SNATPOOL1` and `VADDR1`
- IPs, DNS names (including certificate names), Host headers, monitor user names and AD paths become `IP1`,
  `HOST1`, `ACCOUNT1` and `DN1`

Profile names stay, because they show which profile is which.

Output, readable by your account only:
- `/var/tmp/f5-ssrs-<timestamp>.txt`: the report, which you can share
- `/var/tmp/f5-ssrs-<timestamp>-MAP-PRIVATE.txt`: the token map, which you keep

`--show-names` skips the anonymization (secrets are still redacted). Run the script with no argument to list the
virtual servers.

Anonymization is pattern-based. Skim the report once before you share it: a name in an unusual place (for example,
inside an iRule) can slip through.

## Paths (SSRS 2022 standalone install)

| Item | Path or name |
|---|---|
| Install root | `C:\Program Files\Microsoft SQL Server Reporting Services\SSRS\` |
| Config file | `...\SSRS\ReportServer\RSReportServer.config` (MachineKey goes here, not in web.config) |
| Service | `SQLServerReportingServices` |
| Tools | `...\SSRS\Tools\Binn\` (`rskeymgmt.exe`, `rs.exe`) |
| Endpoints | `/Reports` (portal), `/ReportServer` (web service) |
| Logs | `...\SSRS\LogFiles\ReportServerService_*.log` |

## 0. Find out what is actually failing

| | A: session expired or view state rejected | B: F5 closed the TCP flow |
|---|---|---|
| Symptom | Idle, then click, page or export gives `rsExecutionNotFound` | Report hangs mid-render, connection reset |
| Cause | Session expired (`SessionTimeout` default 600 s), or a node cannot validate view state created by another node | F5 idle timeout closes the flow while a long query or render sends no bytes |
| Fix | Raise `SessionTimeout`; shared MachineKey; Hostname and UrlRoot | Longer TCP idle timeout |
| Tell | Failure follows idle time. View-state or MAC errors in the log point at MachineKey | Failure follows render time, not idle time |

The target scenario (idle 1-2 hours, then resume) is **A**, and the 10-minute default points first at
`SessionTimeout`. Read `ReportServerService_*.log` for a failing request before you start. A shared MachineKey
is required for any NLB scale-out anyway (Microsoft: needed "so that users can view interactive HTML reports"),
so Phase 1 is worth doing even if the log shows only expiry.

### 0.1 Baseline queries (read-only)

```sql
USE ReportServer;
SELECT Name, Value FROM dbo.ConfigurationInfo WITH (NOLOCK)
WHERE Name IN ('SessionTimeout','SessionAccessTimeout','UseSessionCookies','CleanupCycleMinutes');

SELECT TOP 100 InstanceName, ItemPath, UserName, TimeStart, [Status], ByteCount, [RowCount],
       TimeDataRetrieval + TimeProcessing + TimeRendering AS TotalTimeMS
FROM dbo.ExecutionLog3 WITH (NOLOCK) ORDER BY TimeStart DESC;

-- Space used per table in ReportServerTempDB (no column names assumed)
USE ReportServerTempDB;
SELECT t.name AS TableName, SUM(ps.row_count) AS Rows_,
       SUM(ps.reserved_page_count) * 8 / 1024 AS ReservedMB
FROM sys.dm_db_partition_stats ps JOIN sys.tables t ON t.object_id = ps.object_id
WHERE ps.index_id IN (0,1)
GROUP BY t.name ORDER BY ReservedMB DESC;
```

`SessionData` is a legacy table: Microsoft's SQLCAT notes say SSRS 2008 and later "in general does not write"
to `ChunkData`, `SnapshotData` and `SessionData`, and session snapshots go to the `Segment` table instead. Do not
build checks on those legacy tables. Use the space query above to watch growth.

### 0.2 Check the scale-out and InstallationIDs

- Report Server Configuration Manager > Scale-out Deployment: every node shows `Joined`. Or run `rskeymgmt.exe -l`.
- Every node points at the same catalog database (`<Dsn>` is encrypted, so check in Configuration Manager >
  Database).
- Look for duplicate `InstallationID` values (cloned VMs):

```powershell
Select-String -Path 'C:\Program Files\Microsoft SQL Server Reporting Services\SSRS\ReportServer\RSReportServer.config' -Pattern '<InstallationID>'
```

**Do not edit a duplicate InstallationID in the file.** It ties the node to its row in the keys table. Remove the
node from the scale-out (`rskeymgmt -r <InstallationID>` from a healthy node), fix or rebuild it, then join it again
(`rskeymgmt -j`).

### 0.3 Save the current F5 state (needed for rollback)

From the BIG-IP bash shell:

```
tmsh list ltm virtual vs_ssrs > /var/tmp/vs_ssrs_before.txt
tmsh list ltm profile tcp tcp_ssrs all-properties >> /var/tmp/vs_ssrs_before.txt
tmsh save sys ucs pre_ssrs_change
```

## Order of work

0 diagnostics -> 1 MachineKey, Hostname, UrlRoot -> gate (tests 1 and 2) -> 2 TempDB and SessionTimeout ->
3 SPNs (BackConnectionHostNames only if you see loopback 401s) -> 4 F5 -> 5 acceptance tests.

Before every restart or reboot: disable the node in the F5 pool, wait for its connections to drain, do the work,
enable it, confirm the monitor is green, then move to the next node.

## Phase 1: shared MachineKey and VIP URLs (SSRS/DBA)

### 1.1 Generate the keys once

Keep them in your secrets vault, not in tickets or chat. Every node gets the identical pair.

```powershell
function New-CryptoHex([int]$byteCount) {
    $bytes = New-Object byte[] $byteCount
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    ($bytes | ForEach-Object { $_.ToString('X2') }) -join ''
}
$validationKey = New-CryptoHex 64   # 128 hex characters
$decryptionKey = New-CryptoHex 32   # 64 hex characters (AES-256)
```

### 1.2 Apply on each node (elevated, node drained)

Save this as `Set-SsrsNlbConfig.ps1` and run it with
`powershell.exe -ExecutionPolicy Bypass -File .\Set-SsrsNlbConfig.ps1 -VipFqdn <vip-fqdn> -ValidationKey <key> -DecryptionKey <key>`.
It is safe to run again: it replaces the MachineKey rather than adding a second one. The first run also keeps
`RSReportServer.config.pre-change.bak`, which rollback uses, and later runs never overwrite it.

This matches Microsoft's documented element for SSRS 2017 and later:
`<MachineKey ValidationKey="..." DecryptionKey="..." Validation="SHA1" Decryption="AES"/>` inside `<Configuration>`.
Casing matters.

```powershell
param(
    [Parameter(Mandatory)][string]$VipFqdn,
    [Parameter(Mandatory)][string]$ValidationKey,
    [Parameter(Mandatory)][string]$DecryptionKey
)
$dir    = 'C:\Program Files\Microsoft SQL Server Reporting Services\SSRS\ReportServer'
$config = Join-Path $dir 'RSReportServer.config'
$backup = Join-Path $dir ('RSReportServer.config.{0:yyyyMMdd-HHmmss}.bak' -f (Get-Date))
$original = Join-Path $dir 'RSReportServer.config.pre-change.bak'
if (-not (Test-Path $original)) {
    Copy-Item $config $original
    Write-Host "[+] Original kept for rollback: $original"
}
Copy-Item $config $backup -Force
Write-Host "[+] Backup: $backup"

$xml = New-Object System.Xml.XmlDocument
$xml.PreserveWhitespace = $true
$xml.Load($config)
$root = $xml.Configuration

$old = $root.MachineKey
if ($old) { [void]$root.RemoveChild($old) }
$mk = $xml.CreateElement('MachineKey')
$mk.SetAttribute('ValidationKey', $ValidationKey)
$mk.SetAttribute('DecryptionKey', $DecryptionKey)
$mk.SetAttribute('Validation', 'SHA1')
$mk.SetAttribute('Decryption', 'AES')
[void]$root.AppendChild($mk)

$svc = $root.Service
foreach ($name in 'Hostname','UrlRoot') {
    if (-not $svc.SelectSingleNode($name)) { [void]$svc.AppendChild($xml.CreateElement($name)) }
}
$svc.SelectSingleNode('Hostname').InnerText = $VipFqdn
$svc.SelectSingleNode('UrlRoot').InnerText  = "https://$VipFqdn/ReportServer"
# Do not change <ReportServerUrl>: Microsoft says it adds a round trip through the VIP for every internal request.

$xml.Save($config)
Write-Host "[+] MachineKey, Hostname, UrlRoot applied on $env:COMPUTERNAME"
```

Microsoft warns that opening the Reporting Services configuration tool afterwards can reset `<ReportServerUrl>` to
its default. Keep the backup, and run the drift check (below) after anyone uses the tool.

### 1.3 Restart and gate

`Restart-Service SQLServerReportingServices -Force` on one drained node at a time. Then, through the VIP with
cleared cookies, open 5 different reports and run:

```sql
SELECT TOP 5 InstanceName, ItemPath, TimeStart, [Status]
FROM ReportServer.dbo.ExecutionLog3 WITH (NOLOCK) ORDER BY TimeStart DESC;
```

If more than one `InstanceName` appears and all succeeded, carry on.

## Phase 2: session lifetime and TempDB (SSRS/DBA)

### 2.1 Pre-grow ReportServerTempDB from measurements

```sql
USE ReportServerTempDB;
SELECT name, physical_name, size*8/1024 AS SizeMB,
       CASE WHEN is_percent_growth = 1 THEN CAST(growth AS varchar(10)) + '%'
            ELSE CAST(growth*8/1024 AS varchar(10)) + ' MB' END AS Growth
FROM sys.database_files;
```

Session data lives roughly as long as `SessionTimeout`, so going from 600 s to 7200 s keeps it about 12 times
longer. Take the peak reserved MB from the space query in 0.1 (run it at a busy time), multiply by 12, add
headroom, and pre-grow to that size with fixed-MB growth. Microsoft's SQLCAT guidance also says to pre-grow
rather than rely on autogrow, which causes fragmentation and blocking.

```sql
ALTER DATABASE ReportServerTempDB MODIFY FILE (NAME = N'ReportServerTempDB',     SIZE = <MB>MB, FILEGROWTH = 1024MB);
ALTER DATABASE ReportServerTempDB MODIFY FILE (NAME = N'ReportServerTempDB_log', SIZE = <MB>MB, FILEGROWTH = 512MB);
```

Check the logical file names in the first query before running these.

### 2.2 Set SessionTimeout the supported way

In SSMS, connect to the Reporting Services instance (not the database engine) > right-click the server >
Properties > Advanced > `SessionTimeout` = `7200`. (Or `rs.exe` with a script that calls `SetSystemProperties`.)

Leave `SessionAccessTimeout` at its default. Do not UPDATE `dbo.ConfigurationInfo` directly; it is unsupported.
Restart each node afterwards (drained), then re-run the `ConfigurationInfo` query from 0.1 to confirm `7200`.

## Phase 3: authentication (AD/Windows)

### 3.1 SPNs on the shared service account

All nodes must run as the same domain account.

```
setspn -Q HTTP/<vip-fqdn>
setspn -Q HTTP/<vip-shortname>
setspn -S HTTP/<vip-fqdn>      <DOMAIN>\<ssrs-svc>
setspn -S HTTP/<vip-shortname> <DOMAIN>\<ssrs-svc>
setspn -L <DOMAIN>\<ssrs-svc>
```

`-S` refuses to add a duplicate. SNAT on the F5 does not break Kerberos, as long as clients ask for a ticket to
`HTTP/<vip-fqdn>` and the service account holds that SPN. If reports query SQL Server with Windows integrated
security, set up constrained delegation on the service account; protocol transition is needed only if clients can
arrive over NTLM.

### 3.2 BackConnectionHostNames (only if you see loopback 401s)

Microsoft: this "is required if your server environment involves NTLM authentication on the local computer",
where requests between the portal and the report server otherwise fail with 401. The loopback check does not
affect Kerberos.

```powershell
$path = 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa\MSV1_0'
$new  = @('<vip-shortname>','<vip-fqdn>')
$cur  = (Get-ItemProperty $path -Name BackConnectionHostNames -ErrorAction SilentlyContinue).BackConnectionHostNames
if ($cur) { $new = @($cur) + $new | Select-Object -Unique }
New-ItemProperty $path -Name BackConnectionHostNames -PropertyType MultiString -Value $new -Force
```

If the value exists as a `REG_DWORD`, delete it first. Microsoft's KB says to restart the server for this to take
effect, so plan one reboot per node, drained, one at a time.

### 3.3 Authentication settings

In `RSReportServer.config`, `<AuthenticationTypes>` should list `<RSWindowsNegotiate/>` before
`<RSWindowsNTLM/>`. Keep `<RSWindowsExtendedProtectionLevel>Off</...>` and
`<RSWindowsExtendedProtectionScenario>Proxy</...>`: turning Extended Protection on while the F5 terminates and
re-encrypts TLS breaks authentication.

## Phase 4: F5 BIG-IP (Network/F5)

Never use `profiles replace-all-with` on this virtual server. It would remove the OneConnect, server SSL, client
SSL (your certificate) and HTTP profiles, and the backend would get plain HTTP.

### 4.1 TCP idle timeout (failure B)

If `tcp_ssrs` is used only by this virtual server, change it in place (old value saved in step 0.3):

```
tmsh modify ltm profile tcp tcp_ssrs idle-timeout 900
```

If it is shared with other virtual servers, create a child profile and swap it in one transaction. Run this
inside an interactive `tmsh` session (a transaction does not survive separate `tmsh ...` calls from bash):

```
create cli transaction
create ltm profile tcp tcp_ssrs_900 defaults-from tcp_ssrs idle-timeout 900
modify ltm virtual vs_ssrs profiles delete { tcp_ssrs }
modify ltm virtual vs_ssrs profiles add { tcp_ssrs_900 }
submit cli transaction
save sys config
```

Do not use 7200: idle browser sockets close within minutes, and a 2-hour timeout only fills the connection table.
Check whether the TCP profile applies to both sides (`context all`); the server-side leg can time out too.

### 4.2 Cookie persistence (fallback only)

With a shared MachineKey and sessions held in the catalog, persistence is a fallback, not a requirement. Check what
is already set: `tmsh list ltm virtual vs_ssrs persist`.

```
tmsh create ltm persistence cookie cookie_ssrs defaults-from cookie
tmsh modify ltm virtual vs_ssrs persist replace-all-with { cookie_ssrs { default yes } }
```

`persist replace-all-with` replaces only the persistence list, not profiles; use it only if the saved state shows no
persistence you need to keep. Defaults from the tmsh reference: method `insert`, and `expiration` accepts
`d:h:m:s`, `h:m:s`, `m:s`, seconds or `session-cookie`. A session cookie (expires when the browser closes) is enough;
set `expiration 2:0:0` only if it must survive a browser restart.

### 4.3 NTLM profile (only if clients fall back to NTLM)

Find out from the `Authorization:` request header (`Negotiate YII...` is Kerberos, `NTLM TlRM...` or
`Negotiate TlRM...` is NTLM), not from `klist`.

```
tmsh create ltm profile ntlm ntlm_ssrs defaults-from ntlm insert-cookie-passphrase <new-passphrase>
tmsh modify ltm virtual vs_ssrs profiles add { ntlm_ssrs }
tmsh list ltm virtual vs_ssrs profiles
tmsh save sys config
```

The NTLM profile inserts a cookie (default name `NTLMconnpool`) on the server's 401. Later requests reuse that
server-side connection only if they carry the matching cookie, and by default the pool is keyed by NTLM user. The
default `insert-cookie-passphrase` is `mypassphrase`, so set your own. Check F5 bugs 922413 (memory use with many
long-lived NTLM connections) and 646604 (client hang with NTLM plus OneConnect) against your BIG-IP version. Fixing
the reason Kerberos fails is the real cure; this profile only contains the damage.

### 4.4 APM (if used)

Set the access profile's Inactivity Timeout to 7200 seconds. Leave Maximum Session Timeout at its default.

### 4.5 Sync an HA pair

```
tmsh show cm sync-status
tmsh run cm config-sync to-group <device-group-name>
```

Confirm the sync direction before running it.

## Guardrails

Drift check across nodes. It shows a short hash, never the keys:

```powershell
$servers = '<node1>','<node2>'
$sha = [Security.Cryptography.SHA256]::Create()
foreach ($s in $servers) {
    $p = "\\$s\C$\Program Files\Microsoft SQL Server Reporting Services\SSRS\ReportServer\RSReportServer.config"
    if (-not (Test-Path $p)) { Write-Warning "Cannot reach $p"; continue }
    $c  = New-Object System.Xml.XmlDocument; $c.Load($p)
    $mk = $c.Configuration.MachineKey
    $raw = "$($mk.ValidationKey)|$($mk.DecryptionKey)|$($mk.Validation)|$($mk.Decryption)"
    $h  = ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($raw))) -replace '-','').Substring(0,16)
    [pscustomobject]@{
        Server          = $s
        MachineKeyHash  = $h
        Hostname        = $c.Configuration.Service.Hostname
        UrlRoot         = $c.Configuration.Service.UrlRoot
        ReportServerUrl = $c.Configuration.Service.ReportServerUrl
    }
}
```

All rows must show the same hash, Hostname and UrlRoot.

Do not mark `RSReportServer.config` read-only: updates and the service itself write to it. Use the drift check,
backups and NTFS permissions instead.

## Phase 5: acceptance tests

| # | Test | Expected | Owner |
|---|---|---|---|
| 1 | Clear cookies, open 5 reports through the VIP | All render | SSRS/DBA |
| 2 | Query `ExecutionLog3` after test 1 | More than one `InstanceName` | SSRS/DBA |
| 3 | Open an interactive report, idle 90 minutes, then page or export | Works, no `rsExecutionNotFound` | SSRS/DBA |
| 4 | Disable F5 persistence, repeat test 3 | Still works, so MachineKey is doing its job | F5/DBA |
| 5 | Export to PDF or Excel, click a drillthrough link | Link uses the VIP name, not a node name | SSRS/DBA |
| 6 | Re-run the `ConfigurationInfo` query | `SessionTimeout` = 7200 | SSRS/DBA |
| 7 | `klist` on a client after opening a report | Ticket for `HTTP/<vip-fqdn>` | AD/Windows |
| 8 | Browse `/Reports` subfolders | No 401 | AD/Windows |
| 9 | Disable one node in the pool mid-session | Session continues on the other node, no prompt | F5/DBA |
| 10 | TempDB space query after one business day | Within the pre-grown size, no autogrow events | SSRS/DBA |
| 11 | Run a 10-15 minute report | Completes, no reset (failure B) | F5/DBA |

## Phase 6: Kerberos verification tests (SSRS to SQL hop)

Phase 3 covers the client to VIP hop (`HTTP/` SPNs). This phase covers the second hop: the SSRS service account
(`MSITE\Reports-Svc`) connecting to the catalog on the AG listener (`AN_AG_PRD_HADR`). Symptom when it is wrong:
the connection silently uses NTLM (security error 5023) and `rsExecutionNotFound` appears, only on the node that
hosts the Primary Replica (GEN-PRD-MDB3), while the other node (TA-PRD-MDB3) is clean.

Run the tests in order. Stop at the first failure: later tests depend on earlier ones. Everything here is read-only
except the `klist purge` and the service restart in test 9.

| # | Test | Where | Expected | Owner |
|---|---|---|---|---|
| K1 | SPNs exist for the listener and the node | DC / any domain PC | See K1 below | AD/Windows |
| K2 | No duplicate SPNs | any domain PC | `setspn -X` shows none for these names | AD/Windows |
| K3 | SQL service account matches the SPN owner | SQL node | Same account in K1 and in `services.msc` | AD/Windows |
| K4 | Loopback or `BackConnectionHostNames` | GEN (listener is local) | A Kerberos ticket is obtained locally | AD/Windows |
| K5 | Explicit TCP to the listener, not Shared Memory | GEN | Connection string `tcp:AN_AG_PRD_HADR` | SSRS/DBA |
| K6 | Which scheme do the SSRS connections use? | SQL, on the primary | `KERBEROS` for every `Reports-Svc` row | SSRS/DBA |
| K7 | Ticket for `MSSQLSvc` in the service logon session | SSRS node | A ticket exists | AD/Windows |
| K8 | SQL error log and Windows logs are clean | SQL and SSRS nodes | No 5023 or SSPI failures after the change | SSRS/DBA |
| K9 | Purge, restart, repeat K6 | SSRS node | Still `KERBEROS` after a clean pool | SSRS/DBA |
| K10 | Same K6 result on both nodes and after a failover | both nodes | `KERBEROS` everywhere | SSRS/DBA |
| K11 | Client to VIP hop is still Kerberos | client PC | `Authorization: Negotiate YII...` | AD/Windows |
| K12 | Sticky sessions and key parity | F5 and both nodes | Persistence on, same MachineKey hash | F5/SSRS |
| K13 | Functional run: 5 reports plus a 90-minute idle | client PC | No `rsExecutionNotFound` | SSRS/DBA |

### K1-K3 SPNs for SQL Server (AD/Windows)

Replace the placeholders. `<sql-svc>` is the account the SQL Server engine runs as, not the SSRS account.

```
setspn -Q MSSQLSvc/AN_AG_PRD_HADR
setspn -Q MSSQLSvc/<listener-fqdn>
setspn -Q MSSQLSvc/<listener-fqdn>:1433
setspn -Q MSSQLSvc/GEN-PRD-MDB3
setspn -Q MSSQLSvc/<gen-fqdn>:1433
setspn -Q MSSQLSvc/TA-PRD-MDB3
setspn -Q MSSQLSvc/<ta-fqdn>:1433
setspn -L <DOMAIN>\<sql-svc>
setspn -X -F
```

Each query must return exactly one account, and it must be `<sql-svc>`. Use the real port if it is not 1433. `-X -F`
lists duplicates across the forest; a duplicate SPN makes Kerberos fail and clients fall back to NTLM. If a name is
missing, add it with `setspn -S MSSQLSvc/<name> <DOMAIN>\<sql-svc>` (`-S` refuses duplicates). With a gMSA or a
single account on both nodes, the SPNs go on that account; with separate accounts per node, the listener SPN can
only live on one account, so check how the AG was built before adding it.

### K4 Local connection from SSRS to the listener on the same server

GEN hosts both SSRS and the Primary Replica, so SSRS calls a listener that resolves to its own machine. Test, do
not assume: Microsoft documents `BackConnectionHostNames` for local NTLM loopback 401s, so change the registry only
if this test fails.

```powershell
# On GEN, as the SSRS service account's context if possible (otherwise interactive is a good first signal)
klist purge
Test-NetConnection AN_AG_PRD_HADR -Port 1433
sqlcmd -S tcp:AN_AG_PRD_HADR -E -Q "SELECT auth_scheme FROM sys.dm_exec_connections WHERE session_id = @@SPID"
klist | Select-String 'MSSQLSvc'
```

Expected: `KERBEROS` and a `MSSQLSvc/...` ticket. If it returns `NTLM` while the same command from TA returns
`KERBEROS`, the local loopback is the cause: set `BackConnectionHostNames` (see 3.2 for the script, adding the
listener short name and FQDN), reboot GEN in a maintenance window, and re-run K4.

### K5 Force TCP

In Reporting Services Configuration Manager > Database, or the catalog connection string, use
`tcp:AN_AG_PRD_HADR`. Shared Memory is local-only and authenticates with NTLM, which matches the symptom on GEN.
Confirm with the `net_transport` column in K6: it must be `TCP`, not `Shared memory`.

### K6 The key test: authentication scheme per connection (SQL Server, run on the primary)

```sql
SELECT s.login_name, c.auth_scheme, c.net_transport, c.client_net_address,
       s.program_name, COUNT(*) AS connections
FROM sys.dm_exec_connections AS c
JOIN sys.dm_exec_sessions    AS s ON s.session_id = c.session_id
WHERE s.login_name LIKE N'%Reports-Svc%' OR s.program_name LIKE N'%Report Server%'
GROUP BY s.login_name, c.auth_scheme, c.net_transport, c.client_net_address, s.program_name
ORDER BY connections DESC;
```

Expected: every row `KERBEROS` over `TCP`. Any `NTLM` row is the problem; `client_net_address` tells you which SSRS
node it came from. Run it before the fix (baseline), after the fix with a drained pool (K9), and again after normal
use for an hour.

### K7 Ticket in the service's logon session (SSRS node, elevated)

The service runs as `Reports-Svc` or as a gMSA/Network Service, so it has its own logon session (`0x3e7` is the
SYSTEM session, which covers services running as Network Service or Local System; for a domain account, list
sessions first).

```
klist sessions
klist -li 0x3e7 tickets
```

Look for a ticket to `MSSQLSvc/<listener-fqdn>:1433`. The absence of a ticket before first use is normal; check it
after a report has run.

### K8 Logs

SQL error log (SSMS), SSPI or login failures from the SSRS account:

```sql
EXEC sp_readerrorlog 0, 1, N'SSPI';
EXEC sp_readerrorlog 0, 1, N'Reports-Svc';
```

Windows, both nodes, last 2 hours:

```powershell
Get-WinEvent -FilterHashtable @{LogName='Security'; Id=4624,4625; StartTime=(Get-Date).AddHours(-2)} |
  Where-Object { $_.Message -match 'Reports-Svc' } |
  Select-Object TimeCreated, Id, @{n='AuthPkg';e={($_.Message -split "`n" | Select-String 'Authentication Package').Line.Trim()}} -First 20
```

In event 4624 `Authentication Package: Kerberos` is good,
`NTLM` is not. Compare the count of 5023 errors in the SSRS log
(`C:\Program Files\Microsoft SQL Server Reporting Services\SSRS\LogFiles`) before and after.

### K9 Clean the pool, then retest

```powershell
klist -li 0x3e7 purge
Restart-Service SQLServerReportingServices   # drained node, one at a time
```

Then run a few reports and re-run K6. Existing pooled connections keep the scheme they were opened with, so a result
taken before the restart proves nothing.

### K10 Both nodes and failover

Run K6 against the primary, then fail the AG over (maintenance window, after a backup) and run K6 on the new
primary. The listener SPN and the SSRS tickets must keep working when the primary moves, otherwise the problem will
come back on the next failover.

### K11 Client to VIP

In the browser developer tools (Network tab), open the report request and check `Authorization`:
`Negotiate YII...` is Kerberos, `NTLM ...` or `Negotiate TlRM...` is NTLM. The F5 NTLM profile from 4.3 is only a
fallback; once K6 and K11 are clean it can be removed (agree with the F5 owner first).

### K12 Sticky sessions and key parity

```
tmsh list ltm virtual vs_ssrs persist
```

Then run the MachineKey drift check from Guardrails on both nodes; all hashes must match. Also confirm
`DatabaseQueryTimeout` = 120 in `RSReportServer.config` on both nodes.

### K13 Functional check

Repeat acceptance tests 1, 3 and 9 from Phase 5. Success criterion for the whole phase: K6 shows no NTLM rows, and
no `rsExecutionNotFound` on GEN for one full business day.

## Rollback

SessionTimeout: set it back to 600 in SSMS Server Properties > Advanced.

Config file, on a drained node:

```powershell
$dir = 'C:\Program Files\Microsoft SQL Server Reporting Services\SSRS\ReportServer'
$original = Join-Path $dir 'RSReportServer.config.pre-change.bak'
if (Test-Path $original) {
    Copy-Item $original (Join-Path $dir 'RSReportServer.config') -Force
    Restart-Service SQLServerReportingServices -Force
    Write-Host "[+] Restored $original"
} else {
    Write-Warning "No pre-change backup in $dir; restore one of the timestamped .bak files by hand."
}
```

SPNs, only if this change added them:

```
setspn -D HTTP/<vip-fqdn>      <DOMAIN>\<ssrs-svc>
setspn -D HTTP/<vip-shortname> <DOMAIN>\<ssrs-svc>
```

F5: undo only what was added, using `/var/tmp/vs_ssrs_before.txt`:

```
tmsh modify ltm profile tcp tcp_ssrs idle-timeout <original-value>
tmsh modify ltm virtual vs_ssrs persist none
tmsh modify ltm virtual vs_ssrs profiles delete { ntlm_ssrs }
tmsh save sys config
```

Use `persist none` only if the saved state had no persistence; otherwise put the old profile back. Last resort:
`tmsh load sys ucs pre_ssrs_change` restores the whole BIG-IP configuration, so plan for its impact.

## Sources

- Microsoft: [Configure a report server on a network load balancing cluster](https://learn.microsoft.com/en-us/sql/reporting-services/report-server/configure-a-report-server-on-a-network-load-balancing-cluster?view=sql-server-ver16)
  (MachineKey element, Hostname, UrlRoot, ReportServerUrl, BackConnectionHostNames)
- Microsoft: [Report Server Catalog Best Practices (SQLCAT)](https://learn.microsoft.com/en-us/archive/blogs/sqlcat/report-server-catalog-best-practices)
  (legacy TempDB tables, Segment table, pre-growing, SessionTimeout and data lifetime)
- Microsoft: [Loopback check and BackConnectionHostNames (KB 926642)](https://support.microsoft.com/kb/926642)
- Microsoft: [Session timeout during execution](https://learn.microsoft.com/en-us/archive/blogs/jgalla/session-timeout-during-execution)
  (SessionTimeout and SessionAccessTimeout system properties)
- F5: [tmsh ltm profile ntlm](https://clouddocs.f5.com/cli/tmsh-reference/v16/modules/ltm/ltm_profile_ntlm.html),
  [tmsh ltm persistence cookie](https://clouddocs.f5.com/cli/tmsh-reference/v16/modules/ltm/ltm_persistence_cookie.html),
  [tmsh cli transaction](https://clouddocs.f5.com/cli/tmsh-reference/v16/modules/cli/cli_transaction.html)
- F5: [LTM profiles reference, NTLM and OneConnect](https://techdocs.f5.com/en-us/bigip-16-1-0/big-ip-local-traffic-management-profiles-reference/other-profiles.html)
- F5 bugs: [922413](https://cdn.f5.com/product/bugtracker/ID922413.html), [646604](https://cdn.f5.com/product/bugtracker/ID646604.html)
- F5 K13004262 (TCP idle timeout and keep-alive interval) is referenced on F5's forums; open it on my.f5.com to
  read it.
