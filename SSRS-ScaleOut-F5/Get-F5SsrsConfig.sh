#!/bin/bash
# Get-F5SsrsConfig.sh - read-only, anonymized snapshot of an SSRS virtual server on F5 BIG-IP.
#
# Run in the BIG-IP bash shell (advanced shell), as a user with at least Auditor rights:
#   bash Get-F5SsrsConfig.sh <virtual-server-name> [--show-names]
# Add --report to send the output to InfraPortal (needs send_portal_report.py).
#
# Uses only tmsh "list" and "show" commands: it changes nothing on the BIG-IP.
#
# The report is anonymized by default. Object names (virtual server, pool, nodes,
# devices, device groups), IP addresses, DNS names, AD paths, user names and Host
# headers become tokens (VS1, POOL1, NODE1, DEVICE1, IP1, HOST1, DN1, ACCOUNT1, ...).
# The same value always gets the same token. Passwords, passphrases, secrets and
# descriptions are replaced with <redacted>.
#
# Output in /var/tmp (readable by you only):
#   f5-ssrs-<timestamp>.txt              the report, safe to share
#   f5-ssrs-<timestamp>-MAP-PRIVATE.txt  token -> real value; keep it, do not share
#
# --show-names skips anonymization (passwords are still redacted). Internal use only.
#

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

set -u
umask 077
VERSION=2.2.1

VS="${1:-}"
SHOW_NAMES=0
[ "${2:-}" = "--show-names" ] && SHOW_NAMES=1

if [ -z "$VS" ] || [ "$VS" = "--show-names" ]; then
    echo "Usage: bash $0 <virtual-server-name> [--show-names]" >&2
    echo "Virtual servers on this system:" >&2
    tmsh -q list ltm virtual one-line 2>/dev/null | awk '{print "  " $3}' >&2
    exit 1
fi
if ! tmsh -q list ltm virtual "$VS" >/dev/null 2>&1; then
    echo "Virtual server '$VS' not found." >&2
    exit 1
fi

STAMP=$(date +%Y%m%d-%H%M%S)
OUT="/var/tmp/f5-ssrs-$STAMP.txt"
MAPOUT="/var/tmp/f5-ssrs-$STAMP-MAP-PRIVATE.txt"
WORK=$(mktemp -d /var/tmp/f5-ssrs-work.XXXXXX)
trap 'rm -rf "$WORK"' EXIT
RAW="$WORK/raw.txt"
NAMES="$WORK/names.tsv"

