# CustomsBookCLD NFS sync

`CustomsBookCLD_robocopy_NFS.ps1` copies the CustomsBookCLD full-backup dumps to
two TrueNAS NFS targets with robocopy and writes a PRTG XML result file.

It replaces three earlier scripts: two copies of the robocopy script (one per
NFS server) and `Get-PRTGStatus.ps1` (status only).

## What it does

1. For each NFS server (in order): mount the export on `N:`, run robocopy, unmount.
2. Parse the tail of each robocopy log (copied / skipped / failed files, speed).
3. Check the age of the newest file in the source folder.
4. Write `C:\Logs\PRTGResult.xml` for a PRTG "HTTP Data Advanced" sensor to read (the sensor shows as type HTTP).

A failure on one server does not stop the copy to the other.

## Settings (needed once per computer)

Copy `CustomsBookCLD_robocopy_NFS.settings.example.psd1` to `CustomsBookCLD_robocopy_NFS.settings.psd1`
next to the script and fill in the source path, the NFS server addresses and the export path.
The file is not in git, and `Update-FromGitHub.ps1` leaves it alone. Without it the script
reports an error to PRTG and copies nothing.

## Usage

```powershell
# Normal run: copy to both targets and write the XML
.\CustomsBookCLD_robocopy_NFS.ps1

# Report only: skip mount/copy, re-read existing logs and rewrite the XML
.\CustomsBookCLD_robocopy_NFS.ps1 -ReportOnly

# One target only
.\CustomsBookCLD_robocopy_NFS.ps1 -NfsServerIP 192.0.2.11
```

## Parameters

| Parameter | Default |
|---|---|
| `-SourcePath` | from the settings file |
| `-NfsServerIP` | from the settings file |
| `-NfsExportPath` | from the settings file |
| `-NfsDriveLetter` | `N:` |
| `-LogDir` | `C:\Logs` (per-target log: `NfsCopyLog_<ip>.txt`) |
| `-PrtgXmlPath` | `C:\Logs\PRTGResult.xml` |
| `-SourceMaxAgeHours` | `24` |
| `-ReportOnly` | off |

## Robocopy options

`/E /ZB /COPY:DT /FFT /MT:8 /R:3 /W:5`

- `/COPY:DT` copies data and timestamps only (avoids Access Denied on attributes over NFS).
- `/FFT` allows 2-second timestamp tolerance (TrueNAS).
- Robocopy exit codes below 8 count as success.

## PRTG channels

| Channel | Meaning |
|---|---|
| Status Code | Worst status of all targets: 0 OK, 1 warning, 2 critical |
| Status `<ip>` | Per-target status (error above 1) |
| Failed Files | Sum over targets; error above 0 |
| Copied Files / Skipped Files | Sum over targets |
| Transfer Speed | Average MB/min over targets |
| Source Updated (Daily) | 0 if the newest source file is within `-SourceMaxAgeHours`, else 1 |
| Hours Since Source Update | Age of the newest source file; error above `-SourceMaxAgeHours` |
| Last Sync Run | Unix time of the run; error after 90 minutes |

Status rules per target:

- Mount failure or robocopy exit code 8 or higher: 2.
- Any failed file in the log: 2.
- Otherwise, "ERROR" in the last 30 log lines: 1.
- Otherwise: 0.

## Notes

- Needs the Windows NFS client (`mount.exe` / `umount.exe`) and anonymous access to the exports.
- Run it as a scheduled task on the database server. The "Last Sync Run" limit assumes it runs at least every 90 minutes.
- PRTG keeps channels that no longer exist (for example an old "Status" channel
  from the single-target version); delete them in the sensor if they show stale values.
