#!/bin/bash
# Get-F5SsrsConfig.sh - read-only snapshot of an SSRS virtual server on F5 BIG-IP.
#
# Run in the BIG-IP bash shell (advanced shell), as a user with at least Auditor rights:
#   bash Get-F5SsrsConfig.sh <virtual-server-name>
#
# Uses only tmsh "list" and "show" commands: it changes nothing. Passphrases in the
# output are replaced with <redacted>. Writes /var/tmp/f5-ssrs-<vs>-<timestamp>.txt
#
# Version 1.0.0

set -u
VS="${1:-}"
if [ -z "$VS" ]; then
    echo "Usage: bash $0 <virtual-server-name>" >&2
    echo "Virtual servers on this system:" >&2
    tmsh -q list ltm virtual one-line 2>/dev/null | awk '{print "  " $3}' >&2
    exit 1
fi

OUT="/var/tmp/f5-ssrs-${VS//\//_}-$(date +%Y%m%d-%H%M%S).txt"

redact() {
    sed -E 's/((insert-cookie-|cookie-encryption-)?passphrase) [^ {}]+/\1 <redacted>/g'
}

section() {
    echo
    echo "=============================================================================="
    echo "== $1"
    echo "=============================================================================="
}

run() {
    echo "# tmsh $*"
    tmsh -q "$@" 2>&1 | redact
}

{
    echo "Get-F5SsrsConfig 1.0.0 - $(date '+%Y-%m-%d %H:%M:%S') - host $(hostname)"
    echo "Read-only. Passphrases redacted."

    section "System"
    run show sys version
    run show cm sync-status
    run list cm device-group one-line

    section "Virtual server $VS"
    if ! tmsh -q list ltm virtual "$VS" >/dev/null 2>&1; then
        echo "Virtual server '$VS' not found."
        exit 1
    fi
    run list ltm virtual "$VS" all-properties

    # Profile names attached to the virtual server
    PROFILES=$(tmsh -q list ltm virtual "$VS" profiles | awk '
        /profiles \{/ {inp=1; depth=1; next}
        inp {
            line=$0
            o=gsub(/\{/, "{", line); c=gsub(/\}/, "}", line)
            if (depth==1 && $1 != "}" && $1 != "context") print $1
            depth += o - c
            if (depth<=0) inp=0
        }')

    section "Profiles on $VS (all properties)"
    ALLPROFILES=$(tmsh -q list ltm profile recursive one-line all-properties 2>/dev/null)
    for P in $PROFILES; do
        NAME="${P##*/}"
        echo "--- profile $P"
        echo "$ALLPROFILES" | grep -E "^ltm profile [a-z0-9-]+ (/Common/)?${NAME} \{" | redact
    done

    section "Persistence on $VS"
    PERSIST=$(tmsh -q list ltm virtual "$VS" persist one-line | grep -oE 'persist \{.*\}' | grep -oE '[A-Za-z0-9_./-]+ \{ default' | awk '{print $1}')
    run list ltm virtual "$VS" persist fallback-persistence
    ALLPERSIST=$(tmsh -q list ltm persistence recursive one-line all-properties 2>/dev/null)
    for P in $PERSIST; do
        NAME="${P##*/}"
        echo "--- persistence $P"
        echo "$ALLPERSIST" | grep -E "^ltm persistence [a-z0-9-]+ (/Common/)?${NAME} \{" | redact
    done

    section "Pool, members and monitors"
    POOL=$(tmsh -q list ltm virtual "$VS" pool | awk '/pool /{print $2}')
    if [ -n "$POOL" ]; then
        run list ltm pool "$POOL" all-properties
        run show ltm pool "$POOL" members field-fmt
        for M in $(tmsh -q list ltm pool "$POOL" monitor | awk '/monitor /{for(i=2;i<=NF;i++) if ($i!="and" && $i!="min" && $i !~ /^[0-9]+$/ && $i!="of" && $i!="{" && $i!="}") print $i}'); do
            NAME="${M##*/}"
            echo "--- monitor $M"
            tmsh -q list ltm monitor recursive one-line all-properties 2>/dev/null | grep -E "^ltm monitor [a-z0-9-]+ (/Common/)?${NAME} \{" | redact
        done
    else
        echo "No default pool on $VS."
    fi

    section "SNAT and iRules on $VS"
    run list ltm virtual "$VS" source-address-translation rules

    section "Current connections and statistics for $VS"
    run show ltm virtual "$VS" field-fmt
} > "$OUT" 2>&1

echo "Written: $OUT"
echo "Copy it off the box, for example: scp <admin>@<bigip>:$OUT ."
