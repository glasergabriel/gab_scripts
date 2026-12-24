# Proxy-F5-Forcepoint

Temporary. Diagnostics for CONNECT resets on the web proxy VIP (F5 BIG-IP LTM in
front of Forcepoint Content Gateway). No configuration is changed. Remove this
folder when the problem is solved.

| Order | Script | Where | Command |
|-------|--------|-------|---------|
| 1 | `f5-diag.sh` | Active BIG-IP, root, bash | `bash f5-diag.sh <client_ip> [seconds] [virtual_server]` |
| 2 | `client-test.ps1` | Test PC, during the F5 capture | `.\client-test.ps1` |
| 3 | `forcepoint-diag.sh` | Each proxy, root | `bash forcepoint-diag.sh [ad_domain]` |

`--report` (PowerShell: `-Report`) sends the text output to InfraPortal; the
packet capture is never sent. `client-test.ps1 -Debug` mails the masked log.

The output holds internal addresses and user names, and the capture can hold
authentication data: keep it internal and delete it afterwards.
