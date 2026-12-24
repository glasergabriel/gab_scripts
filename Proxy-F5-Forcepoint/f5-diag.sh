#!/bin/bash
# F5 BIG-IP LTM diagnostics. Run as root from bash on the ACTIVE unit. Changes no configuration.
# Usage: ./f5-diag.sh <client_ip> [seconds] [virtual_server]
# Version 1.1.0
# --report: run again through send_portal_report.py, which sends the output to InfraPortal
report=
for a do
    shift
    if [ "$a" = --report ]; then report=1; else set -- "$@" "$a"; fi
done
if [ -n "$report" ] && [ -z "${PORTAL_REPORT_ACTIVE:-}" ]; then
    helper="$(dirname "$0")/../send_portal_report.py"
    [ -f "$helper" ] || helper="$(dirname "$0")/send_portal_report.py"
    python=$(command -v python3 || command -v python)
    if [ -f "$helper" ] && [ -n "$python" ]; then
        exec "$python" "$helper" "$(basename "$0")" bash "$0" "$@"
    fi
    echo "--report: send_portal_report.py or python not found. Nothing is sent." >&2
fi

CLIENT=$1
SECS=${2:-60}
VS=${3:-/Common/Proxys-Taxes}
if ! [[ $CLIENT =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    echo "Usage: $0 <client_ip> [seconds] [virtual_server]"
    echo "The first value is the test PC's IP address, for example 10.1.2.3"
    exit 1
fi

OUT=/var/tmp/f5-diag_$(date +%Y%m%d-%H%M%S)
mkdir -p "$OUT" || exit 1
run() { echo; echo "### $*"; "$@" 2>&1; }

{
    run tmsh show sys version
    run tmsh show cm sync-status
    run tmsh show cm failover-status
    run tmsh list ltm virtual "$VS" all-properties
    run tmsh show ltm virtual "$VS"
    POOL=$(tmsh list ltm virtual "$VS" pool 2>/dev/null | awk '$1=="pool"{print $2}')
    if [ -n "$POOL" ] && [ "$POOL" != "none" ]; then
        run tmsh list ltm pool "$POOL"
        run tmsh show ltm pool "$POOL" members
    fi
    run tmsh show ltm persistence persist-records client-addr "$CLIENT"
    run tmsh list ltm profile one-connect
    run tmsh list sys db tm.rstcause.log
} > "$OUT/config.txt"

# Show pool members and this client's persistence record on screen
sed -n '/^### tmsh show ltm pool .* members/,/^### tmsh list ltm profile/p' "$OUT/config.txt" |
    grep -E '^###|Ltm::Pool Member|Availability|State|Reason|Current Connections|[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+'
echo

echo "Capturing for $SECS seconds. Run client-test.ps1 on $CLIENT NOW."
timeout "$SECS" tcpdump -nni 0.0:nnnp -s0 -w "$OUT/capture.pcap" "host $CLIENT and port 8080"

tcpdump -nnvr "$OUT/capture.pcap" 'tcp[tcpflags] & tcp-rst != 0' > "$OUT/resets.txt" 2>&1
grep -iE "rst|reset|$CLIENT|Proxys-Taxes|monitor status" /var/log/ltm | tail -n 200 > "$OUT/ltm-log.txt"

tar -czf "$OUT.tar.gz" -C "$(dirname "$OUT")" "$(basename "$OUT")"
echo
echo "### First 50 lines of resets.txt"
head -n 50 "$OUT/resets.txt"
echo
echo "Done: $OUT.tar.gz   (start with resets.txt)"

# Text files only: the capture can hold authentication data and is never sent
if [ -n "${PORTAL_REPORT_LIST:-}" ]; then
    for f in config.txt resets.txt ltm-log.txt; do echo "$OUT/$f" >> "$PORTAL_REPORT_LIST"; done
fi
exit 0
