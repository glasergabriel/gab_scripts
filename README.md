# gab_scripts

My own admin scripts, mostly for Windows. One folder per script, each with its
own README. Windows PowerShell 5.1 unless the script says otherwise.

| Script | What it does |
|--------|--------------|
| [Remove-OldProfiles](Remove-OldProfiles/) | Deletes local user profiles not used for N days (default 90). Report only unless `-Delete`. Runs locally (PDQ Deploy) or on remote computers with `-ComputerName`. |
| [NFS-Delete-Audit](NFS-Delete-Audit/) | Linux / TrueNAS SCALE, Python. Logs who deletes or renames files over NFS (client IP, uid, directory, name), using kernel trace probes on nfsd. Includes a report. |
| [SSRS-ScaleOut-F5](SSRS-ScaleOut-F5/) | Runbook plus two read-only collectors (`Get-SsrsNlbConfig.ps1` for the SSRS nodes and catalog, `Get-F5SsrsConfig.sh` for the BIG-IP). Fixes `rsExecutionNotFound` after idle time on an SSRS 2022 scale-out behind an F5 VIP: shared MachineKey, SessionTimeout, SPNs, F5 TCP idle timeout, persistence and NTLM profile, with tests and rollback. |

Related repository:
[windows-update-reboot](https://github.com/glasergabriel/windows-update-reboot) -
staged Windows Update reboots in waves, with F5 drain and SQL AG failover.

Use at your own risk: run a script in its report or dry run mode first.
