==============================================================================
 Staged-Reboot.ps1  -  version 2.31.1
 Monthly Windows Update automation: staged, verified reboot of servers in
 waves, with F5 drain, SQL Server Always On maintenance, a check that the
 latest build is installed, and sanitized debug logging.
==============================================================================

CONTENTS
  1.  What the script does
  2.  Files
  3.  Requirements
  4.  The CSV file
  5.  Parameters
  6.  How to run it
  6a. Running as a gMSA (scheduled task, no stored password)
  6b. Installing the update where SCCM does not (-InstallOnly)
  6c. Servers not in the domain (Invoke-LocalUpdate.ps1)
  6d. Running it from InfraPortal (web UI)
  6e. Power cycle instead of reboot (VMware)
  6f. F5 drain over IsAlive folders
  6g. Physical servers: hardware check and a longer reboot wait
  6h. Windows 10/11 workstations: never rebooted with a user logged on
  7.  What happens in each wave type
  7a. Build check - is the latest update installed?
  7b. App check after the reboot
  8.  Safety features
  9.  Output: reports, logs, debug bundle
  10. Exit codes
  11. The summary report columns
  12. When something goes wrong - manual recovery
  13. Known limitations
  14. Change history


------------------------------------------------------------------------------
1. WHAT THE SCRIPT DOES
------------------------------------------------------------------------------
Reads a list of servers grouped into waves from a CSV file and reboots them
wave by wave. A wave only starts after every server of the previous wave has
REALLY rebooted (its boot time changed - answering on the network is not
enough).

  Stage 1  Pre-check     Every server: reachability, Windows build, boot
                         time, pending-reboot flags, SCCM state. SQL nodes:
                         AG health and cluster state. Status and SCCM are
                         read for 10 servers at once (Stage 3 too).
  Stage 2  Waves         Waves run in order of their name. Inside a wave:
                           normal wave   -> all servers together
                           F5_Drain wave -> one at a time, out of the F5 pool
                           SQL_AG wave   -> one at a time, AG failover and
                                            cluster pause around the reboot
  Stage 3  Post-check    Waits up to 10 min for servers rebooted in this
                         run that do not answer yet, then every server is
                         checked again, including the BUILD
                         CHECK: is the OS build the latest one (section 7a)?
                         CSV report written. Always runs, even if stage 2
                         was aborted.
  Stage 4  Summary       Totals and RESULT: SUCCESS or ATTENTION REQUIRED.
  Final                  Alias map, leak check, debug bundle zip.
                         Always runs, also after an error or Ctrl+C.

By default only servers that have a pending reboot are rebooted. -RebootAll
reboots every server in the CSV.

A pending reboot means Windows Update is waiting for it: CBS RebootPending,
WU RebootRequired, or (registry not readable) a WinSxS pending.xml /
reboot.xml marker. PendingFileRenameOperations alone does NOT count:
antivirus, agents and installers set it too. It is still listed in the log
and the PendingReasons column, and such a server is "Skipped (no reboot
required)" with the log line "no Windows Update reboot pending
(PendingFileRenameOperations(N entries) alone does not count)".


------------------------------------------------------------------------------
2. FILES
------------------------------------------------------------------------------
  Staged-Reboot.ps1          The script. Keep it pure ASCII when editing
                             (Windows PowerShell 5.1 reads files without a
                             BOM as ANSI).
  msite_waves.example.csv    Example CSV. Copy to C:\Scripts\gab_scripts\Staged-Reboot\msite_waves.csv
                             and replace the names.
  expected_builds.example.csv
                             Example expected-builds file (section 7a).
                             The .99999 values are PLACEHOLDERS: replace
                             them every month. Left unchanged, every server
                             is reported BEHIND.
  Update-ExpectedBuilds.ps1  Writes expected_builds.csv from SCCM (7a),
                             with the update files for -InstallOnly (6b).
  Get-SccmClientStatus.ps1   Read-only check of the SCCM client on the
                             computers of a waves CSV whose updates fail
                             (section 6h). Changes nothing.
  Install-StagedRebootTask.ps1
                             Sets up a gMSA and a scheduled task that runs
                             the script as that account (section 6a).
  New-CredentialFile.ps1     Saves a credential file (vCenter or SQL) for
                             you or, with -RunAs, for a gMSA (section 6e).
  Staged-Reboot.settings.example.psd1
                             Example of the LOCAL settings file (domain,
                             mail for -Debug). Copy it to
                             Staged-Reboot.settings.psd1 - not in git.
  tests\                     Tests (no server needed):
                               powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Invoke-Tests.ps1
                             Run them after every change; exit code 0 =
                             all passed. Quick check (about a minute):
                             add -Only Short (unit tests plus the dry run,
                             run mail/log and power cycle sections). Unit.Tests.ps1 tests single
                             functions, Run.Tests.ps1 runs the whole script
                             against fake servers (Stubs.ps1),
                             LocalUpdate.Tests.ps1 tests
                             Invoke-LocalUpdate.ps1 (fake DP on 127.0.0.1).
  test-plan.txt              What to test on the real servers, in order,
                             with example commands.
  todo.txt                   Open tasks found by the test runs.
  Invoke-TestPlan.ps1        Runs every test of test-plan.txt that changes
                             nothing, writes one sanitized result file.
  Invoke-LocalUpdate.ps1     For servers NOT in the domain: runs on the
                             server itself (scheduled task), installs the
                             update from the SCCM distribution point over
                             HTTP and reboots. Section 6c.
  ..\Update-FromGitHub.ps1   In the folder above: downloads all of
                             gab_scripts from GitHub; keeps your CSVs,
                             settings and *.cred, old copies to
                             _backup\<time>\ (-WhatIf first). Behind a
                             proxy: -Proxy http://<proxy>:<port>
                             (-ProxyCredential DOMAIN\user if it wants
                             another account than yours).
  readme.txt                 This file.

Full built-in help:
  Get-Help C:\Scripts\gab_scripts\Staged-Reboot\Staged-Reboot.ps1 -Full


------------------------------------------------------------------------------
3. REQUIREMENTS
------------------------------------------------------------------------------
The host that runs the script ("admin host")
  * Windows PowerShell 5.1.
  * Run as an account that is local administrator on all target servers
    (normally a domain admin / server admin group). Run PowerShell elevated.
  * The admin host must NOT be in the CSV (a live run refuses to start).
  * For SQL_AG waves only: the FailoverClusters PowerShell module
      Server:  Install-WindowsFeature RSAT-Clustering-PowerShell
      Win 10/11: Settings > Optional features > RSAT: Failover Clustering Tools
    A live run with SQL_AG waves refuses to start without it.

Network from the admin host to every target
  * TCP 445 (SMB): admin shares C$ and IPC$, Kerberos single sign-on.
  * Remote Registry service running on the targets, OR PowerShell
    remoting (WinRM, TCP 5985) enabled - for the OS build and the
    pending-reboot flags. The remote registry is tried first; when it is
    disabled the same values are read through Invoke-Command (source
    "WinRM" in the debug log). The account must be allowed to remote in
    (local Administrators, or Remote Management Users).
    Targets in a domain reached over an EXTERNAL trust: Kerberos does not
    work there, and WinRM falls back to NTLM only for names in this host's
    WinRM TrustedHosts list. At start the script adds "*<DomainSuffix>"
    to that list once (persistent, on the admin host only - also in a dry
    run; nothing changes on any target). Kerberos is still tried first.
    Trade-off: with the NTLM fallback the target is not mutually
    authenticated. Needs the WinRM service running on the admin host. If
    Group Policy sets the list, it cannot be changed (INFO line) and the
    next fallback below is used. To see or undo it:
      Get-Item WSMan:\localhost\Client\TrustedHosts
      Set-Item WSMan:\localhost\Client\TrustedHosts -Value '<previous list>' -Force
    When WinRM fails too, the values are read through WMI over DCOM
    (StdRegProv; source "WMI" in the debug log). Needs RPC: TCP 135 +
    dynamic ports, firewall group "Windows Management Instrumentation
    (WMI)". DCOM falls back to NTLM like SMB does, so it works across an
    external trust without TrustedHosts.
    If all three fail, the pending flag is "Unknown": the server is skipped as
    "Skipped (reboot state unknown)" (counts as ATTENTION REQUIRED) unless
    -RebootAll is used, and the build is taken from the ntoskrnl.exe file
    version instead.
  * Optional: RPC (TCP 135 + dynamic ports, firewall group "Remote Event
    Log Management") for the System event log: exact boot time (event
    6005) and boot/shutdown/update events in the debug log. Without it the
    boot time comes from the pagefile.sys timestamp, which also works for
    reboot verification.
  * SQL_AG waves also: TCP 1433 or the instance port (UDP 1434 for named
    instances) and RPC (TCP 135 + dynamic ports) to every SQL node.
    The script checks the SQL port (3 s) before each SQL connection; when
    it is closed the node is skipped and the SQL account is NOT used.
    SQL connections use TCP only (no named-pipes fallback over SMB).

SQL permissions (SQL_AG waves) - on EVERY replica, no sysadmin needed
    GRANT VIEW SERVER STATE          TO [DOMAIN\account];
    GRANT VIEW ANY DEFINITION        TO [DOMAIN\account];
    GRANT ALTER ANY AVAILABILITY GROUP TO [DOMAIN\account];
      (or per AG: GRANT ALTER ON AVAILABILITY GROUP::[AGName] TO ...)
  Cluster: full control on the cluster (local Administrators on the nodes
  have it by default).

