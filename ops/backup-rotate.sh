#!/usr/bin/env bash
# ops/backup-rotate.sh — 按已验证台账管理自动备份的配额、上传和轮转
# VERSION: 1.0.0
# 1.0.0: UTC 最新优先分档，按网盘串行检查配额与永久清理，独立上传校验和本地缓冲包。
# MENU-EXCLUDE: 仅供备份入口调用；preview 和 adopt 为 root 手工预检入口。

set -a
ROTATION_ENV_FILE=${BACKUP_ROTATION_ENV_FILE:-/etc/ops-scripts/env.conf}
[ ! -r "$ROTATION_ENV_FILE" ] || . "$ROTATION_ENV_FILE"
set +a
exec python3 - "$@" <<'PY'
import argparse
import contextlib
import datetime as dt
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

GIB = 1024 ** 3
MIB = 1024 ** 2
PACKAGES = ("vault", "hk-host", "newapi", "litellm", "panel")
NAME = re.compile(r"^(vault|hk-host|newapi|litellm)_(\d{8})_(\d{6})\.7z$")
PANEL_NAME = re.compile(r"^[A-Za-z0-9._-]+\.7z$")
REMOTE = re.compile(r"^[A-Za-z][A-Za-z0-9_-]*$")
SHA = re.compile(r"^[0-9a-f]{64}$")
UTC = dt.timezone.utc
STATE_DIR = Path(os.environ.get("BACKUP_ROTATION_STATE_DIR", "/var/lib/ops-scripts/backup-rotation"))
LOCK_DIR = Path(os.environ.get("BACKUP_ROTATION_LOCK_DIR", "/run/lock"))
ONEDRIVE = os.environ.get("BACKUP_ROTATION_ONEDRIVE_REMOTE", "")
GDRIVE = os.environ.get("BACKUP_ROTATION_GDRIVE_REMOTE", "")


class RotationError(Exception):
    pass


def say(message):
    print(message, flush=True)


def call(*args, capture=True):
    result = subprocess.run(args, text=True, stdout=subprocess.PIPE if capture else subprocess.DEVNULL,
                            stderr=subprocess.PIPE, check=False)
    if result.returncode:
        raise RotationError(f"{' '.join(args[:2])} 失败（退出码 {result.returncode}；远端错误详情已省略）")
    return result.stdout if capture else ""


def rclone(*args, capture=True):
    return call("rclone", *args, capture=capture)


def provider(remote):
    if not REMOTE.fullmatch(remote):
        raise RotationError("网盘名称不合法")
    if remote == ONEDRIVE and remote != GDRIVE:
        return "onedrive"
    if remote == GDRIVE and remote != ONEDRIVE:
        return "drive"
    raise RotationError(f"{remote} 未明确映射到 OneDrive 或 Google Drive")


def cloud_path(package, root, panel_path):
    sub = panel_path if package == "panel" and panel_path else f"{root.rstrip('/')}/{package}"
    if not sub or sub.startswith("/") or not all(re.fullmatch(r"[A-Za-z0-9._-]+", part)
                                                and part not in (".", "..") for part in sub.split("/")):
        raise RotationError("云端目录不合法")
    return sub


def local_pair(archive, package):
    archive = Path(archive)
    if archive.is_symlink():
        raise RotationError("本地包不是普通文件")
    archive = archive.resolve(strict=True)
    if not archive.is_file():
        raise RotationError("本地包不是普通文件")
    name = archive.name
    if package == "panel":
        if not PANEL_NAME.fullmatch(name):
            raise RotationError("panel 包名不合法")
    elif not (NAME.fullmatch(name) and NAME.fullmatch(name).group(1) == package):
        raise RotationError("包名与类别不符")
    side = Path(str(archive) + ".sha256")
    if not side.is_file() or side.is_symlink():
        raise RotationError("缺少完整 .sha256 旁注")
    match = re.fullmatch(r"([0-9a-f]{64})  (\S+)\n?", side.read_text(encoding="ascii"))
    if not match or match.group(2) != name:
        raise RotationError(".sha256 内容与包名不符")
    with archive.open("rb") as stream:
        actual = hashlib.file_digest(stream, "sha256").hexdigest()
    if actual != match.group(1):
        raise RotationError("本地包与 .sha256 不符")
    return archive, side, {"name": name, "size": archive.stat().st_size,
                           "side_size": side.stat().st_size, "sha256": actual}


