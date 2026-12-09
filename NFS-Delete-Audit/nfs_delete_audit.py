#!/usr/bin/env python3
"""
nfs_delete_audit.py - log WHO deletes or renames files through the Linux NFS server.

Hooks the kernel NFS server (nfsd) with fprobe trace events on nfsd_unlink and
nfsd_rename. Every REMOVE / RMDIR / RENAME that reaches the server is logged with
the client address, the RPC uid/gid, the directory and the file name, and whether
the server answered OK. Works for NFSv3 and NFSv4.x, needs no packet capture, and
costs next to nothing when nobody deletes.

Needs: root, a kernel with fprobe events and BTF (CONFIG_FPROBE_EVENTS,
CONFIG_DEBUG_INFO_BTF, module BTF in /sys/kernel/btf/nfsd), Python 3.9+.
Written for TrueNAS SCALE 25.x (kernel 6.12). Run "check" first.

Commands:
  check                 test the kernel support, register the probes once, remove them
  start  --log-dir DIR  start the logger in the background
  run    --log-dir DIR  run the logger in the foreground (Ctrl+C to stop)
  stop   --log-dir DIR  stop the background logger and remove the probes
  status --log-dir DIR  is it running, and how much it logged today
  cleanup               remove probes and the trace instance left by a crash
  report FILE...        summarize log files (no root needed, runs anywhere)

Log: one JSON object per line, one file per UTC day:
  DIR/nfs-delete-audit-YYYY-MM-DD.jsonl
"""

import argparse
import collections
import datetime as dt
import glob
import json
import os
import re
import signal
import subprocess
import sys
import time

VERSION = "1.0.0"
GROUP = "nfsaudit"          # trace event group and trace instance name
LOG_PREFIX = "nfs-delete-audit-"
PID_NAME = "nfs-delete-audit.pid"
BUFFER_KB = 8192            # per-CPU ring buffer of our trace instance

TRACEFS_CANDIDATES = ("/sys/kernel/tracing", "/sys/kernel/debug/tracing")

# Probe definitions. "required" args must work; "optional" ones are dropped one by
# one if the kernel refuses them, so a missing BTF detail costs a column, not the audit.
PROBES = [
    {
        "event": "unlink",
        "func": "nfsd_unlink",
        "required": [
            "client=rqstp->rq_xprt->xpt_remotebuf:string",
            "name=fname:string",
            "flen=flen:s32",
        ],
        "optional": [
            "uid=rqstp->rq_cred.cr_uid.val:u32",
            "gid=rqstp->rq_cred.cr_gid.val:u32",
            "type=type:x32",
            "dir=fhp->fh_dentry:%pd",
            "pdir=fhp->fh_dentry->d_parent:%pd",
        ],
    },
    {
        "event": "rename",
        "func": "nfsd_rename",
        "required": [
            "client=rqstp->rq_xprt->xpt_remotebuf:string",
            "name=fname:string",
            "flen=flen:s32",
            "to=tname:string",
            "tlen=tlen:s32",
        ],
        "optional": [
            "uid=rqstp->rq_cred.cr_uid.val:u32",
            "gid=rqstp->rq_cred.cr_gid.val:u32",
            "dir=ffhp->fh_dentry:%pd",
            "pdir=ffhp->fh_dentry->d_parent:%pd",
            "todir=tfhp->fh_dentry:%pd",
        ],
    },
]
RET_SUFFIX = "_ret"


# --------------------------------------------------------------------------- helpers

def log(msg):
    print(f"[{dt.datetime.now(dt.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')}] {msg}",
          file=sys.stderr, flush=True)


def die(msg, code=1):
    log("ERROR: " + msg)
    sys.exit(code)


