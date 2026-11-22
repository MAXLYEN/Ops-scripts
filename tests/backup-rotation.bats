#!/usr/bin/env bats
# tests/backup-rotation.bats — 轮转配额、上传、接管及故障恢复

setup() {
  export ROT_TEST_DIR
  ROT_TEST_DIR=$(mktemp -d)
  mkdir -p "$ROT_TEST_DIR/bin" "$ROT_TEST_DIR/cloud/onedrive/Backups/vault" \
    "$ROT_TEST_DIR/cloud/gdrive/Backups/vault" "$ROT_TEST_DIR/local"
  cp /src/tests/fake-rclone.py "$ROT_TEST_DIR/bin/rclone"
  chmod +x "$ROT_TEST_DIR/bin/rclone"
  export PATH="$ROT_TEST_DIR/bin:$PATH"
  export FAKE_RCLONE_ROOT="$ROT_TEST_DIR/cloud"
  export BACKUP_ROTATION_ENV_FILE="$ROT_TEST_DIR/missing.conf"
  export BACKUP_ROTATION_STATE_DIR="$ROT_TEST_DIR/state"
  export BACKUP_ROTATION_LOCK_DIR="$ROT_TEST_DIR/lock"
  export BACKUP_ROTATION_ONEDRIVE_REMOTE=onedrive
  export BACKUP_ROTATION_GDRIVE_REMOTE=gdrive
  export BACKUP_ROTATION_ENABLED=1
  export BACKUP_ROTATION_PERMANENT_DELETE=1
  export BACKUP_ROTATION_SETTLE=0
  unset FAKE_RCLONE_FAIL FAKE_DENY_ONEDRIVE_CAT FAKE_BASE_USED_ONEDRIVE \
    FAKE_BASE_USED_GDRIVE FAKE_GDRIVE_OTHER FAKE_DELETE_LOG
}

teardown() { rm -rf -- "$ROT_TEST_DIR"; }

make_pair() {
  local name=$1 dir=${2:-$ROT_TEST_DIR/local}
  printf 'valid backup contents: %s\n' "$name" > "$dir/$name"
  (cd "$dir" && sha256sum "$name" > "$name.sha256")
}

rotate() { bash /src/ops/backup-rotate.sh "$@"; }

@test "两个网盘独立上传，OneDrive 读取被拒也不影响校验" {
  local name=vault_20261120_010000.7z
  make_pair "$name"
  export FAKE_DENY_ONEDRIVE_CAT=1
  run rotate run --package vault --archive "$ROT_TEST_DIR/local/$name" \
    --local-dir "$ROT_TEST_DIR/local" --remotes 'onedrive gdrive'
  [ "$status" -eq 0 ]
  [ -f "$ROT_TEST_DIR/cloud/onedrive/Backups/vault/$name" ]
  [ -f "$ROT_TEST_DIR/cloud/gdrive/Backups/vault/$name.sha256" ]
  run rotate preview --package vault --remote onedrive
  [ "$status" -eq 0 ]
  [[ "$output" == *'已验证 1 份'* ]]
}

@test "一个网盘失败不阻断另一个，失败时本地保留完整包" {
  local name=vault_20261120_020000.7z
  make_pair "$name"
  export FAKE_RCLONE_FAIL=copyto:onedrive
  run rotate run --package vault --archive "$ROT_TEST_DIR/local/$name" \
    --local-dir "$ROT_TEST_DIR/local" --remotes 'onedrive gdrive'
  [ "$status" -eq 1 ]
  [ -f "$ROT_TEST_DIR/cloud/gdrive/Backups/vault/$name" ]
  [ -f "$ROT_TEST_DIR/local/$name.sha256" ]
  unset FAKE_RCLONE_FAIL
  run rotate run --package vault --archive "$ROT_TEST_DIR/local/$name" \
    --remotes onedrive
  [ "$status" -eq 0 ]
}

@test "未登记的同名远端文件和无旁注文件都不覆盖也不删除" {
  local name=vault_20261120_030000.7z
  make_pair "$name"
  printf 'foreign' > "$ROT_TEST_DIR/cloud/onedrive/Backups/vault/$name"
  run rotate run --package vault --archive "$ROT_TEST_DIR/local/$name" --remotes onedrive
  [ "$status" -eq 1 ]
  [ "$(cat "$ROT_TEST_DIR/cloud/onedrive/Backups/vault/$name")" = foreign ]
  [ ! -f "$ROT_TEST_DIR/cloud/onedrive/Backups/vault/$name.sha256" ]
}

