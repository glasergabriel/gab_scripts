#!/bin/bash
# Get-F5SsrsConfig.sh - read-only, anonymized snapshot of an SSRS virtual server on F5 BIG-IP.
#
# Run in the BIG-IP bash shell (advanced shell), as a user with at least Auditor rights:
#   bash Get-F5SsrsConfig.sh <virtual-server-name> [--show-names]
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
# Version 2.0.0

set -u
umask 077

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
PERSIST=$(tmsh -q list ltm virtual "$VS" persist one-line | grep -oE 'persist \{.*\}' | grep -oE '[A-Za-z0-9_./-]+ \{ default' | awk '{print $1}')
POOL=$(tmsh -q list ltm virtual "$VS" pool | awk '/ pool /{print $2}')

{
    echo "Get-F5SsrsConfig 2.0.0 - $(date '+%Y-%m-%d %H:%M:%S')"
    if [ "$SHOW_NAMES" = 1 ]; then
        echo "Read-only. Secrets redacted. NAMES NOT ANONYMIZED - internal use only."
    else
        echo "Read-only. Secrets redacted. Names, addresses and AD paths anonymized."
    fi

    section "System"
    run show sys version
    run show cm sync-status
    run list cm device-group one-line

    section "Virtual server"
    run list ltm virtual "$VS" all-properties

    section "Profiles on the virtual server (all properties)"
    ALLPROFILES=$(tmsh -q list ltm profile recursive one-line all-properties 2>/dev/null)
    for P in $PROFILES; do
        NAME=$(base "$P")
        echo "--- profile $P"
        echo "$ALLPROFILES" | grep -E "^ltm profile [a-z0-9-]+ (/[^ ]+/)?${NAME} \{" | redact
    done

    section "Persistence"
    run list ltm virtual "$VS" persist fallback-persistence
    ALLPERSIST=$(tmsh -q list ltm persistence recursive one-line all-properties 2>/dev/null)
    for P in $PERSIST; do
        NAME=$(base "$P")
        echo "--- persistence $P"
        echo "$ALLPERSIST" | grep -E "^ltm persistence [a-z0-9-]+ (/[^ ]+/)?${NAME} \{" | redact
    done

    section "Pool, members and monitors"
    if [ -n "$POOL" ]; then
        run list ltm pool "$POOL" all-properties
        run show ltm pool "$POOL" members field-fmt
        ALLMON=$(tmsh -q list ltm monitor recursive one-line all-properties 2>/dev/null)
        for M in $(tmsh -q list ltm pool "$POOL" monitor | awk '/monitor /{for(i=2;i<=NF;i++) if ($i!="and" && $i!="min" && $i !~ /^[0-9]+$/ && $i!="of" && $i!="{" && $i!="}") print $i}'); do
            NAME=$(base "$M")
            echo "--- monitor $M"
            echo "$ALLMON" | grep -E "^ltm monitor [a-z0-9-]+ (/[^ ]+/)?${NAME} \{" | redact
        done
    else
        echo "No default pool on the virtual server."
    fi

    section "SNAT and iRules"
    run list ltm virtual "$VS" source-address-translation rules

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
    tmsh -q list ltm node one-line 2>/dev/null | awk '{print $3}' | while read -r N; do printf 'NODE\t%s\n' "$(base "$N")"; done
    tmsh -q list cm device one-line 2>/dev/null | awk '{print $3}' | while read -r N; do printf 'DEVICE\t%s\n' "$(base "$N")"; done
    tmsh -q list cm device-group one-line 2>/dev/null | awk '{print $3}' | while read -r N; do printf 'DEVGROUP\t%s\n' "$(base "$N")"; done
    tmsh -q list ltm snatpool one-line 2>/dev/null | awk '{print $3}' | while read -r N; do printf 'SNATPOOL\t%s\n' "$(base "$N")"; done
    tmsh -q list ltm virtual-address one-line 2>/dev/null | awk '{print $3}' | while read -r N; do printf 'VADDR\t%s\n' "$(base "$N")"; done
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
