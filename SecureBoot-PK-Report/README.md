# SecureBoot-PK-Report

Collects vSphere and in-guest data about the "Virtual Machine UEFI Secure Boot Platform Key is out of date" alarm (Broadcom KB 423893). It changes no VM settings. Not yet tested against a live vCenter.

## Requirements

- VMware PowerCLI
- vCenter guest operations permission
- A guest administrator account that runs elevated

## Usage

```powershell
.\Get-SecureBootPKReport.ps1                  # all VMs
.\Get-SecureBootPKReport.ps1 -VMName <name>   # one VM
.\Get-SecureBootPKReport.ps1 -SkipGuest       # vCenter data only
```

## Output

- `SecureBootPK_<date>.csv`: VMs and hosts appear as aliases (VM001, HOST01).
- `SecureBootPK_<date>_KEY_INTERNAL.csv`: maps aliases to real names. Do not share or commit it.