@test "接管预览只读，实际接管以完整字节和双盘元数据核验" {
  local name=vault_20260801_010000.7z
  make_pair "$name"
  cp "$ROT_TEST_DIR/local/$name"* "$ROT_TEST_DIR/cloud/onedrive/Backups/vault/"
  cp "$ROT_TEST_DIR/local/$name"* "$ROT_TEST_DIR/cloud/gdrive/Backups/vault/"
  export FAKE_DENY_ONEDRIVE_CAT=1
  run rotate adopt-preview --package vault --remote onedrive --local-dir "$ROT_TEST_DIR/local"
  [ "$status" -eq 0 ]
  [[ "$output" == *'候选 1 份'* ]]
  [ ! -d "$ROT_TEST_DIR/state" ] || [ -z "$(find "$ROT_TEST_DIR/state" -name '*.json' -print)" ]
  run rotate adopt --package vault --remote onedrive --name "$name" --local-dir "$ROT_TEST_DIR/local"
  [ "$status" -eq 0 ]
  run rotate preview --package vault --remote onedrive
  [ "$status" -eq 0 ]
  [[ "$output" == *'已验证 1 份'* ]]
}

@test "配额不足时只清理台账内到期的成对文件，留出 OneDrive 底线" {
  local old=vault_20260701_010000.7z retained=vault_20260702_010000.7z new=vault_20261120_040000.7z
  make_pair "$old"
  cp "$ROT_TEST_DIR/local/$old"* "$ROT_TEST_DIR/cloud/onedrive/Backups/vault/"
  run rotate adopt --package vault --remote onedrive --name "$old" --local-dir "$ROT_TEST_DIR/local"
  [ "$status" -eq 0 ]
  make_pair "$retained"
  cp "$ROT_TEST_DIR/local/$retained"* "$ROT_TEST_DIR/cloud/onedrive/Backups/vault/"
  run rotate adopt --package vault --remote onedrive --name "$retained" --local-dir "$ROT_TEST_DIR/local"
  [ "$status" -eq 0 ]
  make_pair "$new"
  printf 'foreign' > "$ROT_TEST_DIR/cloud/onedrive/Backups/vault/unowned.7z"
  export FAKE_BASE_USED_ONEDRIVE=$((5*1024*1024*1024-1300*1024*1024))
  export FAKE_BILLING_PER_ARCHIVE_ONEDRIVE=$((200*1024*1024))
  export FAKE_DELETE_LOG="$ROT_TEST_DIR/deleted.log"
  run rotate run --package vault --archive "$ROT_TEST_DIR/local/$new" --remotes onedrive
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ ! -e "$ROT_TEST_DIR/cloud/onedrive/Backups/vault/$old" ]
  [ ! -e "$ROT_TEST_DIR/cloud/onedrive/Backups/vault/$old.sha256" ]
  [ -f "$ROT_TEST_DIR/cloud/onedrive/Backups/vault/$retained" ]
  [ -f "$ROT_TEST_DIR/cloud/onedrive/Backups/vault/unowned.7z" ]
  [ "$(wc -l < "$ROT_TEST_DIR/deleted.log")" -eq 2 ]
}

@test "Google Drive 的 Other 计入用量，回收站单独报告" {
  export FAKE_BASE_USED_GDRIVE=$((13*1024*1024*1024))
  export FAKE_GDRIVE_OTHER=$((1024*1024*1024))
  export FAKE_TRASHED_GDRIVE=$((3*1024*1024*1024))
  run rotate preview --package vault --remote gdrive
  [ "$status" -eq 0 ]
  [[ "$output" == *'1073741824 字节'* ]]
  [[ "$output" == *'回收站 3221225472 字节'* ]]
}

@test "面板自动包各盘留 3 份，本地任务、原包与工作目录留 4 份" {
  local i ts name raw tasks='['
  for i in 1 2 3 4 5; do
    ts=$((1700000000+i))
    name="panel_${ts}_backup.7z"
    raw="panel_${ts}_backup.tar.gz"
    make_pair "$name"
    make_pair "$raw"
    mkdir -p "$ROT_TEST_DIR/local/${ts}_backup"
    [ "$i" -eq 1 ] || tasks+=','
    tasks+="{\"timestamp\":\"$ts\",\"backup_name\":\"自动备份-$ts\"}"
    printf '%s]\n' "$tasks" > "$ROT_TEST_DIR/local/backup_task.json"
    run rotate run --package panel --archive "$ROT_TEST_DIR/local/$name" \
      --local-dir "$ROT_TEST_DIR/local" --panel-tasks "$ROT_TEST_DIR/local/backup_task.json" \
      --remotes 'onedrive gdrive'
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  done
  [ ! -e "$ROT_TEST_DIR/local/panel_1700000001_backup.tar.gz" ]
  [ ! -d "$ROT_TEST_DIR/local/1700000001_backup" ]
  [ -f "$ROT_TEST_DIR/local/panel_1700000002_backup.tar.gz" ]
  [ "$(find "$ROT_TEST_DIR/cloud/onedrive/Backups/panel" -name '*.7z' | wc -l)" -eq 3 ]
  [ "$(find "$ROT_TEST_DIR/cloud/gdrive/Backups/panel" -name '*.7z' | wc -l)" -eq 3 ]
  [ "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$ROT_TEST_DIR/local/backup_task.json")" -eq 4 ]
}