# Secrets are removed even with --show-names.
redact() {
    sed -E \
        -e 's/((insert-cookie-|cookie-encryption-)?passphrase) ("[^"]*"|[^ {}]+)/\1 <redacted>/g' \
        -e 's/(password|secret|community|auth-password|priv-password) ("[^"]*"|[^ {}]+)/\1 <redacted>/g'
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

base() { echo "${1##*/}"; }

# print_defs <kind> <name>... : every property of each named profile, persistence or monitor
print_defs() {
    local kind="$1" all p name
    shift
    all=$(tmsh -q list ltm "$kind" recursive one-line all-properties 2>/dev/null)
    for p in "$@"; do
        name=$(base "$p")
        echo "--- $kind $p"
        echo "$all" | grep -E "^ltm $kind [a-z0-9-]+ (/[^ ]+/)?${name} \{" | redact
    done
}

# emit_names <KIND> <tmsh path>... : "KIND<tab>base name" of every such object
emit_names() {
    local kind="$1"
    shift
    tmsh -q list "$@" one-line 2>/dev/null | awk -v kind="$kind" '{ name = $3; sub(/.*\//, "", name); print kind "\t" name }'
}

# ---------------------------------------------------------------------------
# Collect
# ---------------------------------------------------------------------------
PROFILES=$(tmsh -q list ltm virtual "$VS" profiles | awk '
    /profiles \{/ {inp=1; depth=1; next}
    inp {
        line=$0
        o=gsub(/\{/, "{", line); c=gsub(/\}/, "}", line)
        if (depth==1 && $1 != "}" && $1 != "context") print $1
        depth += o - c
        if (depth<=0) inp=0
    }')
# tmsh refuses "one-line" after a single property ("persist one-line") and two properties after a
# property group: read the whole virtual server once and take the parts from that line.
VSLINE=$(tmsh -q list ltm virtual "$VS" one-line 2>/dev/null)
PERSIST=$(echo "$VSLINE" | grep -oE 'persist \{ [A-Za-z0-9_./-]+ \{ default yes' | awk '{print $3}')
POOL=$(tmsh -q list ltm virtual "$VS" pool | awk '/ pool /{print $2}')
RULES=$(echo "$VSLINE" | grep -oE 'rules \{[^}]*\}' | sed -E 's/rules \{ *//; s/ *\}$//' | tr ' ' '\n' | grep -v '^$')
# all-properties: a property left at its default is not listed otherwise
ALLPROF=$(tmsh -q list ltm profile recursive one-line all-properties 2>/dev/null)

# ptype <profile> : profile type (http, one-connect, ntlm, tcp, client-ssl, ...)
ptype() {
    echo "$ALLPROF" | awk -v n="$(base "$1")" '{ x = $4; sub(/.*\//, "", x); if (x == n) { print $3; exit } }'
}
# pdef <profile> : its one-line definition
pdef() {
    echo "$ALLPROF" | awk -v n="$(base "$1")" '{ x = $4; sub(/.*\//, "", x); if (x == n) { print; exit } }'
}
# prop <one-line definition> <property> : first value of that property
prop() { echo "$1" | grep -oE "[ {]$2 [^ {}]+" | head -1 | awk '{print $2}'; }

# ---------------------------------------------------------------------------
# Checks for the SSRS errors (rsExecutionNotFound after "Session ... does not
# belong to <user>"): with Windows authentication (NTLM / Negotiate) the
# report server authenticates a TCP connection once (EnableAuthPersistence).
# If the F5 shares one server-side connection between users (OneConnect),
# user B's request can arrive on a connection that SSRS knows as user A.
# ---------------------------------------------------------------------------
CHECKS="$WORK/checks.txt"
: > "$CHECKS"
chk() { printf '[%-6s] %-3s %s\n                 %s\n' "$1" "$2" "$3" "$4" >> "$CHECKS"; }

ONECONNECT=""; NTLM=""; HTTP=""; PTYPES=""
for p in $PROFILES; do
    t=$(ptype "$p")
    PTYPES="$PTYPES $(base "$p")=${t:-?}"
    case "$t" in
        one-connect) ONECONNECT="$p" ;;
        ntlm)        NTLM="$p" ;;
        http)        HTTP="$p" ;;
    esac
done

if [ -z "$ONECONNECT" ]; then
    chk PASS F1 "No OneConnect profile on the virtual server (server connections are not shared between clients)" "profiles:$PTYPES"
else
    od=$(pdef "$ONECONNECT")
    mask=$(prop "$od" source-mask); maxreuse=$(prop "$od" max-reuse); idle=$(prop "$od" idle-timeout-override)
    if [ -n "$NTLM" ]; then
        ocs=$(tmsh -q show ltm profile one-connect "$(base "$ONECONNECT")" field-fmt 2>/dev/null)
        reuses=$(echo "$ocs" | awk '$1 == "reuses" {print $2}'); connects=$(echo "$ocs" | awk '$1 == "connects" {print $2}')
        chk CHECK F1 "OneConnect '$(base "$ONECONNECT")' with NTLM profile '$(base "$NTLM")': server connections are reused ($reuses reuses of $connects connects)" "The NTLM profile keys server connections by NTLM user only. A request authenticated with Kerberos (Negotiate), or one that sends no Authorization header because the connection is already authenticated, is not keyed and can reuse a server connection SSRS knows as another user from the same client address (source-mask ${mask:-?}: every user behind one Citrix/terminal server/proxy address). max-reuse ${maxreuse:-?}, idle-timeout-override ${idle:-?}. If SSRS logs 'Session ... does not belong to <user>': remove OneConnect (and the NTLM profile) from this virtual server."
    elif [ "$mask" = "255.255.255.255" ]; then
        chk FAIL F1 "OneConnect '$(base "$ONECONNECT")' without NTLM profile, source-mask 255.255.255.255" "connections are shared only per client IP, but every user behind one proxy/NAT/Citrix address shares them: SSRS sees the wrong Windows user ('Session ... does not belong to'). Fix: remove OneConnect from this VS, or add an NTLM profile."
    else
        chk FAIL F1 "OneConnect '$(base "$ONECONNECT")' without NTLM profile (server connections shared between users)" "source-mask ${mask:-?}, max-reuse ${maxreuse:-?}, idle-timeout-override ${idle:-?}. With Windows authentication this gives 'Session ... does not belong to <user>' and rsExecutionNotFound. Fix: remove OneConnect from this VS (or add an NTLM profile), or set EnableAuthPersistence=False on SSRS."
    fi