SQL with another domain account (-SqlCredential / -SqlCredentialFile)
  By default the SQL connections use the logged-on user. To use another
  domain account for SQL only (like "runas /netonly"):
    .\Staged-Reboot.ps1 -CsvPath .\mdev_waves.csv -SqlCredential DOMAIN\sqluser
  PowerShell asks for the password. The SQL permissions above are then
  needed for THAT account. Cluster, server checks and reboots still use the
  logged-on user.
  The account needs NO Windows rights (not admin, no logon right on the
  SQL servers or on this host): only the SQL login and the GRANTs above,
  on every replica. Test it on SQL, not with "net use" (test-plan.txt B2):
    .\Invoke-TestPlan.ps1 -CsvPath .\mdev_waves.csv -SqlCredential DOMAIN\sqluser
  Scheduled runs (-Force): save the credential once, logged on as the
  account that runs the task, on the same host:
    Get-Credential DOMAIN\sqluser | Export-Clixml C:\Scripts\gab_scripts\Staged-Reboot\sql.cred
  then run with -SqlCredentialFile C:\Scripts\gab_scripts\Staged-Reboot\sql.cred
  Password security:
  * The file is encrypted with Windows DPAPI: only that Windows user on
    that computer can decrypt it. A copy on another PC is useless.
  * There is no parameter for a plain-text password. The password stays a
    SecureString and is never written to the console, logs, reports or
    the debug bundle (the account name shows as SQLACCOUNT there).
  * The password is checked at the start when this host's domain can do
    it: with a wrong password (account in this host's domain), a locked,
    disabled or expired account, or a credential file that cannot be
    read, all SQL_AG servers are skipped (not rebooted) and no SQL query
    is sent; the other waves run.
  * After one rejected SQL logon the account is not tried again in that
    run, so a wrong password cannot lock the account out in AD.
  Note: this changes WHO logs on to SQL. It does not help when the SQL
  port is blocked (a TCP timeout is a network/firewall problem).

F5 waves
  * The list of site folders under C:\inetpub whose IsAlive.aspx the F5
    monitors ask for (-F5FoldersFile, section 6f). The F5 monitor must
    mark a site down when its IsAlive.aspx is missing.
  * For the warm-up checks: WinRM (TCP 5985) from the admin host to each
    F5 server - they run ON the server.


------------------------------------------------------------------------------
4. THE CSV FILE
------------------------------------------------------------------------------
Example (msite_waves.example.csv):

  servername,wave,sqlinstance
  app-01,Wave1_App,
  app-02,Wave1_App,
  app-03,Wave1_App,
  web-01,Wave2_F5_Drain,
  web-02,Wave2_F5_Drain,
  sql-01,Wave3_SQL_AG,
  sql-02,Wave3_SQL_AG,sql-02\PROD
  file-01,Wave4_Infra,
  10.20.30.40,Wave4_Infra,

Columns
  servername   REQUIRED. Short name (app-01): the domain suffix is added
               (app-01.corp.example). A full name (FQDN) or an IP
               address is used as written. SQL_AG servers must be names,
               not IPs.
  wave         REQUIRED. The group the server belongs to. The name also
               decides the wave type (see below).
  sqlinstance  OPTIONAL column. Only for servers in a SQL_AG wave whose SQL
               instance is a named instance, e.g. sql-02\PROD. Leave empty
               for the default instance.
  services     OPTIONAL column. App check after the reboot (section 7b):
               Windows services that must be Running, names separated by
               |, e.g. W3SVC|MyAppSvc. "none" = no service check. Empty:
               W3SVC (IIS, only if installed) for F5_Drain waves, nothing
               for the others.
  checkurl     OPTIONAL column. App check after the reboot: a URL that
               must answer, e.g. http://web-01/health. Asked from the
               admin host as the running account; 2xx, 3xx, 401 and 403
               count as up.

Wave type, by the wave name (upper/lower case does not matter)
  contains F5_Drain   one server at a time, removed from the F5 pool first
  contains SQL_AG     one server at a time, SQL AG + cluster maintenance
  anything else       all servers of the wave reboot together

Rules
  * Waves run in order of their NAME, not their order in the file. Start
    every wave name with a number: Wave1_..., Wave2_... (Wave2 runs before
    Wave10). A name without a number, e.g. "SQL_AG", sorts alphabetically
    and would run before "Wave1".
  * In F5_Drain and SQL_AG waves the servers are handled in the order of
    the rows. Put the node you want rebooted first at the top.
  * Put all nodes of one SQL cluster in the same SQL_AG wave, so they are
    never down at the same time. The wave NAME must contain SQL_AG: a node
    in a wave named e.g. "Wave2B_SQL" is a normal server for the script.
    The script checks this: a cluster node of a SQL_AG server that is in
    a non-SQL_AG wave is SKIPPED (not rebooted), with a WARN.
  * A server listed twice is used once (first row wins). A row without a
    wave is skipped with a warning. Empty servername rows are ignored.
  * Saving from Excel: "CSV (Comma delimited)". Semicolons do not work.

Always check a new CSV with a dry run first (section 6): the plan printed at
the top shows every wave in run order with its servers.


------------------------------------------------------------------------------
5. PARAMETERS
------------------------------------------------------------------------------
  -CsvPath <path>                REQUIRED. The CSV file.
  -Live                          Really drain, fail over and reboot.
                                 Without it: dry run, nothing is changed.
  -RebootAll                     Reboot every server in the CSV. Without
                                 it: only servers with a pending reboot.
  -Force                         Unattended run (scheduled tasks): with
                                 -Live, do not ask to type REBOOT. Also:
                                 the HTML report is not opened at the end.
  -ExpectedBuildsPath <path>     Optional. CSV with the build every Windows
                                 version must have after this month's
                                 update (section 7a). Default: the file
                                 expected_builds.csv in the script's own
                                 folder, when it exists. With no file at
                                 all, servers are compared with each other.
  -InstallOnly                   Install this month's update (files from
                                 SCCM) on servers SCCM does not patch.
                                 NO reboots. See section 6b. With -Live:
                                 type INSTALL, or -Force.
  -PowerCycle <servers>          VMware: power-cycle these servers (comma
                                 list) instead of restarting Windows. See
                                 section 6e. Needs -VCenter.
  -PowerCycleAll                 The same for every server in the CSV.
  -PowerCycleThenRestart         Then one more Windows restart of each
                                 power-cycled server (Secure Boot Platform
                                 Key, KB 423893). See section 6e.
  -VCenter <servers>             vCenter server(s) of those VMs.
  -VCenterCredentialFile <path>  The vCenter account from a credential file
                                 (New-CredentialFile.ps1), when vCenter does
                                 not take the Windows sign-in. Section 6e.
  -PowerOffTimeoutMinutes <n>    Max wait for PoweredOff after the guest
                                 shutdown. Default 30 (5-120).
  -LogLevel Info|Debug|Trace     Detail in the debug bundle. Default Trace.
                                   Info  - same lines as the console
                                   Debug - + timings, server/SQL/cluster
                                           diagnostics, event log extracts,
                                           full error details
                                   Trace - + every poll, every SQL query
                                           and result row
  -DomainSuffix <suffix>         AD DNS domain, added to short names and
                                 masked as <domain> in the debug bundle.
                                 Default: DomainSuffix from the LOCAL file
                                 Staged-Reboot.settings.psd1 next to the
                                 script (not in git - this repository is
                                 public). Create it once per admin host:
                                   @{ DomainSuffix = '.corp.example' }
                                 (copy Staged-Reboot.settings.example.psd1).
                                 Without either: names are used as written
                                 and the domain is not masked (WARN).
  -OutputDir <folder>            Where run folders and zips go. Default:
                                 the logs folder next to the script
                                 (C:\Scripts\gab_scripts\Staged-Reboot\logs)
  -F5FoldersFile <file>          The IsAlive folders (section 6f), one per
                                 line, e.g. CRM\CRM. Required when the CSV
                                 has an F5_Drain wave.
  -F5AliveFile <name>            Default IsAlive.aspx
  -F5DrainedFile <name>          Default IsAliveFalse.aspx
  -F5WarmUrlsFile <file>         Warm-up URLs, one per line (section 6f).
  -F5HealthPorts <list>          Ports for http://localhost:<port>/health-check
  -F5WakeUpExe <path>            Exe run once on the server after the reboot.
  -F5WakeUpArgs <text>           Its arguments.
  -F5IgnoreFolders <list>        Folder name patterns (* ?) of backup copies:
                                 an IsAlive.aspx in an unlisted folder whose
                                 name matches, at any level, is left alone
                                 and does not skip the server. Default
                                 '*Copy*','*Backup*'; '' = none (section 6f).
  -RebootTimeoutMinutes <n>      Max wait for a wave (or one serial node)
                                 to come back rebooted. Default 30 (5-240).
  -PhysicalRebootTimeoutMinutes <n>
                                 The same for physical servers and servers
                                 whose hardware is not known (section 6g).
                                 Default 40 (5-240), never shorter than
                                 -RebootTimeoutMinutes.
  -F5DrainSeconds <n>            Wait after renaming IsAlive.aspx before the
                                 reboot. Default 450 (0-3600).
  -F5MonitorSettleSeconds <n>    Wait after renaming it back before the
                                 next node. Default 60 (0-600).
  -SqlSyncTimeoutMinutes <n>     Max wait for all AGs to be HEALTHY after a
                                 SQL node returns. Default 30 (5-480).
  -ClusterDrainTimeoutMinutes <n> Max wait for a paused SQL cluster node to
                                 drain its roles. Default 10 (1-120).
  -SqlCredential <DOMAIN\user>   Domain account for the SQL connections only
                                 (asks for the password). See section 3.
  -SqlCredentialFile <path>      The same from an Export-Clixml file
                                 (scheduled runs). See section 3.
  -Debug                         At the end, mail the debug bundle files
                                 (run.log, events.jsonl, summary_report.csv
                                 and .html, sanitizer_check.txt) as separate
                                 attachments, no zip - only when the leak
                                 check is CLEAN. Mail settings in the LOCAL
                                 file Staged-Reboot.settings.psd1 (the
                                 subject ends with the command line that
                                 was run, sanitized like the files):
                                   MailSmtpServer = 'relay.corp.example'
                                   MailFrom       = 'staged-reboot@corp.example'
                                   MailTo         = 'you@example.com'
                                   MailPort       = 25       (optional)
                                   MailUseSsl     = $false   (optional)
                                 Missing settings or a failed send: a line
                                 on the console, the run is not affected.
                                 The same result, with the SMTP server, the
                                 addresses and the full SMTP error, is in
                                 LOCAL_ONLY_real_names\debug_mail_result.txt
                                 (also for scheduled runs). "mailed" means
                                 the SMTP server took it; if it never
                                 arrives, the relay or a gateway after it
                                 dropped it (outside addresses, attachment
                                 types, SPF/DMARC of the From domain).
                                 Over 20 MB in all: the biggest files stay
                                 out (named in the mail).

Fixed inside the script
  60 s wait after the reboot command before the first check, a check every
  15 s, 5 min allowed clock difference between hosts, reboot command
  "shutdown /r /f /t 5" with reason code p:2:17 (Planned, OS hot fix).


------------------------------------------------------------------------------
6. HOW TO RUN IT
------------------------------------------------------------------------------
Open PowerShell as administrator on the admin host.

0) The day before a live run: the dry run below IS the pre-flight check.
   It tests from this host, on every server, TCP 445 (SMB), 135 (RPC/WMI),
   5985 (WinRM) and the SQL port of SQL_AG nodes, the F5 IsAlive folders and
   the app check, and shows one [Access] line per server. Anything that
   would stop the script on a server (SMB or SQL port closed, status not
   readable, F5 not drainable, app check already failing) is listed
   as "!! Pre-flight ..." and the dry run ends with exit code 3. WinRM or
   RPC closed alone is shown but is no blocker (the script has fallbacks).
   Give the blocked ports to the firewall team in time.

1) Dry run - ALWAYS FIRST. Changes nothing. Shows the plan, checks every
   server, reads SQL/cluster state and logs which AG would fail over where.

     C:\Scripts\gab_scripts\Staged-Reboot\Staged-Reboot.ps1 -CsvPath C:\Scripts\gab_scripts\Staged-Reboot\msite_waves.csv

   To see the plan as if every server needed a reboot, add -RebootAll.

2) Live run, only servers with a pending reboot. Asks you to type REBOOT:

     C:\Scripts\gab_scripts\Staged-Reboot\Staged-Reboot.ps1 -CsvPath C:\Scripts\gab_scripts\Staged-Reboot\msite_waves.csv -Live

3) Live run, every server in the CSV:

     C:\Scripts\gab_scripts\Staged-Reboot\Staged-Reboot.ps1 -CsvPath C:\Scripts\gab_scripts\Staged-Reboot\msite_waves.csv -Live -RebootAll

4) Live run with this month's expected builds (recommended every month).
   The -ExpectedBuildsPath below is optional when the file is
   C:\Scripts\gab_scripts\Staged-Reboot\expected_builds.csv - it is picked up by itself:

     C:\Scripts\gab_scripts\Staged-Reboot\Staged-Reboot.ps1 -CsvPath C:\Scripts\gab_scripts\Staged-Reboot\msite_waves.csv -Live -ExpectedBuildsPath C:\Scripts\gab_scripts\Staged-Reboot\expected_builds.csv

5) Unattended (scheduled task). No prompt:

     powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\Scripts\gab_scripts\Staged-Reboot\Staged-Reboot.ps1 -CsvPath C:\Scripts\gab_scripts\Staged-Reboot\msite_waves.csv -Live -Force -ExpectedBuildsPath C:\Scripts\gab_scripts\Staged-Reboot\expected_builds.csv

   Run the task as the admin account, "Run whether user is logged on or
   not", "Run with highest privileges". Without -Force an unattended live
   run stops immediately (exit code 1). Better: a gMSA, section 6a.

The console shows real server names while it runs. Do not close the window
during a live run: a node that is drained or paused at that moment stays
that way (see section 12).


------------------------------------------------------------------------------
6a. RUNNING AS A gMSA (SCHEDULED TASK, NO STORED PASSWORD)
------------------------------------------------------------------------------
A group managed service account (gMSA) is an AD account whose password
Windows creates and changes by itself; only the hosts you name can use it.
Nobody knows or stores the password. A gMSA cannot log on interactively,
so the script runs as a scheduled task under it, started by hand.

Using InfraPortal's Windows Update app? Then do NOT use
Install-StagedRebootTask.ps1 on the portal host: the portal's own
Install-WinUpdateWorker.ps1 sets up the gMSA task there (section 6d).
The rights the gMSA needs on the servers (below) are the same.

Once per domain (a domain admin), if the domain has no KDS root key yet:
     Add-KdsRootKey -EffectiveImmediately
  then wait about 10 hours (replication) before creating the gMSA.

On the admin host (elevated PowerShell, RSAT-AD-PowerShell installed):
     C:\Scripts\gab_scripts\Staged-Reboot\Install-StagedRebootTask.ps1 -GmsaName gmsa-reboot -CreateGmsa -TaskName 'Staged-Reboot mdev LIVE' -CsvPath C:\Scripts\gab_scripts\Staged-Reboot\mdev_waves.csv -ScriptArguments '-Live -Force -Debug' -WhatIf
  Remove -WhatIf to do it. It creates the gMSA (allowed on this host
  only), installs it, gives it "Log on as a batch job" here, folder rights
  (Modify on C:\Scripts\gab_scripts\Staged-Reboot\logs) and registers the task (no
  trigger).
  One task per CSV/mode; for more tasks leave out -CreateGmsa.

Rights the gMSA needs on the SERVERS (set by you or the AD/SQL teams):
  * Local Administrators on every server in the CSV (admin shares,
    shutdown, registry/WinRM/WMI, SCCM client, cluster). Best: add
    DOMAIN\gmsa-reboot$ to the AD group that already gives that.
  * SQL_AG waves, on EVERY replica:
        CREATE LOGIN [DOMAIN\gmsa-reboot$] FROM WINDOWS;
        GRANT VIEW SERVER STATE TO [DOMAIN\gmsa-reboot$];
        GRANT VIEW ANY DEFINITION TO [DOMAIN\gmsa-reboot$];
        GRANT ALTER ANY AVAILABILITY GROUP TO [DOMAIN\gmsa-reboot$];
    With a gMSA, -SqlCredential / -SqlCredentialFile are not needed.
  * -Debug: the mail relay must accept mail from the admin host.

Start and follow a run:
     Start-ScheduledTask -TaskName 'Staged-Reboot mdev LIVE'
     Get-ChildItem C:\Scripts\gab_scripts\Staged-Reboot\logs\task_*.log | Sort-Object LastWriteTime | Select-Object -Last 1 | Get-Content -Wait
     (Get-ScheduledTaskInfo -TaskName 'Staged-Reboot mdev LIVE').LastTaskResult
  The task_*.log transcript has the console output (real names, stays on
  the admin host). LastTaskResult is the exit code (section 10). The task
  runs one instance at a time and stops after 12 hours.


