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

--report (with any command) also sends the output to InfraPortal; needs
send_portal_report.py next to this file or one folder up.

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

VERSION = "1.3.0"
GROUP = "nfsaudit"          # trace event group and trace instance name
LOG_PREFIX = "nfs-delete-audit-"
PID_NAME = "nfs-delete-audit.pid"
BUFFER_KB = 8192            # per-CPU ring buffer of our trace instance
RET_SUFFIX = "_ret"

TRACEFS_CANDIDATES = ("/sys/kernel/tracing", "/sys/kernel/debug/tracing")
BTF_DIR = "/sys/kernel/btf"

# Struct fields the probes read. Some kernels refuse BTF field access in probe
# definitions ("Failed to get BTF type info"), so the script reads the offsets
# from /sys/kernel/btf itself and the probes use plain memory reads.
FIELDS = {
    "rq_xprt":       ("svc_rqst", ["rq_xprt"]),
    "rq_cred":       ("svc_rqst", ["rq_cred"]),
    "cr_uid":        ("svc_cred", ["cr_uid"]),
    "cr_gid":        ("svc_cred", ["cr_gid"]),
    "xpt_remotebuf": ("svc_xprt", ["xpt_remotebuf"]),
    "fh_dentry":     ("svc_fh",   ["fh_dentry"]),
    "d_parent":      ("dentry",   ["d_parent"]),
    # share: the name of the mount point the export lives on (the dataset)
    "fh_export":     ("svc_fh",     ["fh_export"]),
    "ex_path":       ("svc_export", ["ex_path"]),
    "path_mnt":      ("path",       ["mnt"]),
    "mnt_mnt":       ("mount",      ["mnt"]),
    "mnt_mountpoint": ("mount",     ["mnt_mountpoint"]),
}


def build_probes(off):
    """Probe definitions from field offsets. "required" args must work; "optional"
    ones are dropped one by one if missing or refused, so a missing detail costs a
    column, not the audit. Arguments by position:
      nfsd_unlink(rqstp, fhp, type, fname, flen)
      nfsd_rename(rqstp, ffhp, fname, flen, tfhp, tname, tlen)"""
    def client():
        if "rq_xprt" in off and "xpt_remotebuf" in off:
            return f"client=+{off['xpt_remotebuf']}(+{off['rq_xprt']}($arg1)):string"
        return None

    def cred(name, field):
        if "rq_cred" in off and field in off:
            return f"{name}=+{off['rq_cred'] + off[field]}($arg1):u32"
        return None

    def dentry(name, arg, parent=False):
        if "fh_dentry" not in off:
            return None
        d = f"+{off['fh_dentry']}({arg})"
        if parent:
            if "d_parent" not in off:
                return None
            d = f"+{off['d_parent']}({d})"
        return f"{name}={d}:%pd"

    def share(arg):
        """Mount point name of the export: fhp->fh_export->ex_path.mnt is a vfsmount
        embedded in struct mount, whose mnt_mountpoint dentry names the dataset
        (/mnt/pool/Xray -> "Xray"). The step back from vfsmount to its mount
        field is usually a negative offset."""
        need = ("fh_export", "ex_path", "path_mnt", "mnt_mnt", "mnt_mountpoint")
        if any(k not in off for k in need):
            return None
        vfsmount = f"+{off['ex_path'] + off['path_mnt']}(+{off['fh_export']}({arg}))"
        back = off["mnt_mountpoint"] - off["mnt_mnt"]
        return f"share={back:+d}({vfsmount}):%pd"

    def keep(items):
        return [i for i in items if i]

    return [
        {
            "event": "unlink",
            "func": "nfsd_unlink",
            "required": keep([client(), "name=+0($arg4):string", "flen=$arg5:s32"]),
            "optional": keep([cred("uid", "cr_uid"), cred("gid", "cr_gid"), "type=$arg3:x32",
                              dentry("dir", "$arg2"), dentry("pdir", "$arg2", parent=True),
                              share("$arg2")]),
        },
        {
            "event": "rename",
            "func": "nfsd_rename",
            "required": keep([client(), "name=+0($arg3):string", "flen=$arg4:s32",
                              "to=+0($arg6):string"]),
            # tlen is the 7th argument (on the stack on x86_64): optional.
            "optional": keep([cred("uid", "cr_uid"), cred("gid", "cr_gid"),
                              dentry("dir", "$arg2"), dentry("pdir", "$arg2", parent=True),
                              dentry("todir", "$arg5"), share("$arg2"), "tlen=$arg7:s32"]),
        },
    ]