def utc_iso(ts):
    return dt.datetime.fromtimestamp(ts, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def find_tracefs():
    for path in TRACEFS_CANDIDATES:
        if os.path.exists(os.path.join(path, "trace")):
            return path
    # Not mounted: try to mount it where modern kernels expect it.
    try:
        subprocess.run(["mount", "-t", "tracefs", "nodev", TRACEFS_CANDIDATES[0]],
                       check=True, capture_output=True)
    except (OSError, subprocess.CalledProcessError):
        return None
    return TRACEFS_CANDIDATES[0] if os.path.exists(
        os.path.join(TRACEFS_CANDIDATES[0], "trace")) else None


def write_file(path, text, append=False):
    with open(path, "a" if append else "w") as f:
        f.write(text)


def read_file(path, default=""):
    try:
        with open(path) as f:
            return f.read()
    except OSError:
        return default


class Tracer:
    """Registers / removes the fprobe events and the private trace instance."""

    def __init__(self, tracefs):
        self.tracefs = tracefs
        self.dynamic_events = os.path.join(tracefs, "dynamic_events")
        self.instance = os.path.join(tracefs, "instances", GROUP)
        self.registered = []        # event names we created
        self.dropped = {}           # event -> optional args the kernel refused

    def _kernel_error(self):
        text = read_file(os.path.join(self.tracefs, "error_log")).strip()
        return text.splitlines()[-3:] if text else []

    def _clear_error_log(self):
        try:
            write_file(os.path.join(self.tracefs, "error_log"), "")
        except OSError:
            pass

    def _try_define(self, definition):
        self._clear_error_log()
        try:
            write_file(self.dynamic_events, definition + "\n", append=True)
            return None
        except OSError as e:
            detail = " | ".join(self._kernel_error())
            return f"{e.strerror or e}" + (f" (kernel: {detail})" if detail else "")

    def define_probe(self, probe):
        """Define entry + return probe. Drops optional args the kernel refuses."""
        event, func = probe["event"], probe["func"]
        optional = list(probe["optional"])
        dropped = []
        while True:
            args = probe["required"] + optional
            definition = f"f:{GROUP}/{event} {func} " + " ".join(args)
            err = self._try_define(definition)
            if err is None:
                break
            if not optional:
                raise RuntimeError(f"probe {event} on {func} refused: {err}\n"
                                   f"  definition: {definition}")
            # Find which optional arg is the problem: test each one alone.
            bad = None
            for arg in optional:
                test = f"f:{GROUP}/{event}_t {func} " + " ".join(probe["required"] + [arg])
                if self._try_define(test) is None:
                    self._remove_event(f"{event}_t")
                else:
                    bad = arg
                    break
            if bad is None:
                # Each works alone but not together; drop the last one and retry.
                bad = optional[-1]
            optional.remove(bad)
            dropped.append(bad)
        self.registered.append(event)
        if dropped:
            self.dropped[event] = dropped

        err = self._try_define(f"f:{GROUP}/{event}{RET_SUFFIX} {func}%return status=$retval:x32")
        if err is not None:
            raise RuntimeError(f"return probe on {func} refused: {err}")
        self.registered.append(event + RET_SUFFIX)

    def _remove_event(self, event):
        try:
            write_file(self.dynamic_events, f"-:{GROUP}/{event}\n", append=True)
        except OSError:
            pass

    def setup(self):
        self.cleanup()
        for probe in PROBES:
            self.define_probe(probe)
        os.makedirs(self.instance, exist_ok=True)
        try:
            write_file(os.path.join(self.instance, "buffer_size_kb"), str(BUFFER_KB))
        except OSError as e:
            log(f"WARNING: could not set buffer size: {e}")
        try:
            write_file(os.path.join(self.instance, "trace_clock"), "mono")
            clock_ok = True
        except OSError:
            clock_ok = False
        write_file(os.path.join(self.instance, "events", GROUP, "enable"), "1")
        write_file(os.path.join(self.instance, "tracing_on"), "1")
        return clock_ok

    def cleanup(self):
        """Remove our instance and events. Safe to call when nothing exists."""
        if os.path.isdir(self.instance):
            try:
                write_file(os.path.join(self.instance, "events", GROUP, "enable"), "0")
            except OSError:
                pass
            try:
                os.rmdir(self.instance)
            except OSError as e:
                log(f"WARNING: could not remove trace instance {self.instance}: {e}")
        existing = read_file(self.dynamic_events)
        for line in existing.splitlines():
            m = re.match(rf"^\S+:{GROUP}/(\S+)\s", line)
            if m:
                self._remove_event(m.group(1))
        self.registered = []

    def pipe_path(self):
        return os.path.join(self.instance, "trace_pipe")


# --------------------------------------------------------------------------- parsing

LINE_RE = re.compile(
    r"^\s*(?P<task>.*?)-(?P<pid>\d+)\s+"
    r"(?:\(\s*[-\d]+\)\s+)?"            # optional tgid column
    r"\[(?P<cpu>\d+)\]\s+"
    r"(?:\S+\s+)?"                       # optional irq/preempt flags
    r"(?P<ts>\d+\.\d+):\s+"
    r"(?P<event>\w+):\s+"
    r"\((?P<loc>[^)]*)\)"
    r"(?P<args>.*)$")
LOST_RE = re.compile(r"CPU:\s*(?P<cpu>\d+)\s+\[LOST\s+(?P<n>\d+)\s+EVENTS\]")
ARG_RE = re.compile(r'(\w+)=("[^"]*"|\S+)')
FILE_TYPES = {0: "any", 0x4000: "dir", 0x8000: "file"}   # nfsd_unlink "type" (S_IFMT)

INT_FIELDS = {"flen", "tlen", "uid", "gid"}
HEX_FIELDS = {"type", "status"}


def parse_args(text):
    out = {}
    for key, val in ARG_RE.findall(text):
        if val == "(fault)":
            out[key] = None
            continue
        if len(val) >= 2 and val[0] == '"' and val[-1] == '"':
            val = val[1:-1]
        if key in INT_FIELDS:
            try:
                val = int(val, 0)
            except ValueError:
                pass
        elif key in HEX_FIELDS:
            try:
                val = int(val, 16)
            except ValueError:
                pass
        out[key] = val
    return out


def parse_line(line):
    """Return ("lost", dict) / ("event", dict) / (None, None) for one trace_pipe line."""
    m = LOST_RE.search(line)
    if m:
        return "lost", {"cpu": int(m.group("cpu")), "count": int(m.group("n"))}
    m = LINE_RE.match(line)
    if not m:
        return None, None
    rec = {
        "pid": int(m.group("pid")),
        "ts": float(m.group("ts")),
        "event": m.group("event"),
    }
    rec.update(parse_args(m.group("args")))
    return "event", rec


def cut_name(name, length):
    """nfsd names are not NUL terminated: keep only the first `length` bytes."""
    if name is None or not isinstance(length, int) or length < 0:
        return name
    raw = name.encode("utf-8", "surrogateescape")
    if len(raw) <= length:
        return name
    return raw[:length].decode("utf-8", "replace")


def split_client(client):
    """'10.1.2.3:711' -> ('10.1.2.3', 711); '[fe80::1]:711' -> ('fe80::1', 711)."""
    if not client:
        return client, None
    m = re.match(r"^\[(?P<ip>[^\]]+)\]:(?P<port>\d+)$", client) or \
        re.match(r"^(?P<ip>[\d.]+):(?P<port>\d+)$", client)
    if m:
        return m.group("ip"), int(m.group("port"))
    return client, None


def nfs_status(be32):
    """$retval is the big-endian NFS status; return the host-order number."""
    if not isinstance(be32, int):
        return None
    return int.from_bytes((be32 & 0xFFFFFFFF).to_bytes(4, "little"), "big")


class Pairer:
    """Joins an entry event with its return event (same nfsd thread = same pid)."""

    def __init__(self, emit):
        self.emit = emit
        self.pending = {}

    def _finish(self, entry, status, ret_ts=None):
        op = entry["event"]
        ip, port = split_client(entry.get("client"))
        rec = {
            "time": entry["wall"],
            "op": op,
            "client": ip,
            "port": port,
            "uid": entry.get("uid"),
            "gid": entry.get("gid"),
            "pdir": entry.get("pdir"),
            "dir": entry.get("dir"),
            "name": cut_name(entry.get("name"), entry.get("flen")),
        }
        if op == "unlink" and isinstance(entry.get("type"), int):
            rec["type"] = FILE_TYPES.get(entry["type"], hex(entry["type"]))
        if op == "rename":
            rec["todir"] = entry.get("todir")
            rec["to"] = cut_name(entry.get("to"), entry.get("tlen"))
        code = nfs_status(status)
        rec["status"] = code
        rec["ok"] = None if code is None else code == 0
        self.emit({k: v for k, v in rec.items() if v is not None or k in ("ok", "status")})

    def feed(self, rec):
        event, pid = rec["event"], rec["pid"]
        if event.endswith(RET_SUFFIX):
            entry = self.pending.pop(pid, None)
            if entry is not None and entry["event"] + RET_SUFFIX == event:
                self._finish(entry, rec.get("status"))
            return
        old = self.pending.pop(pid, None)
        if old is not None:             # return event was lost
            self._finish(old, None)
        self.pending[pid] = rec

    def flush(self):
        for entry in list(self.pending.values()):
            self._finish(entry, None)
        self.pending.clear()


class DailyLog:
    def __init__(self, log_dir):
        self.log_dir = log_dir
        self.day = None
        self.fh = None

    def write(self, rec):
        day = rec.get("time", "")[:10] or dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%d")
        if day != self.day:
            if self.fh:
                self.fh.close()
            self.day = day
            self.fh = open(os.path.join(self.log_dir, f"{LOG_PREFIX}{day}.jsonl"), "a",
                           encoding="utf-8", errors="surrogateescape")
        self.fh.write(json.dumps(rec, ensure_ascii=False) + "\n")
        self.fh.flush()

    def close(self):
        if self.fh:
            self.fh.close()
            self.fh = None


def process_stream(stream, sink, clock_mono=True):
    """Read trace_pipe lines from `stream`, write paired records through `sink`."""
    pairer = Pairer(sink)
    for raw in stream:
        line = raw.decode("utf-8", "surrogateescape") if isinstance(raw, bytes) else raw
        kind, rec = parse_line(line.rstrip("\n"))
        if kind == "lost":
            sink({"time": utc_iso(time.time()), "op": "LOST_EVENTS", **rec})
            continue
        if kind != "event":
            continue
        if clock_mono:
            rec["wall"] = utc_iso(rec["ts"] + (time.time() - time.monotonic()))
        else:
            rec["wall"] = utc_iso(time.time())
        pairer.feed(rec)
    pairer.flush()


# --------------------------------------------------------------------------- commands

def need_root():
    if os.geteuid() != 0:
        die("run as root")


def cmd_check(args):
    need_root()
    ok = True

    def item(good, text):
        nonlocal ok
        ok = ok and good
        print(f"  [{' OK ' if good else 'FAIL'}] {text}")

    print(f"nfs_delete_audit {VERSION} - kernel {os.uname().release}")
    tracefs = find_tracefs()
    item(tracefs is not None, f"tracefs mounted ({tracefs or 'not found'})")
    if tracefs:
        item(os.path.exists(os.path.join(tracefs, "dynamic_events")), "dynamic_events exists")
    item(os.path.isdir("/sys/module/nfsd"), "nfsd module loaded")
    syms = read_file("/proc/kallsyms")
    for func in ("nfsd_unlink", "nfsd_rename"):
        item(re.search(rf"\s{func}(\s|$)", syms) is not None, f"{func} in /proc/kallsyms")
    item(os.path.exists("/sys/kernel/btf/vmlinux"), "/sys/kernel/btf/vmlinux (kernel BTF)")
    item(os.path.exists("/sys/kernel/btf/nfsd"), "/sys/kernel/btf/nfsd (nfsd module BTF)")
    # Kernel options are only a hint: the registration test below is what counts.
    config = read_file(f"/boot/config-{os.uname().release}")
    if config:
        for opt in ("CONFIG_FPROBE_EVENTS", "CONFIG_PROBE_EVENTS_BTF_ARGS"):
            found = re.search(rf"^{opt}=y", config, re.M) is not None
            print(f"  [{' OK ' if found else 'WARN'}] {opt}=y")
    else:
        print("  [ -- ] /boot/config not found, kernel options not checked")

    if not ok or not tracefs:
        print("\nSome checks failed; trying to register the probes anyway to see the kernel's answer.")
    tracer = Tracer(tracefs) if tracefs else None
    if tracer:
        try:
            tracer.cleanup()
            for probe in PROBES:
                tracer.define_probe(probe)
            item(True, "probes registered: " + ", ".join(tracer.registered))
            for event, dropped in tracer.dropped.items():
                print(f"  [WARN] {event}: kernel refused these columns, logging without them:")
                for d in dropped:
                    print(f"           {d}")
            for event in tracer.registered:
                fmt = read_file(os.path.join(tracefs, "events", GROUP, event, "format"))
                m = re.search(r"^print fmt: (.*)$", fmt, re.M)
                if m and args.verbose:
                    print(f"         {event}: {m.group(1)}")
        except RuntimeError as e:
            item(False, f"probe registration: {e}")
        finally:
            tracer.cleanup()
    print("\nRESULT: " + ("ready - run 'start'" if ok else "NOT ready - see FAIL lines above"))
    return 0 if ok else 2


def pid_file(log_dir):
    return os.path.join(log_dir, PID_NAME)


def running_pid(log_dir):
    text = read_file(pid_file(log_dir)).strip()
    if not text.isdigit():
        return None
    pid = int(text)
    try:
        os.kill(pid, 0)
    except OSError:
        return None
    cmdline = read_file(f"/proc/{pid}/cmdline")
    return pid if "nfs_delete_audit" in cmdline else None


def cmd_run(args):
    need_root()
    os.makedirs(args.log_dir, exist_ok=True)
    pid = running_pid(args.log_dir)
    if pid and pid != os.getpid():
        die(f"already running as pid {pid}")
    tracefs = find_tracefs()
    if not tracefs:
        die("tracefs not available")
    write_file(pid_file(args.log_dir), str(os.getpid()))

    def on_signal(signum, _frame):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGHUP, on_signal)

    tracer = Tracer(tracefs)
    out = DailyLog(args.log_dir)
    try:
        clock_mono = tracer.setup()
        for event, dropped in tracer.dropped.items():
            log(f"WARNING: {event} logs without: {', '.join(d.split('=')[0] for d in dropped)}")
        log(f"logging to {args.log_dir} (events: {', '.join(tracer.registered)}, "
            f"clock: {'mono' if clock_mono else 'read time'})")
        out.write({"time": utc_iso(time.time()), "op": "AUDIT_START", "version": VERSION,
                   "kernel": os.uname().release, "dropped": tracer.dropped})
        with open(tracer.pipe_path(), "rb") as pipe:
            process_stream(pipe, out.write, clock_mono)
    except KeyboardInterrupt:
        pass
    except RuntimeError as e:
        log(f"ERROR: {e}")
        return 1
    finally:
        tracer.cleanup()
        try:
            out.write({"time": utc_iso(time.time()), "op": "AUDIT_STOP"})
        except OSError:
            pass
        out.close()
        try:
            os.remove(pid_file(args.log_dir))
        except OSError:
            pass
        log("stopped, probes removed")
    return 0


