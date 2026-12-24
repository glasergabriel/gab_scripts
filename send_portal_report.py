#!/usr/bin/env python3
"""Run a Linux script and send what it printed to InfraPortal (Script Reports).

The scripts call this themselves when run with --report; the Linux twin of
Send-PortalReport.ps1. Works with Python 3 and 2.7, uses curl for the upload.

Portal address (not in this repository, it is public), one of:
    INFRAPORTAL_URL=http://portal.corp.example
    a line with the address in ~/.infraportal-url   (use this with sudo)
    PortalUrl in gab_scripts.settings.psd1 next to this file

Sign-in: Kerberos (curl --negotiate) with the current ticket. Without one, put
the account in ~/.infraportal-curlrc (chmod 600):
    user = "DOMAIN\\\\user:password"
    ntlm
The account must be in InfraPortal-Users, -Admins or -Reporters on the portal.

A script adds a report file by appending its path to the file named in
PORTAL_REPORT_LIST. Never add files with passwords or name maps.
"""
import base64
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import time

MAX_OUTPUT = 1500000
MAX_FILE_BYTES = 4 * 1024 * 1024


def portal_url():
    url = os.environ.get("INFRAPORTAL_URL", "")
    if not url:
        try:
            with open(os.path.expanduser("~/.infraportal-url")) as handle:
                url = handle.readline()
        except IOError:
            pass
    if not url:
        here = os.path.dirname(os.path.abspath(__file__))
        try:
            with open(os.path.join(here, "gab_scripts.settings.psd1"), "rb") as handle:
                text = handle.read().decode("utf-8-sig", "replace")
            found = re.search(r"""(?m)^\s*PortalUrl\s*=\s*(['"])(.*?)\1""", text)
            url = found.group(2) if found else ""
        except IOError:
            pass
    return url.strip().rstrip("/")


def now():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def report_files(list_path):
    files, total = [], 0
    with open(list_path) as handle:
        paths = [line.strip() for line in handle if line.strip()]
    for path in paths:
        try:
            size = os.path.getsize(path)
            if total + size > MAX_FILE_BYTES:
                sys.stderr.write("Not sent to the portal (too big): %s\n" % path)
                continue
            with open(path, "rb") as handle:
                data = handle.read()
        except (IOError, OSError):
            sys.stderr.write("Not sent to the portal (not readable): %s\n" % path)
            continue
        total += len(data)
        files.append({"Name": os.path.basename(path),
                      "ContentBase64": base64.b64encode(data).decode("ascii")})
    return files


def send(url, payload):
    handle, body = tempfile.mkstemp(suffix=".json")
    try:
        with os.fdopen(handle, "w") as out:
            json.dump(payload, out)
        command = ["curl", "--silent", "--show-error", "--fail", "--max-time", "30",
                   "-H", "X-Portal-Report: 1",
                   "-H", "Content-Type: application/json; charset=utf-8",
                   "--data-binary", "@" + body, "-o", os.devnull]
        curlrc = os.path.expanduser("~/.infraportal-curlrc")
        command += ["-K", curlrc] if os.path.isfile(curlrc) else ["--negotiate", "-u", ":"]
        command.append(url + "/scriptreports/handlers/Ingest.ashx")
        return subprocess.call(command) == 0
    except OSError as error:
        sys.stderr.write("curl could not be started: %s\n" % error)
        return False
    finally:
        os.remove(body)


def main(argv):
    """argv: the script name to report, then the command that runs it."""
    if len(argv) < 2:
        sys.stderr.write("Run the script itself with --report.\n")
        return 2
    name, command = argv[0], argv[1:]
    environment = dict(os.environ, PORTAL_REPORT_ACTIVE="1")
    url = portal_url()
    if not url:
        sys.stderr.write("No portal address (INFRAPORTAL_URL or ~/.infraportal-url): "
                         "the script runs, nothing is sent.\n")
        return subprocess.call(command, env=environment)

    handle, list_path = tempfile.mkstemp(suffix=".list")
    os.close(handle)
    environment["PORTAL_REPORT_LIST"] = list_path
    environment["PYTHONUNBUFFERED"] = "1"
    started, output, size = now(), [], 0
    try:
        process = subprocess.Popen(command, env=environment,
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        try:
            for raw in iter(process.stdout.readline, b""):
                line = raw.decode("utf-8", "replace")
                getattr(sys.stdout, "buffer", sys.stdout).write(raw)
                sys.stdout.flush()
                output.append(line)
                size += len(line)
                while size > MAX_OUTPUT and len(output) > 1:
                    size -= len(output.pop(0))
            code = process.wait()
        except KeyboardInterrupt:
            code = process.wait()
            output.append("\nThe run was stopped before the end.\n")
        payload = {"Script": name, "Computer": socket.gethostname(),
                   "User": os.environ.get("SUDO_USER") or os.environ.get("USER", ""),
                   "Parameters": " ".join(command[2:]),
                   "StartedUtc": started, "FinishedUtc": now(), "ExitCode": code,
                   "Output": "".join(output)[-MAX_OUTPUT:],
                   "Files": report_files(list_path)}
        if send(url, payload):
            sys.stderr.write("Report sent to %s/scriptreports\n" % url)
        else:
            sys.stderr.write("Report NOT sent to %s\n" % url)
        return code
    finally:
        os.remove(list_path)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
