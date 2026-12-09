# NFS-Delete-Audit

Finds out **who deletes or renames files** on a Linux NFS server (written for
TrueNAS SCALE 25.x). It hooks the kernel NFS server with two fprobe trace
events, on `nfsd_unlink` and `nfsd_rename`. Every REMOVE, RMDIR and RENAME that
reaches the server is then logged with:

- the client IP and port (for a Kubernetes client this is the node, not the pod)
- the uid and gid the client sent in the RPC call
- the share: the name of the mount point (dataset) the export lives on
- the directory, its parent directory and the file name
- the new name, for a rename
- whether the server answered OK or with an error

It works for NFSv3 and NFSv4.x. It needs no packet capture, so nothing gets cut
off, and it costs next to nothing when nobody deletes.

Why not auditd: the NFS server deletes files from kernel threads, not through
system calls, so auditd rules on the exported paths never see an NFS delete.

## Requirements

- root on the NFS server
- a kernel with fprobe events (`CONFIG_FPROBE_EVENTS`) and BTF files in
  `/sys/kernel/btf` (`vmlinux` and `nfsd`). The script reads the struct field
  offsets it needs from those files itself, because some kernels (TrueNAS 25.10,
  6.12) refuse BTF field access inside probe definitions. Run `check` to find out.
- Python 3.9 or later (TrueNAS SCALE ships it)

## Step by step on TrueNAS SCALE

In the commands, `<pool>` is your pool (for example `Data`; names are case
sensitive, check them with `zfs list`) and `<dataset>` is a
dataset you want to protect (for example `Data/Camera`). Run everything as root
on the NAS unless the step says otherwise.

### 1. Copy the script to the NAS

Put it on a pool, not in `/root` (the boot pool, which an upgrade may reset), and
in a folder that is **not** inside an exported share.

With internet on the NAS:

```sh
mkdir -p /mnt/<pool>/nfs-audit/logs && cd /mnt/<pool>/nfs-audit
curl -fsSLO https://raw.githubusercontent.com/glasergabriel/gab_scripts/main/NFS-Delete-Audit/nfs_delete_audit.py
```

Without internet: download it on a workstation and copy it over SSH, or with WinSCP:

```powershell
Invoke-WebRequest https://raw.githubusercontent.com/glasergabriel/gab_scripts/main/NFS-Delete-Audit/nfs_delete_audit.py -OutFile nfs_delete_audit.py
(Get-FileHash .\nfs_delete_audit.py -Algorithm SHA256).Hash.ToLower()
scp .\nfs_delete_audit.py root@<nas>:/mnt/<pool>/nfs-audit/
```

If root may not log in over SSH, copy to `/tmp/` as your admin user and `mv` it.
Pasting the file into `nano` also works: start it as `nano -I` so it adds no
indentation. Whichever way you copy, compare the checksums. A different value
means the file changed on the way (Windows line endings, spaces), so do not run it:

```sh
sha256sum /mnt/<pool>/nfs-audit/nfs_delete_audit.py
grep '^VERSION' /mnt/<pool>/nfs-audit/nfs_delete_audit.py
```

### 2. Check that the kernel accepts the probes

```sh
cd /mnt/<pool>/nfs-audit && python3 nfs_delete_audit.py check -v
```

`check` reads the struct offsets from BTF, registers the probes once, removes
them again, and ends with `RESULT: ready` or the reason it cannot work. A `WARN`
about a column (uid, a directory name) means the logger runs without that column.
The client address and the file name are required.

If it fails, copy `probe-test.sh` the same way and run `sh probe-test.sh`. It
tries simpler fprobe and kprobe forms one at a time and prints the kernel's
answer to each.

### 3. Start the logger

```sh
python3 nfs_delete_audit.py start  --log-dir /mnt/<pool>/nfs-audit/logs
python3 nfs_delete_audit.py status --log-dir /mnt/<pool>/nfs-audit/logs
```

`status` should say `running` and `probes: enabled`.

If `start` says `logger exited at once`, the reason is in the service log:

```sh
tail -20 /mnt/<pool>/nfs-audit/logs/nfs-delete-audit.service.log
```

### 4. Prove it with one test delete

The delete must come **through NFS**. A `touch` and `rm` in a shell on the NAS
itself is a local delete and never shows in this log. On an NFS client, inside the
mounted share, in a folder that is not production data:

```sh
touch nfs-audit-test.txt && rm nfs-audit-test.txt
```

