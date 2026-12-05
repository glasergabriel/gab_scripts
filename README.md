# gab_scripts

My own admin scripts for Windows. One folder per script, each with its own
README. Windows PowerShell 5.1 unless the script says otherwise.

| Script | What it does |
|--------|--------------|
| [Remove-OldProfiles](Remove-OldProfiles/) | Deletes local user profiles not used for N days (default 90). Report only unless `-Delete`. Runs locally (PDQ Deploy) or on remote computers with `-ComputerName`. |

Related repository:
[windows-update-reboot](https://github.com/glasergabriel/windows-update-reboot) -
staged Windows Update reboots in waves, with F5 drain and SQL AG failover.

Use at your own risk: run a script in its report or dry run mode first.