fi

if [ -n "$HTTP" ]; then
    hd=$(pdef "$HTTP")
    chk INFO F2 "HTTP profile '$(base "$HTTP")'" "insert-xforwarded-for $(prop "$hd" insert-xforwarded-for), oneconnect-transformations $(prop "$hd" oneconnect-transformations), redirect-rewrite $(prop "$hd" redirect-rewrite)"
else
    chk CHECK F2 "No HTTP profile (SSL passthrough or plain TCP)" "cookie persistence and OneConnect need an HTTP profile; with none the F5 cannot see the requests."
fi

if [ -n "$PERSIST" ]; then
    pd=""; ptxt=""
    for p in $PERSIST; do
        pd=$(tmsh -q list ltm persistence recursive one-line all-properties 2>/dev/null | awk -v n="$(base "$p")" '{ x = $4; sub(/.*\//, "", x); if (x == n) { print; exit } }')
        ptxt="$ptxt $(base "$p") (type $(echo "$pd" | awk '{print $3}'), timeout $(prop "$pd" timeout), method $(prop "$pd" method), match-across-virtuals $(prop "$pd" match-across-virtuals))"
    done
    chk PASS F3 "Default persistence on the virtual server" "$ptxt"
else
    chk FAIL F3 "No default persistence on the virtual server" "users can move between SSRS nodes between requests (only harmless while one node takes all traffic)."
fi
FB=$(tmsh -q list ltm virtual "$VS" fallback-persistence | awk '/fallback-persistence/{print $2}')
[ -n "$FB" ] && [ "$FB" != "none" ] && chk INFO F3b "Fallback persistence" "$FB"

SNAT=$(echo "$VSLINE" | grep -oE 'source-address-translation \{[^}]*\}' | grep -oE 'type [a-z]+' | awk '{print $2}')
chk INFO F4 "Source address translation: ${SNAT:-none}" "with SNAT, SSRS and SQL see the F5 self/SNAT address instead of the user's PC (expected)."

if [ -n "$RULES" ]; then
    chk CHECK F5 "iRules on the virtual server: $(for r in $RULES; do printf '%s ' "$(base "$r")"; done)" "read them in the iRules section: anything that changes Authorization, Cookie or Connection headers, or picks a pool member, can break SSRS sessions."
else
    chk PASS F5 "No iRules on the virtual server" ""
fi

if [ -n "$POOL" ]; then
    pl=$(tmsh -q list ltm pool "$POOL" one-line all-properties 2>/dev/null)
    chk INFO F6 "Pool load balancing" "load-balancing-mode $(prop "$pl" load-balancing-mode), min-active-members $(prop "$pl" min-active-members) (1 or more = priority groups), slow-ramp-time $(prop "$pl" slow-ramp-time)"
fi

for p in $PROFILES; do
    t=$(ptype "$p")
    if [ "$t" = "tcp" ] || [ "$t" = "fastl4" ]; then
        td=$(pdef "$p")
        chk INFO F7 "TCP profile '$(base "$p")' idle-timeout $(prop "$td" idle-timeout) s" "a short idle timeout closes authenticated connections; NTLM then authenticates again (harmless, slower)."
    fi
done