def cmd_start(args):
    need_root()
    os.makedirs(args.log_dir, exist_ok=True)
    pid = running_pid(args.log_dir)
    if pid:
        print(f"already running as pid {pid}")
        return 0
    stderr_log = open(os.path.join(args.log_dir, "nfs-delete-audit.service.log"), "a")
    proc = subprocess.Popen(
        [sys.executable, os.path.abspath(__file__), "run", "--log-dir", args.log_dir],
        stdin=subprocess.DEVNULL, stdout=stderr_log, stderr=stderr_log,
        start_new_session=True, close_fds=True)
    for _ in range(30):                   # up to 15 s for probes to register
        time.sleep(0.5)
        if proc.poll() is not None:
            print("logger exited at once; see "
                  + os.path.join(args.log_dir, "nfs-delete-audit.service.log"))
            return 1
        if running_pid(args.log_dir) == proc.pid and os.path.isdir(
                os.path.join(find_tracefs() or "", "instances", GROUP)):
            print(f"started, pid {proc.pid}, logging to {args.log_dir}")
            return 0
    print(f"started pid {proc.pid} but it is not ready yet; run 'status'")
    return 0


def cmd_stop(args):
    need_root()
    pid = running_pid(args.log_dir)
    if not pid:
        print("not running")
        return 0
    os.kill(pid, signal.SIGTERM)
    for _ in range(40):
        time.sleep(0.25)
        if running_pid(args.log_dir) is None:
            print(f"stopped pid {pid}")
            return 0
    print(f"pid {pid} did not stop; run 'cleanup' after killing it")
    return 1


