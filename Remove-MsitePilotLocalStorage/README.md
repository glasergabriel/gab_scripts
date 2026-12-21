# Remove-MsitePilotLocalStorage

Deletes `<profile>\malam_msitepilot\localstorage` from every user profile on a computer.
Run it from PDQ Deploy as a PowerShell step (Windows PowerShell 5.1, run as Deploy User or Local System).

- No parameters: report only (`WOULD DELETE ...`).
- `-Delete`: really delete. Put `-Delete` in the step Parameters field.
- Locked files (user logged on with the app open) -> `FAILED` and exit code 1, so PDQ marks the computer failed. Re-deploy later.
- Only `localstorage` is removed; `malam_msitepilot` and the profile stay.

Suggested: run once without `-Delete` against a few computers, check the output, then deploy with `-Delete`.
