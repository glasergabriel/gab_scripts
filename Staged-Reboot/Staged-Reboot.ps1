# Staged-Reboot.ps1 - version 2.31.1   (keep in sync with $ScriptVersion below)

<#
.SYNOPSIS
    Staged, verified reboot of servers in waves, with F5 drain and SQL Always On
    maintenance support, and detailed SANITIZED debug logging.

.DESCRIPTION
    SAFE BY DEFAULT: without -Live the script only simulates (DRY-RUN) and
    changes nothing on any server. A live run needs -Live AND typing REBOOT
    at the confirmation prompt (or -Force for unattended/scheduled runs).

    Wave types (by wave name in the CSV):
      * normal          - all servers of the wave rebooted together.
      * ...F5_Drain...  - one node at a time: IsAlive.aspx renamed in every
                          listed site folder (-F5FoldersFile), reboot,
                          warm-up checks, IsAlive.aspx renamed back.
      * ...SQL_AG...    - one node at a time: AG health gate, fail over AGs
                          this node is primary for, pause + drain the cluster
                          node, reboot, resume the node, wait until every AG
                          is HEALTHY again before the next node. At the end
                          of Stage 2 every AG the run moved is failed back
                          to the node it was primary on before the run. A
                          SQL error skips the node (or, after a change on
                          it, all further SQL_AG nodes and the fail back);
                          the other waves still run.

    Output of every run (<RunId> = yyyy-MM-dd_HHmmss, <Mode> = DRYRUN or LIVE,
    <Csv> = CSV file name without .csv):
      <OutputDir>\StagedReboot_<RunId>_<Mode>_<Csv>\
        debug_bundle\              SANITIZED - safe to take off the network
          run.log                  human-readable log (detail per -LogLevel)
          events.jsonl             the same events, one JSON object per line
          summary_report.csv       per-server report with timings
          summary_report.html      the same as a readable page (aliases only)
          sanitizer_check.txt      result of the leak check over the files
        LOCAL_ONLY_real_names\     REAL NAMES - keep it on this host
          alias_map.csv            alias -> real name (SRV-01 = ...)
          Reboot_Summary_Report.csv
          Reboot_Summary_Report.html  readable report page with real names
      <OutputDir>\StagedReboot_<RunId>_<Mode>_<Csv>_debug_bundle.zip
        debug_bundle zipped. Only created when the leak check is clean.

    Sanitizing: in the bundle every server, host, cluster node, cluster,
    cluster role, AG and SQL instance name is replaced by a stable alias
    (SRV-01, HOST-01, CLU-01, ROLE-01, AG-01, SRV-01\INST-01), IP addresses by
    <ip4>/<ip6>, the AD domain by <domain>, SIDs by <sid>, the admin host by
    ADMINHOST and the running account by ACCOUNT. The console shows real names.

.PARAMETER CsvPath
    MANDATORY. CSV with columns: servername, wave. Optional columns:
    sqlinstance (only for SQL_AG waves when the SQL instance is not the
    default instance on the server, e.g. SQL01\PROD);
    services (app check: services that must run after the reboot, names
    separated by |, e.g. W3SVC|MyAppSvc; "none" = no service check; default
    W3SVC if installed for F5_Drain waves, nothing for the others);
    checkurl (app check: a URL that must answer after the reboot, e.g.
    http://web01/health - 2xx, 3xx, 401 or 403 count as up).

.PARAMETER Live
    Actually drain, fail over and reboot. Without it: dry run.

.PARAMETER RebootAll
    Reboot every server in the CSV. Without it, only servers flagged as
    pending reboot are rebooted.

.PARAMETER Force
    Unattended run (scheduled tasks): with -Live, skips the REBOOT
    confirmation. In every run, the HTML report is not opened at the end.
    Without -Force, an interactive run opens the local HTML report (real
    names) in the default browser when it finishes.

.PARAMETER ExpectedBuildsPath
    Optional CSV with the OS build every Windows version must have after this
    month's updates. Columns: os, build. Example rows:
        Windows Server 2019,17763.6414
        Windows Server 2022,20348.2762
    "build" is CurrentBuild.UBR as winver shows it (10.0. prefix optional);
    the os column is only a label - servers are matched by build number.
    A server below its expected build is reported BEHIND.
    When left out: ExpectedBuildsPath from Staged-Reboot.settings.psd1, else
    expected_builds.csv in the script's own folder if it exists (write it
    with Update-ExpectedBuilds.ps1). A file older than 35
    days gets a WARN line. With no file at all, every server is compared
    with the newest build of the same Windows version found in this run
    (catches servers left behind, but not a month where all of them missed
    the update).

.PARAMETER SqlCredential
    Domain account for the SQL connections (SQL_AG waves) when it is not the
    logged-on user, e.g. -SqlCredential DOMAIN\sqluser (asks for the
    password). Works like "runas /netonly": only the SQL connections use
    this account (Windows authentication, Kerberos or NTLM). The cluster
    cmdlets, the server checks and the reboots still use the logged-on user.
    The password is checked once at the start when this host's domain can
    check it; otherwise a wrong password shows at the first SQL connection.
    The account needs NO Windows rights (not admin, no logon right on any
    server or on this host): only a SQL login with the GRANTs in NOTES.

.PARAMETER SqlCredentialFile
    The same account from a file, for scheduled runs (-Force). Create it
    while logged on as the account that will run the script, on this host:
        Get-Credential DOMAIN\sqluser | Export-Clixml C:\Scripts\stage-reboot\sql.cred
    The password in the file is encrypted with Windows DPAPI: only that
    Windows user on this computer can read it.
    Password handling: kept as a SecureString, never written to the console,
    the logs, the reports or the debug bundle (the account name is replaced
    by SQLACCOUNT there). There is no parameter for a plain-text password.
    It is copied to unmanaged memory only for the Windows logon call and
    that memory is zeroed right after. After one rejected logon the account
    is not tried again in the run, so a wrong password cannot lock it out.

.PARAMETER DomainSuffix
    AD DNS domain added to short server names in the CSV (app-01 ->
    app-01.corp.example). Also masked as <domain> in the debug bundle.
    When left out, it is read from Staged-Reboot.settings.psd1 in the
    script's own folder - a LOCAL file, not in git (the repository is
    public), e.g.:
        @{ DomainSuffix = '.corp.example' }
    See Staged-Reboot.settings.example.psd1. With neither, short names are
    used as they are and the domain is not masked (WARN at the start).

.PARAMETER InstallOnly
    Install this month's update on servers SCCM does not patch: no SCCM
    client, the SCCM install of the update failed, or SCCM lists no missing
    update for a server that is behind (the update is not deployed to it).
    A server for which SCCM lists any update (waiting, available, pending
    reboot) is left to SCCM. NO reboots - the
    normal run reboots them later. Needs the expected builds file with the
    update files from SCCM (Update-ExpectedBuilds.ps1 1.7.0 or newer, column
    files). Only servers whose build is behind the expected build and that
    have no update waiting for a reboot. Without -Live: dry run (shows who
    would get it). With -Live: type INSTALL, or -Force.

.PARAMETER PowerCycle
    VMware: power-cycle these servers (names from the CSV, comma list)
    instead of restarting Windows: guest shutdown through VMware Tools, wait
    until vCenter reports PoweredOff, power on. For VMware changes that only
    apply at a power-on (VM hardware compatibility, Secure Boot certificates
    of Broadcom KB 423893, EVC). A picked server gets it even without a
    pending reboot. Never a hard power-off. A server that cannot be
    power-cycled (VM not found, not on, VMware Tools not running) is skipped,
    not rebooted the normal way. Needs -VCenter. Readme section 6e.

.PARAMETER PowerCycleAll
    The same for every server in the CSV.

.PARAMETER PowerCycleThenRestart
    With -PowerCycle / -PowerCycleAll: once the boot after the power-on is
    verified, restart Windows once more (shutdown /r) and verify that boot
    too, before the app check, the SQL resume and the F5 restore. For the
    Secure Boot Platform Key of Broadcom KB 423893: the power-on loads the new
    VM firmware, the VMware Tools driver applies the key during the restart.
    Readme section 6e.

.PARAMETER VCenter
    vCenter server(s) of the VMs (comma list). Signed in as the account
    running the script (no stored password), unless -VCenterCredentialFile
    is given. PowerCLI must be installed.

.PARAMETER VCenterCredentialFile
    The vCenter account for the power cycle, from a file, when vCenter does
    not accept the Windows sign-in of the account that runs the script
    ("Could not determine user name and/or password"). Save it once with
    New-CredentialFile.ps1 as the account that runs the script, on this
    host (-RunAs <gMSA> for a gMSA). Encrypted with Windows DPAPI: only that
    Windows user on this computer can read it. The password stays a
    SecureString; the account name shows as VCACCOUNT in the debug bundle.
    Readme section 6e.

.PARAMETER PowerOffTimeoutMinutes
    Max wait for PoweredOff after the guest shutdown. Default 30 (5-120).

.PARAMETER PhysicalRebootTimeoutMinutes
    Max wait for the reboot of a physical server, or of one whose hardware
    could not be read in the pre-check (VMs use -RebootTimeoutMinutes).
    Default 40 (5-240); never shorter than -RebootTimeoutMinutes. A wave
    waits as long as its slowest server may need. Readme section 6g.

.PARAMETER LogLevel
    Detail written to the debug bundle (the console always shows Info):
      Info  - same lines as the console
      Debug - + every step with timings, server/SQL/cluster diagnostics,
              event log extracts, full exception details
      Trace - + every poll, every SQL query and result row (default)

.NOTES
    Exit codes: 0 success | 1 aborted before any change (not confirmed,
    prerequisites missing) | 2 unexpected fatal error | 3 finished but
    ATTENTION REQUIRED (see the summary).

    -Debug (common parameter): at the end the debug bundle files are mailed
    as separate attachments (no zip), only when the leak check is CLEAN.
    Settings in Staged-Reboot.settings.psd1: MailSmtpServer, MailFrom,
    MailTo, optional MailPort (25) and MailUseSsl.

    Run lock: a LIVE run writes C:\ProgramData\Staged-Reboot\run.lock on
    every server it reaches and removes it at the end. Another run skips a
    server with a fresh marker of a different run (stale after 6 hours).

    SCCM: a server whose SCCM client is downloading/installing/verifying an
    update is not rebooted in its wave; after the last wave the script waits
    up to 30 min for SCCM, then reboots it with its wave's rules, or skips it.

    -InstallOnly: copies the update files (.msu/.cab from the SCCM package
    source) to C:\Windows\StagedReboot-Install\<KB> on the server
    (needs 3x their size + 2 GB free on C:), starts DISM /Add-Package
    /NoRestart there (WMI/DCOM, else WinRM), waits up to 90 min for all
    servers, then deletes the copied files (dism.txt / dism_full.log stay).

    App check: after a confirmed reboot the script waits up to 10 min until
    the server's services run and its URL answers (CSV columns services,
    checkurl; F5_Drain default W3SVC if installed). An F5 node that fails
    stays out of the pool and the rest of its wave is skipped; in a
    parallel wave a failure is ATTENTION and the run goes on.

    Pre-flight: every run probes TCP 445, 135, 5985 (and the SQL port for
    SQL_AG) on all servers, the F5 IsAlive folders and the app check, and logs
    an [Access] line per server. In a DRY RUN the blockers (SMB or SQL port
    closed, status not readable, F5 not drainable, app already failing)
    are ATTENTION (exit code 3): run the dry run the day before a live run.

    Scheduled runs without a stored password: Install-StagedRebootTask.ps1
    (gMSA + scheduled task), see readme.txt section 6a.

    SQL_AG waves additionally need, on the host running this script:
      * FailoverClusters PowerShell module (RSAT: Failover Clustering Tools)
      * Network: TCP 1433 (or the instance port; UDP 1434 for named
        instances) and RPC (TCP 135 + dynamic ports) to the SQL nodes
    and for the account running it:
      * Cluster: full control on the cluster (local Administrators on the
        nodes have it by default)
    and for the SQL account (the running account, or -SqlCredential):
      * SQL (on EVERY replica, no sysadmin needed):
          GRANT VIEW SERVER STATE TO [DOMAIN\account];
          GRANT VIEW ANY DEFINITION TO [DOMAIN\account];
          GRANT ALTER ANY AVAILABILITY GROUP TO [DOMAIN\account];
            (or per AG: GRANT ALTER ON AVAILABILITY GROUP::[AGName] TO ...)

.EXAMPLE
    .\Staged-Reboot.ps1 -CsvPath C:\Scripts\stage-reboot\msite_waves.csv
    Dry run. Nothing is changed (SQL and cluster state is read and the
    planned failovers are logged).

.EXAMPLE
    .\Staged-Reboot.ps1 -CsvPath C:\Scripts\stage-reboot\msite_waves.csv -Live -RebootAll
    Live run, reboots every server. Asks you to type REBOOT first.

.EXAMPLE
    .\Staged-Reboot.ps1 -CsvPath C:\Scripts\stage-reboot\msite_waves.csv -Live
    Live run, only servers with a pending reboot. Asks you to type REBOOT first.

.EXAMPLE
    powershell.exe -NoProfile -File C:\Scripts\stage-reboot\Staged-Reboot.ps1 -CsvPath C:\Scripts\stage-reboot\msite_waves.csv -Live -RebootAll -Force
    Unattended live run (scheduled task). No prompt.

.EXAMPLE
    .\Staged-Reboot.ps1 -CsvPath C:\Scripts\stage-reboot\mdev_waves.csv -SqlCredential DOMAIN\sqluser
    Dry run; SQL connections use DOMAIN\sqluser (asks for its password).

.EXAMPLE
    .\Staged-Reboot.ps1 -CsvPath C:\Scripts\stage-reboot\msite_waves.csv -InstallOnly -Live
    Installs this month's update (no reboot) on the servers without a working
    SCCM client. Asks you to type INSTALL first. Run the normal reboot run later.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, HelpMessage = 'Path to the waves CSV (columns: servername, wave [, sqlinstance])')]
    [ValidateScript({ if (Test-Path -LiteralPath $_ -PathType Leaf) { $true } else { throw "CSV file not found: $_" } })]
    [string]$CsvPath,

    [switch]$Live,
    [switch]$RebootAll,
    [switch]$Force,

    [string]$DomainSuffix,                                         # default: Staged-Reboot.settings.psd1 (leading dot optional)
    [string]$OutputDir = '',                                       # default: the logs folder next to this script (set below)


    [ValidateRange(5, 240)]  [int]$RebootTimeoutMinutes   = 30,   # max wait for a wave (or one serial node) to come back rebooted
    [ValidateRange(5, 240)]  [int]$PhysicalRebootTimeoutMinutes = 40, # the same for physical servers / hardware not known (slow boot)
    [ValidateRange(0, 3600)] [int]$F5DrainSeconds         = 450,  # wait after taking the node's sites out of the pool, before the reboot
    [ValidateRange(0, 600)]  [int]$F5MonitorSettleSeconds = 60,   # wait after putting them back, before the next node

    # F5 drain over IsAlive folders (readme section 6f): one folder per line under
    # \\<server>\C$\inetpub (TargetFolders.txt format). Warm-up before the restore,
    # run ON the server over WinRM: the exe, then every URL (Urls.txt format,
    # localhost -> server name) and http://localhost:<port>/health-check must answer 200.
    [string]$F5FoldersFile,
    [string]$F5AliveFile   = 'IsAlive.aspx',                       # F5 monitor file in each folder
    [string]$F5DrainedFile = 'IsAliveFalse.aspx',                  # its name while the node is out of the pool
    [string]$F5WarmUrlsFile,
    [string[]]$F5HealthPorts,                                      # comma lists are fine
    [string]$F5WakeUpExe,                                          # local path on the servers
    [string]$F5WakeUpArgs,
    # IsAlive folders that are backup copies: an IsAlive.aspx in an unlisted
    # folder whose name (any level) matches is never renamed and does not skip
    # the server - a warning names it. '' = no exception list.
    [string[]]$F5IgnoreFolders = @('*Copy*', '*Backup*'),
    [ValidateRange(5, 480)]  [int]$SqlSyncTimeoutMinutes  = 30,   # max wait for all AGs to be HEALTHY after a SQL node returns
    [ValidateRange(1, 120)]  [int]$ClusterDrainTimeoutMinutes = 10, # max wait for a paused SQL cluster node to drain its roles

    # Optional CSV with the build every OS must reach this month (columns: os, build - e.g. Windows Server 2022,20348.2762).
    # Without it every server is compared with the newest build of the same OS seen in this run.
    [ValidateScript({ if (Test-Path -LiteralPath $_ -PathType Leaf) { $true } else { throw "Expected builds file not found: $_" } })]
    [string]$ExpectedBuildsPath,

    # Domain account for the SQL connections only (like runas /netonly). Default: the logged-on user.
    [System.Management.Automation.PSCredential]
    [System.Management.Automation.Credential()]
    $SqlCredential = [System.Management.Automation.PSCredential]::Empty,

    # The same from a file written with Get-Credential | Export-Clixml (scheduled runs).
    [ValidateScript({ if (Test-Path -LiteralPath $_ -PathType Leaf) { $true } else { throw "SQL credential file not found: $_" } })]
    [string]$SqlCredentialFile,

    [ValidateSet('Info', 'Debug', 'Trace')] [string]$LogLevel = 'Trace',

    # Install this month's update (files from SCCM, see Update-ExpectedBuilds.ps1)
    # on servers SCCM does not patch. No reboots. Dry run without -Live.
    [switch]$InstallOnly,

    # VMware: power-cycle these servers instead of restarting Windows - guest
    # shutdown, wait for PoweredOff, power on (readme section 6e). Comma lists
    # are fine (one string through powershell.exe -File).
    [string[]]$PowerCycle,
    [switch]$PowerCycleAll,
    [switch]$PowerCycleThenRestart,                                # then one more Windows restart (KB 423893)
    [string[]]$VCenter,                                            # vCenter server(s) of those VMs
    # The vCenter account from a file (New-CredentialFile.ps1); without it the
    # Windows account running the script signs in.
    [ValidateScript({ if (Test-Path -LiteralPath $_ -PathType Leaf) { $true } else { throw "vCenter credential file not found: $_" } })]
    [string]$VCenterCredentialFile,
    [ValidateRange(5, 120)] [int]$PowerOffTimeoutMinutes = 30,
    [Alias('Report')]
    [switch]$SendReport      # max wait for PoweredOff after the guest shutdown
)

# -Report: send this run to InfraPortal (through Send-PortalReport.ps1)
if ($SendReport -and -not $env:PORTAL_REPORT_ACTIVE -and $MyInvocation.InvocationName -ne '.') {
    $PortalReport = @("$PSScriptRoot\..\Send-PortalReport.ps1", "$PSScriptRoot\Send-PortalReport.ps1") |
        Where-Object { $PSScriptRoot -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
    if ($PortalReport) {
        & $PortalReport -ScriptPath $PSCommandPath -Parameters $PSBoundParameters -Rest $args
        exit $LASTEXITCODE
    }
    Write-Warning '-Report: Send-PortalReport.ps1 is not next to this script or one folder up. Nothing is sent.'
}


# ==============================================================================
# PRODUCTION Staged Reboot & Verification Script for Target Servers
# - Stage 1: Pre-Check (baseline build, pending-reboot flags, boot time,
#            recent boot/shutdown events, SQL AG + cluster state)
# - Stage 2: Staged Wave Execution (waves from the CSV, natural sort order)
#            * Normal waves: reboot all servers, then wait until EVERY server
#              has really rebooted (boot time changed), then next wave.
#            * "F5_Drain" waves: ONE NODE AT A TIME
#              drain (IsAlive folders) -> reboot -> confirm reboot -> app
#              check + warm-up -> restore IsAlive -> let the F5 monitor
#              settle -> next node.
#            * "SQL_AG" waves: ONE NODE AT A TIME
#              AG health gate (all AGs HEALTHY, other cluster nodes Up) ->
#              fail over AGs this node is primary for (ALTER AVAILABILITY
#              GROUP ... FAILOVER on a synchronized secondary) -> pause +
#              drain the cluster node -> reboot -> confirm reboot -> resume
#              the cluster node (no failback) -> wait until all AGs HEALTHY
#              -> next node. A SQL error before anything was changed on a
#              node skips that node; an error after a change (failover, pause,
#              reboot) stops all further SQL_AG work in the run, so no second
#              SQL node is touched while something is degraded. The other
#              (non-SQL_AG) waves continue in both cases.
# - Stage 3: Post-Check & CSV report (always runs, even if Stage 2 aborted)
#            + build check: OS build (CurrentBuild.UBR) of every server vs the
#              expected builds file (-ExpectedBuildsPath) or, without it, the
#              newest build of the same Windows version in this run
#              -> OK / BEHIND (BEHIND = ATTENTION REQUIRED)
#            Before each reboot: run lock (another run on the server ->
#            skipped) and SCCM check (installing -> deferred to after the
#            last wave, still installing after 30 min -> skipped).
#            -InstallOnly replaces Stage 2: no waves, no reboots - DISM
#            installs this month's update (files from SCCM) on servers
#            with no SCCM client or a failed SCCM install, all at once.
#            App check after each confirmed reboot (services / URL from the
#            CSV); an F5 node that fails it stays out of the pool and the
#            rest of its wave is skipped.
#            Stage 1 also probes the ports (445/135/5985/SQL), the F5 health
#            file and the app check: in a dry run the blockers are ATTENTION
#            (pre-flight check).
# - Stage 4: Console / log summary
# - Final  : alias map, sanitizer leak check, debug bundle zip (always runs)
#
# Requirements on the targets:
# - Admin share (C$) and IPC$ reachable over TCP 445 with the caller's Kerberos SSO
# - One of, tried in this order: Remote Registry service running, PowerShell
#   remoting (WinRM, TCP 5985), or WMI over DCOM (TCP 135 + dynamic RPC ports):
#   OS build and pending-reboot flags. If all fail the flag is reported as
#   "Unknown" instead of a false "False"
# - Optional: RPC to the Event Log service (exact boot time, events in the log)
# - SQL_AG waves: see Get-Help .\Staged-Reboot.ps1 -Full (NOTES)
#
# Keep this file pure ASCII (or save it as UTF-8 with BOM) when editing it:
# Windows PowerShell 5.1 reads BOM-less files as ANSI.
# ==============================================================================
$ErrorActionPreference = "Continue"     # native exes (net/shutdown) + 2>&1 must not throw in 5.1
$ProgressPreference    = "SilentlyContinue"
$ConfirmPreference     = "None"
# Newest error from BEFORE this run (the console's own history, e.g. other
# commands with real names typed into this window): the end-of-run error list
# stops at this record, so only this run's errors reach the debug log.
$ErrorMarker = if ($Error.Count -gt 0) { $Error[0] } else { $null }

$ScriptVersion = '2.31.1'

# >>> EXECUTION SETTINGS (from parameters - see Get-Help .\Staged-Reboot.ps1 -Full) <<<
$DryRun         = -not $Live           # no -Live = simulate only, NOTHING is changed on servers
$ForceRebootAll = [bool]$RebootAll     # no -RebootAll = only servers flagged as pending reboot
# Local settings file next to the script (kept out of git - the repository is
# public): DomainSuffix (when -DomainSuffix is not given) and the mail settings
# for -Debug.
$SettingsPath  = Join-Path $PSScriptRoot 'Staged-Reboot.settings.psd1'
$LocalSettings = @{}
if (Test-Path -LiteralPath $SettingsPath -PathType Leaf) {
    try { $LocalSettings = Import-PowerShellDataFile -LiteralPath $SettingsPath -ErrorAction Stop }
    catch {
        Write-Host "Settings file $SettingsPath could not be read: $($_.Exception.Message) Nothing was changed." -ForegroundColor Red
        exit 1
    }
}
$globalHelper = Join-Path $PSScriptRoot '..\Common\Get-GlobalSettings.ps1'
if (Test-Path -LiteralPath $globalHelper) { . $globalHelper; $LocalSettings = Add-GlobalSettings $LocalSettings }
$DomainSuffixSource = 'parameter'
if (-not $PSBoundParameters.ContainsKey('DomainSuffix')) {
    $DomainSuffixSource = 'none'
    if ($LocalSettings.DomainSuffix) { $DomainSuffix = [string]$LocalSettings.DomainSuffix; $DomainSuffixSource = 'settings file' }
}
# -Debug (common parameter): mail the debug files at the end (Send-DebugMail).
# PowerShell 5.1 turns -Debug into DebugPreference 'Inquire', which would stop
# at every Write-Debug of a module and wait for a key - fatal in a scheduled
# task - so it is set back to SilentlyContinue.
$MailDebug = $PSBoundParameters.ContainsKey('Debug') -and [bool]$PSBoundParameters['Debug']
$ScriptBound = $PSBoundParameters   # for Format-CommandLine (log and run mail subject)
if ($MailDebug) { $DebugPreference = 'SilentlyContinue' }
$DomainSuffix   = "$DomainSuffix".Trim()
if ($DomainSuffix -and -not $DomainSuffix.StartsWith('.')) { $DomainSuffix = ".$DomainSuffix" }
$DomainCore     = $DomainSuffix.TrimStart('.')

# Fixed internal settings
$ShutdownGraceSeconds      = 60        # wait after shutdown before the first poll
$PollIntervalSeconds       = 15
$PollTimeoutSeconds        = 30        # reboot wait: a check not answered by then is given up (the next one starts)
$BootStableSeconds         = 60        # reboot wait: the new boot time must still be the same this long after it was first seen
$WaitProgressSeconds       = 60        # reboot wait: a "still waiting" line per server this often (DEBUG)
$ParallelChecks            = 10        # Stage 1 and Stage 3: servers checked at once (1 = one after another)
$PostCheckWaitMinutes      = 10        # post-check: max wait for servers rebooted in this run to answer again
$ClockSkewToleranceMinutes = 5         # allowed clock difference between this host and the targets
$ShutdownReason            = 'p:2:17'  # Planned / Operating System: Hot fix (Shutdown Event Tracker)
$ShutdownComment           = 'Staged patch reboot (wave controller)'
$F5WaveTag                 = '*F5_Drain*'
$SqlWaveTag                = '*SQL_AG*'
$ClusterModuleOk           = $false    # set after the CSV is loaded, only if SQL_AG waves exist
$SqlIdentity               = $null     # network-only logon of -SqlCredential (Initialize-SqlCredential)
$SqlCredBlocked            = $null     # set after the SQL account was rejected once (no more tries)
$SqlStopReason             = $null     # set when SQL_AG work is stopped: no further SQL_AG node is touched
$SqlDisabled               = $null     # set when the SQL account cannot be used at all: no SQL query is sent
$ClusterLayoutProblems     = @()       # Test-SqlClusterLayout results (end of Stage 1)
$ClusterSkip               = @{}       # Server -> reason: not rebooted in this run (SQL cluster check)
$PowerCycleSet             = @{}       # Server -> $true: power-cycled through vCenter instead of rebooted (-PowerCycle)
$PowerCycleSkip            = @{}       # Server -> reason: picked for a power cycle that cannot be done (not restarted at all)
$F5Skip                    = @{}       # Server -> reason: F5_Drain server that cannot be drained (not rebooted at all)
$VmBySrv                   = @{}       # Server -> VM of a picked server (Get-VmInfo)
$VCenterList               = @()       # -VCenter, split
$PowerOffTimeoutSeconds    = $PowerOffTimeoutMinutes * 60   # max wait for PoweredOff after the guest shutdown
$VmPollSeconds             = 10
$VCenterConnected          = $false    # Connect-VCenter succeeded: Disconnect-VCenter at the end
$FailBacks                 = [ordered]@{}   # AG -> where it was primary before this run moved it (Add-FailBack)
$LockRelPath               = 'C$\ProgramData\Staged-Reboot\run.lock'   # run lock marker, under \\<server>\
$LockStaleHours            = 6         # a marker not refreshed for this long belongs to a dead run
$LocksHeld                 = @{}       # Server -> marker path this run wrote (removed at the end)
$LockRefreshMinutes        = 15        # this run's markers are rewritten at most this often
$LocksRefreshedAt          = [datetime]::MinValue
$SqlSkipActions            = @('Skipped (SQL error)', 'Skipped (SQL_AG stopped)', 'Skipped (SQL cluster check)')
$SccmSkipActions           = @('Skipped (SCCM busy)', 'Deferred (SCCM busy)')
$InstallBadPattern         = '^Install (FAILED|not applicable|still running)'
$FailBackBadPattern        = 'NOT failed back|FAILED:'   # FailBack column: an AG left on the other node
$SccmBusyWaitMinutes       = 30        # after the last wave: max wait for SCCM installs to finish
$SccmPollSeconds           = 60
$SccmDeferred              = New-Object System.Collections.Generic.List[string]   # servers SCCM was busy on
$InstallRelDir             = 'C$\Windows\StagedReboot-Install'   # -InstallOnly (only admins can create folders in C:\Windows; in C:\Windows\Temp any user could pre-create it and change install.cmd): update files + logs, under \\<server>\
$InstallTimeoutMinutes     = 90        # -InstallOnly: max wait for DISM on all servers
$InstallPollSeconds        = 30
$AppCheckMinutes           = 10        # app check after a reboot: max wait for services / URL
$AppCheckPollSeconds       = 15
$ProbePorts                = @(       # pre-check access probe (every server); SQL port added for SQL_AG
    [PSCustomObject]@{ Port = 445;  Name = 'SMB' }
    [PSCustomObject]@{ Port = 135;  Name = 'RPC' }
    [PSCustomObject]@{ Port = 5985; Name = 'WinRM' }
)
$AccessProblems            = New-Object System.Collections.Generic.List[string]   # pre-flight blockers (ATTENTION in a dry run)
$RunCompleted              = $false
$ExitCode                  = 0

# ------------------------------------------------------------------------------
# Run folders: everything for one run lives in its own folder
# ------------------------------------------------------------------------------
$RunStart  = Get-Date
$RunWatch  = [System.Diagnostics.Stopwatch]::StartNew()
$RunId     = $RunStart.ToString('yyyy-MM-dd_HHmmss')
# Folder name also says the mode and which CSV ran, e.g.
# StagedReboot_2026-12-03_171149_DRYRUN_mdev_waves (time first, so folders sort by date)
$RunMode   = if ($Live) { 'LIVE' } else { 'DRYRUN' }
if ($InstallOnly) { $RunMode += '_INSTALL' }
$CsvTag    = ([IO.Path]::GetFileNameWithoutExtension($CsvPath) -replace '[^A-Za-z0-9_.-]', '_')
if ($CsvTag.Length -gt 40) { $CsvTag = $CsvTag.Substring(0, 40) }
$RunName   = "StagedReboot_${RunId}_${RunMode}_$CsvTag"
# Default output: <folder of this script>\logs. Not set in param(): with
# powershell.exe -File, $PSScriptRoot can be empty there on 5.1.
if (-not $OutputDir) { $OutputDir = Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) 'logs' }
$OutputDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDir)
$RunDir    = Join-Path $OutputDir $RunName
$LocalDir  = Join-Path $RunDir 'LOCAL_ONLY_real_names'
$BundleDir = Join-Path $RunDir 'debug_bundle'
$BundleZip = Join-Path $OutputDir "${RunName}_debug_bundle.zip"

$LogPath          = Join-Path $BundleDir 'run.log'
$EventPath        = Join-Path $BundleDir 'events.jsonl'
$BundleReportPath = Join-Path $BundleDir 'summary_report.csv'
$LeakReportPath   = Join-Path $BundleDir 'sanitizer_check.txt'
$ReportPath       = Join-Path $LocalDir 'Reboot_Summary_Report.csv'
$HtmlReportPath   = Join-Path $LocalDir 'Reboot_Summary_Report.html'
$BundleHtmlPath   = Join-Path $BundleDir 'summary_report.html'
$AliasMapPath     = Join-Path $LocalDir 'alias_map.csv'

foreach ($Dir in @($OutputDir, $RunDir, $LocalDir, $BundleDir)) {
    if (-not (Test-Path -LiteralPath $Dir)) { New-Item -Path $Dir -ItemType Directory -Force | Out-Null }
}
$LogEncoding = New-Object System.Text.UTF8Encoding($true)   # BOM once at file creation, so Notepad shows non-ASCII OS messages

# ==============================================================================
# ALIAS REGISTRY
# Every real name gets a stable alias. Only aliases reach the debug bundle;
# the alias -> real name map goes to LOCAL_ONLY_real_names\alias_map.csv.
# ==============================================================================
$AliasByName    = @{}                                                # real name (case-insensitive) -> alias
$AliasRows      = New-Object System.Collections.Generic.List[object] # for alias_map.csv
$AliasCounter   = @{}                                                # kind -> last number used
$InstAliases    = @{}                                                # SQL instance name -> INST-nn
$AliasRegex     = $null
$AliasDirty     = $false
$AliasEvaluator = [System.Text.RegularExpressions.MatchEvaluator] { param($M) $AliasByName[$M.Value] }

function New-AliasName {
    param([string]$Kind)
    $N = 1 + [int]$AliasCounter[$Kind]
    $AliasCounter[$Kind] = $N
    return ('{0}-{1:00}' -f $Kind, $N)
}

# Registers one exact name. Returns the alias (existing or new).
function Register-Alias {
    param([string]$Name, [string]$Kind, [string]$Alias)
    if (-not $Name) { return $null }
    $Name = $Name.Trim()
    if ($Name.Length -lt 2) { return $null }
    if ($AliasByName.ContainsKey($Name)) { return $AliasByName[$Name] }
    if (-not $Alias) { $Alias = New-AliasName $Kind }
    $AliasByName[$Name] = $Alias
    $AliasRows.Add([PSCustomObject]@{ Alias = $Alias; Kind = $Kind; RealName = $Name })
    $script:AliasDirty = $true
    return $Alias
}

# ------------------------------------------------------------------------------
# Host name rules (used everywhere a host name is handled)
# ------------------------------------------------------------------------------
function Test-IsIpAddress {
    param([string]$Name)
    return ($Name -match '^[\d.]+$' -or $Name -match ':')
}

# Short names get the domain suffix; FQDNs and IP addresses stay as given.
function ConvertTo-Fqdn {
    param([string]$Name)
    if (-not $DomainSuffix -or $Name -like '*.*' -or (Test-IsIpAddress $Name)) { return $Name }
    return "$Name$DomainSuffix"
}

function Get-ShortName {
    param([string]$Name)
    return ($Name -split '\.')[0]
}

# Registers a host under its given, short and FQDN form (all -> one alias).
function Register-HostAlias {
    param([string]$Name, [string]$Kind = 'HOST', [string]$Alias)
    if (-not $Name) { return $null }
    $Name = $Name.Trim().TrimEnd('.')
    if (Test-IsIpAddress $Name) { return $null }   # IP addresses are pattern-scrubbed
    $Short = Get-ShortName $Name
    $Forms = @($Name, $Short, (ConvertTo-Fqdn $Name)) | Select-Object -Unique
    if (-not $Alias) {
        foreach ($F in $Forms) { if ($AliasByName.ContainsKey($F)) { $Alias = $AliasByName[$F]; break } }
    }
    if (-not $Alias) { $Alias = New-AliasName $Kind }
    foreach ($F in $Forms) { $null = Register-Alias -Name $F -Kind $Kind -Alias $Alias }
    # NetBIOS form: Windows cuts a computer name to 15 characters, and event log
    # messages and cluster node names use that form. Not used for the lookup
    # above (two hosts can share the first 15 characters); a form that is
    # already taken keeps its first alias.
    if ($Short.Length -gt 15) { $null = Register-Alias -Name $Short.Substring(0, 15) -Kind $Kind -Alias $Alias }
    return $Alias
}

# SQL names are HOST or HOST\INSTANCE. Instance names are only replaced in the
# HOST\INSTANCE form (a bare instance name like "SQL" is too generic).
function Register-SqlName {
    param([string]$Name)
    if (-not $Name) { return }
    $HostPart, $InstPart = $Name.Trim() -split '\\', 2
    $HostAlias = Register-HostAlias -Name $HostPart
    if (-not $InstPart -or -not $HostAlias) { return }
    if (-not $InstAliases.ContainsKey($InstPart)) {
        $InstAliases[$InstPart] = if ($InstPart -eq 'MSSQLSERVER') { 'MSSQLSERVER' } else { New-AliasName 'INST' }
    }
    foreach ($H in @($HostPart, (Get-ShortName $HostPart), (ConvertTo-Fqdn $HostPart)) | Select-Object -Unique) {
        $null = Register-Alias -Name "$H\$InstPart" -Kind 'INST' -Alias "$HostAlias\$($InstAliases[$InstPart])"
    }
}

function Update-AliasRegex {
    $Names = @($AliasByName.Keys | Sort-Object -Property Length -Descending | ForEach-Object { [regex]::Escape($_) })
    if ($Names.Count -gt 0) {
        # A name only matches as a whole token: letters, digits and '-' may not touch it
        $Pattern = '(?<![A-Za-z0-9-])(?:' + ($Names -join '|') + ')(?![A-Za-z0-9-])'
        $script:AliasRegex = New-Object System.Text.RegularExpressions.Regex -ArgumentList $Pattern, ([System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    } else {
        $script:AliasRegex = $null
    }
    $script:AliasDirty = $false
}

# ------------------------------------------------------------------------------
# Sanitizer: discovers unknown host names (FQDNs in the domain, UNC hosts),
# replaces all registered names, then scrubs IPs, SIDs and the domain.
# ------------------------------------------------------------------------------
$Ipv4Regex   = New-Object regex '(?<!\d)(?<!\d\.)(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?!\d)(?!\.\d)'
$Ipv6Regex   = New-Object regex '(?i)(?<![0-9a-f:])(?:(?:[0-9a-f]{1,4}:){7}[0-9a-f]{1,4}|(?:[0-9a-f]{1,4}:){1,7}:(?:[0-9a-f]{1,4}(?::[0-9a-f]{1,4}){0,6})?)(?:%[0-9a-z]+)?(?![0-9a-z:])'
$SidRegex    = New-Object regex 'S-1-5-21(?:-\d+){3,4}'
$UncRegex    = New-Object regex '\\\\([A-Za-z0-9][A-Za-z0-9.-]*)'
$FqdnRegex   = $null
$DomainRegex = $null
if ($DomainCore) {
    $FqdnRegex   = New-Object regex ('(?i)(?<![A-Za-z0-9_.-])[A-Za-z0-9][A-Za-z0-9-]*(?:\.[A-Za-z0-9-]+)*\.' + [regex]::Escape($DomainCore) + '(?![A-Za-z0-9-])')
    $DomainRegex = New-Object regex ('(?i)' + [regex]::Escape($DomainCore))
}

function Protect-Text {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    if ($null -ne $FqdnRegex) {
        foreach ($M in $FqdnRegex.Matches($Text)) {
            if (-not $AliasByName.ContainsKey($M.Value)) { $null = Register-HostAlias -Name $M.Value }
        }
    }
    foreach ($M in $UncRegex.Matches($Text)) {
        $H = $M.Groups[1].Value
        if (-not (Test-IsIpAddress $H) -and -not $AliasByName.ContainsKey($H)) { $null = Register-HostAlias -Name $H }
    }
    if ($script:AliasDirty) { Update-AliasRegex }
    if ($null -ne $script:AliasRegex) { $Text = $script:AliasRegex.Replace($Text, $AliasEvaluator) }
    $Text = $Ipv4Regex.Replace($Text, '<ip4>')
    $Text = $Ipv6Regex.Replace($Text, '<ip6>')
    $Text = $SidRegex.Replace($Text, '<sid>')
    if ($null -ne $DomainRegex) { $Text = $DomainRegex.Replace($Text, '<domain>') }
    return $Text
}

# Converts any value to JSON-friendly data with every string sanitized.
function ConvertTo-SafeData {
    param($Value, [int]$Depth = 0)
    if ($null -eq $Value -or $Value -is [DBNull]) { return $null }
    if ($Depth -gt 6) { return (Protect-Text "$Value") }
    if ($Value -is [string]) { return (Protect-Text $Value) }
    if ($Value -is [datetime]) { return $Value.ToString('yyyy-MM-dd HH:mm:ss.fff') }
    if ($Value -is [timespan]) { return [math]::Round($Value.TotalSeconds, 3) }
    if ($Value -is [bool] -or $Value -is [int] -or $Value -is [long] -or $Value -is [double] -or
        $Value -is [decimal] -or $Value -is [byte] -or $Value -is [int16] -or $Value -is [single]) { return $Value }
    if ($Value -is [enum]) { return "$Value" }
    if ($Value -is [System.Data.DataRow]) {
        $D = [ordered]@{}
        foreach ($Col in $Value.Table.Columns) { $D[$Col.ColumnName] = ConvertTo-SafeData $Value[$Col] ($Depth + 1) }
        return $D
    }
    if ($Value -is [System.Collections.IDictionary]) {
        $D = [ordered]@{}
        foreach ($K in @($Value.Keys)) { $D[(Protect-Text "$K")] = ConvertTo-SafeData $Value[$K] ($Depth + 1) }
        return $D
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $L = New-Object System.Collections.Generic.List[object]
        foreach ($I in $Value) { $L.Add((ConvertTo-SafeData $I ($Depth + 1))) }
        return , $L.ToArray()
    }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $D = [ordered]@{}
        foreach ($P in $Value.PSObject.Properties) { $D[$P.Name] = ConvertTo-SafeData $P.Value ($Depth + 1) }
        return $D
    }
    return (Protect-Text "$Value")
}

# The admin host and the running account are never written in clear text
$null = Register-HostAlias -Name $env:COMPUTERNAME -Alias 'ADMINHOST'
if ($env:USERDOMAIN -and $env:USERNAME) { $null = Register-Alias -Name "$env:USERDOMAIN\$env:USERNAME" -Kind 'ACCOUNT' -Alias 'ACCOUNT' }
if ($env:USERNAME) { $null = Register-Alias -Name "Users\$env:USERNAME" -Kind 'ACCOUNT' -Alias 'Users\ACCOUNT' }
if ($env:USERPROFILE) { $null = Register-Alias -Name "Users\$(Split-Path -Path $env:USERPROFILE -Leaf)" -Kind 'ACCOUNT' -Alias 'Users\ACCOUNT' }

# The SQL account too, before the first log line: the command line can hold its
# name (a credential file named after the account).
function Register-SqlAccountName {
    param([string]$User)
    if (-not $User) { return }
    $null = Register-Alias -Name $User -Kind 'ACCOUNT' -Alias 'SQLACCOUNT'
    $Bare = ($User -replace '^[^\\]+\\', '') -replace '@.*$', ''
    if ($Bare.Length -ge 3) { $null = Register-Alias -Name $Bare -Kind 'ACCOUNT' -Alias 'SQLACCOUNT' }
}
if ($SqlCredentialFile) {
    # A file that cannot be read is reported by Initialize-SqlCredential
    try { Register-SqlAccountName (Import-Clixml -LiteralPath $SqlCredentialFile -ErrorAction Stop).UserName } catch {}
} elseif ($SqlCredential) {
    Register-SqlAccountName $SqlCredential.UserName
}

# ==============================================================================
# LOGGING
# Console: INFO/WARN/ERROR with REAL names (for the operator).
# Bundle : run.log + events.jsonl, level per -LogLevel, SANITIZED.
# Write-Host (never Write-Output), so log lines never leak into return values.
# ==============================================================================
$LevelRank      = @{ TRACE = 0; DEBUG = 1; INFO = 2; WARN = 3; ERROR = 4 }
$FileMinRank    = $LevelRank[$LogLevel]
$Ctx            = @{ Stage = 'INIT'; Wave = ''; Server = '' }   # where we are - added to every file line
$LogWriteErrors = 0

# Console view only (the log files keep one line per event): time without the
# date, the first part of a message on the main line, the remaining " | "
# fields packed onto indented lines that fit the console window.
$ConsoleWidth = 120
try { $ConsoleWidth = [Math]::Min(140, [Math]::Max(60, $Host.UI.RawUI.WindowSize.Width - 1)) } catch {}

# A click in a console window with QuickEdit on starts a selection ("Select"
# in the title bar). While it lasts Windows holds every write to that console,
# so the run stops at its next screen line - in a live run that can be in the
# middle of a SQL node's maintenance (seen: 7 minutes with a node paused).
# Switched off for the run and restored at the end (Complete-Run's caller).
# Only for a real console window: not ISE, not a scheduled or redirected run.
$ConsoleModeSaved = $null
function Disable-ConsoleQuickEdit {
    try {
        if ($Host.Name -ne 'ConsoleHost' -or -not [Environment]::UserInteractive -or [Console]::IsInputRedirected) { return }
        if (-not ('StagedRebootConsole' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class StagedRebootConsole {
    [DllImport("kernel32.dll", SetLastError = true)] public static extern IntPtr GetStdHandle(int nStdHandle);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);
}
'@
        }
        $Handle = [StagedRebootConsole]::GetStdHandle(-10)   # STD_INPUT_HANDLE
        $Mode   = [uint32]0
        if (-not [StagedRebootConsole]::GetConsoleMode($Handle, [ref]$Mode)) { return }
        if (($Mode -band 0x40) -eq 0) { return }             # ENABLE_QUICK_EDIT_MODE already off
        # ENABLE_EXTENDED_FLAGS (0x80) must be set, or the QuickEdit bit is ignored
        $New = [uint32]((([long]$Mode) -bor 0x80) -band (4294967295 - 0x40))
        if ([StagedRebootConsole]::SetConsoleMode($Handle, $New)) {
            $script:ConsoleModeSaved = $Mode
            Write-Log "Console QuickEdit switched off for this run: a click in the window can no longer pause it." 'DEBUG' -Code 'console.quickedit'
        }
    } catch {
        Write-Log "Console QuickEdit left as it is: $($_.Exception.Message)" 'DEBUG' -Code 'console.quickedit'
    }
}

function Restore-ConsoleQuickEdit {
    if ($null -eq $script:ConsoleModeSaved) { return }
    try { $null = [StagedRebootConsole]::SetConsoleMode([StagedRebootConsole]::GetStdHandle(-10), $script:ConsoleModeSaved) } catch {}
    $script:ConsoleModeSaved = $null
}

function Format-ConsoleLines {
    param([string]$Text, [string]$Prefix)
    $Lead   = $Text.Length - $Text.TrimStart().Length
    $Indent = ' ' * ($Prefix.Length + $Lead + 2)
    $Parts  = @($Text.TrimStart() -split ' \| ')
    $Lines  = New-Object System.Collections.Generic.List[string]

    # Main line: the first field (wrapped at spaces if it is too long)
    $Current = $Prefix + (' ' * $Lead)
    $Sep     = ''
    foreach ($Word in ($Parts[0] -split ' ')) {
        if ($Current.Length + $Sep.Length + $Word.Length -gt $ConsoleWidth -and $Current.Trim()) {
            $Lines.Add($Current); $Current = $Indent; $Sep = ''
        }
        $Current += $Sep + $Word
        $Sep = ' '
    }
    if ($Parts.Count -gt 1) { $Lines.Add($Current); $Current = $Indent }

    # Further fields: as many per indented line as fit, " | " between them
    for ($n = 1; $n -lt $Parts.Count; $n++) {
        $Part = $Parts[$n].Trim()
        $Sep  = if ($Current -eq $Indent) { '' } else { ' | ' }
        if ($Sep -and ($Current.Length + $Sep.Length + $Part.Length) -gt $ConsoleWidth) {
            $Lines.Add($Current); $Current = $Indent; $Sep = ''
        }
        foreach ($Word in ($Part -split ' ')) {
            if ($Current.Length + $Sep.Length + $Word.Length -gt $ConsoleWidth -and $Current -ne $Indent) {
                $Lines.Add($Current); $Current = $Indent; $Sep = ''
            }
            $Current += $Sep + $Word
            $Sep = ' '
        }
    }
    if ($Current.Trim()) { $Lines.Add($Current) }
    return ,$Lines
}

function Write-Log {
    param(
        [string]$Message,
        [ValidateSet('TRACE', 'DEBUG', 'INFO', 'WARN', 'ERROR')][string]$Level = 'INFO',
        [string]$Code = '',
        $Data = $null,
        $At = $null   # time the line was logged (a parallel check, written later)
    )
    $Now  = if ($At) { [datetime]$At } else { Get-Date }
    $Rank = $LevelRank[$Level]
    if ($Rank -ge 2) {
        # Console: HH:mm:ss, WARN/ERROR tagged and colored, stage headers set apart
        $Prefix = $Now.ToString('HH:mm:ss') + '  ' + $(switch ($Level) { 'WARN' { 'WARN  ' } 'ERROR' { 'ERROR ' } default { '' } })
        $Color  = switch ($Level) { 'WARN' { 'Yellow' } 'ERROR' { 'Red' } default { $null } }
        if ($Message -match '^=== ') {
            Write-Host ''
            if (-not $Color) { $Color = 'Cyan' }
        }
        foreach ($Line in (Format-ConsoleLines -Text $Message -Prefix $Prefix)) {
            if ($Color) { Write-Host $Line -ForegroundColor $Color } else { Write-Host $Line }
        }
    }
    if ($Rank -lt $FileMinRank) { return }
    try {
        $T         = $RunWatch.Elapsed.TotalSeconds - ((Get-Date) - $Now).TotalSeconds
        $Where     = (@($Ctx.Stage, $Ctx.Wave, $Ctx.Server) | Where-Object { $_ }) -join '/'
        $SafeMsg   = Protect-Text $Message
        $SafeWhere = Protect-Text $Where
        $SafeData  = $null
        if ($null -ne $Data) { $SafeData = ConvertTo-SafeData $Data }

        $FileLine = '{0} +{1,8:0.0}s {2,-5} [{3}] {4}' -f $Now.ToString('yyyy-MM-dd HH:mm:ss.fff'), $T, $Level, $SafeWhere, $SafeMsg
        if ($null -ne $SafeData) { $FileLine += ' | ' + (ConvertTo-Json -InputObject $SafeData -Compress -Depth 8) }
        [System.IO.File]::AppendAllText($LogPath, $FileLine + "`r`n", $LogEncoding)

        $Evt = [ordered]@{
            ts     = $Now.ToString('o')
            t      = [math]::Round($T, 3)
            level  = $Level
            stage  = $Ctx.Stage
            wave   = Protect-Text $Ctx.Wave
            server = Protect-Text $Ctx.Server
            code   = $Code
            msg    = $SafeMsg
            data   = $SafeData
        }
        [System.IO.File]::AppendAllText($EventPath, (ConvertTo-Json -InputObject $Evt -Compress -Depth 10) + "`r`n", $LogEncoding)
    } catch {
        $script:LogWriteErrors++
        if ($script:LogWriteErrors -le 3) { Write-Host "  (debug log write failed: $($_.Exception.Message))" -ForegroundColor DarkYellow }
    }
}

function New-Stopwatch { return [System.Diagnostics.Stopwatch]::StartNew() }

function Get-InnermostMessage {
    param($Exception)
    $E = $Exception
    while ($null -ne $E -and $null -ne $E.InnerException) { $E = $E.InnerException }
    if ($null -eq $E) { return '' }
    return "$($E.Message)".Trim()   # Win32 messages end with CR LF
}

# Everything worth knowing about an error: PowerShell position + stack,
# exception chain with HRESULTs, SQL error numbers, Win32/socket codes.
function Get-ErrorDetail {
    param($Err)
    $D  = [ordered]@{}
    $Ex = $Err
    if ($Err -is [System.Management.Automation.ErrorRecord]) {
        $Ex = $Err.Exception
        $D.category = [string]$Err.CategoryInfo.Category
        $D.error_id = [string]$Err.FullyQualifiedErrorId
        if ($Err.InvocationInfo -and $Err.InvocationInfo.ScriptLineNumber) {
            $D.at = 'line {0}: {1}' -f $Err.InvocationInfo.ScriptLineNumber, "$($Err.InvocationInfo.Line)".Trim()
        }
        if ($Err.ScriptStackTrace) { $D.stack = [string]$Err.ScriptStackTrace }
    }
    $Chain = New-Object System.Collections.Generic.List[object]
    $Depth = 0
    while ($null -ne $Ex -and $Depth -lt 8) {
        $E = [ordered]@{ type = $Ex.GetType().FullName; message = [string]$Ex.Message; hresult = ('0x{0:X8}' -f $Ex.HResult) }
        if ($Ex -is [System.Data.SqlClient.SqlException]) {
            $E.sql_number = $Ex.Number
            $E.sql_class  = [int]$Ex.Class
            $E.sql_state  = [int]$Ex.State
            $E.sql_errors = @($Ex.Errors | ForEach-Object { 'Msg {0}, Level {1}, State {2}, Line {3}: {4}' -f $_.Number, $_.Class, $_.State, $_.LineNumber, $_.Message })
        }
        if ($Ex -is [System.ComponentModel.Win32Exception]) { $E.native_error = $Ex.NativeErrorCode }
        if ($Ex -is [System.Net.Sockets.SocketException])   { $E.socket_error = [string]$Ex.SocketErrorCode }
        $Chain.Add($E)
        $Ex = $Ex.InnerException
        $Depth++
    }
    $D.exceptions = $Chain.ToArray()
    return $D
}

function Write-LogError {
    param([string]$Message, $Err, [string]$Level = 'ERROR', [string]$Code = 'error')
    Write-Log $Message $Level -Code $Code -Data (Get-ErrorDetail $Err)
}

# Runs a script block, logs its duration (and full details if it fails), rethrows.
# Parameter names are prefixed so they never shadow the caller's variables.
function Invoke-Timed {
    param([string]$__Step, [scriptblock]$__Block, [string]$__Level = 'DEBUG')
    $__Sw = [System.Diagnostics.Stopwatch]::StartNew()
    Write-Log "BEGIN $__Step" 'TRACE' -Code 'step.begin'
    try {
        $__Out = & $__Block
        Write-Log "END $__Step ($($__Sw.ElapsedMilliseconds) ms)" $__Level -Code 'step.end' -Data ([ordered]@{ step = $__Step; ms = $__Sw.ElapsedMilliseconds })
        return $__Out
    } catch {
        $__D = Get-ErrorDetail $_
        $__D.step = $__Step
        $__D.ms   = $__Sw.ElapsedMilliseconds
        Write-Log "FAILED $__Step after $($__Sw.ElapsedMilliseconds) ms: $($_.Exception.Message)" 'DEBUG' -Code 'step.fail' -Data $__D
        throw
    }
}

# Clean abort (nothing changed yet): logged, then handled by the main block.
function Stop-Run {
    param([string]$Message, [string]$Level = 'ERROR')
    Write-Log $Message $Level -Code 'run.stop'
    throw (New-Object System.OperationCanceledException $Message)
}

# Per-server timeline: what happened when (also logged).
function Add-Timeline {
    param($St, [string]$Step, [string]$Detail = '', [string]$Level = 'DEBUG')
    $St.Timeline.Add([ordered]@{ at = (Get-Date); step = $Step; detail = $Detail })
    $Msg = "[Timeline][$($St.Server)] $Step"
    if ($Detail) { $Msg += " - $Detail" }
    Write-Log $Msg $Level -Code "timeline.$Step"
}

function Format-Time {
    param($Time)
    if ($null -eq $Time) { return 'Unknown' }
    return $Time.ToString('yyyy-MM-dd HH:mm:ss')
}

function Format-Uptime {
    param($BootTime)
    if ($null -eq $BootTime) { return 'Unknown' }
    $Span = (Get-Date) - $BootTime
    if ($Span.TotalSeconds -lt 0) { $Span = [TimeSpan]::Zero }
    return ('{0}d {1}h {2}m' -f $Span.Days, $Span.Hours, $Span.Minutes)
}

function Format-Flag {
    param($Value)
    if ($null -eq $Value) { return 'Unknown' }
    return "$Value"
}

function Get-SecondsBetween {
    param($Start, $End)
    if ($null -eq $Start -or $null -eq $End) { return '' }
    return [math]::Round(($End - $Start).TotalSeconds)
}

# ------------------------------------------------------------------------------
# Network helpers
# ------------------------------------------------------------------------------
# Every DNS address of a name. TcpClient.BeginConnect(name) tries the
# addresses one after another, so with a dead first address (for example a
# second network card registered in DNS) the timeout ends before the good
# address is tried, and the port looks closed. The checks below connect to
# all addresses at once instead. On a DNS error the name itself is returned,
# so the connect reports that error.
function Get-TcpAddresses {
    param([string]$ComputerName)
    $A = @()
    try { $A = @([System.Net.Dns]::GetHostAddresses($ComputerName)) } catch { }
    if ($A.Count -eq 0) { return ,@($ComputerName) }
    return ,$A
}

# Starts one TCP connect to an address ([IPAddress]) or a name ([string]).
function Start-TcpConnect {
    param([object]$Address, [int]$Port)
    $Tcp = if ($Address -is [System.Net.IPAddress]) { New-Object System.Net.Sockets.TcpClient($Address.AddressFamily) } else { New-Object System.Net.Sockets.TcpClient }
    try { return [PSCustomObject]@{ Tcp = $Tcp; Async = $Tcp.BeginConnect($Address, $Port, $null, $null) } }
    catch { $Tcp.Close(); throw }
}

# Connects to all the addresses at once. Returns the time in ms until the
# first one answered. Throws if none answers within the timeout.
function Connect-TcpAny {
    param([object[]]$Addresses, [int]$Port, [int]$TimeoutMs = 2000)
    $Sw      = New-Stopwatch
    $Pending = New-Object System.Collections.Generic.List[object]
    $Err     = ''
    try {
        foreach ($A in $Addresses) {
            try { $Pending.Add((Start-TcpConnect -Address $A -Port $Port)) } catch { $Err = Get-InnermostMessage $_.Exception }
        }
        while ($Pending.Count -gt 0) {
            $Left = $TimeoutMs - [int]$Sw.ElapsedMilliseconds
            if ($Left -le 0) { break }
            $Handles = [System.Threading.WaitHandle[]]@($Pending.ToArray() | ForEach-Object { $_.Async.AsyncWaitHandle })
            $I = [System.Threading.WaitHandle]::WaitAny($Handles, $Left, $false)
            if ($I -eq [System.Threading.WaitHandle]::WaitTimeout) { break }
            $C = $Pending[$I]
            $Pending.RemoveAt($I)
            try { $C.Tcp.EndConnect($C.Async); return [int]$Sw.ElapsedMilliseconds }
            catch { $Err = Get-InnermostMessage $_.Exception }
            finally { $C.Tcp.Close() }
        }
    } finally { foreach ($C in $Pending) { $C.Tcp.Close() } }
    $Count = @($Addresses).Count
    if ($Pending.Count -gt 0 -or -not $Err) { throw "Port $Port unreachable (timeout $TimeoutMs ms$(if ($Count -gt 1) { ", $Count addresses" }))" }
    throw "Port $Port unreachable: $Err$(if ($Count -gt 1) { " ($Count addresses)" })"
}

# Returns the connect time in ms. Throws if the port is not reachable on any
# DNS address of the name.
function Test-TcpPort {
    param([string]$ComputerName, [int]$Port, [int]$TimeoutMs = 2000)
    return (Connect-TcpAny -Addresses (Get-TcpAddresses $ComputerName) -Port $Port -TimeoutMs $TimeoutMs)
}

# ------------------------------------------------------------------------------
# Is the dynamic TCP port of an RPC interface blocked? Asks the endpoint mapper
# (TCP 135, no login needed; DCE/RPC ept_map) for the interface's port, then
# opens a TCP connection to that port on the same address.
# Returns the reason when the port does not answer within -TimeoutMs, '' when
# it answers or when the endpoint mapper's reply cannot be used (then the
# caller simply tries, as without this check). Throws when TCP 135 itself is
# not reachable.
# Why: a firewall that drops the dynamic ports makes an RPC open hang ~21 s,
# and the event log API makes every other event log open of this process
# wait during that time (seen with parallel checks: 21/42/63 s for healthy
# servers).
# ------------------------------------------------------------------------------
function Get-RpcPortBlock {
    param([string]$ComputerName, [guid]$Interface, [uint16]$Version = 1, [int]$TimeoutMs = 1500, [int]$EpmPort = 135)   # -EpmPort: tests only
    $Ndr = [guid]'8a885d04-1ceb-11c9-9fe8-08002b104860'   # NDR transfer syntax 2.0
    $Epm = [guid]'e1af8308-5d1f-11c9-91a4-08002b14a0fa'   # endpoint mapper 3.0

    # The first address that answers on the endpoint mapper port
    $Tcp  = $null
    $Addr = $null
    $Err  = ''
    $Addrs = Get-TcpAddresses $ComputerName   # one array (not unrolled)
    foreach ($A in $Addrs) {
        $C = $null
        try {
            $C = Start-TcpConnect -Address $A -Port $EpmPort
            if (-not $C.Async.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) { $Err = "timeout $TimeoutMs ms"; $C.Tcp.Close(); continue }
            $C.Tcp.EndConnect($C.Async)
            $Tcp = $C.Tcp; $Addr = $A
            break
        } catch {
            $Err = Get-InnermostMessage $_.Exception
            if ($null -ne $C) { $C.Tcp.Close() }
        }
    }
    if ($null -eq $Tcp) { throw "Port $EpmPort unreachable ($Err)" }

    try {
        $Stream = $Tcp.GetStream()
        $Stream.ReadTimeout  = $TimeoutMs
        $Stream.WriteTimeout = $TimeoutMs
        $NewPdu = {
            param([byte]$Type, [byte[]]$Body)
            $M = New-Object System.IO.MemoryStream
            $W = New-Object System.IO.BinaryWriter($M)
            $W.Write([byte]5); $W.Write([byte]0); $W.Write($Type); $W.Write([byte]3)   # version 5.0, first+last fragment
            $W.Write([byte[]](0x10, 0, 0, 0))                                         # little endian, ASCII, IEEE
            $W.Write([uint16](16 + $Body.Length)); $W.Write([uint16]0); $W.Write([uint32]1)
            $W.Write($Body); $W.Flush()
            return ,$M.ToArray()
        }
        $ReadPdu = {
            $Buf = New-Object byte[] 16
            $Got = 0
            while ($Got -lt 16) { $N = $Stream.Read($Buf, $Got, 16 - $Got); if ($N -le 0) { throw 'connection closed' }; $Got += $N }
            $Len = [BitConverter]::ToUInt16($Buf, 8)
            if ($Len -lt 16 -or $Len -gt 65000) { throw "bad fragment length $Len" }
            $Pdu = New-Object byte[] $Len
            [Array]::Copy($Buf, $Pdu, 16)
            while ($Got -lt $Len) { $N = $Stream.Read($Pdu, $Got, $Len - $Got); if ($N -le 0) { throw 'connection closed' }; $Got += $N }
            return ,$Pdu
        }

        # Bind to the endpoint mapper interface
        $M = New-Object System.IO.MemoryStream; $W = New-Object System.IO.BinaryWriter($M)
        $W.Write([uint16]4280); $W.Write([uint16]4280); $W.Write([uint32]0)     # max xmit/recv fragment, association group
        $W.Write([byte]1); $W.Write([byte]0); $W.Write([uint16]0)               # one context
        $W.Write([uint16]0); $W.Write([byte]1); $W.Write([byte]0)               # context 0, one transfer syntax
        $W.Write($Epm.ToByteArray()); $W.Write([uint16]3); $W.Write([uint16]0)
        $W.Write($Ndr.ToByteArray()); $W.Write([uint32]2); $W.Flush()
        $Bind = & $NewPdu 11 $M.ToArray()
        $Stream.Write($Bind, 0, $Bind.Length)
        $Ack = & $ReadPdu
        if ($Ack[2] -ne 12) { return '' }   # no bind_ack: cannot tell

        # The tower to look up: interface, NDR, connection-oriented RPC, TCP, IP
        $M = New-Object System.IO.MemoryStream; $X = New-Object System.IO.BinaryWriter($M)
        $X.Write([uint16]5)
        $X.Write([uint16]19); $X.Write([byte]0x0d); $X.Write($Interface.ToByteArray()); $X.Write([uint16]$Version); $X.Write([uint16]2); $X.Write([uint16]0)
        $X.Write([uint16]19); $X.Write([byte]0x0d); $X.Write($Ndr.ToByteArray()); $X.Write([uint16]2); $X.Write([uint16]2); $X.Write([uint16]0)
        $X.Write([uint16]1); $X.Write([byte]0x0b); $X.Write([uint16]2); $X.Write([uint16]0)
        $X.Write([uint16]1); $X.Write([byte]0x07); $X.Write([uint16]2); $X.Write([uint16]0)
        $X.Write([uint16]1); $X.Write([byte]0x09); $X.Write([uint16]4); $X.Write([uint32]0)
        $X.Flush()
        $Tower = $M.ToArray()

        # ept_map (opnum 3): object (nil), tower, empty context handle, max 4 towers
        $M = New-Object System.IO.MemoryStream; $S = New-Object System.IO.BinaryWriter($M)
        $S.Write([uint32]1); $S.Write((New-Object byte[] 16))
        $S.Write([uint32]2); $S.Write([uint32]$Tower.Length); $S.Write([uint32]$Tower.Length); $S.Write($Tower)
        while ($M.Length % 4) { $S.Write([byte]0) }
        $S.Write((New-Object byte[] 20)); $S.Write([uint32]4); $S.Flush()
        $Stub = $M.ToArray()
        $M = New-Object System.IO.MemoryStream; $W = New-Object System.IO.BinaryWriter($M)
        $W.Write([uint32]$Stub.Length); $W.Write([uint16]0); $W.Write([uint16]3); $W.Write($Stub); $W.Flush()
        $Req = & $NewPdu 0 $M.ToArray()
        $Stream.Write($Req, 0, $Req.Length)
        $Resp = & $ReadPdu
        if ($Resp[2] -ne 2) { return '' }   # fault: cannot tell

        # Find a returned tower for this interface and read its TCP port (big endian)
        $Id   = $Interface.ToByteArray()
        $Port = 0
        for ($I = 24; $I -le $Resp.Length - 16 -and $Port -eq 0; $I++) {
            $Match = $true
            for ($K = 0; $K -lt 16; $K++) { if ($Resp[$I + $K] -ne $Id[$K]) { $Match = $false; break } }
            if (-not $Match) { continue }
            for ($J = $I + 16; $J -le $Resp.Length - 7; $J++) {
                if ($Resp[$J] -eq 1 -and $Resp[$J + 1] -eq 0 -and $Resp[$J + 2] -eq 7 -and $Resp[$J + 3] -eq 2 -and $Resp[$J + 4] -eq 0) {
                    $Port = [int]$Resp[$J + 5] * 256 + [int]$Resp[$J + 6]
                    break
                }
            }
        }
        if ($Port -le 0) { return '' }   # not registered or not readable: the real call says why
    } catch {
        return ''   # the endpoint mapper did not answer as expected: cannot tell
    } finally { $Tcp.Close() }

    try { $null = Connect-TcpAny -Addresses @($Addr) -Port $Port -TimeoutMs $TimeoutMs; return '' }
    catch { return "dynamic RPC port blocked (firewall?): $(Get-InnermostMessage $_.Exception)" }
}

# Opens TCP connections to many host/port pairs at once (items with Host and
# Port), to every DNS address of each host. Returns a hashtable "host:port" ->
# $true (open on at least one address) / $false. Never throws.
# -Answered (optional) gets "host:port" -> [int[]](answering, total) for hosts
# with more than one address.
function Test-TcpPorts {
    param([object[]]$Targets, [int]$TimeoutMs = 2000, [hashtable]$Answered)
    $Result = @{}
    $Addrs  = @{}
    $Open   = New-Object System.Collections.Generic.List[object]
    foreach ($T in $Targets) {
        $Key = "$($T.Host):$($T.Port)"
        if ($Result.ContainsKey($Key)) { continue }
        $Result[$Key] = $false
        $H = [string]$T.Host
        if (-not $Addrs.ContainsKey($H)) { $Addrs[$H] = Get-TcpAddresses $H }
        if ($null -ne $Answered -and @($Addrs[$H]).Count -gt 1) { $Answered[$Key] = [int[]]@(0, @($Addrs[$H]).Count) }
        foreach ($A in $Addrs[$H]) {
            try { $C = Start-TcpConnect -Address $A -Port ([int]$T.Port); $Open.Add([PSCustomObject]@{ Key = $Key; Tcp = $C.Tcp; Async = $C.Async }) } catch { }
        }
    }
    $Deadline = (Get-Date).AddMilliseconds($TimeoutMs)
    foreach ($O in $Open) {
        $Wait = [int][math]::Max(0, ($Deadline - (Get-Date)).TotalMilliseconds)
        try {
            if ($O.Async.AsyncWaitHandle.WaitOne($Wait, $false)) {
                $O.Tcp.EndConnect($O.Async)
                $Result[$O.Key] = $true
                if ($null -ne $Answered -and $Answered.ContainsKey($O.Key)) { $Answered[$O.Key][0]++ }
            }
        } catch {
        } finally { $O.Tcp.Close() }
    }
    return $Result
}

# DNS resolution result WITHOUT the addresses (counts and timing only).
function Get-DnsSummary {
    param([string]$ComputerName)
    $Sw = New-Stopwatch
    try {
        $Addr = @([System.Net.Dns]::GetHostAddresses($ComputerName))
        return [ordered]@{
            ok         = $true
            ms         = $Sw.ElapsedMilliseconds
            ipv4_count = @($Addr | Where-Object { [string]$_.AddressFamily -eq 'InterNetwork' }).Count
            ipv6_count = @($Addr | Where-Object { [string]$_.AddressFamily -eq 'InterNetworkV6' }).Count
        }
    } catch {
        return [ordered]@{ ok = $false; ms = $Sw.ElapsedMilliseconds; error = (Get-InnermostMessage $_.Exception) }
    }
}

# ------------------------------------------------------------------------------
# Remote System event log, read through the target's Event Log service over
# RPC (TCP 135 + dynamic ports, firewall group "Remote Event Log Management").
# A live System.evtx can NOT be read as a file over C$: the Event Log service
# keeps it open, so every open fails with "being used by another process".
# After a failure the server's event log is not tried again for 5 minutes:
# a blocked RPC call can hang for 20+ s and status checks run every few seconds.
# A call that HUNG (10 s or more: a firewall dropping the RPC ports) is not
# tried again for the rest of the run, until this script reboots the server.
# The same for a dynamic port found blocked before the open (Get-RpcPortBlock).
# Returns Session + Reader (close with Close-RemoteSystemLog). Throws on failure.
# ------------------------------------------------------------------------------
$EventLogFailures    = @{}
$FailureRetryMinutes = 5       # event log, WinRM and WMI: no new try this soon after a failure
$HungFailureMs       = 10000   # a failure that took this long is kept for the run (see Clear-ServerFailures)

# The failure of $Name in a failure cache while it is recent (or hung), else $null.
function Get-RecentFailure {
    param([hashtable]$Cache, [string]$Name)
    $F = $Cache[$Name]
    if ($null -ne $F -and ($F.Hung -or ((Get-Date) - $F.At).TotalMinutes -lt $FailureRetryMinutes)) { return $F }
    return $null
}

# -Ms: how long the failed call took; $HungFailureMs or more keeps it for the run.
function Set-RecentFailure {
    param([hashtable]$Cache, [string]$Name, [string]$Reason, [long]$Ms = 0)
    $Cache[$Name] = [PSCustomObject]@{ At = Get-Date; Reason = $Reason; Hung = ($Ms -ge $HungFailureMs) }
}

# The script rebooted the server: try every protocol again (a reboot can
# also bring changed firewall rules or services).
function Clear-ServerFailures {
    param([string]$Name)
    foreach ($Cache in @($EventLogFailures, $WinRmFailures, $WmiFailures)) { $Cache.Remove($Name) }
}

function Open-RemoteSystemLog {
    param([string]$ComputerName, [string]$XPath)
    $Failure = Get-RecentFailure $EventLogFailures $ComputerName
    if ($Failure) { throw $Failure.Reason }

    $Sw      = New-Stopwatch
    $Session = $null
    $Blocked = ''
    try {
        $Blocked = Get-RpcPortBlock -ComputerName $ComputerName -Interface 'f6beaff7-1e19-4fbb-9f8f-b89e2018337c'   # MS-EVEN6, the event log API
        if ($Blocked) { throw $Blocked }
        $Session = New-Object System.Diagnostics.Eventing.Reader.EventLogSession($ComputerName)
        $Query   = New-Object System.Diagnostics.Eventing.Reader.EventLogQuery(
            'System', [System.Diagnostics.Eventing.Reader.PathType]::LogName, $XPath)
        $Query.Session          = $Session
        $Query.ReverseDirection = $true
        $Reader  = New-Object System.Diagnostics.Eventing.Reader.EventLogReader($Query)
        $EventLogFailures.Remove($ComputerName)
        return [PSCustomObject]@{ Session = $Session; Reader = $Reader }
    } catch {
        if ($null -ne $Session) { $Session.Dispose() }
        $Reason = "event log not reachable over RPC: $(Get-InnermostMessage $_.Exception)"
        Set-RecentFailure $EventLogFailures $ComputerName $Reason -Ms $(if ($Blocked) { $HungFailureMs } else { $Sw.ElapsedMilliseconds })
        throw $Reason
    }
}

function Close-RemoteSystemLog {
    param($Log)
    if ($null -eq $Log) { return }
    if ($null -ne $Log.Reader)  { $Log.Reader.Dispose() }
    if ($null -ne $Log.Session) { $Log.Session.Dispose() }
}

# ------------------------------------------------------------------------------
# Boot time: newest Event 6005 (Event Log service started) from the remote
# System log. Fallback: pagefile.sys LastWriteTime over the admin share.
# Returns Time ([datetime] or $null), Source, Detail (why a source failed).
# -Progress (optional): its Step is set to the read that is running.
# ------------------------------------------------------------------------------
function Get-RemoteBootTime {
    param([string]$ComputerName, [hashtable]$Progress)

    $Detail = New-Object System.Collections.Generic.List[string]
    $Log    = $null
    $Record = $null
    try {
        if ($null -ne $Progress) { $Progress.Step = 'event log (boot time)' }
        $Log    = Open-RemoteSystemLog -ComputerName $ComputerName -XPath '*[System[EventID=6005]]'
        $Record = $Log.Reader.ReadEvent()
        if ($null -ne $Record -and $null -ne $Record.TimeCreated) {
            return [PSCustomObject]@{ Time = [datetime]$Record.TimeCreated; Source = 'Event6005'; Detail = '' }
        }
        $Detail.Add('System log: no event 6005 found')
    } catch {
        $Detail.Add("System log: $(Get-InnermostMessage $_.Exception)")
    } finally {
        if ($null -ne $Record) { $Record.Dispose() }
        Close-RemoteSystemLog $Log
    }

    # pagefile.sys is locked: Test-Path / Get-Item report it as missing, but a
    # directory listing (Get-ChildItem -Filter) still returns its timestamps.
    try {
        if ($null -ne $Progress) { $Progress.Step = 'pagefile listing (boot time)' }
        $PageFile = Get-ChildItem -LiteralPath "\\$ComputerName\C$\" -Filter 'pagefile.sys' -Force -ErrorAction Stop |
                    Select-Object -First 1
        if ($null -ne $PageFile) {
            return [PSCustomObject]@{ Time = $PageFile.LastWriteTime; Source = 'PagefileHeuristic'; Detail = ($Detail -join '; ') }
        }
        $Detail.Add('pagefile.sys not found on C:')
    } catch {
        $Detail.Add("pagefile listing failed: $(Get-InnermostMessage $_.Exception)")
    }

    return [PSCustomObject]@{ Time = $null; Source = 'None'; Detail = ($Detail -join '; ') }
}

# ------------------------------------------------------------------------------
# Boot / shutdown / update events from the remote System log (for the debug log)
#   41 Kernel-Power unexpected | 109 shutdown transition | 1074/1076 who and why
#   6005/6006 event log start/stop | 6008 unexpected shutdown | 6009 OS info
#   6013 uptime | 12/13 Kernel-General OS start/stop | 19/20/43 Windows Update
# Throws if the System log cannot be read.
# ------------------------------------------------------------------------------
function Get-RemoteRebootEvents {
    param([string]$ComputerName, [datetime]$Since, [int]$Max = 30)
    $SinceUtc = $Since.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.000Z')
    $IdFilter = (@(41, 109, 1074, 1076, 6005, 6006, 6008, 6009, 6013, 12, 13, 19, 20, 43) | ForEach-Object { "EventID=$_" }) -join ' or '
    $XPath    = "*[System[($IdFilter) and TimeCreated[@SystemTime>='$SinceUtc']]]"

    $Events = New-Object System.Collections.Generic.List[object]
    $Log    = $null
    try {
        $Log = Open-RemoteSystemLog -ComputerName $ComputerName -XPath $XPath
        while ($Events.Count -lt $Max) {
            $R = $Log.Reader.ReadEvent()
            if ($null -eq $R) { break }
            try {
                $Msg = $null
                try { $Msg = $R.FormatDescription() } catch {}
                if (-not $Msg) { $Msg = (@($R.Properties | ForEach-Object { "$($_.Value)" }) -join ' | ') }
                $Msg = ("$Msg" -replace '\s+', ' ').Trim()
                if ($Msg.Length -gt 400) { $Msg = $Msg.Substring(0, 400) + '...' }
                $Events.Add([ordered]@{ time = $R.TimeCreated; id = $R.Id; provider = $R.ProviderName; level = $R.Level; message = $Msg })
            } finally { $R.Dispose() }
        }
    } finally {
        Close-RemoteSystemLog $Log
    }
    $Events.Reverse()   # oldest first
    $Events
}

# Logs the events at -Level (DEBUG by default). Never throws.
function Write-RebootEvents {
    param([string]$Server, [datetime]$Since, [int]$Max, [string]$Label, [ValidateSet('TRACE', 'DEBUG')][string]$Level = 'DEBUG')
    if ($LevelRank[$Level] -lt $FileMinRank) { return }
    $Sw = New-Stopwatch
    try {
        $Events = @(Get-RemoteRebootEvents -ComputerName $Server -Since $Since -Max $Max)
        Write-Log "[Events][$Server] ${Label}: $($Events.Count) boot/shutdown/update event(s) since $(Format-Time $Since) (read in $($Sw.ElapsedMilliseconds) ms)" $Level -Code 'server.events' -Data ([ordered]@{ label = $Label; events = $Events })
    } catch {
        Write-Log "[Events][$Server] ${Label}: System log not readable: $(Get-InnermostMessage $_.Exception)" $Level -Code 'server.events.error' -Data (Get-ErrorDetail $_)
    }
}

# ------------------------------------------------------------------------------
# Pending reboot via Remote Registry (.NET, so "key missing" and "access
# failed" are distinguishable). NeedsReboot = $true / $false / $null (unknown).
# Only Windows Update counts (2.29.0): CBS RebootPending, WU RebootRequired
# or a WinSxS marker. PendingFileRenameOperations is listed in Reasons but
# alone is no reason to reboot - antivirus, agents and installers set it too.
# $Hklm: remote HKLM opened by the caller ($null if that failed, $RegError says why).
# ------------------------------------------------------------------------------
# A pending-reboot reason list that holds a Windows Update reason
function Test-UpdateReboot {
    param([string]$Reasons)
    return ($Reasons -match 'RebootPending|RebootRequired|WinSxS')
}

function Get-PendingRebootState {
    param([string]$ComputerName, $Hklm, [string]$RegError)

    $Reasons = New-Object System.Collections.Generic.List[string]
    if ($null -ne $Hklm) { try {
        $SessionMgr = $Hklm.OpenSubKey('SYSTEM\CurrentControlSet\Control\Session Manager')
        if ($null -ne $SessionMgr) {
            $Pfro = $SessionMgr.GetValue('PendingFileRenameOperations')
            if ($null -ne $Pfro -and @($Pfro | Where-Object { $_ }).Count -gt 0) {
                $Reasons.Add("PendingFileRenameOperations($(@($Pfro | Where-Object { $_ }).Count) entries)")
            }
            $SessionMgr.Close()
        }

        foreach ($KeyPath in @(
                'SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
                'SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')) {
            $Key = $Hklm.OpenSubKey($KeyPath)
            if ($null -ne $Key) {
                $Reasons.Add(($KeyPath -split '\\')[-1])
                $Key.Close()
            }
        }

        return [PSCustomObject]@{ NeedsReboot = (Test-UpdateReboot ($Reasons -join ', ')); Reasons = ($Reasons -join ', '); Source = 'RemoteRegistry'; RegError = $null }
    } catch {
        $RegError = Get-InnermostMessage $_.Exception
    } }

    # Fallback when the registry is unreachable: WinSxS marker files
    foreach ($Marker in 'pending.xml', 'reboot.xml') {
        if (Test-Path -LiteralPath "\\$ComputerName\C$\Windows\WinSxS\$Marker") {
            return [PSCustomObject]@{ NeedsReboot = $true; Reasons = "WinSxS\$Marker"; Source = 'WinSxSMarker'; RegError = $RegError }
        }
    }
    return [PSCustomObject]@{ NeedsReboot = $null; Reasons = "Unknown - registry unreachable: $RegError"; Source = 'None'; RegError = $RegError }
}

# ------------------------------------------------------------------------------
# OS build as Windows shows it (winver): CurrentBuildNumber.UBR from the
# registry, e.g. 20348.2762. UBR (update build revision) is what every monthly
# cumulative update raises. Fallback (only when the registry fails): version of
# ntoskrnl.exe over the admin share.
# $Hklm: remote HKLM opened by the caller ($null if that failed, $RegError says why).
# Returns Build/Ubr ([int] or $null), Version (10.0.b.u), Name, Source, Error.
# ------------------------------------------------------------------------------
function Get-RemoteOsInfo {
    param([string]$ComputerName, $Hklm, [string]$RegError)
    $Err = $RegError
    if ($null -ne $Hklm) { try {
        $Key  = $Hklm.OpenSubKey('SOFTWARE\Microsoft\Windows NT\CurrentVersion')
        if ($null -eq $Key) { throw 'key Windows NT\CurrentVersion not found' }
        try {
            $BuildText = "$($Key.GetValue('CurrentBuildNumber'))"
            $UbrValue  = $Key.GetValue('UBR')
            $Name      = "$($Key.GetValue('ProductName'))"
            $Display   = "$($Key.GetValue('DisplayVersion'))"
            if (-not $Display) { $Display = "$($Key.GetValue('ReleaseId'))" }
        } finally { $Key.Close() }
        if ($BuildText -notmatch '^\d+$' -or $null -eq $UbrValue) { throw "CurrentBuildNumber '$BuildText' / UBR '$UbrValue' not usable" }
        $Build = [int]$BuildText
        $Ubr   = [int]$UbrValue
        if ($Display) { $Name = "$Name ($Display)" }
        return [PSCustomObject]@{ Build = $Build; Ubr = $Ubr; Version = "10.0.$Build.$Ubr"; Name = $Name; Source = 'Registry'; Error = $null }
    } catch {
        $Err = Get-InnermostMessage $_.Exception
    } }
    $Kernel = ''
    try { $Kernel = "$((Get-Item -LiteralPath "\\$ComputerName\C$\Windows\System32\ntoskrnl.exe" -ErrorAction Stop).VersionInfo.ProductVersion)" }
    catch { $Err = "$Err; ntoskrnl.exe: $(Get-InnermostMessage $_.Exception)" }
    if ($Kernel -match '^\s*\d+\.\d+\.(\d+)\.(\d+)') {
        return [PSCustomObject]@{ Build = [int]$Matches[1]; Ubr = [int]$Matches[2]; Version = $Kernel.Trim(); Name = 'Unknown'; Source = 'ntoskrnl'; Error = $Err }
    }
    return [PSCustomObject]@{ Build = $null; Ubr = $null; Version = 'Unknown'; Name = 'Unknown'; Source = 'None'; Error = $Err }
}

# ------------------------------------------------------------------------------
# Hardware of a server: VM or physical, from the BIOS maker and model.
# Physical servers (and servers whose hardware is not known) get the longer
# reboot wait (-PhysicalRebootTimeoutMinutes): a server BIOS with RAID and
# NIC option ROMs can take 20 minutes to boot.
# ------------------------------------------------------------------------------
# Maker/model (or a read error) -> Kind (VM / Physical / Unknown) and the text
# for the report, e.g. 'Physical (HPE ProLiant DL380 Gen10)'.
function ConvertTo-HardwareInfo {
    param([string]$Maker, [string]$Model, [string]$Reason = '')
    $VmPattern = 'vmware|virtual machine|virtualbox|innotek|qemu|\bkvm\b|\bxen\b|bochs|parallels|nutanix|\bahv\b|amazon ec2|google compute engine|openstack'
    $Maker = "$Maker".Trim()
    $Model = "$Model".Trim()
    if (-not $Maker -and -not $Model) {
        $Why = if ($Reason) { $Reason } else { 'no maker or model' }
        return [PSCustomObject]@{ Kind = 'Unknown'; Text = "Unknown: $Why" }
    }
    $Name = if ($Maker -and $Model -like "$Maker*") { $Model } else { "$Maker $Model".Trim() }
    $Kind = if ("$Maker $Model" -match $VmPattern) { 'VM' } else { 'Physical' }
    return [PSCustomObject]@{ Kind = $Kind; Text = "$Kind ($Name)" }
}

# Reads HKLM\HARDWARE\DESCRIPTION\System\BIOS over the remote registry, else
# Win32_ComputerSystem over WMI (DCOM). Never throws: Kind Unknown on failure.
function Get-ServerHardware {
    param([string]$ComputerName)
    $Why = ''
    try {
        $Hklm = [Microsoft.Win32.RegistryKey]::OpenRemoteBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $ComputerName)
        try {
            $Key = $Hklm.OpenSubKey('HARDWARE\DESCRIPTION\System\BIOS')
            if ($null -eq $Key) { throw 'key HARDWARE\DESCRIPTION\System\BIOS not found' }
            try { $Maker = "$($Key.GetValue('SystemManufacturer'))"; $Model = "$($Key.GetValue('SystemProductName'))" } finally { $Key.Close() }
        } finally { $Hklm.Close() }
        if ($Maker -or $Model) { return ConvertTo-HardwareInfo -Maker $Maker -Model $Model }
        $Why = 'registry: no maker or model'
    } catch { $Why = "registry: $(Get-InnermostMessage $_.Exception)" }
    $Cim = $null
    try {
        $Cim = New-CimSession -ComputerName $ComputerName -SessionOption $WmiOptions -OperationTimeoutSec 30 -ErrorAction Stop
        $Cs  = Get-CimInstance -CimSession $Cim -ClassName 'Win32_ComputerSystem' -ErrorAction Stop | Select-Object -First 1
        return ConvertTo-HardwareInfo -Maker "$($Cs.Manufacturer)" -Model "$($Cs.Model)" -Reason "$Why; WMI: no maker or model"
    } catch {
        return ConvertTo-HardwareInfo -Maker '' -Model '' -Reason "$Why; WMI (DCOM): $(Get-InnermostMessage $_.Exception)"
    } finally {
        if ($null -ne $Cim) { Remove-CimSession -CimSession $Cim -ErrorAction SilentlyContinue }
    }
}

# Reboot wait for a set of servers (a wave batch or one serial node): the
# longest limit any of them may need. Physical and not-known hardware get
# -PhysicalRebootTimeoutMinutes, never less than -RebootTimeoutMinutes.
function Get-RebootTimeout {
    param([hashtable]$Targets)
    $Max = $RebootTimeoutMinutes
    foreach ($St in @($Targets.Values)) {
        if ($St.HardwareKind -ne 'VM' -and $PhysicalRebootTimeoutMinutes -gt $Max) { $Max = $PhysicalRebootTimeoutMinutes }
    }
    return $Max
}

# ------------------------------------------------------------------------------
# Key for the build baseline. Server and client Windows can share a build
# number (26100 = Server 2025 AND Windows 11 24H2) but get different monthly
# UBRs, so a client is never compared with the server baseline.
# Client = a known OS name without "Server" (Windows 11 still names itself
# "Windows 10 ..." in the registry). Unknown name (ntoskrnl fallback) = server.
# Returns "26100" for servers, "26100 client" for clients.
# ------------------------------------------------------------------------------
function Get-BuildKey {
    param([int]$Build, [string]$OsName)
    if ($OsName -and $OsName -ne 'Unknown' -and $OsName -notmatch 'Server') { return "$Build client" }
    return "$Build"
}

# ------------------------------------------------------------------------------
# Workstations (2.30.0): a client Windows (same rule as Get-BuildKey) is never
# rebooted while a user is logged on, or when that cannot be read. Servers are
# not checked: they often keep admin sessions nobody uses.
# ------------------------------------------------------------------------------
function Test-ClientOs {
    param([string]$OsName)
    return [bool]($OsName -and $OsName -ne 'Unknown' -and $OsName -notmatch 'Server')
}

# State None / Users / Unknown; Text 'none', 'DOMAIN\a, DOMAIN\b' or 'unknown: <reason>'
function ConvertTo-LoggedOnInfo {
    param([string[]]$Users, [string]$Reason = '')
    if ($Reason) { return [PSCustomObject]@{ State = 'Unknown'; Users = @(); Text = "unknown: $Reason" } }
    $List = @($Users | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Sort-Object -Unique)
    if ($List.Count -eq 0) { return [PSCustomObject]@{ State = 'None'; Users = @(); Text = 'none' } }
    return [PSCustomObject]@{ State = 'Users'; Users = $List; Text = ($List -join ', ') }
}

# Owners of explorer.exe = users with a desktop session: at the console, a
# locked screen, remote desktop or a disconnected session. CIM over WinRM
# first, else over DCOM (WMI). An owner that cannot be read counts as a user.
function Get-LoggedOnUsers {
    param([string]$ComputerName)
    $Why = @()
    foreach ($Way in @('WinRM', 'WMI (DCOM)')) {
        $Cim = $null
        try {
            if ($Way -eq 'WinRM') { $Cim = New-CimSession -ComputerName $ComputerName -OperationTimeoutSec 30 -ErrorAction Stop }
            else { $Cim = New-CimSession -ComputerName $ComputerName -SessionOption $WmiOptions -OperationTimeoutSec 30 -ErrorAction Stop }
            $Users = @()
            foreach ($P in @(Get-CimInstance -CimSession $Cim -ClassName 'Win32_Process' -Filter "Name = 'explorer.exe'" -ErrorAction Stop)) {
                $Owner = $null
                try { $Owner = Invoke-CimMethod -InputObject $P -MethodName 'GetOwner' -ErrorAction Stop } catch { $Owner = $null }
                if ($null -ne $Owner -and $Owner.ReturnValue -eq 0 -and $Owner.User) {
                    if ($Owner.Domain) { $Users += "$($Owner.Domain)\$($Owner.User)" } else { $Users += "$($Owner.User)" }
                } else {
                    $Users += "explorer.exe PID $($P.ProcessId) (owner not readable)"
                }
            }
            return ConvertTo-LoggedOnInfo -Users $Users
        } catch {
            $Why += "$Way`: $((Get-InnermostMessage $_.Exception).TrimEnd('.'))"
        } finally {
            if ($null -ne $Cim) { Remove-CimSession -CimSession $Cim -ErrorAction SilentlyContinue }
        }
    }
    return ConvertTo-LoggedOnInfo -Reason ($Why -join '; ')
}

# User names never reach the debug bundle: an alias per DOMAIN\user and its bare name
function Register-UserAliases {
    param($Info)
    foreach ($U in @($Info.Users)) {
        $Alias = Register-Alias -Name $U -Kind 'USER'
        $Bare  = ($U -split '\\')[-1]
        if ($Alias -and $Bare -ne $U -and $Bare.Length -ge 3) { $null = Register-Alias -Name $Bare -Kind 'USER' -Alias $Alias }
    }
}

# ------------------------------------------------------------------------------
# Same values as Get-RemoteOsInfo + Get-PendingRebootState, read ON the server
# through PowerShell remoting (WinRM, TCP 5985). Used when the Remote Registry
# service is disabled (common hardening). Returns Os and Pending objects in the
# same shape as those functions, or Error (text) on failure.
# After a failure the server is not tried again for 5 minutes: a WinRM port
# dropped by a firewall costs the full open timeout on every status check.
# ------------------------------------------------------------------------------
$WinRmFailures = @{}
$WinRmOptions  = New-PSSessionOption -OpenTimeout 15000 -OperationTimeout 30000 -NoMachineProfile

function Get-StateViaWinRm {
    param([string]$ComputerName)
    $Failure = Get-RecentFailure $WinRmFailures $ComputerName
    if ($Failure) { return [PSCustomObject]@{ Os = $null; Pending = $null; Error = $Failure.Reason } }
    $Sw = New-Stopwatch
    try {
        $R = Invoke-Command -ComputerName $ComputerName -SessionOption $WinRmOptions -ErrorAction Stop -ScriptBlock {
            $Cv   = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
            $Pfro = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -ErrorAction SilentlyContinue).PendingFileRenameOperations
            $Base = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion'
            [PSCustomObject]@{
                Build          = "$($Cv.CurrentBuildNumber)"
                Ubr            = "$($Cv.UBR)"
                Name           = "$($Cv.ProductName)"
                Display        = "$(if ($Cv.DisplayVersion) { $Cv.DisplayVersion } else { $Cv.ReleaseId })"
                PfroCount      = @($Pfro | Where-Object { $_ }).Count
                RebootPending  = Test-Path "$Base\Component Based Servicing\RebootPending"
                RebootRequired = Test-Path "$Base\WindowsUpdate\Auto Update\RebootRequired"
            }
        }
        if ($R.Build -notmatch '^\d+$' -or $R.Ubr -notmatch '^\d+$') { throw "CurrentBuildNumber '$($R.Build)' / UBR '$($R.Ubr)' not usable" }
    } catch {
        $Reason = "PowerShell remoting failed: $(Get-InnermostMessage $_.Exception)"
        Set-RecentFailure $WinRmFailures $ComputerName $Reason -Ms $Sw.ElapsedMilliseconds
        return [PSCustomObject]@{ Os = $null; Pending = $null; Error = $Reason }
    }
    $WinRmFailures.Remove($ComputerName)
    return ConvertTo-RemoteState -Raw $R -Source 'WinRM'
}

# ------------------------------------------------------------------------------
# Same values again, read through WMI (StdRegProv) over DCOM/RPC (TCP 135 +
# dynamic ports, firewall group "Windows Management Instrumentation (WMI)").
# Used when Remote Registry is off AND WinRM fails. WMI does not need the
# Remote Registry service, and DCOM falls back to NTLM like SMB does, so it
# also works across an external trust where WinRM's Kerberos fails and the
# WinRM TrustedHosts list is locked by Group Policy.
# Same 5-minute failure cache as WinRM: a blocked RPC call can hang ~20 s.
# ------------------------------------------------------------------------------
$WmiFailures = @{}
$WmiOptions  = New-CimSessionOption -Protocol Dcom
$HklmHive    = [uint32]2147483650   # HKEY_LOCAL_MACHINE for StdRegProv

function Get-StateViaWmi {
    param([string]$ComputerName)
    $Failure = Get-RecentFailure $WmiFailures $ComputerName
    if ($Failure) { return [PSCustomObject]@{ Os = $null; Pending = $null; Error = $Failure.Reason } }
    $Sw  = New-Stopwatch
    $Cim = $null
    try {
        $null = Test-TcpPort -ComputerName $ComputerName -Port 135 -TimeoutMs 1500
        $Cim  = New-CimSession -ComputerName $ComputerName -SessionOption $WmiOptions -OperationTimeoutSec 30 -ErrorAction Stop

        # One StdRegProv call; ReturnValue 0 = found, 2 = key/value not found
        $Reg = {
            param([string]$Method, [string]$Key, [string]$Value)
            $Arguments = @{ hDefKey = $HklmHive; sSubKeyName = $Key }
            if ($Value) { $Arguments.sValueName = $Value }
            Invoke-CimMethod -CimSession $Cim -Namespace 'root/default' -ClassName 'StdRegProv' -MethodName $Method -Arguments $Arguments -ErrorAction Stop
        }
        $CvKey  = 'SOFTWARE\Microsoft\Windows NT\CurrentVersion'
        $Base   = 'SOFTWARE\Microsoft\Windows\CurrentVersion'
        $Ubr    = & $Reg 'GetDWORDValue' $CvKey 'UBR'
        if ($Ubr.ReturnValue -ne 0) { throw "StdRegProv GetDWORDValue UBR returned $($Ubr.ReturnValue)" }
        $Display = "$((& $Reg 'GetStringValue' $CvKey 'DisplayVersion').sValue)"
        if (-not $Display) { $Display = "$((& $Reg 'GetStringValue' $CvKey 'ReleaseId').sValue)" }
        $Pfro   = (& $Reg 'GetMultiStringValue' 'SYSTEM\CurrentControlSet\Control\Session Manager' 'PendingFileRenameOperations').sValue
        $R = [PSCustomObject]@{
            Build          = "$((& $Reg 'GetStringValue' $CvKey 'CurrentBuildNumber').sValue)"
            Ubr            = "$($Ubr.uValue)"
            Name           = "$((& $Reg 'GetStringValue' $CvKey 'ProductName').sValue)"
            Display        = $Display
            PfroCount      = @($Pfro | Where-Object { $_ }).Count
            RebootPending  = ((& $Reg 'EnumKey' "$Base\Component Based Servicing\RebootPending").ReturnValue -eq 0)
            RebootRequired = ((& $Reg 'EnumKey' "$Base\WindowsUpdate\Auto Update\RebootRequired").ReturnValue -eq 0)
        }
        if ($R.Build -notmatch '^\d+$' -or $R.Ubr -notmatch '^\d+$') { throw "CurrentBuildNumber '$($R.Build)' / UBR '$($R.Ubr)' not usable" }
    } catch {
        $Reason = "WMI (DCOM) failed: $((Get-InnermostMessage $_.Exception).TrimEnd('.'))"
        Set-RecentFailure $WmiFailures $ComputerName $Reason -Ms $Sw.ElapsedMilliseconds
        return [PSCustomObject]@{ Os = $null; Pending = $null; Error = $Reason }
    } finally {
        if ($null -ne $Cim) { Remove-CimSession -CimSession $Cim -ErrorAction SilentlyContinue }
    }
    $WmiFailures.Remove($ComputerName)
    return ConvertTo-RemoteState -Raw $R -Source 'WMI'
}

# Raw values from WinRM or WMI -> Os and Pending objects in the same shape as
# Get-RemoteOsInfo / Get-PendingRebootState return them.
function ConvertTo-RemoteState {
    param($Raw, [string]$Source)
    $Name = $Raw.Name
    if ($Raw.Display) { $Name = "$Name ($($Raw.Display))" }
    $Os = [PSCustomObject]@{ Build = [int]$Raw.Build; Ubr = [int]$Raw.Ubr; Version = "10.0.$($Raw.Build).$($Raw.Ubr)"; Name = $Name; Source = $Source; Error = $null }

    $Reasons = New-Object System.Collections.Generic.List[string]
    if ($Raw.PfroCount -gt 0) { $Reasons.Add("PendingFileRenameOperations($($Raw.PfroCount) entries)") }
    if ($Raw.RebootPending)   { $Reasons.Add('RebootPending') }
    if ($Raw.RebootRequired)  { $Reasons.Add('RebootRequired') }
    $Pending = [PSCustomObject]@{ NeedsReboot = (Test-UpdateReboot ($Reasons -join ', ')); Reasons = ($Reasons -join ', '); Source = $Source; RegError = $null }

    return [PSCustomObject]@{ Os = $Os; Pending = $Pending; Error = $null }
}

# ------------------------------------------------------------------------------
# Full status over SMB. Throws if the server is not reachable / not authorized.
# Logs a diagnostic line (timings of every sub-check) at $DiagLevel.
# -BootOnly (reboot polling): only reachability + boot time; build and
# pending-reboot fields are $null (the remote registry may not be up yet).
# -NoBoot (check just before a reboot): no boot time read (BootTime $null);
# the pre-check already has it, and on some servers it costs 20 s.
# -Progress (optional, reboot wait): its Step is set to the step that is
# running, so a check that hangs can say where (Invoke-BootPolls).
# ------------------------------------------------------------------------------
function Get-ServerStatus {
    param([string]$ComputerName, [ValidateSet('TRACE', 'DEBUG')][string]$DiagLevel = 'DEBUG', [switch]$BootOnly, [switch]$NoBoot, [hashtable]$Progress)

    $Total = New-Stopwatch
    $Diag  = [ordered]@{}
    if ($null -ne $Progress) { $Progress.Step = 'TCP 445' }
    $Diag.tcp445_ms = Test-TcpPort -ComputerName $ComputerName -Port 445

    # Kerberos SSO check
    if ($null -ne $Progress) { $Progress.Step = 'net use' }
    $Sw      = New-Stopwatch
    $NetOut  = net use "\\$ComputerName\IPC$" 2>&1
    $NetCode = $LASTEXITCODE
    $Diag.netuse_ms   = $Sw.ElapsedMilliseconds
    $Diag.netuse_exit = $NetCode
    if ($NetCode -ne 0) { throw "SMB auth failed (net use exit $NetCode): $(($NetOut | Out-String).Trim())" }

    try {
        $Os      = [PSCustomObject]@{ Build = $null; Ubr = $null; Version = $null; Name = $null; Source = $null; Error = $null }
        $Pending = [PSCustomObject]@{ NeedsReboot = $null; Reasons = $null; Source = $null; RegError = $null }
        if (-not $BootOnly) {
            # One remote registry connection for the OS build and the pending-reboot flags
            if ($null -ne $Progress) { $Progress.Step = 'registry' }
            $Sw.Restart()
            $Hklm     = $null
            $RegError = $null
            try { $Hklm = [Microsoft.Win32.RegistryKey]::OpenRemoteBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $ComputerName) }
            catch { $RegError = Get-InnermostMessage $_.Exception; $Diag.registry_error = $RegError }
            $Diag.registry_open_ms = $Sw.ElapsedMilliseconds

            # Remote Registry off: read the same values through PowerShell
            # remoting, and if that fails too, through WMI over DCOM
            $ViaRemote = $null
            if ($null -eq $Hklm) {
                $Sw.Restart()
                $ViaRemote = Get-StateViaWinRm -ComputerName $ComputerName
                $Diag.winrm_ms = $Sw.ElapsedMilliseconds
                if ($ViaRemote.Error) {
                    $Diag.winrm_error = $ViaRemote.Error
                    $RegError = "$RegError; $($ViaRemote.Error)"
                    $Sw.Restart()
                    $ViaWmi = Get-StateViaWmi -ComputerName $ComputerName
                    $Diag.wmi_ms = $Sw.ElapsedMilliseconds
                    if ($ViaWmi.Error) {
                        $Diag.wmi_error = $ViaWmi.Error
                        $RegError = "$RegError; $($ViaWmi.Error)"
                    } else {
                        $ViaRemote = $ViaWmi
                    }
                }
            }
            try {
                $Sw.Restart()
                $Os = if ($ViaRemote -and $ViaRemote.Os) { $ViaRemote.Os } else { Get-RemoteOsInfo -ComputerName $ComputerName -Hklm $Hklm -RegError $RegError }
                $Diag.os_ms        = $Sw.ElapsedMilliseconds
                $Diag.os_name      = $Os.Name
                $Diag.build_source = $Os.Source
                if ($Os.Error) { $Diag.os_error = $Os.Error }

                $Sw.Restart()
                $Pending = if ($ViaRemote -and $ViaRemote.Pending) { $ViaRemote.Pending } else { Get-PendingRebootState -ComputerName $ComputerName -Hklm $Hklm -RegError $RegError }
                $Diag.pending_ms     = $Sw.ElapsedMilliseconds
                $Diag.pending_source = $Pending.Source
                if ($Pending.RegError) { $Diag.pending_error = $Pending.RegError }
            } finally {
                if ($null -ne $Hklm) { $Hklm.Close() }
            }
        }

        if ($NoBoot) {
            $Boot = [PSCustomObject]@{ Time = $null; Source = 'NotRead'; Detail = '' }
        } else {
            $Sw.Restart()
            $Boot = Get-RemoteBootTime -ComputerName $ComputerName -Progress $Progress
            $Diag.boot_ms     = $Sw.ElapsedMilliseconds
            $Diag.boot_source = $Boot.Source
            if ($Boot.Detail) { $Diag.boot_detail = $Boot.Detail }
        }
        $Diag.total_ms = $Total.ElapsedMilliseconds

        $Line = "[Status][$ComputerName] Online$(if (-not $NoBoot) { " | boot $(Format-Time $Boot.Time) ($($Boot.Source))" })"
        if (-not $BootOnly) {
            $Line += " | build $($Os.Version) | pending reboot $(Format-Flag $Pending.NeedsReboot)$(if ($Pending.Reasons) { " ($($Pending.Reasons))" })"
        }
        Write-Log "$Line | $($Diag.total_ms) ms" $DiagLevel -Code 'server.status' -Data $Diag

        return [PSCustomObject]@{
            Online         = $true
            NeedsReboot    = $Pending.NeedsReboot
            PendingReasons = $Pending.Reasons
            BuildVer       = $Os.Version
            OsBuild        = $Os.Build
            OsUbr          = $Os.Ubr
            OsName         = $Os.Name
            BuildSource    = $Os.Source
            BootTime       = $Boot.Time
            BootSource     = $Boot.Source
            LastBoot       = Format-Time $Boot.Time
            Uptime         = Format-Uptime $Boot.Time
        }
    } finally {
        if ($null -ne $Progress) { $Progress.Step = 'net use /delete' }
        $null = net use "\\$ComputerName\IPC$" /delete /y 2>&1
    }
}

# ------------------------------------------------------------------------------
# A reboot counts only if the server booted AFTER the reboot was issued
# (allowing for clock skew) and later than the boot time seen before it.
# Answering on port 445 alone proves nothing - the server may still be
# shutting down / installing updates.
# ------------------------------------------------------------------------------
function Test-RebootCompleted {
    param($Status, $IssuedAt, $PreBootTime)
    if ($null -eq $Status -or $null -eq $Status.BootTime -or $null -eq $IssuedAt) { return $false }
    if ($Status.BootTime -le $IssuedAt.AddMinutes(-$ClockSkewToleranceMinutes)) { return $false }
    if ($null -ne $PreBootTime -and $Status.BootTime -le $PreBootTime.AddMinutes(1)) { return $false }
    return $true
}

# ------------------------------------------------------------------------------
# Reboot wait checks, each with a time limit. A check that is talking to a
# server when it restarts can hang on the dead connection: net use and the
# event log RPC call have no time limit of their own (seen: 11-12 min, while
# the server was back up after an update's second restart within a minute).
# Each check runs in a worker of a small runspace pool ($CheckWorker, as in
# the parallel checks); one that has not answered after -TimeoutSeconds is
# told to stop and left to end on its own (it only reads), and the wait goes
# on with new checks. At most 2 hung checks per server: then no new one is
# started for it until one of them ends. If the pool cannot start, the checks
# run here, one after another, without a time limit (as before 2.23.0).
# Result per server: Status (Get-ServerStatus -BootOnly) or Error, TimedOut,
# Step (where a timed-out check was).
# ------------------------------------------------------------------------------
function New-BootPoller {
    param([int]$Count, [string]$Command = 'Get-ServerStatus')   # -Command: tests only
    $Poller = [PSCustomObject]@{ Pool = $null; Command = $Command; Hung = (New-Object System.Collections.Generic.List[object]) }
    try {
        # Per server up to 2 hung checks; at most $ParallelChecks running ones in all
        $Poller.Pool = [runspacefactory]::CreateRunspacePool(1, [math]::Max(3, [math]::Min(3 * $Count, $ParallelChecks + 2 * $Count)), (New-CheckSessionState), $Host)
        $Poller.Pool.Open()
    } catch {
        Write-Log "Reboot checks run without a time limit: worker pool not available ($(Get-InnermostMessage $_.Exception))." 'WARN' -Code 'wait.pool.error'
        $Poller.Pool = $null
    }
    return $Poller
}

function Invoke-BootPolls {
    param([string[]]$Servers, [int]$TimeoutSeconds, $Poller)
    $Results = @{}
    foreach ($H in $Poller.Hung.ToArray()) {   # hung checks that have ended meanwhile
        if ($H.Handle.IsCompleted) { try { $H.Ps.Dispose() } catch {}; $null = $Poller.Hung.Remove($H) }
    }

    $Jobs = @{}
    foreach ($S in $Servers) {
        $Progress = [hashtable]::Synchronized(@{ Step = 'start' })
        $Params   = @{ ComputerName = $S; DiagLevel = 'TRACE'; BootOnly = $true; Progress = $Progress }
        if ($null -eq $Poller.Pool) {
            $R = [PSCustomObject]@{ Status = $null; Error = $null; TimedOut = $false; Step = '' }
            try { $R.Status = & $Poller.Command @Params } catch { $R.Error = $_.Exception.Message }
            $Results[$S] = $R
            continue
        }
        $Hung = @($Poller.Hung | Where-Object { $_.Server -eq $S })
        if ($Hung.Count -ge 2) {
            $Step = $Hung[-1].Progress.Step
            $Results[$S] = [PSCustomObject]@{ Status = $null; Error = "the last $($Hung.Count) checks are still hung (during $Step)"; TimedOut = $true; Step = $Step }
            continue
        }
        $Ps = [powershell]::Create()
        $Ps.RunspacePool = $Poller.Pool
        $Def = @{ Name = 'Status'; Command = $Poller.Command; Params = $Params }
        $null = $Ps.AddScript($CheckWorker).AddArgument($S).AddArgument(@($Def)).AddArgument(@($EventLogFailures[$S], $WinRmFailures[$S], $WmiFailures[$S]))
        $Jobs[$S] = [PSCustomObject]@{ Server = $S; Ps = $Ps; Handle = $Ps.BeginInvoke(); Progress = $Progress }
    }

    $Deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    foreach ($S in $Servers) {
        $J = $Jobs[$S]
        if ($null -eq $J) { continue }
        while (-not $J.Handle.IsCompleted) {   # short waits: Ctrl+C still works
            $Left = ($Deadline - (Get-Date)).TotalMilliseconds
            if ($Left -le 0) { break }
            $null = $J.Handle.AsyncWaitHandle.WaitOne([int][math]::Min(500, $Left))
        }
        if (-not $J.Handle.IsCompleted) {
            try { $null = $J.Ps.BeginStop($null, $null) } catch {}
            $Poller.Hung.Add($J)
            $Step = $J.Progress.Step
            $Results[$S] = [PSCustomObject]@{ Status = $null; Error = "no answer within $TimeoutSeconds s (during $Step)"; TimedOut = $true; Step = $Step }
            continue
        }
        $R = [PSCustomObject]@{ Status = $null; Error = $null; TimedOut = $false; Step = '' }
        try {
            $Out    = @($J.Ps.EndInvoke($J.Handle))[0]
            $Caches = @($EventLogFailures, $WinRmFailures, $WmiFailures)
            for ($i = 0; $i -lt 3; $i++) {
                if ($Out.Failures[$i]) { $Caches[$i][$S] = $Out.Failures[$i] } else { $Caches[$i].Remove($S) }
            }
            $D = $Out.Steps['Status']
            foreach ($L in $D.Log) { Write-Log $L.Message $L.Level -Code $L.Code -Data $L.Data -At $L.At }
            if ($null -ne $D.Error) { $R.Error = $D.Error.Exception.Message } else { $R.Status = $D.Result }
        } catch {
            $R.Error = "check failed: $(Get-InnermostMessage $_.Exception)"
        } finally { $J.Ps.Dispose() }
        $Results[$S] = $R
    }
    return $Results
}

# Ends the pool. Checks still hung are left to end on their own (they only read).
function Close-BootPoller {
    param($Poller)
    if ($null -eq $Poller -or $null -eq $Poller.Pool) { return }
    $Running = $false
    foreach ($H in $Poller.Hung.ToArray()) { if ($H.Handle.IsCompleted) { try { $H.Ps.Dispose() } catch {} } else { $Running = $true } }
    $Poller.Hung.Clear()
    if (-not $Running) { try { $Poller.Pool.Close(); $Poller.Pool.Dispose() } catch {} }
    $Poller.Pool = $null
}

# $Targets: hashtable Server -> state object (needs IssuedAt, PreBootTime, Verified)
# Records per server: first failed check (went down), first good check after
# that (came back), the new boot time first seen, and the reboot confirmed.
# All servers are checked at once, each check with a $PollTimeoutSeconds limit
# (Invoke-BootPolls). Every check is logged at TRACE, one that timed out at
# DEBUG, and every $WaitProgressSeconds a "still waiting" line per server at
# DEBUG with the last check's result.
# A reboot is confirmed only when a later check, $BootStableSeconds or more
# after the new boot time was first seen, still sees the same boot time from
# the same source: an update can restart the server once more right after the
# first boot (TrustedInstaller or an unexpected restart, seen 15-45 s after
# it), and the next step (SQL resume, F5 restore, next wave) must not start
# in between.
function Wait-ServersRebooted {
    param([hashtable]$Targets, [int]$TimeoutMinutes)
    if ($Targets.Count -eq 0) { return }

    $PrevServer = $Ctx.Server
    Write-Log "Waiting $ShutdownGraceSeconds s grace before polling $($Targets.Count) server(s); timeout $TimeoutMinutes min, poll every $PollIntervalSeconds s ($PollTimeoutSeconds s limit per check), new boot time must stay $BootStableSeconds s." 'DEBUG' -Code 'wait.start'
    Start-Sleep -Seconds $ShutdownGraceSeconds
    $Deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    $Pending  = New-Object System.Collections.Generic.List[string]
    foreach ($Name in $Targets.Keys) { $Pending.Add($Name) }
    $Attempt  = 0
    $Seen     = @{}   # server -> the new boot time first seen: BootTime, Source, At
    $Reported = @{}   # server -> time of its last "still waiting" line
    $Poller   = New-BootPoller -Count $Targets.Count

    try {
        while ($Pending.Count -gt 0 -and (Get-Date) -lt $Deadline) {
            $Attempt++
            $Polls = Invoke-BootPolls -Servers @($Pending) -TimeoutSeconds $PollTimeoutSeconds -Poller $Poller
            foreach ($S in @($Pending)) {
                $Ctx.Server = $S
                $St     = $Targets[$S]
                $P      = $Polls[$S]
                $Status = $P.Status

                if ($null -eq $Status) {
                    $Fail = $P.Error
                    if ($P.TimedOut) {
                        $St.LastPoll = "poll #${Attempt}: $Fail"
                        Write-Log "[Poll #$Attempt][$S] $Fail" 'DEBUG' -Code 'poll.timeout'
                    } else {
                        $St.LastPoll = "poll #${Attempt}: unreachable - $Fail"
                        Write-Log "[Poll #$Attempt][$S] unreachable: $Fail" 'TRACE' -Code 'poll.down'
                    }
                    if ($null -eq $St.Timing['ObservedDownAt']) {
                        $St.Timing['ObservedDownAt'] = Get-Date
                        Add-Timeline $St 'went.down' "first failed poll #$Attempt ($Fail)"
                    }
                    if ($Seen.ContainsKey($S)) {
                        Add-Timeline $St 'went.down.again' "new boot $(Format-Time $Seen[$S].BootTime) was seen, then no answer on poll #$Attempt ($Fail): restarting again"
                        $Seen.Remove($S)
                    }
                } else {
                    if ($null -ne $St.Timing['ObservedDownAt'] -and $null -eq $St.Timing['ObservedUpAt']) {
                        $St.Timing['ObservedUpAt'] = Get-Date
                        Add-Timeline $St 'came.up' "SMB answering again on poll #$Attempt"
                    }
                    if (Test-RebootCompleted -Status $Status -IssuedAt $St.IssuedAt -PreBootTime $St.PreBootTime) {
                        $First = $Seen[$S]
                        if ($null -eq $First -or [math]::Abs(($First.BootTime - $Status.BootTime).TotalSeconds) -gt 5 -or $First.Source -ne $Status.BootSource) {   # 5 s: a second restart comes 15 s or more later
                            if ($null -eq $First) {
                                Add-Timeline $St 'boot.seen' "booted $($Status.LastBoot) via $($Status.BootSource) (poll #$Attempt); confirmed when still the same in $BootStableSeconds s"
                            } else {
                                Add-Timeline $St 'boot.changed' "boot $(Format-Time $First.BootTime) ($($First.Source)) is now $($Status.LastBoot) ($($Status.BootSource)) on poll #${Attempt}: waiting $BootStableSeconds s again"
                            }
                            $Seen[$S] = [PSCustomObject]@{ BootTime = $Status.BootTime; Source = $Status.BootSource; At = Get-Date }
                            $St.LastPoll = "poll #${Attempt}: new boot $($Status.LastBoot) ($($Status.BootSource)) seen, waiting $BootStableSeconds s to be sure it stays"
                        } elseif (((Get-Date) - $First.At).TotalSeconds -ge $BootStableSeconds) {
                            $St.Verified = $true
                            Clear-ServerFailures $S
                            $St.Timing['VerifiedAt']    = Get-Date
                            $St.Timing['BootTimeAfter'] = $Status.BootTime
                            $St.LastPoll = "poll #${Attempt}: reboot confirmed"
                            Add-Timeline $St 'boot.verified' "booted $($Status.LastBoot) via $($Status.BootSource), $(Get-SecondsBetween $St.IssuedAt (Get-Date)) s after the reboot was issued; same boot time for $(Get-SecondsBetween $First.At (Get-Date)) s"
                            Write-Log "[Verify-Up][$S] Reboot confirmed. Booted $($Status.LastBoot) (uptime $($Status.Uptime), source $($Status.BootSource))."
                            $null = $Pending.Remove($S)
                            continue
                        } else {
                            $St.LastPoll = "poll #${Attempt}: boot $($Status.LastBoot) unchanged for $(Get-SecondsBetween $First.At (Get-Date)) of $BootStableSeconds s"
                        }
                    } else {
                        $St.LastPoll = "poll #${Attempt}: online, boot time $(Format-Time $Status.BootTime) ($($Status.BootSource)) not newer than the reboot request $(Format-Time $St.IssuedAt)"
                        Write-Log "[Poll #$Attempt][$S] online but boot time $(Format-Time $Status.BootTime) ($($Status.BootSource)) is not after the reboot request $(Format-Time $St.IssuedAt) / previous boot $(Format-Time $St.PreBootTime)" 'TRACE' -Code 'poll.notyet'
                    }
                }

                $Last = $Reported[$S]
                if ($null -eq $Last) { $Last = $St.IssuedAt }
                if ($null -eq $Last -or ((Get-Date) - $Last).TotalSeconds -ge $WaitProgressSeconds) {
                    $Reported[$S] = Get-Date
                    Write-Log "[Wait][$S] still waiting ($(Get-SecondsBetween $St.IssuedAt (Get-Date)) s since the reboot was issued). Last: $($St.LastPoll)" 'DEBUG' -Code 'wait.progress'
                }
            }
            if ($Pending.Count -gt 0) { Start-Sleep -Seconds $PollIntervalSeconds }
        }
    } finally {
        Close-BootPoller $Poller
        $Ctx.Server = $PrevServer
    }

    if ($Pending.Count -gt 0) {
        foreach ($S in $Pending) {
            $St = $Targets[$S]
            Write-Log "[Verify-Up][$S] NOT confirmed after $Attempt poll(s). Last: $($St.LastPoll)" 'DEBUG' -Code 'wait.timeout.server' -Data ([ordered]@{ timing = $St.Timing })
        }
        throw "CRITICAL FAIL-SAFE: no confirmed reboot within $TimeoutMinutes min for: $($Pending -join ', ')"
    }
}

# ------------------------------------------------------------------------------
# F5 drain / restore: IsAlive.aspx <-> IsAliveFalse.aspx in every listed folder
# under \\<server>\C$\inetpub (the F5 monitors ask each site for IsAlive.aspx)
# ------------------------------------------------------------------------------
function Get-F5Root {
    param([string]$Server)
    return "\\$Server\C`$\inetpub"
}

# Lines of a list file (TargetFolders.txt / Urls.txt format): trimmed; blank
# lines and lines starting with # left out; duplicates (any case) dropped,
# the first spelling kept. A relative path is taken from PowerShell's current
# folder (.NET alone would use the process's start folder, e.g. the profile).
function Read-ListFile {
    param([string]$Path)
    $Full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $Seen = @{}
    $Out  = New-Object System.Collections.Generic.List[string]
    foreach ($Line in [System.IO.File]::ReadAllLines($Full)) {
        $T = $Line.Trim()
        if (-not $T -or $T.StartsWith('#')) { continue }
        $K = $T.ToLowerInvariant()
        if ($Seen.ContainsKey($K)) { continue }
        $Seen[$K] = $true
        $Out.Add($T)
    }
    return $Out.ToArray()
}

# One line of the IsAlive folder list -> folder under C$\inetpub (no leading or
# trailing backslash). Throws on anything that is not a plain relative path.
function ConvertTo-F5Folder {
    param([string]$Line)
    $F = "$Line".Trim().Trim('\').Trim()
    if (-not $F -or $F -match '\.\.' -or $F -notmatch '^[A-Za-z0-9_.$ -]+(\\[A-Za-z0-9_.$ -]+)*$') {
        throw "bad folder '$Line' (a folder under C`$\inetpub, e.g. CRM\CRM)"
    }
    return $F
}

# Port numbers from comma lists (powershell.exe -File passes "9001,9002" as
# ONE string). Trimmed, duplicates dropped, order kept. Throws unless 1-65535.
# -F5IgnoreFolders: comma lists allowed; trimmed, blanks and duplicates (any
# case) dropped. Each pattern is one folder name with * / ?, no path; a
# pattern of only wildcards (it would ignore every folder) is refused.
function Split-F5IgnoreList {
    param([string[]]$Values)
    $Out = New-Object System.Collections.Generic.List[string]
    foreach ($V in @($Values)) {
        foreach ($Part in ("$V" -split ',')) {
            $P = $Part.Trim()
            if (-not $P) { continue }
            if ($P -notmatch '^[A-Za-z0-9 _.()*?-]{1,100}$') { throw "'$P' is not a folder name pattern (letters, digits, space, _ . ( ) -, and * ?; no path)" }
            if ($P -notmatch '[^*?]') { throw "'$P' is only wildcards: it would ignore every folder" }
            if (@($Out | Where-Object { $_ -eq $P }).Count -eq 0) { $Out.Add($P) }
        }
    }
    if ($Out.Count -gt 20) { throw 'more than 20 patterns' }
    return $Out.ToArray()
}

# The first pattern any level of the relative folder matches, '' for none.
function Test-F5IgnoredFolder {
    param([string]$Rel, [string[]]$Patterns)
    foreach ($Seg in ($Rel -split '\\')) {
        foreach ($P in @($Patterns)) { if ($P -and $Seg -like $P) { return $P } }
    }
    return ''
}

function Split-PortList {
    param([string[]]$Values)
    $Out = New-Object System.Collections.Generic.List[int]
    foreach ($V in @($Values)) {
        foreach ($Part in ("$V" -split ',')) {
            $P = $Part.Trim()
            if (-not $P) { continue }
            $N = 0
            if (-not [int]::TryParse($P, [ref]$N) -or $N -lt 1 -or $N -gt 65535) { throw "bad port '$P' (1-65535)" }
            if (-not $Out.Contains($N)) { $Out.Add($N) }
        }
    }
    return $Out.ToArray()
}

# What the warm-up checks on one server: every URL with the host "localhost"
# replaced by the server name (like the application team's script), then
# http://localhost:<port>/health-check per port. Duplicates (any case) dropped.
function Get-F5WarmTargets {
    param([string]$Server, [string[]]$Urls, [int[]]$Ports)
    $All = @(foreach ($U in @($Urls | Where-Object { $_ })) { $U -replace '(?i)^(https?://)localhost(?=[:/]|$)', "`${1}$Server" })
    $All += @(foreach ($P in @($Ports | Where-Object { $_ })) { "http://localhost:$P/health-check" })
    $Seen = @{}
    $Out  = New-Object System.Collections.Generic.List[string]
    foreach ($T in $All) {
        $K = $T.ToLowerInvariant()
        if ($Seen.ContainsKey($K)) { continue }
        $Seen[$K] = $true
        $Out.Add($T)
    }
    return $Out.ToArray()
}

# Per listed folder: InPool (only the alive file) / Drained (only the drained
# file) / Both / Missing (neither).
function Get-F5FolderStates {
    param([string]$Server)
    $Root = Get-F5Root -Server $Server
    foreach ($F in $F5Folders) {
        $Dir = Join-Path $Root $F
        $A = Test-Path -LiteralPath (Join-Path $Dir $F5AliveFile)
        $D = Test-Path -LiteralPath (Join-Path $Dir $F5DrainedFile)
        $S = if ($A -and $D) { 'Both' } elseif ($A) { 'InPool' } elseif ($D) { 'Drained' } else { 'Missing' }
        [PSCustomObject]@{ Folder = $F; State = $S }
    }
}

# Folders (relative to the root, up to 3 levels deep) that hold the alive file
# but are not in the list: such a site would stay in the pool during the reboot.
function Find-F5UnlistedAlive {
    param([string]$Server)
    $Root   = Get-F5Root -Server $Server
    $Listed = @{}
    foreach ($F in $F5Folders) { $Listed[$F.ToLowerInvariant()] = $true }
    $Found = New-Object System.Collections.Generic.List[string]
    $Level = @($Root)
    for ($Depth = 1; $Depth -le 3; $Depth++) {
        $Next = New-Object System.Collections.Generic.List[string]
        foreach ($D in $Level) {
            foreach ($Sub in @(Get-ChildItem -LiteralPath $D -Directory -Force -ErrorAction SilentlyContinue)) {
                $Rel = $Sub.FullName.Substring($Root.Length).TrimStart('\')
                if (-not $Listed.ContainsKey($Rel.ToLowerInvariant()) -and (Test-Path -LiteralPath (Join-Path $Sub.FullName $F5AliveFile))) { $Found.Add($Rel) }
                $Next.Add($Sub.FullName)
            }
        }
        $Level = $Next.ToArray()
    }
    return $Found.ToArray()
}

# Whole server: BOTH (a folder has both files) / NotFound (no listed folder
# found) / DRAINED (a folder is out of the pool) / InPool.
function Get-F5FileState {
    param([string]$Server)
    $States = @(Get-F5FolderStates -Server $Server | ForEach-Object { $_.State })
    if ($States -contains 'Both') { return 'BOTH' }
    if (@($States | Where-Object { $_ -ne 'Missing' }).Count -eq 0) { return 'NotFound' }
    if ($States -contains 'Drained') { return 'DRAINED' }
    return 'InPool'
}

# Takes every listed site of the server out of the pool, then waits the drain
# time. Throws - with nothing left renamed by this call - when it cannot.
# Returns $true: the restore step applies after the reboot (in a dry run
# Exit-F5Drain then only logs).
function Enter-F5Drain {
    param([string]$Server, $St)
    $Root   = Get-F5Root -Server $Server
    $States = @(Get-F5FolderStates -Server $Server)
    Write-Log "[F5 DRAIN][$Server] $(($States | ForEach-Object { "$($_.Folder)=$($_.State)" }) -join ', ')" 'DEBUG' -Code 'f5.check'
    $Both = @($States | Where-Object { $_.State -eq 'Both' } | ForEach-Object { $_.Folder })
    if ($Both.Count -gt 0) { throw "Both $F5AliveFile and $F5DrainedFile exist in: $($Both -join ', '). Resolve manually before rebooting this node." }
    if (@($States | Where-Object { $_.State -ne 'Missing' }).Count -eq 0) { throw "No listed folder has $F5AliveFile or $F5DrainedFile - the node cannot be drained, so it is not rebooted." }
    foreach ($M in @($States | Where-Object { $_.State -eq 'Missing' })) {
        Write-Log "[F5 DRAIN][$Server] $($M.Folder): neither $F5AliveFile nor $F5DrainedFile - folder left out." 'WARN' -Code 'f5.folder.missing'
    }
    $Already = @($States | Where-Object { $_.State -eq 'Drained' } | ForEach-Object { $_.Folder })
    if ($Already.Count -gt 0) { Write-Log "[F5 DRAIN][$Server] Already out of the pool (left by an earlier run): $($Already -join ', '). Restored after the reboot too." 'WARN' -Code 'f5.already' }
    $ToDrain = @($States | Where-Object { $_.State -eq 'InPool' } | ForEach-Object { $_.Folder })
    if ($DryRun) {
        Write-Log "[DRY-RUN][F5 DRAIN][$Server] Would rename $F5AliveFile -> $F5DrainedFile in $($ToDrain.Count) folder(s) and wait $F5DrainSeconds s."
        return $true
    }

    $Done = New-Object System.Collections.Generic.List[string]
    foreach ($F in $ToDrain) {
        try {
            Rename-Item -LiteralPath (Join-Path (Join-Path $Root $F) $F5AliveFile) -NewName $F5DrainedFile -ErrorAction Stop
            $Done.Add($F)
        } catch {
            $Msg  = Get-InnermostMessage $_.Exception
            $Back = 0
            foreach ($B in $Done) {
                try { Rename-Item -LiteralPath (Join-Path (Join-Path $Root $B) $F5DrainedFile) -NewName $F5AliveFile -ErrorAction Stop; $Back++ }
                catch { Write-LogError "[F5 DRAIN][$Server] $B could not be renamed back: $(Get-InnermostMessage $_.Exception). THIS SITE IS STILL OUT OF THE POOL." $_ }
            }
            throw "F5 drain failed at $F`: $Msg. $Back of the $($Done.Count) folder(s) renamed by this run were renamed back; the server was not rebooted."
        }
    }
    Add-Timeline $St 'f5.drained' "$($Done.Count) folder(s) renamed, waiting $F5DrainSeconds s"
    Write-Log "[F5 DRAIN][$Server] $F5AliveFile renamed in $($Done.Count) folder(s)$(if ($Already.Count) { " ($($Already.Count) already out)" }). Draining connections for $F5DrainSeconds s..."
    Start-Sleep -Seconds $F5DrainSeconds
    Add-Timeline $St 'f5.drain.wait.done'
    return $true
}

# Puts every drained listed folder back into the pool. A folder with both files
# is left alone (WARN). Throws when a rename fails, naming the folders.
function Exit-F5Drain {
    param([string]$Server, $St)
    if ($DryRun) {
        Write-Log "[DRY-RUN][F5 RECOVERY][$Server] Would rename $F5DrainedFile -> $F5AliveFile in every drained folder."
        return
    }
    $Root   = Get-F5Root -Server $Server
    $States = @(Get-F5FolderStates -Server $Server)
    foreach ($B in @($States | Where-Object { $_.State -eq 'Both' })) {
        Write-Log "[F5 RECOVERY][$Server] $($B.Folder): $F5AliveFile already present; $F5DrainedFile left for manual review." 'WARN' -Code 'f5.restore.both'
    }
    $ToRestore = @($States | Where-Object { $_.State -eq 'Drained' } | ForEach-Object { $_.Folder })
    $Failed = New-Object System.Collections.Generic.List[string]
    foreach ($F in $ToRestore) {
        try { Rename-Item -LiteralPath (Join-Path (Join-Path $Root $F) $F5DrainedFile) -NewName $F5AliveFile -ErrorAction Stop }
        catch { $Failed.Add("$F ($(Get-InnermostMessage $_.Exception))") }
    }
    if ($Failed.Count -gt 0) { throw "F5 restore failed in: $($Failed -join ', ')" }
    if ($null -ne $St) { Add-Timeline $St 'f5.restored' "$($ToRestore.Count) folder(s)" }
    Write-Log "[F5 RECOVERY][$Server] $($ToRestore.Count) folder(s) restored. Node returning to pool."
}

# ------------------------------------------------------------------------------
# SQL Server Always On + Windows failover cluster (waves named *SQL_AG*)
# SQL access uses System.Data.SqlClient (built into .NET Framework, no module)
# with Windows authentication of the account running this script.
# ------------------------------------------------------------------------------
$SqlQueryLocalAgs = @'
SELECT ag.name AS ag_name, ar.replica_server_name AS local_replica,
       ars.role_desc AS local_role, ags.primary_replica
FROM sys.availability_groups ag
JOIN sys.availability_replicas ar ON ar.group_id = ag.group_id
JOIN sys.dm_hadr_availability_replica_states ars ON ars.replica_id = ar.replica_id AND ars.is_local = 1
LEFT JOIN sys.dm_hadr_availability_group_states ags ON ags.group_id = ag.group_id
ORDER BY ag.name
'@

$SqlQueryAgHealth = @'
SELECT ags.synchronization_health_desc AS ag_health
FROM sys.dm_hadr_availability_group_states ags
JOIN sys.availability_groups ag ON ag.group_id = ags.group_id
WHERE ag.name = @ag
'@

$SqlQueryAgReplicas = @'
SELECT ar.replica_server_name, ar.availability_mode_desc, ar.failover_mode_desc,
       ars.role_desc, ars.operational_state_desc, ars.recovery_health_desc,
       ars.synchronization_health_desc, ars.connected_state_desc
FROM sys.availability_groups ag
JOIN sys.availability_replicas ar ON ar.group_id = ag.group_id
LEFT JOIN sys.dm_hadr_availability_replica_states ars ON ars.replica_id = ar.replica_id
WHERE ag.name = @ag
'@

$SqlQueryAgDbStates = @'
SELECT ar.replica_server_name, DB_NAME(drs.database_id) AS db_name,
       drs.is_local, drs.synchronization_state_desc, drs.synchronization_health_desc,
       drs.is_suspended, drs.suspend_reason_desc,
       drs.log_send_queue_size, drs.log_send_rate, drs.redo_queue_size, drs.redo_rate,
       drs.last_commit_time
FROM sys.dm_hadr_database_replica_states drs
JOIN sys.availability_replicas ar ON ar.replica_id = drs.replica_id
JOIN sys.availability_groups ag ON ag.group_id = drs.group_id
WHERE ag.name = @ag
ORDER BY ar.replica_server_name, db_name
'@

$SqlQueryFailoverReady = @'
SELECT COUNT(*) AS total,
       ISNULL(SUM(CASE WHEN dcs.is_failover_ready = 1 THEN 1 ELSE 0 END), 0) AS ready
FROM sys.dm_hadr_database_replica_cluster_states dcs
JOIN sys.dm_hadr_availability_replica_states ars ON ars.replica_id = dcs.replica_id AND ars.is_local = 1
JOIN sys.availability_groups ag ON ag.group_id = ars.group_id
WHERE ag.name = @ag
'@

$SqlQueryLocalRole = @'
SELECT ars.role_desc
FROM sys.dm_hadr_availability_replica_states ars
JOIN sys.availability_groups ag ON ag.group_id = ars.group_id
WHERE ars.is_local = 1 AND ag.name = @ag
'@

$SqlQueryServerInfo = @'
SELECT @@SERVERNAME AS server_name,
       CAST(SERVERPROPERTY('ComputerNamePhysicalNetBIOS') AS nvarchar(256)) AS physical_name,
       CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(64)) AS product_version,
       CAST(SERVERPROPERTY('ProductLevel') AS nvarchar(64)) AS product_level,
       CAST(SERVERPROPERTY('ProductUpdateLevel') AS nvarchar(64)) AS product_update_level,
       CAST(SERVERPROPERTY('Edition') AS nvarchar(128)) AS edition,
       CAST(SERVERPROPERTY('IsHadrEnabled') AS int) AS hadr_enabled,
       CAST(SERVERPROPERTY('HadrManagerStatus') AS int) AS hadr_manager_status,
       (SELECT sqlserver_start_time FROM sys.dm_os_sys_info) AS sql_start_time,
       (SELECT TOP 1 cluster_name FROM sys.dm_hadr_cluster) AS cluster_name
'@

$SqlSeen = @{}   # instances already connected once (version logged)

# -SqlCredential / -SqlCredentialFile: a network-only logon (LOGON32_LOGON_NEW_CREDENTIALS,
# the same as "runas /netonly"). The token keeps the local identity of the
# running user and uses the given account only for outgoing authentication,
# so the account needs no rights on this host. The LogonUser wrapper is
# compiled only when a SQL credential is given (Add-Type takes ~1 s).
$LogonUserCode = @'
using System;
using System.Runtime.InteropServices;
public static class StagedRebootLogon {
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern bool LogonUser(string user, string domain, IntPtr password, int logonType, int provider, out IntPtr token);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr handle);
}
'@

# A SQL problem that rules out all SQL_AG work (bad credential, missing
# cluster module): every SQL_AG server is skipped, the other waves still run.
# -NoSql: also send no SQL query at all (the account must not be used).
function Stop-SqlWork {
    param([string]$Reason, [switch]$NoSql)
    $script:SqlStopReason = $Reason
    if ($NoSql) { $script:SqlDisabled = $Reason }
    Write-Log "$Reason - all SQL_AG servers are SKIPPED in this run (not rebooted); the other waves run." 'ERROR' -Code 'sql.stopped'
}

# Logs on with the given credential (logon type 9 or 3). Returns the token
# handle, or throws Win32Exception (NativeErrorCode = the Win32 error).
function Invoke-LogonUser {
    param([System.Management.Automation.PSCredential]$Credential, [int]$LogonType, [int]$Provider)
    $Name = $Credential.UserName
    $Domain = $null
    if ($Name -match '^([^\\]+)\\(.+)$') { $Domain = $Matches[1]; $Name = $Matches[2] }   # DOMAIN\user; user@domain stays as is
    $Ptr = [Runtime.InteropServices.Marshal]::SecureStringToGlobalAllocUnicode($Credential.Password)
    try {
        $Token = [IntPtr]::Zero
        if (-not [StagedRebootLogon]::LogonUser($Name, $Domain, $Ptr, $LogonType, $Provider, [ref]$Token)) {
            throw (New-Object ComponentModel.Win32Exception ([Runtime.InteropServices.Marshal]::GetLastWin32Error()))
        }
        return $Token
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeGlobalAllocUnicode($Ptr)
    }
}

# Reads -SqlCredential / -SqlCredentialFile, checks the password where this
# host can, and sets $SqlIdentity for Invoke-SqlQuery. A credential that is
# certainly wrong (or unreadable) skips all SQL_AG work (Stop-SqlWork).
function Initialize-SqlCredential {
    $Cred = $SqlCredential
    if ($SqlCredentialFile) {
        try { $Cred = Import-Clixml -LiteralPath $SqlCredentialFile -ErrorAction Stop }
        catch { Stop-SqlWork "SQL credential file could not be read: $(Get-InnermostMessage $_.Exception) (only the Windows user that created it, on the same computer, can read it)" -NoSql; return }
        if ($Cred -isnot [System.Management.Automation.PSCredential]) { Stop-SqlWork 'SQL credential file does not hold a credential (create it with Get-Credential | Export-Clixml)' -NoSql; return }
    }
    if (-not $Cred -or $Cred -eq [System.Management.Automation.PSCredential]::Empty) { return }
    if (-not ('StagedRebootLogon' -as [type])) { Add-Type -TypeDefinition $LogonUserCode }

    $User = $Cred.UserName
    # The account is never written to the debug bundle in clear text
    Register-SqlAccountName $User

    # The shape of the name (never the name itself), so a missing or wrong
    # domain part can be seen in the debug bundle
    $Format = if ($User -match '^[^\\]+\\.+$') { 'DOMAIN\user' } elseif ($User -match '^[^@]+@.+$') { 'user@domain (UPN)' } else { 'user only, NO domain' }
    $DomPart = if ($User -match '^([^\\]+)\\') { $Matches[1] } elseif ($User -match '@(.+)$') { $Matches[1] } else { '' }
    $SameAsHost = $DomPart -and ($DomPart -in @($env:USERDOMAIN, $env:USERDNSDOMAIN))
    $SameAsTargets = $DomPart -and $DomainCore -and ($DomainCore -like "$DomPart*" -or $DomPart -like "*$DomainCore")
    Write-Log "SQL account format: $Format | same domain as this host's user: $(if ($SameAsHost) { 'yes' } else { 'no' }) | matches the -DomainSuffix domain: $(if ($SameAsTargets) { 'yes' } elseif ($Format -eq 'DOMAIN\user') { 'cannot tell (NetBIOS name)' } else { 'no' })" 'DEBUG' -Code 'prereq.sqlcred.format'
    if ($Format -eq 'user only, NO domain') {
        Write-Log "SQL account has no domain part - give it as DOMAIN\user (or user@domain), otherwise Windows does not know which domain to log on to." 'WARN' -Code 'prereq.sqlcred.nodomain'
    }

    # 1. Password check with a network logon (type 3). Works when this host's
    #    domain can reach the account's domain; other failures only warn.
    try {
        $T = Invoke-LogonUser -Credential $Cred -LogonType 3 -Provider 0
        $null = [StagedRebootLogon]::CloseHandle($T)
        Write-Log "SQL account ${User}: password checked." 'DEBUG' -Code 'prereq.sqlcred.verified'
    } catch {
        $Err = $_.Exception.InnerException
        if (-not $Err) { $Err = $_.Exception }
        $Code = if ($Err -is [ComponentModel.Win32Exception]) { $Err.NativeErrorCode } else { 0 }
        # 1327 restriction, 1330 password expired, 1331 disabled, 1909 locked out:
        # certain. 1326 (bad user name or password) is certain only for an account
        # of this host's own domain or a local one: for a domain this host cannot
        # reach through a trust, Windows also answers 1326.
        $OwnDomain = $DomPart -in @('', '.', $env:COMPUTERNAME, $env:USERDOMAIN, $env:USERDNSDOMAIN)
        if ($Code -in 1327, 1330, 1331, 1909 -or ($Code -eq 1326 -and $OwnDomain)) {
            Stop-SqlWork "SQL account ${User}: $($Err.Message.TrimEnd('.')) (Win32 error $Code)" -NoSql
            return
        }
        Write-Log "SQL account ${User}: password could not be checked on this host ($($Err.Message.TrimEnd('.'))). A wrong password shows at the first SQL connection." 'WARN' -Code 'prereq.sqlcred.unverified'
    }

    # 2. Network-only logon used for every SQL connection
    try {
        $T = Invoke-LogonUser -Credential $Cred -LogonType 9 -Provider 3
        try { $script:SqlIdentity = New-Object System.Security.Principal.WindowsIdentity($T) }
        finally { $null = [StagedRebootLogon]::CloseHandle($T) }
    } catch {
        Stop-SqlWork "SQL account ${User}: network logon failed: $(Get-InnermostMessage $_.Exception)" -NoSql
        return
    }
    Write-Log "SQL connections use the account $User (Windows authentication, like runas /netonly). Cluster, server checks and reboots use $env:USERDOMAIN\$env:USERNAME." 'INFO' -Code 'prereq.sqlcred'
}

# Text for a failed SQL call. SqlClient tries TCP first and then named pipes
# (over SMB, TCP 445); when TCP does not answer, its exception names only the
# named-pipes error (e.g. "The user name or password is incorrect" from the
# SMB logon), which hides the real first problem.
function Get-SqlOpenErrorText {
    param($Exception, [long]$Ms)
    $Inner = Get-InnermostMessage $Exception
    $All = ''
    $E = $Exception
    while ($E) { $All += " $($E.Message)"; $E = $E.InnerException }
    if ($All -match 'Named Pipes Provider' -and $Ms -ge 8000) {
        return "TCP to SQL did not answer within 10 s (port blocked, or SQL does not listen there); the named-pipes fallback over SMB then failed: $Inner"
    }
    return $Inner
}

# Runs a query and outputs one DataRow per result row (callers wrap in @()).
# Logs connect/query timings (TRACE), result rows (TRACE), failures (DEBUG).
# Names found in the result (AGs, replicas, cluster) get aliases BEFORE logging.
function Invoke-SqlQuery {
    param(
        [string]$Instance,
        [string]$Query,
        [hashtable]$Parameters = @{},
        [int]$TimeoutSeconds = 30,
        [switch]$NonQuery,
        [string]$Name = 'adhoc'
    )
    if ($script:SqlDisabled) { throw "SQL not used in this run ($script:SqlDisabled)" }
    $Sw = New-Stopwatch
    # $null for a named instance: no fixed port to check up front
    $Tcp = Get-SqlTcpTarget $Instance
    $Builder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    # tcp: forces TCP. Without it SqlClient falls back to named pipes over SMB
    # when TCP fails, and that SMB logon sends the SQL account (1326 / access
    # denied / AD bad-password count) even though SQL itself was never reached.
    $Builder['Data Source']         = if ($Instance -match '^tcp:') { $Instance } else { "tcp:$Instance" }
    $Builder['Initial Catalog']     = 'master'
    $Builder['Integrated Security'] = $true
    $Builder['Connect Timeout']     = 10
    $Builder['Application Name']    = 'Staged-Reboot'

    $Conn = New-Object System.Data.SqlClient.SqlConnection($Builder.ConnectionString)
    try {
        # Port check BEFORE the connection: when the SQL port is closed from this
        # host, stop here - the SQL account is not used, so a blocked port can
        # never count as a bad password or lock the account out.
        if ($Tcp) {
            try { $PortMs = Test-TcpPort -ComputerName $Tcp.Host -Port $Tcp.Port -TimeoutMs 3000 }
            catch { throw "SQL port check: TCP $($Tcp.Port) is not reachable from this host ($(Get-InnermostMessage $_.Exception)) - not connected, the SQL account was not used" }
            if (-not $SqlSeen.ContainsKey($Instance)) { Write-Log "[SQL][$Instance] Port check: TCP $($Tcp.Port) open ($PortMs ms)" 'TRACE' -Code 'sql.port' }
        }
        if ($SqlIdentity) {
            # -SqlCredential: authenticate as that account. Windows sends the
            # credentials only while the connection opens; the open connection
            # stays that account's session after Undo(). Connection pooling is
            # safe: every SQL connection of the run is opened this way.
            # After one password-type failure the account is not tried again in
            # this run: each retry would count as a bad password in AD and could
            # lock the account out.
            if ($script:SqlCredBlocked) { throw "SQL account not used again in this run (it failed before: $script:SqlCredBlocked)" }
            $Imp = $SqlIdentity.Impersonate()
            try { $Conn.Open() }
            catch {
                $Why = Get-InnermostMessage $_.Exception
                if ($Why -match 'untrusted domain|user name or password is incorrect|logon failure|account is (currently )?locked|password has expired|account is disabled') {
                    $script:SqlCredBlocked = $Why
                    $Path = if ((Get-SqlOpenErrorText $_.Exception $Sw.ElapsedMilliseconds) -ne $Why) { ' (at the SMB logon of the named-pipes fallback, after TCP did not answer)' } else { '' }
                    Write-Log "[SQL][$Instance] SQL account rejected$Path`: $Why - it is not tried again in this run (avoids an AD lockout). Check the user name (DOMAIN\user) and password." 'ERROR' -Code 'sql.cred.rejected'
                }
                throw
            }
            finally { $Imp.Undo() }
        } else {
            $Conn.Open()
        }
        $OpenMs = $Sw.ElapsedMilliseconds
        if (-not $SqlSeen.ContainsKey($Instance)) {
            $SqlSeen[$Instance] = $true
            Write-Log "[SQL][$Instance] First connection: server version $($Conn.ServerVersion), open took $OpenMs ms" 'DEBUG' -Code 'sql.connect'
        }
        $Cmd = $Conn.CreateCommand()
        $Cmd.CommandText    = $Query
        $Cmd.CommandTimeout = $TimeoutSeconds
        foreach ($Key in $Parameters.Keys) { $null = $Cmd.Parameters.AddWithValue("@$Key", $Parameters[$Key]) }

        if ($NonQuery) {
            $Affected = $Cmd.ExecuteNonQuery()
            Write-Log "[SQL][$Instance] $Name executed in $($Sw.ElapsedMilliseconds) ms (open $OpenMs ms)" 'DEBUG' -Code 'sql.exec' -Data ([ordered]@{ query = $Name; params = $Parameters; ms = $Sw.ElapsedMilliseconds; affected = $Affected })
            return
        }

        $Table  = New-Object System.Data.DataTable
        $Reader = $Cmd.ExecuteReader()
        try { $Table.Load($Reader) } finally { $Reader.Close() }

        foreach ($Row in $Table.Rows) {
            foreach ($Col in $Table.Columns) {
                $V = $Row[$Col]
                if ($V -is [DBNull]) { continue }
                switch -Regex ($Col.ColumnName) {
                    '^ag_name$'                          { $null = Register-Alias -Name ([string]$V) -Kind 'AG' }
                    '^cluster_name$'                     { $null = Register-HostAlias -Name ([string]$V) -Kind 'CLU' }
                    'replica|^server_name$|^physical_name$' { Register-SqlName ([string]$V) }
                }
            }
        }
        Write-Log "[SQL][$Instance] $Name -> $($Table.Rows.Count) row(s) in $($Sw.ElapsedMilliseconds) ms (open $OpenMs ms)" 'TRACE' -Code 'sql.query' -Data ([ordered]@{ query = $Name; params = $Parameters; rows = @($Table.Rows) })
        foreach ($Row in $Table.Rows) { $Row }
    } catch {
        $D = Get-ErrorDetail $_
        $D.query = $Name
        $D.ms    = $Sw.ElapsedMilliseconds
        $D.params = $Parameters
        $Text = Get-SqlOpenErrorText $_.Exception $Sw.ElapsedMilliseconds
        Write-Log "[SQL][$Instance] $Name FAILED after $($Sw.ElapsedMilliseconds) ms: $Text" 'DEBUG' -Code 'sql.error' -Data $D
        if ($Text -ne (Get-InnermostMessage $_.Exception)) { throw $Text }   # full chain is in the DEBUG line above
        throw
    } finally {
        $Conn.Dispose()
    }
}

# Host and TCP port of a SQL instance (pre-flight probe and Invoke-SqlQuery):
# "host,port", or 1433 for a default instance. $null for a named instance
# ("host\name"), whose port comes from the SQL Browser.
function Get-SqlTcpTarget {
    param([string]$Instance)
    $H, $P = ($Instance -replace '^tcp:', '') -split ',', 2
    if ($H -match '\\') { return $null }
    return [PSCustomObject]@{ Host = $H; Port = $(if ($P) { [int]$P } else { 1433 }) }
}

# replica_server_name is HOST or HOST\INSTANCE; short host names get the domain suffix.
function Resolve-SqlInstance {
    param([string]$Name)
    $HostPart, $InstancePart = $Name -split '\\', 2
    $HostPart = ConvertTo-Fqdn $HostPart
    Register-SqlName $Name
    if ($InstancePart) { return "$HostPart\$InstancePart" }
    return $HostPart
}

function Get-AgHealth {
    param([string]$PrimaryInstance, [string]$AgName)
    $Row = @(Invoke-SqlQuery -Name 'ag-health' -Instance $PrimaryInstance -Query $SqlQueryAgHealth -Parameters @{ ag = $AgName }) | Select-Object -First 1
    if ($null -eq $Row) { return 'UNKNOWN' }
    return [string]$Row.ag_health
}

# Health of one AG as seen from its current primary (the only authoritative view).
function Get-AgHealthForRow {
    param($AgRow)
    $PrimaryName = [string]$AgRow.primary_replica
    if (-not $PrimaryName) { return 'UNKNOWN (primary not known)' }
    return Get-AgHealth -PrimaryInstance (Resolve-SqlInstance $PrimaryName) -AgName ([string]$AgRow.ag_name)
}

# One-line summary for logs and the report. Never throws.
function Get-SqlAgSummary {
    param([string]$Instance)
    try {
        $Ags = @(Invoke-SqlQuery -Name 'local-ags' -Instance $Instance -Query $SqlQueryLocalAgs)
        if ($Ags.Count -eq 0) { return [PSCustomObject]@{ Text = 'No availability groups'; AllHealthy = $true } }
        $AllHealthy = $true
        $Parts = foreach ($Ag in $Ags) {
            $Health = 'UNKNOWN'
            try { $Health = Get-AgHealthForRow -AgRow $Ag }
            catch { Write-Log "[SQL][$Instance] AG '$($Ag.ag_name)': health query failed: $(Get-InnermostMessage $_.Exception)" 'DEBUG' -Code 'sql.health.error' }
            if ($Health -ne 'HEALTHY') { $AllHealthy = $false }
            "$($Ag.ag_name)=$($Ag.local_role)/$Health"
        }
        return [PSCustomObject]@{ Text = ($Parts -join '; '); AllHealthy = $AllHealthy }
    } catch {
        return [PSCustomObject]@{ Text = "SQL ERROR: $(Get-InnermostMessage $_.Exception)"; AllHealthy = $false }
    }
}

function Get-MaxValue {
    param($Rows, [string]$Column)
    $Values = @($Rows | ForEach-Object { $_.$Column } | Where-Object { $null -ne $_ -and $_ -isnot [DBNull] })
    if ($Values.Count -eq 0) { return $null }
    return ($Values | Measure-Object -Maximum).Maximum
}

# Replica + database state of one AG (read on the given instance, normally the
# primary, which sees all replicas). Never throws.
function Write-AgDiagnostics {
    param([string]$Instance, [string]$AgName, [string]$Label, [string]$Level = 'DEBUG')
    if ($LevelRank[$Level] -lt $FileMinRank) { return }
    try {
        $Reps = @(Invoke-SqlQuery -Name 'ag-replicas' -Instance $Instance -Query $SqlQueryAgReplicas -Parameters @{ ag = $AgName })
        $Dbs  = @(Invoke-SqlQuery -Name 'ag-db-states' -Instance $Instance -Query $SqlQueryAgDbStates -Parameters @{ ag = $AgName })
        $Summary = @(foreach ($R in $Reps) {
            $Rn   = [string]$R.replica_server_name
            $Mine = @($Dbs | Where-Object { [string]$_.replica_server_name -eq $Rn })
            [ordered]@{
                replica          = $Rn
                role             = [string]$R.role_desc
                mode             = [string]$R.availability_mode_desc
                failover_mode    = [string]$R.failover_mode_desc
                operational      = [string]$R.operational_state_desc
                sync_health      = [string]$R.synchronization_health_desc
                connected        = [string]$R.connected_state_desc
                databases        = $Mine.Count
                db_states        = (@($Mine | Group-Object -Property synchronization_state_desc | ForEach-Object { "$($_.Name)=$($_.Count)" }) -join ', ')
                suspended        = @($Mine | Where-Object { $_.is_suspended -eq $true }).Count
                max_log_send_kb  = Get-MaxValue $Mine 'log_send_queue_size'
                max_redo_kb      = Get-MaxValue $Mine 'redo_queue_size'
            }
        })
        Write-Log "[SQL][AG $AgName] ${Label}: $($Reps.Count) replica(s), $($Dbs.Count) database replica state(s)" $Level -Code 'sql.ag.diag' -Data ([ordered]@{ label = $Label; read_on = $Instance; replicas = $Summary })
        if ($FileMinRank -eq 0 -and $Dbs.Count -gt 0) {
            Write-Log "[SQL][AG $AgName] ${Label}: database states" 'TRACE' -Code 'sql.ag.dbs' -Data ([ordered]@{ label = $Label; databases = $Dbs })
        }
    } catch {
        Write-Log "[SQL][AG $AgName] ${Label}: diagnostics failed: $(Get-InnermostMessage $_.Exception)" 'DEBUG' -Code 'sql.ag.diag.error'
    }
}

# Cluster node name of a server. Usually its short host name; a host name
# longer than 15 characters can appear in the cluster as its NetBIOS form
# (first 15 characters), so for those the node list is asked once.
$ClusterNodeNames = @{}
function Get-ClusterNodeName {
    param([string]$Server)
    $Short = Get-ShortName $Server
    if ($Short.Length -le 15 -or -not $ClusterModuleOk) { return $Short }
    if ($ClusterNodeNames.ContainsKey($Server)) { return $ClusterNodeNames[$Server] }
    try {
        $Names = @(Get-ClusterNode -Cluster $Server -ErrorAction Stop | ForEach-Object { [string]$_.Name })
        foreach ($Want in @($Short, $Short.Substring(0, 15))) {
            $Hit = @($Names | Where-Object { $_ -eq $Want }) | Select-Object -First 1
            if ($Hit) {
                $ClusterNodeNames[$Server] = $Hit   # cached only when found
                if ($Hit.Length -lt $Short.Length) { Write-Log "[Cluster][$Server] Node name in the cluster is the 15-character NetBIOS form." 'DEBUG' -Code 'cluster.nodename' }
                return $Hit
            }
        }
    } catch {}
    return $Short
}

# Node state as text (Up / Paused / Down / Joining / Unknown ...). Never throws.
function Get-ClusterNodeStateText {
    param([string]$Server)
    if (-not $ClusterModuleOk) { return 'Unknown (FailoverClusters module missing)' }
    try { return [string](Get-ClusterNode -Name (Get-ClusterNodeName $Server) -Cluster $Server -ErrorAction Stop).State }
    catch { return "Unknown ($(Get-InnermostMessage $_.Exception))" }
}

# Cluster roles in Failed state, one "name (owner X)" each (empty = none).
# Throws when the role list cannot be read; callers wrap the result in @().
# A node cannot be drained while a role is Failed: the role cannot move, so
# the drain never completes. An offline quorum witness share makes the core
# 'Cluster Group' Failed - seen in a live run that hung 20 minutes on it.
function Get-FailedClusterRoles {
    param([string]$Server)
    $Failed = @(Get-ClusterGroup -Cluster $Server -ErrorAction Stop | Where-Object { [string]$_.State -eq 'Failed' })
    return @($Failed | ForEach-Object { "$($_.Name) (owner $($_.OwnerNode))" })
}

# Roles a node still owns, one "name (state)" each. Never throws.
function Get-ClusterRolesOnNode {
    param([string]$Server, [string]$NodeName)
    try {
        $On = @(Get-ClusterGroup -Cluster $Server -ErrorAction Stop | Where-Object { [string]$_.OwnerNode -eq $NodeName })
        return @($On | ForEach-Object { "$($_.Name) ($($_.State))" })
    } catch { return @("role list not readable: $(Get-InnermostMessage $_.Exception)") }
}

# Cluster name, quorum, every node and every role with owner/state. Never throws.
function Write-ClusterDiagnostics {
    param([string]$Server, [string]$Label, [string]$Level = 'DEBUG')
    if (-not $ClusterModuleOk -or $LevelRank[$Level] -lt $FileMinRank) { return }
    $Sw = New-Stopwatch
    try {
        $Cl = Get-Cluster -Name $Server -ErrorAction Stop
        $null = Register-HostAlias -Name ([string]$Cl.Name) -Kind 'CLU'
        $Nodes = @(Get-ClusterNode -Cluster $Server -ErrorAction Stop)
        foreach ($N in $Nodes) { $null = Register-HostAlias -Name ([string]$N.Name) }
        $Groups = @(Get-ClusterGroup -Cluster $Server -ErrorAction Stop)
        foreach ($G in $Groups) {
            $Gn = [string]$G.Name
            if ($Gn -notin @('Cluster Group', 'Available Storage')) { $null = Register-Alias -Name $Gn -Kind 'ROLE' }
        }
        $Quorum = $null
        try { $Quorum = Get-ClusterQuorum -Cluster $Server -ErrorAction Stop } catch {}

        $Data = [ordered]@{
            label           = $Label
            ms              = $Sw.ElapsedMilliseconds
            cluster         = [string]$Cl.Name
            quorum_type     = if ($Quorum) { [string]$Quorum.QuorumType } else { 'Unknown' }
            quorum_resource = if ($Quorum -and $Quorum.QuorumResource) { [string]$Quorum.QuorumResource.Name } else { '' }
            nodes           = @($Nodes | ForEach-Object { [ordered]@{ name = [string]$_.Name; state = [string]$_.State; drain = [string]$_.DrainStatus; node_weight = $_.NodeWeight; dynamic_weight = $_.DynamicWeight } })
            roles           = @($Groups | ForEach-Object { [ordered]@{ name = [string]$_.Name; owner = [string]$_.OwnerNode; state = [string]$_.State } })
        }
        Write-Log "[Cluster][$Server] ${Label}: $($Nodes.Count) node(s), $($Groups.Count) role(s)" $Level -Code 'cluster.diag' -Data $Data
    } catch {
        Write-Log "[Cluster][$Server] ${Label}: diagnostics failed: $(Get-InnermostMessage $_.Exception)" 'DEBUG' -Code 'cluster.diag.error' -Data (Get-ErrorDetail $_)
    }
}

# Checks the clusters of all SQL_AG servers before anything is rebooted.
# Returns one text per problem (empty = fine) and puts the servers that must
# not be rebooted in this run into $ClusterSkip. Never throws.
#  * A node of such a cluster that is in the CSV but in a NON-SQL_AG wave would
#    get a plain reboot: no AG failover, no pause/drain, and its shutdown can
#    hang for a long time on the cluster drain.
#  * A node that is paused or being drained means something else (another
#    tool, a person, an earlier run) is working on the cluster right now.
#  * A role in Failed state (e.g. 'Cluster Group' with an offline witness)
#    cannot move, so no node of the cluster could be drained.
# Cluster node names are NetBIOS names (max 15 characters), so CSV names are
# compared by their short name and by its first 15 characters.
function Test-SqlClusterLayout {
    $Problems = New-Object System.Collections.Generic.List[string]
    if (-not $ClusterModuleOk) { return }   # callers wrap the result in @()
    $ByNode = @{}
    foreach ($S in $State.Keys) {
        $Short = (Get-ShortName $S).ToUpperInvariant()
        $ByNode[$Short] = $S
        if ($Short.Length -gt 15) { $ByNode[$Short.Substring(0, 15)] = $S }
    }
    $Seen = @{}
    foreach ($Server in @($State.Keys | Where-Object { $State[$_].Wave -like $SqlWaveTag })) {
        try { $Nodes = @(Get-ClusterNode -Cluster $Server -ErrorAction Stop) }
        catch {
            Write-Log "[Cluster][$Server] cluster layout check: node list not readable ($(Get-InnermostMessage $_.Exception)) - not checked." 'WARN' -Code 'cluster.layout.error'
            continue
        }
        $Members = New-Object System.Collections.Generic.List[string]   # CSV servers that are nodes of this cluster
        $Busy    = $null
        $NewCluster = $false
        foreach ($N in $Nodes) {
            $NodeName = [string]$N.Name
            $null = Register-HostAlias -Name $NodeName
            $Key = $NodeName.ToUpperInvariant()
            if ($Seen.ContainsKey($Key)) { continue }
            $Seen[$Key] = $true
            $NewCluster = $true
            $InCsv = $ByNode[$Key]
            if ($InCsv) { $Members.Add($InCsv) }
            if ($InCsv -and $State[$InCsv].Wave -notlike $SqlWaveTag) {
                $Problems.Add("$InCsv is a node of the cluster of $Server but is in wave '$($State[$InCsv].Wave)', not a SQL_AG wave: a plain reboot would skip AG failover and cluster pause, so it is SKIPPED (not rebooted). Put it in the SQL_AG wave of $Server.")
                $ClusterSkip[$InCsv] = "cluster node of $Server in non-SQL_AG wave '$($State[$InCsv].Wave)'"
            }
            $NodeState = [string]$N.State
            $Drain = [string]$N.DrainStatus
            if ($NodeState -eq 'Paused' -or $Drain -eq 'InProgress') {
                $Problems.Add("Cluster node $NodeName (cluster of $Server) is $NodeState, drain $Drain - something else is working on this cluster now (another tool, a person, or a shutdown that is waiting for the drain). All servers of this cluster in the CSV are SKIPPED.")
                $Busy = "cluster of $Server is busy (node $NodeName $NodeState, drain $Drain)"
            }
        }
        # Roles: once per cluster (the nodes of a cluster seen before were checked with it)
        if ($NewCluster) {
            $Failed = @()
            try { $Failed = @(Get-FailedClusterRoles -Server $Server) }
            catch { Write-Log "[Cluster][$Server] cluster layout check: role list not readable ($(Get-InnermostMessage $_.Exception)) - roles not checked." 'WARN' -Code 'cluster.layout.error' }
            if ($Failed.Count -gt 0) {
                $Problems.Add("Cluster of $Server has role(s) in Failed state: $($Failed -join ', '). A node of this cluster cannot be drained while a role is Failed (an offline quorum witness makes 'Cluster Group' Failed). All servers of this cluster in the CSV are SKIPPED. Bring the role online first (Start-ClusterGroup), then run again.")
                if (-not $Busy) { $Busy = "cluster of $Server has Failed role(s): $($Failed -join ', ')" }
            }
        }
        if ($Busy) { foreach ($M in $Members) { $ClusterSkip[$M] = $Busy } }
    }
    return $Problems.ToArray()   # one string per problem; callers wrap in @()
}

# Instance info + every AG on the node + cluster. Never throws.
function Write-SqlNodeDiagnostics {
    param([string]$Server, $St, [string]$Label)
    if ($LevelRank['DEBUG'] -lt $FileMinRank) { return }
    try {
        $Info = @(Invoke-SqlQuery -Name 'server-info' -Instance $St.SqlInstance -Query $SqlQueryServerInfo) | Select-Object -First 1
        Write-Log "[SQL][$Server] ${Label}: instance $($St.SqlInstance) info" 'DEBUG' -Code 'sql.server.info' -Data ([ordered]@{ label = $Label; info = $Info })
    } catch {
        Write-Log "[SQL][$Server] ${Label}: instance info failed: $(Get-InnermostMessage $_.Exception)" 'DEBUG' -Code 'sql.server.info.error'
    }
    try {
        foreach ($Ag in @(Invoke-SqlQuery -Name 'local-ags' -Instance $St.SqlInstance -Query $SqlQueryLocalAgs)) {
            if ([string]$Ag.primary_replica) {
                Write-AgDiagnostics -Instance (Resolve-SqlInstance ([string]$Ag.primary_replica)) -AgName ([string]$Ag.ag_name) -Label $Label
            }
        }
    } catch {
        Write-Log "[SQL][$Server] ${Label}: AG list failed: $(Get-InnermostMessage $_.Exception)" 'DEBUG' -Code 'sql.ags.error'
    }
    Write-ClusterDiagnostics -Server $Server -Label $Label
}

# Resume a paused node (no failback). Throws if it does not end up Up.
function Resume-SqlClusterNode {
    param([string]$Server, $St)
    $NodeName = Get-ClusterNodeName $Server
    $Node = Get-ClusterNode -Name $NodeName -Cluster $Server -ErrorAction Stop
    Write-Log "[SQL][$Server] Cluster node '$NodeName' state before resume: $($Node.State)" 'DEBUG' -Code 'cluster.resume.before'
    if ([string]$Node.State -eq 'Paused') {
        $null = Invoke-Timed "Resume-ClusterNode $NodeName -Failback NoFailback" { Resume-ClusterNode -Name $NodeName -Cluster $Server -Failback NoFailback -ErrorAction Stop }
        $Node = Get-ClusterNode -Name $NodeName -Cluster $Server -ErrorAction Stop
    }
    if ([string]$Node.State -ne 'Up') { throw "Cluster node '$NodeName' state is $($Node.State) after resume." }
    $St.SqlPaused = $false
    Add-Timeline $St 'cluster.resumed'
    Write-Log "[SQL][$Server] Cluster node '$NodeName' resumed (Up). Roles were NOT failed back."
}

# Polls a node whose drain was started until the drain is Completed or Failed,
# or the time limit is up, and returns the last node object (its DrainStatus
# says which). About once a minute it logs the roles still on the node, so a
# hang shows what holds it. Throws only when the node cannot be read.
function Wait-ClusterDrain {
    param([string]$Server, [string]$NodeName, [int]$TimeoutMinutes)
    $Deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    $Poll = 0
    while ($true) {
        $Poll++
        $Node  = Get-ClusterNode -Name $NodeName -Cluster $Server -ErrorAction Stop
        $Drain = [string]$Node.DrainStatus
        # No DrainStatus at all: nothing to wait for (the caller checked it the same way before)
        if (-not $Drain -or $Drain -in @('Completed', 'Failed')) { return $Node }
        if ($Poll % 4 -eq 1) {
            Write-Log "[SQL][$Server] Drain check #${Poll}: $Drain, role(s) still on '$NodeName': $(@(Get-ClusterRolesOnNode -Server $Server -NodeName $NodeName) -join ', ')" 'DEBUG' -Code 'cluster.drain.poll'
        } else {
            Write-Log "[SQL][$Server] Drain check #${Poll}: $Drain" 'TRACE' -Code 'cluster.drain.poll'
        }
        if ((Get-Date) -ge $Deadline) { return $Node }
        Start-Sleep -Seconds $PollIntervalSeconds
    }
}

# ALTER AVAILABILITY GROUP ... FAILOVER on the target replica (planned manual
# failover, no data loss), then wait up to 5 min until the target reports
# PRIMARY. Returns the ALTER time in ms. Throws if it is not confirmed.
function Invoke-AgFailover {
    param([string]$Target, [string]$AgName, [string]$Tag)
    $Sw = New-Stopwatch
    $Escaped = $AgName.Replace(']', ']]')
    Invoke-SqlQuery -Name 'ag-failover' -Instance $Target -Query "ALTER AVAILABILITY GROUP [$Escaped] FAILOVER;" -TimeoutSeconds 600 -NonQuery
    $AlterMs = $Sw.ElapsedMilliseconds
    $Deadline = (Get-Date).AddMinutes(5)
    $Role = ''
    $Poll = 0
    while ((Get-Date) -lt $Deadline) {
        $Poll++
        try {
            $Row  = @(Invoke-SqlQuery -Name 'local-role' -Instance $Target -Query $SqlQueryLocalRole -Parameters @{ ag = $AgName }) | Select-Object -First 1
            $Role = if ($Row) { [string]$Row.role_desc } else { '' }
        } catch { $Role = "query failed: $(Get-InnermostMessage $_.Exception)" }
        Write-Log "$Tag AG '$AgName' role check #${Poll} on ${Target}: '$Role'" 'TRACE' -Code 'sql.failover.poll'
        if ($Role -eq 'PRIMARY') { return $AlterMs }
        Start-Sleep -Seconds 5
    }
    throw "$Tag AG '$AgName': failover to $Target not confirmed (role: '$Role')."
}

# Remembers where an AG was primary before this run moved it off a node for
# its reboot. Only the first move counts: if the AG moves again later in the
# run, it still goes back to where it was before the run.
function Add-FailBack {
    param([string]$AgName, [string]$Server, $St, [string]$Replica, [string]$MovedTo)
    if ($script:FailBacks.Contains($AgName)) { return }
    $script:FailBacks[$AgName] = [PSCustomObject]@{ Ag = $AgName; Server = $Server; Instance = $St.SqlInstance; Replica = $Replica; MovedTo = $MovedTo }
}

# Fails one AG back to the instance it was primary on before the run ($Fb from
# Add-FailBack), with the same checks as the failover before a reboot: the AG
# HEALTHY, the original replica synchronous-commit, HEALTHY, CONNECTED and all
# databases failover-ready. Then waits until the AG is HEALTHY again. Returns a
# short result; throws when it is not safe or not confirmed.
function Move-AgToHome {
    param($Fb)
    $Tag  = "[SQL][$($Fb.Server)]"
    $Name = [string]$Fb.Ag
    $HomeInst = [string]$Fb.Instance
    $Row  = @(Invoke-SqlQuery -Name 'local-ags' -Instance $HomeInst -Query $SqlQueryLocalAgs) | Where-Object { [string]$_.ag_name -eq $Name } | Select-Object -First 1
    if (-not $Row) { throw "$Tag AG '$Name' is not on $HomeInst any more." }
    if ([string]$Row.local_role -eq 'PRIMARY') { return 'already PRIMARY on its original node' }
    $Health = Get-AgHealthForRow -AgRow $Row
    if ($Health -ne 'HEALTHY') { throw "$Tag AG '$Name' is $Health (not HEALTHY)." }

    $Why = @()
    $Me  = @(Invoke-SqlQuery -Name 'ag-replicas' -Instance $HomeInst -Query $SqlQueryAgReplicas -Parameters @{ ag = $Name }) | Where-Object { [string]$_.replica_server_name -eq [string]$Row.local_replica } | Select-Object -First 1
    if (-not $Me) { $Why += 'replica state not readable' } else {
        if ([string]$Me.availability_mode_desc -ne 'SYNCHRONOUS_COMMIT') { $Why += "mode $($Me.availability_mode_desc)" }
        if ([string]$Me.synchronization_health_desc -ne 'HEALTHY')       { $Why += "health $($Me.synchronization_health_desc)" }
        if ([string]$Me.connected_state_desc -ne 'CONNECTED')            { $Why += "connection $($Me.connected_state_desc)" }
    }
    $Ready = @(Invoke-SqlQuery -Name 'failover-ready' -Instance $HomeInst -Query $SqlQueryFailoverReady -Parameters @{ ag = $Name }) | Select-Object -First 1
    if ($null -eq $Ready -or [int]$Ready.total -ne [int]$Ready.ready) { $Why += "failover-ready databases $($Ready.ready)/$($Ready.total)" }
    if ($Why.Count -gt 0) { throw "$Tag AG '$Name': the original primary is not ready ($($Why -join ', '))." }

    Write-Log "$Tag Failing AG '$Name' back to $HomeInst (primary now: $($Row.primary_replica))..."
    $Sw = New-Stopwatch
    $null = Invoke-AgFailover -Target $HomeInst -AgName $Name -Tag $Tag
    $FailoverS = [math]::Round($Sw.Elapsed.TotalSeconds)
    Write-AgDiagnostics -Instance $HomeInst -AgName $Name -Label 'after fail back'

    $Deadline = (Get-Date).AddMinutes($SqlSyncTimeoutMinutes)
    $Health   = ''
    while ($true) {
        try { $Health = Get-AgHealth -PrimaryInstance $HomeInst -AgName $Name }
        catch { $Health = "UNKNOWN ($(Get-InnermostMessage $_.Exception))" }
        if ($Health -eq 'HEALTHY' -or (Get-Date) -ge $Deadline) { break }
        Write-Log "$Tag AG '$Name' after fail back: $Health" 'TRACE' -Code 'sql.failback.poll'
        Start-Sleep -Seconds $PollIntervalSeconds
    }
    if ($Health -ne 'HEALTHY') { throw "$Tag AG '$Name' is PRIMARY on $HomeInst again but not HEALTHY within $SqlSyncTimeoutMinutes min ($Health)." }
    return "failed back from $($Fb.MovedTo), PRIMARY again ($FailoverS s, HEALTHY after $([math]::Round($Sw.Elapsed.TotalSeconds)) s)"
}

# End of Stage 2: every AG this run failed over goes back to the node it was
# primary on before the run, so the run leaves the primaries where it found
# them. Not done when the run aborted, SQL_AG work was stopped or the original
# node had an error (the cluster may be degraded - a person decides then).
# Never throws; the result goes into the FailBack column of the original node.
function Invoke-SqlFailBack {
    if ($script:FailBacks.Count -eq 0) { return }
    $Ctx.Wave = 'FAILBACK'
    Write-Log "=== SQL fail back: $($script:FailBacks.Count) AG(s) to the node they were primary on before the run ==="
    foreach ($Fb in @($script:FailBacks.Values)) {
        $Ctx.Server = $Fb.Server
        $St   = $State[$Fb.Server]
        $Tag  = "[SQL][$($Fb.Server)]"
        $Skip = if ($AbortReason) { 'the run was aborted' } elseif ($SqlStopReason) { "SQL_AG work was stopped ($SqlStopReason)" } elseif ($St.Error) { "error on this node ($($St.Error))" } else { $null }
        if ($DryRun) {
            $Text = "would fail back from $($Fb.MovedTo)"
            Write-Log "[DRY-RUN]$Tag Would fail AG '$($Fb.Ag)' back to $($Fb.Instance) (moved to $($Fb.MovedTo) for the reboot)."
        } elseif ($Skip) {
            $Text = "NOT failed back: $Skip"
            Write-Log "$Tag AG '$($Fb.Ag)' is left on its current primary, NOT failed back: $Skip. Fail it back by hand once the cluster is healthy." 'WARN' -Code 'sql.failback.skip'
        } else {
            try {
                $Text = Move-AgToHome -Fb $Fb
                Write-Log "$Tag AG '$($Fb.Ag)': $Text."
                Add-Timeline $St 'sql.failback' "AG $($Fb.Ag): $Text"
            } catch {
                $Text = "FAILED: $($_.Exception.Message)"
                Write-LogError "$Tag Fail back of AG '$($Fb.Ag)' FAILED, it stays on its current primary: $($_.Exception.Message)" $_
            }
        }
        $Line = "$($Fb.Ag) $Text"
        $St.FailBack = if ($St.FailBack) { "$($St.FailBack); $Line" } else { $Line }
    }
    $Ctx.Wave = ''; $Ctx.Server = ''
}

# Before the reboot: health gate -> fail over AGs this node is primary for ->
# pause + drain the cluster node. Any problem throws (the caller skips the node,
# or - when something was already changed - stops all further SQL_AG work).
function Enter-SqlMaintenance {
    param([string]$Server, $St)
    $Tag = "[SQL][$Server]"

    $Ags = @(Invoke-SqlQuery -Name 'local-ags' -Instance $St.SqlInstance -Query $SqlQueryLocalAgs)
    $St.SqlAgs = @($Ags | ForEach-Object { [string]$_.ag_name })
    Write-Log "$Tag Instance $($St.SqlInstance) hosts $($Ags.Count) AG(s): $($St.SqlAgs -join ', ')" 'DEBUG' -Code 'sql.ags' -Data ([ordered]@{ ags = $Ags })
    if ($Ags.Count -eq 0) { Write-Log "$Tag No availability groups found on instance $($St.SqlInstance)." 'WARN' }

    # 1. Health gate: every AG on this node must be HEALTHY (seen from its primary)
    foreach ($Ag in $Ags) {
        $Health = Get-AgHealthForRow -AgRow $Ag
        if ([string]$Ag.primary_replica) {
            Write-AgDiagnostics -Instance (Resolve-SqlInstance ([string]$Ag.primary_replica)) -AgName ([string]$Ag.ag_name) -Label 'health gate'
        }
        if ($Health -ne 'HEALTHY') {
            throw "$Tag AG '$($Ag.ag_name)' is $Health (not HEALTHY) - not touching this node."
        }
        Write-Log "$Tag AG '$($Ag.ag_name)': local role $($Ag.local_role), AG health HEALTHY."
    }

    # 2. Cluster gate: every OTHER cluster node must be Up
    $NodeName = Get-ClusterNodeName $Server
    if ($ClusterModuleOk) {
        Write-ClusterDiagnostics -Server $Server -Label 'before maintenance'
        $AllNodes = @(Invoke-Timed "Get-ClusterNode (all) via $Server" { Get-ClusterNode -Cluster $Server -ErrorAction Stop })
        $Others = @($AllNodes | Where-Object { $_.Name -ne $NodeName -and [string]$_.State -ne 'Up' })
        if ($Others.Count -gt 0) {
            throw "$Tag Other cluster node(s) not Up: $(($Others | ForEach-Object { "$($_.Name)=$($_.State)" }) -join ', ') - not touching this node."
        }
        # Checked again here: a role can fail between Stage 1 and this wave
        $Failed = @(Invoke-Timed "Get-ClusterGroup (Failed) via $Server" { Get-FailedClusterRoles -Server $Server })
        if ($Failed.Count -gt 0) {
            throw "$Tag Cluster role(s) in Failed state: $($Failed -join ', '). The node could not be drained (an offline quorum witness makes 'Cluster Group' Failed) - not touching this node. Bring the role online first (Start-ClusterGroup)."
        }
        Write-Log "$Tag Cluster gate passed: all $($AllNodes.Count - 1) other node(s) Up, no role Failed." 'DEBUG' -Code 'cluster.gate'
    }

    # 3. Fail over every AG where this node is PRIMARY, from SQL (not from the cluster)
    $FailoverSw    = New-Stopwatch
    $FailoverCount = 0
    foreach ($Ag in @($Ags | Where-Object { [string]$_.local_role -eq 'PRIMARY' })) {
        $AgName   = [string]$Ag.ag_name
        $Local    = [string]$Ag.local_replica
        $Replicas = @(Invoke-SqlQuery -Name 'ag-replicas' -Instance $St.SqlInstance -Query $SqlQueryAgReplicas -Parameters @{ ag = $AgName })

        $Candidates = New-Object System.Collections.Generic.List[object]
        foreach ($R in $Replicas) {
            $Why = @()
            if ([string]$R.replica_server_name -eq $Local)                      { $Why += 'this node' }
            if ([string]$R.availability_mode_desc -ne 'SYNCHRONOUS_COMMIT')     { $Why += "mode $($R.availability_mode_desc)" }
            if ([string]$R.synchronization_health_desc -ne 'HEALTHY')           { $Why += "health $($R.synchronization_health_desc)" }
            if ([string]$R.connected_state_desc -ne 'CONNECTED')                { $Why += "connection $($R.connected_state_desc)" }
            if ($Why.Count -eq 0) { $Candidates.Add($R) }
            Write-Log "$Tag AG '$AgName' replica $($R.replica_server_name): $(if ($Why.Count) { 'not a target (' + ($Why -join ', ') + ')' } else { 'failover candidate' })" 'DEBUG' -Code 'sql.failover.candidate'
        }

        $Target = $null
        foreach ($C in $Candidates) {
            $CandidateInstance = Resolve-SqlInstance ([string]$C.replica_server_name)
            try {
                $Ready = @(Invoke-SqlQuery -Name 'failover-ready' -Instance $CandidateInstance -Query $SqlQueryFailoverReady -Parameters @{ ag = $AgName }) | Select-Object -First 1
                Write-Log "$Tag AG '$AgName': $CandidateInstance failover-ready databases $($Ready.ready)/$($Ready.total)" 'DEBUG' -Code 'sql.failover.ready'
                if ($null -ne $Ready -and [int]$Ready.total -eq [int]$Ready.ready) { $Target = $CandidateInstance; break }
                Write-Log "$Tag AG '$AgName': $CandidateInstance not failover-ready ($($Ready.ready)/$($Ready.total) databases)." 'WARN'
            } catch {
                Write-Log "$Tag AG '$AgName': cannot query $CandidateInstance ($(Get-InnermostMessage $_.Exception))." 'WARN'
            }
        }
        if (-not $Target) {
            throw "$Tag AG '$AgName': no synchronous, healthy, failover-ready secondary - cannot move the primary off this node."
        }

        if ($DryRun) {
            Write-Log "[DRY-RUN]$Tag Would fail over AG '$AgName' to $Target, and fail it back at the end of the run."
            Add-FailBack -AgName $AgName -Server $Server -St $St -Replica $Local -MovedTo $Target
            continue
        }

        Write-Log "$Tag Failing over AG '$AgName' to $Target..."
        Add-Timeline $St 'sql.failover.start' "AG $AgName -> $Target"
        $AgSw = New-Stopwatch
        $St.SqlTouched = $true    # from here on, an error leaves the cluster in a changed state
        $AlterMs = Invoke-AgFailover -Target $Target -AgName $AgName -Tag $Tag
        Add-FailBack -AgName $AgName -Server $Server -St $St -Replica $Local -MovedTo $Target
        Add-Timeline $St 'sql.failover.done' "AG $AgName now PRIMARY on $Target (ALTER $AlterMs ms, confirmed after $($AgSw.ElapsedMilliseconds) ms)"
        Write-Log "$Tag AG '$AgName' is now PRIMARY on $Target."
        Write-AgDiagnostics -Instance $Target -AgName $AgName -Label 'after failover'
        $FailoverCount++
    }
    if ($FailoverCount -gt 0) { $St.Timing['FailoverSeconds'] = [math]::Round($FailoverSw.Elapsed.TotalSeconds) }

    # 4. Pause the cluster node and drain whatever roles are still on it
    if (-not $ClusterModuleOk) {
        Write-Log "[DRY-RUN]$Tag FailoverClusters module missing - cluster pause not simulated." 'WARN'
        return
    }
    $Node = Get-ClusterNode -Name $NodeName -Cluster $Server -ErrorAction Stop
    if ($DryRun) {
        Write-Log "[DRY-RUN]$Tag Would pause cluster node '$NodeName' (currently $($Node.State)) and drain its roles."
        return
    }
    Write-Log "$Tag Pausing cluster node '$NodeName' and draining roles (up to $ClusterDrainTimeoutMinutes min)..."
    $St.SqlPaused = $true     # set first, so the caller resumes the node (which also cancels a drain) if anything below fails
    $PauseSw = New-Stopwatch
    # No -Wait: it waits with no time limit, and a role that cannot move keeps
    # the drain InProgress for ever. Start the drain, then poll with a deadline.
    $null = Invoke-Timed "Suspend-ClusterNode $NodeName -Drain" { Suspend-ClusterNode -Name $NodeName -Cluster $Server -Drain -ErrorAction Stop }
    $Node = Wait-ClusterDrain -Server $Server -NodeName $NodeName -TimeoutMinutes $ClusterDrainTimeoutMinutes
    $St.Timing['ClusterPauseSeconds'] = [math]::Round($PauseSw.Elapsed.TotalSeconds)
    Write-ClusterDiagnostics -Server $Server -Label 'after pause'
    $Drain = [string]$Node.DrainStatus
    if ($Drain -and $Drain -ne 'Completed') {
        $Left = @(Get-ClusterRolesOnNode -Server $Server -NodeName $NodeName)
        $Why  = if ($Drain -eq 'Failed') { 'drain Failed' } else { "drain still $Drain after $ClusterDrainTimeoutMinutes min" }
        throw "$Tag Cluster node '$NodeName': $Why. Role(s) still on the node: $(if ($Left.Count) { $Left -join ', ' } else { 'none listed' }). The node is resumed and not rebooted; check the cluster roles (Get-ClusterGroup) before the next run."
    }
    if ([string]$Node.State -ne 'Paused') { throw "$Tag Cluster node state after pause is $($Node.State)." }
    Add-Timeline $St 'cluster.paused' "drain $($Node.DrainStatus) in $($St.Timing['ClusterPauseSeconds']) s"
    Write-Log "$Tag Cluster node '$NodeName' paused, roles drained."
}

# After the reboot: wait for the cluster service -> resume the node ->
# wait until every AG on the node is HEALTHY again. Throws on timeout.
function Exit-SqlMaintenance {
    param([string]$Server, $St)
    $Tag = "[SQL][$Server]"

    if ($St.SqlPaused) {
        $Sw        = New-Stopwatch
        $Deadline  = (Get-Date).AddMinutes($RebootTimeoutMinutes)
        $NodeState = 'Unknown'
        $Poll      = 0
        while ((Get-Date) -lt $Deadline) {
            $Poll++
            $NodeState = Get-ClusterNodeStateText -Server $Server
            Write-Log "$Tag Cluster rejoin check #${Poll}: node state $NodeState" 'TRACE' -Code 'cluster.rejoin.poll'
            if ($NodeState -in @('Paused', 'Up')) { break }
            Start-Sleep -Seconds $PollIntervalSeconds
        }
        $St.Timing['ClusterRejoinSeconds'] = [math]::Round($Sw.Elapsed.TotalSeconds)
        if ($NodeState -notin @('Paused', 'Up')) {
            Write-ClusterDiagnostics -Server $Server -Label 'rejoin timeout'
            throw "$Tag Cluster service did not rejoin (state: $NodeState)."
        }
        Add-Timeline $St 'cluster.rejoined' "state $NodeState after $($St.Timing['ClusterRejoinSeconds']) s"
        Resume-SqlClusterNode -Server $Server -St $St
        Write-ClusterDiagnostics -Server $Server -Label 'after resume'
    }

    $Pending  = @($St.SqlAgs)
    $Sw       = New-Stopwatch
    $Deadline = (Get-Date).AddMinutes($SqlSyncTimeoutMinutes)
    $Poll     = 0
    $LastRows = @{}
    if ($Pending.Count -gt 0) { Write-Log "$Tag Waiting up to $SqlSyncTimeoutMinutes min for AG(s) to be HEALTHY: $($Pending -join ', ')" }
    while ($Pending.Count -gt 0 -and (Get-Date) -lt $Deadline) {
        $Poll++
        $Ags = @()
        try { $Ags = @(Invoke-SqlQuery -Name 'local-ags' -Instance $St.SqlInstance -Query $SqlQueryLocalAgs) }
        catch { Write-Log "$Tag Resync check #${Poll}: instance not answering yet ($(Get-InnermostMessage $_.Exception))" 'TRACE' -Code 'sql.resync.poll' }
        foreach ($Ag in $Ags) {
            $AgName = [string]$Ag.ag_name
            if ($Pending -notcontains $AgName) { continue }
            $LastRows[$AgName] = $Ag
            $Health = 'UNKNOWN'
            try { $Health = Get-AgHealthForRow -AgRow $Ag }
            catch { $Health = "UNKNOWN ($(Get-InnermostMessage $_.Exception))" }
            Write-Log "$Tag Resync check #${Poll}: AG '$AgName' health $Health, local role $($Ag.local_role)" 'TRACE' -Code 'sql.resync.poll'
            if ($Health -eq 'HEALTHY') {
                Write-Log "$Tag AG '$AgName' is HEALTHY (local role $($Ag.local_role))."
                Add-Timeline $St 'sql.ag.healthy' "AG $AgName after $([math]::Round($Sw.Elapsed.TotalSeconds)) s"
                $Pending = @($Pending | Where-Object { $_ -ne $AgName })
            } elseif ($Poll % 4 -eq 1 -and [string]$Ag.primary_replica) {
                # About once a minute: queue sizes / per-database states while waiting
                Write-AgDiagnostics -Instance (Resolve-SqlInstance ([string]$Ag.primary_replica)) -AgName $AgName -Label "resync check #$Poll"
            }
        }
        if ($Pending.Count -gt 0) { Start-Sleep -Seconds $PollIntervalSeconds }
    }
    $St.Timing['AgResyncSeconds'] = [math]::Round($Sw.Elapsed.TotalSeconds)
    if ($Pending.Count -gt 0) {
        foreach ($AgName in $Pending) {
            $Ag = $LastRows[$AgName]
            if ($Ag -and [string]$Ag.primary_replica) {
                Write-AgDiagnostics -Instance (Resolve-SqlInstance ([string]$Ag.primary_replica)) -AgName $AgName -Label 'resync timeout'
            }
        }
        throw "$Tag AG(s) not HEALTHY within $SqlSyncTimeoutMinutes min: $($Pending -join ', ')"
    }
}

# ------------------------------------------------------------------------------
# Run lock: one run per server at a time
# A marker file on the server names the run working on it. Another run (a
# second window, another admin host) skips a server with a fresh marker of a
# different run. This run writes its markers at the end of Stage 1, refreshes
# them before every wave and removes them at the end (Complete-Run, also after
# an error or Ctrl+C). A marker not refreshed for $LockStaleHours hours is left
# by a run that died: it is taken over with a WARN. Dry runs only read markers.
# ------------------------------------------------------------------------------
function Get-LockPath {
    param([string]$Server)
    return "\\$Server\$LockRelPath"
}

# Marker of the given file: RunId, Host, User, AgeHours (since the last
# refresh, by the file time). $null when there is none.
function Read-RunLock {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $Item = Get-Item -LiteralPath $Path -ErrorAction Stop
    $Data = @{}
    foreach ($L in ([System.IO.File]::ReadAllText($Path) -split "`r?`n")) { if ($L -match '^(\w+)=(.*)$') { $Data[$Matches[1]] = $Matches[2].Trim() } }
    # The other run's host and account must not reach the debug bundle in clear text
    if ($Data['Host']) { $null = Register-HostAlias -Name $Data['Host'] -Kind 'HOST' }
    if ($Data['User']) { $null = Register-Alias -Name $Data['User'] -Kind 'ACCOUNT' }
    return [PSCustomObject]@{
        RunId    = [string]$Data['RunId']
        Host     = [string]$Data['Host']
        User     = [string]$Data['User']
        AgeHours = ((Get-Date).ToUniversalTime() - $Item.LastWriteTimeUtc).TotalHours
    }
}

# Takes or refreshes this run's marker. Returns $null when this run holds the
# server (in a dry run: would hold it), else the reason to skip the server.
# Never throws.
function Lock-Server {
    param([string]$Server)
    $Path = Get-LockPath -Server $Server
    try {
        $Other = Read-RunLock -Path $Path
        if ($Other -and $Other.RunId -ne $RunId) {
            $Who = "run $($Other.RunId) from $($Other.Host) as $($Other.User), marker refreshed $([math]::Round($Other.AgeHours * 60)) min ago"
            if ($Other.AgeHours -lt $LockStaleHours) { return "another run is working on this server ($Who)" }
            Write-Log "[Lock][$Server] Marker of a run that is not active any more ($Who, older than $LockStaleHours h) - taken over." 'WARN' -Code 'lock.stale'
            if (-not $DryRun) { Remove-Item -LiteralPath $Path -Force -ErrorAction Stop }
        }
        if ($DryRun) { return $null }

        $Dir = Split-Path -Path $Path -Parent
        if (-not (Test-Path -LiteralPath $Dir)) { $null = New-Item -Path $Dir -ItemType Directory -Force -ErrorAction Stop }
        $Body  = "RunId=$RunId`r`nHost=$env:COMPUTERNAME`r`nUser=$env:USERDOMAIN\$env:USERNAME`r`nStarted=$(Format-Time $RunStart)`r`n"
        $Bytes = [System.Text.Encoding]::ASCII.GetBytes($Body)
        # CreateNew for a new marker: when two runs start at the same moment only one creates it
        $Mode  = if ($LocksHeld.ContainsKey($Server)) { [System.IO.FileMode]::Create } else { [System.IO.FileMode]::CreateNew }
        try {
            $Fs = [System.IO.File]::Open($Path, $Mode, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
            try { $Fs.Write($Bytes, 0, $Bytes.Length) } finally { $Fs.Dispose() }
        } catch {
            $Other = Read-RunLock -Path $Path
            if ($Other -and $Other.RunId -ne $RunId) { return "another run is working on this server (run $($Other.RunId) from $($Other.Host) as $($Other.User), started a moment ago)" }
            throw
        }
        if (-not $LocksHeld.ContainsKey($Server)) {
            $LocksHeld[$Server] = $Path
            Write-Log "[Lock][$Server] Run marker written: $Path" 'DEBUG' -Code 'lock.taken'
        }
        return $null
    } catch {
        return "run marker could not be written or read ($Path): $(Get-InnermostMessage $_.Exception)"
    }
}

# Removes this run's markers. Never throws.
# Takes the server's marker. When another run holds it: marks the server as
# skipped, logs why and returns $true (the caller leaves the server alone).
function Test-SkipLocked {
    param([string]$Server, $St)
    $Reason = Lock-Server -Server $Server
    if (-not $Reason) { return $false }
    $St.Action = 'Skipped (locked by another run)'
    $St.Error  = $Reason
    Write-Log "[Lock][$Server] SKIPPED - $Reason. Nothing was changed on this server." 'WARN' -Code 'server.skip.locked'
    return $true
}

# Rewrites this run's markers so no other run takes them as stale. Called in
# every wait loop, but writes at most every $LockRefreshMinutes (each marker
# is a few SMB round trips; stale only after $LockStaleHours).
function Update-RunLocks {
    if (((Get-Date) - $script:LocksRefreshedAt).TotalMinutes -lt $LockRefreshMinutes) { return }
    foreach ($S in @($LocksHeld.Keys)) { $null = Lock-Server -Server $S }
    $script:LocksRefreshedAt = Get-Date
}

function Unlock-AllServers {
    foreach ($Server in @($LocksHeld.Keys)) {
        $Path = $LocksHeld[$Server]
        try {
            $Mine = Read-RunLock -Path $Path
            if ($Mine -and $Mine.RunId -eq $RunId) { Remove-Item -LiteralPath $Path -Force -ErrorAction Stop }
            $LocksHeld.Remove($Server)
            Write-Log "[Lock][$Server] Run marker removed." 'TRACE' -Code 'lock.released'
        } catch {
            Write-Log "[Lock][$Server] Run marker could not be removed: $(Get-InnermostMessage $_.Exception). It expires after $LockStaleHours h, or delete $Path by hand." 'WARN' -Code 'lock.release.error'
        }
    }
}

# ------------------------------------------------------------------------------
# SCCM client (Configuration Manager) on the server: update install state
# Read from root\ccm\ClientSDK through WMI over DCOM, else PowerShell remoting
# (both with the same 5-minute failure cache as the status checks).
# Busy = an update is being downloaded, installed or verified right now. A
# reboot then can break the install, so the server is deferred until after the
# last wave (Invoke-Wave -Final).
# ------------------------------------------------------------------------------
$SccmEvalStates = @{
    0 = 'None'; 1 = 'Available'; 2 = 'Submitted'; 3 = 'Detecting'; 4 = 'PreDownload'; 5 = 'Downloading'
    6 = 'WaitInstall'; 7 = 'Installing'; 8 = 'PendingSoftReboot'; 9 = 'PendingHardReboot'; 10 = 'WaitReboot'
    11 = 'Verifying'; 12 = 'InstallComplete'; 13 = 'Error'; 14 = 'WaitServiceWindow'; 15 = 'WaitUserLogon'
    16 = 'WaitUserLogoff'; 17 = 'WaitJobUserLogon'; 18 = 'WaitUserReconnect'; 19 = 'PendingUserLogoff'
    20 = 'PendingUpdate'; 21 = 'WaitingRetry'; 22 = 'WaitPresModeOff'; 23 = 'WaitForOrchestration'
}
$SccmBusyStates = @(2, 3, 4, 5, 6, 7, 11)

# Raw SCCM client data -> State + one-line text. Pure function (unit-tested).
#   State: Busy | Error | Ready | NoClient | Unknown
function ConvertTo-SccmState {
    param($Updates, $Reboot, [string]$ReadError, [switch]$NoClient)
    if ($NoClient)  { return [PSCustomObject]@{ State = 'NoClient'; Text = 'no SCCM client'; Updates = @() } }
    if ($ReadError) { return [PSCustomObject]@{ State = 'Unknown'; Text = "SCCM client not readable: $ReadError"; Updates = @() } }
    $List = @(foreach ($U in @($Updates)) {
        if ($null -eq $U) { continue }
        $Code = [int]$U.EvaluationState
        $Name = if ("$($U.ArticleID)") { "KB$($U.ArticleID)" } else { "$($U.Name)" }
        $Text = "$Name $(if ($SccmEvalStates.ContainsKey($Code)) { $SccmEvalStates[$Code] } else { "state $Code" })"
        if ($SccmBusyStates -contains $Code -and [int]$U.PercentComplete -gt 0) { $Text += " $([int]$U.PercentComplete)%" }
        if ($Code -eq 13 -and $U.ErrorCode) { $Text += (' 0x{0:X8}' -f [uint32]([int64]$U.ErrorCode -band [int64]4294967295)) }
        [PSCustomObject]@{ Code = $Code; Text = $Text; Title = "$($U.Name)" }
    })
    $State = if (@($List | Where-Object { $SccmBusyStates -contains $_.Code }).Count)  { 'Busy' }
             elseif (@($List | Where-Object { $_.Code -eq 13 }).Count)              { 'Error' }
             else                                                                    { 'Ready' }
    $Text = if ($List.Count -eq 0) { 'SCCM: no missing updates' } else { "SCCM: $(($List | ForEach-Object { $_.Text }) -join ', ')" }
    if ($Reboot -and $Reboot.RebootPending) {
        $Text += " | SCCM reboot pending$(if ($Reboot.IsHardRebootPending) { ' (hard)' })"
        if ($Reboot.RebootDeadline -and ([datetime]$Reboot.RebootDeadline).Year -gt 1970) { $Text += ", deadline $(Format-Time ([datetime]$Reboot.RebootDeadline))" }
    }
    return [PSCustomObject]@{ State = $State; Text = $Text; Updates = $List }
}

# This month's update as SCCM still lists it for a server, still to be
# installed by SCCM, e.g. "KB5143580 WaitInstall", from the one-line SCCM text.
# '' when SCCM does not list it, or lists it as failed (Error: -InstallOnly may
# install it) or as installed and waiting for the reboot / verification.
# When not '', a pending reboot on the server is NOT this update. Pure function.
function Get-QueuedKb {
    param([string]$Kb, [string]$SccmText)
    if ("$Kb" -notmatch '^KB\d+$' -or -not $SccmText) { return '' }
    $M = [regex]::Match($SccmText, '(?<![A-Za-z0-9])' + $Kb + '(?![0-9])[^,|]*')
    if (-not $M.Success) { return '' }
    $Hit = $M.Value.Trim()
    if ($Hit -match '\b(Error|PendingSoftReboot|PendingHardReboot|WaitReboot|Verifying|InstallComplete)\b') { return '' }
    return $Hit
}

# Never throws. -Level: log level of the result line.
function Get-SccmUpdateState {
    param([string]$Server, [ValidateSet('TRACE', 'DEBUG')][string]$Level = 'DEBUG')
    $Sw = New-Stopwatch
    $Errors = New-Object System.Collections.Generic.List[string]
    $Result = $null
    # The event log hung: RPC's dynamic ports are likely blocked, and DCOM uses
    # them too. Try WinRM first there (DCOM stays the fallback).
    $Order = if ((Get-RecentFailure $EventLogFailures $Server).Hung) { 'Wsman', 'Dcom' } else { 'Dcom', 'Wsman' }
    foreach ($Protocol in $Order) {
        $Cache = if ($Protocol -eq 'Dcom') { $WmiFailures } else { $WinRmFailures }
        $F = Get-RecentFailure $Cache $Server
        if ($F) { $Errors.Add("$Protocol skipped (failed $([math]::Round(((Get-Date) - $F.At).TotalSeconds)) s ago)"); continue }
        $Cim = $null
        $Try = New-Stopwatch
        try {
            if ($Protocol -eq 'Dcom') {
                $null = Test-TcpPort -ComputerName $Server -Port 135 -TimeoutMs 1500
                $Cim = New-CimSession -ComputerName $Server -SessionOption $WmiOptions -OperationTimeoutSec 30 -ErrorAction Stop
            } else {
                $Cim = New-CimSession -ComputerName $Server -OperationTimeoutSec 30 -ErrorAction Stop
            }
            try { $null = Get-CimInstance -CimSession $Cim -Namespace 'root/ccm' -ClassName 'SMS_Client' -ErrorAction Stop }
            catch {
                if ((Get-InnermostMessage $_.Exception) -match 'Invalid namespace|Invalid class') { $Result = ConvertTo-SccmState -NoClient; break }
                throw
            }
            $Updates = @(Get-CimInstance -CimSession $Cim -Namespace 'root/ccm/ClientSDK' -ClassName 'CCM_SoftwareUpdate' -ErrorAction Stop)
            $Reboot  = $null
            try { $Reboot = Invoke-CimMethod -CimSession $Cim -Namespace 'root/ccm/ClientSDK' -ClassName 'CCM_ClientUtilities' -MethodName 'DetermineIfRebootPending' -ErrorAction Stop } catch {}
            $Result = ConvertTo-SccmState -Updates $Updates -Reboot $Reboot
            break
        } catch {
            $Why = "$Protocol`: $((Get-InnermostMessage $_.Exception).TrimEnd('.'))"
            $Errors.Add($Why)
            # Only a hung attempt is cached here: a quick SCCM-only error (for
            # example no rights on root/ccm) says nothing about the protocol.
            if ($Try.ElapsedMilliseconds -ge $HungFailureMs) { Set-RecentFailure $Cache $Server "SCCM $Why" -Ms $Try.ElapsedMilliseconds }
        } finally {
            if ($null -ne $Cim) { Remove-CimSession -CimSession $Cim -ErrorAction SilentlyContinue }
        }
    }
    if ($null -eq $Result) { $Result = ConvertTo-SccmState -ReadError ($Errors -join '; ') }
    Write-Log "[SCCM][$Server] $($Result.Text) ($($Sw.ElapsedMilliseconds) ms)" $Level -Code 'sccm.state' -Data ([ordered]@{ state = $Result.State; updates = @($Result.Updates | ForEach-Object { $_.Title + ' | ' + $_.Text }); errors = @($Errors) })
    return $Result
}

# ------------------------------------------------------------------------------
# Parallel checks (Stage 1 and Stage 3). The status, SCCM and event log reads
# of all servers run at once in a runspace pool, $ParallelChecks at a time.
# A worker only READS. Its log lines are kept, and the main loop writes them
# when it reaches that server (Get-ServerCheck): the debug log stays grouped
# per server, in the same order as before, with the time the worker logged
# each line. All decisions stay in the main loop. If the pool cannot start,
# or a worker fails, the step runs in the main loop as before.
# ------------------------------------------------------------------------------
$CheckFunctions = @(
    'Close-RemoteSystemLog', 'Connect-TcpAny', 'ConvertTo-RemoteState', 'ConvertTo-SccmState', 'Format-Flag',
    'Format-Time', 'Format-Uptime', 'Get-ErrorDetail', 'Get-InnermostMessage', 'Get-PendingRebootState',
    'Get-RecentFailure', 'Get-RemoteBootTime', 'Get-RemoteOsInfo', 'Get-RemoteRebootEvents', 'Get-SccmUpdateState',
    'ConvertTo-HardwareInfo', 'Get-ServerHardware',
    'Get-RpcPortBlock', 'Get-ServerStatus', 'Get-StateViaWinRm', 'Get-StateViaWmi', 'Get-TcpAddresses', 'New-Stopwatch',
    'Open-RemoteSystemLog', 'Set-RecentFailure', 'Start-TcpConnect', 'Test-TcpPort', 'Test-UpdateReboot', 'Write-LogError', 'Write-RebootEvents'
)
$CheckVariables = @('FailureRetryMinutes', 'HungFailureMs', 'HklmHive', 'WinRmOptions', 'WmiOptions', 'SccmBusyStates', 'SccmEvalStates', 'LevelRank', 'FileMinRank')
$CheckSteps = @{}   # server -> its steps: @{ Name; Command; Params }
$CheckJobs  = @{}   # server -> running worker (Ps, Handle) and its Result
$CheckPool  = $null

# Write-Log inside a worker: keeps the line for the main loop
$CheckLogFunction = @'
param([string]$Message, [string]$Level = 'INFO', [string]$Code = '', $Data = $null, $At = $null)
$global:CheckLog.Add([PSCustomObject]@{ At = Get-Date; Message = $Message; Level = $Level; Code = $Code; Data = $Data })
'@

# One server in a worker. $Failures: the server's entries of the three
# failure caches (event log, WinRM, WMI); the worker returns them updated.
# After a failed Status step the other steps are not run.
$CheckWorker = @'
param([string]$Server, [object[]]$Steps, [object[]]$Failures)
$global:EventLogFailures = @{}; $global:WinRmFailures = @{}; $global:WmiFailures = @{}
if ($Failures[0]) { $EventLogFailures[$Server] = $Failures[0] }
if ($Failures[1]) { $WinRmFailures[$Server]    = $Failures[1] }
if ($Failures[2]) { $WmiFailures[$Server]      = $Failures[2] }
$Done = @{}
foreach ($S in $Steps) {
    $global:CheckLog = New-Object System.Collections.Generic.List[object]
    $R = [PSCustomObject]@{ Result = $null; Error = $null; Log = $global:CheckLog }
    $P = $S.Params
    try { $R.Result = & $S.Command @P } catch { $R.Error = $_ }
    $Done[$S.Name] = $R
    if ($S.Name -eq 'Status' -and $R.Error) { break }
}
[PSCustomObject]@{ Steps = $Done; Failures = @($EventLogFailures[$Server], $WinRmFailures[$Server], $WmiFailures[$Server]) }
'@

# Session state of a check worker: the check functions and settings, and a
# Write-Log that keeps the lines (also used by the reboot wait, New-BootPoller).
function New-CheckSessionState {
    $Iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    foreach ($N in $CheckFunctions) {
        $Iss.Commands.Add((New-Object System.Management.Automation.Runspaces.SessionStateFunctionEntry($N, (Get-Item -LiteralPath "function:$N").ScriptBlock.ToString())))
    }
    $Iss.Commands.Add((New-Object System.Management.Automation.Runspaces.SessionStateFunctionEntry('Write-Log', $CheckLogFunction)))
    foreach ($V in $CheckVariables) {
        $Iss.Variables.Add((New-Object System.Management.Automation.Runspaces.SessionStateVariableEntry($V, (Get-Variable -Name $V -ValueOnly), '')))
    }
    return $Iss
}

# $Steps: server -> list of @{ Name; Command; Params }. With $ParallelChecks 1
# or a single server only the steps are stored (they run in the main loop).
function Start-ServerChecks {
    param([hashtable]$Steps)
    Stop-ServerChecks
    $script:CheckSteps = $Steps
    if ($ParallelChecks -le 1 -or $Steps.Count -lt 2) { return }
    try {
        $script:CheckPool = [runspacefactory]::CreateRunspacePool(1, $ParallelChecks, (New-CheckSessionState), $Host)
        $script:CheckPool.Open()
        foreach ($Server in $Steps.Keys) {
            $Ps = [powershell]::Create()
            $Ps.RunspacePool = $script:CheckPool
            $null = $Ps.AddScript($CheckWorker).AddArgument($Server).AddArgument(@($Steps[$Server])).AddArgument(@($EventLogFailures[$Server], $WinRmFailures[$Server], $WmiFailures[$Server]))
            $script:CheckJobs[$Server] = [PSCustomObject]@{ Ps = $Ps; Handle = $Ps.BeginInvoke(); Result = $null }
        }
        Write-Log "Checking $($Steps.Count) server(s) in parallel, $ParallelChecks at a time." 'DEBUG' -Code 'checks.parallel'
    } catch {
        Write-Log "Parallel checks not available ($(Get-InnermostMessage $_.Exception)) - checking one server at a time." 'WARN' -Code 'checks.parallel.error'
        Stop-ServerChecks
        $script:CheckSteps = $Steps
    }
}

# Result of one step for a server: from its worker (its log lines are written
# now; an error is thrown again), or - no worker - the step runs here.
function Get-ServerCheck {
    param([string]$Server, [string]$Step)
    $J = $script:CheckJobs[$Server]
    if ($null -ne $J -and $null -ne $J.Ps) {
        while (-not $J.Handle.AsyncWaitHandle.WaitOne(500)) { }   # short waits: Ctrl+C still works
        try {
            $J.Result = @($J.Ps.EndInvoke($J.Handle))[0]
            $Caches = @($EventLogFailures, $WinRmFailures, $WmiFailures)
            for ($i = 0; $i -lt 3; $i++) {
                if ($J.Result.Failures[$i]) { $Caches[$i][$Server] = $J.Result.Failures[$i] } else { $Caches[$i].Remove($Server) }
            }
        } catch {
            Write-Log "[Checks][$Server] parallel check failed ($(Get-InnermostMessage $_.Exception)) - checking here." 'DEBUG' -Code 'checks.worker.error'
            $J.Result = $null
        } finally {
            $J.Ps.Dispose()
            $J.Ps = $null
        }
    }
    $R = $null
    if ($null -ne $J -and $null -ne $J.Result -and $J.Result.Steps.ContainsKey($Step)) {
        $R = $J.Result.Steps[$Step]
        $J.Result.Steps.Remove($Step)   # asked again later: runs here
    }
    if ($null -eq $R) {
        $Def = @($script:CheckSteps[$Server] | Where-Object { $_.Name -eq $Step })[0]
        if ($null -eq $Def) { throw "No check '$Step' defined for $Server" }
        $P = $Def.Params
        return (& $Def.Command @P)
    }
    foreach ($L in $R.Log) { Write-Log $L.Message $L.Level -Code $L.Code -Data $L.Data -At $L.At }
    if ($null -ne $R.Error) { throw $R.Error }
    return $R.Result
}

# Ends the pool. Workers still running (Ctrl+C) are told to stop and left to
# end on their own: they only read.
function Stop-ServerChecks {
    $Running = $false
    foreach ($J in @($script:CheckJobs.Values)) {
        if ($null -eq $J.Ps) { continue }
        if ($J.Handle.IsCompleted) { $J.Ps.Dispose() } else { $Running = $true; try { $null = $J.Ps.BeginStop($null, $null) } catch {} }
    }
    $script:CheckJobs.Clear()
    $script:CheckSteps = @{}
    if ($null -ne $script:CheckPool) {
        if (-not $Running) { try { $script:CheckPool.Close(); $script:CheckPool.Dispose() } catch {} }
        $script:CheckPool = $null
    }
}

# ------------------------------------------------------------------------------
# -InstallOnly: install this month's update on servers SCCM does not patch
# (no SCCM client, the SCCM install failed, or SCCM lists nothing missing
# although the build is behind: not deployed to it). The update files come from
# SCCM: the expected builds file (column "files", written by
# Update-ExpectedBuilds.ps1) lists them in the deployment package source.
# Copy them to the server, start DISM there (WMI over DCOM, else WinRM - not
# wusa, which refuses remote sessions), wait for the exit code. NEVER reboots:
# the normal run reboots the servers later (they then have a pending reboot).
# ------------------------------------------------------------------------------

# Whether a server gets the install, and the report text when not. Pure function.
# -SccmMissing: number of updates SCCM lists for the server (-1 = not known).
# -Queued: this month's update as SCCM still lists it (Get-QueuedKb), or ''.
function Get-InstallDecision {
    param($Pre, $Expected, [string]$SccmState, [int]$SccmMissing = -1, [string]$Queued = '')
    $No = { param([string]$Why) [PSCustomObject]@{ Install = $false; Action = $Why } }
    if ($null -eq $Pre)           { return (& $No 'Install skipped (unreachable)') }
    if ($null -eq $Pre.OsUbr)     { return (& $No 'Install skipped (build not readable)') }
    if ($null -eq $Expected)      { return (& $No 'Install skipped (no expected build for this Windows version)') }
    if ($Pre.OsUbr -ge $Expected.Ubr) { return (& $No 'Install not needed (build OK)') }
    # SCCM still has this month's update to install: a pending reboot is something
    # else, and SCCM's own job is not raced with DISM.
    if ($Queued) { return (& $No "Install skipped (SCCM has $Queued - not installed yet)") }
    if ($Pre.NeedsReboot -eq $true -and "$($Pre.PendingReasons)" -match 'RebootPending|RebootRequired|WinSxS') {
        return (& $No 'Install not needed (update waiting for a reboot)')
    }
    switch ($SccmState) {
        'NoClient' { }
        'Error'    { }
        'Ready'    {
            # Nothing listed but the build is behind: the update is not
            # deployed to this server, so SCCM will never install it.
            if ($SccmMissing -ne 0) { return (& $No 'Install skipped (SCCM client patches it)') }
        }
        'Busy'     { return (& $No 'Install skipped (SCCM is installing)') }
        default    { return (& $No 'Install skipped (SCCM state unknown)') }
    }
    if (@($Expected.Files).Count -eq 0) { return (& $No 'Install skipped (no update files from SCCM)') }
    return [PSCustomObject]@{ Install = $true; Action = '' }
}

# DISM exit code -> report text. Pure function.
function ConvertFrom-DismExitCode {
    param([int]$Code)
    $Hex = '0x{0:X8}' -f [uint32]([int64]$Code -band [int64]4294967295)
    switch ($Code) {
        0           { return 'Installed' }
        3010        { return 'Installed (reboot pending)' }
        -2146498530 { return "Install not applicable ($Hex - the update does not fit this server, or a newer one is installed)" }
        -2146498525 { return "Install FAILED ($Hex - needs a newer servicing stack update first)" }
        default     { return "Install FAILED (DISM exit $Hex)" }
    }
}

# Packages to pass to DISM: the .msu of the KB (DISM finds checkpoint .msu
# files in the same folder by itself), else every .msu, else every .cab.
# File names only. Pure function.
function Select-DismPackages {
    param([string[]]$Files, [string]$Kb)
    $Names = @($Files | ForEach-Object { [System.IO.Path]::GetFileName($_) })
    $Msu   = @($Names | Where-Object { $_ -match '\.msu$' } | Sort-Object)
    if ($Msu.Count -gt 0) {
        $Main = @($Msu | Where-Object { $Kb -and $_ -match [regex]::Escape($Kb) })
        if ($Main.Count -gt 0) { return @($Main[0]) }
        return $Msu
    }
    return @($Names | Where-Object { $_ -match '\.cab$' } | Sort-Object)
}

# CIM session to a server: WMI over DCOM, else WinRM. Throws with both errors.
function New-RemoteCimSession {
    param([string]$Server)
    $Errors = @()
    try {
        $null = Test-TcpPort -ComputerName $Server -Port 135 -TimeoutMs 1500
        return (New-CimSession -ComputerName $Server -SessionOption $WmiOptions -OperationTimeoutSec 30 -ErrorAction Stop)
    } catch { $Errors += "DCOM: $(Get-InnermostMessage $_.Exception)" }
    try { return (New-CimSession -ComputerName $Server -OperationTimeoutSec 30 -ErrorAction Stop) }
    catch { $Errors += "WinRM: $(Get-InnermostMessage $_.Exception)" }
    throw ($Errors -join '; ')
}

# Copies the files and starts DISM on the server. Returns $null when DISM was
# started, else the reason. Never throws.
function Start-UpdateInstall {
    param([string]$Server, [string[]]$Files, [string]$Kb)
    $RemoteDir = "\\$Server\$InstallRelDir\$Kb"
    $LocalDir  = "$($InstallRelDir -replace '^([A-Za-z])\$', '$1:')\$Kb"
    $Cim = $null
    try {
        $Size = [int64](@($Files | ForEach-Object { (Get-Item -LiteralPath $_ -ErrorAction Stop).Length }) | Measure-Object -Sum).Sum
        $Cim  = New-RemoteCimSession -Server $Server
        $Disk = Get-CimInstance -CimSession $Cim -ClassName Win32_LogicalDisk -Filter "DeviceID='C:'" -ErrorAction Stop
        $Need = 3 * $Size + 2GB
        Write-Log "[Install][$Server] C: has $([math]::Round($Disk.FreeSpace / 1GB, 1)) GB free, update files $([math]::Round($Size / 1MB)) MB" 'DEBUG' -Code 'install.space'
        if ([int64]$Disk.FreeSpace -lt $Need) { return "not enough free space on C: ($([math]::Round($Disk.FreeSpace / 1GB, 1)) GB free, needs $([math]::Round($Need / 1GB, 1)) GB)" }

        if (-not (Test-Path -LiteralPath $RemoteDir)) { $null = New-Item -Path $RemoteDir -ItemType Directory -Force -ErrorAction Stop }
        Remove-Item -LiteralPath (Join-Path $RemoteDir 'exitcode.txt') -Force -ErrorAction SilentlyContinue
        foreach ($F in $Files) {
            $Target = Join-Path $RemoteDir ([System.IO.Path]::GetFileName($F))
            if ((Test-Path -LiteralPath $Target) -and (Get-Item -LiteralPath $Target).Length -eq (Get-Item -LiteralPath $F).Length) { continue }   # copied by an earlier run
            Invoke-Timed "copy $([System.IO.Path]::GetFileName($F)) to $Server" { Copy-Item -LiteralPath $F -Destination $Target -Force -ErrorAction Stop } 'DEBUG'
        }
        $Packages = @(Select-DismPackages -Files $Files -Kb $Kb)
        if ($Packages.Count -eq 0) { return 'no .msu or .cab file among the update files' }
        # %~dp0 = the folder of install.cmd (ends with \). The redirect comes
        # first in the last line: "echo 0>file" would redirect handle 0.
        $Lines = @(
            '@echo off'
            'rem Written by Staged-Reboot.ps1 -InstallOnly. DISM installs the update; no restart.'
            ('dism.exe /Online /Add-Package ' + (($Packages | ForEach-Object { "/PackagePath:`"%~dp0$_`"" }) -join ' ') + ' /Quiet /NoRestart /LogPath:"%~dp0dism_full.log" > "%~dp0dism.txt" 2>&1')
            '> "%~dp0exitcode.txt" echo %ERRORLEVEL%'
        )
        [System.IO.File]::WriteAllLines((Join-Path $RemoteDir 'install.cmd'), [string[]]$Lines, (New-Object System.Text.ASCIIEncoding))
        $R = Invoke-CimMethod -CimSession $Cim -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = "cmd.exe /c `"$LocalDir\install.cmd`"" } -ErrorAction Stop
        if ($R.ReturnValue -ne 0) { return "starting DISM failed (Win32_Process.Create returned $($R.ReturnValue))" }
        Write-Log "[Install][$Server] DISM started (process $($R.ProcessId), via $($Cim.Protocol)): $($Packages -join ', ')" 'INFO' -Code 'install.started'
        return $null
    } catch {
        return "$(Get-InnermostMessage $_.Exception)"
    } finally {
        if ($null -ne $Cim) { Remove-CimSession -CimSession $Cim -ErrorAction SilentlyContinue }
    }
}

# DISM result once it finished: Code, Text, Output (last lines). $null while running.
function Get-UpdateInstallResult {
    param([string]$Server, [string]$Kb)
    $Dir  = "\\$Server\$InstallRelDir\$Kb"
    $File = Join-Path $Dir 'exitcode.txt'
    if (-not (Test-Path -LiteralPath $File)) { return $null }
    $Text = "$(Get-Content -LiteralPath $File -Raw -ErrorAction Stop)".Trim()
    if ($Text -notmatch '^-?\d+$') { return $null }   # still being written
    $Out = ''
    try { $Out = (@(Get-Content -LiteralPath (Join-Path $Dir 'dism.txt') -ErrorAction Stop | Where-Object { "$_".Trim() }) | Select-Object -Last 3) -join ' | ' } catch {}
    return [PSCustomObject]@{ Code = [int]$Text; Text = (ConvertFrom-DismExitCode ([int]$Text)); Output = $Out }
}

# Deletes the copied update files (the logs stay). Never throws.
function Remove-InstallFiles {
    param([string]$Server, [string]$Kb)
    try { Get-ChildItem -LiteralPath "\\$Server\$InstallRelDir\$Kb" -File -ErrorAction Stop | Where-Object { $_.Extension -in '.msu', '.cab' } | Remove-Item -Force -ErrorAction Stop }
    catch { Write-Log "[Install][$Server] Copied update files not removed: $(Get-InnermostMessage $_.Exception)" 'DEBUG' -Code 'install.cleanup.error' }
}

# Stage 2 of an -InstallOnly run.
function Invoke-InstallStage {
    $Ctx.Wave = 'INSTALL'
    Write-Log "=== INSTALL: this month's update on servers SCCM does not patch - no reboots ===" 'INFO' -Code 'install.start'
    $Running = @{}
    foreach ($Server in @($State.Keys)) {
        $Ctx.Server = $Server
        $St  = $State[$Server]
        $Pre = $PreData[$Server]
        $Exp = if ($null -ne $Pre -and $null -ne $Pre.OsBuild) { $ExpectedBuilds[(Get-BuildKey -Build $Pre.OsBuild -OsName $Pre.OsName)] } else { $null }
        $Queued = if ($null -ne $Exp) { Get-QueuedKb -Kb $Exp.Kb -SccmText $St.SccmBefore } else { '' }
        $D   = Get-InstallDecision -Pre $Pre -Expected $Exp -SccmState $St.SccmState -SccmMissing $St.SccmMissing -Queued $Queued
        if (-not $D.Install) {
            $St.Action = $D.Action
            Write-Log "[Install][$Server] $($D.Action)" $(if ($D.Action -like 'Install not needed*') { 'DEBUG' } else { 'INFO' }) -Code 'install.decision'
            continue
        }
        if (Test-SkipLocked -Server $Server -St $St) { continue }
        $What = "$($Exp.Kb) ($(@($Exp.Files | ForEach-Object { [System.IO.Path]::GetFileName($_) }) -join ', ')), build $($Pre.BuildVer) -> 10.0.$($Exp.Build).$($Exp.Ubr), $(switch ($St.SccmState) { 'NoClient' { 'no SCCM client' } 'Error' { 'SCCM install failed' } default { 'SCCM lists no missing update: not deployed to it' } })"
        if ($DryRun) {
            $St.Action = 'DryRun (would install)'
            Write-Log "[DRY-RUN][Install][$Server] Would copy and install $What"
            continue
        }
        Write-Log "[Install][$Server] Installing $What"
        $Why = Start-UpdateInstall -Server $Server -Files $Exp.Files -Kb $Exp.Kb
        if ($Why) {
            $St.Action = 'Install FAILED (not started)'
            $St.Error  = $Why
            Write-Log "[Install][$Server] Install NOT started: $Why" 'ERROR' -Code 'install.start.error'
            continue
        }
        $St.Action = 'Install started'
        Add-Timeline $St 'install.started' $Exp.Kb
        $Running[$Server] = $Exp.Kb
    }
    $Ctx.Server = ''
    if ($Running.Count -eq 0) {
        Write-Log "No install running$(if ($DryRun) { ' (dry run)' })." 'INFO' -Code 'install.none'
        $Ctx.Wave = ''
        return
    }

    Write-Log "Waiting up to $InstallTimeoutMinutes min for DISM on $($Running.Count) server(s): $(@($Running.Keys) -join ', ')" 'INFO' -Code 'install.wait'
    $Deadline = (Get-Date).AddMinutes($InstallTimeoutMinutes)
    while ($Running.Count -gt 0 -and (Get-Date) -lt $Deadline) {
        Start-Sleep -Seconds $InstallPollSeconds
        Update-RunLocks
        foreach ($Server in @($Running.Keys)) {
            $Ctx.Server = $Server
            $R = $null
            try { $R = Get-UpdateInstallResult -Server $Server -Kb $Running[$Server] }
            catch { Write-Log "[Install][$Server] result not readable yet: $(Get-InnermostMessage $_.Exception)" 'TRACE' -Code 'install.poll' }
            if ($null -eq $R) { continue }
            $St = $State[$Server]
            $St.Action = $R.Text
            if ($R.Text -notlike 'Installed*') { $St.Error = "DISM: $($R.Output)" }
            Add-Timeline $St 'install.done' $R.Text
            Write-Log "[Install][$Server] $($R.Text)$(if ($R.Output -and $R.Text -notlike 'Installed*') { " | $($R.Output)" })" $(if ($R.Text -like 'Installed*') { 'INFO' } else { 'ERROR' }) -Code 'install.done' -Data ([ordered]@{ exit_code = $R.Code; output = $R.Output })
            Remove-InstallFiles -Server $Server -Kb $Running[$Server]
            $Running.Remove($Server)
        }
        $Ctx.Server = ''
    }
    foreach ($Server in @($Running.Keys)) {
        $State[$Server].Action = "Install still running after $InstallTimeoutMinutes min"
        Write-Log "[Install][$Server] DISM has not finished after $InstallTimeoutMinutes min. It may still finish: see C:\$($InstallRelDir.Substring(3))\$($Running[$Server])\dism.txt on the server, and run the normal reboot run only after it ended." 'WARN' -Code 'install.timeout'
    }
    $Ctx.Wave = ''
}

# ------------------------------------------------------------------------------
# App check: after the reboot, do the server's services run and does its site
# answer? Per server in the CSV (optional columns "services" - names separated
# by | - and "checkurl"). F5_Drain servers without "services" check W3SVC
# (IIS) when it is installed. Read-only. An F5 node that fails it is NOT put
# back into the pool, and the rest of its wave is left alone.
# ------------------------------------------------------------------------------
function Test-HasAppCheck {
    param($St)
    return (@($St.AppServices).Count -gt 0) -or [bool]$St.AppUrl
}

# What is checked, for log lines.
function Get-AppCheckText {
    param($St)
    $Parts = @()
    foreach ($N in @($St.AppServices)) { $Parts += "$N$(if (@($St.AppOptional) -contains $N) { ' (if installed)' })" }
    if ($St.AppUrl) { $Parts += "URL $($St.AppUrl)" }
    return ($Parts -join ', ')
}

# Result of one check from what was read. Pure function.
# $Found: objects with Name, State. $Optional: services that may be missing.
function ConvertTo-AppHealth {
    param([string[]]$Wanted, [string[]]$Optional, $Found, [string]$ServiceError, [string]$Url, $UrlCode, [string]$UrlError)
    $Bad  = New-Object System.Collections.Generic.List[string]
    $Good = New-Object System.Collections.Generic.List[string]
    if (@($Wanted).Count -gt 0) {
        if ($ServiceError) {
            $Bad.Add("services not readable: $ServiceError")
        } else {
            foreach ($N in $Wanted) {
                $S = @($Found | Where-Object { $_.Name -eq $N }) | Select-Object -First 1
                if ($null -eq $S) {
                    if (@($Optional) -contains $N) { $Good.Add("$N not installed") } else { $Bad.Add("$N not installed") }
                } elseif ("$($S.State)" -ne 'Running') {
                    $Bad.Add("$N $($S.State)")
                } else {
                    $Good.Add("$N Running")
                }
            }
        }
    }
    if ($Url) {
        # 401/403: the site answers and wants a login - it is up
        if ($UrlError) { $Bad.Add("URL: $UrlError") }
        elseif ((($UrlCode -ge 200) -and ($UrlCode -lt 400)) -or ($UrlCode -in @(401, 403))) { $Good.Add("URL $UrlCode") }
        else { $Bad.Add("URL answered $UrlCode") }
    }
    if ($Bad.Count -gt 0) { return [PSCustomObject]@{ Ok = $false; Text = 'FAILED: ' + ($Bad -join ', ') } }
    return [PSCustomObject]@{ Ok = $true; Text = 'OK: ' + ($Good -join ', ') }
}

# HTTP status code of a URL, asked from this host as the running account
# (Windows authentication). Redirects are not followed (3xx = it answers).
# Throws when there is no HTTP answer.
function Get-UrlStatus {
    param([string]$Url, [int]$TimeoutSec = 10)
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
    $Req = [System.Net.HttpWebRequest]::Create($Url)
    $Req.Method                = 'GET'
    $Req.Timeout               = $TimeoutSec * 1000
    $Req.ReadWriteTimeout      = $TimeoutSec * 1000
    $Req.AllowAutoRedirect     = $false
    $Req.UseDefaultCredentials = $true
    $Req.UserAgent             = 'Staged-Reboot app check'
    $Resp = $null
    try {
        $Resp = $Req.GetResponse()
        return [int]$Resp.StatusCode
    } catch {
        # 4xx/5xx come as a WebException that still carries the response
        $E = $_.Exception
        while ($null -ne $E -and $E -isnot [System.Net.WebException]) { $E = $E.InnerException }
        if ($null -ne $E -and $null -ne $E.Response) { $Resp = $E.Response; return [int]$Resp.StatusCode }
        throw
    } finally {
        if ($null -ne $Resp) { $Resp.Close() }
    }
}

# One app check of a server. Never throws.
function Get-AppHealth {
    param([string]$Server, $St)
    $Found = @(); $SvcError = ''; $Code = $null; $UrlError = ''
    if (@($St.AppServices).Count -gt 0) {
        $Cim = $null
        try {
            $Cim    = New-RemoteCimSession -Server $Server
            $Filter = (@($St.AppServices) | ForEach-Object { "Name='$($_ -replace "'", '')'" }) -join ' OR '
            $Found  = @(Get-CimInstance -CimSession $Cim -ClassName Win32_Service -Filter $Filter -ErrorAction Stop | ForEach-Object { [PSCustomObject]@{ Name = $_.Name; State = $_.State } })
        } catch {
            $SvcError = Get-InnermostMessage $_.Exception
        } finally {
            if ($null -ne $Cim) { Remove-CimSession -CimSession $Cim -ErrorAction SilentlyContinue }
        }
    }
    if ($St.AppUrl) {
        try { $Code = Get-UrlStatus -Url $St.AppUrl } catch { $UrlError = Get-InnermostMessage $_.Exception }
    }
    $R = ConvertTo-AppHealth -Wanted $St.AppServices -Optional $St.AppOptional -Found $Found -ServiceError $SvcError -Url $St.AppUrl -UrlCode $Code -UrlError $UrlError
    Write-Log "[App][$Server] $($R.Text)" 'TRACE' -Code 'app.check'
    return $R
}

# After a confirmed reboot: checks the given servers (all together) until the
# app check passes, at most $AppCheckMinutes. Sets AppAfter / AppOk (and
# Error on failure). Returns the servers that still fail.
function Wait-AppHealthy {
    param([string[]]$Servers)
    $Left = New-Object System.Collections.Generic.List[string]
    foreach ($S in $Servers) { if (Test-HasAppCheck $State[$S]) { $Left.Add($S) } }
    if ($Left.Count -eq 0) { return @() }
    $PrevServer = $Ctx.Server
    Write-Log "[App] Checking $($Left.Count) server(s) after the reboot, up to $AppCheckMinutes min: $($Left -join ', ')" 'INFO' -Code 'app.wait'
    $Deadline = (Get-Date).AddMinutes($AppCheckMinutes)
    while ($true) {
        foreach ($S in @($Left)) {
            $Ctx.Server = $S
            $St = $State[$S]
            $R  = Get-AppHealth -Server $S -St $St
            $St.AppAfter = $R.Text
            if ($R.Ok) {
                $St.AppOk = $true
                Add-Timeline $St 'app.ok' $R.Text
                Write-Log "[App][$S] $($R.Text)" 'INFO' -Code 'app.ok'
                $null = $Left.Remove($S)
            }
        }
        if ($Left.Count -eq 0 -or (Get-Date) -ge $Deadline) { break }
        Start-Sleep -Seconds $AppCheckPollSeconds
    }
    foreach ($S in $Left) {
        $Ctx.Server = $S
        $St = $State[$S]
        $St.AppOk = $false
        if (-not $St.Error) { $St.Error = "App check $($St.AppAfter)" }
        Add-Timeline $St 'app.failed' $St.AppAfter
        Write-Log "[App][$S] App check $($St.AppAfter) - still failing $AppCheckMinutes min after the reboot." 'ERROR' -Code 'app.failed'
    }
    $Ctx.Server = $PrevServer
    return @($Left)
}

# ------------------------------------------------------------------------------
# F5 warm-up: before an F5 node goes back into the pool, its WakeUp exe runs
# once and every warm-up URL / health port must answer 200 - all run ON the
# server over WinRM (the URLs name localhost, and the ports may be firewalled)
# ------------------------------------------------------------------------------
# Runs on the server. Time budget in seconds (not a deadline: the two clocks
# may differ). Never throws: every problem is in the result.
$F5WarmScript = {
    param([string]$Exe, [string]$ExeArgs, [string[]]$Targets, [int]$Seconds, [int]$TimeoutSec)
    $Deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    $ExeExit = $null; $ExeError = ''
    if ($Exe) {
        try {
            $Psi = New-Object System.Diagnostics.ProcessStartInfo
            $Psi.FileName = $Exe; $Psi.Arguments = $ExeArgs
            $Psi.UseShellExecute = $false; $Psi.CreateNoWindow = $true
            $P = [System.Diagnostics.Process]::Start($Psi)
            $Ms = [int][Math]::Max(0, ($Deadline - [DateTime]::UtcNow).TotalMilliseconds)
            if ($P.WaitForExit($Ms)) { $ExeExit = $P.ExitCode } else { $ExeError = 'still running at the deadline' }
        } catch { $ExeError = "$($_.Exception.Message)" }
    }
    $Results = foreach ($T in @($Targets)) {
        if ([DateTime]::UtcNow -ge $Deadline) { [PSCustomObject]@{ Target = $T; Code = $null; Error = 'not checked (deadline)' }; continue }
        $Code = $null; $Err = ''
        try {
            $Req = [System.Net.HttpWebRequest]::Create($T)
            $Req.Method = 'GET'; $Req.AllowAutoRedirect = $true; $Req.UseDefaultCredentials = $false
            $Req.Proxy = $null; $Req.Timeout = $TimeoutSec * 1000; $Req.ReadWriteTimeout = $TimeoutSec * 1000
            $Resp = $Req.GetResponse()
            $Code = [int]$Resp.StatusCode
            $Resp.Close()
        } catch {
            $E = $_.Exception
            while ($E.InnerException -and $E -isnot [System.Net.WebException]) { $E = $E.InnerException }
            if ($E -is [System.Net.WebException] -and $E.Response) { $Code = [int]$E.Response.StatusCode; $E.Response.Close() }
            else { $Err = "$($E.Message)" }
        }
        [PSCustomObject]@{ Target = $T; Code = $Code; Error = $Err }
    }
    [PSCustomObject]@{ ExeExit = $ExeExit; ExeError = $ExeError; Results = @($Results) }
}

function Invoke-F5WarmRemote {
    param([string]$Server, [string]$Exe, [string]$ExeArgs, [string[]]$Targets, [int]$Seconds)
    $Opt = New-PSSessionOption -OpenTimeout 15000 -OperationTimeout ([int](($Seconds + 60) * 1000)) -NoMachineProfile
    return Invoke-Command -ComputerName $Server -SessionOption $Opt -ErrorAction Stop -ScriptBlock $F5WarmScript -ArgumentList $Exe, $ExeArgs, @(,[string[]]$Targets), $Seconds, 60
}

# '' when WinRM answers, else the error.
function Test-F5WinRm {
    param([string]$Server)
    try { $null = Invoke-Command -ComputerName $Server -SessionOption $WinRmOptions -ErrorAction Stop -ScriptBlock { 1 }; return '' }
    catch { return (Get-InnermostMessage $_.Exception) }
}

# Result of one or more warm-up rounds -> Ok / Text / Failed (target names).
# Total: the number of targets in the whole check (a later round asks only the
# failed ones).
function ConvertTo-WarmHealth {
    param($Result, [int]$Total = 0)
    $Rows = @($Result.Results)
    if ($Total -le 0) { $Total = $Rows.Count }
    $Bad = @($Rows | Where-Object { $_.Code -ne 200 })
    if ($Bad.Count -eq 0) { return [PSCustomObject]@{ Ok = $true; Text = "OK: $Total of $Total answered 200"; Failed = @() } }
    $Named = @($Bad | Select-Object -First 10 | ForEach-Object { "$($_.Target) ($(if ($null -ne $_.Code) { $_.Code } else { $_.Error }))" })
    $More  = if ($Bad.Count -gt 10) { " (+$($Bad.Count - 10) more)" } else { '' }
    return [PSCustomObject]@{ Ok = $false; Text = "FAILED: $($Bad.Count) of $Total not OK: $($Named -join ', ')$More"; Failed = @($Bad | ForEach-Object { $_.Target }) }
}

function Test-F5WarmOn { return ($F5FolderMode -and ($F5WarmUrls.Count -gt 0 -or $F5Ports.Count -gt 0 -or $F5WakeUpExe)) }

# After the reboot and the app check of an F5 node: WakeUp exe once, then every
# target until all answer 200, at most $AppCheckMinutes. $true = all green.
function Wait-F5Warm {
    param([string]$Server, $St)
    $Targets  = @(Get-F5WarmTargets -Server $Server -Urls $F5WarmUrls -Ports $F5Ports)
    $Total    = $Targets.Count
    $Deadline = (Get-Date).AddMinutes($AppCheckMinutes)
    $Exe      = $F5WakeUpExe
    $Left     = $Targets
    $Text     = ''
    Write-Log "[F5 WARM][$Server] $(if ($Exe) { "Running $Exe, then c" } else { 'C' })hecking $Total target(s), up to $AppCheckMinutes min..." 'INFO' -Code 'f5.warm'
    while ($true) {
        $Seconds = [int][Math]::Max(1, ($Deadline - (Get-Date)).TotalSeconds)
        try {
            $R = Invoke-F5WarmRemote -Server $Server -Exe $Exe -ExeArgs $F5WakeUpArgs -Targets $Left -Seconds $Seconds
            if ($Exe) {
                if ($R.ExeError) { Write-Log "[F5 WARM][$Server] $Exe`: $($R.ExeError)" 'WARN' -Code 'f5.warm.exe' }
                elseif ($R.ExeExit -ne 0) { Write-Log "[F5 WARM][$Server] $Exe ended with exit code $($R.ExeExit)." 'WARN' -Code 'f5.warm.exe' }
            }
            $Exe = ''
            $H = ConvertTo-WarmHealth $R -Total $Total
            if ($H.Ok) { $Text = "OK: $Total of $Total answered 200"; break }
            $Left = @($H.Failed)
            $Text = $H.Text
        } catch {
            $Text = "FAILED: WinRM to $Server`: $(Get-InnermostMessage $_.Exception)"
        }
        Write-Log "[F5 WARM][$Server] $Text" 'DEBUG' -Code 'f5.warm.round'
        if ((Get-Date) -ge $Deadline) { break }
        Start-Sleep -Seconds $AppCheckPollSeconds
    }
    if ($Text -like 'OK:*') {
        Add-Timeline $St 'f5.warm.ok' $Text
        Write-Log "[F5 WARM][$Server] $Text" 'INFO' -Code 'f5.warm.ok'
        return $true
    }
    $St.AppOk    = $false
    $St.AppAfter = "F5 warm-up $Text"
    if (-not $St.Error) { $St.Error = $St.AppAfter }
    Add-Timeline $St 'f5.warm.failed' $Text
    Write-Log "[F5 WARM][$Server] $Text - still failing $AppCheckMinutes min after the reboot." 'ERROR' -Code 'f5.warm.failed'
    return $false
}

# ------------------------------------------------------------------------------
# Power cycle (VMware) instead of a reboot
# ------------------------------------------------------------------------------
# Names from comma lists: powershell.exe -File passes "-PowerCycle a,b" as ONE
# string. Trimmed, empties and duplicates (any case) dropped, order kept.
function Split-NameList {
    param([string[]]$Values)
    $Seen = @{}
    $Out  = New-Object System.Collections.Generic.List[string]
    foreach ($V in @($Values)) {
        foreach ($Part in ("$V" -split ',')) {
            $N = $Part.Trim()
            if (-not $N -or $Seen.ContainsKey($N)) { continue }
            $Seen[$N] = $true
            $Out.Add($N)
        }
    }
    return $Out.ToArray()
}

# The CSV servers to power-cycle (as written in the CSV), matched on the short
# name in any case; Unknown = asked-for names that are not in the CSV.
function Resolve-PowerCycleList {
    param([string[]]$Requested, [bool]$All, [string[]]$CsvServers)
    $Servers = New-Object System.Collections.Generic.List[string]
    $Unknown = New-Object System.Collections.Generic.List[string]
    if ($All) {
        foreach ($S in @($CsvServers)) { $Servers.Add($S) }
    } else {
        foreach ($R in @(Split-NameList $Requested)) {
            $Want = if (Test-IsIpAddress $R) { $R } else { Get-ShortName $R }
            $Hit  = @($CsvServers | Where-Object { $(if (Test-IsIpAddress $_) { $_ } else { Get-ShortName $_ }) -eq $Want }) | Select-Object -First 1
            if (-not $Hit) { $Unknown.Add($R) }
            elseif (-not $Servers.Contains($Hit)) { $Servers.Add($Hit) }
        }
    }
    return [PSCustomObject]@{ Servers = $Servers.ToArray(); Unknown = $Unknown.ToArray() }
}

# Why a VM (Get-VmInfo) cannot be power-cycled; '' = it can.
function Get-PowerCycleProblem {
    param($Vm)
    if ($Vm.Count -eq 0) { return 'VM not found in vCenter' }
    if ($Vm.Count -gt 1) { return "more than one VM matches ($($Vm.Count))" }
    if ("$($Vm.PowerState)" -ne 'PoweredOn') { return "VM is $($Vm.PowerState)" }
    if (-not $Vm.ToolsRunning) { return 'VMware Tools not running (a guest shutdown needs it)' }
    return ''
}

# BitLocker on a picked server, read in the pre-check: reported and warned
# about, never a reason to skip (KB 423893: the capsule Platform Key update is
# designed not to trigger BitLocker recovery; its warning is for the manual
# vUEFI/VMX methods, which this script does not use).
# Info: Installed, Volumes [{Drive, Protection}] with
# Win32_EncryptableVolume.ProtectionStatus 0 = off, 1 = on, 2 = unknown (locked).
function ConvertTo-BitLockerText {
    param($Info)
    if (-not $Info.Installed) { return 'Off (not installed)' }
    $On  = @()
    $Unk = @()
    foreach ($V in @($Info.Volumes)) {
        if ($null -eq $V) { continue }
        $D = if ("$($V.Drive)") { "$($V.Drive)" } else { 'no letter' }
        if ([int]$V.Protection -eq 1) { $On += $D } elseif ([int]$V.Protection -eq 2) { $Unk += $D }
    }
    if ($On.Count -gt 0) { return "On ($($On -join ', '))$(if ($Unk.Count -gt 0) { "; unknown: $($Unk -join ', ')" })" }
    if ($Unk.Count -gt 0) { return "Unknown ($($Unk -join ', '))" }
    return 'Off'
}

# Read on the server through WinRM, else WMI over DCOM. Throws with both
# reasons. A server without the BitLocker feature has no such WMI namespace.
$BitLockerNs = 'root/CIMV2/Security/MicrosoftVolumeEncryption'
$BitLockerScript = {
    param([string]$Ns)
    try {
        $Vols = @(Get-CimInstance -Namespace $Ns -ClassName 'Win32_EncryptableVolume' -ErrorAction Stop)
    } catch {
        if ("$($_.Exception.NativeErrorCode)" -eq 'InvalidNamespace' -or "$($_.Exception.Message)" -match 'Invalid namespace') { return [pscustomobject]@{ Installed = $false; Volumes = @() } }
        throw
    }
    [pscustomobject]@{ Installed = $true; Volumes = @($Vols | ForEach-Object { [pscustomobject]@{ Drive = "$($_.DriveLetter)"; Protection = [int]$_.ProtectionStatus } }) }
}

function Get-BitLockerInfo {
    param([string]$Server)
    $WinRmWhy = ''
    try { return (Invoke-Command -ComputerName $Server -SessionOption $WinRmOptions -ScriptBlock $BitLockerScript -ArgumentList $BitLockerNs -ErrorAction Stop) }
    catch { $WinRmWhy = Get-InnermostMessage $_.Exception }
    $Cim = $null
    try {
        $Cim = New-CimSession -ComputerName $Server -SessionOption $WmiOptions -OperationTimeoutSec 30 -ErrorAction Stop
        try {
            $Vols = @(Get-CimInstance -CimSession $Cim -Namespace $BitLockerNs -ClassName 'Win32_EncryptableVolume' -ErrorAction Stop)
        } catch {
            if ("$($_.Exception.NativeErrorCode)" -eq 'InvalidNamespace' -or "$($_.Exception.Message)" -match 'Invalid namespace') { return [pscustomobject]@{ Installed = $false; Volumes = @() } }
            throw
        }
        return [pscustomobject]@{ Installed = $true; Volumes = @($Vols | ForEach-Object { [pscustomobject]@{ Drive = "$($_.DriveLetter)"; Protection = [int]$_.ProtectionStatus } }) }
    } catch {
        throw "WinRM: $WinRmWhy; WMI (DCOM): $(Get-InnermostMessage $_.Exception)"
    } finally {
        if ($null -ne $Cim) { Remove-CimSession -CimSession $Cim -ErrorAction SilentlyContinue }
    }
}

# Text for the report; never throws ('Unknown: <reason>' when not readable).
function Get-BitLockerStatus {
    param([string]$Server)
    try { return (ConvertTo-BitLockerText (Get-BitLockerInfo -Server $Server)) }
    catch { return "Unknown: $(Get-InnermostMessage $_.Exception)" }
}

# -VCenterCredentialFile: the vCenter account (Export-Clixml, DPAPI). The name
# is masked as VCACCOUNT in the debug bundle; the password stays a
# SecureString and only goes to Connect-VIServer. Throws a readable message.
function Read-VCenterCredential {
    param([string]$Path)
    try { $Cred = Import-Clixml -LiteralPath $Path -ErrorAction Stop }
    catch { throw "vCenter credential file could not be read: $(Get-InnermostMessage $_.Exception) (only the Windows user that saved it, on the same computer, can read it - New-CredentialFile.ps1, readme section 6e)" }
    if ($Cred -isnot [System.Management.Automation.PSCredential]) { throw 'vCenter credential file does not hold a credential (save it with New-CredentialFile.ps1, readme section 6e)' }
    $User = $Cred.UserName
    $null = Register-Alias -Name $User -Kind 'ACCOUNT' -Alias 'VCACCOUNT'
    $Bare = ($User -replace '^[^\\]+\\', '') -replace '@.*$', ''
    if ($Bare.Length -ge 3) { $null = Register-Alias -Name $Bare -Kind 'ACCOUNT' -Alias 'VCACCOUNT' }
    Write-Log "vCenter sign-in: credential file, account $User" 'DEBUG' -Code 'powercycle.cred'
    return $Cred
}

# The only functions that call PowerCLI (tests\Stubs.ps1 replaces them).
# Signed in as the account running this script, or with -VCenterCredentialFile.
function Connect-VCenter {
    param([string[]]$Servers, [System.Management.Automation.PSCredential]$Credential)
    Import-Module VMware.VimAutomation.Core -ErrorAction Stop
    $null = Set-PowerCLIConfiguration -Scope Session -ParticipateInCeip $false -Confirm:$false -ErrorAction SilentlyContinue
    if ($Credential) { $null = Connect-VIServer -Server $Servers -Credential $Credential -ErrorAction Stop }
    else { $null = Connect-VIServer -Server $Servers -ErrorAction Stop }
}

# The server's VM: by VM name = short server name, else by the guest host name.
function Get-VmInfo {
    param([string]$Server)
    $Short = Get-ShortName $Server
    $Vms = @(Get-VM -Name $Short -ErrorAction SilentlyContinue)
    if ($Vms.Count -eq 0) {
        $Vms = @(Get-VM -ErrorAction SilentlyContinue | Where-Object { $H = "$($_.ExtensionData.Guest.HostName)"; $H -and ($H -eq $Server -or (Get-ShortName $H) -eq $Short) })
    }
    $V = if ($Vms.Count -eq 1) { $Vms[0] } else { $null }
    return [PSCustomObject]@{
        Count        = $Vms.Count
        Name         = $(if ($V) { "$($V.Name)" } else { '' })
        PowerState   = $(if ($V) { "$($V.PowerState)" } else { '' })
        ToolsRunning = [bool]($V -and "$($V.ExtensionData.Guest.ToolsRunningStatus)" -eq 'guestToolsRunning')
        Vm           = $V
    }
}

function Disconnect-VCenter {
    try { Disconnect-VIServer -Server * -Force -Confirm:$false -ErrorAction Stop }
    catch { Write-Log "vCenter disconnect: $(Get-InnermostMessage $_.Exception)" 'DEBUG' -Code 'powercycle.disconnect.error' }
}

function Send-VmGuestShutdown {
    param([string]$Server)
    $null = Shutdown-VMGuest -VM $VmBySrv[$Server] -Confirm:$false -ErrorAction Stop
}

# PoweredOn / PoweredOff / Suspended, read fresh from vCenter.
function Get-VmPowerState {
    param([string]$Server)
    $View = $VmBySrv[$Server].ExtensionData
    $View.UpdateViewData('Runtime.PowerState')
    switch ("$($View.Runtime.PowerState)") {
        'poweredOff' { return 'PoweredOff' }
        'poweredOn'  { return 'PoweredOn' }
        'suspended'  { return 'Suspended' }
        default      { return "$($View.Runtime.PowerState)" }
    }
}

function Start-VmPower {
    param([string]$Server)
    $null = Start-VM -VM $VmBySrv[$Server] -Confirm:$false -ErrorAction Stop
}

# Guest shutdown of a picked server through VMware Tools (dry run: announced only).
function Invoke-VmShutdown {
    param([string]$Server)
    if ($DryRun) {
        Write-Log "[DRY-RUN][PowerCycle][$Server] Would shut down the guest (VMware Tools), wait for PoweredOff (up to $([math]::Round($PowerOffTimeoutSeconds / 60, 1)) min) and power the VM on - instead of shutdown /r$(if ($PowerCycleThenRestart) { '; then restart Windows once more and verify that boot too (KB 423893)' })."
        return
    }
    Write-Log "[PowerCycle][$Server] Guest shutdown through VMware Tools..." 'INFO' -Code 'powercycle.shutdown'
    Clear-ServerFailures $Server
    Send-VmGuestShutdown -Server $Server
}

# Waits until each VM is PoweredOff and powers it on at once. Never a hard
# power-off: Windows may still be installing the update during the shutdown.
# Returns the servers that failed; $State[<server>].Error says why.
function Complete-VmPowerCycle {
    param([string[]]$Servers)
    $Left = New-Object System.Collections.Generic.List[string]
    foreach ($S in @($Servers)) { $Left.Add($S) }
    $Failed = New-Object System.Collections.Generic.List[string]
    $Sw = New-Stopwatch
    while ($Left.Count -gt 0) {
        foreach ($S in @($Left)) {
            $Ps = ''
            try { $Ps = Get-VmPowerState -Server $S }
            catch { Write-Log "[PowerCycle][$S] power state not readable: $(Get-InnermostMessage $_.Exception)" 'DEBUG' -Code 'powercycle.state.error' }
            if ($Ps -ne 'PoweredOff') { continue }
            $null = $Left.Remove($S)
            Write-Log "[PowerCycle][$S] PoweredOff after $([math]::Round($Sw.Elapsed.TotalSeconds)) s - powering on." 'INFO' -Code 'powercycle.off'
            $State[$S].Timing['PowerOffAt'] = Get-Date
            Add-Timeline $State[$S] 'powercycle.off'
            try {
                Start-VmPower -Server $S
                $State[$S].Timing['PowerOnAt'] = Get-Date
                Write-Log "[PowerCycle][$S] Power-on issued." 'INFO' -Code 'powercycle.on'
                Add-Timeline $State[$S] 'powercycle.on'
            } catch {
                $State[$S].Error = "VM is powered OFF: power-on failed: $(Get-InnermostMessage $_.Exception). Power it on in vCenter."
                Write-Log "[PowerCycle][$S] $($State[$S].Error)" 'ERROR' -Code 'powercycle.on.error'
                $Failed.Add($S)
            }
        }
        if ($Left.Count -eq 0) { break }
        if ($Sw.Elapsed.TotalSeconds -ge $PowerOffTimeoutSeconds) {
            foreach ($S in @($Left)) {
                $State[$S].Error = "VM did not power off within $([math]::Round($PowerOffTimeoutSeconds / 60, 1)) min after the guest shutdown (it may still be installing updates). NOT powered off hard - check it in vCenter: it may end up powered off."
                Write-Log "[PowerCycle][$S] $($State[$S].Error)" 'ERROR' -Code 'powercycle.timeout'
                $Failed.Add($S)
            }
            break
        }
        Start-Sleep -Seconds $VmPollSeconds
    }
    return $Failed.ToArray()
}

# ------------------------------------------------------------------------------
# Reboot
# ------------------------------------------------------------------------------
function Invoke-RemoteReboot {
    param([string]$Server)
    if ($DryRun) {
        Write-Log "[DRY-RUN][Reboot][$Server] Would run: shutdown /r /f /t 5 /d $ShutdownReason /m \\$Server"
        return
    }
    Write-Log "[Reboot][$Server] Initiating restart..."
    Clear-ServerFailures $Server
    $Sw = New-Stopwatch
    $NetOut = net use "\\$Server\IPC$" 2>&1
    Write-Log "[Reboot][$Server] net use IPC$ exit $LASTEXITCODE" 'DEBUG' -Code 'reboot.netuse' -Data ([ordered]@{ output = ($NetOut | Out-String).Trim() })
    try {
        $Out  = shutdown.exe /r /f /t 5 /d $ShutdownReason /c $ShutdownComment /m "\\$Server" 2>&1
        $Code = $LASTEXITCODE
    } finally {
        $null = net use "\\$Server\IPC$" /delete /y 2>&1
    }
    Write-Log "[Reboot][$Server] shutdown.exe exit $Code after $($Sw.ElapsedMilliseconds) ms" 'DEBUG' -Code 'reboot.shutdown' -Data ([ordered]@{ command = "shutdown /r /f /t 5 /d $ShutdownReason /m \\$Server"; exit_code = $Code; output = ($Out | Out-String).Trim() })
    if ($Code -ne 0) { throw "shutdown.exe exit code ${Code}: $(($Out | Out-String).Trim())" }
}

# -PowerCycleThenRestart: one more Windows restart of power-cycled servers
# whose power-on boot is verified (KB 423893: the VMware Tools driver applies
# the new Secure Boot Platform Key during it), and that boot verified too.
# The power-on boot becomes the "previous boot", so only a later boot counts.
# Returns the servers whose restart could not be issued: they keep their
# verified power-on boot; $State[<server>].Error says why.
function Invoke-RestartAfterPowerCycle {
    param([hashtable]$Targets)
    $Failed = New-Object System.Collections.Generic.List[string]
    $Issued = @{}
    foreach ($S in @($Targets.Keys)) {
        $St = $Targets[$S]
        $St.Timing['BootAfterPowerOn'] = $St.Timing['BootTimeAfter']
        Write-Log "[PowerCycle][$S] Boot after the power-on verified - restarting Windows once more (Secure Boot PK, KB 423893)." 'INFO' -Code 'powercycle.restart'
        $At = Get-Date
        try { Invoke-RemoteReboot -Server $S }
        catch {
            $St.Error = "Power-cycled and booted, but the restart after the power cycle could not be issued: $(Get-InnermostMessage $_.Exception). Restart it once by hand."
            Write-Log "[PowerCycle][$S] $($St.Error)" 'ERROR' -Code 'powercycle.restart.error'
            $Failed.Add($S)
            continue
        }
        $St.PreBootTime = $St.Timing['BootAfterPowerOn']
        $St.IssuedAt    = $At
        $St.Verified    = $false
        $St.Timing['RestartIssuedAt'] = $At
        Add-Timeline $St 'powercycle.restart' "boot after the power-on $(Format-Time $St.PreBootTime)"
        $Issued[$S] = $St
    }
    if ($Issued.Count -gt 0) {
        Wait-ServersRebooted -Targets $Issued -TimeoutMinutes (Get-RebootTimeout $Issued)
        foreach ($St in $Issued.Values) {
            $St.Timing['BootAfterRestart'] = $St.Timing['BootTimeAfter']
            $St.Action = 'Power-cycled + restarted'
        }
    }
    return $Failed.ToArray()
}

function Invoke-Wave {
    param([string]$WaveName, [string[]]$Servers, [switch]$Final)
    # -Final: second pass after the last wave for servers SCCM was busy on;
    # a server that is still busy is skipped instead of deferred again.

    $Ctx.Wave = $WaveName
    $WaveSw   = New-Stopwatch
    $IsF5   = $WaveName -like $F5WaveTag
    $IsSql  = $WaveName -like $SqlWaveTag
    $Serial = $IsF5 -or $IsSql
    $Steps  = @()
    if ($IsSql) { $Steps += 'SQL AG maintenance' }
    if ($IsF5)  { $Steps += 'F5 drain' }
    $Mode = if ($Serial) { "$($Steps -join ' + '), one node at a time" } else { 'parallel' }
    Write-Log "=== Starting wave '$WaveName' ($($Servers.Count) server(s), $Mode)$(if ($Final) { ' - servers deferred while SCCM was installing' }) ===" 'INFO' -Code 'wave.start' -Data ([ordered]@{ servers = $Servers; mode = $Mode; final = [bool]$Final })

    $Batch    = @{}
    $WaveStop = $null   # set when a node of a one-at-a-time wave fails its app check
    foreach ($Server in $Servers) {
        $Ctx.Server = $Server
        $St = $State[$Server]
        $Drained = $false

        if ($PowerCycleSkip.ContainsKey($Server)) {
            $St.Action = "Skipped (power cycle: $($PowerCycleSkip[$Server]))"
            Write-Log "[PowerCycle][$Server] SKIPPED - $($PowerCycleSkip[$Server]). Not restarted at all: a normal reboot would not apply the VMware change." 'WARN' -Code 'server.skip.powercycle'
            continue
        }
        if ($F5Skip.ContainsKey($Server)) {
            $St.Action = "Skipped (F5: $($F5Skip[$Server]))"
            Write-Log "[F5][$Server] SKIPPED - $($F5Skip[$Server]). Not rebooted: a site would stay in the F5 pool while the server is down." 'WARN' -Code 'server.skip.f5'
            continue
        }
        if ($ClusterSkip.ContainsKey($Server)) {
            $St.Action = 'Skipped (SQL cluster check)'
            $St.Error  = $ClusterSkip[$Server]
            Write-Log "[Reboot][$Server] SKIPPED by the SQL cluster check: $($ClusterSkip[$Server]). Nothing was changed on this server." 'WARN' -Code 'server.skip.cluster'
            continue
        }
        if ($IsSql -and $script:SqlStopReason) {
            $St.Action = 'Skipped (SQL_AG stopped)'
            Write-Log "[SQL][$Server] SKIPPED - SQL_AG maintenance was stopped earlier in this run ($script:SqlStopReason). Nothing was changed on this node." 'WARN' -Code 'sql.skip.stopped'
            continue
        }
        if ($WaveStop) {
            $St.Action = 'Skipped (wave stopped)'
            Write-Log "[Reboot][$Server] SKIPPED - this wave was stopped: $WaveStop. Nothing was changed on this server." 'WARN' -Code 'server.skip.wavestop'
            continue
        }

        try {
            # Boot time from the pre-check: a reboot counts only if the server
            # booted after it was issued (Test-RebootCompleted), so an older
            # value here cannot confirm a reboot that did not happen.
            $Info = Get-ServerStatus -ComputerName $Server -NoBoot
            # A server picked for a power cycle gets it even without a pending
            # reboot: the change it is for is in VMware, not in Windows.
            if (-not ($ForceRebootAll -or $PowerCycleSet.ContainsKey($Server) -or $Info.NeedsReboot -eq $true)) {
                if ($null -eq $Info.NeedsReboot) {
                    # Not rebooted because the script could not tell - that is not "nothing to do"
                    $St.Action = 'Skipped (reboot state unknown)'
                    Write-Log "[Reboot][$Server] SKIPPED - pending reboot state unknown ($($Info.PendingReasons)). Remote Registry, PowerShell remoting and WMI all failed - enable one of them, or use -RebootAll." 'WARN' -Code 'server.skip.unknown'
                } else {
                    $St.Action = 'Skipped (no reboot required)'
                    if ($Info.PendingReasons) { Write-Log "[Reboot][$Server] SKIPPED - no Windows Update reboot pending ($($Info.PendingReasons) alone does not count)." 'INFO' -Code 'server.skip' }
                    else { Write-Log "[Reboot][$Server] SKIPPED - no reboot required." 'INFO' -Code 'server.skip' }
                }
                continue
            }

            # Workstation: never rebooted while a user is logged on (not even
            # with -RebootAll or a power cycle), nor when that cannot be read
            if ((Test-ClientOs $Info.OsName) -or ($PreData[$Server] -and (Test-ClientOs $PreData[$Server].OsName))) {
                $LoggedOn = Get-LoggedOnUsers -ComputerName $Server
                Register-UserAliases $LoggedOn
                $St.LoggedOn = $LoggedOn.Text
                if ($LoggedOn.State -eq 'Users') {
                    $St.Action = 'Skipped (user logged on)'
                    Write-Log "[Reboot][$Server] SKIPPED - a user is logged on to this workstation ($($LoggedOn.Text)). Not rebooted." 'WARN' -Code 'server.skip.loggedon'
                    continue
                }
                if ($LoggedOn.State -eq 'Unknown') {
                    $St.Action = 'Skipped (logged-on users unknown)'
                    $St.Error  = $LoggedOn.Text
                    Write-Log "[Reboot][$Server] SKIPPED - logged-on users of this workstation not readable ($($LoggedOn.Text)). Not rebooted: WinRM or WMI (DCOM) must answer." 'WARN' -Code 'server.skip.loggedonunknown'
                    continue
                }
                Write-Log "[Reboot][$Server] Workstation, nobody logged on" 'DEBUG' -Code 'server.loggedon'
            }

            # Another run working on this server: hands off
            if (Test-SkipLocked -Server $Server -St $St) { continue }
            # SCCM still downloading/installing an update: no reboot now
            $Sccm = Get-SccmUpdateState -Server $Server
            if ($Sccm.State -eq 'Busy') {
                if (-not $Final) {
                    $St.Action = 'Deferred (SCCM busy)'
                    if (-not $SccmDeferred.Contains($Server)) { $SccmDeferred.Add($Server) }
                    Write-Log "[SCCM][$Server] DEFERRED - $($Sccm.Text). Not rebooted now; tried again after the last wave (waits up to $SccmBusyWaitMinutes min for SCCM)." 'WARN' -Code 'server.defer.sccm'
                } else {
                    $St.Action = 'Skipped (SCCM busy)'
                    $St.Error  = $Sccm.Text
                    $After = if ($DryRun) { "(dry run: no wait; a live run waits up to $SccmBusyWaitMinutes min first)" } else { 'after the wait' }
                    Write-Log "[SCCM][$Server] SKIPPED - SCCM is still busy $After`: $($Sccm.Text). Not rebooted." 'WARN' -Code 'server.skip.sccm'
                }
                continue
            }

            if ($IsSql) {
                Add-Timeline $St 'sql.maintenance.enter'
                Enter-SqlMaintenance -Server $Server -St $St
                Add-Timeline $St 'sql.maintenance.ready'
            }
            if ($IsF5) { $Drained = Enter-F5Drain -Server $Server -St $St }

            $St.PreBootTime = if ($PreData[$Server]) { $PreData[$Server].BootTime } else { $null }
            $St.IssuedAt    = Get-Date
            if ($PowerCycleSet.ContainsKey($Server)) {
                $St.RebootMethod = 'PowerCycle'
                Invoke-VmShutdown -Server $Server
                $St.RebootIssued = -not $DryRun
                # One at a time: power it on here, so an error is handled below like a failed reboot
                if ($Serial -and -not $DryRun -and @(Complete-VmPowerCycle -Servers @($Server)).Count -gt 0) { throw $St.Error }
            } else {
                $St.RebootMethod = 'Reboot'
                Invoke-RemoteReboot -Server $Server
            }
            $St.RebootIssued = -not $DryRun
            $St.Action       = if ($DryRun) { 'DryRun (simulated)' } else { 'Reboot issued' }
            if (-not $DryRun) {
                $St.Timing['IssuedAt'] = $St.IssuedAt
                Add-Timeline $St 'reboot.issued' "previous boot $(Format-Time $St.PreBootTime)"
            }
        } catch {
            # Read before the recovery below resets SqlPaused
            $SqlChanged = $St.SqlTouched -or $St.SqlPaused -or $St.RebootIssued
            $St.Action = 'Error'
            $St.Error  = $_.Exception.Message
            Write-LogError "[Reboot][$Server] ERROR: $($_.Exception.Message)" $_ 'ERROR' 'server.error'
            if ($Drained) {
                try { Exit-F5Drain -Server $Server -St $St }
                catch { Write-LogError "[F5 RECOVERY][$Server] FAILED to put the sites back: $($_.Exception.Message). NODE IS STILL OUT OF THE POOL." $_ }
            }
            if ($St.SqlPaused) {
                try { Resume-SqlClusterNode -Server $Server -St $St }
                catch { Write-LogError "[SQL][$Server] FAILED to resume cluster node: $($_.Exception.Message). NODE IS STILL PAUSED." $_ }
            }
            if ($IsSql) {
                # A SQL error does not stop the run: the other waves continue.
                if ($SqlChanged) {
                    $script:SqlStopReason = "$Server`: $($St.Error)"
                    Write-Log "[SQL][$Server] The error came after a change on this node (AG failover or cluster pause). No further SQL_AG node is touched in this run; the other waves continue." 'ERROR' -Code 'sql.stopped'
                } else {
                    $St.Action = 'Skipped (SQL error)'
                    Write-Log "[SQL][$Server] SKIPPED - nothing was changed on this node. The run continues with the next server." 'WARN' -Code 'sql.skip'
                }
            }
            continue
        }

        if ($DryRun) {
            if (Test-HasAppCheck $St) { Write-Log "[DRY-RUN][App][$Server] Would wait up to $AppCheckMinutes min after the reboot for: $(Get-AppCheckText $St)$(if ($Drained) { ' - only then back into the F5 pool' })." }
            if ($Drained -and (Test-F5WarmOn)) { Write-Log "[DRY-RUN][F5 WARM][$Server] Would run $(if ($F5WakeUpExe) { $F5WakeUpExe } else { 'no exe' }) and check $(@(Get-F5WarmTargets -Server $Server -Urls $F5WarmUrls -Ports $F5Ports).Count) target(s) for up to $AppCheckMinutes min before the restore." }
            if ($Drained) { Exit-F5Drain -Server $Server -St $St }
            if ($IsSql) { Write-Log "[DRY-RUN][SQL][$Server] Would wait for reboot, resume the cluster node and wait until all AGs are HEALTHY." }
            continue
        }

        if ($Serial) {
            # Finish this node completely before touching the next one.
            # A timeout throws and aborts the run (the node stays drained/paused - it is down anyway).
            Write-Log "[$Server] Waiting for confirmed reboot before the next node..."
            Wait-ServersRebooted -Targets @{ $Server = $St } -TimeoutMinutes (Get-RebootTimeout @{ $Server = $St })
            $St.Action = if ($St.RebootMethod -eq 'PowerCycle') { 'Power-cycled' } else { 'Rebooted' }
            if ($PowerCycleThenRestart -and $St.RebootMethod -eq 'PowerCycle' -and @(Invoke-RestartAfterPowerCycle -Targets @{ $Server = $St }).Count -gt 0) {
                # The node works (power-on boot verified): it still gets its
                # app check and F5 restore, but no further node is touched.
                $St.Action = 'Error'
                $WaveStop  = "$Server`: the restart after its power cycle could not be issued"
                Write-Log "[$Server] The other nodes of wave '$WaveName' are not touched in this run; the other waves continue." 'ERROR' -Code 'wave.stopped'
            }

            if ($IsSql) {
                try { Exit-SqlMaintenance -Server $Server -St $St }
                catch {
                    $St.Error = $_.Exception.Message
                    Write-LogError "[SQL][$Server] $($_.Exception.Message)" $_
                    $script:SqlStopReason = "$Server rebooted but SQL/cluster did not return to healthy: $($_.Exception.Message)"
                    Write-Log "[SQL][$Server] No further SQL_AG node is touched in this run; the other waves continue." 'ERROR' -Code 'sql.stopped'
                }
            }
            # App check: services / URL up again? Then, for an F5 node, the
            # warm-up. If not, the node stays out of the F5 pool and no further
            # node of this wave is touched.
            $AppFailed = @(Wait-AppHealthy -Servers @($Server)).Count -gt 0
            if (-not $AppFailed -and $Drained -and (Test-F5WarmOn)) { $AppFailed = -not (Wait-F5Warm -Server $Server -St $St) }
            if ($AppFailed) {
                $WaveStop = "$Server failed the app check after its reboot ($($St.AppAfter))"
                if ($IsSql -and -not $script:SqlStopReason) { $script:SqlStopReason = $WaveStop }
                if ($Drained) {
                    Write-Log "[F5][$Server] NOT returned to the F5 pool: the app check failed. The listed folders keep $F5DrainedFile - rename it back to $F5AliveFile by hand once the app works (readme section 6f)." 'ERROR' -Code 'f5.kept.out'
                    $Drained = $false
                }
                Write-Log "[$Server] The other nodes of wave '$WaveName' are not touched in this run; the other waves continue." 'ERROR' -Code 'wave.stopped'
            }
            if ($Drained) {
                try { Exit-F5Drain -Server $Server -St $St }
                catch {
                    Write-LogError "[F5 RECOVERY][$Server] FAILED to put the sites back: $($_.Exception.Message)" $_
                    throw "Aborting: $Server rebooted but could not be returned to the F5 pool; not draining further nodes."
                }
                Write-Log "[F5][$Server] Waiting $F5MonitorSettleSeconds s for the F5 monitor to mark the node up..."
                Start-Sleep -Seconds $F5MonitorSettleSeconds
                Add-Timeline $St 'f5.settled'
            }
            Write-Log "[$Server] Node finished: $($St.Action)" 'DEBUG' -Code 'server.done' -Data ([ordered]@{ timing = $St.Timing })
        } else {
            $Batch[$Server] = $St
        }
    }
    $Ctx.Server = ''

    # Power cycles of this wave: all were shut down above; each VM is powered
    # on as soon as it is off. A failed one is an error, the others go on.
    $PcBatch = @($Batch.Keys | Where-Object { $Batch[$_].RebootMethod -eq 'PowerCycle' })
    if ($PcBatch.Count -gt 0) {
        foreach ($S in @(Complete-VmPowerCycle -Servers $PcBatch)) {
            $Batch[$S].Action = 'Error'
            $Batch.Remove($S)
        }
    }
    if ($Batch.Count -gt 0) {
        Write-Log "Waiting for confirmed reboot of $($Batch.Count) server(s) in wave '$WaveName'..."
        Wait-ServersRebooted -Targets $Batch -TimeoutMinutes (Get-RebootTimeout $Batch)
        foreach ($St in $Batch.Values) { $St.Action = if ($St.RebootMethod -eq 'PowerCycle') { 'Power-cycled' } else { 'Rebooted' } }
        if ($PowerCycleThenRestart) {
            $Again = @{}
            foreach ($S in @($Batch.Keys)) { if ($Batch[$S].RebootMethod -eq 'PowerCycle') { $Again[$S] = $Batch[$S] } }
            if ($Again.Count -gt 0) { foreach ($S in @(Invoke-RestartAfterPowerCycle -Targets $Again)) { $Batch[$S].Action = 'Error' } }
        }
        $null = Wait-AppHealthy -Servers @($Batch.Keys)   # failures: ATTENTION, the run goes on
    } elseif (-not $Serial -and -not $DryRun) {
        Write-Log "No servers were rebooted in wave '$WaveName'."
    }
    Write-Log "=== Wave '$WaveName' finished in $([math]::Round($WaveSw.Elapsed.TotalSeconds)) s ===" 'DEBUG' -Code 'wave.end'
    $Ctx.Wave = ''
}

# ------------------------------------------------------------------------------
# Environment of this run (sanitized in the bundle like everything else)
# ------------------------------------------------------------------------------
function Get-RunEnvironment {
    $D = [ordered]@{}
    $D.script_version = $ScriptVersion
    $D.script_path    = $PSCommandPath
    try { $D.script_sha256 = (Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash } catch { $D.script_sha256 = 'Unknown' }
    try { $D.script_modified = (Get-Item -LiteralPath $PSCommandPath).LastWriteTime } catch {}
    $D.ps_version     = "$($PSVersionTable.PSVersion)"
    $D.ps_edition     = "$($PSVersionTable.PSEdition)"
    $D.clr_version    = "$($PSVersionTable.CLRVersion)"
    try { $D.dotnet_release = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full' -ErrorAction Stop).Release } catch {}
    try {
        $Os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $D.os           = "$($Os.Caption) $($Os.Version)"
        $D.os_last_boot = $Os.LastBootUpTime
    } catch {}
    $D.process_64bit    = [Environment]::Is64BitProcess
    $D.host_name        = $env:COMPUTERNAME
    $D.account          = "$env:USERDOMAIN\$env:USERNAME"
    try { $D.elevated   = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) } catch {}
    $D.interactive      = [Environment]::UserInteractive
    $D.ps_host          = $Host.Name
    $D.language_mode    = "$($ExecutionContext.SessionState.LanguageMode)"
    try { $D.execution_policy = "$(Get-ExecutionPolicy)" } catch {}
    $D.culture          = (Get-Culture).Name
    $D.timezone         = [TimeZoneInfo]::Local.Id
    $D.utc_offset       = [TimeZoneInfo]::Local.GetUtcOffset((Get-Date)).ToString()
    $D.pid              = $PID
    return $D
}

# ------------------------------------------------------------------------------
# Leak check over the bundle: no registered real name, IP or domain may remain.
# Returns a hashtable "file: finding" -> count (findings name ALIASES only).
# ------------------------------------------------------------------------------
function Test-BundleForLeaks {
    Update-AliasRegex
    $Found = @{}
    foreach ($File in @(Get-ChildItem -LiteralPath $BundleDir -File)) {
        $Text = [System.IO.File]::ReadAllText($File.FullName)
        $Hits = New-Object System.Collections.Generic.List[string]
        if ($null -ne $script:AliasRegex) {
            foreach ($M in $script:AliasRegex.Matches($Text)) {
                $A = $AliasByName[$M.Value]
                if ($M.Value -ieq $A) { continue }   # the alias text itself
                $Hits.Add("real name of $A")
            }
        }
        foreach ($M in $Ipv4Regex.Matches($Text)) { $Hits.Add('IPv4 address') }
        foreach ($M in $Ipv6Regex.Matches($Text)) { $Hits.Add('IPv6 address') }
        if ($null -ne $DomainRegex) { foreach ($M in $DomainRegex.Matches($Text)) { $Hits.Add('domain name') } }
        foreach ($H in $Hits) {
            $Key = "$($File.Name): $H"
            $Found[$Key] = 1 + [int]$Found[$Key]
        }
    }
    return $Found
}

# ------------------------------------------------------------------------------
# HTML summary report: one self-contained page (no scripts, no external files)
# with the result, the counters, the attention items and one table grouped by
# wave in run order. -Sanitize: no real-name column, every text through
# Protect-Text (for the debug bundle; the leak check scans it too).
# ------------------------------------------------------------------------------
function Write-HtmlReport {
    param([string]$Path, [object[]]$Rows, $Counts, [string[]]$Attention, [bool]$NeedsAttention, [switch]$Sanitize)

    $Enc = {
        param($Value)
        $Text = "$Value"
        if ($Sanitize) { $Text = Protect-Text $Text }
        [System.Net.WebUtility]::HtmlEncode($Text)
    }
    # "a -> b" when it changed, else just "a"
    $Change = {
        param($Before, $After)
        if ("$Before" -eq "$After" -or -not "$Before" -or "$Before" -eq 'Unknown') { & $Enc $After }
        else { "$(& $Enc $Before)<br><span class=arrow>&rarr;</span> $(& $Enc $After)" }
    }
    $ByServer = @{}
    foreach ($R in $Rows) { $ByServer[$R.Server] = $R }

    $Sb = New-Object System.Text.StringBuilder
    $Add = { param([string]$S) [void]$Sb.Append($S) }

    $ResultText  = if ($NeedsAttention) { 'ATTENTION REQUIRED' } else { 'SUCCESS' }
    $ResultClass = if ($NeedsAttention) { 'bad' } else { 'good' }
    $ModeText    = if ($DryRun) { 'DRY-RUN (no changes made)' } else { 'LIVE' }
    & $Add @"
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Staged Reboot $(& $Enc $RunId) - $(& $Enc $RunMode) - $(& $Enc $CsvTag)</title>
<style>
 body { font: 14px/1.45 "Segoe UI", Arial, sans-serif; color: #1f2328; background: #f6f8fa; margin: 0; padding: 24px; }
 h1 { font-size: 22px; margin: 0 0 4px; }
 .meta { color: #57606a; margin-bottom: 16px; }
 .banner { padding: 12px 16px; border-radius: 6px; font-weight: 600; font-size: 16px; margin-bottom: 16px; }
 .banner.good { background: #dafbe1; color: #116329; border: 1px solid #4ac26b; }
 .banner.bad  { background: #ffebe9; color: #a40e26; border: 1px solid #ff8182; }
 .mode { display: inline-block; padding: 2px 8px; border-radius: 10px; font-size: 12px; font-weight: 600; margin-left: 8px; }
 .mode.dry { background: #ddf4ff; color: #0969da; } .mode.live { background: #ffebe9; color: #cf222e; }
 .cards { display: flex; flex-wrap: wrap; gap: 8px; margin-bottom: 16px; }
 .card { background: #fff; border: 1px solid #d0d7de; border-radius: 6px; padding: 8px 12px; min-width: 120px; }
 .card .n { font-size: 20px; font-weight: 600; } .card .l { color: #57606a; font-size: 12px; }
 .card.warn { border-color: #ff8182; background: #fff5f5; }
 .attention { background: #fff; border: 1px solid #ff8182; border-radius: 6px; padding: 8px 16px; margin-bottom: 16px; }
 .attention h2 { font-size: 15px; margin: 4px 0; color: #a40e26; } .attention li { margin: 3px 0; }
 table { border-collapse: collapse; width: 100%; background: #fff; border: 1px solid #d0d7de; }
 th { position: sticky; top: 0; background: #eaeef2; text-align: left; padding: 6px 8px; font-size: 12px; border-bottom: 1px solid #d0d7de; }
 td { padding: 5px 8px; border-bottom: 1px solid #eaeef2; vertical-align: top; }
 tr.wave td { background: #f0f3f6; font-weight: 600; border-top: 2px solid #d0d7de; }
 tr.bad td { background: #fff5f5; } tr.good td { background: #f4fdf6; }
 .ok { color: #116329; font-weight: 600; } .warnt { color: #9a6700; font-weight: 600; } .badt { color: #cf222e; font-weight: 600; }
 .tag { display: inline-block; padding: 0 6px; border-radius: 8px; background: #fff8c5; color: #7d4e00; font-size: 11px; margin-left: 6px; }
 .small { color: #57606a; font-size: 12px; } .arrow { color: #57606a; }
 .notes { max-width: 360px; } .nw { white-space: nowrap; }
</style></head><body>
<h1>Staged Reboot report<span class="mode $(if ($DryRun) { 'dry' } else { 'live' })">$(& $Enc $ModeText)</span></h1>
<div class="meta">Run $(& $Enc $RunId) &middot; waves file $(& $Enc $CsvTag).csv &middot; script $(& $Enc $ScriptVersion) &middot; run time $(& $Enc ('{0:hh\:mm\:ss}' -f $RunWatch.Elapsed))</div>
<div class="banner $ResultClass">RESULT: $ResultText</div>
<div class="cards">
"@
    foreach ($C in $Counts.GetEnumerator()) {
        $Warn = ($C.Value.Warn -and [int]$C.Value.N -gt 0)
        & $Add "<div class=`"card$(if ($Warn) { ' warn' })`"><div class=n>$(& $Enc $C.Value.N)</div><div class=l>$(& $Enc $C.Key)</div></div>`n"
    }
    & $Add "</div>`n"

    if (@($Attention).Count -gt 0) {
        & $Add "<div class=attention><h2>Needs attention</h2><ul>`n"
        foreach ($A in $Attention) { & $Add "<li>$(& $Enc $A)</li>`n" }
        & $Add "</ul></div>`n"
    }

    $Cols = @('Alias') + $(if (-not $Sanitize) { @('Server') } else { @() }) + @('Status', 'Action', 'Build', 'OS', 'Build check', 'Last boot', 'Pending reboot after', 'Notes')
    & $Add "<table><thead><tr>$(($Cols | ForEach-Object { "<th>$_</th>" }) -join '')</tr></thead><tbody>`n"
    $WaveNo = 0
    foreach ($W in $SortedWaves) {
        $WaveNo++
        $Members = @($WaveGroups[$W] | Where-Object { $ByServer.ContainsKey($_) })
        $Tag = ''
        if ($W -like $SqlWaveTag) { $Tag += '<span class=tag>SQL AG</span>' }
        if ($W -like $F5WaveTag)  { $Tag += '<span class=tag>F5 drain</span>' }
        & $Add "<tr class=wave><td colspan=$($Cols.Count)>$WaveNo. $(& $Enc $W) <span class=small>($($Members.Count) server$(if ($Members.Count -ne 1) { 's' }))</span>$Tag</td></tr>`n"
        foreach ($Server in $Members) {
            $R   = $ByServer[$Server]
            $Bad = ($R.Status -in @('Unreachable', 'NOT REBOOTED')) -or ($R.Action -in (@('Error', 'Skipped (reboot state unknown)', 'Skipped (logged-on users unknown)', 'Skipped (locked by another run)', 'Skipped (wave stopped)', 'Not reached') + $SqlSkipActions + $SccmSkipActions)) -or ($R.Action -like 'Skipped (power cycle:*') -or ($R.Action -like 'Skipped (F5:*') -or ($R.Action -match $InstallBadPattern) -or
                   $R.BuildAttention -or $R.SqlAttention -or ($R.F5State -eq 'DRAINED') -or $R.AppAttention -or ($R.FailBack -match $FailBackBadPattern)
            $RowClass = if ($Bad) { 'bad' } elseif ($R.Status -eq 'Rebooted') { 'good' } else { '' }
            $CheckClass = if ($R.BuildCheck -eq 'OK') { 'ok' } elseif ($R.BuildAttention) { 'badt' } else { 'warnt' }
            $Check = "<span class=$CheckClass>$(& $Enc $R.BuildCheck)</span>"
            if ($R.ExpectedBuild -and $R.BuildCheck -ne 'OK') { $Check += "<br><span class=small>expected $(& $Enc $R.ExpectedBuild)</span>" }
            $Pending = & $Enc $R.StillNeedsReboot
            if ($R.PendingReasonsAfter) { $Pending += "<br><span class=small>$(& $Enc $R.PendingReasonsAfter)</span>" }
            $Notes = @()
            if ($R.F5State)          { $Notes += "F5: $($R.F5State)" }
            if ($R.ClusterNodeState) { $Notes += "Cluster node: $($R.ClusterNodeState)" }
            if ($R.SqlAfter)         { $Notes += "SQL: $($R.SqlAfter)" }
            if ($R.FailBack)         { $Notes += "Fail back: $($R.FailBack)" }
            if ($R.SccmAfter -and $R.SccmAfter -ne 'SCCM: no missing updates') { $Notes += $R.SccmAfter }
            if ($R.AppAfter)         { $Notes += "App: $($R.AppAfter)" } elseif ($R.AppBefore -like 'FAILED*') { $Notes += "App (before): $($R.AppBefore)" }
            if ($R.Error)            { $Notes += "Error: $($R.Error)" }
            $StatusClass = if ($R.Status -eq 'Rebooted') { 'ok' } elseif ($R.Status -in @('Unreachable', 'NOT REBOOTED')) { 'badt' } else { '' }
            $Cells = @("<b class=nw>$(& $Enc $R.Alias)</b>")
            if (-not $Sanitize) { $Cells += "<span class=nw>$(& $Enc $R.Server)</span>" }
            $Cells += "<span class=`"$StatusClass`">$(& $Enc $R.Status)</span>"
            $Cells += (& $Enc $R.Action)
            $Cells += "<span class=nw>$(& $Change $R.VersionBefore $R.VersionAfter)</span>"
            $Cells += "<span class=small>$(& $Enc $R.OsName)</span>"
            $Cells += $Check
            $Cells += "<span class=nw>$(& $Change $R.LastBootBefore $R.LastBootAfter)</span>"
            $Cells += $Pending
            $Cells += "<div class=notes>$((($Notes | ForEach-Object { & $Enc $_ }) -join '<br>'))</div>"
            & $Add "<tr class=`"$RowClass`">$(($Cells | ForEach-Object { "<td>$_</td>" }) -join '')</tr>`n"
        }
    }
    & $Add "</tbody></table>`n<p class=small>Written $(& $Enc (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')).$(if ($Sanitize) { ' Sanitized copy: servers are shown by alias only.' })</p>`n</body></html>`n"
    [System.IO.File]::WriteAllText($Path, $Sb.ToString(), (New-Object System.Text.UTF8Encoding($false)))
}

# ------------------------------------------------------------------------------
# -Debug: mail the debug bundle files (one attachment each, no zip) to the
# address in the local settings file - only when the leak check is CLEAN.
# Settings (Staged-Reboot.settings.psd1): MailSmtpServer, MailFrom, MailTo,
# optional MailPort (25) and MailUseSsl. Never throws.
# ------------------------------------------------------------------------------
# The parameters as given, on one line (the run mail's subject, the log):
# switches by name, lists joined with ",", values with a space or quote in
# single quotes, a credential never shown. Sanitized by the caller.
function Format-CommandLine {
    param([System.Collections.IDictionary]$Bound)
    if (-not $Bound) { return 'Staged-Reboot.ps1' }
    $Parts = foreach ($K in @($Bound.Keys)) {
        $V = $Bound[$K]
        if ($V -is [System.Management.Automation.SwitchParameter]) { if ($V.IsPresent) { "-$K" } else { "-$K`:`$false" }; continue }
        if ($V -is [System.Management.Automation.PSCredential]) { "-$K <credential>"; continue }
        $T = (@($V) | ForEach-Object { "$_" }) -join ','
        if ($T -eq '' -or $T -match "[\s']") { $T = "'" + ($T -replace "'", "''") + "'" }
        "-$K $T"
    }
    return ((@('Staged-Reboot.ps1') + @($Parts)) -join ' ')
}

function Send-DebugMail {
    param([bool]$Clean)
    if (-not $MailDebug) { return }
    # The result goes to the console AND to debug_mail_result.txt in the
    # LOCAL_ONLY folder (the run log is closed by now, and a scheduled task
    # has no console). Local only: it names the relay and the addresses.
    $Say = {
        param([string]$Text, [string]$Color, [string[]]$Details = @())
        Write-Host "  -Debug: $Text" -ForegroundColor $Color
        try {
            $Lines = @("$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $Text") + @($Details | ForEach-Object { "    $_" })
            [System.IO.File]::AppendAllText((Join-Path $LocalDir 'debug_mail_result.txt'), ($Lines -join "`r`n") + "`r`n")
        } catch {}
    }
    $Missing = @('MailSmtpServer', 'MailFrom', 'MailTo' | Where-Object { -not $LocalSettings[$_] })
    if ($Missing.Count -gt 0) {
        & $Say "mail NOT sent - $($Missing -join ', ') missing in $SettingsPath (see Staged-Reboot.settings.example.psd1)." 'Yellow'
        return
    }
    if (-not $Clean) {
        & $Say "mail NOT sent - the leak check found possible real names or addresses. See $LeakReportPath" 'Red'
        return
    }
    $Where = @("SMTP server: $($LocalSettings.MailSmtpServer) port $(if ($LocalSettings.MailPort) { [int]$LocalSettings.MailPort } else { 25 }) SSL $([bool]$LocalSettings.MailUseSsl)",
               "From: $($LocalSettings.MailFrom)", "To: $(@($LocalSettings.MailTo) -join ', ')")
    try {
        # Smallest files first, up to 20 MB in all (common mail size limits)
        $Attach = New-Object System.Collections.Generic.List[string]
        $Left   = New-Object System.Collections.Generic.List[string]
        $Sum    = 0
        foreach ($F in @(Get-ChildItem -LiteralPath $BundleDir -File | Sort-Object -Property Length)) {
            if ($Sum + $F.Length -le 20MB) { $Attach.Add($F.FullName); $Sum += $F.Length } else { $Left.Add("$($F.Name) ($([math]::Round($F.Length / 1MB, 1)) MB)") }
        }
        $Result = if (-not $script:RunCompleted) { 'INCOMPLETE' } elseif ($script:ExitCode -eq 3) { 'ATTENTION REQUIRED' } else { 'SUCCESS' }
        $CmdLine = Format-CommandLine $ScriptBound
        $Body = @(
            "Staged-Reboot $ScriptVersion - run $RunId"
            "Command: $CmdLine"
            "Mode: $RunMode | CSV: $CsvTag | Result: $Result | Exit code: $($script:ExitCode)"
            ("Duration: {0:hh\:mm\:ss}" -f $RunWatch.Elapsed)
            "Attached: $(@($Attach | ForEach-Object { Split-Path -Path $_ -Leaf }) -join ', ')"
        )
        if ($Left.Count -gt 0) { $Body += "Not attached (over 20 MB in all): $($Left -join ', ') - in the debug bundle zip on the admin host" }
        $Mail = @{
            SmtpServer  = [string]$LocalSettings.MailSmtpServer
            Port        = if ($LocalSettings.MailPort) { [int]$LocalSettings.MailPort } else { 25 }
            From        = [string]$LocalSettings.MailFrom
            To          = @($LocalSettings.MailTo)
            Subject     = Protect-Text "Staged-Reboot $RunMode $CsvTag $RunId - $Result | $CmdLine"
            Body        = Protect-Text ($Body -join "`r`n")
            Attachments = $Attach.ToArray()
            ErrorAction = 'Stop'
        }
        if ($LocalSettings.MailUseSsl) { $Mail.UseSsl = $true }
        Send-MailMessage @Mail
        & $Say "debug files mailed ($($Attach.Count) file(s), $([math]::Round($Sum / 1KB)) KB)." 'Green' ($Where + @(
            'The SMTP server accepted the mail. If it never arrives, that server or a mail gateway after it dropped it',
            '(e.g. no relay to outside addresses, attachment types blocked, or the From domain fails SPF/DMARC at the receiver).',
            "Attached: $(@($Attach | ForEach-Object { [System.IO.Path]::GetFileName($_) }) -join ', ')"))
    } catch {
        # Every message in the chain plus the SMTP status code, if there is one
        $Chain = New-Object System.Collections.Generic.List[string]
        $E = $_.Exception
        while ($null -ne $E) {
            $Code = if ($E -is [System.Net.Mail.SmtpException]) { " (SMTP status $($E.StatusCode))" } else { '' }
            $Chain.Add("$($E.GetType().Name)$Code`: $("$($E.Message)".Trim())")
            $E = $E.InnerException
        }
        & $Say "mail FAILED: $(Get-InnermostMessage $_.Exception)" 'Red' ($Where + @($Chain))
    }
}

# ------------------------------------------------------------------------------
# Always runs at the end (also after an abort, a fatal error or Ctrl+C)
# ------------------------------------------------------------------------------
function Complete-Run {
    $Ctx.Stage = 'FINAL'; $Ctx.Wave = ''; $Ctx.Server = ''
    if (-not $script:RunCompleted) {
        Write-Log "Run did not complete normally (abort before start, fatal error or Ctrl+C) - see the entries above." 'WARN' -Code 'run.incomplete'
        if ($script:ExitCode -eq 0) { $script:ExitCode = 1 }
    }
    Unlock-AllServers
    Stop-ServerChecks
    if ($script:VCenterConnected) { Disconnect-VCenter }

    # Every error PowerShell recorded DURING THIS RUN, including the ones the
    # script handled. Older records (from the console before the run) can hold
    # names this run never registered, so the sanitizer could not hide them.
    try {
        $Records = New-Object System.Collections.Generic.List[object]
        foreach ($R in @($Error)) {
            if ($null -ne $ErrorMarker -and [object]::ReferenceEquals($R, $ErrorMarker)) { break }
            $Records.Add($R)
        }
        $Older = $Error.Count - $Records.Count
        Write-Log "PowerShell error list: $($Records.Count) record(s) from this run (handled ones included), oldest first; $Older older record(s) from before the run left out." 'DEBUG' -Code 'run.errors'
        for ($i = $Records.Count - 1; $i -ge 0; $i--) {
            $R   = $Records[$i]
            $Msg = if ($R -is [System.Management.Automation.ErrorRecord]) { "$($R.Exception.Message)" } else { "$R" }
            $At  = if ($R -is [System.Management.Automation.ErrorRecord] -and $R.InvocationInfo) { "line $($R.InvocationInfo.ScriptLineNumber)" } else { '' }
            Write-Log "[ErrorList #$i] $At $Msg" 'TRACE' -Code 'run.error.record' -Data ([ordered]@{ error_id = [string]$R.FullyQualifiedErrorId; category = [string]$R.CategoryInfo.Category })
        }
    } catch {}

    $AliasCounts = (@($AliasRows | Group-Object -Property Kind | ForEach-Object { "$($_.Name)=$(@($_.Group | ForEach-Object { $_.Alias } | Select-Object -Unique).Count)" }) -join ', ')
    Write-Log ("Run finished in {0:hh\:mm\:ss}. Exit code {1}. Aliases in use: {2}. Debug log write failures: {3}." -f $RunWatch.Elapsed, $script:ExitCode, $AliasCounts, $script:LogWriteErrors) 'INFO' -Code 'run.end'

    # Alias map: LOCAL ONLY (real names)
    try {
        $AliasRows | Sort-Object -Property Alias, RealName | Export-Csv -LiteralPath $AliasMapPath -NoTypeInformation -Encoding UTF8
    } catch { Write-Host "  Could not write the alias map: $($_.Exception.Message)" -ForegroundColor Red }

    # Leak check, then zip only if clean
    $Leaks = @{}
    try { $Leaks = Test-BundleForLeaks } catch { $Leaks = @{ "leak check failed: $($_.Exception.Message)" = 1 } }
    $Report = New-Object System.Collections.Generic.List[string]
    $Report.Add("Sanitizer check $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') - script $ScriptVersion")
    $Report.Add("Files scanned: $(@(Get-ChildItem -LiteralPath $BundleDir -File).Count). Checked for: $($AliasByName.Count) registered real name form(s), IPv4, IPv6, domain.")
    if ($Leaks.Count -eq 0) {
        $Report.Add('RESULT: CLEAN - no real names, IP addresses or domain found.')
    } else {
        $Report.Add('RESULT: FINDINGS - bundle NOT zipped. Review before sharing:')
        foreach ($K in ($Leaks.Keys | Sort-Object)) { $Report.Add("  $K  (x$($Leaks[$K]))") }
    }
    try { [System.IO.File]::WriteAllText($LeakReportPath, ($Report -join "`r`n") + "`r`n", $LogEncoding) } catch {}

    Write-Host ""
    if ($Leaks.Count -eq 0) {
        try {
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            if (Test-Path -LiteralPath $BundleZip) { Remove-Item -LiteralPath $BundleZip -Force }
            [System.IO.Compression.ZipFile]::CreateFromDirectory($BundleDir, $BundleZip)
            Write-Host "  Debug bundle (sanitized, safe to share): $BundleZip" -ForegroundColor Green
        } catch {
            Write-Host "  Could not zip the debug bundle: $($_.Exception.Message). Folder: $BundleDir" -ForegroundColor Yellow
        }
    } else {
        Write-Host "  SANITIZER FOUND POSSIBLE LEAKS - bundle NOT zipped. See $LeakReportPath" -ForegroundColor Red
        foreach ($K in ($Leaks.Keys | Sort-Object)) { Write-Host "    $K (x$($Leaks[$K]))" -ForegroundColor Red }
    }
    Write-Host "  Real-name files (keep on this host):     $LocalDir" -ForegroundColor Gray
    Send-DebugMail -Clean ($Leaks.Count -eq 0)
    Write-Host ""
}

# ==============================================================================
# START
# ==============================================================================
try {
    Write-Log "=================================================================="
    Write-Log "STAGED REBOOT CONTROLLER $ScriptVersion | Mode: $(if ($DryRun) { 'DRY-RUN (no changes)' } else { 'LIVE' })$(if ($InstallOnly) { ' INSTALL ONLY' }) | ForceRebootAll: $ForceRebootAll | LogLevel: $LogLevel"
    Write-Log "=================================================================="
    Write-Log "Run $RunId environment" 'DEBUG' -Code 'run.environment' -Data (Get-RunEnvironment)
    Write-Log "Command line: $(Format-CommandLine $ScriptBound)" 'INFO' -Code 'run.cmdline'
    Write-Log "Parameters and settings" 'DEBUG' -Code 'run.parameters' -Data ([ordered]@{
        CsvPath = $CsvPath; Live = [bool]$Live; RebootAll = [bool]$RebootAll; Force = [bool]$Force
        DomainSuffix = $DomainSuffix; DomainSuffixSource = $DomainSuffixSource; OutputDir = $OutputDir
        RebootTimeoutMinutes = $RebootTimeoutMinutes; PhysicalRebootTimeoutMinutes = $PhysicalRebootTimeoutMinutes; F5DrainSeconds = $F5DrainSeconds
        F5MonitorSettleSeconds = $F5MonitorSettleSeconds; SqlSyncTimeoutMinutes = $SqlSyncTimeoutMinutes
        ClusterDrainTimeoutMinutes = $ClusterDrainTimeoutMinutes
        F5FoldersFile = $F5FoldersFile; F5AliveFile = $F5AliveFile; F5DrainedFile = $F5DrainedFile; F5WarmUrlsFile = $F5WarmUrlsFile
        F5HealthPorts = @($F5HealthPorts); F5WakeUpExe = $F5WakeUpExe; F5WakeUpArgs = $F5WakeUpArgs; F5IgnoreFolders = @($F5IgnoreFolders)
        ExpectedBuildsPath = $ExpectedBuildsPath
        LogLevel = $LogLevel; ShutdownGraceSeconds = $ShutdownGraceSeconds; PollIntervalSeconds = $PollIntervalSeconds; ParallelChecks = $ParallelChecks
        PollTimeoutSeconds = $PollTimeoutSeconds; BootStableSeconds = $BootStableSeconds
        ClockSkewToleranceMinutes = $ClockSkewToleranceMinutes; ShutdownReason = $ShutdownReason
        MailDebug = $MailDebug; SettingsFileKeys = @($LocalSettings.Keys | Sort-Object); InstallOnly = [bool]$InstallOnly
        BoundParameters = @($PSBoundParameters.Keys)
    })
    Disable-ConsoleQuickEdit

    if ($InstallOnly -and $RebootAll) { Stop-Run "-InstallOnly never reboots: leave out -RebootAll. Nothing was changed." }
    $VCenterList     = @(Split-NameList $VCenter)
    $PowerCycleNames = @(Split-NameList $PowerCycle)
    $PowerCycleAsked = $PowerCycleAll -or $PowerCycleNames.Count -gt 0
    if ($InstallOnly -and $PowerCycleAsked) { Stop-Run "-InstallOnly never reboots: leave out -PowerCycle / -PowerCycleAll. Nothing was changed." }
    if ($PowerCycleAll -and $PowerCycleNames.Count -gt 0) { Stop-Run "Give -PowerCycle <servers> or -PowerCycleAll, not both. Nothing was changed." }
    if ($PowerCycleThenRestart -and -not $PowerCycleAsked) { Stop-Run "-PowerCycleThenRestart needs -PowerCycle <servers> or -PowerCycleAll. Nothing was changed." }
    if ($PowerCycleAsked -and $VCenterList.Count -eq 0) { Stop-Run "-PowerCycle needs -VCenter (the vCenter server(s) of these VMs). Nothing was changed." }

    # --- F5 drain: IsAlive folders and the warm-up lists ---
    $F5Folders = @(); $F5WarmUrls = @(); $F5Ports = @()
    $F5WarmAsked = [bool]$F5WarmUrlsFile -or @($F5HealthPorts | Where-Object { $_ }).Count -gt 0 -or [bool]$F5WakeUpExe
    if ($F5WarmAsked -and -not $F5FoldersFile) { Stop-Run "-F5WarmUrlsFile, -F5HealthPorts and -F5WakeUpExe need -F5FoldersFile (the IsAlive folders). Nothing was changed." }
    foreach ($N in @($F5AliveFile, $F5DrainedFile)) {
        if ($N -notmatch '^[A-Za-z0-9_.-]{1,100}$' -or $N -match '\.txt$') {
            # These name the IsAlive page (IsAlive.aspx / IsAliveFalse.aspx), not a list file
            Stop-Run "-F5AliveFile / -F5DrainedFile: '$N' is not the name of the IsAlive page (default IsAlive.aspx / IsAliveFalse.aspx; leave them out). The warm-up URL list is -F5WarmUrlsFile, the folder list -F5FoldersFile. Nothing was changed."
        }
    }
    if ($F5AliveFile -eq $F5DrainedFile) { Stop-Run "-F5AliveFile and -F5DrainedFile must differ. Nothing was changed." }
    if ($F5FoldersFile) {
        if (-not (Test-Path -LiteralPath $F5FoldersFile -PathType Leaf)) { Stop-Run "-F5FoldersFile not found: $F5FoldersFile. Nothing was changed." }
        try { $F5Folders = @(Read-ListFile $F5FoldersFile | ForEach-Object { ConvertTo-F5Folder $_ } | Sort-Object -Unique) }
        catch { Stop-Run "-F5FoldersFile $F5FoldersFile`: $($_.Exception.Message). Nothing was changed." }
        if ($F5Folders.Count -eq 0) { Stop-Run "-F5FoldersFile $F5FoldersFile has no folder in it. Nothing was changed." }
    }
    if ($F5WarmUrlsFile) {
        if (-not (Test-Path -LiteralPath $F5WarmUrlsFile -PathType Leaf)) { Stop-Run "-F5WarmUrlsFile not found: $F5WarmUrlsFile. Nothing was changed." }
        $F5WarmUrls = @(Read-ListFile $F5WarmUrlsFile)
        $BadUrl = @($F5WarmUrls | Where-Object { $_ -notmatch '^https?://[^/\s]' -or $_ -match '\s' }) | Select-Object -First 1
        if ($BadUrl) { Stop-Run "-F5WarmUrlsFile $F5WarmUrlsFile`: not a URL: '$BadUrl'. Nothing was changed." }
    }
    try { $F5Ports = @(Split-PortList $F5HealthPorts) } catch { Stop-Run "-F5HealthPorts: $($_.Exception.Message). Nothing was changed." }
    try { $F5Ignore = @(Split-F5IgnoreList $F5IgnoreFolders) } catch { Stop-Run "-F5IgnoreFolders: $($_.Exception.Message). Nothing was changed." }
    if ($F5WakeUpExe -and ($F5WakeUpExe -notmatch '^[A-Za-z]:\\[^"]+\.exe$' -or $F5WakeUpExe -match '\.\.')) { Stop-Run "-F5WakeUpExe must be a local path on the servers, e.g. C:\Tools\WakeUp.exe. Nothing was changed." }
    $F5FolderMode = $F5Folders.Count -gt 0
    if ($F5FolderMode) {
        Write-Log "F5 drain: $($F5Folders.Count) IsAlive folder(s), $($F5WarmUrls.Count) URL(s), $($F5Ports.Count) health port(s)$(if ($F5WakeUpExe) { ', WakeUp exe' }), ignored folder names: $(if ($F5Ignore.Count) { $F5Ignore -join ', ' } else { 'none' })" 'INFO' -Code 'f5.config' -Data ([ordered]@{ folders = $F5Folders; urls = $F5WarmUrls.Count; ports = $F5Ports; exe = $F5WakeUpExe; alive = $F5AliveFile; drained = $F5DrainedFile; ignore = $F5Ignore })
    }
    if ($DomainSuffixSource -eq 'none') {
        Write-Log "No -DomainSuffix and no DomainSuffix in $SettingsPath`: short names in the CSV are used as they are, and the AD domain is NOT masked in the debug bundle. Create that file (see Staged-Reboot.settings.example.psd1)." 'WARN' -Code 'run.domainsuffix.none'
    }

    # --- Import CSV & build ordered target list ---
    $Ctx.Stage = 'CSV'
    Write-Log "Loading target hosts from $CsvPath..."
    try { Write-Log "CSV file: $((Get-Item -LiteralPath $CsvPath).Length) bytes, modified $((Get-Item -LiteralPath $CsvPath).LastWriteTime), SHA256 $((Get-FileHash -LiteralPath $CsvPath -Algorithm SHA256).Hash)" 'DEBUG' -Code 'csv.file' } catch {}
    $CsvData = @(Import-Csv -LiteralPath $CsvPath)
    if ($CsvData.Count -eq 0) { Stop-Run "CSV file $CsvPath has no rows. Nothing was changed." }
    $Columns = $CsvData[0].PSObject.Properties.Name
    foreach ($Col in 'servername', 'wave') {
        if ($Columns -notcontains $Col) { Stop-Run "CSV is missing required column '$Col'. Found: $($Columns -join ', '). Nothing was changed." }
    }
    $HasSqlInstanceColumn = $Columns -contains 'sqlinstance'
    Write-Log "CSV: $($CsvData.Count) row(s), columns: $($Columns -join ', ')" 'DEBUG' -Code 'csv.loaded'

    $State      = [ordered]@{}   # Server -> per-server state (case-insensitive keys)
    $WaveGroups = @{}            # Wave   -> List[string] of servers, in CSV order

    $RowNo = 1
    foreach ($Row in $CsvData) {
        $RowNo++                 # data rows start at line 2
        $Server   = "$($Row.servername)".Trim()
        $WaveName = "$($Row.wave)".Trim()
        if (-not $Server) { Write-Log "[CSV] Line ${RowNo}: empty servername - skipped." 'DEBUG' -Code 'csv.skip'; continue }
        # Alias BEFORE the name is logged anywhere (servers listed by IP get one too)
        $IsIp = Test-IsIpAddress $Server
        if ($IsIp) { $null = Register-Alias -Name $Server -Kind 'SRV' }
        else { $null = Register-HostAlias -Name $Server -Kind 'SRV' }
        if (-not $WaveName) { Write-Log "[CSV] '$Server' has no wave - skipped." 'WARN'; continue }
        if ($IsIp -and $WaveName -like $SqlWaveTag) {
            Stop-Run "CSV line ${RowNo}: '$Server' is an IP address in SQL_AG wave '$WaveName'. SQL_AG servers must be listed by name (the cluster node name is taken from it). Nothing was changed."
        }
        $Server = ConvertTo-Fqdn $Server
        if ($State.Contains($Server)) {
            Write-Log "[CSV] Duplicate '$Server' in wave '$WaveName' ignored (already in wave '$($State[$Server].Wave)')." 'WARN'
            continue
        }

        # SQL instance for SQL_AG waves: optional column, default = default instance on the server
        $SqlInstance = if ($HasSqlInstanceColumn) { "$($Row.sqlinstance)".Trim() } else { '' }
        $SqlInstance = if ($SqlInstance) { Resolve-SqlInstance $SqlInstance } else { $Server }

        # App check after the reboot: optional columns services (| separated,
        # "none" = off) and checkurl. Default for F5_Drain: W3SVC if installed.
        $RawSvc  = if ($Columns -contains 'services') { "$($Row.services)".Trim() } else { '' }
        $AppSvc  = @($RawSvc -split '[|;]' | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -ne 'none' })
        $AppOpt  = @()
        if (-not $RawSvc -and $WaveName -like $F5WaveTag) { $AppSvc = @('W3SVC'); $AppOpt = @('W3SVC') }
        $AppUrl  = if ($Columns -contains 'checkurl') { "$($Row.checkurl)".Trim() } else { '' }
        if ($AppUrl) {
            if ($AppUrl -notmatch '^https?://[^/]') { Stop-Run "CSV line ${RowNo}: checkurl must start with http:// or https:// and a host name. Nothing was changed." }
            $UrlHost = ([uri]$AppUrl).Host
            if (-not (Test-IsIpAddress $UrlHost)) { $null = Register-HostAlias -Name $UrlHost }
        }

        $State[$Server] = [PSCustomObject]@{
            Server       = $Server
            Alias        = $AliasByName[$Server]
            Wave         = $WaveName
            Action       = 'Not reached'
            Error        = $null
            PreBootTime  = $null
            IssuedAt     = $null
            RebootIssued = $false
            Verified     = $false
            SqlInstance  = $SqlInstance
            SqlAgs       = @()
            SqlPaused    = $false
            SqlTouched   = $false   # an AG was failed over from this node
            FailBack     = ''       # AGs failed back to this node at the end of Stage 2 (one result each)
            SccmBefore   = ''       # SCCM client state at the pre-check (text)
            SccmState    = ''       # ... as Busy / Error / Ready / NoClient / Unknown
            SccmMissing  = -1       # ... number of updates SCCM lists (-1 = not read)
            AppServices  = $AppSvc  # app check (see Get-AppHealth)
            AppOptional  = $AppOpt
            AppUrl       = $AppUrl
            AppBefore    = ''       # app check result at the pre-check
            AppAfter     = ''       # ... after the reboot
            AppOk        = $null    # $false = failed after the reboot
            F5Before     = ''       # IsAlive folders at the pre-check: InPool / DRAINED / NotFound / BOTH
            F5Detail     = ''       # ... "<in pool>/<listed> in pool"
            F5WinRm      = ''       # pre-check: WinRM error when the F5 warm-up needs it
            F5Ignored    = ''       # pre-check: unlisted IsAlive folders matching -F5IgnoreFolders
            Access       = ''       # pre-check access probe, one line
            Timing       = [ordered]@{}
            Timeline     = New-Object System.Collections.Generic.List[object]
            LastPoll     = ''
            RebootMethod = ''       # Reboot / PowerCycle, once a restart was started
            BitLocker    = ''       # picked for a power cycle: BitLocker status at the pre-check
            Hardware     = ''       # pre-check: 'VM (...)', 'Physical (...)' or 'Unknown: <reason>'
            HardwareKind = ''       # VM / Physical / Unknown ('' = not read: treated as not known)
            LoggedOn     = ''       # workstation: 'none', the users, or 'unknown: <why>' at the last check ('' = server)
        }
        if (-not $WaveGroups.ContainsKey($WaveName)) {
            $WaveGroups[$WaveName] = New-Object System.Collections.Generic.List[string]
        }
        $WaveGroups[$WaveName].Add($Server)
        Write-Log "[CSV] Line ${RowNo}: $Server -> wave '$WaveName'$(if ($WaveName -like $SqlWaveTag) { ", SQL instance $SqlInstance" })" 'DEBUG' -Code 'csv.row'
    }

    # Natural sort: Wave2 before Wave10
    $SortedWaves = @($WaveGroups.Keys | Sort-Object { [regex]::Replace($_, '\d+', { $args[0].Value.PadLeft(10, '0') }) })
    if ($State.Count -eq 0) { Stop-Run "CSV file $CsvPath contains no usable server rows. Nothing was changed." }
    if (-not $InstallOnly -and -not $F5FolderMode -and @($State.Values | Where-Object { $_.Wave -like $F5WaveTag }).Count -gt 0) {
        Stop-Run "F5_Drain waves need -F5FoldersFile (the IsAlive folders, TargetFolders.txt format). Nothing was changed."
    }

    # --- Power cycle (VMware): which servers ---
    if ($PowerCycleAsked) {
        $Pc = Resolve-PowerCycleList -Requested $PowerCycleNames -All ([bool]$PowerCycleAll) -CsvServers @($State.Keys)
        if (@($Pc.Unknown).Count -gt 0) {
            foreach ($U in @($Pc.Unknown)) { if (-not (Test-IsIpAddress $U)) { $null = Register-HostAlias -Name $U } }
            Stop-Run "-PowerCycle: not in the CSV: $(@($Pc.Unknown) -join ', '). Nothing was changed."
        }
        foreach ($S in @($Pc.Servers)) { $PowerCycleSet[$S] = $true }
        Write-Log "Power cycle (VMware) instead of a reboot for $($PowerCycleSet.Count) server(s): $(@($Pc.Servers) -join ', ')" 'INFO' -Code 'powercycle.asked'
    }

    # The host running this script must never be in the list: rebooting it kills the run halfway
    # COMPUTERNAME is the NetBIOS name (max 15 characters); GetHostName() is the full host name
    $SelfNames   = @($env:COMPUTERNAME, [System.Net.Dns]::GetHostName(), 'localhost')
    $SelfTargets = @($State.Keys | Where-Object { (Get-ShortName $_) -in $SelfNames -or $_ -in @('127.0.0.1', '::1') })
    if ($SelfTargets.Count -gt 0) {
        if ($Live) { Stop-Run "The CSV contains the host running this script ($($SelfTargets -join ', ')). Run the script from another host or remove that line. Nothing was changed." }
        Write-Log "The CSV contains the host running this script ($($SelfTargets -join ', ')). A LIVE run will refuse to start." 'WARN'
    }

    # --- Expected builds (optional): OS build number -> UBR this month's update must reach ---
    # Without -ExpectedBuildsPath: ExpectedBuildsPath from the settings file
    # (must exist), else expected_builds.csv next to this script when it exists.
    $ExpectedBuilds = @{}
    if (-not $ExpectedBuildsPath -and $LocalSettings.ExpectedBuildsPath) {
        # Checked BEFORE the assignment: the parameter's ValidateScript also
        # runs on assignment and would throw its own, less clear error
        $FromSettings = [string]$LocalSettings.ExpectedBuildsPath
        if (-not (Test-Path -LiteralPath $FromSettings -PathType Leaf)) { Stop-Run "Expected builds file $FromSettings (ExpectedBuildsPath in the settings file) not found. Nothing was changed." }
        $ExpectedBuildsPath = $FromSettings
        Write-Log "No -ExpectedBuildsPath given: using $ExpectedBuildsPath (settings file)" 'INFO' -Code 'build.file.settings'
    }
    if (-not $ExpectedBuildsPath) {
        $DefaultBuildsPath = Join-Path $PSScriptRoot 'expected_builds.csv'
        if (Test-Path -LiteralPath $DefaultBuildsPath -PathType Leaf) {
            $ExpectedBuildsPath = $DefaultBuildsPath
            Write-Log "No -ExpectedBuildsPath given: using $DefaultBuildsPath" 'INFO' -Code 'build.file.default'
        }
    }
    if ($ExpectedBuildsPath) {
        $BuildsAge = [int]((Get-Date) - (Get-Item -LiteralPath $ExpectedBuildsPath).LastWriteTime).TotalDays
        if ($BuildsAge -gt 35) {
            Write-Log "Expected builds file is $BuildsAge days old - it may be last month's. Run Update-ExpectedBuilds.ps1 first." 'WARN' -Code 'build.file.old'
        }
        $BuildRows = @(Import-Csv -LiteralPath $ExpectedBuildsPath)
        if ($BuildRows.Count -eq 0 -or @($BuildRows[0].PSObject.Properties.Name) -notcontains 'build') {
            Stop-Run "Expected builds file $ExpectedBuildsPath needs columns 'os,build' and at least one row. Nothing was changed."
        }
        $Line = 1
        foreach ($R in $BuildRows) {
            $Line++
            $Text = "$($R.build)".Trim()
            if (-not $Text) { continue }
            if ($Text -notmatch '^(?:10\.0\.)?(\d{4,6})\.(\d+)$') {
                Stop-Run "Expected builds file line ${Line}: build '$Text' is not like 20348.2762. Nothing was changed."
            }
            $B     = [int]$Matches[1]
            $Ubr   = [int]$Matches[2]   # before any other -match changes $Matches
            $Label = "$($R.os)".Trim()
            # A row whose os label names no "Server" (e.g. "Windows 11 24H2") is for clients
            $Key   = Get-BuildKey -Build $B -OsName $(if ($Label) { $Label } else { 'Server' })
            if ($ExpectedBuilds.ContainsKey($Key)) { Stop-Run "Expected builds file line ${Line}: build $Key is listed twice. Nothing was changed." }
            # kb + files (paths separated by |): written by Update-ExpectedBuilds.ps1 1.7.0+, used by -InstallOnly
            $Files = @("$($R.files)" -split '\|' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            if ($InstallOnly -and $Files.Count -gt 0) {
                $Gone = @($Files | Where-Object { -not (Test-Path -LiteralPath $_ -PathType Leaf) })
                if ($Gone.Count -gt 0) {
                    Write-Log "Expected builds file line ${Line}: $($Gone.Count) of $($Files.Count) update file(s) not readable from this host ($($Gone -join ', ')) - no install for $Label." 'WARN' -Code 'install.files.missing'
                    $Files = @()
                }
            }
            # kb goes into a folder name and the DISM command line: only KB + digits
            $Kb = "$($R.kb)".Trim()
            if ($Kb -and $Kb -notmatch '^KB\d{6,8}$') { Stop-Run "Expected builds file line ${Line}: kb '$Kb' is not like KB5012345. Nothing was changed." }
            $ExpectedBuilds[$Key] = [PSCustomObject]@{ Build = $B; Ubr = $Ubr; Label = $Label; Kb = $Kb; Files = $Files }
        }
        if ($ExpectedBuilds.Count -eq 0) { Stop-Run "Expected builds file $ExpectedBuildsPath has no build values. Nothing was changed." }
        if ($InstallOnly -and @($ExpectedBuilds.Values | Where-Object { $_.Files.Count -gt 0 -and $_.Kb }).Count -eq 0) {
            Stop-Run "-InstallOnly: the expected builds file lists no usable update files (column 'files'). Run Update-ExpectedBuilds.ps1 (1.7.0 or newer) first. Nothing was changed."
        }
        foreach ($Key in ($ExpectedBuilds.Keys | Sort-Object)) {
            $E = $ExpectedBuilds[$Key]
            Write-Log "Expected build: $($E.Label) -> 10.0.$($E.Build).$($E.Ubr) or newer" 'INFO' -Code 'build.expected'
        }
    } else {
        if ($InstallOnly) { Stop-Run "-InstallOnly needs the expected builds file with the update files from SCCM (Update-ExpectedBuilds.ps1). Nothing was changed." }
        Write-Log "No expected builds file (no -ExpectedBuildsPath, none in the settings file, no expected_builds.csv next to the script): each server's build is compared with the newest build of the same Windows version in this run." 'INFO' -Code 'build.fleet'
    }

    # --- SQL_AG prerequisites ---
    # -InstallOnly touches no SQL or cluster: no SQL prerequisites
    $HasSqlWaves = (-not $InstallOnly) -and @($SortedWaves | Where-Object { $_ -like $SqlWaveTag }).Count -gt 0
    if ($HasSqlWaves) {
        try {
            Import-Module FailoverClusters -ErrorAction Stop
            $ClusterModuleOk = $true
            $Mod = Get-Module FailoverClusters | Select-Object -First 1
            Write-Log "FailoverClusters module loaded (version $($Mod.Version.Major).$($Mod.Version.Minor))." 'DEBUG' -Code 'prereq.cluster'
        } catch {
            Write-Log "FailoverClusters module import failed: $(Get-InnermostMessage $_.Exception)" 'DEBUG' -Code 'prereq.cluster.error'
        }
        if (-not $ClusterModuleOk) {
            if ($Live) {
                Stop-SqlWork 'SQL_AG waves need the FailoverClusters PowerShell module (RSAT: Failover Clustering Tools) on this host'
            } else {
                Write-Log "FailoverClusters module not found - cluster steps cannot be simulated, and a LIVE run will skip all SQL_AG servers." 'WARN'
            }
        }
        Initialize-SqlCredential
    } elseif ($SqlCredentialFile -or $SqlCredential -ne [System.Management.Automation.PSCredential]::Empty) {
        Write-Log "SQL credential given, but this CSV has no SQL_AG waves - not used." 'INFO' -Code 'prereq.sqlcred.unused'
    }

    # --- Power cycle (VMware): vCenter and the picked VMs ---
    # A picked server that cannot be power-cycled is skipped, never rebooted
    # the normal way: that would not apply the VMware change it is picked for.
    if ($PowerCycleSet.Count -gt 0) {
        foreach ($Vc in $VCenterList) {
            if (Test-IsIpAddress $Vc) { $null = Register-Alias -Name $Vc -Kind 'SRV' } else { $null = Register-HostAlias -Name $Vc }
        }
        $VcError = ''; $VcCred = $null; $VcFileError = $false
        if ($VCenterCredentialFile) {
            try { $VcCred = Read-VCenterCredential -Path $VCenterCredentialFile }
            catch { $VcError = Get-InnermostMessage $_.Exception; $VcFileError = $true }
        }
        if (-not $VcError) {
            try {
                Connect-VCenter -Servers $VCenterList -Credential $VcCred
                $VCenterConnected = $true
                Write-Log "Power cycle: connected to vCenter $($VCenterList -join ', ') (sign-in: $(if ($VcCred) { 'vCenter credential file' } else { 'this Windows account' }))." 'INFO' -Code 'powercycle.connect'
            } catch {
                $VcError = Get-InnermostMessage $_.Exception
                # PowerCLI's answer when vCenter takes no Windows (SSPI) sign-in
                if (-not $VcCred -and $VcError -match 'user name and/or password') { $VcError += ' - vCenter does not accept the Windows sign-in of this account: save a vCenter credential file (New-CredentialFile.ps1) and pass -VCenterCredentialFile, readme section 6e' }
            }
        }
        if ($VcError) {
            if ($Live) { Stop-Run "Power cycle: vCenter not reachable ($($VCenterList -join ', ')): $VcError.$(if (-not $VcFileError) { ' Is PowerCLI installed for Windows PowerShell 5.1, and may this account sign in to vCenter?' }) Nothing was changed." }
            Write-Log "Power cycle: vCenter not reachable ($($VCenterList -join ', ')): $VcError. A LIVE run will refuse to start." 'WARN' -Code 'powercycle.connect.error'
            foreach ($S in @($PowerCycleSet.Keys)) { $PowerCycleSkip[$S] = 'vCenter not reachable' }
        } else {
            foreach ($S in @($PowerCycleSet.Keys)) {
                $Vm = $null; $Why = ''
                try { $Vm = Get-VmInfo -Server $S; $Why = Get-PowerCycleProblem $Vm }
                catch { $Why = "vCenter lookup failed: $(Get-InnermostMessage $_.Exception)" }
                if ($Vm -and $Vm.Name -and $Vm.Name -ne (Get-ShortName $S)) { $null = Register-HostAlias -Name $Vm.Name }
                if ($Why) {
                    $PowerCycleSkip[$S] = $Why
                    Write-Log "[PowerCycle][$S] will be SKIPPED, not restarted at all: $Why" 'WARN' -Code 'powercycle.skip'
                } else {
                    $VmBySrv[$S] = $Vm.Vm
                    Write-Log "[PowerCycle][$S] VM $($Vm.Name): $($Vm.PowerState), VMware Tools running." 'INFO' -Code 'powercycle.vm'
                }
            }
        }
    } elseif ($VCenterCredentialFile) {
        Write-Log 'vCenter credential file given, but no power cycle in this run - not used.' 'INFO' -Code 'powercycle.cred.unused'
    }

    # --- WinRM to a domain without Kerberos (e.g. reached over an external trust) ---
    # Targets with Remote Registry disabled are read through WinRM. Kerberos does
    # not work across an external trust, and WinRM falls back to NTLM only for
    # names in this host's TrustedHosts list. So "*<DomainSuffix>" is added once
    # (persistent, on THIS host only - nothing changes on any target, also in a
    # dry run). Kerberos is still tried first; with the NTLM fallback the target
    # is not mutually authenticated. The previous list is not logged (it may
    # hold names the sanitizer does not know). When Group Policy owns the list it
    # cannot be changed here; Get-StateViaWmi (DCOM, NTLM fallback) covers that.
    if ($DomainSuffix) {
        $TrustPattern = "*$DomainSuffix"
        try {
            $TrustedNow = "$((Get-Item -Path WSMan:\localhost\Client\TrustedHosts -ErrorAction Stop).Value)"
            $TrustedSet = @($TrustedNow -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            if ($TrustedSet -contains '*' -or $TrustedSet -contains $TrustPattern) {
                Write-Log "WinRM TrustedHosts already covers $TrustPattern." 'DEBUG' -Code 'prereq.winrm.trusted'
            } else {
                Set-Item -Path WSMan:\localhost\Client\TrustedHosts -Value $TrustPattern -Concatenate -Force -ErrorAction Stop
                Write-Log "WinRM TrustedHosts on this host: added '$TrustPattern' ($($TrustedSet.Count) entr$(if ($TrustedSet.Count -eq 1) { 'y' } else { 'ies' }) before) - NTLM fallback for targets whose domain has no Kerberos trust." 'WARN' -Code 'prereq.winrm.trusted.added'
            }
        } catch {
            $Why = (Get-InnermostMessage $_.Exception).TrimEnd('.')
            if ($Why -match 'controlled by polic') {
                Write-Log "WinRM TrustedHosts is set by Group Policy on this host - not changed. Targets without Remote Registry where WinRM Kerberos fails are read through WMI (DCOM) instead." 'INFO' -Code 'prereq.winrm.trusted.gpo'
            } else {
                Write-Log "WinRM TrustedHosts could not be checked or set: $Why. Targets without Remote Registry are read through WMI (DCOM) if WinRM fails." 'WARN' -Code 'prereq.winrm.trusted.error'
            }
        }
    }

    # ------------------------------------------------------------------------------
    # Safety gate: show the plan (real names + aliases); a LIVE run must be
    # confirmed by typing REBOOT (or -Force for unattended runs).
    # ------------------------------------------------------------------------------
    $Ctx.Stage = 'PLAN'
    # Console view: one header line per wave (in run order), then one line per
    # server ("SRV-14  NAME"). Names are shown without -DomainSuffix when they
    # end with it.
    $ShowName = {
        param([string]$Name)
        if ($DomainSuffix -and $Name.EndsWith($DomainSuffix, [StringComparison]::OrdinalIgnoreCase)) { $Name.Substring(0, $Name.Length - $DomainSuffix.Length) } else { $Name }
    }
    $Rule = '  ' + ('-' * 60)
    Write-Host ""
    $Shortened = $DomainSuffix -and @($State.Keys | Where-Object { $_.EndsWith($DomainSuffix, [StringComparison]::OrdinalIgnoreCase) }).Count -gt 0
    Write-Host "  PLAN  $($State.Count) servers in $($SortedWaves.Count) waves, in this order$(if ($Shortened) { "  (names without $DomainSuffix)" })"
    Write-Host $Rule
    $WaveNo = 0
    foreach ($W in $SortedWaves) {
        $WaveNo++
        $Tag = ''
        if ($W -like $SqlWaveTag) { $Tag += '  [SQL AG]' }
        if ($W -like $F5WaveTag)  { $Tag += '  [F5 drain]' }
        $Members = @($WaveGroups[$W])
        $Color   = if ($Tag) { 'Yellow' } else { 'White' }
        Write-Host ("  {0,2}. {1}  ({2} server{3}){4}" -f $WaveNo, $W, $Members.Count, $(if ($Members.Count -ne 1) { 's' }), $Tag) -ForegroundColor $Color
        foreach ($M in $Members) { Write-Host ("      {0,-7} {1}" -f $State[$M].Alias, (& $ShowName $M)) }
        Write-Log "Plan: wave '$W'$Tag -> $($WaveGroups[$W] -join ', ')" 'DEBUG' -Code 'plan.wave'
    }
    Write-Host $Rule
    if ($InstallOnly) {
        Write-Host "  INSTALL ONLY: this month's update on servers with no SCCM client or a failed SCCM install, when their build is behind. NO reboots."
    } else {
        Write-Host "  Reboot: $(if ($ForceRebootAll) { 'ALL servers (-RebootAll)' } else { 'only servers with a pending reboot' })"
        if ($PowerCycleSet.Count -gt 0) {
            Write-Host "  Power cycle (VMware) instead of a reboot: $($PowerCycleSet.Count) server(s) via $($VCenterList -join ', ') - guest shutdown, PoweredOff, power on$(if ($PowerCycleThenRestart) { ', then one more Windows restart' })$(if ($PowerCycleSkip.Count) { "; $($PowerCycleSkip.Count) will be SKIPPED (see above)" })"
        }
        $AppChecked = @($State.Values | Where-Object { Test-HasAppCheck $_ }).Count
        if ($AppChecked) { Write-Host "  App check after the reboot: $AppChecked server(s) (services / URL, up to $AppCheckMinutes min; an F5 node that fails stays out of the pool)" }
    }
    Write-Host ""

    if (-not $Live) {
        Write-Host "  DRY-RUN: nothing will be changed. Add -Live to actually reboot (Get-Help $($MyInvocation.MyCommand.Name) -Examples)." -ForegroundColor Cyan
        Write-Host ""
    } else {
        if ($InstallOnly) {
            Write-Host "  *** LIVE RUN - THE UPDATE WILL BE INSTALLED ON THE SERVERS THAT NEED IT (no reboots) ***" -ForegroundColor Red
        } else {
            Write-Host "  *** LIVE RUN - THE SERVERS ABOVE WILL BE REBOOTED ***" -ForegroundColor Red
        }
        if ($HasSqlWaves) { Write-Host "  *** SQL_AG waves: availability groups WILL BE FAILED OVER and cluster nodes paused ***" -ForegroundColor Red }
        Write-Host ""
        if (-not $Force) {
            if (-not [Environment]::UserInteractive) {
                Stop-Run "LIVE run needs -Force when running unattended. Aborted - nothing was changed."
            }
            $Answer = $null
            $Word = if ($InstallOnly) { 'INSTALL' } else { 'REBOOT' }
            try { $Answer = Read-Host "  Type $Word (capitals) to continue, anything else aborts" } catch {}
            if ($Answer -cne $Word) {
                Stop-Run "LIVE run not confirmed. Aborted - nothing was changed." 'WARN'
            }
        }
        Write-Log "LIVE run confirmed by $env:USERDOMAIN\$env:USERNAME$(if ($Force) { ' (-Force, no prompt)' })."
    }

    # ==============================================================================
    # STAGE 1: Pre-Check
    # ==============================================================================
    $Ctx.Stage = 'STAGE1'
    $StageSw = New-Stopwatch
    Write-Log "=== STAGE 1: Pre-Check for $($State.Count) target server(s) ==="
    $PreData = @{}
    $PreSql  = @{}
    $Since48 = (Get-Date).AddDays(-2)
    $Steps   = @{}
    foreach ($Server in @($State.Keys)) {
        $Steps[$Server] = @(
            @{ Name = 'Status'; Command = 'Get-ServerStatus';    Params = @{ ComputerName = $Server } }
            # Only at -LogLevel Trace: it costs seconds per server, and the
            # events around a reboot are logged after it anyway (Stage 3)
            @{ Name = 'Events'; Command = 'Write-RebootEvents';  Params = @{ Server = $Server; Since = $Since48; Max = 15; Label = 'pre-check, last 48 h'; Level = 'TRACE' } }
            @{ Name = 'Sccm';   Command = 'Get-SccmUpdateState'; Params = @{ Server = $Server } }
            @{ Name = 'Hardware'; Command = 'Get-ServerHardware'; Params = @{ ComputerName = $Server } }
        )
    }
    Start-ServerChecks $Steps
    # Access probe, all servers at once: the TCP ports this script uses.
    # With the lines below it makes a dry run the pre-flight check.
    $Probe = New-Object System.Collections.Generic.List[object]
    foreach ($Server in @($State.Keys)) {
        foreach ($P in $ProbePorts) { $Probe.Add([PSCustomObject]@{ Host = $Server; Port = $P.Port }) }
        if ($State[$Server].Wave -like $SqlWaveTag -and -not $InstallOnly) {
            $SqlT = Get-SqlTcpTarget $State[$Server].SqlInstance
            if ($SqlT) { $Probe.Add($SqlT) }
        }
    }
    $AddrAnswered = @{}
    $PortOpen = Invoke-Timed "access probe ($($Probe.Count) TCP ports)" { Test-TcpPorts -Targets $Probe.ToArray() -TimeoutMs 2000 -Answered $AddrAnswered }
    foreach ($Server in @($State.Keys)) {
        $Ctx.Server = $Server
        $St = $State[$Server]
        $Dns = Get-DnsSummary -ComputerName $Server
        Write-Log "[Pre-Check][$Server] DNS: $(if ($Dns.ok) { "$($Dns.ipv4_count) IPv4 / $($Dns.ipv6_count) IPv6 address(es)" } else { "FAILED - $($Dns.error)" }) in $($Dns.ms) ms" 'DEBUG' -Code 'server.dns' -Data $Dns
        try {
            $Info = Get-ServerCheck $Server 'Status'
            $PreData[$Server] = $Info
            Write-Log "[Pre-Check][$Server] ONLINE | Build: $($Info.BuildVer) [$($Info.OsName)] | LastBoot: $($Info.LastBoot) | Uptime: $($Info.Uptime) | NeedsReboot: $(Format-Flag $Info.NeedsReboot) $(if ($Info.PendingReasons) { "($($Info.PendingReasons))" })"
            $null = Get-ServerCheck $Server 'Events'
            $Sccm = Get-ServerCheck $Server 'Sccm'
            $St.SccmBefore = $Sccm.Text
            $St.SccmState  = $Sccm.State
            $St.SccmMissing = @($Sccm.Updates).Count
            if ($Sccm.State -ne 'Ready') { Write-Log "[Pre-Check][$Server] $($Sccm.Text)" $(if ($Sccm.State -eq 'NoClient') { 'INFO' } else { 'WARN' }) -Code 'precheck.sccm' }
            $Hw = Get-ServerCheck $Server 'Hardware'
            $St.Hardware     = $Hw.Text
            $St.HardwareKind = $Hw.Kind
            Write-Log "[Pre-Check][$Server] Hardware: $($Hw.Text)" $(if ($Hw.Kind -eq 'Unknown') { 'WARN' } else { 'DEBUG' }) -Code 'precheck.hardware'
            if ((Test-ClientOs $Info.OsName) -and -not $InstallOnly) {
                $LoggedOn = Get-LoggedOnUsers -ComputerName $Server
                Register-UserAliases $LoggedOn
                $St.LoggedOn = $LoggedOn.Text
                if ($LoggedOn.State -eq 'None') { Write-Log "[Pre-Check][$Server] Workstation, nobody logged on" 'DEBUG' -Code 'precheck.loggedon' }
                else { Write-Log "[Pre-Check][$Server] Workstation, logged on: $($LoggedOn.Text). Checked again right before its reboot: not rebooted while a user is logged on." 'WARN' -Code 'precheck.loggedon' }
            }
            if ($Hw.Kind -eq 'Physical' -and $PowerCycleSkip[$Server] -eq 'VM not found in vCenter') {
                $PowerCycleSkip[$Server] = "physical server $($Hw.Text -replace '^Physical ', ''), not a VM"
                Write-Log "[PowerCycle][$Server] will be SKIPPED, not restarted at all: $($PowerCycleSkip[$Server])" 'WARN' -Code 'powercycle.skip'
            }
            if ($St.Wave -like $F5WaveTag -and -not $InstallOnly) {
                $F5States     = @(Get-F5FolderStates -Server $Server)
                $St.F5Before  = Get-F5FileState -Server $Server
                $St.F5Detail  = "$(@($F5States | Where-Object { $_.State -eq 'InPool' }).Count)/$($F5States.Count) in pool"
                $F5Unlisted   = @(Find-F5UnlistedAlive -Server $Server)
                $F5IgnoredHere = @($F5Unlisted | Where-Object { Test-F5IgnoredFolder $_ $F5Ignore })
                if ($F5IgnoredHere.Count) {
                    $F5Unlisted   = @($F5Unlisted | Where-Object { -not (Test-F5IgnoredFolder $_ $F5Ignore) })
                    $St.F5Ignored = $F5IgnoredHere -join ', '
                    foreach ($F in $F5IgnoredHere) { Write-Log "[F5][$Server] ignored, not drained (matches -F5IgnoreFolders $(Test-F5IgnoredFolder $F $F5Ignore)): $F" 'WARN' -Code 'precheck.f5ignored' }
                }
                if ((Test-F5WarmOn) -and $St.F5Before -ne 'NotFound') { $St.F5WinRm = Test-F5WinRm -Server $Server }
                if ($St.F5Before -eq 'NotFound') { $F5Skip[$Server] = "no listed $F5AliveFile folder found" }
                elseif ($F5Unlisted.Count -gt 0) { $F5Skip[$Server] = "$F5AliveFile outside the list: $($F5Unlisted -join ', ')" }
                Write-Log "[Pre-Check][$Server] F5: $(($F5States | ForEach-Object { "$($_.Folder)=$($_.State)" }) -join ', ')$(if ($F5Unlisted.Count) { " | NOT in the list: $($F5Unlisted -join ', ')" })" $(if ($F5Skip.ContainsKey($Server) -or $St.F5Before -ne 'InPool') { 'WARN' } else { 'DEBUG' }) -Code 'precheck.f5'
            }
            if ((Test-HasAppCheck $St) -and -not $InstallOnly) {
                $App = Get-AppHealth -Server $Server -St $St
                $St.AppBefore = $App.Text
                Write-Log "[Pre-Check][$Server] App check ($(Get-AppCheckText $St)): $($App.Text)" $(if ($App.Ok) { 'DEBUG' } else { 'WARN' }) -Code 'precheck.app'
            }
            if ($PowerCycleSet.ContainsKey($Server) -and -not $PowerCycleSkip.ContainsKey($Server)) {
                $St.BitLocker = Get-BitLockerStatus -Server $Server
                if ($St.BitLocker -like 'Off*') {
                    Write-Log "[Pre-Check][$Server] BitLocker: $($St.BitLocker)" 'DEBUG' -Code 'powercycle.bitlocker'
                } else {
                    Write-Log "[PowerCycle][$Server] BitLocker protection is $(if ($St.BitLocker -like 'On*') { 'ON' } else { 'not known' }): $($St.BitLocker). The power-on update of KB 423893 should not ask for the recovery key, but have it at hand before this server is power-cycled." 'WARN' -Code 'powercycle.bitlocker'
                }
            }
            if ($St.Wave -like $SqlWaveTag -and -not $InstallOnly) {
                $PreSql[$Server] = Get-SqlAgSummary -Instance $St.SqlInstance
                $Level = if ($PreSql[$Server].AllHealthy) { 'INFO' } else { 'WARN' }
                Write-Log "[Pre-Check][$Server] SQL $($St.SqlInstance) | Cluster node: $(Get-ClusterNodeStateText -Server $Server) | $($PreSql[$Server].Text)" $Level
                Write-SqlNodeDiagnostics -Server $Server -St $St -Label 'pre-check'
            }
        } catch {
            $PreData[$Server] = $null
            Write-LogError "[Pre-Check][$Server] UNREACHABLE / SMB ERROR: $($_.Exception.Message)" $_ 'WARN' 'precheck.error'
        }
    }
    $Ctx.Server = ''
    Stop-ServerChecks
    if ($PhysicalRebootTimeoutMinutes -gt $RebootTimeoutMinutes -and -not $InstallOnly) {
        $Slow = @($State.Keys | Where-Object { $State[$_].HardwareKind -ne 'VM' } | Sort-Object)
        if ($Slow.Count -gt 0) {
            Write-Log "Reboot wait: up to $RebootTimeoutMinutes min; physical or unknown hardware: up to $PhysicalRebootTimeoutMinutes min ($($Slow.Count): $($Slow -join ', '))." 'INFO' -Code 'precheck.hardware.timeout'
        }
    }

    # Access per server: what this host can reach, and what would stop the
    # script on it. Blockers are ATTENTION in a dry run (the pre-flight check).
    $Blocked = @{}
    foreach ($Server in @($State.Keys)) {
        $Ctx.Server = $Server
        $St    = $State[$Server]
        $Pre   = $PreData[$Server]
        $Parts = @()
        $Bad   = @()
        foreach ($P in $ProbePorts) {
            $Ok = [bool]$PortOpen["$($Server):$($P.Port)"]
            $Parts += "$($P.Name) $(if ($Ok) { 'ok' } else { 'BLOCKED' })"
            if (-not $Ok) { $Blocked[$P.Name] = 1 + [int]$Blocked[$P.Name] }
        }
        if (-not $PortOpen["$($Server):445"]) { $Bad += 'SMB (TCP 445) not reachable - nothing can be done on this server' }
        $Smb = $AddrAnswered["$($Server):445"]
        if ($Smb -and $Smb[0] -gt 0 -and $Smb[0] -lt $Smb[1]) {
            $Parts += "SMB answers on $($Smb[0]) of $($Smb[1]) DNS addresses"
            Write-Log "[Access][$Server] TCP 445 answers on only $($Smb[0]) of $($Smb[1]) DNS addresses of this name. Remote calls that pick a dead address can be slow or fail - check DNS for an old or extra record." 'WARN' -Code 'precheck.access.dns'
        }
        elseif ($null -eq $Pre) { $Bad += 'status not readable (see the pre-check error)' }
        if ($St.Wave -like $SqlWaveTag -and -not $InstallOnly) {
            $SqlT = Get-SqlTcpTarget $St.SqlInstance
            if ($SqlT) {
                $Ok = [bool]$PortOpen["$($SqlT.Host):$($SqlT.Port)"]
                $Parts += "SQL $($SqlT.Port) $(if ($Ok) { 'ok' } else { 'BLOCKED' })"
                if (-not $Ok) { $Bad += "SQL port TCP $($SqlT.Port) not reachable - this SQL_AG node would be skipped"; $Blocked['SQL'] = 1 + [int]$Blocked['SQL'] }
            } else { $Parts += 'SQL named instance (port not probed)' }
        }
        if ($null -ne $Pre) {
            $Parts += "build via $($Pre.BuildSource)"
            if ($null -eq $Pre.NeedsReboot) { $Bad += 'pending reboot not readable (Remote Registry, WinRM and WMI failed)' }
        }
        if ($St.F5Before) {
            $Parts += "F5 folders $($St.F5Detail)"
            if ($St.F5Ignored) { $Parts += "F5 ignored: $($St.F5Ignored)" }
            if ($F5Skip.ContainsKey($Server)) { $Bad += "F5: $($F5Skip[$Server]) - this server would be SKIPPED" }
            if ($St.F5Before -eq 'BOTH') { $Bad += "F5: $F5AliveFile AND $F5DrainedFile in the same folder - fix by hand first" }
            if ($St.F5WinRm) { $Bad += "WinRM not reachable ($($St.F5WinRm)) - the F5 warm-up would fail and the server would stay out of F5" }
        }
        if ($St.BitLocker) { $Parts += "BitLocker $($St.BitLocker)" }
        if ($St.AppBefore) {
            $Parts += "app $($St.AppBefore)"
            if ($St.AppBefore -like 'FAILED*') { $Bad += "app check already fails before the reboot ($($St.AppBefore))" }
        }
        $St.Access = $Parts -join ', '
        foreach ($B in $Bad) { $AccessProblems.Add("$Server`: $B") }
        Write-Log "[Access][$Server] $($St.Access)$(if ($Bad.Count) { ' | ' + ($Bad -join ' | ') })" $(if ($Bad.Count) { 'WARN' } else { 'DEBUG' }) -Code 'precheck.access'
    }
    $Ctx.Server = ''
    $BadServers = @($State.Keys | Where-Object { $AccessProblems -like "$_`: *" }).Count
    Write-Log "Access from this host: $($State.Count - $BadServers) of $($State.Count) server(s) without a blocker$(if ($Blocked.Count) { '; blocked: ' + ((@($Blocked.Keys | Sort-Object) | ForEach-Object { "$_ on $($Blocked[$_])" }) -join ', ') })." $(if ($BadServers) { 'WARN' } else { 'INFO' }) -Code 'precheck.access.summary'

    # Run lock: mark every reachable server as worked on by this run (LIVE),
    # or show which ones another run holds (both modes)
    foreach ($Server in @($State.Keys)) {
        if ($null -eq $PreData[$Server]) { continue }
        $Ctx.Server = $Server
        $LockReason = Lock-Server -Server $Server
        if ($LockReason) { Write-Log "[Pre-Check][$Server] Run lock: $LockReason - this server will be SKIPPED." 'WARN' -Code 'precheck.locked' }
    }
    $Ctx.Server = ''
    if ($LocksHeld.Count -gt 0) { Write-Log "Run markers written on $($LocksHeld.Count) server(s) ($LockRelPath)." 'DEBUG' -Code 'lock.summary' }

    # SQL clusters: every node in a SQL_AG wave, and no node paused/draining
    $ClusterLayoutProblems = if ($InstallOnly) { @() } else { @(Test-SqlClusterLayout) }
    # Not a reason to stop the run: the affected servers are skipped, the rest runs
    foreach ($P in $ClusterLayoutProblems) { Write-Log "[Pre-Check] SQL cluster: $P" 'WARN' -Code 'precheck.cluster.layout' }
    # A SQL_AG node that needs a reboot but whose SQL instance could not be
    # reached: it is tried again when its wave comes; if SQL still fails then,
    # the node is skipped (nothing changed on it) and the run continues.
    $SqlUnreachable = @($State.Keys | Where-Object {
        $State[$_].Wave -like $SqlWaveTag -and $PreSql.ContainsKey($_) -and "$($PreSql[$_].Text)" -like 'SQL ERROR*' -and
        ($ForceRebootAll -or ($null -ne $PreData[$_] -and $PreData[$_].NeedsReboot -eq $true))
    })
    foreach ($S in $SqlUnreachable) { Write-Log "[Pre-Check] $S needs a reboot in SQL_AG wave '$($State[$S].Wave)' but its SQL instance is not reachable: $($PreSql[$S].Text). It will be SKIPPED (not rebooted) if SQL still fails when its wave comes; the other waves run." 'WARN' -Code 'precheck.sql.unreachable' }
    Write-Log "Stage 1 took $([math]::Round($StageSw.Elapsed.TotalSeconds)) s" 'DEBUG' -Code 'stage.end'

    # ==============================================================================
    # STAGE 2: Execute waves (an abort here still lets Stage 3/4 run)
    # ==============================================================================
    $Ctx.Stage = 'STAGE2'
    $StageSw.Restart()
    $WavesToRun = if ($InstallOnly) { @() } else { $SortedWaves }   # -InstallOnly: no waves, no reboots
    if (-not $InstallOnly) { Write-Log "=== STAGE 2: Executing $($SortedWaves.Count) wave(s): $($SortedWaves -join ' -> ') ===" }
    $AbortReason = $null
    try {
        if ($InstallOnly) { Invoke-InstallStage }
        foreach ($WaveName in $WavesToRun) {
            Update-RunLocks
            Invoke-Wave -WaveName $WaveName -Servers $WaveGroups[$WaveName].ToArray()
        }

        # Servers SCCM was installing on: wait (all together) until SCCM is
        # done, then reboot them with their own wave's rules. Still busy after
        # the wait = skipped (Invoke-Wave -Final).
        if ($SccmDeferred.Count -gt 0) {
            $Ctx.Wave = 'SCCM'
            Write-Log "=== SCCM: $($SccmDeferred.Count) server(s) deferred while SCCM was installing - waiting up to $SccmBusyWaitMinutes min: $($SccmDeferred -join ', ') ===" 'INFO' -Code 'sccm.final.start'
            $Busy     = @($SccmDeferred)
            $Deadline = (Get-Date).AddMinutes($SccmBusyWaitMinutes)
            if ($DryRun) {
                Write-Log "[DRY-RUN][SCCM] Would check every $SccmPollSeconds s until SCCM is done on all of them, then reboot them wave by wave." 
            } else {
                while ($true) {
                    $Busy = @($Busy | Where-Object { $Ctx.Server = $_; (Get-SccmUpdateState -Server $_ -Level 'TRACE').State -eq 'Busy' })
                    $Ctx.Server = ''
                    if ($Busy.Count -eq 0 -or (Get-Date) -ge $Deadline) { break }
                    Update-RunLocks
                    Start-Sleep -Seconds $SccmPollSeconds
                }
                Write-Log "[SCCM] Wait done$(if ($Busy.Count) { "; still busy: $($Busy -join ', ') (will be skipped)" } else { ': SCCM finished on all of them' })." $(if ($Busy.Count) { 'WARN' } else { 'INFO' }) -Code 'sccm.final.end'
            }
            foreach ($WaveName in $WavesToRun) {
                $Again = @($SccmDeferred | Where-Object { $State[$_].Wave -eq $WaveName })
                if ($Again.Count -gt 0) { Invoke-Wave -WaveName $WaveName -Servers $Again -Final }
            }
        }
    } catch {
        $AbortReason = $_.Exception.Message
        Write-LogError "RUN ABORTED: $AbortReason" $_ 'ERROR' 'run.abort'
        Write-Log "Remaining servers/waves were NOT processed. Continuing to post-check and report." 'ERROR'
        $Ctx.Wave = ''; $Ctx.Server = ''
    }
    # Every AG this run moved goes back to its original primary (or says why not)
    Invoke-SqlFailBack
    Write-Log "Stage 2 took $([math]::Round($StageSw.Elapsed.TotalSeconds)) s" 'DEBUG' -Code 'stage.end'

    # ==============================================================================
    # STAGE 3: Post-Check & CSV report
    # ==============================================================================
    $Ctx.Stage = 'STAGE3'
    $StageSw.Restart()
    Write-Log "=== STAGE 3: Post-Check verification & CSV report ==="

    # Servers rebooted in this run can stop answering again right after the
    # boot was confirmed: a second restart while updates are configured, or
    # services still starting. Wait (all together) until they answer before
    # the post-check, so a good reboot is not reported as Unreachable.
    $Waiting = New-Object System.Collections.Generic.List[string]
    foreach ($St in $State.Values) { if ($St.RebootIssued) { $Waiting.Add($St.Server) } }
    if ($Waiting.Count -gt 0) {
        $WaitDeadline = (Get-Date).AddMinutes($PostCheckWaitMinutes)
        $Round = 0
        while ($Waiting.Count -gt 0) {
            $Round++
            foreach ($S in @($Waiting)) {
                $Ctx.Server = $S
                try { $null = Get-ServerStatus -ComputerName $S -DiagLevel 'TRACE' -BootOnly; $null = $Waiting.Remove($S) }
                catch { Write-Log "[Post-Check][$S] not answering yet (round $Round): $($_.Exception.Message)" 'TRACE' -Code 'postcheck.wait' }
            }
            $Ctx.Server = ''
            if ($Waiting.Count -eq 0 -or (Get-Date) -ge $WaitDeadline) { break }
            if ($Round -eq 1) { Write-Log "[Post-Check] $($Waiting.Count) rebooted server(s) not answering again yet (second restart or still starting) - waiting up to $PostCheckWaitMinutes min: $($Waiting -join ', ')" 'WARN' -Code 'postcheck.wait.start' }
            Start-Sleep -Seconds $PollIntervalSeconds
        }
        if ($Round -gt 1) {
            Write-Log "[Post-Check] Wait for rebooted servers done after $Round round(s)$(if ($Waiting.Count) { "; still not answering: $($Waiting -join ', ')" } else { ': all answer again' })." $(if ($Waiting.Count) { 'WARN' } else { 'INFO' }) -Code 'postcheck.wait.end'
        }
    }

    $PostData = @{}
    $Steps    = @{}
    foreach ($St in $State.Values) {
        $Steps[$St.Server] = @(
            @{ Name = 'Status'; Command = 'Get-ServerStatus';    Params = @{ ComputerName = $St.Server } }
            @{ Name = 'Sccm';   Command = 'Get-SccmUpdateState'; Params = @{ Server = $St.Server } }
        )
        if ($St.RebootIssued) {
            $Steps[$St.Server] += @{ Name = 'Events'; Command = 'Write-RebootEvents'; Params = @{ Server = $St.Server; Since = $St.IssuedAt.AddMinutes(-10); Max = 40; Label = 'around the reboot' } }
        }
    }
    Start-ServerChecks $Steps
    $Summary = @(foreach ($St in $State.Values) {
        $Server = $St.Server
        $Ctx.Server = $Server
        $Pre    = $PreData[$Server]

        $Post = $null
        $PostError = $null
        try { $Post = Get-ServerCheck $Server 'Status' }
        catch {
            $PostError = $_.Exception.Message
            Write-Log "[Post-Check][$Server] status failed" 'DEBUG' -Code 'postcheck.error' -Data (Get-ErrorDetail $_)
        }
        $PostData[$Server] = $Post

        $F5State = ''
        if ($St.Wave -like $F5WaveTag) {
            if ($null -eq $Post) {
                $F5State = 'Unknown'
            } else {
                $F5State = Get-F5FileState -Server $Server
                if ($F5State -eq 'BOTH') { $F5State = 'InPool' }   # the alive file is there
            }
        }

        $SccmAfter    = if ($null -ne $Post) { (Get-ServerCheck $Server 'Sccm').Text } else { '' }
        $ClusterState = ''
        $SqlAfter     = $null
        $SqlAttention = $false
        if ($St.Wave -like $SqlWaveTag -and $null -ne $Post -and -not $InstallOnly) {
            $ClusterState = Get-ClusterNodeStateText -Server $Server
            $SqlAfter     = Get-SqlAgSummary -Instance $St.SqlInstance
            $SqlAttention = (-not $SqlAfter.AllHealthy) -or ($ClusterModuleOk -and $ClusterState -ne 'Up')
            Write-SqlNodeDiagnostics -Server $Server -St $St -Label 'post-check'
        }

        if ($St.RebootIssued -and $null -ne $Post -and $null -ne $St.Timing['BootTimeAfter'] -and $null -ne $Post.BootTime -and
            $Post.BootTime -gt ([datetime]$St.Timing['BootTimeAfter']).AddMinutes(1)) {
            Write-Log "[Post-Check][$Server] Booted again after the confirmed reboot: $(Format-Time $St.Timing['BootTimeAfter']) -> $(Format-Time $Post.BootTime) (second restart, e.g. while updates were configured)." 'INFO' -Code 'postcheck.reboot.again'
            Add-Timeline $St 'booted.again' "boot $(Format-Time $Post.BootTime)"
        }
        if ($St.RebootIssued -and $null -ne $Post) {
            $null = Get-ServerCheck $Server 'Events'
        }

        $Status = if ($null -eq $Post) { 'Unreachable' }
                  elseif ($St.RebootIssued) {
                      if (Test-RebootCompleted -Status $Post -IssuedAt $St.IssuedAt -PreBootTime $St.PreBootTime) { 'Rebooted' }
                      else { 'NOT REBOOTED' }
                  }
                  else { 'Online (not rebooted)' }

        $Level = if (($Status -in @('Rebooted', 'Online (not rebooted)')) -and ($F5State -ne 'DRAINED') -and -not $SqlAttention) { 'INFO' } else { 'WARN' }
        if ($Post) {
            $Extra = ''
            if ($F5State) { $Extra += " | F5: $F5State" }
            if ($SqlAfter) { $Extra += " | Cluster node: $ClusterState | SQL: $($SqlAfter.Text)" }
            Write-Log "[Post-Check][$Server] $Status | Action: $($St.Action) | Build: $(if ($Pre) { $Pre.BuildVer } else { 'Unknown' }) -> $($Post.BuildVer) | LastBoot: $(if ($Pre) { $Pre.LastBoot } else { 'Unknown' }) -> $($Post.LastBoot) | StillNeedsReboot: $(Format-Flag $Post.NeedsReboot)$Extra" $Level
        } else {
            Write-Log "[Post-Check][$Server] UNREACHABLE: $PostError" 'WARN'
        }

        $T = $St.Timing
        [PSCustomObject]@{
            Wave                   = $St.Wave
            Server                 = $Server
            Alias                  = $St.Alias
            Status                 = $Status
            Action                 = $St.Action
            RebootMethod           = $St.RebootMethod
            PowerOffAt             = if ($T['PowerOffAt']) { Format-Time $T['PowerOffAt'] } else { '' }
            PowerOnAt              = if ($T['PowerOnAt']) { Format-Time $T['PowerOnAt'] } else { '' }
            BootAfterPowerOn       = if ($T['BootAfterPowerOn']) { Format-Time $T['BootAfterPowerOn'] } elseif ($St.RebootMethod -eq 'PowerCycle' -and $T['BootTimeAfter']) { Format-Time $T['BootTimeAfter'] } else { '' }
            RestartIssuedAt        = if ($T['RestartIssuedAt']) { Format-Time $T['RestartIssuedAt'] } else { '' }
            BootAfterRestart       = if ($T['BootAfterRestart']) { Format-Time $T['BootAfterRestart'] } else { '' }
            BitLocker              = $St.BitLocker
            Hardware               = $St.Hardware
            LoggedOn               = $St.LoggedOn
            F5State                = $F5State
            ClusterNodeState       = $ClusterState
            SqlBefore              = if ($PreSql.ContainsKey($Server)) { $PreSql[$Server].Text } else { '' }
            SqlAfter               = if ($SqlAfter) { $SqlAfter.Text } else { '' }
            SqlAttention           = $SqlAttention
            FailBack               = $St.FailBack
            VersionBefore         = if ($Pre) { $Pre.BuildVer } else { 'Unknown' }
            VersionAfter           = if ($Post) { $Post.BuildVer } else { 'Unknown' }
            OsName                 = if ($Post) { $Post.OsName } elseif ($Pre) { $Pre.OsName } else { 'Unknown' }
            BuildCheck             = ''     # filled in below, once all servers are known
            ExpectedBuild          = ''
            BuildAttention         = $false
            LastBootBefore         = if ($Pre) { $Pre.LastBoot } else { 'Unknown' }
            LastBootAfter          = if ($Post) { $Post.LastBoot } else { 'N/A' }
            UptimeBefore           = if ($Pre) { $Pre.Uptime } else { 'Unknown' }
            UptimeAfter            = if ($Post) { $Post.Uptime } else { 'N/A' }
            NeedsRebootBefore      = if ($Pre) { Format-Flag $Pre.NeedsReboot } else { 'Unknown' }
            StillNeedsReboot       = if ($Post) { Format-Flag $Post.NeedsReboot } else { 'Unknown' }
            PendingReasonsAfter    = if ($Post) { $Post.PendingReasons } else { '' }
            RebootIssuedAt         = if ($T['IssuedAt']) { Format-Time $T['IssuedAt'] } else { '' }
            ObservedDownAt         = if ($T['ObservedDownAt']) { Format-Time $T['ObservedDownAt'] } else { '' }
            ObservedUpAt           = if ($T['ObservedUpAt']) { Format-Time $T['ObservedUpAt'] } else { '' }
            VerifiedAt             = if ($T['VerifiedAt']) { Format-Time $T['VerifiedAt'] } else { '' }
            SecondsIssuedToBoot    = Get-SecondsBetween $T['IssuedAt'] $T['BootTimeAfter']
            SecondsIssuedToVerified = Get-SecondsBetween $T['IssuedAt'] $T['VerifiedAt']
            SecondsObservedDown    = Get-SecondsBetween $T['ObservedDownAt'] $T['ObservedUpAt']
            FailoverSeconds        = $T['FailoverSeconds']
            ClusterPauseSeconds    = $T['ClusterPauseSeconds']
            ClusterRejoinSeconds   = $T['ClusterRejoinSeconds']
            AgResyncSeconds        = $T['AgResyncSeconds']
            SccmBefore             = $St.SccmBefore
            SccmAfter              = $SccmAfter
            AppBefore              = $St.AppBefore
            AppAfter               = $St.AppAfter
            AppAttention           = ($St.AppOk -eq $false)
            Access                 = $St.Access
            Error                  = (@($St.Error, $PostError) | Where-Object { $_ }) -join ' | '
        }
    })
    $Ctx.Server = ''

    # --- Build check: does every server run the latest build after the updates? ---
    # Baseline per Windows build number (20348 = Server 2022, ...) and edition
    # class (server / client, see Get-BuildKey): the expected builds file, or
    # else the newest UBR of that build among the servers of this run.
    $FleetMax   = @{}
    $FleetCount = @{}
    foreach ($P in $PostData.Values) {
        if ($null -eq $P -or $null -eq $P.OsBuild) { continue }
        $Key = Get-BuildKey -Build $P.OsBuild -OsName $P.OsName
        $FleetCount[$Key] = 1 + [int]$FleetCount[$Key]
        if (-not $FleetMax.ContainsKey($Key) -or $P.OsUbr -gt $FleetMax[$Key].Ubr) { $FleetMax[$Key] = [PSCustomObject]@{ Build = $P.OsBuild; Ubr = $P.OsUbr } }
    }
    # One baseline table either way: build key -> expected UBR (+ note for the report)
    $Baseline = @{}
    if ($ExpectedBuilds.Count -gt 0) {
        foreach ($Key in $ExpectedBuilds.Keys) { $Baseline[$Key] = [PSCustomObject]@{ Ubr = $ExpectedBuilds[$Key].Ubr; Note = '' } }
    } else {
        foreach ($Key in ($FleetMax.Keys | Sort-Object)) {
            $F = $FleetMax[$Key]
            $Baseline[$Key] = [PSCustomObject]@{ Ubr = $F.Ubr; Note = " (newest of $($FleetCount[$Key]) in this run)" }
            Write-Log "[Build] Newest build in this run for Windows build $Key : 10.0.$($F.Build).$($F.Ubr) ($($FleetCount[$Key]) server(s))" 'INFO' -Code 'build.fleet.max'
        }
    }
    foreach ($Row in $Summary) {
        $Ctx.Server = $Row.Server
        $P        = $PostData[$Row.Server]
        $St       = $State[$Row.Server]
        $Key      = if ($null -ne $P -and $null -ne $P.OsBuild) { Get-BuildKey -Build $P.OsBuild -OsName $P.OsName } else { $null }
        $Base     = if ($Key) { $Baseline[$Key] } else { $null }
        $Expected = if ($Base) { "10.0.$($P.OsBuild).$($Base.Ubr)$($Base.Note)" } else { '' }
        $Check    = if ($null -eq $P)               { 'Unknown (unreachable)' }
                    elseif ($null -eq $P.OsBuild)   { 'Unknown (build not readable)' }
                    elseif ($null -eq $Base)        { "NO BASELINE (build $Key not in the expected builds file)" }
                    elseif ($P.OsUbr -ge $Base.Ubr) { 'OK' }
                    else                            { 'BEHIND' }
        # Not rebooted yet and an UPDATE is waiting for the reboot: the new build only shows after it
        # (a missing baseline or unreadable build is never explained by that).
        # PendingFileRenameOperations alone does not count: antivirus, agents and installers set it
        # too, so it says nothing about a cumulative update being installed.
        $UpdatePending = ($null -ne $P) -and $P.NeedsReboot -eq $true -and (Test-UpdateReboot "$($P.PendingReasons)")
        # ... unless SCCM still lists this month's update as not installed: then the
        # pending reboot is something else, and a reboot alone will not bring the build.
        $ExpRow = if ($Key -and $ExpectedBuilds.ContainsKey($Key)) { $ExpectedBuilds[$Key] } else { $null }
        $Queued = if ($Check -eq 'BEHIND' -and $null -ne $ExpRow) { Get-QueuedKb -Kb $ExpRow.Kb -SccmText $(if ($Row.SccmAfter) { $Row.SccmAfter } else { $St.SccmBefore }) } else { '' }
        $Explained = ($Check -eq 'BEHIND') -and -not $St.RebootIssued -and $UpdatePending -and -not $Queued
        $Row.BuildAttention = ($null -ne $P) -and ($Check -ne 'OK') -and -not $Explained
        if ($Queued) { $Check += " - $Queued in SCCM (not installed yet)" }
        elseif ($Explained) { $Check += ' - reboot pending' }
        elseif ($Check -eq 'BEHIND' -and -not $St.RebootIssued) { $Check += ' - update not installed (no Windows Update reboot flag)' }
        $Row.BuildCheck     = $Check
        $Row.ExpectedBuild  = $Expected

        $Level = if ($Row.BuildAttention) { 'WARN' } else { 'INFO' }
        $Msg   = "[Build][$($Row.Server)] $($Row.VersionAfter) [$($Row.OsName)] -> $Check"
        if ($Expected -and $Check -ne 'OK') { $Msg += " | expected $Expected" }
        Write-Log $Msg $Level -Code 'build.check' -Data ([ordered]@{
            check = $Check; expected = $Expected; before = $Row.VersionBefore; after = $Row.VersionAfter
            source = if ($P) { $P.BuildSource } else { '' }; changed = if ('Unknown' -in @($Row.VersionBefore, $Row.VersionAfter)) { $null } else { $Row.VersionBefore -ne $Row.VersionAfter }
        })
    }
    $Ctx.Server = ''

    # Report with real names stays local; the bundle gets a sanitized copy without the real-name column
    $Summary | Export-Csv -LiteralPath $ReportPath -NoTypeInformation -Encoding UTF8
    $Summary | ForEach-Object {
        $Safe = [ordered]@{}
        foreach ($P in $_.PSObject.Properties) {
            if ($P.Name -eq 'Alias') { continue }
            $Safe[$P.Name] = if ($P.Value -is [string]) { Protect-Text $P.Value } else { $P.Value }
        }
        [PSCustomObject]$Safe
    } | Export-Csv -LiteralPath $BundleReportPath -NoTypeInformation -Encoding UTF8
    Write-Log "Stage 3 took $([math]::Round($StageSw.Elapsed.TotalSeconds)) s" 'DEBUG' -Code 'stage.end'

    # ==============================================================================
    # STAGE 4: Summary
    # ==============================================================================
    $Ctx.Stage = 'STAGE4'
    $Total        = $Summary.Count
    $Rebooted     = @($Summary | Where-Object { $_.Status -eq 'Rebooted' }).Count
    $NotRebooted  = @($Summary | Where-Object { $_.Status -eq 'NOT REBOOTED' }).Count
    $Unreachable  = @($Summary | Where-Object { $_.Status -eq 'Unreachable' }).Count
    $Skipped      = @($Summary | Where-Object { $_.Action -eq 'Skipped (no reboot required)' }).Count
    $SkipUnknown  = @($Summary | Where-Object { $_.Action -eq 'Skipped (reboot state unknown)' })
    $UserSkipped  = @($Summary | Where-Object { $_.Action -eq 'Skipped (user logged on)' })
    $UserUnknown  = @($Summary | Where-Object { $_.Action -eq 'Skipped (logged-on users unknown)' })
    $SqlSkipped   = @($Summary | Where-Object { $_.Action -in $SqlSkipActions })
    $SccmSkipped  = @($Summary | Where-Object { $_.Action -in $SccmSkipActions })
    $LockSkipped  = @($Summary | Where-Object { $_.Action -eq 'Skipped (locked by another run)' })
    $PcSkipped    = @($Summary | Where-Object { $_.Action -like 'Skipped (power cycle:*' })
    $F5Skipped    = @($Summary | Where-Object { $_.Action -like 'Skipped (F5:*' })
    $AppProblems  = @($Summary | Where-Object { $_.AppAttention -eq $true })
    $WaveStopped  = @($Summary | Where-Object { $_.Action -eq 'Skipped (wave stopped)' })
    $PreFlightBad = if ($DryRun) { @($AccessProblems) } else { @() }   # live: their effects are listed anyway
    $Installed    = @($Summary | Where-Object { $_.Action -like 'Installed*' }).Count
    $InstallBad   = @($Summary | Where-Object { $_.Action -match $InstallBadPattern })
    $Errors       = @($Summary | Where-Object { $_.Action -eq 'Error' }).Count
    $NotReached   = @($Summary | Where-Object { $_.Action -eq 'Not reached' }).Count
    $StillPending = @($Summary | Where-Object { $_.StillNeedsReboot -eq 'True' }).Count
    $StillDrained = @($Summary | Where-Object { $_.F5State -eq 'DRAINED' })
    $SqlProblems  = @($Summary | Where-Object { $_.SqlAttention -eq $true })
    $FailBackBad  = @($Summary | Where-Object { $_.FailBack -match $FailBackBadPattern })
    $FailedBack   = @($Summary | ForEach-Object { if ($_.FailBack) { $_.FailBack -split '; ' } } | Where-Object { $_ -notmatch $FailBackBadPattern }).Count
    $BuildOk      = @($Summary | Where-Object { $_.BuildCheck -eq 'OK' }).Count
    $BuildProblems = @($Summary | Where-Object { $_.BuildAttention -eq $true })

    $NeedsAttention = $AbortReason -or $NotRebooted -or $Unreachable -or $Errors -or $SkipUnknown.Count -or $SqlSkipped.Count -or $SqlStopReason -or $StillDrained.Count -or $SqlProblems.Count -or $BuildProblems.Count -or @($ClusterLayoutProblems).Count -or $SccmSkipped.Count -or $LockSkipped.Count -or $InstallBad.Count -or $AppProblems.Count -or $WaveStopped.Count -or $PreFlightBad.Count -or $FailBackBad.Count -or $PcSkipped.Count -or $F5Skipped.Count -or $UserUnknown.Count

    # Per-server timelines (debug log only)
    foreach ($St in $State.Values) {
        if ($St.Timeline.Count -gt 0) {
            Write-Log "[Timeline][$($St.Server)] $($St.Timeline.Count) step(s), action $($St.Action)" 'DEBUG' -Code 'server.timeline' -Data ([ordered]@{ timing = $St.Timing; steps = $St.Timeline })
        }
    }

    Write-Log "=================================================================="
    Write-Log "                 STAGE 4: EXECUTION SUMMARY REPORT                "
    Write-Log "=================================================================="
    Write-Log "  Mode                           : $(if ($DryRun) { 'DRY-RUN (no changes made)' } else { 'LIVE' })$(if ($InstallOnly) { ', INSTALL ONLY (no reboots)' })"
    Write-Log "  Total target servers           : $Total"
    Write-Log "  Rebooted (boot time verified)  : $Rebooted"
    Write-Log "  Reboot issued but NOT verified : $NotRebooted"
    Write-Log "  Unreachable at post-check      : $Unreachable"
    Write-Log "  Skipped (no reboot required)   : $Skipped"
    Write-Log "  Skipped (reboot state unknown) : $($SkipUnknown.Count)"
    if ($UserSkipped.Count -or $UserUnknown.Count) {
        Write-Log "  Skipped (user logged on)       : $($UserSkipped.Count)"
        Write-Log "  Skipped (users not readable)   : $($UserUnknown.Count)"
    }
    Write-Log "  Skipped (SQL problem)          : $($SqlSkipped.Count)"
    Write-Log "  Skipped (SCCM still installing): $($SccmSkipped.Count)"
    Write-Log "  Skipped (another run on it)    : $($LockSkipped.Count)"
    if ($PowerCycleSet.Count -gt 0) {
        Write-Log "  Skipped (power cycle problem)  : $($PcSkipped.Count)"
        Write-Log "  BitLocker not off (power cycle): $(@($Summary | Where-Object { $_.BitLocker -and $_.BitLocker -notlike 'Off*' }).Count)"
    }
    if ($F5Skipped.Count -gt 0) { Write-Log "  Skipped (F5 not drainable)     : $($F5Skipped.Count)" }
    if ($InstallOnly) {
        Write-Log "  Update installed (-InstallOnly): $Installed"
        Write-Log "  Install failed / not finished  : $($InstallBad.Count)"
    }
    Write-Log "  Errors before/at reboot        : $Errors"
    Write-Log "  Not reached (run aborted)      : $NotReached"
    Write-Log "  Still flagged pending reboot   : $StillPending"
    Write-Log "  F5 nodes still DRAINED         : $($StillDrained.Count)"
    Write-Log "  App check FAILED after reboot  : $($AppProblems.Count)"
    if ($script:FailBacks.Count -gt 0) {
        Write-Log "  SQL AGs failed back            : $(if ($DryRun) { "$($script:FailBacks.Count) would be" } else { "$FailedBack of $($script:FailBacks.Count)" })"
    }
    Write-Log "  Skipped (wave stopped)         : $($WaveStopped.Count)"
    if ($DryRun) { Write-Log "  Pre-flight blockers            : $($PreFlightBad.Count)" }
    Write-Log "  SQL nodes needing attention    : $($SqlProblems.Count)"
    Write-Log "  Latest build installed (OK)    : $BuildOk  (baseline: $(if ($ExpectedBuilds.Count -gt 0) { 'expected builds file' } else { 'newest build in this run' }))"
    Write-Log "  Build BEHIND / not verified    : $($BuildProblems.Count)"
    # Attention items: console/log ("!!" lines) and the HTML report
    $Attention = New-Object System.Collections.Generic.List[string]
    foreach ($S in $BuildProblems) {
        $Attention.Add("Build $($S.Server): $($S.VersionAfter) [$($S.OsName)] $($S.BuildCheck)$(if ($S.ExpectedBuild) { ", expected $($S.ExpectedBuild)" })$(if ($S.SccmAfter) { " | $($S.SccmAfter)" })")
    }
    foreach ($S in $PcSkipped) {
        $Attention.Add("Power cycle $($S.Server): $($S.Action -replace '^Skipped \(power cycle: (.*)\)$', '$1') - NOT restarted at all")
    }
    foreach ($S in $F5Skipped) {
        $Attention.Add("F5 $($S.Server): $($S.Action -replace '^Skipped \(F5: (.*)\)$', '$1') - NOT rebooted")
    }
    foreach ($S in $SccmSkipped) {
        $Attention.Add("SCCM $($S.Server): still installing updates, NOT rebooted$(if ($S.Error) { " - $($S.Error)" } elseif ($S.SccmAfter) { " - $($S.SccmAfter)" })")
    }
    foreach ($S in $InstallBad) {
        $Attention.Add("Install $($S.Server): $($S.Action)$(if ($S.Error) { " - $($S.Error)" })")
    }
    foreach ($S in $LockSkipped) {
        $Attention.Add("$($S.Server): NOT rebooted - $($S.Error)")
    }
    foreach ($S in $UserUnknown) {
        $Attention.Add("Workstation $($S.Server): logged-on users not readable, NOT rebooted - $($S.Error)")
    }
    if ($SkipUnknown.Count -gt 0) {
        $Attention.Add("Pending reboot not readable (Remote Registry, WinRM and WMI failed), not rebooted: $(($SkipUnknown | ForEach-Object { $_.Server }) -join ', ')")
    }
    foreach ($S in $SqlSkipped) {
        $Attention.Add("SQL $($S.Server): $($S.Action), NOT rebooted$(if ($S.Error) { " - $($S.Error)" })")
    }
    if ($SqlStopReason) {
        $Attention.Add("SQL_AG maintenance stopped for the rest of the run: $SqlStopReason")
    }
    if ($StillDrained.Count -gt 0) {
        $Attention.Add("Rename $F5DrainedFile back to $F5AliveFile by hand (in the listed folders) on: $(($StillDrained | ForEach-Object { $_.Server }) -join ', ')")
    }
    foreach ($S in @($SqlProblems | Where-Object { $SqlSkipped -notcontains $_ })) {   # skipped ones are listed above
        $Attention.Add("SQL $($S.Server): cluster node $($S.ClusterNodeState) | $($S.SqlAfter)")
    }
    foreach ($S in @($Summary | Where-Object { $_.Status -in @('Unreachable', 'NOT REBOOTED') -or $_.Action -eq 'Error' })) {
        $Attention.Add("$($S.Server): $($S.Status), action $($S.Action)$(if ($S.Error) { " - $($S.Error)" })")
    }
    foreach ($S in $AppProblems) {
        $Attention.Add("App $($S.Server): $($S.AppAfter)$(if ($S.F5State -eq 'DRAINED') { ' - kept OUT of the F5 pool' })")
    }
    if ($WaveStopped.Count -gt 0) {
        $Attention.Add("Not rebooted (their wave stopped after an app check failure): $(($WaveStopped | ForEach-Object { $_.Server }) -join ', ')")
    }
    foreach ($S in $FailBackBad) {
        $Attention.Add("SQL fail back $($S.Server): $($S.FailBack) - the AG runs on the other node; fail it back by hand (ALTER AVAILABILITY GROUP [ag] FAILOVER on this node) once the cluster is healthy")
    }
    foreach ($P in $PreFlightBad) { $Attention.Add("Pre-flight $P") }
    foreach ($P in @($ClusterLayoutProblems)) { if ($P) { $Attention.Add("SQL cluster: $P") } }
    if ($AbortReason) { $Attention.Add("Run aborted: $AbortReason") }
    foreach ($A in $Attention) { Write-Log "  !! $A" 'ERROR' }

    # HTML report: real names locally, sanitized copy in the debug bundle
    $Counts = [ordered]@{
        'Servers'                    = @{ N = $Total }
        'Rebooted (verified)'        = @{ N = $Rebooted }
        'Reboot NOT verified'        = @{ N = $NotRebooted; Warn = $true }
        'Unreachable'                = @{ N = $Unreachable; Warn = $true }
        'Skipped - no reboot needed' = @{ N = $Skipped }
        'Skipped - state unknown'    = @{ N = $SkipUnknown.Count; Warn = $true }
        'Skipped - user logged on'   = @{ N = $UserSkipped.Count }
        'Skipped - users unknown'    = @{ N = $UserUnknown.Count; Warn = $true }
        'Skipped - SQL problem'      = @{ N = $SqlSkipped.Count; Warn = $true }
        'Skipped - SCCM installing'  = @{ N = $SccmSkipped.Count; Warn = $true }
        'Skipped - other run'        = @{ N = $LockSkipped.Count; Warn = $true }
        'Skipped - power cycle'      = @{ N = $PcSkipped.Count; Warn = $true }
        'Skipped - F5 not drainable' = @{ N = $F5Skipped.Count; Warn = $true }
        'Update installed'           = @{ N = $Installed }
        'Install failed'             = @{ N = $InstallBad.Count; Warn = $true }
        'Errors'                     = @{ N = $Errors; Warn = $true }
        'Still pending reboot'       = @{ N = $StillPending }
        'Build OK'                   = @{ N = $BuildOk }
        'Build needs attention'      = @{ N = $BuildProblems.Count; Warn = $true }
        'SQL needs attention'        = @{ N = $SqlProblems.Count; Warn = $true }
        'F5 still drained'           = @{ N = $StillDrained.Count; Warn = $true }
        'App check failed'           = @{ N = $AppProblems.Count; Warn = $true }
        'Skipped - wave stopped'     = @{ N = $WaveStopped.Count; Warn = $true }
        'Pre-flight blockers'        = @{ N = $PreFlightBad.Count; Warn = $true }
    }
    foreach ($Html in @(@{ Path = $HtmlReportPath; Sanitize = $false }, @{ Path = $BundleHtmlPath; Sanitize = $true })) {
        try {
            Write-HtmlReport -Path $Html.Path -Rows $Summary -Counts $Counts -Attention $Attention -NeedsAttention ([bool]$NeedsAttention) -Sanitize:$Html.Sanitize
        } catch {
            Write-LogError "HTML report $($Html.Path) could not be written: $($_.Exception.Message)" $_ 'WARN' 'report.html.error'
        }
    }
    Write-Log "------------------------------------------------------------------"
    Write-Log "  RESULT: $(if ($NeedsAttention) { 'ATTENTION REQUIRED' } else { 'SUCCESS' })" $(if ($NeedsAttention) { 'ERROR' } else { 'INFO' })
    Write-Log "  HTML report (real names): $HtmlReportPath"
    Write-Log "  CSV report (real names) : $ReportPath"
    Write-Log "  Debug log (sanitized)   : $LogPath"
    Write-Log "=================================================================="

    if ($NeedsAttention) { $ExitCode = 3 }
    $RunCompleted = $true
} catch {
    if ($_.Exception -is [System.OperationCanceledException]) {
        $ExitCode = 1
    } else {
        $ExitCode = 2
        Write-LogError "FATAL: unexpected error: $($_.Exception.Message)" $_ 'ERROR' 'run.fatal'
    }
} finally {
    Complete-Run
    Restore-ConsoleQuickEdit
}

# Someone at the console (no -Force, interactive session): open the local HTML
# report (real names) in the default browser. Not for scheduled/unattended runs
# (-Force, -NonInteractive, or no desktop). After Complete-Run, so console only.
$Unattended = $Force -or -not [Environment]::UserInteractive -or @([Environment]::GetCommandLineArgs() -match '^-noni').Count -gt 0
if ($RunCompleted -and -not $Unattended -and (Test-Path -LiteralPath $HtmlReportPath)) {
    try {
        Start-Process -FilePath $HtmlReportPath
        Write-Host "Opening the HTML report in the browser."
    } catch {
        Write-Host "HTML report could not be opened ($($_.Exception.Message)). Open it by hand: $HtmlReportPath" -ForegroundColor Yellow
    }
}
exit $ExitCode