{
    echo "Get-F5SsrsConfig $VERSION - $(date '+%Y-%m-%d %H:%M:%S')"
    if [ "$SHOW_NAMES" = 1 ]; then
        echo "Read-only. Secrets redacted. NAMES NOT ANONYMIZED - internal use only."
    else
        echo "Read-only. Secrets redacted. Names, addresses and AD paths anonymized."
    fi

    section "CHECKS (SSRS 'Session does not belong to' / rsExecutionNotFound)"
    cat "$CHECKS"
    echo
    echo "PASS = as required. FAIL = fix needed. CHECK = read the detail. INFO = for the record."

    section "System"
    run show sys version
    run show cm sync-status
    run list cm device-group one-line

    section "Virtual server"
    run list ltm virtual "$VS" all-properties

    section "Profiles on the virtual server (all properties)"
    print_defs profile $PROFILES

    section "Persistence"
    run list ltm virtual "$VS" persist fallback-persistence
    print_defs persistence $PERSIST

    section "Pool, members and monitors"
    if [ -n "$POOL" ]; then
        run list ltm pool "$POOL" all-properties
        run show ltm pool "$POOL" members field-fmt
        print_defs monitor $(tmsh -q list ltm pool "$POOL" monitor | awk '/monitor /{for(i=2;i<=NF;i++) if ($i!="and" && $i!="min" && $i !~ /^[0-9]+$/ && $i!="of" && $i!="{" && $i!="}") print $i}')
    else
        echo "No default pool on the virtual server."
    fi

    section "SNAT and iRules"
    echo "# tmsh list ltm virtual $VS one-line (source-address-translation and rules)"
    echo "$VSLINE" | grep -oE 'source-address-translation \{[^}]*\}|rules \{[^}]*\}' | redact
    for r in $RULES; do
        echo "--- iRule $r"
        tmsh -q list ltm rule "$r" 2>&1 | redact
    done

    if [ -n "$ONECONNECT" ]; then
        section "OneConnect statistics"
        run show ltm profile one-connect "$(base "$ONECONNECT")" field-fmt
    fi

    section "Statistics"
    run show ltm virtual "$VS" field-fmt
} > "$RAW" 2>&1

if [ "$SHOW_NAMES" = 1 ]; then
    cp "$RAW" "$OUT"
    echo "Written: $OUT  (NOT anonymized)"
    exit 0
fi

# ---------------------------------------------------------------------------
# Anonymize
# ---------------------------------------------------------------------------
{
    printf 'VS\t%s\n' "$(base "$VS")"
    [ -n "$POOL" ] && printf 'POOL\t%s\n' "$(base "$POOL")"
    emit_names NODE ltm node
    emit_names DEVICE cm device
    emit_names DEVGROUP cm device-group
    emit_names SNATPOOL ltm snatpool
    emit_names VADDR ltm virtual-address
    printf 'BIGIP\t%s\n' "$(hostname)"
} > "$NAMES"

cat > "$WORK/anon.pl" <<'PERL'
use strict;
use warnings;

my ($names_file, $map_file) = @ARGV;
my (%tok, %cnt, @rows);

sub token {
    my ($kind, $val) = @_;
    my $k = lc("$kind|$val");
    if (!exists $tok{$k}) {
        $cnt{$kind}++;
        $tok{$k} = "$kind$cnt{$kind}";
        push @rows, "$tok{$k}\t$kind\t$val";
    }
    return $tok{$k};
}

my $ipv4 = qr/(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)/;
my $ext  = qr/^(?:crt|key|pem|pfx|cer|csr|txt|conf|config|json|xml|log|tcl|sh|pl|app|http|https|tcp|udp)$/i;

# Known object names: replace the exact name; if it looks like a DNS name, also its first label.
my @known;
open(my $nf, '<', $names_file) or die "names: $!";
while (my $l = <$nf>) {
    chomp $l;
    my ($kind, $val) = split /\t/, $l, 2;
    next unless defined $val && length($val) >= 3;
    next if $val =~ /^$ipv4(?:%\d+)?$/;            # IP-named objects: the IP rule covers them
    my $t = token($kind, $val);
    push @known, [$val, $t];
    if ($val =~ /^([A-Za-z0-9-]{3,})\.[A-Za-z]/) { push @known, [$1, $t]; }
}
close $nf;

my %known_short = map { (lc($_->[0]) => $_->[1]) } @known;

# Token for a host name: the known token if its first label is known, else IP or HOST.
sub host_token {
    my ($h) = @_;
    return $h if $h =~ /^(?:\+|\*|localhost|any6?)$/i || $h =~ /^(?:VS|POOL|NODE|DEVICE|DEVGROUP|SNATPOOL|VADDR|BIGIP|HOST|IP)\d+$/;
    return token('IP', $h) if $h =~ /^$ipv4$/;
    my ($short) = split /\./, $h;
    return $known_short{lc $short} // token('HOST', $short);
}

local $/;
my $s = <STDIN>;