def stamp(name, package):
    if package == "panel":
        return None
    match = NAME.fullmatch(name)
    if not match or match.group(1) != package:
        raise RotationError(f"无效包名：{name}")
    try:
        return dt.datetime.strptime(match.group(2) + match.group(3), "%Y%m%d%H%M%S").replace(tzinfo=UTC)
    except ValueError as exc:
        raise RotationError(f"无效 UTC 包名：{name}") from exc


def keep_names(records, package, place, now):
    if not records:
        return set()
    ordered = sorted(records, key=lambda x: (x["time"], x["name"]), reverse=True)
    if package == "panel":
        return {item["name"] for item in ordered[:4 if place == "local" else 3]}
    if place == "local":
        all_days, daily, weekly, maximum = (3, 30, 90, 180) if package in ("vault", "newapi") else (
            (0, 30, 90, 180) if package == "hk-host" else (0, 0, 90, 180))
    elif place == "onedrive" and package == "hk-host":
        all_days, daily, weekly, maximum = 0, 7, 30, 30
    else:
        all_days, daily, weekly, maximum = (3, 30, 90, 400) if package in ("vault", "newapi") else (
            (0, 30, 90, 400) if package == "hk-host" else (0, 0, 90, 400))
    keep, buckets = {ordered[0]["name"]}, set()
    for item in ordered:
        age = (now - item["time"]).total_seconds() / 86400
        if age < 0:
            raise RotationError(f"未来时间戳：{item['name']}")
        if age < all_days:
            keep.add(item["name"])
            continue
        if age >= maximum:
            continue
        if age < daily:
            bucket = ("d", item["time"].date())
        elif age < weekly:
            bucket = ("w", *item["time"].isocalendar()[:2])
        else:
            bucket = ("m", item["time"].year, item["time"].month)
        if bucket not in buckets:
            buckets.add(bucket)
            keep.add(item["name"])
    if place == "local":
        dropped = [item for item in ordered if item["name"] not in keep]
        if dropped:
            keep.add(dropped[0]["name"])
    return keep


def records_from_names(names, package):
    records = []
    for name in names:
        when = stamp(name, package) if package != "panel" else None
        records.append({"name": name, "time": when})
    return records


@contextlib.contextmanager
def locked(remote):
    LOCK_DIR.mkdir(parents=True, exist_ok=True)
    name = hashlib.sha256(remote.encode()).hexdigest()[:20]
    with (LOCK_DIR / f"ops-backup-{name}.lock").open("a+b") as stream:
        fcntl.flock(stream, fcntl.LOCK_EX)
        yield


def ledger_path(remote):
    STATE_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
    if STATE_DIR.stat().st_uid != 0 or STATE_DIR.stat().st_mode & 0o077:
        raise RotationError("轮转台账目录必须由 root 独占")
    return STATE_DIR / (hashlib.sha256(remote.encode()).hexdigest()[:20] + ".json")


def ledger_load(remote):
    path = ledger_path(remote)
    if not path.exists():
        return {"version": 1, "remote": remote, "entries": []}
    if path.is_symlink() or path.stat().st_uid != 0 or path.stat().st_mode & 0o077:
        raise RotationError("轮转台账文件权限不安全")
    value = json.loads(path.read_text(encoding="utf-8"))
    if value.get("version") != 1 or value.get("remote") != remote or not isinstance(value.get("entries"), list):
        raise RotationError("轮转台账格式无效")
    return value


def ledger_save(remote, ledger):
    path = ledger_path(remote)
    fd, tmp = tempfile.mkstemp(prefix=".rotation-", dir=path.parent)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            json.dump(ledger, stream, ensure_ascii=False, sort_keys=True)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def quota(remote, kind):
    value = json.loads(rclone("about", f"{remote}:", "--json"))
    used, free = value.get("used"), value.get("free")
    other = value.get("other", 0)
    if not all(type(x) is int and x >= 0 for x in (used, free, other)):
        raise RotationError(f"{remote} 配额字段缺失或无效")
    if kind == "drive" and "other" not in value:
        raise RotationError("Google Drive 配额缺少 Other 字段")
    cap = 5 * GIB if kind == "onedrive" else 15 * GIB
    effective = max(0, min(free, cap - used - (other if kind == "drive" else 0)))
    return effective, value