# --------------------------------------------------------------------------- BTF

class Btf:
    """Minimal reader for /sys/kernel/btf files: enough to find struct member offsets.
    A module's BTF is "split" BTF on top of vmlinux: its type ids and string offsets
    continue where vmlinux's end."""

    # extra bytes after the 12-byte btf_type, per kind: fixed, per-vlen
    EXTRA = {1: (4, 0), 3: (12, 0), 4: (0, 12), 5: (0, 12), 6: (0, 8), 13: (0, 8),
             14: (4, 0), 15: (0, 12), 17: (4, 0), 19: (0, 12)}
    SKIP = {8, 9, 10, 11, 18}       # typedef, volatile, const, restrict, type_tag

    def __init__(self, data, base=None):
        import struct
        self._u = struct.unpack_from
        magic, _ver, _flags, hdr_len, type_off, type_len, str_off, str_len = \
            self._u("<HBBIIIII", data, 0)
        if magic != 0xEB9F:
            raise ValueError("not a little-endian BTF file")
        self.base = base
        self.first_id = base.next_id if base else 1
        self.str_base = base.str_end if base else 0
        s0 = hdr_len + str_off
        self.strings = data[s0:s0 + str_len]
        self.str_end = self.str_base + str_len
        self.types = []             # (name_off, kind, kflag, size_or_type, members)
        pos, end = hdr_len + type_off, hdr_len + type_off + type_len
        while pos < end:
            name_off, info, st = self._u("<III", data, pos)
            pos += 12
            kind, vlen, kflag = (info >> 24) & 0x1F, info & 0xFFFF, info >> 31
            members = None
            if kind in (4, 5):
                members = [self._u("<III", data, pos + 12 * i) for i in range(vlen)]
            fixed, per = self.EXTRA.get(kind, (0, 0))
            pos += fixed + per * vlen
            self.types.append((name_off, kind, kflag, st, members))
        self.next_id = self.first_id + len(self.types)

    def name(self, off):
        if off < self.str_base:
            return self.base.name(off)
        o = off - self.str_base
        return self.strings[o:self.strings.index(b"\0", o)].decode("utf-8", "replace")

    def type(self, tid):
        if tid < self.first_id:
            return self.base.type(tid) if self.base else None
        i = tid - self.first_id
        return self.types[i] if i < len(self.types) else None

    def _resolve(self, tid):
        t = self.type(tid)
        while t and t[1] in self.SKIP:
            t = self.type(t[3])
        return t

    def _find(self, struct_type, member, base_bits=0):
        _n, _k, kflag, _s, members = struct_type
        for name_off, mtype, moff in members or ():
            bits = base_bits + ((moff & 0xFFFFFF) if kflag else moff)
            if name_off and self.name(name_off) == member:
                return bits
            if not name_off:            # anonymous struct/union: look inside
                inner = self._resolve(mtype)
                if inner and inner[1] in (4, 5):
                    found = self._find(inner, member, bits)
                    if found is not None:
                        return found
        return None

    def member_offset(self, struct_name, member):
        """Byte offset of struct_name.member in this file's own types, or None."""
        # Split BTF may name its types with strings of the base file, so names are
        # always read through self.name().
        for t in self.types:
            name_off, kind, _kf, _s, members = t
            if kind != 4 or not members or not name_off or self.name(name_off) != struct_name:
                continue
            bits = self._find(t, member)
            if bits is not None:
                return bits // 8
        return None