def cmd_status(args):
    pid = running_pid(args.log_dir)
    print(f"logger: {'running, pid ' + str(pid) if pid else 'NOT running'}")
    tracefs = find_tracefs() if os.geteuid() == 0 else None
    if tracefs:
        enable = read_file(os.path.join(tracefs, "instances", GROUP, "events", GROUP, "enable")).strip()
        print(f"probes: {'enabled' if enable == '1' else 'not enabled'}")
    day = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%d")
    path = os.path.join(args.log_dir, f"{LOG_PREFIX}{day}.jsonl")
    counts = collections.Counter()
    if os.path.exists(path):
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                try:
                    counts[json.loads(line).get("op")] += 1
                except ValueError:
                    counts["bad line"] += 1
    print(f"today's log ({path}): " + (", ".join(f"{k}={v}" for k, v in sorted(counts.items()))
                                        if counts else "empty or missing"))
    return 0 if pid else 3


def cmd_cleanup(args):
    need_root()
    tracefs = find_tracefs()
    if not tracefs:
        die("tracefs not available")
    Tracer(tracefs).cleanup()
    print("probes and trace instance removed")
    return 0


def load_records(patterns):
    files = []
    for p in patterns:
        matched = sorted(glob.glob(p))
        files.extend(matched if matched else [p])
    for path in files:
        with open(path, encoding="utf-8", errors="replace") as f:
            for n, line in enumerate(f, 1):
                line = line.strip()
                if not line:
                    continue
                try:
                    yield json.loads(line)
                except ValueError:
                    log(f"WARNING: {path}:{n} is not JSON, skipped")


