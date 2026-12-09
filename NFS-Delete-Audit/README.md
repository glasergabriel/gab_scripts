# NFS-Delete-Audit

Finds out **who deletes or renames files** on a Linux NFS server (written for
TrueNAS SCALE 25.x). It hooks the kernel NFS server with two fprobe trace
events, on `nfsd_unlink` and `nfsd_rename`. Every REMOVE, RMDIR and RENAME that
reaches the server is then logged with:

- the client IP and port (for a Kubernetes client this is the node, not the pod)
- the uid and gid the client sent in the RPC call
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

## Use

Put the script on a pool, not on the boot disk, in a folder that is **not**
inside an exported share. For example `/mnt/<pool>/nfs-audit/`.

```sh
python3 /mnt/<pool>/nfs-audit/nfs_delete_audit.py check
python3 /mnt/<pool>/nfs-audit/nfs_delete_audit.py start  --log-dir /mnt/<pool>/nfs-audit/logs
python3 /mnt/<pool>/nfs-audit/nfs_delete_audit.py status --log-dir /mnt/<pool>/nfs-audit/logs
python3 /mnt/<pool>/nfs-audit/nfs_delete_audit.py stop   --log-dir /mnt/<pool>/nfs-audit/logs
```

`check` registers the probes once, removes them again, and prints
`RESULT: ready` or the reason it cannot work. If the probes are refused, run `sh probe-test.sh` as root: it
tries simpler fprobe and kprobe forms one by one and prints the kernel's answer
to each. When the kernel refuses an
optional column (uid, directory names), `check` says so and the logger runs
without that column. The client address and file name are required.

To keep it running across reboots on TrueNAS: **System > Advanced > Init/Shutdown
Scripts > Add**, Type *Command*, When *Post Init*, Command:

```sh
python3 /mnt/<pool>/nfs-audit/nfs_delete_audit.py start --log-dir /mnt/<pool>/nfs-audit/logs
```

After restarting the NFS service or reloading the nfsd module, run `status`.
If it shows a problem, run `stop` and then `start`.

## Log

There is one JSON object per line, in one file per UTC day:
`logs/nfs-delete-audit-YYYY-MM-DD.jsonl`.

```json
{"time": "2026-12-10T03:00:01.512331Z", "op": "unlink", "client": "10.0.0.65", "port": 711,
 "uid": 1000, "gid": 1000, "pdir": "Camera", "dir": "plates", "name": "car_001.jpg",
 "type": "any", "status": 0, "ok": true}
```

| Field | Meaning |
|-------|---------|
| `time` | UTC time of the request |
| `op` | `unlink` or `rename`. The markers `AUDIT_START`, `AUDIT_STOP` and `LOST_EVENTS` show when logging ran and whether the kernel dropped events. |
| `client`, `port` | the NFS client's address |
| `uid`, `gid` | the user the client sent with the request (AUTH_SYS). With root squash this is the uid before squashing. |
| `pdir`, `dir` | the parent directory and the directory that held the file. Only names, not a full path. |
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
python3 nfs_delete_audit.py report 'logs/*.jsonl' --dir plates --show 50
python3 nfs_delete_audit.py report 'logs/*.jsonl' --client 10.0.0.65 --csv > deletes.csv
```

It counts the records by operation and result, by client, by client and uid, by
directory, and by UTC hour, and shows the first and last record of each client.

## Limits

- It only sees deletes that go **through NFS on this server**. Local deletes
  (shell, cron, apps on the NAS) and SMB deletes are not logged. Use auditd for
  those.
- A client IP for Kubernetes is the node. To find the pod, look up which pods on
  that node mount the volume, and match the uid against their `runAsUser`.
- If the kernel's buffer fills (tens of thousands of deletes a second), events
  are dropped. The log then has a `LOST_EVENTS` record, and the report warns that
  the counts are a minimum.