def find_offsets(btf_dir=None):
    """Offsets of FIELDS, searching nfsd, then sunrpc, then vmlinux BTF."""
    btf_dir = btf_dir or BTF_DIR
    def load(path, base=None):
        with open(path, "rb") as f:
            return Btf(f.read(), base)

    vmlinux = load(os.path.join(btf_dir, "vmlinux"))
    files = []
    for mod in ("nfsd", "sunrpc"):
        path = os.path.join(btf_dir, mod)
        if os.path.exists(path):
            files.append(load(path, vmlinux))
    files.append(vmlinux)
    off = {}
    for key, (struct_name, path) in FIELDS.items():
        for btf in files:
            o = btf.member_offset(struct_name, path[0])
            if o is not None:
                off[key] = o
                break
    return off


def get_probes():
    """(probes, offsets). Raises RuntimeError when the client address cannot be read."""
    try:
        off = find_offsets()
    except (OSError, ValueError) as e:
        raise RuntimeError(f"cannot read kernel BTF in {BTF_DIR}: {e}")
    missing = [k for k in ("rq_xprt", "xpt_remotebuf") if k not in off]
    if missing:
        raise RuntimeError("struct fields for the client address not found in BTF: "
                           + ", ".join(f"{FIELDS[k][0]}.{FIELDS[k][1][0]}" for k in missing))
    return build_probes(off), off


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
    """One write(), exactly like the shell's > and >> (used for tracefs files and
    the pid file). Not open(path, "a"): Python seeks to the end of an append file,
    and tracefs files refuse that seek with EINVAL before anything is written.
    Not O_TRUNC with append: on dynamic_events, O_TRUNC removes every dynamic event.
    O_CREAT creates the pid file; on tracefs the files already exist."""
    flags = os.O_WRONLY | os.O_CREAT | (os.O_APPEND if append else os.O_TRUNC)
    fd = os.open(path, flags, 0o644)
    try:
        os.write(fd, text.encode())
    finally:
        os.close(fd)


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

    def setup(self, probes):
        self.cleanup()
        for probe in probes:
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
        if key in INT_FIELDS or key in HEX_FIELDS:
            try:
                val = int(val, 0 if key in INT_FIELDS else 16)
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
            "share": entry.get("share"),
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


def utc_day():
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%d")


def daily_path(log_dir, day):
    return os.path.join(log_dir, f"{LOG_PREFIX}{day}.jsonl")