def cmd_report(args):
    since = args.since.replace(" ", "T") if args.since else None
    until = args.until.replace(" ", "T") if args.until else None
    rows = []
    lost = 0
    markers = []
    for r in load_records(args.files):
        t = r.get("time", "")
        if since and t < since:
            continue
        if until and t >= until:
            continue
        op = r.get("op")
        if op == "LOST_EVENTS":
            lost += r.get("count", 0)
            continue
        if op in ("AUDIT_START", "AUDIT_STOP"):
            markers.append(r)
            continue
        if args.client and r.get("client") != args.client:
            continue
        if args.dir and args.dir not in (f"{r.get('pdir', '')}/{r.get('dir', '')}"):
            continue
        rows.append(r)

    if args.csv:
        import csv
        cols = ["time", "op", "ok", "status", "client", "port", "uid", "gid",
                "pdir", "dir", "name", "todir", "to", "type"]
        w = csv.DictWriter(sys.stdout, fieldnames=cols, extrasaction="ignore")
        w.writeheader()
        for r in rows:
            w.writerow(r)
        return 0

    def table(title, counter, limit=20):
        print(f"\n{title}")
        if not counter:
            print("  (none)")
        for key, n in counter.most_common(limit):
            print(f"  {n:>9}  {key}")

    print(f"records: {len(rows)}"
          + (f"   time {rows[0]['time']} .. {rows[-1]['time']}" if rows else ""))
    if lost:
        print(f"WARNING: the kernel dropped {lost} events (buffer full); counts are a minimum.")
    for m in markers:
        print(f"  {m['time']}  {m['op']}" + (f"  dropped columns: {m['dropped']}"
                                             if m.get("dropped") else ""))
    def result(r):
        if r.get("ok") is None:
            return "result unknown (return event not seen)"
        return "OK" if r["ok"] else f"error, NFS status {r.get('status')}"

    def where(r):
        return f"{r.get('pdir') or '?'}/{r.get('dir') or '?'}"

    table("by operation / result",
          collections.Counter(f"{r['op']:<7} {result(r)}" for r in rows))
    table("by client", collections.Counter(r.get("client") for r in rows))
    table("by client + uid/gid", collections.Counter(
        f"{r.get('client')}  uid={r.get('uid')} gid={r.get('gid')}" for r in rows))
    table("by directory (parent/dir)", collections.Counter(where(r) for r in rows))
    table("by UTC hour + client", collections.Counter(
        f"{r.get('time', '')[:13]}:00Z  {r.get('client')}" for r in rows), limit=48)

    first_last = {}
    for r in rows:
        c = r.get("client")
        f, l = first_last.get(c, (r["time"], r["time"]))
        first_last[c] = (min(f, r["time"]), max(l, r["time"]))
    print("\nfirst / last record per client")
    for c, (f, l) in sorted(first_last.items(), key=lambda x: x[1][0]):
        print(f"  {c:<40} {f}  ..  {l}")

    if args.show:
        print(f"\nfirst {args.show} records")
        for r in rows[:args.show]:
            target = f" -> {r.get('todir')}/{r.get('to')}" if r.get("op") == "rename" else ""
            flag = {True: "OK ", False: "ERR"}.get(r.get("ok"), "?  ")
            print(f"  {r['time']}  {r['op']:<6} {flag} {r.get('client')} uid={r.get('uid')}  "
                  f"{where(r)}/{r.get('name')}{target}")
    return 0