No client at hand: mount the share over NFS on the NAS itself, test, and unmount
(`<export>` is the share's path, `<nas-ip>` an address the export allows):

```sh
mkdir -p /tmp/nfstest && mount -t nfs4 <nas-ip>:<export> /tmp/nfstest
touch /tmp/nfstest/nfs-audit-test.txt && rm /tmp/nfstest/nfs-audit-test.txt
umount /tmp/nfstest
```

On the NAS:

```sh
tail -3 /mnt/<pool>/nfs-audit/logs/nfs-delete-audit-*.jsonl
```

You should see `"op": "unlink"` with that client's IP, a uid, the directory and
`"name": "nfs-audit-test.txt"`, `"ok": true`, and in `share` the name of the dataset you deleted in. If the IP or the name looks garbled,
the offsets are wrong for this kernel: stop and do not rely on the log.

### 5. Keep it running across reboots

**System > Advanced > Init/Shutdown Scripts > Add**: Type *Command*, When
*Post Init*, Command:

```sh
python3 /mnt/<pool>/nfs-audit/nfs_delete_audit.py start --log-dir /mnt/<pool>/nfs-audit/logs
```

After restarting the NFS service or reloading the nfsd module, run `status`. If it
shows a problem, run `stop` and then `start`.

### 6. Protect the data before the time files disappear

A snapshot keeps the files that get deleted after it, so you can restore them,
and `zfs diff` later lists exactly what was deleted. It holds pool space until
you destroy it.

```sh
zfs snapshot -r "<dataset>@pre-audit-$(date -u +%Y%m%d)"
```

### 7. Next morning: who deleted what

```sh
cd /mnt/<pool>/nfs-audit
python3 nfs_delete_audit.py report 'logs/*.jsonl' --since 2026-12-10T02:50 --until 2026-12-10T03:30 --show 50
zfs diff <dataset>@pre-audit-20261210 <dataset> | grep -c '^-'
```

When the number of deleted files from `zfs diff` is close to the number of
`unlink` records for those directories, the log caught them all. Files deleted
with no record at all were not deleted through NFS: look at what runs on the NAS
itself. `zfs diff` works on one dataset at a time, so run it on child datasets too.

### 8. Stop and clean up

The logs are evidence: hash them and copy them off the NAS before you delete anything.

```sh
python3 nfs_delete_audit.py stop --log-dir /mnt/<pool>/nfs-audit/logs
sha256sum logs/*.jsonl > logs/SHA256SUMS
```

Remove the Init/Shutdown script if you added one. Restore deleted files from
`/mnt/<dataset>/.zfs/snapshot/pre-audit-<date>/`, and only then
`zfs destroy -r <dataset>@pre-audit-<date>` (this cannot be undone).

### Other commands

| Command | What it does |
|---------|--------------|
| `cleanup` | Removes probes and the trace instance left by a crash. |
| `run --log-dir DIR` | Like `start`, but in the foreground (Ctrl+C stops it). |

## Log

There is one JSON object per line, in one file per UTC day:
`logs/nfs-delete-audit-YYYY-MM-DD.jsonl`.

```json
{"time": "2026-12-10T03:00:01.512331Z", "op": "unlink", "client": "10.0.0.65", "port": 711,
 "uid": 1000, "gid": 1000, "share": "Camera", "pdir": "cam1", "dir": "plates", "name": "car_001.jpg",
 "type": "any", "status": 0, "ok": true}
```

| Field | Meaning |
|-------|---------|
| `time` | UTC time of the request |
| `op` | `unlink` or `rename`. The markers `AUDIT_START`, `AUDIT_STOP` and `LOST_EVENTS` show when logging ran and whether the kernel dropped events. |
| `client`, `port` | the NFS client's address |
| `uid`, `gid` | the user the client sent with the request (AUTH_SYS). With root squash this is the uid before squashing. |
| `share` | the mount point the export lives on, for example the dataset `Xray` for `/mnt/pool/Xray`. Needed because the top directory of a dataset is named `/` in the kernel. |
| `pdir`, `dir` | the parent directory and the directory that held the file. Only names, not a full path. In a dataset's top directory both are `/`. |
| `name` | the file that was deleted, or renamed from |
| `todir`, `to` | rename only: where it went |
| `type` | unlink only: `file` / `dir` for NFSv3 REMOVE / RMDIR, `any` for NFSv4 |
| `status`, `ok` | the NFS status the server returned (0 = OK). `null` means the return event was not seen. |

A rename to `.nfsXXXX` followed later by an unlink of that name is the client's
"silly rename": something deleted a file that was still open on that client.

## Report

The report needs no root and runs anywhere that has Python, including on a copy of the logs.

```sh
python3 nfs_delete_audit.py report 'logs/*.jsonl'
python3 nfs_delete_audit.py report 'logs/*.jsonl' --since 2026-12-10T02:50 --until 2026-12-10T03:30
python3 nfs_delete_audit.py report 'logs/*.jsonl' --dir Camera:/cam1 --show 50
python3 nfs_delete_audit.py report 'logs/*.jsonl' --client 10.0.0.65 --csv > deletes.csv
```

It counts the records by operation and result, by client, by client and uid, by
`share:/pdir/dir`, and by UTC hour, and shows the first and last record of each client.

## Limits

- It only sees deletes that go **through NFS on this server**. Local deletes
  (shell, cron, apps on the NAS) and SMB deletes are not logged. Use auditd for
  those.
- A client IP for Kubernetes is the node. To find the pod, look up which pods on
  that node mount the volume, and match the uid against their `runAsUser`.
- If the kernel's buffer fills (tens of thousands of deletes a second), events
  are dropped. The log then has a `LOST_EVENTS` record, and the report warns that
  the counts are a minimum.