------------------------------------------------------------------------------
6b. INSTALLING THE UPDATE WHERE SCCM DOES NOT (-InstallOnly)
------------------------------------------------------------------------------
For servers that SCCM does not patch: no SCCM client, the SCCM install
of the month's update failed (SCCM state Error), or the server is behind
while SCCM lists no missing update for it - SCCM only lists updates that
are deployed to the server, so the update is not deployed to its
collection and SCCM will never install it. The update files come from
SCCM itself; nothing is downloaded from the internet.

How it works
  1. Update-ExpectedBuilds.ps1 (1.7.0 or newer) writes, next to each
     build, the month's update files (.msu / .cab) as they are in the
     source folder of the SCCM deployment package that holds the update
     (column "files" in expected_builds.csv). Check them first:

       C:\Scripts\gab_scripts\Staged-Reboot\Update-ExpectedBuilds.ps1 -SiteServer <sccm server> -NoWrite

     Each version shows "N file(s) for -InstallOnly", or in yellow why
     no files were found (update in no deployment package, no access to
     the package source share, ...). -Verbose shows the full paths.
  2. Staged-Reboot.ps1 -InstallOnly reads that file and, per server,
     installs only when ALL of these are true:
       * the server answers and its build is readable
       * its build is BEHIND the expected build of its Windows version
       * no update is already waiting for a reboot
       * SCCM state NoClient (no SCCM client) or Error (SCCM install
         failed), or SCCM lists NO update at all ("SCCM: no missing
         updates") although the build is behind. A server for which SCCM
         lists any update (available, waiting for its maintenance window,
         pending reboot) is left to SCCM.
       * the update files are readable from the admin host
  3. For those servers, all at once: the files are copied to
     C:\Windows\StagedReboot-Install\<KB> on the server (needs 3x
     their size + 2 GB free on C:), and DISM /Add-Package /NoRestart is
     started there (WMI over DCOM, else WinRM). wusa.exe is not used: it
     refuses to run in a remote session.
  4. The script waits up to 90 min for DISM on all of them, then reports
     the result per server and deletes the copied files. dism.txt (DISM
     output) and dism_full.log stay in that folder for later checks.

  -InstallOnly NEVER reboots. Run the normal reboot run afterwards: the
  servers then have a pending reboot and are rebooted in their wave.

Run it
  Dry run first (shows which servers would get the install and why the
  others would not):

     C:\Scripts\gab_scripts\Staged-Reboot\Staged-Reboot.ps1 -CsvPath C:\Scripts\gab_scripts\Staged-Reboot\msite_waves.csv -InstallOnly

  Live (asks you to type INSTALL; -Force for a scheduled task):

     C:\Scripts\gab_scripts\Staged-Reboot\Staged-Reboot.ps1 -CsvPath C:\Scripts\gab_scripts\Staged-Reboot\msite_waves.csv -InstallOnly -Live

  SQL_AG and F5 waves are not special here: installing does not touch
  SQL, the cluster or the F5 (only the reboot does). The run lock is
  used as in a reboot run.

Results (report column Action)
  Installed                        DISM exit 0
  Installed (reboot pending)       DISM exit 3010 - reboot it in the
                                   normal run
  Install not applicable (0x800F081E ...)
                                   the update does not fit this server,
                                   or a newer one is installed
  Install FAILED (0x800F0823 ...)  needs a newer servicing stack update
                                   first (install that, then run again)
  Install FAILED (DISM exit 0x...) other DISM error; see dism.txt
  Install FAILED (not started)     copy, free space or process start
                                   failed (reason in the Error column)
  Install still running after 90 min
                                   DISM may still finish; check dism.txt
                                   before rebooting that server
  Install skipped (...) / Install not needed (...)
                                   the reason it was left alone
  FAILED, not applicable and still running make the run end with
  ATTENTION REQUIRED (exit code 3).

Needs (on top of section 3): read access from the admin host to the SCCM
package source share; on the servers, admin rights (C$) and WMI (DCOM,
TCP 135 + dynamic ports) or WinRM (TCP 5985) to start DISM.

------------------------------------------------------------------------------
6c. SERVERS NOT IN THE DOMAIN (Invoke-LocalUpdate.ps1)
------------------------------------------------------------------------------
The admin host cannot manage servers outside the domain (no admin rights,
no Remote Registry, no WinRM). Invoke-LocalUpdate.ps1 runs ON such a
server, from a scheduled task as SYSTEM, and does what Staged-Reboot.ps1
does for one server:
  * reads the build, the pending reboot and the SCCM client state (if any)
  * compares the build with expected_builds.csv (the same file, written by
    Update-ExpectedBuilds.ps1 on the admin host)
  * decides like -InstallOnly (the same function): install only when the
    build is BEHIND, no update waits for a reboot and SCCM does not patch
    it (no client, SCCM error, or SCCM lists no missing update)
  * gets the update files from the SCCM distribution point over HTTP
    (http://<dp>/SMS_DP_SMSPKG$/<content id>/...) or from a folder (see
    "Update files from a folder"), installs with DISM, deletes the
    downloaded/copied files
  * reboots when the install worked or a reboot is pending - not while
    SCCM is installing, never twice within 12 h (a reboot that does not
    clear the pending flag is reported, not repeated), users get a 60 s
    warning (-ShutdownGraceSeconds)
  * 10 min after the next start, a second task reports the result of the
    reboot: build before -> after, reboot still pending or not
No waves, no SQL failover, no F5 drain: one server alone. Do not use it on
SQL AG nodes or F5 pool members.

Needs on each server
  * Windows PowerShell 5.1, admin rights for the setup
  * HTTP to the distribution point; the DP must allow anonymous client
    connections (DP properties, "Allow clients to connect anonymously"):
    a server outside the domain cannot log on to it. A DP that wants a
    login gives "... allow anonymous client connections on it".
  * the expected builds file, readable from the server: an http URL, a
    share it can read, or a local copy. The servers reach only the SCCM
    HTTP server, so the simplest place is a folder on that server's web
    site, e.g. (ask the SCCM owner first - it adds a file there):
      New-Item -ItemType Directory \\<sccm server>\C$\inetpub\wwwroot\staged-reboot -Force
      Copy-Item C:\Scripts\gab_scripts\Staged-Reboot\expected_builds.csv \\<sccm server>\C$\inetpub\wwwroot\staged-reboot\
    URL: http://<sccm server>/staged-reboot/expected_builds.csv. Copy it
    again after each Update-ExpectedBuilds.ps1 run (monthly).

Update files from a folder (no distribution point needed)
  Give a folder instead of the DP: -DistributionPoint C:\Updates (alias
  -UpdateFolder), a share (\\fileserver\updates), or the path of the .cab
  itself (= its folder). The file name must be the one in the "files"
  column of expected_builds.csv (e.g. Windows10.0-KB5131085-x64.cab); it
  may also sit in a <content id> subfolder. A local folder is used as it
  is (your file stays); a share is copied first. For the scheduled task
  (SYSTEM) a share must be readable by the computer account - on a
  server outside the domain a local folder is simpler:
       C:\Scripts\stage-reboot-local\Invoke-LocalUpdate.ps1 -BuildsPath C:\Scripts\stage-reboot-local\expected_builds.csv -UpdateFolder C:\Updates

Set up (on each server, elevated PowerShell 5.1)
  1. Copy Invoke-LocalUpdate.ps1 to C:\Scripts\stage-reboot-local\.
  2. Dry run (changes nothing; checks every download with HTTP HEAD):
       C:\Scripts\stage-reboot-local\Invoke-LocalUpdate.ps1 -BuildsPath http://<sccm server>/staged-reboot/expected_builds.csv -DistributionPoint http://<sccm server>
  3. Register the tasks (weekly run + check after boot), as SYSTEM:
       C:\Scripts\stage-reboot-local\Invoke-LocalUpdate.ps1 -RegisterTask -BuildsPath http://<sccm server>/staged-reboot/expected_builds.csv -DistributionPoint http://<sccm server> -TaskDay Sunday -TaskTime 03:00
     Optional: -NoReboot (install only), -MailSmtpServer/-MailTo/-MailFrom
     (if the server reaches a mail relay). A run missed because the server
     was off is not made up later. Different servers can use different
     days and times: that is the "wave" for these servers.
     Remove: -UnregisterTask.

Results (on the server)
  C:\ProgramData\StagedReboot-Local is locked to SYSTEM and Administrators
        on the first elevated run (any user may create folders under
        ProgramData). A run refuses to start if it finds a link (junction)
        in it: delete the folder, then run again.
  C:\ProgramData\StagedReboot-Local\logs\<time>_<mode>.log
        - no server names or IP addresses: the server is HOST-xxxxxx (the
          same alias every run), the DP is DP
  C:\ProgramData\StagedReboot-Local\history.csv - one line per run
  Application event log, source StagedReboot-Local:
        1000 OK, 2000 attention, 3000 failed
  C:\ProgramData\StagedReboot-Local\LOCAL_ONLY_real_names.txt - the real
        names behind the aliases (do not send it)
  Exit code 0 = OK (or rebooting), 3 = attention, 1 = failed.


------------------------------------------------------------------------------
6d. RUNNING IT FROM INFRAPORTAL (WEB UI)
------------------------------------------------------------------------------
InfraPortal has a Windows Update app (/winupdate) that runs these scripts:
the scripts are the engine, the portal is the UI. The portal keeps an
unchanged copy of this repository in winupdate\engine\. Change a script
HERE first, then copy it there; never edit the portal's copy.

How it works
  * The web page only reads and writes files (wave plans, settings, a
    queue of runs). It never connects to a server.
  * A worker (Invoke-WinUpdateWorker.ps1) runs every minute as a scheduled
    task under a gMSA and starts the queued runs one at a time. Install it
    once with the portal's winupdate\Install-WinUpdateWorker.ps1.
  * Each run has its own folder: the CSV written from the plan, the
    console log, and this script's normal output (report, debug bundle).

What the UI covers
  Staged-Reboot.ps1          Dry run and live run (-Live -Force, after
                             typing REBOOT / INSTALL), reboot or
                             -InstallOnly, -RebootAll, the wave plan
                             (-CsvPath), -DomainSuffix, the F5 folder /
                             warm-up lists (section 6f),
                             the four timeouts, -ExpectedBuildsPath and
                             -SqlCredentialFile (one per environment).
  Update-ExpectedBuilds.ps1  "Preview from SCCM" (-NoWrite) and "Update
                             from SCCM" (-SiteServer from the settings).

Not in the UI (run these by hand)
  Invoke-LocalUpdate.ps1     Runs on each server outside the domain
                             (section 6c), not from the portal.
  Invoke-TestPlan.ps1        The automatic checks of test-plan.txt.
  Update-ExpectedBuilds.ps1  -SiteCode, -SampleSize, -MaxCandidates and
                             -IncludeNotDeployed (the UI uses the defaults).
  Staged-Reboot.ps1          -LogLevel (the UI uses the default, Trace).

Never on the portal host
  * Install-StagedRebootTask.ps1: it would register a second task next to
    the portal's worker, and both could reboot the same servers.
  * Update-FromGitHub.ps1: it would overwrite the engine outside the
    portal's deploy. The portal's deploy ships the engine files.
  * The portal host in a wave plan (same rule as the admin host,
    section 3).


------------------------------------------------------------------------------
6e. POWER CYCLE INSTEAD OF REBOOT (VMWARE)
------------------------------------------------------------------------------
Some VMware changes only take effect when the VM is powered off and on
again; a restart from inside Windows keeps the VM process on the host
running and does not apply them:
  * a VM hardware compatibility upgrade (newer virtual hardware version)
  * the Secure Boot certificate update (Broadcom KB 423893)
  * an EVC change (new CPU feature level of the cluster)
Prepare the change in vCenter first (schedule the upgrade, set EVC, ...).
The script only power-cycles; it never changes the VM itself.

How
  .\Staged-Reboot.ps1 -CsvPath <csv> -PowerCycle web-01,sql-01 -VCenter vc01.corp.example
  .\Staged-Reboot.ps1 -CsvPath <csv> -PowerCycleAll -VCenter vc01.corp.example -Live
  The picked servers get, in their wave and with everything else of the
  wave (SCCM check, run lock, SQL failover, F5 drain, verification, app
  check, fail back):
    1. guest shutdown through VMware Tools
    2. wait until vCenter reports PoweredOff (up to
       -PowerOffTimeoutMinutes, default 30 - Windows may install the
       update during the shutdown)
    3. power on, then the normal reboot verification
  A picked server is power-cycled even without a pending reboot.
  One-at-a-time waves (SQL_AG, F5_Drain): node by node, as for a reboot.
  Other waves: the picked servers are shut down together and each is
  powered on as soon as it is off.
  Report: Action "Power-cycled", column RebootMethod = PowerCycle, and the
  times PowerOffAt (vCenter showed PoweredOff), PowerOnAt (power-on
  issued), BootAfterPowerOn - to match against vCenter's events.

Power cycle, then one more restart (-PowerCycleThenRestart, 2.25.0)
  For the Secure Boot Platform Key of Broadcom KB 423893 ("Virtual Machine
  UEFI Secure Boot Platform Key is out of date" in vCenter, Windows VMs
  with Secure Boot + vTPM, ESXi 8.0 U3m): the power-on on a U3m host loads
  the new VM firmware (Device Manager > Firmware shows "Platform Key
  Firmware"), and the VMware Tools driver applies the new key during the
  NEXT Windows restart. So:
    .\Staged-Reboot.ps1 -CsvPath <csv> -PowerCycle web-01 -PowerCycleThenRestart -VCenter vc01.corp.example
  After step 3 above, for each power-cycled server:
    4. shutdown /r (the same restart as a normal reboot)
    5. the boot after it verified like every reboot; it must be newer than
       the boot after the power-on
  Only then the SQL resume, the app check, the F5 warm-up and restore.
  Action "Power-cycled + restarted"; columns RestartIssuedAt and
  BootAfterRestart. Servers not picked for the power cycle are not
  restarted twice.
  The restart cannot be issued (shutdown.exe fails): Action "Error", the
  error says so - restart that server once by hand. It is not rolled back:
  it is power-cycled and booted. In a one-at-a-time wave no further node
  is touched (the node itself still gets its app check and F5 restore).
  A VM whose Platform Key Firmware device shows a yellow warning (code 10)
  needs only the restart - give it a normal reboot run, no power cycle.
  Check afterwards: SecureBoot-PK-Report (PKBytes 1575, PKDevice OK).

BitLocker (2.25.0)
  Each server picked for a power cycle gets its BitLocker status read in
  the pre-check (WinRM, else WMI over DCOM; Win32_EncryptableVolume):
  column BitLocker = Off | Off (not installed) | On (C:, ...) |
  Unknown: <reason>, also in the Access column. On or Unknown: a WARN in
  the log, never a skip - KB 423893's power-on update is designed not to
  ask for the recovery key (its BitLocker warning is for the manual
  vUEFI/VMX methods, which this script does not use). Have the recovery
  key at hand anyway. Also read in a dry run.

When it cannot be done
  * Never a hard power-off, not even after the timeout.
  * At the start: the VM is looked up by VM name = short server name, else
    by the guest host name. Not found, more than one, not PoweredOn, or
    VMware Tools not running -> "Skipped (power cycle: <reason>)",
    ATTENTION. The server is NOT rebooted the normal way (that would not
    apply the VMware change).
  * vCenter not reachable (or PowerCLI missing): a LIVE run refuses to
    start; a dry run shows it per server.
  * No PoweredOff in time: error "NOT powered off hard - check it in
    vCenter: it may end up powered off". Power-on fails: error "VM is
    powered OFF". Both are handled like a failed reboot (SQL_AG: no
    further node; F5: the node stays out of the pool).

Needs
  * PowerCLI for Windows PowerShell 5.1 on the admin host, for all users
    (the gMSA too): Install-Module VMware.PowerCLI -Scope AllUsers
  * A vCenter account with a role that has Virtual machine > Interaction >
    Power off and Power on (and read access to the VMs). Either:
    - Windows sign-in: vCenter accepts the account that runs the script
      (the gMSA from the portal, the admin by hand) through an AD identity
      source. Nothing to store. When vCenter does not take it, the run
      says "Could not determine user name and/or password" - use:
    - a credential file (2.27.0): a vCenter account (local, e.g.
      svc-reboot@vsphere.local, or an AD account) saved once, on the host
      that runs the script, FOR the account that runs it:
        # by hand, as yourself:
        .\New-CredentialFile.ps1 -Path C:\Scripts\gab_scripts\Staged-Reboot\vcenter.cred -UserName svc-reboot@vsphere.local
        # for a gMSA (scheduled task, or the InfraPortal worker - run it on
        # the portal server, elevated):
        .\New-CredentialFile.ps1 -Path C:\Scripts\gab_scripts\Staged-Reboot\vcenter.cred -RunAs CORP\gmsa-reboot$
      then run with -VCenterCredentialFile C:\Scripts\gab_scripts\Staged-Reboot\vcenter.cred
      (InfraPortal: "vCenter credential file" in the Settings tab, per
      environment or as the default). A gMSA cannot log on to save the
      file itself, so -RunAs hands it to a one-time scheduled task as the
      gMSA (needs "Log on as a batch job" and Modify on the folder) and
      removes the task afterwards. Same DPAPI protection as the SQL file
      (section 3): only that account on that computer can read it; the
      password is never logged, the account shows as VCACCOUNT in the
      debug bundle. A file that cannot be read stops a LIVE run before any
      change; a dry run shows every picked server as skipped.
  * vCenter's certificate trusted by the admin host, or once by an admin:
      Set-PowerCLIConfiguration -InvalidCertificateAction Ignore -Scope AllUsers
From InfraPortal: each environment has its vCenter (Settings tab); the new
run dialog of a reboot run has "Power cycle (VMware): None / All servers /
Selected".


------------------------------------------------------------------------------
6f. F5 DRAIN OVER ISALIVE FOLDERS
------------------------------------------------------------------------------
The F5 monitors ask each site on a web server for its IsAlive.aspx. To take
the server out of the pool the script renames IsAlive.aspx to
IsAliveFalse.aspx in every listed site folder, and back after the reboot -
the same steps as the team's Safe-INSTALLER script, done one node at a time.

Lists (plain text, one item per line; blank lines and lines starting with
# are ignored, duplicates in any case are dropped):
  -F5FoldersFile   site folders under \\<server>\C$\inetpub, the
                   TargetFolders.txt format:  CRM\CRM   wwwroot\ConfigParams
                   Same list for every F5 server. Up to 50 lines from the
                   portal.
  -F5WarmUrlsFile  warm-up URLs, the Urls.txt format. "localhost" is
                   replaced by the server's name:
                     http://localhost:81/CRM/Service.svc
  -F5HealthPorts   9001,9002,... -> http://localhost:<port>/health-check
  -F5WakeUpExe / -F5WakeUpArgs  e.g.
                     C:\Customs\Utils\WakeUpLocalhost\ConsoleApp1.exe
                   run once on the server after the reboot.

Before the drain (pre-check, every run):
  * A folder with BOTH files -> error, the server is not rebooted.
  * No listed folder found at all -> the server is SKIPPED, not rebooted
    ("Skipped (F5: no listed IsAlive.aspx folder found)").
  * An IsAlive.aspx in a folder that is NOT in the list (up to 3 levels
    under inetpub) -> SKIPPED: that site would stay in the pool while the
    server is down. Add the folder to the list (or remove the file).
    Exception (2.28.0): a folder whose name, at any level, matches
    -F5IgnoreFolders (default *Copy* and *Backup*, e.g. "ConfigParams -
    Copy" or "FinanceInfrCopy\FinanceInfr") is a backup copy the F5 monitor
    never checks: its IsAlive.aspx is never renamed, the server is rebooted,
    and a WARN line plus "F5 ignored: <folders>" in the Access column name
    it. A folder in the list is always drained, whatever its name. Check
    once that no real site has Copy or Backup in its folder name; if one
    does and it is behind the F5, put it in the list.
  * Some listed folders missing -> WARN, the others are drained.
  * Folders already IsAliveFalse.aspx (an earlier run) -> WARN; they are
    renamed back after the reboot too.
  * If a rename fails half-way, the folders renamed so far are renamed
    back and the server is not rebooted.

After the reboot (live run):
  1. The app check (section 7b, W3SVC by default).
  2. The warm-up, over WinRM on the server itself: the WakeUp exe once
     (exit code not 0 -> WARN only), then every URL and health port must
     answer 200 (GET, no credentials, redirects followed, 60 s per call,
     no proxy). Failed ones are asked again every AppCheckPollSeconds,
     up to 10 min (AppCheckMinutes). The exe does not run again.
  3. All green -> IsAlive.aspx back in every folder, wait
     F5MonitorSettleSeconds, next node.
     Still red, or WinRM down -> the node stays OUT of the pool, the
     other nodes of the wave are not touched (exit code 3). AppAfter
     says which targets failed (up to 10 named).
Without URLs, ports or exe there is no warm-up: drain and restore only.

Dry run: the pre-check above, plus a WinRM test on every F5 server when
there is a warm-up ("WinRM not reachable" is a pre-flight blocker). Report
column Access: "F5 folders 15/15 in pool".

Putting a node back by hand (after you fixed the app): in every listed
folder of that server
  Rename-Item \\<server>\C$\inetpub\<folder>\IsAliveFalse.aspx -NewName IsAlive.aspx


------------------------------------------------------------------------------
6g. PHYSICAL SERVERS: HARDWARE CHECK AND A LONGER REBOOT WAIT
------------------------------------------------------------------------------
A physical server can take 20 minutes or more to boot (server BIOS, RAID
and NIC option ROMs, memory test), longer than a VM, and an update that
installs during the restart adds to it. When the reboot wait runs out the
run stops (section 8), so the wait for these servers is longer (2.26.0).

In the pre-check the script reads each server's BIOS maker and model:
  HKLM\HARDWARE\DESCRIPTION\System\BIOS (SystemManufacturer,
  SystemProductName) over the remote registry, else Win32_ComputerSystem
  over WMI (DCOM). Nothing new to open on the servers.
  VM        maker or model names a hypervisor: VMware, Hyper-V ("Virtual
            Machine"), QEMU / KVM, Xen, VirtualBox, Nutanix AHV, Amazon
            EC2, Google Compute Engine, OpenStack, Parallels
  Physical  anything else (HPE ProLiant, Dell PowerEdge, ...)
  Unknown   neither could be read
The report column Hardware shows it, e.g. "Physical (HPE ProLiant DL380
Gen10)"; the dry run reads it too and logs which servers get the longer
wait.

Reboot wait: VMs -RebootTimeoutMinutes (30); physical and unknown
-PhysicalRebootTimeoutMinutes (40), never shorter than the first. A wave
batch waits as long as its slowest server may need; in a one-at-a-time
wave (SQL_AG, F5_Drain) each server gets its own limit.

A server picked for a power cycle (section 6e) that is physical is skipped
with "physical server (<model>), not a VM" - only VMs can be power-cycled.


------------------------------------------------------------------------------
6h. WINDOWS 10/11 WORKSTATIONS: NEVER REBOOTED WITH A USER LOGGED ON
------------------------------------------------------------------------------
Workstations go in a CSV like servers (best in their own CSV and run).
SCCM installs the update on them; the script reboots the ones with a
Windows Update reboot pending, in their wave, as for a server (2.30.0).

A workstation is a computer whose OS name has no "Server" (Windows 11
still calls itself "Windows 10 ..."), the same rule as the build check
(section 7a). Servers are never checked: they often keep admin sessions.

A workstation is NEVER rebooted while a user is logged on: the reboot is
shutdown /r /f, which would close the user's programs without saving.
Who is logged on = the owners of explorer.exe (Win32_Process): a user at
the console, a locked screen, remote desktop or a disconnected session.
Read over WinRM (TCP 5985), else WMI over DCOM (TCP 135 + dynamic ports).
An explorer.exe whose owner cannot be read counts as a user.

  Pre-check   reads it once for the report column LoggedOn and the log
              (a WARN line names who is logged on).
  Reboot      reads it again right before the workstation's reboot (a user
              may log on in between):
                a user        Skipped (user logged on) - not a problem,
                              the run ends normally
                not readable  Skipped (logged-on users unknown) - ATTENTION
                              REQUIRED, the reason is in the Error column
                nobody        rebooted as usual
  -RebootAll and a power cycle (section 6e) do not override this.

User names are replaced by aliases (USER-01, ...) in the debug bundle.
For the build check Update-ExpectedBuilds.ps1 (1.11.0 or newer) writes a
client line for each Windows 11 version (23H2, 24H2, 25H2) that has a
deployed x64 cumulative update in SCCM (section 7a). Other client
versions (e.g. Windows 10) need a line by hand; it is kept as it is.

SCCM errors on the workstations (the SccmBefore column, e.g. "KB5143579
Error 0x80010002"): Get-SccmClientStatus.ps1 reads, without changing
anything, the SCCM client of every computer of a waves CSV over WinRM
(client version, management point, services, last update scan, WSUS
server, free space on C:, each update's state and error code, the last
error lines of UpdatesHandler, WUAHandler, UpdatesDeployment,
DataTransferService, CAS and CBS.log) and, from the SCCM site server of
the settings file, client health and one update's status per computer
(1.1.0: per Windows version, with the enforcement state as text, e.g.
"Win11 24H2: Required (missing), Failed to download update (14)"):

  .\Get-SccmClientStatus.ps1 -CsvPath .\workstation_waves.csv -Kb 5143579

With -Kb it also checks that update's content on the site (1.2.0): is it
downloaded, which deployment package holds it, is its folder (named by
the content id, the GUID CAS.log names in "failed to download update
(<content id>)") in the package source with files in it, and its state on
each distribution point ("Installed (0)", "Install failed (3)", ...).
Content that is not on a client's distribution point is the usual cause
of "Failed to download update (14)"; a row with a Note names the problem.

It writes sccm_client_check.csv, sccm_site_check.csv and (with -Kb)
sccm_content_check.csv next to the script (-OutputDir to change) and shows
them in Out-GridView (-NoGridView to skip). The files hold real computer
and server names.


------------------------------------------------------------------------------
7. WHAT HAPPENS IN EACH WAVE TYPE
------------------------------------------------------------------------------
Before every server: a fresh status check. If it does not need a reboot
(and no -RebootAll), it is skipped.

Normal wave (parallel)
  1. Reboot command to every server of the wave.
  2. Wait until every one of them has a new boot time that stays the same
     for 60 s (an update can restart the server once more right after
     the first boot).
  2b. App check for servers that have one (section 7b); a failure is
     ATTENTION, the run goes on.
  3. Next wave. If one server fails to get the reboot command, the others
     continue. If any server is not confirmed within RebootTimeoutMinutes,
     the run stops.

F5_Drain wave (one at a time)
  1. Rename IsAlive.aspx -> IsAliveFalse.aspx in every listed folder
     (section 6f; the F5 takes the node out).
  2. Wait F5DrainSeconds for open connections to finish.
  3. Reboot, wait for a confirmed new boot time.
  3b. App check (section 7b): W3SVC / services / URL up again. If not
     within 10 min: the node stays OUT of the pool and the rest of the
     wave is skipped.
  3c. Warm-up (section 6f): WakeUp exe, URLs, health ports - all 200,
     same 10 min limit and the same result when it fails.
  4. Rename IsAliveFalse.aspx -> IsAlive.aspx (node back in the pool).
  5. Wait F5MonitorSettleSeconds, then the next node.
  Special cases (section 6f): no listed folder or an unlisted IsAlive.aspx
  -> skipped, not rebooted. Both files in a folder -> error, the node is
  not touched. Folders left drained by an earlier run are restored too.
  If the reboot command fails, the folders are renamed back at once. If
  the restore fails or the node does not come back, the run stops.

SQL_AG wave (one at a time)
  1. Health gate: every AG on the node must be HEALTHY (asked from the AG's
     current primary), every OTHER cluster node must be Up and no cluster
     role may be Failed (a Failed role cannot move, so the drain in step 3
     would never finish - an offline quorum witness makes 'Cluster Group'
     Failed). Otherwise the node is not touched and is skipped (see below).
  2. For every AG where this node is PRIMARY: pick a secondary that is
     synchronous-commit, HEALTHY, CONNECTED and has all databases
     failover-ready; run ALTER AVAILABILITY GROUP [AG] FAILOVER on it;
     wait until it reports PRIMARY (max 5 min). No data loss.
  3. Pause the cluster node and drain its roles (Suspend-ClusterNode
     -Drain), checking every 15 s for up to ClusterDrainTimeoutMinutes
     (default 10); about once a minute the log names the roles still on
     the node. A drain that fails or does not finish in time: the node is
     resumed, NOT rebooted, and the roles that held it are named.
  4. Reboot, wait for a confirmed new boot time.
  5. Wait for the cluster service to rejoin (node Paused or Up).
  6. Resume the node WITHOUT failback (roles stay where they are now).
  7. Wait until every AG on the node is HEALTHY again
     (SqlSyncTimeoutMinutes), then the next node.
  A SQL problem does NOT stop the whole run - the other waves continue:
  * Error BEFORE anything was changed on the node (SQL not reachable,
    an AG not HEALTHY, no failover target, another cluster node not Up):
    the node is skipped, "Skipped (SQL error)", NOT rebooted. The next
    node is tried normally.
  * Error AFTER a change (an AG was failed over, the node was paused or
    rebooted, or the AGs did not become HEALTHY after the reboot): no
    further SQL_AG node is touched in this run ("Skipped (SQL_AG
    stopped)"), so a second SQL node is never touched while something is
    degraded. The non-SQL_AG waves still run. A node paused before the
    reboot is resumed automatically.
  Skipped SQL nodes are listed under ATTENTION REQUIRED (exit code 3).
  Also skipped, not stopped: a cluster node in a non-SQL_AG wave, all CSV
  nodes of a cluster with a paused/draining node or a Failed role (SQL
  cluster check, end of Stage 1), and
  all SQL_AG servers when the SQL account cannot be used or (LIVE) the
  FailoverClusters module is missing.
  Still a full stop: a node that does not come back from its reboot
  (timeout).
  Fail back (since 2.20.0, always): at the end of Stage 2, after the last
  wave, every AG the run failed over goes back to the node it was primary
  on before the run - the run leaves the primaries where it found them.
  It uses the same checks and the same SQL failover as step 2 (the AG
  HEALTHY; the original node synchronous-commit, HEALTHY, CONNECTED, all
  databases failover-ready; ALTER AVAILABILITY GROUP ... FAILOVER on it),
  then waits until the AG is HEALTHY. One more short failover per AG.
  An AG that is already primary on its original node again is left alone.
  NOT failed back when the run aborted, SQL_AG work was stopped, or the
  original node had an error: the cluster may be degraded, a person
  decides (section 12). The FailBack column of the original node says
  what happened; NOT failed back / FAILED is listed under ATTENTION
  REQUIRED (exit code 3). A dry run says which AGs it would fail back.


------------------------------------------------------------------------------
7a. BUILD CHECK - IS THE LATEST UPDATE INSTALLED?
------------------------------------------------------------------------------
In the post-check (stage 3) the script reads every server's OS build the
way winver shows it: CurrentBuildNumber.UBR from the registry
(HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion), e.g. 10.0.20348.2762.
The first part (20348) is the Windows version, the last part (UBR) goes up
with every monthly cumulative update. If the registry cannot be read, the
ntoskrnl.exe file version is used instead.

The build is compared with a baseline for that Windows version:

  With an expected builds file (recommended)
    The script uses -ExpectedBuildsPath, or else expected_builds.csv in its
    own folder (C:\Scripts\gab_scripts\Staged-Reboot) when that file exists. The log
    says which file was used. A file older than 35 days gets a WARN line
    (probably last month's - run Update-ExpectedBuilds.ps1).
    You write down, once a month, the build each Windows version must have
    after this month's cumulative update:

      os,build
      Windows Server 2016,14393.xxxx
      Windows Server 2019,17763.xxxx
      Windows Server 2022,20348.xxxx
      Windows Server 2025,26100.xxxx

    Easiest: let Update-ExpectedBuilds.ps1 write it from SCCM (below).
    By hand: the title of the month's cumulative update
    KB article says "(OS Build 20348.xxxx)"; or the build of a server you
    already updated (winver). Servers are matched by the build number
    before the dot. "10.0." in front is allowed. The "os" column is a
    label, with one rule: a label WITHOUT the word "Server" makes the line
    a CLIENT line. Windows 11 24H2 and Server 2025 share build 26100 but
    get different monthly builds, so a client (OS name without "Server";
    Windows 11 still calls itself "Windows 10 ...") is only compared with
    a client line, e.g.:

      Windows 11 24H2,26100.xxxx

    A Windows version that appears in the run but not in the file is
    reported as NO BASELINE (for a client: "build 26100 client").

  Writing the file from SCCM: Update-ExpectedBuilds.ps1
    Run it after the month's cumulative updates are deployed in SCCM and
    installed on at least a few servers of each Windows version:

      C:\Scripts\gab_scripts\Staged-Reboot\Update-ExpectedBuilds.ps1 -SiteServer <sccm server> -NoWrite
      C:\Scripts\gab_scripts\Staged-Reboot\Update-ExpectedBuilds.ps1 -SiteServer <sccm server>

    With SiteServer = '<sccm server>' in Staged-Reboot.settings.psd1,
    -SiteServer can be left out (-SiteServer still wins when given).
    Invoke-TestPlan.ps1 uses it too for test D1.
    Without -OutputPath it writes expected_builds.csv next to itself, the
    file Staged-Reboot.ps1 in the same folder reads (1.11.1; before, it
    wrote a fixed C:\Scripts\gab_scripts\Staged-Reboot\expected_builds.csv, so with the
    scripts in another folder the run never saw the new lines).
    ExpectedBuildsPath = '<file>' in the same settings file moves the file:
    Update-ExpectedBuilds.ps1 writes it there (when -OutputPath is left
    out) and Staged-Reboot.ps1 reads it from there (when
    -ExpectedBuildsPath is left out; a missing file stops the run).

    Per Windows version it takes the newest DEPLOYED cumulative update in
    SCCM (Preview / Dynamic / .NET skipped), asks SCCM which servers report
    it installed, and reads the real build from 3 of them (-SampleSize)
    over the remote registry, or over PowerShell remoting when the remote
    registry is disabled. The build most of them have wins (tie: the
    lower one). SCCM itself has no build numbers, that is why it reads
    servers. Extra columns kb,released are written for people; the
    column files (update files in the SCCM package source) is used only
    by -InstallOnly (section 6b). Windows 11 23H2 / 24H2 / 25H2 (since
    1.11.0) are read the same way, as client lines (os "Windows 11 24H2"):
    x64 cumulative updates only, ARM64 and Hotpatch skipped. Updates are
    matched to a version by their title, so Server 2025 and Windows 11
    24H2 (both build 26100) never take each other's update. A client line
    already in the file is replaced by the one from SCCM for the same
    build, else kept as it is (e.g. Windows 10 added by hand).
    Not confirmed yet (since 1.9.0): right after Patch Tuesday no server
    has the new update, so its build cannot be read. The version's line in
    the current file (last month's build, KB and files) is then KEPT and
    the run ends with "NOT CONFIRMED YET" and exit code 3: until it runs
    again, a server below last month's build shows BEHIND, one that already
    has the new update shows OK. Run it again once a server of that version
    has the update. A version with no line in the current file is left OUT
    (its servers show NO BASELINE).
    The old file is kept as expected_builds.csv.bak. Console only, no log
    file; server names only with -Verbose.
    Exit codes: 0 OK, 1 nothing confirmed (file unchanged), 2 SCCM not
    reachable (file unchanged), 3 written but a version is not confirmed
    (line kept from the old file) or missing.
    The first lines show how many cumulative updates SCCM has and how many
    are deployed; if no title matches, the newest titles are printed.
    When the update title ends with the build, e.g. (26100.33822), that
    build is used directly and no server is read.
    Since 1.10.0 the build is otherwise read from the update file itself:
    the version of Package_for_RollupFix in its update.mum (e.g.
    14393.9784.1.1 = build 14393.9784), with expand.exe (no elevation).
    A combined update (servicing stack + cumulative update, e.g. Server
    2022) holds the cumulative update as an inner .cab named after the KB;
    that is unpacked to the temp folder (a few hundred MB, removed after)
    and read. So the new build is known on Patch Tuesday, before any server
    has the update. Servers are read only when the file gives no build.
    -IncludeNotDeployed: also use updates with no SCCM deployment (newest
    non-expired per version), e.g. when they are installed another way.
    Needs: read access to the SCCM SMS Provider (WMI) and the same remote
    registry access to servers as this script. Server 2012 R2 not covered.

  Without the file
    Each server is compared with the newest build of the same Windows
    version found among the servers of this run. This finds servers that
    were left behind, but it cannot notice a month where ALL servers missed
    the update. The log shows the baseline it used per Windows version.

Results (report column BuildCheck)
  OK                         build is the expected one or newer
  BEHIND                     build is older than expected
  BEHIND - reboot pending    older, but the server was not rebooted and
                             an update is waiting for the reboot (CBS
                             RebootPending, WU RebootRequired or a WinSxS
                             marker; dry run, skipped by an abort): the new
                             build only appears after the reboot. Not
                             counted as a problem.
  BEHIND - update not installed (no Windows Update reboot flag)
                             older, not rebooted, and no update is waiting
                             for a reboot. PendingFileRenameOperations alone
                             does not count - antivirus, agents and
                             installers set it too. A reboot would not bring
                             this server to the expected build: install the
                             update first. Counted as a problem.
  NO BASELINE (...)          Windows version not in the expected builds file
  Unknown (build not readable)
  Unknown (unreachable)      already counted as Unreachable

BEHIND, NO BASELINE and "build not readable" make the run end with
ATTENTION REQUIRED (exit code 3) and are listed with "!! Build" in the
summary. A server that was skipped because it had no pending reboot but is
BEHIND is exactly the case to look at: the update was never installed on it
(WSUS approval, failed install, servicing stack).

The report also shows VersionBefore / VersionAfter, so you can see which
servers really moved to a new build in this run.


------------------------------------------------------------------------------
7b. APP CHECK AFTER THE REBOOT
------------------------------------------------------------------------------
A new boot time says the server is back, not that the application runs.
After a confirmed reboot the script therefore checks, every 15 s for up to
10 min, that:
  * every service in the CSV column services is Running (over WMI/DCOM,
    else WinRM), and
  * the URL in the CSV column checkurl answers (from the admin host, as the
    running account, Windows authentication, 10 s timeout, redirects not
    followed): 2xx, 3xx, 401 and 403 count as up; 404, 5xx and no answer
    as down.
F5_Drain servers without a services value check W3SVC (IIS) if it is
installed. Other servers are only checked when their row has a value.

When it passes: the node goes back into the F5 pool (F5 waves), and the
wave goes on. Report column AppAfter "OK: W3SVC Running, URL 200".

When it still fails after 10 min:
  * F5_Drain wave: the node is NOT put back into the pool (the listed
    folders keep IsAliveFalse.aspx) and the other nodes of that wave are
    not touched ("Skipped (wave stopped)") - the pool never loses a second
    node. The other waves run. Rename the files back by hand once the
    app works (section 12).
  * SQL_AG wave: as an error after a change - no further SQL_AG node.
  * Normal wave: listed under ATTENTION, the run goes on.
The pre-check runs the same check once (column AppBefore); in a dry run a
check that already fails is a pre-flight blocker.


------------------------------------------------------------------------------
8. SAFETY FEATURES
------------------------------------------------------------------------------
  * SQL cluster check after the pre-check, before any reboot: every node of
    a SQL_AG server's cluster that is in the CSV must be in a SQL_AG wave,
    and no node may be paused or draining (= something else is working on
    the cluster). Otherwise the affected servers are skipped (not
    rebooted, "Skipped (SQL cluster check)"); the rest of the run goes on.
  * Run lock: one run per server at a time. At the end of the pre-check a
    LIVE run writes a marker C:\ProgramData\Staged-Reboot\run.lock on every
    server it reaches (run id, admin host, account), refreshes it before
    every wave and removes it at the end - also after an error or Ctrl+C.
    Another run (second window, other admin host) skips a server with a
    fresh marker of a different run: "Skipped (locked by another run)",
    ATTENTION. A marker not refreshed for 6 hours belongs to a run that
    died and is taken over (WARN). A dry run only reads markers.
  * SCCM install check: right before a server's reboot the script asks its
    SCCM client (root\ccm\ClientSDK, over WMI/DCOM or WinRM) whether an
    update is being downloaded, installed or verified. If so the server is
    NOT rebooted in its wave ("Deferred (SCCM busy)"). After the last wave
    the script waits up to 30 min for SCCM on those servers, then reboots
    them with their own wave's rules (F5 drain, SQL failover). Still busy
    after 30 min: "Skipped (SCCM busy)", ATTENTION. No SCCM client or the
    client not readable: the reboot goes on as before (logged).
  * App check after every reboot that has one (section 7b): an F5 node
    whose app does not come up stays out of the pool, and no further node
    of that wave is taken out.
  * Pre-flight: the dry run lists every server the script could not work
    on (ports, F5 folders, app check) as ATTENTION (section 6, step 0).
  * Dry run unless -Live is given. A live run asks you to type REBOOT in
    capitals; anything else aborts. -Force is required when unattended.
  * The plan (waves and servers, in run order) is shown before anything
    happens.
  * A live run refuses to start if the CSV lists the admin host itself, if
    SQL_AG waves exist but the FailoverClusters module is missing, or if a
    SQL_AG server is given as an IP address.
  * A reboot only counts when the new boot time (event 6005 in the System
    event log, or else the pagefile.sys timestamp) is later than the moment
    the reboot was issued (minus 5 min clock difference) and later than the
    previous boot time - and only when a check 60 s or more later still
    sees that same boot time. Some updates restart the server a second
    time 15-45 s after the first boot (TrustedInstaller, or an
    "unexpected shutdown", event 6008); the next step (F5 restore, SQL
    resume, next wave) never starts between the two.
  * During the wait every check has a 30 s limit. A check that was talking
    to the server when it restarted can hang on the dead connection; it
    is given up and the next one starts (before 2.23.0 one such check
    stopped the wait for 11-12 min). The debug log has a "still waiting"
    line per server every minute with the last check's result, and every
    check that ran out of time with the step it was in (TCP 445, net use,
    event log, pagefile listing).
  * Waits are limited: a server that does not come back stops the run, so
    the next wave never starts on top of a problem.
  * Stage 3 (post-check and report) and the final step always run.


------------------------------------------------------------------------------
9. OUTPUT: REPORTS, LOGS, DEBUG BUNDLE
------------------------------------------------------------------------------
Every run gets its own folder (RunId = date_time of the start, Mode =
DRYRUN or LIVE, Csv = name of the waves CSV without .csv), e.g.
StagedReboot_2026-12-03_171149_DRYRUN_mdev_waves:
 HTML report shows the result, the counters, what needs attention, one table per wave in run order (build before/after, build check, boot, pending reboot after, F5/SQL notes). Rows that need attention red, verified reboots green. It needs no internet and no scripts.
 console shows INFO/WARN/ERROR only, with the time (no date) and long broken up: the first part of a message on the main line, the fields on indented lines that fit the window. run.log keeps one per event with date and milliseconds.

  C:\Scripts\gab_scripts\Staged-Reboot\logs\StagedReboot_<RunId>_<Mode>_<Csv>\
    LOCAL_ONLY_real_names\          REAL NAMES - keep it on this host
      Reboot_Summary_Report.html    READABLE REPORT - opened in the default
                                    browser at the end of an interactive run
                                    (not with -Force or -NonInteractive)
      Reboot_Summary_Report.csv     per-server report, real names + alias
      alias_map.csv                 alias -> real name (SRV-01 = ...)
    debug_bundle\                   SANITIZED - no names, no IPs
      run.log                       full log, readable text
      events.jsonl                  same events, one JSON object per line
      summary_report.csv            the report, sanitized
      summary_report.html           the readable report, sanitized (aliases)
      sanitizer_check.txt           result of the leak check
  C:\Scripts\gab_scripts\Staged-Reboot\logs\StagedReboot_<RunId>_<Mode>_<Csv>_debug_bundle.zip
                                    debug_bundle zipped (only if clean)

What to bring back for analysis: the _debug_bundle.zip. Nothing else.

What is replaced in the debug bundle
  servers from the CSV                  SRV-01, SRV-02, ...
  other hosts, cluster nodes            HOST-01, ...
  cluster names                         CLU-01
  cluster roles                         ROLE-01
  availability groups                   AG-01
  SQL instances                         SRV-01\INST-01
  IPv4 / IPv6 addresses                 <ip4> / <ip6>
  the AD domain                         <domain>
  Windows SIDs                          <sid>
  the admin host                        ADMINHOST
  the running account                   ACCOUNT
The same real name always gets the same alias within one run. Version
numbers (e.g. 10.0.20348.2340) and times are kept.

Leak check: at the end every bundle file is searched for every real name
the script learned, any IP address and the domain. If anything is found,
the zip is NOT created; the console and sanitizer_check.txt say what was
found (by alias) and in which file.

What the debug log records
  * Run environment: script version + SHA256, PowerShell / .NET / OS
    version, elevated or not, time zone, all parameters.
  * Per server: DNS result (counts only), TCP 445 time, net use result,
    build, pending-reboot reasons, where the boot time came from.
  * Boot / shutdown / Windows Update events from each server's System log:
    around each reboot (who started it, unexpected shutdowns, update
    installs). The last 48 h before the run only with -LogLevel Trace.
  * Per-server timeline: reboot issued, went down, came back, boot
    confirmed, and every SQL / cluster / F5 step, with times.
  * SQL: every query with timing and result rows; replica and database
    states (sync state, suspended, log send / redo queues) before and after
    failover and while waiting for resync; why each replica was or was not
    chosen as failover target.
  * Cluster: quorum, every node (state, drain status, votes), every role
    (owner, state) before and after pause and resume.
  * Errors in full: script line, stack, exception chain, SQL error numbers,
    plus every error PowerShell recorded (also the handled ones) at the end.


------------------------------------------------------------------------------
10. EXIT CODES
------------------------------------------------------------------------------
  0   SUCCESS
  1   Stopped before anything was changed (not confirmed, CSV problem,
      missing prerequisite, admin host in the CSV, unattended without
      -Force)
  2   Unexpected fatal error - check run.log
  3   Finished, but ATTENTION REQUIRED (see the summary: a server not
      rebooted / unreachable / error, an F5 node still drained, a SQL node
      not healthy, a build BEHIND / NO BASELINE / not readable, an
      -InstallOnly install failed or not finished, an app check failed,
      a pre-flight blocker in a dry run, or the run was aborted midway)


------------------------------------------------------------------------------
11. THE SUMMARY REPORT COLUMNS
------------------------------------------------------------------------------
  Wave, Server, Alias          Alias only in the local (real-name) copy
  Status                       Rebooted | NOT REBOOTED | Unreachable |
                               Online (not rebooted)
  RebootMethod                 Reboot | PowerCycle (section 6e) | empty
                               when no restart was started
  PowerOffAt, PowerOnAt        Power cycle: when vCenter showed PoweredOff,
                               when the power-on was issued
  BootAfterPowerOn             Power cycle: the verified boot after it
  RestartIssuedAt,             -PowerCycleThenRestart: the extra restart
  BootAfterRestart             and its verified boot
  BitLocker                    Power cycle: BitLocker at the pre-check
  Hardware                     VM (...) | Physical (...) | Unknown: <why>
                               (section 6g)
  LoggedOn                     Workstations only (section 6h): none |
                               DOMAIN\user, ... | unknown: <why>;
                               empty for servers
  Action                       Reboot issued / Rebooted | Power-cycled |
                               Power-cycled + restarted (section 6e) | Skipped (power cycle:
                               <reason>) | Skipped (no reboot
                               required) | Skipped (reboot state unknown) |
                               Skipped (SQL error) | Skipped (SQL_AG
                               stopped) | Skipped (SQL cluster check) |
                               Skipped (SCCM busy) | Deferred (SCCM busy)
                               (the run ended before the second try) |
                               Skipped (locked by another run) |
                               Skipped (user logged on) | Skipped
                               (logged-on users unknown) (section 6h) |
                               Skipped (wave stopped) (an earlier node
                               of this one-at-a-time wave failed its
                               app check) |
                               Error | Not reached (run aborted before this
                               server) | DryRun (simulated) |
                               -InstallOnly: Installed ... | Install
                               FAILED ... | Install skipped ... |
                               DryRun (would install), see section 6b
  F5State                      InPool | DRAINED | NoHealthFile | Unknown
  ClusterNodeState             Up / Paused / Down ... (SQL_AG servers)
  SqlBefore, SqlAfter          AG=role/health per AG on the node
  SqlAttention                 True if an AG is not HEALTHY or the node is
                               not Up after the run
  FailBack                     Per AG moved off this node: "failed back
                               from ...", "already PRIMARY ...", "NOT
                               failed back: <why>" or "FAILED: <why>"
  VersionBefore/After          OS build 10.0.<build>.<UBR> (registry, or
                               ntoskrnl.exe version as fallback)
  OsName                       e.g. Windows Server 2022 Standard (21H2)
  BuildCheck                   OK | BEHIND | NO BASELINE | Unknown (7a)
  ExpectedBuild                the baseline the server was compared with
  BuildAttention               True if the build counts as a problem
  LastBootBefore/After, UptimeBefore/After
  NeedsRebootBefore, StillNeedsReboot, PendingReasonsAfter
  RebootIssuedAt, ObservedDownAt, ObservedUpAt, VerifiedAt
  SecondsIssuedToBoot          reboot command -> new boot time
  SecondsIssuedToVerified      reboot command -> confirmed by the script
  SecondsObservedDown          first failed check -> answering again
  FailoverSeconds, ClusterPauseSeconds, ClusterRejoinSeconds,
  AgResyncSeconds              SQL_AG step durations
  SccmBefore, SccmAfter        SCCM client at the pre-check / post-check:
                               missing updates with their state (e.g.
                               KB5001 Installing 45%, KB5002 Error
                               0x80240017, WaitServiceWindow), SCCM reboot
                               pending, "no SCCM client". A BEHIND build
                               shows SccmAfter in the ATTENTION list.
  AppBefore, AppAfter          App check (section 7b) at the pre-check /
                               after the reboot: "OK: W3SVC Running, URL
                               200" or "FAILED: ...". Empty = no check.
  AppAttention                 True if the app check failed after the
                               reboot.
  Access                       Pre-check probe from the admin host: SMB,
                               RPC, WinRM (and SQL port) ok/BLOCKED, how
                               the build was read, F5 file, app check.
  Error                        error text, if any


------------------------------------------------------------------------------
12. WHEN SOMETHING GOES WRONG - MANUAL RECOVERY
------------------------------------------------------------------------------
First look at the console summary and at Reboot_Summary_Report.csv
(LOCAL_ONLY_real_names). Every "!!" line names what needs fixing.

F5 node still DRAINED (IsAliveFalse.aspx in its folders)
  After an app check or warm-up failure: first make the app work (AppAfter
  in the report says what failed), then rename the files back, then reboot
  the skipped nodes of that wave (a CSV with only them). Per listed folder:
  Rename-Item \\<server>\C$\inetpub\<folder>\IsAliveFalse.aspx -NewName IsAlive.aspx
  If BOTH files exist in a folder, the script will not touch the node:
  delete one of them by hand first.

SQL cluster node still Paused
  Resume-ClusterNode -Name <node> -Cluster <node> -Failback NoFailback
  Check:  Get-ClusterNode -Cluster <node>

AG not HEALTHY after the run
  Open the AG dashboard in SSMS on the primary. Look for suspended
  databases (ALTER DATABASE [db] SET HADR RESUME on the secondary) and for
  large log send / redo queues - they may just need more time.

Moving an AG primary back (the script never fails back)
  On the replica that should become primary, when it is SYNCHRONIZED:
    ALTER AVAILABILITY GROUP [AGName] FAILOVER;

Run stopped midway (abort, timeout, Ctrl+C)
  Servers after the stop point are "Not reached" in the report. Fix the
  cause, then run again with the same CSV: servers already rebooted no
  longer have a pending reboot and are skipped (unless -RebootAll - then
  edit the CSV to the remaining servers).

Bundle not zipped (leak check findings)
  Open debug_bundle\sanitizer_check.txt. It lists the file and the alias
  of the name that was found. Do not send the folder; send the findings so
  the sanitizer can be fixed.

Build BEHIND
  * Rebooted but still behind, StillNeedsReboot True: some updates need a
    second reboot. Run the script again for that server.
  * Skipped (no pending reboot) and behind: the update was not installed.
    Check WSUS approval / Windows Update history on the server, install,
    then run again.
  * Check the number in the expected builds file is right for that
    Windows version.

Server "Skipped (reboot state unknown)"
  The remote registry, PowerShell remoting and WMI all failed. The
  winrm_error and wmi_error fields in the debug log say why. Test from
  the admin host with the real name:
    Invoke-Command -ComputerName <server> -ScriptBlock { hostname }
    Get-CimInstance Win32_OperatingSystem -CimSession (New-CimSession <server> -SessionOption (New-CimSessionOption -Protocol Dcom))
  Or use -RebootAll for that run.

Server "Skipped (locked by another run)"
  The Error column names the other run (run id, admin host, account). If
  that run is really still going, wait for it. If it is not (the window
  was closed, the host was rebooted), delete the marker by hand:
    Remove-Item \\<server>\C$\ProgramData\Staged-Reboot\run.lock
  (Without that it expires 6 hours after its last refresh.)

Server "Skipped (SCCM busy)" or "Deferred (SCCM busy)"
  SCCM was still installing an update on it. Check Software Center on
  the server (or SccmAfter in the report); when the install is done, run
  the script again - the server still has its pending reboot.


------------------------------------------------------------------------------
13. KNOWN LIMITATIONS
------------------------------------------------------------------------------
  * A host name the script never learned (not in the CSV, not a cluster
    node, not a SQL replica, not an FQDN in the domain), e.g. a short name
    inside a Windows error message, can stay in the debug bundle and the
    leak check cannot catch it.
  * Database names are not replaced (they appear in TRACE level SQL
    output). Use -LogLevel Debug if that matters.
  * The script path in the run environment shows the folder the script is
    run from.
  * Reading the System event log of a target needs admin rights there and
    RPC through the firewall; if it fails it is only logged (DEBUG) and the
    pagefile timestamp is used for the boot time. The event log is not
    tried again for 5 minutes - for the rest of the run if the call hung
    10 s or more (a firewall dropping RPC), until the script reboots that
    server. The same holds for WinRM and WMI (DCOM).
    Before opening the event log the script asks the server's endpoint
    mapper (TCP 135) for the event log's dynamic port and tries a TCP
    connect to it (1.5 s). A port that does not answer counts as a hung
    call: the open is not tried at all. Reason: a blocked open hangs ~21 s
    and, while it hangs, every other event log open of the run waits too.
  * The admin host is detected by name (and localhost / 127.0.0.1 / ::1):
    a CSV line with the admin host's real IP address is not caught.
  * The build check does not ask WSUS or Microsoft which update is the
    latest. It compares with the expected builds file you maintain, or
    without it, with the other servers of the run.
  * -InstallOnly has only been tested against fake servers. Not yet
    checked in a real environment: the SCCM package folder layout
    (<package source>\<ContentUniqueID>\<file>), DISM with the month's
    .msu (checkpoint updates), and starting DISM over DCOM / WinRM. Do the
    first live -InstallOnly run on one non-critical server.
  * The app check (services, URL) has been tested against fake servers and
    a local test web server only. Check the AppBefore column of the first
    dry run: every server with a check should show "OK: ...".
  * Tested with dry runs under Windows PowerShell 5.1 (fake servers, local
    SQL Express, F5 health file). A live run with AG failover and cluster
    pause/resume worked on a 2-node test cluster on 2026-12-13 (version
    2.18.2); do the first live run of every other cluster in a maintenance
    window with someone watching.


------------------------------------------------------------------------------
14. CHANGE HISTORY
------------------------------------------------------------------------------
  Update-ExpectedBuilds.ps1 1.11.1: without -OutputPath (and no
         ExpectedBuildsPath in the settings file) it writes
         expected_builds.csv next to the script - where Staged-Reboot.ps1
         reads it - instead of a fixed C:\Scripts\gab_scripts\Staged-Reboot\ path.
  Get-SccmClientStatus.ps1 1.2.0: with -Kb, the update's content: its
         deployment package, its folder in the package source and its
         state on each distribution point (sccm_content_check.csv).
  Get-SccmClientStatus.ps1 1.1.0: the update status names the Windows
         version and the enforcement state as text ("Failed to download
         update (14)"), without an entry for each version that has no
         status; "DTSFlag is 0x8..." log lines are no longer errors.
  Get-SccmClientStatus.ps1 1.0.0: read-only SCCM client check of the
         computers of a waves CSV (section 6h).
  Update-ExpectedBuilds.ps1 1.11.0: Windows 11 23H2 / 24H2 / 25H2 lines
         from SCCM, like the server lines (x64 cumulative updates; ARM64
         and Hotpatch skipped). Updates are matched to a Windows version by
         title, not by build: Server 2025 and Windows 11 24H2 share 26100.
         A hand-written client line for the same build is replaced.
  2.31.1 The SQL account is masked in the debug bundle from the first log
         line. A -SqlCredentialFile named after the account was logged with
         the command line before masking: the leak check then held back the
         zip and the -Debug mail.
  2.30.0 Windows 10/11 workstations (section 6h): a workstation (OS name
         without "Server") is never rebooted while a user is logged on
         (owners of explorer.exe over WinRM, else WMI over DCOM), checked
         in the pre-check and again right before its reboot; not readable
         = skipped too (ATTENTION). -RebootAll and a power cycle do not
         override it. New report column LoggedOn. Servers are unchanged.
  2.29.1 Fix of 2.29.0: the parallel status reads (pre-check and post-check)
         failed with "Test-UpdateReboot is not recognized", because the new
         helper was not passed to the check runspaces. Servers then showed
         as unreachable at the post-check. A unit test now checks that
         every script function a parallel worker calls is passed along.
  2.29.0 Reboot only for Windows Update: PendingFileRenameOperations alone no
         longer makes a server "needs a reboot" (the 2026-12-18 msite dry
         run would have rebooted 34 of 52 servers for it alone, the 18 F5
         servers among them, all already on the expected build). It is
         still listed. Invoke-LocalUpdate.ps1 1.4.0: the same rule.
  2.28.0 -F5IgnoreFolders (default '*Copy*','*Backup*'): an IsAlive.aspx in
         an unlisted backup-copy folder no longer skips the server - it is
         left alone and named in a WARN line and the Access column (the
         2026-12-17 msite dry run skipped 2 servers for "ConfigParams -
         Copy" and "FinanceInfrCopy"). '' turns it off.
  2.27.1 -F5FoldersFile / -F5WarmUrlsFile with a relative path (.\TargetFolders.txt)
         are read from the current folder; 2.24.0-2.27.0 read them from the
         folder PowerShell was started in (the user profile) and stopped
         with "Could not find file".
  2.27.0 -VCenterCredentialFile (section 6e): the vCenter account for the
         power cycle from a DPAPI credential file, for a vCenter that does
         not take the Windows sign-in ("Could not determine user name
         and/or password" - the run now says to use the file). New
         New-CredentialFile.ps1 saves such a file for yourself or, with
         -RunAs, for a gMSA (one-time task as the gMSA). The account shows
         as VCACCOUNT in the debug bundle. Invoke-TestPlan.ps1 1.1.5 lists
         J8 among the by-hand tests.
         The run mail's subject (and body, and the log) shows the command
         line that was run. A .txt file given as -F5AliveFile (it names the
         IsAlive page) now says the URL list is -F5WarmUrlsFile.
         tests\Invoke-Tests.ps1 -Only Short: unit tests plus a few full-run
         sections, about a minute (All takes about 6).
  2.26.1 Run folders, zips and task transcripts go to the logs folder next
         to the script (C:\Scripts\gab_scripts\Staged-Reboot\logs) instead of the
         script folder itself; -OutputDir still overrides it. Also the
         default of Install-StagedRebootTask.ps1 (the gMSA gets Modify on
         that logs folder) and Invoke-TestPlan.ps1 1.1.4 (TestPlan_*).
         Run folders from before stay where they are.
  2.26.0 Hardware check in the pre-check (section 6g): VM, physical or
         unknown from the BIOS maker and model, report column Hardware.
         Physical and unknown servers get their own reboot wait,
         -PhysicalRebootTimeoutMinutes (default 40). A physical server
         picked for a power cycle is skipped as "not a VM".
  2.25.0 -PowerCycleThenRestart (section 6e): after the verified boot of a
         power-cycled server one more Windows restart, verified too, for
         the Secure Boot Platform Key of Broadcom KB 423893. BitLocker
         status of every power-cycled server in the pre-check (column
         BitLocker, a warning, never a skip). Report columns PowerOffAt,
         PowerOnAt, BootAfterPowerOn, RestartIssuedAt, BootAfterRestart,
         BitLocker.
  2.24.0 F5 drain over IsAlive folders (section 6f), to match the team's
         Safe-INSTALLER script: IsAlive.aspx -> IsAliveFalse.aspx in every
         listed site folder, unlisted IsAlive.aspx and undrainable servers
         skipped, a half-done drain undone; after the reboot a warm-up on
         the server over WinRM (WakeUp exe, URLs, /health-check ports, all
         200) before the node goes back. The single health.txt mode and
         -F5HealthRelPath are removed: an F5_Drain wave now needs
         -F5FoldersFile.
  2.23.0 Reboot wait (live run 2026-12-16: 20 servers, 1 h 36 min).
         The update restarted every server twice: the reboot, then a
         second restart 15-45 s after the first boot. (1) A check that
         was talking to a server at its second restart hung 11-12 min
         (5 servers, about 55 min of the run). Every check of the wait
         now runs with a 30 s limit (net use and the event log read have
         none of their own) and all servers of a wave are checked at
         once; DEBUG: a "still waiting" line per server every minute,
         and the step of a check that ran out of time. (2) On the other
         servers the reboot was confirmed on the first boot, just before
         the second restart. A reboot is now confirmed only when a check
         60 s or more later still sees the same boot time (same source);
         timeline boot.seen / boot.changed / went.down.again. About 1 min
         more per wave.
  2.22.0 Power cycle instead of reboot for VMware VMs (section 6e):
         -PowerCycle <servers> / -PowerCycleAll, -VCenter,
         -PowerOffTimeoutMinutes. Guest shutdown, wait for PoweredOff,
         power on - for VM hardware compatibility, Broadcom KB 423893
         (Secure Boot certificates) and EVC changes. Never a hard
         power-off; a picked server that cannot be power-cycled is skipped,
         never rebooted the normal way. Report column RebootMethod.
  2.21.0 A pending reboot is not this month's update while SCCM still
         lists that update to install (e.g. "KB5143580 WaitInstall"
         behind Edge downloads that never finish, 2026-12-14). Before,
         -InstallOnly said "Install not needed (update waiting for a
         reboot)" and SUCCESS, and the build check said "BEHIND - reboot
         pending" without ATTENTION. Now: "Install skipped (SCCM has KBx
         WaitInstall - not installed yet)", build check "BEHIND - KBx
         WaitInstall in SCCM (not installed yet)", ATTENTION REQUIRED.
         Failed (Error) or installed-and-waiting-for-reboot states in SCCM
         are not counted. Invoke-LocalUpdate.ps1 1.3.0: the same rule.
  Update-ExpectedBuilds.ps1 1.10.0: the build is read from the update
         file (Package_for_RollupFix in update.mum; the inner KB .cab of a
         combined update) when the title has none - before reading
         servers. The new 2016/2022 builds are known on Patch Tuesday.
  Update-ExpectedBuilds.ps1 1.9.0: a version whose newest update no
         server has yet (right after Patch Tuesday) keeps its line from
         the current file instead of being dropped - before, the run after
         Patch Tuesday took the 2016/2022 baseline away (NO BASELINE) and
         -InstallOnly lost their update files. "NOT CONFIRMED YET" + exit 3.
  2.20.0 SQL fail back, always: at the end of Stage 2 every AG the run
         failed over goes back to the node it was primary on before the
         run (same checks and SQL failover as before the reboot, then
         HEALTHY again). Skipped, with the reason, when the run aborted or
         SQL_AG work was stopped. New report column FailBack; a fail back
         that did not happen is listed under ATTENTION REQUIRED.
  2.19.0 From the first live SQL_AG run (2026-12-13, 2-node test cluster):
         * The quorum witness share was offline, so 'Cluster Group' was
           Failed. Suspend-ClusterNode -Drain -Wait then waited with no
           limit (20 min, until the share was fixed by hand). Now the SQL
           cluster check at the end of Stage 1 skips every server of a
           cluster with a Failed role, the health gate checks it again
           before the node is touched, and the drain runs without -Wait:
           polled every 15 s for up to -ClusterDrainTimeoutMinutes (new,
           default 10), logging the roles still on the node. On a failed
           or timed-out drain the node is resumed and not rebooted.
         * A click in the console window started a selection ("Select" in
           the title bar), which holds every write to the console: the
           run stopped for 7 min with a SQL node paused. QuickEdit is now
           switched off for the run and restored at the end (a real
           console window only - not ISE, not scheduled or portal runs).
  2.18.2 Stage 1 with parallel checks took 150 s on 33 servers instead of
         ~40 s: each server whose dynamic RPC ports are blocked hung its
         event log open for 21 s, and the Windows event log API made the
         event log opens of all other servers wait meanwhile (healthy
         servers took exactly 21/42/63 s). Now the event log's port is
         looked up in the endpoint mapper and tested first (1.5 s); a
         blocked port is not opened.
  2.18.1 / Update-ExpectedBuilds.ps1 1.8.1: ExpectedBuildsPath in
         Staged-Reboot.settings.psd1 - where Update-ExpectedBuilds writes
         the file and Staged-Reboot reads it (parameters still win).
  Update-ExpectedBuilds.ps1 1.8.0 / Invoke-TestPlan.ps1 1.1.3: SiteServer
         can be set once in Staged-Reboot.settings.psd1; -SiteServer is no
         longer required.
  2.18.0 Stage 1 and Stage 3 read status, SCCM state and event logs of
         10 servers at once (runspace pool, $ParallelChecks in the
         script; 1 = one after another as before). Only reading runs in
         parallel: SQL, F5, app checks and every decision stay in order.
         The debug log stays grouped per server in the same order; a
         line keeps the time it was read, so times can go back a little
         at the start of the next server's lines.
  2.17.0 Faster checks. A call that hangs 10 s or more (event log, WMI
         over DCOM, WinRM, SCCM - usually a firewall dropping RPC's
         dynamic ports) is not tried again for the rest of the run, until
         the script reboots that server (was: again after 5 min, so every
         stage waited 20-30 s per such server again). Where the event log
         hung, SCCM is read over WinRM first. The check just before a
         reboot no longer reads the boot time again (the pre-check has
         it). The pre-check's 48 h event list only at -LogLevel Trace.
         In a 35-server dry run, 6 such servers cost about 15 of 26 min.
  2.16.2 Servers with more than one DNS address: the TCP checks (SMB 445,
         RPC 135, WinRM, SQL) connect to all addresses at once. Before,
         only the first address was tried within the timeout, so a dead
         first address (an old or extra DNS record) showed the server as
         UNREACHABLE although the other address worked. The pre-check now
         warns when TCP 445 answers on only some of the addresses.
         A run stopped with Ctrl+C reports exit code 1, not 0. In a dry
         run, an SCCM-busy server says it was not waited for. The build
         check no longer marks Unknown -> build as "changed".
  2.16.1 Security review: -InstallOnly writes the update files and
         install.cmd to C:\Windows\StagedReboot-Install\<KB> (was
         C:\Windows\Temp\...: any user could create that folder first and
         change install.cmd before it ran as admin). The kb column must be
         KB + digits. The old C:\Windows\Temp\StagedReboot-Install folder
         on the servers can be deleted.
         Simpler code, same behaviour: one failure cache helper (event log,
         WinRM, WMI, SCCM), one lock-skip helper, the SQL port parsed in one
         place, the report's "needs attention" actions listed once. Run
         markers are rewritten at most every 15 min (was every poll; stale
         after 6 h).
  Update-ExpectedBuilds.ps1 1.7.1: one connection to the SMS Provider per
         run (was one per query).
  Invoke-LocalUpdate.ps1 1.2.0: the work folder is locked to SYSTEM and
         Administrators (no run if it contains a link); kb must be KB +
         digits (the file may come over plain HTTP).
  Invoke-LocalUpdate.ps1 1.1.0: update files also from a folder
         (-DistributionPoint / -UpdateFolder C:\Updates, a share, or the
         .cab path). Relative paths are made full (for the task).
  Invoke-LocalUpdate.ps1 1.0.0 (new): servers outside the domain patch
         themselves from a scheduled task - same build check and install
         decision as -InstallOnly, files from the SCCM distribution point
         over HTTP, reboot, report after the boot. Section 6c.
  2.16.0 -InstallOnly also installs on servers that are BEHIND while SCCM
         lists no missing update ("SCCM: no missing updates"): the update
         is not deployed to them, so SCCM never installs it. Servers for
         which SCCM lists any update are still left to SCCM.
  2.15.2 -Debug mail result also in LOCAL_ONLY_real_names\debug_mail_result.txt
         with the SMTP server, the addresses and every SMTP error message
         (the run log is closed by then; a scheduled run has no console).
  2.15.1 The error list at the end of the debug log holds only errors from
         this run. Before, it also took errors from earlier commands typed
         in the same PowerShell window, with server names the run never
         registered, so the sanitizer could not hide them.
  2.15.0 App check after the reboot (section 7b): services (CSV column
         services; W3SVC by default in F5_Drain waves) and a URL (column
         checkurl) must be up within 10 min. An F5 node that fails stays
         out of the pool and the rest of its wave is skipped. Pre-flight
         (section 6, step 0): every run probes TCP 445/135/5985 and the
         SQL port, the F5 health file and the app check per server
         (report column Access); in a dry run the blockers are ATTENTION.
  2.14.0 -InstallOnly (section 6b): installs the month's update with DISM
         on servers with no SCCM client or a failed SCCM install, from
         the files in the SCCM package source; never reboots - the normal
         run reboots them later. Update-ExpectedBuilds.ps1 1.7.0 writes
         those files to the new "files" column of expected_builds.csv.
  2.13.0 Run lock: a marker on each server (C:\ProgramData\Staged-Reboot\
         run.lock) keeps two runs off the same server; stale after 6 h.
         SCCM install check: a server whose SCCM client is still
         installing is deferred to after the last wave (waits up to 30
         min), else skipped; the SCCM state is in the report (SccmBefore,
         SccmAfter) and explains BEHIND builds. -Debug mails the debug
         files (no zip, only when the leak check is CLEAN) to the address
         in the local settings file. Install-StagedRebootTask.ps1: gMSA +
         scheduled task, no stored password. tests\: unit and full-run
         tests (tests\Invoke-Tests.ps1).
  2.12.0 SQL port check: before each SQL connection the script checks
         that the SQL TCP port (1433, or the port in "host,port") answers
         within 3 s. If not, the node fails at once with "SQL port check:
         TCP 1433 is not reachable from this host" and the SQL account is
         not used. SQL connections are TCP only ("tcp:" prefix): the
         named-pipes fallback over SMB is gone, so a blocked port no longer
         sends the account over SMB ("Access is denied", 1326, AD
         bad-password count). Named instances ("host\name") skip the
         port check (the port comes from the SQL Browser).
         Post-check waits up to 10 min for servers rebooted in this run
         that do not answer yet (no false "Unreachable" for a server that
         was still booting); a second boot after the confirmed reboot is
         noted in the log. A skipped SQL_AG node is listed once under
         ATTENTION (not again as a SQL error).
  2.11.0 No SQL problem stops the run any more. The SQL cluster check
         skips the affected servers ("Skipped (SQL cluster check)")
         instead of stopping a LIVE run. An unusable SQL account
         (credential file not readable, account locked/disabled/expired,
         wrong password in this host's domain) or a missing
         FailoverClusters module (LIVE) skips all SQL_AG servers; the
         other waves run.
  2.10.0 A SQL error no longer stops the run: the SQL_AG node is skipped
         ("Skipped (SQL error)", not rebooted) and the other waves go on.
         After an error that came AFTER a change on a SQL node (failover,
         pause, reboot), all further SQL_AG nodes are skipped ("Skipped
         (SQL_AG stopped)"), the other waves still run. The 2.9.2 stop
         before the first wave is now only a WARN. Skipped SQL nodes are
         ATTENTION REQUIRED and listed by name.
  2.9.3  The -DomainSuffix default is no longer in the script: it comes
         from the local file Staged-Reboot.settings.psd1 next to the script
         (not in git). Without it, a WARN at the start.
  2.9.2  A LIVE run stops before the first wave when a SQL_AG node that
         needs a reboot could not be reached over SQL in the pre-check
         (WARN in a dry run). Before, the run rebooted the waves ahead of
         it, aborted at that node and left every later wave undone. This
         replaces the narrower 2.9.1 check for a rejected -SqlCredential.
  2.9.1  A LIVE run stops before the first wave when the -SqlCredential
         account was rejected in the pre-check (before, the waves ahead of
         the SQL_AG waves were rebooted and the run then aborted at the
         first SQL node). Cluster node names of hosts with names longer
         than 15 characters are looked up in the cluster (NetBIOS form).
         The "host running this script is in the CSV" check also matches
         its full host name, not only the 15-character NetBIOS name.
  2.9.0  Sanitizer: the 15-character NetBIOS form of long host names (used
         in event log messages and cluster node names) is replaced too -
         2.8.1 leaked it. SQL cluster check before any reboot (nodes in
         non-SQL_AG waves, paused or draining nodes stop a LIVE run). SQL
         errors say when TCP did not answer and only the named-pipes
         fallback failed. The SQL account name format is logged (not the
         name); a name without domain gets a WARN.
  2.8.1  The local HTML report opens in the default browser when an
         interactive run ends (not with -Force, -NonInteractive or in a
         scheduled task without a desktop).
  2.8.0  -SqlCredential / -SqlCredentialFile: SQL connections with another
         domain account (network-only logon, like runas /netonly). The
         password is checked at the start where possible, never logged, and
         the account is not retried after a rejected logon (no AD lockout).
  2.7.0  HTML summary report (real names locally, sanitized copy in the
         debug bundle). Console: time without date, long lines broken up
         into indented lines that fit the window, stage headers set apart.
         Unreachable / not verified / error servers are listed under
         "!!" too.
  2.6.4  Plan view: one server per line under its wave.
  2.6.3  Plan view at start: one numbered line per wave, then its servers
         in aligned columns (alias + name without -DomainSuffix).
  2.6.2  Build check keeps client and server Windows apart: a Windows 11
         client (build 26100) is no longer compared with the Server 2025
         baseline. Client lines in the expected builds file: os label
         without "Server". Update-ExpectedBuilds.ps1 1.6.0 keeps them.
  2.6.1  Run folder and bundle zip names also show the mode (DRYRUN /
         LIVE) and the waves CSV name.
  2.6.0  Third way to read the OS build and pending-reboot flags: WMI
         over DCOM, used when Remote Registry is off and WinRM fails (e.g.
         Kerberos fails over an external trust and Group Policy locks
         WinRM TrustedHosts). A TrustedHosts list set by Group Policy is
         now an INFO line, not a WARN.
  2.5.0  At start, "*<DomainSuffix>" is added to the admin host's WinRM
         TrustedHosts (once), so WinRM can fall back to NTLM for targets in
         a domain reached over an external trust.
  2.4.1  "BEHIND - reboot pending" only when an update is really waiting
         for the reboot (CBS RebootPending / WU RebootRequired / WinSxS
         marker). PendingFileRenameOperations alone is now "BEHIND -
         update not installed" and counts as ATTENTION REQUIRED.
  2.4.0  When the Remote Registry service is disabled, the OS build and
         the pending-reboot flags are read through PowerShell remoting
         (WinRM). Same for Update-ExpectedBuilds.ps1 1.5.0.
  2.3.1  Fixes from a real dry run: the System event log is read over RPC
         (a live System.evtx can not be opened over C$ - the Event Log
         service keeps it locked). A server whose pending-reboot state can
         not be read is now "Skipped (reboot state unknown)", logged as WARN
         and counted as ATTENTION REQUIRED, not "no reboot required".
         Windows error text no longer ends with a line break in the log.
  2.3.0  expected_builds.csv next to the script is used automatically when
         -ExpectedBuildsPath is left out; WARN when the file is older than
         35 days.
  2.2.1  New companion script Update-ExpectedBuilds.ps1 (1.0.0): writes
         expected_builds.csv from SCCM. 1.1.0: diagnostics, -IncludeNotDeployed.
         1.2.0: build taken from the update title when the title has it.
         1.3.0: English locale for SCCM queries; when the title query finds
         nothing, all updates are read and the reason is printed.
         1.4.0: English titles asked for with the SCCM LocaleID context (MS\409);
         the ITA site returned Hebrew titles before. Default folder C:\Scripts\stage-reboot.
         Cleanup: while waiting for a reboot only the boot time is checked
         (no registry reads against a server that is still starting); one
         remote registry connection per status check; ntoskrnl.exe read
         only as fallback; one rule for IP addresses and short/full names;
         localhost / 127.0.0.1 / ::1 also count as the admin host.
  2.2.0  Build check after the reboot: OS build read from the registry
         (CurrentBuild.UBR) and compared with -ExpectedBuildsPath or with
         the newest build of the same Windows version in the run. Report
         columns OsName, BuildCheck, ExpectedBuild, BuildAttention.
         BEHIND = ATTENTION REQUIRED.
  2.1.1  Live run refuses to start if the admin host is in the CSV.
         SQL_AG servers given as IP addresses are rejected at CSV load.
         IPv6 addresses no longer get the domain suffix.
         Dry run now also shows the F5 restore step.
  2.1.0  Sanitized debug logging: run folder, debug bundle, alias map, leak
         check, -LogLevel, timelines, event log extracts, SQL / cluster
         diagnostics, full error details, exit codes 0/1/2/3.
  before SQL Server Always On maintenance waves (SQL_AG).
         Parameters instead of editing the script: dry run by default,
         -Live + typed REBOOT, -Force, -RebootAll. English comments,
         PowerShell 5.1.