def main(argv=None):
    p = argparse.ArgumentParser(description="Log who deletes/renames files through the Linux NFS server.")
    p.add_argument("--version", action="version", version=VERSION)
    sub = p.add_subparsers(dest="cmd", required=True)

    c = sub.add_parser("check", help="test kernel support and probe registration")
    c.add_argument("-v", "--verbose", action="store_true", help="show the event formats")
    c.set_defaults(func=cmd_check)

    for name, func, text in (("run", cmd_run, "log in the foreground"),
                             ("start", cmd_start, "log in the background"),
                             ("stop", cmd_stop, "stop the background logger"),
                             ("status", cmd_status, "show logger state")):
        s = sub.add_parser(name, help=text)
        s.add_argument("--log-dir", required=True, help="where the .jsonl logs and pid file go")
        s.set_defaults(func=func)

    c = sub.add_parser("cleanup", help="remove probes left by a crash")
    c.set_defaults(func=cmd_cleanup)

    r = sub.add_parser("report", help="summarize .jsonl log files")
    r.add_argument("files", nargs="+", help="log files or globs")
    r.add_argument("--since", help="UTC, e.g. 2026-12-10T02:50")
    r.add_argument("--until", help="UTC, e.g. 2026-12-10T03:30")
    r.add_argument("--client", help="only this client IP")
    r.add_argument("--dir", help="only paths whose parent/dir contains this text")
    r.add_argument("--show", type=int, default=20, help="print the first N records (default 20)")
    r.add_argument("--csv", action="store_true", help="print the records as CSV instead")
    r.set_defaults(func=cmd_report)

    args = p.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
