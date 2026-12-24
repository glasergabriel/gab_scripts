#!/bin/bash
# Forcepoint Content Gateway diagnostics. Run as root on each proxy. Read-only.
# Usage: ./forcepoint-diag.sh [ad_domain]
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

DOMAIN=$1
PARENT=192.168.174.80
PARENT_PORT=8080
DCS="10.25.121.12 10.25.250.1 10.25.250.2 10.25.250.3 10.25.250.5"
WCG=/opt/WCG
OUT=/var/tmp/wcg-diag_$(hostname)_$(date +%Y%m%d-%H%M%S).log

port_test() {  # host port
    local start end
    start=$(date +%s%N)
    if timeout 6 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null; then r=OPEN; else r=FAIL; fi
    end=$(date +%s%N)
    echo "$1:$2 $r $(( (end - start) / 1000000 ))ms"
}

{
    echo "Host: $(hostname)  Time: $(date -Is)"

    echo; echo "### Parent proxy"
    port_test $PARENT $PARENT_PORT
    for url in http://www.example.com https://www.google.com; do
        echo "-- $url via parent"
        curl -sS -I --max-time 20 -x "http://$PARENT:$PARENT_PORT" "$url" 2>&1
    done

    echo; echo "### Domain controllers"
    for dc in $DCS; do port_test "$dc" 445; done
    if [ -n "$DOMAIN" ] && command -v dig >/dev/null; then
        echo "-- DNS SRV records for $DOMAIN"
        dig +short SRV "_ldap._tcp.dc._msdcs.$DOMAIN"
    fi

    echo; echo "### Configured DC list"
    grep -H 'proxy.config.winauth' $WCG/config/records.config 2>&1 | grep -viE 'password|passwd|secret'
    grep -Hi 'password server' $WCG/contrib/samba/etc/smb.conf 2>&1

    echo; echo "### Recent log errors"
    grep -rhiE 'marked down|restored|ACCOUNT_LOCKED_OUT|PASSWORD_EXPIRED|ACCOUNT_EXPIRED|NO_SUCH_USER' \
        $WCG/logs /var/log/messages 2>/dev/null | tail -n 300
} 2>&1 | tee "$OUT"

echo "Saved to $OUT"
[ -z "${PORTAL_REPORT_LIST:-}" ] || echo "$OUT" >> "$PORTAL_REPORT_LIST"
exit 0
