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

`-Detailed` adds vCenter event history plus deeper guest data: unknown devices, driver store, setupapi and Tools log lines, VBS services and Code Integrity events.

- `VCEvents`: the last 20 power, reset, migrate and reconfigure events and tasks from the past 30 days. Reconfigures list which settings changed (names only) and `VbsEnabled=True/False` when VBS was toggled.
- `VCEventTypes`: every event type vCenter logged for the VM in that window, with counts.

### Was the VM really power-cycled?

The Platform Key Firmware device only appears after a full power-on on an upgraded host. A guest restart, a vCenter reset or a vMotion keeps the old firmware. vCenter's VM boot time (`VMBootTime`) also changes when the guest restarts, so it proves nothing. The script reads vCenter's power-on events instead, for every Secure Boot VM:

- `LastPowerOn`, `LastPowerOnHost`: the last real power-on in the past `-EventDays` days (default 30).
- `PoweredOnAfterHostBoot`: True if that power-on came after that host's last boot. Blank if no power-on was found in the window or the host is gone.

When the device is missing and the power-on isn't verified, `NextStep` says to power-cycle. If the window doesn't reach back to the host upgrades, raise `-EventDays`.

When the device is there but has an error (a yellow warning in Device Manager, e.g. code 10), KB 423893 asks for one more normal reboot, not a power cycle. `NextStep` says so; repair VMware Tools only if the error is still there after that reboot.

vCenter times (`HostBootTime`, `VMBootTime`, `LastPowerOn`, `VCEvents`) are UTC with a `Z` suffix. Guest times are guest local time; `GuestUtcOffset` gives the offset in hours.

`-Action` labels the run. Rerun after each step to build a timeline.

## Output

- `SecureBootPK_<date>.csv`: this run. VMs and hosts appear as aliases (VM001, HOST01).
- `SecureBootPK_history.csv`: Secure Boot VMs from every run, appended.
- `SecureBootPK_KEY_INTERNAL.csv`: maps aliases to real names. Never share or commit it. The first run seeds it from the newest older `*_KEY_INTERNAL.csv`, so aliases stay consistent.