def snapshot(remote, sub):
    raw = json.loads(rclone("lsjson", f"{remote}:{sub}", "--files-only"))
    if not isinstance(raw, list):
        raise RotationError("远端清单不是数组")
    result = {}
    for item in raw:
        name, size = item.get("Name"), item.get("Size")
        if not isinstance(name, str) or "/" in name or type(size) is not int or size < 0 or name in result:
            raise RotationError("远端清单含无效或重复条目")
        result[name] = size
    return result


def hash_value(remote, sub, name, kind):
    algo = "quickxor" if kind == "onedrive" else "sha256"
    extra = ("--onedrive-hash-type", "quickxor") if kind == "onedrive" else ()
    line = rclone("hashsum", algo, f"{remote}:{sub}/{name}", *extra).splitlines()
    expected = 40 if kind == "onedrive" else 64
    if len(line) != 1 or not re.fullmatch(rf"[0-9a-fA-F]{{{expected}}}  .+", line[0]):
        raise RotationError(f"{remote}:{sub}/{name} 未报告可靠的 {algo} 元数据")
    return line[0][:expected].lower()


def local_hash_value(path, kind):
    if kind == "drive":
        with path.open("rb") as stream:
            return hashlib.file_digest(stream, "sha256").hexdigest()
    with path.open("rb") as stream:
        result = subprocess.run(["rclone", "hashsum", "quickxor", "-"], stdin=stream,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False, text=True)
    if result.returncode or not re.fullmatch(r"[0-9a-fA-F]{40}  -\n?", result.stdout):
        raise RotationError("本地包无法计算 QuickXor")
    return result.stdout[:40].lower()


