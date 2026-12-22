# VS2026-Professional-Deploy

`Deploy-VS2026Professional.ps1` installs or updates Visual Studio 2026
Professional quietly from the network layout `\\vs\VS2026AIO`. Run it from PDQ
Deploy (Windows PowerShell 5.1, local admin).

| Computer | What runs |
|----------|-----------|
| No instance at the install path | `setup.exe install`, after replacing the local Visual Studio Installer with the layout's |
| Instance already there | `vs_professional.exe update`, then `modify` (workloads), from the layout |

Parameters: `-CheckOnly` (checks only, changes nothing), `-LayoutPath`,
`-InstallPath`, `-MinFreeGB`.

**Without `-CheckOnly` a run ends** Visual Studio and build processes (unsaved
work is lost). Nothing is stopped or removed if the layout files are missing.

Exit codes: `0`, `3010` (restart needed) or `1641` = success; anything else =
failed. Add `3010` and `1641` to the success codes of the PDQ step.

Logs: `C:\Windows\Temp\VS_PDQ_Direct_Install.log`. On a failure also
`C:\Windows\Temp\VS_Diag_<ComputerName>_<Timestamp>.zip` with this log, the
`vswhere` output and the `dd_*.log` files of the run.
