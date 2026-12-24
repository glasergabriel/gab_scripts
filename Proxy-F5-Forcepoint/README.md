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

## Show the results as text

Paste the output of these into a mail or chat.

On the F5, after `f5-diag.sh` ran:

```bash
D=$(ls -td /var/tmp/f5-diag_*/ | head -1); head -50 ${D}resets.txt; grep -A20 -E 'pool .* members|persist-records' ${D}config.txt
```

On the proxy:

```bash
ss -ltnp | grep 8080
ps -ef | grep -E 'content_(cop|manager|gateway)' | grep -v grep
find / -name records.config 2>/dev/null
df -h
```

No output from the first two commands means the proxy service is not running or
not listening on port 8080.

## Take a dead proxy out of the pool (changes production)

Use this when `resets.txt` shows `TCP retransmit timeout` towards one pool
member. **First make sure another member is enabled and works**: if every other
member shows `session user-disabled`, forcing this one offline stops the whole
proxy. Find out why the others were disabled before enabling them.

Get the member's exact name and priority group:

```bash
tmsh list ltm pool Proxys-Taxes members
```

Enable a working member first (for example `IP-56.82:webcache`), and test it:

```bash
tmsh modify ltm pool Proxys-Taxes members modify { <good_member> { session user-enabled } }
```

Then force the dead one offline (for example `IP-56.81:webcache`). New
connections go to the enabled members; active connections are left open.

```bash
tmsh modify ltm pool Proxys-Taxes members modify { <member> { state user-down session user-disabled } }
```

Undo:

```bash
tmsh modify ltm pool Proxys-Taxes members modify { <member> { state user-up session user-enabled } }
```

Then run `client-test.ps1` again. Before a config sync, check what else is
pending on the F5. To see what the pool monitor tests:

```bash
tmsh list ltm monitor recursive | grep -A10 Health.basic
```