@test "包已删而台账未落盘时，下轮只补删已核验旁注" {
  local old=vault_20260801_010000.7z new=vault_20261120_050000.7z
  make_pair "$old"
  cp "$ROT_TEST_DIR/local/$old"* "$ROT_TEST_DIR/cloud/onedrive/Backups/vault/"
  run rotate adopt --package vault --remote onedrive --name "$old" --local-dir "$ROT_TEST_DIR/local"
  [ "$status" -eq 0 ]
  python3 - "$ROT_TEST_DIR/state" <<'PY'
import json
from pathlib import Path
import sys
p = next(Path(sys.argv[1]).glob('*.json'))
v = json.loads(p.read_text())
v['entries'][0]['status'] = 'archive_deleted'
p.write_text(json.dumps(v))
PY
  rm "$ROT_TEST_DIR/cloud/onedrive/Backups/vault/$old"
  make_pair "$new"
  run rotate run --package vault --archive "$ROT_TEST_DIR/local/$new" --remotes onedrive
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ ! -e "$ROT_TEST_DIR/cloud/onedrive/Backups/vault/$old.sha256" ]
  [ -f "$ROT_TEST_DIR/cloud/onedrive/Backups/vault/$new" ]
}

@test "面板本地清理中断后按 root 标记续清并更新任务记录" {
  local i ts name tasks='['
  for i in 1 2 3 4 5; do
    ts=$((1700000000+i))
    name="panel_${ts}_backup.tar.gz"
    make_pair "$name"
    mkdir -p "$ROT_TEST_DIR/local/${ts}_backup"
    [ "$i" -eq 1 ] || tasks+=','
    tasks+="{\"timestamp\":\"$ts\",\"backup_name\":\"自动备份-$ts\"}"
  done
  printf '%s]\n' "$tasks" > "$ROT_TEST_DIR/local/backup_task.json"
  mkdir -p "$ROT_TEST_DIR/state"
  chmod 700 "$ROT_TEST_DIR/state"
  python3 - "$ROT_TEST_DIR" <<'PY'
import json
from pathlib import Path
import sys
base = Path(sys.argv[1])
directory = base / 'local'
(base / 'state/panel-local-cleanup.json').write_text(json.dumps({
    'timestamp': '1700000001', 'name': 'panel_1700000001_backup.tar.gz',
    'directory': str(directory), 'tasks': str(directory / 'backup_task.json')}))
(base / 'state/panel-local-cleanup.json').chmod(0o600)
PY
  rm "$ROT_TEST_DIR/local/panel_1700000001_backup.tar.gz"
  make_pair panel_1700000005_backup.7z
  run rotate run --package panel --archive "$ROT_TEST_DIR/local/panel_1700000005_backup.7z" \
    --local-dir "$ROT_TEST_DIR/local" --panel-tasks "$ROT_TEST_DIR/local/backup_task.json" --remotes gdrive
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ ! -e "$ROT_TEST_DIR/state/panel-local-cleanup.json" ]
  [ ! -e "$ROT_TEST_DIR/local/panel_1700000001_backup.tar.gz.sha256" ]
  [ ! -d "$ROT_TEST_DIR/local/1700000001_backup" ]
  [ "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$ROT_TEST_DIR/local/backup_task.json")" -eq 4 ]
}

@test "旧 Google Drive 包与本机同大小却不同字节时拒绝接管" {
  local name=vault_20260802_010000.7z remote="$ROT_TEST_DIR/cloud/gdrive/Backups/vault"
  make_pair "$name"
  cp "$ROT_TEST_DIR/local/$name"* "$remote/"
  python3 - "$remote/$name" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])
data = p.read_bytes()
p.write_bytes(bytes([data[0] ^ 1]) + data[1:])
PY
  run rotate adopt --package vault --remote gdrive --name "$name" --local-dir "$ROT_TEST_DIR/local"
  [ "$status" -eq 1 ]
  [[ "$output" == *'SHA-256 与已核验来源不符'* ]]
  [ -z "$(find "$ROT_TEST_DIR/state" -name '*.json' -print)" ]
}