def quickxor_bytes(data):
    result = subprocess.run(["rclone", "hashsum", "quickxor", "-"], input=data,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
    text = result.stdout.decode("ascii", errors="replace")
    if result.returncode or not re.fullmatch(r"[0-9a-fA-F]{40}  -\n?", text):
        raise RotationError("本地旁注无法计算 QuickXor")
    return text[:40].lower()


def active(ledger, package, sub):
    return [entry for entry in ledger["entries"] if entry.get("package") == package
            and entry.get("sub") == sub and entry.get("status") == "verified"]


def verify_record(remote, kind, sub, entry, listing, strict=False):
    name = entry["name"]
    if listing.get(name) != entry["size"] or listing.get(name + ".sha256") != entry["side_size"]:
        raise RotationError(f"{remote}:{sub}/{name} 与已验证台账的尺寸不符或缺旁注")
    if strict and (hash_value(remote, sub, name, kind) != entry.get("remote_hash")
                   or hash_value(remote, sub, name + ".sha256", kind) != entry.get("remote_side_hash")):
        raise RotationError(f"{remote}:{sub}/{name} 的元数据哈希与台账不符")


def due_records(remote, kind, ledger, package, sub, now):
    entries = active(ledger, package, sub)
    if not entries:
        return []
    listing = snapshot(remote, sub)
    for entry in entries:
        verify_record(remote, kind, sub, entry, listing)
    ordered = sorted(entries, key=lambda x: (x["time"], x["name"]), reverse=True)
    if package == "panel":
        keep = {entry["name"] for entry in ordered[:3]}
    else:
        keep = keep_names(records_from_names((x["name"] for x in entries), package), package, kind, now)
    due = [entry for entry in reversed(ordered) if entry["name"] not in keep]
    for entry in due:
        verify_record(remote, kind, sub, entry, listing, strict=True)
    return due


def permanent_flags(kind):
    return ("--onedrive-hard-delete",) if kind == "onedrive" else ("--drive-use-trash=false",)


def delete_owned(remote, kind, ledger, sub, entry):
    name = entry["name"]
    entry["status"] = "deleting"
    ledger_save(remote, ledger)
    finish_partial(remote, kind, ledger)
    say(f"  已清理 {remote}:{sub}/{name} 及旁注")


def finish_partial(remote, kind, ledger):
    for entry in ledger["entries"]:
        if entry.get("status") not in ("deleting", "archive_deleted"):
            continue
        sub, name = entry["sub"], entry["name"]
        listing = snapshot(remote, sub)
        if entry["status"] == "deleting":
            if name in listing:
                if listing[name] != entry["size"] or hash_value(remote, sub, name, kind) != entry.get("remote_hash"):
                    raise RotationError(f"{remote}:{sub}/{name} 删除恢复时内容已变化；停止清理")
                rclone("deletefile", f"{remote}:{sub}/{name}", *permanent_flags(kind), capture=False)
                if name in snapshot(remote, sub):
                    raise RotationError(f"{remote}:{sub}/{name} 删除后仍在清单中，等待下轮复查")
            entry["status"] = "archive_deleted"
            ledger_save(remote, ledger)
        listing = snapshot(remote, sub)
        if name + ".sha256" in listing:
            if (listing[name + ".sha256"] != entry["side_size"]
                    or hash_value(remote, sub, name + ".sha256", kind) != entry.get("remote_side_hash")):
                raise RotationError(f"{remote}:{sub}/{name}.sha256 删除恢复时内容已变化；停止清理")
            rclone("deletefile", f"{remote}:{sub}/{name}.sha256", *permanent_flags(kind), capture=False)
            if name + ".sha256" in snapshot(remote, sub):
                raise RotationError(f"{remote}:{sub}/{name}.sha256 删除后仍在清单中，等待下轮复查")
        entry["status"] = "deleted"
        ledger_save(remote, ledger)


def all_due(remote, kind, ledger, root, panel_path, now):
    due = []
    for package in PACKAGES:
        sub = cloud_path(package, root, panel_path)
        due.extend((sub, entry) for entry in due_records(remote, kind, ledger, package, sub, now))
    return sorted(due, key=lambda x: (x[1]["time"], x[1]["name"]))


def upload_one(remote, kind, archive, side, info, package, root, panel_path, now):
    sub = cloud_path(package, root, panel_path)
    with locked(remote):
        ledger = ledger_load(remote)
        finish_partial(remote, kind, ledger)
        rclone("mkdir", f"{remote}:{sub}", capture=False)
        existing = snapshot(remote, sub)
        pending = [entry for entry in ledger["entries"] if entry.get("sub") == sub
                   and entry.get("name") == info["name"] and entry.get("status") == "uploading"]
        if pending and (len(pending) != 1 or any(pending[0].get(k) != v for k, v in info.items())):
            raise RotationError("待续传记录与本地包不一致")
        if (info["name"] in existing or info["name"] + ".sha256" in existing) and not pending:
            raise RotationError(f"{remote}:{sub}/{info['name']} 已存在；拒绝覆盖非本轮包")
        free, _ = quota(remote, kind)
        needed = info["size"] + info["side_size"]
        floor = 512 * MIB if kind == "onedrive" else 0
        preferred = max(needed + floor, GIB if kind == "onedrive" else needed)
        if free < preferred:
            for candidate_sub, entry in all_due(remote, kind, ledger, root, panel_path, now):
                delete_owned(remote, kind, ledger, candidate_sub, entry)
                for _ in range(3):
                    time.sleep(1)
                    free, _ = quota(remote, kind)
                    if free >= preferred:
                        break
                if free >= preferred:
                    break
        free, _ = quota(remote, kind)
        if free < needed + floor:
            raise RotationError(f"{remote} 有效余量 {free} 字节，待传 {needed} 字节，预留 {floor} 字节；已验证到期包不足以回收")
        if kind == "onedrive" and free < GIB:
            say(f"  提醒：{remote} 上传前余量不足 1 GiB，实际仍满足上传后 512 MiB 底线")
        record = pending[0] if pending else {**info, "package": package, "sub": sub,
                                             "time": now.isoformat(), "status": "uploading"}
        if not pending:
            ledger["entries"].append(record)
            ledger_save(remote, ledger)
        rclone("copyto", str(archive), f"{remote}:{sub}/{info['name']}", "--retries", "3", capture=False)
        rclone("copyto", str(side), f"{remote}:{sub}/{info['name']}.sha256", "--retries", "3", capture=False)
        time.sleep(int(os.environ.get("BACKUP_ROTATION_SETTLE", "10")))
        rclone("check", str(archive.parent), f"{remote}:{sub}", "--one-way",
               "--include", info["name"], "--include", info["name"] + ".sha256", capture=False)
        listing = snapshot(remote, sub)
        verify_record(remote, kind, sub, record, listing)
        record["remote_hash"] = hash_value(remote, sub, info["name"], kind)
        record["remote_side_hash"] = hash_value(remote, sub, info["name"] + ".sha256", kind)
        if record["remote_hash"] != local_hash_value(archive, kind) \
                or record["remote_side_hash"] != local_hash_value(side, kind):
            raise RotationError("新包或旁注的远端哈希与本地不符")
        record["status"] = "verified"
        ledger_save(remote, ledger)
        for due in due_records(remote, kind, ledger, package, sub, now):
            delete_owned(remote, kind, ledger, sub, due)
        after, _ = quota(remote, kind)
        if kind == "onedrive" and after < 512 * MIB:
            raise RotationError(f"{remote} 上传后余量低于 512 MiB（{after} 字节）")
        say(f"  {remote}:{sub}/{info['name']} 上传并校验成功，有效余量 {after} 字节")


def prune_local(package, directory, now):
    directory = Path(directory)
    if not directory.is_dir():
        raise RotationError("本地备份目录不存在")
    names = []
    for archive in directory.iterdir():
        if not archive.is_file() or not archive.name.endswith(".7z"):
            continue
        if not (NAME.fullmatch(archive.name) and NAME.fullmatch(archive.name).group(1) == package):
            continue
        side = Path(str(archive) + ".sha256")
        if not side.is_file() or side.is_symlink() or not re.fullmatch(
                r"[0-9a-f]{64}  " + re.escape(archive.name) + r"\n?",
                side.read_text(encoding="ascii")):
            raise RotationError(f"本地包缺少旁注：{archive.name}")
        names.append(archive.name)
    keep = keep_names(records_from_names(names, package), package, "local", now)
    for name in names:
        if name in keep:
            continue
        (directory / name).unlink()
        (directory / (name + ".sha256")).unlink()
        say(f"  本地清理 {name} 及旁注")


def atomic_json(path, value):
    fd, tmp = tempfile.mkstemp(prefix=".rotation-", dir=path.parent)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            json.dump(value, stream, ensure_ascii=False)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def prune_panel_local(tasks_path, directory):
    tasks_path, directory = Path(tasks_path), Path(directory).resolve(strict=True)
    marker = ledger_path("panel-local").with_name("panel-local-cleanup.json")

    def complete_pending():
        if not marker.exists():
            return
        if marker.is_symlink() or marker.stat().st_uid != 0 or marker.stat().st_mode & 0o077:
            raise RotationError("面板清理标记权限不安全")
        pending = json.loads(marker.read_text(encoding="utf-8"))
        stamp_value, name = pending.get("timestamp"), pending.get("name")
        if (not isinstance(stamp_value, str) or not stamp_value.isdigit()
                or not isinstance(name, str) or not re.fullmatch(r"[A-Za-z0-9._-]+_" + stamp_value + r"_backup\.tar\.gz", name)
                or pending.get("directory") != str(directory) or pending.get("tasks") != str(tasks_path)):
            raise RotationError("面板清理标记内容无效")
        archive = directory / name
        side = Path(str(archive) + ".sha256")
        work = directory / f"{stamp_value}_backup"
        if any(path.is_symlink() for path in (archive, side, work)):
            raise RotationError("面板清理目标出现符号链接")
        if archive.exists():
            archive.unlink()
        if side.exists():
            side.unlink()
        if work.exists():
            shutil.rmtree(work)
        tasks = json.loads(tasks_path.read_text(encoding="utf-8"))
        if not isinstance(tasks, list):
            raise RotationError("面板任务台账不是数组")
        atomic_json(tasks_path, [item for item in tasks if str(item.get("timestamp")) != stamp_value])
        marker.unlink()
        say(f"  本地清理面板自动包 {stamp_value}、旁注、工作目录和任务记录")

    complete_pending()
    tasks = json.loads(tasks_path.read_text(encoding="utf-8"))
    if not isinstance(tasks, list):
        raise RotationError("面板任务台账不是数组")
    automatic = sorted((task for task in tasks if str(task.get("timestamp", "")).isdigit()
                        and str(task.get("backup_name", "")).startswith("自动备份-")),
                       key=lambda task: int(task["timestamp"]), reverse=True)
    for task in automatic[4:]:
        stamp_value = str(task["timestamp"])
        matches = list(directory.glob(f"*_{stamp_value}_backup.tar.gz"))
        if len(matches) != 1 or not matches[0].is_file() or matches[0].is_symlink():
            raise RotationError(f"面板自动包 {stamp_value} 不完整；停止本地清理")
        archive = matches[0]
        side = Path(str(archive) + ".sha256")
        work = directory / f"{stamp_value}_backup"
        if not side.is_file() or side.is_symlink() or not work.is_dir() or work.is_symlink() or work.resolve().parent != directory:
            raise RotationError(f"面板自动包 {stamp_value} 的旁注或工作目录不完整")
        atomic_json(marker, {"timestamp": stamp_value, "name": archive.name,
                             "directory": str(directory), "tasks": str(tasks_path)})
        complete_pending()


def remote_digest(remote, sub, name):
    proc = subprocess.Popen(["rclone", "cat", f"{remote}:{sub}/{name}"],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    digest = hashlib.sha256()
    count = 0
    with tempfile.TemporaryFile() as buffer:
        assert proc.stdout is not None
        for block in iter(lambda: proc.stdout.read(1024 * 1024), b""):
            digest.update(block)
            count += len(block)
            buffer.write(block)
        if proc.stderr:
            proc.stderr.read()
        if proc.wait():
            raise RotationError(f"{remote}:{sub}/{name} 完整读取失败")
        buffer.seek(0)
        quick = subprocess.run(["rclone", "hashsum", "quickxor", "-"], stdin=buffer,
                               stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False)
    value = quick.stdout.decode("ascii", errors="replace")
    if quick.returncode or not re.fullmatch(r"[0-9a-fA-F]{40}  -\n?", value):
        raise RotationError("已下载包无法计算 QuickXor")
    return digest.hexdigest(), count, value[:40].lower()


def remote_pair(remote, sub, name, listing, local_dir=None):
    size = listing.get(name)
    side_size = listing.get(name + ".sha256")
    if type(size) is not int or size <= 0 or type(side_size) is not int or not 70 <= side_size <= 200:
        raise RotationError(f"{remote}:{sub}/{name} 缺少完整包或旁注")
    if remote == ONEDRIVE:
        source = Path(local_dir) / (name + ".sha256") if local_dir else None
        if source is not None and source.is_file():
            side = source.read_text(encoding="ascii")
        else:
            peer_listing = snapshot(GDRIVE, sub)
            if peer_listing.get(name + ".sha256") != side_size:
                raise RotationError("OneDrive 旁注没有本机或另一网盘证据")
            side = rclone("cat", f"{GDRIVE}:{sub}/{name}.sha256")
        if len(side.encode("ascii")) != side_size or hash_value(remote, sub, name + ".sha256", "onedrive") != quickxor_bytes(side.encode("ascii")):
            raise RotationError("OneDrive 旁注 QuickXor 与来源不符")
    else:
        side = rclone("cat", f"{remote}:{sub}/{name}.sha256")
    match = re.fullmatch(r"([0-9a-f]{64})  (\S+)\n?", side)
    if not match or match.group(2) != name:
        raise RotationError(f"{remote}:{sub}/{name}.sha256 格式无效")
    return {"name": name, "size": size, "side_size": side_size, "sha256": match.group(1)}


def panel_origin(remote, name, tasks_path, legacy_path):
    if not tasks_path or not legacy_path:
        return None
    tasks = json.loads(Path(tasks_path).read_text(encoding="utf-8"))
    legacy = Path(legacy_path).read_text(encoding="utf-8").splitlines()
    if f"{remote}\t{name}" not in legacy or not isinstance(tasks, list):
        return None
    for task in tasks:
        ts = str(task.get("timestamp", ""))
        if ts.isdigit() and str(task.get("backup_name", "")).startswith("自动备份-") \
                and name.endswith(f"_{ts}_backup.7z"):
            return dt.datetime.fromtimestamp(int(ts), UTC)
    return None


def adoption_evidence(args, remote, sub, name, listing):
    info = remote_pair(remote, sub, name, listing, args.local_dir)
    if args.package == "panel":
        when = panel_origin(remote, name, args.panel_tasks, args.legacy_panel_ledger)
        return ("旧上传台账+自动任务" if when else None), info, when
    when = stamp(name, args.package)
    if args.local_dir:
        local = Path(args.local_dir) / name
        if local.is_file() and Path(str(local) + ".sha256").is_file():
            try:
                _archive, _side, local_info = local_pair(local, args.package)
                if local_info == info:
                    return "本机包+旁注", info, when
            except (RotationError, OSError, ValueError):
                pass
    peer = GDRIVE if remote == ONEDRIVE else ONEDRIVE
    try:
        peer_listing = snapshot(peer, sub)
        peer_info = remote_pair(peer, sub, name, peer_listing, args.local_dir)
        if peer_info == info:
            return "双盘同名、同大小、同旁注", info, when
    except (RotationError, OSError, ValueError, json.JSONDecodeError):
        pass
    return None, info, when


def adopt_preview(args, remote, sub, ledger):
    listing = snapshot(remote, sub)
    owned = {entry["name"] for entry in active(ledger, args.package, sub)}
    candidate, unowned = 0, 0
    for name in sorted(listing):
        if not name.endswith(".7z") or name in owned:
            continue
        if args.package == "panel":
            if not PANEL_NAME.fullmatch(name):
                continue
        elif not (NAME.fullmatch(name) and NAME.fullmatch(name).group(1) == args.package):
            continue
        try:
            evidence, info, _ = adoption_evidence(args, remote, sub, name, listing)
        except (RotationError, OSError, ValueError, json.JSONDecodeError):
            evidence, info = None, None
        if evidence:
            candidate += 1
            say(f"  候选 {name}，{info['size']} 字节，证据：{evidence}；adopt 会读取完整远端字节核验")
        else:
            unowned += 1
            say(f"  保留 {name}：缺少可确认的来源或校验证据")
    say(f"接管预览：候选 {candidate} 份，保持未接管 {unowned} 份；本命令没有写入台账")


def adopt_one(args, remote, sub, ledger):
    if not args.name:
        raise RotationError("adopt 需要 --name 指定预览中的一个完整包")
    name = args.name
    listing = snapshot(remote, sub)
    if name in {entry["name"] for entry in active(ledger, args.package, sub)}:
        raise RotationError("该包已在台账中")
    evidence, info, when = adoption_evidence(args, remote, sub, name, listing)
    if not evidence:
        raise RotationError("没有本机/双盘来源证据；该包保持未接管")
    local = Path(args.local_dir) / name if args.local_dir else None
    if evidence == "本机包+旁注" and local is not None:
        local_info = local_pair(local, args.package)[2]
        actual, count = local_info["sha256"], local_info["size"]
        local_quick = local_hash_value(local, "onedrive")
    else:
        source = GDRIVE if remote == ONEDRIVE else remote
        actual, count, local_quick = remote_digest(source, sub, name)
    if actual != info["sha256"] or count != info["size"]:
        raise RotationError("来源包字节与旁注不符；拒绝接管")
    if remote == ONEDRIVE and hash_value(remote, sub, name, "onedrive") != local_quick:
        raise RotationError("OneDrive QuickXor 与已核验来源不符")
    if remote == GDRIVE and hash_value(remote, sub, name, "drive") != actual:
        raise RotationError("Google Drive SHA-256 与已核验来源不符")
    if evidence.startswith("双盘") and remote == GDRIVE:
        if hash_value(ONEDRIVE, sub, name, "onedrive") != local_quick:
            raise RotationError("OneDrive QuickXor 与 Google Drive 实际字节不符")
    info["remote_hash"] = hash_value(remote, sub, name, provider(remote))
    info["remote_side_hash"] = hash_value(remote, sub, name + ".sha256", provider(remote))
    ledger["entries"].append({**info, "package": args.package, "sub": sub,
                              "time": when.isoformat(), "status": "verified"})
    ledger_save(remote, ledger)
    say(f"已接管 {remote}:{sub}/{name}（{evidence}，完整字节和 SHA-256 已核验）")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=("preview", "adopt-preview", "run", "adopt"))
    parser.add_argument("--package", required=True, choices=PACKAGES)
    parser.add_argument("--remote")
    parser.add_argument("--remotes")
    parser.add_argument("--archive")
    parser.add_argument("--name")
    parser.add_argument("--local-dir")
    parser.add_argument("--panel-tasks")
    parser.add_argument("--legacy-panel-ledger")
    parser.add_argument("--cloud-root", default=os.environ.get("BACKUP_CLOUD_ROOT", "Backups"))
    parser.add_argument("--panel-cloud-path", default=os.environ.get("PANEL_BACKUP_REMOTE_PATH", ""))
    args = parser.parse_args()
    if os.geteuid() != 0:
        raise RotationError("只允许 root 执行")
    if not ONEDRIVE or not GDRIVE or ONEDRIVE == GDRIVE:
        raise RotationError("必须分别配置 OneDrive 和 Google Drive 的远端别名")
    now = dt.datetime.now(UTC)
    if args.mode == "run":
        if os.environ.get("BACKUP_ROTATION_ENABLED") != "1" or os.environ.get("BACKUP_ROTATION_PERMANENT_DELETE") != "1":
            raise RotationError("轮转未显式启用永久清理；请先用 preview 核对")
        if not args.archive or not args.remotes:
            raise RotationError("run 需要 --archive 和 --remotes")
        archive, side, info = local_pair(args.archive, args.package)
        if args.package == "panel":
            if not args.panel_tasks:
                raise RotationError("panel 自动轮转需要面板任务台账")
            tasks = json.loads(Path(args.panel_tasks).read_text(encoding="utf-8"))
            if not isinstance(tasks, list) or not any(
                str(task.get("timestamp", "")).isdigit()
                and str(task.get("backup_name", "")).startswith("自动备份-")
                and info["name"].endswith(f"_{task['timestamp']}_backup.7z") for task in tasks
            ):
                raise RotationError("panel 包不属于已登记的自动任务")
        failures, gdrive_ok = [], False
        for remote in args.remotes.split():
            try:
                kind = provider(remote)
                upload_one(remote, kind, archive, side, info, args.package,
                           args.cloud_root, args.panel_cloud_path, now)
                if kind == "drive":
                    gdrive_ok = True
            except (RotationError, OSError, ValueError, json.JSONDecodeError) as exc:
                say(f"  [WARN] {remote}：{exc}")
                failures.append(remote)
        if gdrive_ok and args.local_dir:
            if args.package == "panel" and args.panel_tasks:
                with locked("panel-local"):
                    prune_panel_local(args.panel_tasks, args.local_dir)
            elif args.package != "panel":
                prune_local(args.package, args.local_dir, now)
        if failures:
            raise RotationError("以下网盘未完成：" + ", ".join(failures))
    else:
        if not args.remote:
            raise RotationError("preview/adopt 需要 --remote")
        remote = args.remote
        kind = provider(remote)
        sub = cloud_path(args.package, args.cloud_root, args.panel_cloud_path)
        with locked(remote):
            ledger = ledger_load(remote)
            if args.mode == "preview":
                free, about = quota(remote, kind)
                due = due_records(remote, kind, ledger, args.package, sub, now)
                say(f"{remote}:{sub} 有效余量 {free} 字节；回收站 {about.get('trashed', '未知')} 字节")
                say(f"台账中已验证 {len(active(ledger, args.package, sub))} 份，到期可清理 {len(due)} 份")
                for entry in due:
                    say(f"  {entry['name']}  {entry['size'] + entry['side_size']} 字节")
            elif args.mode == "adopt-preview":
                adopt_preview(args, remote, sub, ledger)
            else:
                adopt_one(args, remote, sub, ledger)


try:
    main()
except (RotationError, OSError, ValueError, json.JSONDecodeError) as exc:
    say(f"[FAIL] {exc}")
    sys.exit(1)
PY