# AD distinguished names and UPNs first, before anything inside them is replaced
$s =~ s/\b((?:(?:cn|ou|o|l|c|st)=[^,"\r\n]+?,\s*)*dc=[A-Za-z0-9-]+(?:,\s*dc=[A-Za-z0-9-]+)*)/token('DN', $1)/gie;
$s =~ s/\b([A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+)\b/token('UPN', $1)/ge;

# Known object names, longest first. "/" before a name is allowed: tmsh writes
# objects as /Common/name.
for my $k (sort { length($b->[0]) <=> length($a->[0]) } @known) {
    my ($v, $t) = @$k;
    $s =~ s/(?<![A-Za-z0-9_.-])\Q$v\E(?:\.[A-Za-z0-9_-]+)*(?![A-Za-z0-9_-])/$t/gi;
}

my @out;
for my $line (split /\n/, $s, -1) {
    # user names in monitors and elsewhere
    $line =~ s/(?<![\w-])(username)\s+("[^"]*"|[^\s{}]+)/"$1 " . ($2 eq 'none' ? 'none' : token('ACCOUNT', $2))/gie;
    # free-text descriptions
    $line =~ s/\bdescription\s+("[^"]*"|[^\s{}]+)/description <redacted>/gi;
    # Host headers in monitor send strings
    $line =~ s/(Host:\s*)([A-Za-z0-9._-]+)/$1 . host_token($2)/gie;
    # URL hosts and SPNs
    $line =~ s{(https?://)([^/:\s"\\\]\[]+)}{$1 . host_token($2)}gie;
    $line =~ s{\b(HTTP|HOST|MSSQLSvc|ldap|cifs)/([A-Za-z][A-Za-z0-9_.-]*)}{"$1/" . host_token($2)}gie;

    unless ($line =~ /\b(?:version|build|edition)\b/i) {
        # IPv4 (route domain %N and :port / .port suffixes are kept)
        $line =~ s/(?<![\d.])($ipv4)(?![\d])/
            my $v = $1; ($v eq '0.0.0.0' || $v =~ m{^(?:255\.|127\.)}) ? $v : token('IP', $v)/ge;
        # IPv6 and MAC addresses (three or more colons, or ::)
        $line =~ s/(?<![0-9a-fA-F:])((?:[0-9a-fA-F]{0,4}:){2,7}[0-9a-fA-F]{0,4})(?![0-9a-fA-F:])/
            my $v = $1; my $c = () = $v =~ m{:}g;
            (($c >= 3 || $v =~ m{::}) && $v =~ m{[0-9a-fA-F]} && $v ne '::') ? token('IP', $v) : $v/ge;
    }

    # Any remaining DNS name (3+ labels, or 2 with an alphabetic TLD), keeping a file extension
    $line =~ s/(?<![A-Za-z0-9_.-])([A-Za-z0-9_-]*[A-Za-z][A-Za-z0-9_-]*(?:\.[A-Za-z0-9_-]+)+)(?![A-Za-z0-9_-])/
        my $v = $1; my @l = split m{\.}, $v; my $e = '';
        if (@l > 1 && $l[-1] =~ $ext) { $e = '.' . pop @l; }
        my @rest = @l[1 .. $#l];
        (@l < 2 || $l[0] =~ m{^(?:f5|sys|ltm|tmsh|TMOS)$}i || !grep({ $_ !~ m{^\d+$} } @rest)
            || (@l == 2 && $l[-1] !~ m{^[A-Za-z]{2,24}$})) ? $v : token('HOST', $l[0]) . $e/ge;

    push @out, $line;
}
print join("\n", @out);

open(my $mf, '>', $map_file) or die "map: $!";
print $mf "# Token -> real value. KEEP PRIVATE. Do not share this file.\n";
print $mf "$_\n" for @rows;
close $mf;
PERL

perl "$WORK/anon.pl" "$NAMES" "$MAPOUT" < "$RAW" > "$OUT"
chmod 600 "$OUT" "$MAPOUT"

echo "Report (share this): $OUT"
echo "Map (keep private):  $MAPOUT"
echo "Copy the report off the box, for example: scp <admin>@<bigip>:$OUT ."

# The anonymized report only - never the MAP-PRIVATE file
[ -z "${PORTAL_REPORT_LIST:-}" ] || echo "$OUT" >> "$PORTAL_REPORT_LIST"
