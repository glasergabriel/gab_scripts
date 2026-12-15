# SecureBoot-PK-Report

Collects vSphere and in-guest data about the "Virtual Machine UEFI Secure Boot Platform Key is out of date" alarm (Broadcom KB 423893). It changes no VM settings. Not yet tested against a live vCenter.

## Requirements

- VMware PowerCLI
- vCenter guest operations permission
- A guest administrator account that runs elevated (use `DOMAIN\user` or `.\localadmin`)

## Usage

```powershell
.\Get-SecureBootPKReport.ps1                                   # all VMs
.\Get-SecureBootPKReport.ps1 -VMName <name>                    # one VM
.\Get-SecureBootPKReport.ps1 -SkipGuest                        # vCenter data only
.\Get-SecureBootPKReport.ps1 -VMName <name> -Detailed -Action 'before power cycle'
```

`-Detailed` adds vCenter power-on, vMotion and reconfigure events plus deeper guest data: unknown devices, driver store, setupapi and Tools log lines, VBS services and Code Integrity events.

`-Action` labels the run. Rerun after each step to build a timeline.

## Output

- `SecureBootPK_<date>.csv`: this run. VMs and hosts appear as aliases (VM001, HOST01).
- `SecureBootPK_history.csv`: Secure Boot VMs from every run, appended.
- `SecureBootPK_KEY_INTERNAL.csv`: maps aliases to real names. Never share or commit it. The first run seeds it from the newest older `*_KEY_INTERNAL.csv`, so aliases stay consistent.
