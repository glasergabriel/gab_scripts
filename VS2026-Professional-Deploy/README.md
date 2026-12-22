# VS2026-Professional-Deploy

`Deploy-VS2026Professional.ps1` installs Visual Studio 2026 Professional quietly
from the network layout `\\vs\VS2026AIO`. Run it from PDQ Deploy (Windows
PowerShell 5.1, local admin).

**There is no report only mode.** A run:

- ends running processes named `setup`, `vs_professional`, `devenv`, `MSBuild`,
  `VBCSCompiler` and `ServiceHub.Host.CLR.x64` (unsaved work is lost);
- deletes the local Visual Studio Installer folder and copies it again from the
  layout. It stops before this if the layout files are missing;
- installs the workloads listed in the script, with `--norestart`.

Exit codes: `0` or `3010` (restart needed) = success; anything else = failed.

Logs: `C:\Windows\Temp\VS_PDQ_Direct_Install.log`. On a failed install also
`C:\Windows\Temp\VS_Diag_<ComputerName>_<Timestamp>.zip` with this log and the
`dd_*.log` files of the run.