class DailyLog:
    def __init__(self, log_dir):
        self.log_dir = log_dir
        self.day = None
        self.fh = None

    def write(self, rec):
        day = rec.get("time", "")[:10] or utc_day()
        if day != self.day:
            if self.fh:
                self.fh.close()
            self.day = day
            self.fh = open(daily_path(self.log_dir, day), "a",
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
            probes, off = get_probes()
            item(True, "field offsets from BTF: "
                 + ", ".join(f"{k}={v}" for k, v in sorted(off.items())))
            absent = [f"{FIELDS[k][0]}.{FIELDS[k][1][0]}" for k in FIELDS if k not in off]
            if absent:
                print(f"  [WARN] not found, those columns stay empty: {', '.join(absent)}")
            tracer.cleanup()
            for probe in probes:
                tracer.define_probe(probe)
            item(True, "probes registered: " + ", ".join(tracer.registered))
            for event, dropped in tracer.dropped.items():
                print(f"  [WARN] {event}: kernel refused these columns, logging without them:")
                for d in dropped:
                    print(f"           {d}")
            if args.verbose:
                for line in read_file(tracer.dynamic_events).splitlines():
                    if f":{GROUP}/" in line:
                        print(f"         {line}")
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
        probes, off = get_probes()
        clock_mono = tracer.setup(probes)
        for event, dropped in tracer.dropped.items():
            log(f"WARNING: {event} logs without: {', '.join(d.split('=')[0] for d in dropped)}")
        log(f"logging to {args.log_dir} (events: {', '.join(tracer.registered)}, "
            f"clock: {'mono' if clock_mono else 'read time'})")
        out.write({"time": utc_iso(time.time()), "op": "AUDIT_START", "version": VERSION,
                   "kernel": os.uname().release, "offsets": off, "dropped": tracer.dropped})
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
    service_log = os.path.join(args.log_dir, "nfs-delete-audit.service.log")
    stderr_log = open(service_log, "a")
    proc = subprocess.Popen(
        [sys.executable, os.path.abspath(__file__), "run", "--log-dir", args.log_dir],
        stdin=subprocess.DEVNULL, stdout=stderr_log, stderr=stderr_log,
        start_new_session=True, close_fds=True)
    for _ in range(30):                   # up to 15 s for probes to register
        time.sleep(0.5)
        if proc.poll() is not None:
            print("logger exited at once; see " + service_log)
            return 1
        if running_pid(args.log_dir) == proc.pid and os.path.isdir(
                Tracer(find_tracefs() or "").instance):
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
        enable = read_file(os.path.join(Tracer(tracefs).instance, "events", GROUP, "enable")).strip()
        print(f"probes: {'enabled' if enable == '1' else 'not enabled'}")
    path = daily_path(args.log_dir, utc_day())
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


def where_of(r):
    """'share:/pdir/dir'. A dataset's root directory is named "/" in the kernel,
    so it adds nothing to the path."""
    pdir, d = r.get("pdir"), r.get("dir")
    path = "?" if d is None else "/" + "/".join(x for x in (pdir, d) if x and x != "/")
    return f"{r['share']}:{path}" if r.get("share") else path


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
        if args.dir and args.dir not in where_of(r):
            continue
        rows.append(r)

    if args.csv:
        import csv
        cols = ["time", "op", "ok", "status", "client", "port", "uid", "gid",
                "share", "pdir", "dir", "name", "todir", "to", "type"]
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

    table("by operation / result",
          collections.Counter(f"{r['op']:<7} {result(r)}" for r in rows))
    table("by client", collections.Counter(r.get("client") for r in rows))
    table("by client + uid/gid", collections.Counter(
        f"{r.get('client')}  uid={r.get('uid')} gid={r.get('gid')}" for r in rows))
    table("by share:directory", collections.Counter(where_of(r) for r in rows))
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
            w = where_of(r)
            print(f"  {r['time']}  {r['op']:<6} {flag} {r.get('client')} uid={r.get('uid')}  "
                  f"{w}{'' if w.endswith('/') else '/'}{r.get('name')}{target}")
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
    r.add_argument("--dir", help="only records whose share:/pdir/dir contains this text")
    r.add_argument("--show", type=int, default=20, help="print the first N records (default 20)")
    r.add_argument("--csv", action="store_true", help="print the records as CSV instead")
    r.set_defaults(func=cmd_report)

    args = p.parse_args(argv)
    return args.func(args)


def report_to_portal(argv):
    """--report: run again through send_portal_report.py, which sends the output."""
    args = [a for a in argv if a != "--report"]
    if len(args) == len(argv) or os.environ.get("PORTAL_REPORT_ACTIVE"):
        return main(args)
    here = os.path.dirname(os.path.abspath(__file__))
    for folder in (os.path.dirname(here), here):
        helper = os.path.join(folder, "send_portal_report.py")
        if os.path.isfile(helper):
            return subprocess.call([sys.executable, helper, os.path.basename(__file__),
                                    sys.executable, os.path.abspath(__file__)] + args)
    print("--report: send_portal_report.py not found. Nothing is sent.", file=sys.stderr)
    return main(args)


if __name__ == "__main__":
    sys.exit(report_to_portal(sys.argv[1:]))
