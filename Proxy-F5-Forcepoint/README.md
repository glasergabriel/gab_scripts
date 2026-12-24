# Proxy-F5-Forcepoint

Temporary. Diagnostics for CONNECT resets on the web proxy VIP (F5 BIG-IP LTM in
front of Forcepoint Content Gateway). No configuration is changed. Remove this
folder when the problem is solved.

| Order | Script | Where | Command |
|-------|--------|-------|---------|
| 1 | `f5-diag.sh` | Active BIG-IP, root, bash | `bash f5-diag.sh <client_ip> [seconds] [virtual_server]` |
| 2 | `client-test.ps1` | Test PC, during the F5 capture | `.\client-test.ps1` |
| 3 | `forcepoint-diag.sh` | Each proxy, root | `bash forcepoint-diag.sh [ad_domain]` |

`client-test.ps1` also checks the PAC file: the one set in Internet Options, or
`-PacUrl <address>`. It shows the proxy Windows picks and tests every proxy the
PAC names.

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

## What to do now

Finding: the other pool members were disabled on purpose, to troubleshoot
proxy1 (`.81`). So every new connection goes to proxy1, which does not answer on
port 8080, and the F5 resets the client (`TCP retransmit timeout`). The monitor
`Health.basic` does not test port 8080, so proxy1 still shows as up.

All `tmsh modify` commands change production. Before a config sync, check what
else is pending on the F5.

### 1. Give the users a working proxy

```bash
tmsh modify ltm pool Proxys-Taxes members modify { IP-56.82:webcache { session user-enabled } IP-56.91:webcache { session user-enabled } }
tmsh modify ltm pool Proxys-Taxes members modify { IP-56.81:webcache { state user-down session user-disabled } }
```

Run `client-test.ps1`: the VIP should answer `200` with the Windows logon.

### 2. Troubleshoot proxy1 directly

No VIP is needed for this. To test through the F5 as well, use a separate test
virtual server whose pool holds only `.81`.

```bash
# listening inside the container?
lxc-attach -n wcg -- ss -ltnp | grep 8080
# do the test PC's packets arrive? (run, then connect to .81:8080 from the PC)
tcpdump -nni any 'tcp port 8080 and host <client_ip>'
# what does Content Gateway say?
tail -n 50 /var/lib/lxc/wcg/rootfs/opt/WCG/logs/content_gateway.out
```

| Result | Where to look |
|--------|---------------|
| Nothing listening | Content Gateway itself; its log should say why |
| Listening, no packets arrive | Network path or a firewall on the way |
| Packets arrive, no reply | `iptables` on the host and in the container, then routing back |

`forcepoint-diag.sh` tests from the host, not from inside the container, so do
not rely on its domain controller and parent proxy results.

### 3. Put proxy1 back, when it works

```bash
tmsh modify ltm pool Proxys-Taxes members modify { IP-56.81:webcache { state user-up session user-enabled } }
```

Then make the monitor test port 8080, so a dead proxy is taken out by itself.
