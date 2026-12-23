#!/bin/sh
# probe-test.sh - find out which kind of trace probe the kernel accepts on nfsd_unlink.
# Run as root when "nfs_delete_audit.py check" fails. Each line tries to register one
# test probe (group "t1"), prints OK or FAIL with the kernel's error_log, and removes
# the probe again at once. No other probe is touched.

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
        exec "$python" "$helper" "$(basename "$0")" sh "$0" "$@"
    fi
    echo "--report: send_portal_report.py or python not found. Nothing is sent." >&2
fi

if [ "$(id -u)" != 0 ]; then echo "run as root"; exit 1; fi
cd /sys/kernel/tracing 2>/dev/null || cd /sys/kernel/debug/tracing || { echo "tracefs not found"; exit 1; }

echo "kernel $(uname -r)"
echo "ftrace_enabled=$(cat /proc/sys/kernel/ftrace_enabled 2>/dev/null) lockdown=$(cat /sys/kernel/security/lockdown 2>/dev/null)"
echo "nfsd_unlink in available_filter_functions: $(grep -cw nfsd_unlink available_filter_functions)"
grep -w nfsd_unlink /proc/kallsyms
echo "tools: $(command -v bpftool pahole | tr '\n' ' ')"
echo

t() {
  n=${1%% *}; n=${n#*:}
  : > error_log
  if echo "$1" >> dynamic_events 2>/dev/null; then
    echo "OK   $1"
    echo "-:$n" >> dynamic_events
  else
    echo "FAIL $1"
    sed 's/^/     /' error_log
  fi
}

# fprobe (ftrace based): module function, then a vmlinux function as control
t 'f:t1/a nfsd_unlink'
t 'f:t1/b vfs_unlink'
t 'f:t1/c nfsd_unlink $arg4:string'
t 'f:t1/d nfsd_unlink fname:string'
t 'f:t1/e nfsd_unlink rqstp->rq_xprt->xpt_remotebuf:string'
# kprobe: no ftrace needed
t 'p:t1/f nfsd_unlink'
t 'p:t1/g nfsd_unlink $arg4:string'
t 'p:t1/h nfsd_unlink fname:string'
t 'p:t1/i nfsd_unlink rqstp->rq_xprt->xpt_remotebuf:string'
t 'p:t1/j nfsd_unlink +0($arg1):x64'
# forms used by nfs_delete_audit.py 1.1.0 (offsets read from BTF by the script)
t 'f:t1/k nfsd_unlink +8($arg2):%pd'
t 'f:t1/l nfsd_rename $arg7:s32'
t 'f:t1/m nfsd_unlink%return $retval:x32'

echo
grep 't1/' dynamic_events || echo "clean: no test probes left"
