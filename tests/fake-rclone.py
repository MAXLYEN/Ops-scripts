#!/usr/bin/env python3
"""Small local rclone stand-in for backup rotation failure and quota tests."""

import hashlib
import json
import os
from pathlib import Path
import shutil
import sys
import time

root = Path(os.environ["FAKE_RCLONE_ROOT"])
command, *args = sys.argv[1:]


def remote_path(value):
    remote, sep, path = value.partition(":")
    if not sep or remote not in ("onedrive", "gdrive") or path.startswith("/") or ".." in path.split("/"):
        sys.exit(3)
    return remote, root / remote / path


def fail(remote):
    if os.environ.get("FAKE_RCLONE_FAIL") == f"{command}:{remote}":
        print("injected remote error", file=sys.stderr)
        sys.exit(7)


def digest(data, algorithm):
    return (hashlib.sha1(data) if algorithm == "quickxor" else hashlib.sha256(data)).hexdigest()


if command == "about":
    remote, base = remote_path(args[0])
    fail(remote)
    cap = 5 * 1024**3 if remote == "onedrive" else 15 * 1024**3
    baseline = int(os.environ.get(f"FAKE_BASE_USED_{remote.upper()}", "0"))
    bonus = int(os.environ.get(f"FAKE_BILLING_PER_ARCHIVE_{remote.upper()}", "0"))
    used = baseline + sum(p.stat().st_size + (bonus if p.name.endswith(".7z") else 0)
                          for p in base.rglob("*") if p.is_file()) if base.exists() else baseline
    other = int(os.environ.get("FAKE_GDRIVE_OTHER", "0")) if remote == "gdrive" else 0
    value = {"total": cap, "used": used, "free": max(0, cap - used - other),
             "trashed": int(os.environ.get(f"FAKE_TRASHED_{remote.upper()}", "0"))}
    if remote == "gdrive":
        value["other"] = other
    print(json.dumps(value))
elif command == "mkdir":
    remote, path = remote_path(args[0]); fail(remote)
    path.mkdir(parents=True, exist_ok=True)
elif command == "lsjson":
    remote, path = remote_path(args[0]); fail(remote)
    if not path.is_dir():
        sys.exit(4)
    print(json.dumps([{"Name": p.name, "Size": p.stat().st_size}
                      for p in path.iterdir() if p.is_file()]))
elif command == "copyto":
    source = Path(args[0]); remote, target = remote_path(args[1]); fail(remote)
    time.sleep(float(os.environ.get("FAKE_COPY_DELAY", "0")))
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(source, target)
elif command == "check":
    source = Path(args[0]); remote, target = remote_path(args[1]); fail(remote)
    includes = [args[i + 1] for i, arg in enumerate(args[:-1]) if arg == "--include"]
    if not includes or any(not (source / name).is_file() or not (target / name).is_file()
                           or hashlib.sha256((source / name).read_bytes()).digest()
                           != hashlib.sha256((target / name).read_bytes()).digest() for name in includes):
        sys.exit(5)
elif command == "hashsum":
    algorithm, target = args[:2]
    if target == "-":
        data = sys.stdin.buffer.read()
        name = "-"
    else:
        remote, path = remote_path(target); fail(remote)
        data = path.read_bytes()
        name = path.name
    print(f"{digest(data, algorithm)}  {name}")
elif command == "cat":
    remote, path = remote_path(args[0]); fail(remote)
    if remote == "onedrive" and os.environ.get("FAKE_DENY_ONEDRIVE_CAT") == "1":
        sys.exit(6)
    sys.stdout.buffer.write(path.read_bytes())
elif command == "deletefile":
    remote, path = remote_path(args[0]); fail(remote)
    required = "--onedrive-hard-delete" if remote == "onedrive" else "--drive-use-trash=false"
    if required not in args:
        sys.exit(8)
    path.unlink()
    if os.environ.get("FAKE_DELETE_LOG"):
        with open(os.environ["FAKE_DELETE_LOG"], "a", encoding="utf-8") as stream:
            stream.write(f"{remote}:{path.relative_to(root / remote)}\n")
else:
    sys.exit(2)
