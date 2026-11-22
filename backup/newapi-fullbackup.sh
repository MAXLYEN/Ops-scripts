#!/usr/bin/env bash
# backup/newapi-fullbackup.sh — 从汇总机拉取 new-api 数据，生成一致性快照并加密上传
# VERSION: 2.1.0
# 2.1.0: 显式启用新轮转策略时复用公共入口，网盘各自独立处理，本地缓冲在 Google Drive 新包校验后推进。
# 2.0.1: 上传后的校验连 .sha256 一起比（原先只比包），.sha256 没传完整也算这个网盘没成功。
# 2.0.0: 按 2026-10 备份重新规划：本机目录 <BACKUP_LOCAL_ROOT>/newapi（默认 /box/backup/newapi），网盘 <BACKUP_CLOUD_ROOT>/newapi（默认 Backups/newapi），不再读 NEWAPI_BAK_DIR / NEWAPI_CLOUD_DIR；分级保留改为全留 3 天 → 每天到 30 天 → 每周到 90 天 → 每月（NEWAPI_KEEP_TIERS 可改）；频率改为每 6 小时（UTC 04:30 起，见 install-backup-cron）。
# 1.4.0: 历史数据只收表结构：one-api.db 的 quota_data 在落地机的快照副本上清空（NEWAPI_HISTORY_TABLES 可改，生产库不动）；调用明细 logs 是计费对账依据，照留。数据目录里的程序日志 logs/ 不进包。
# 1.3.0: 线路短时抖动时自动重试：SSH 握手超时、传到一半断开（ssh 退出码 255）隔 BACKUP_SSH_RETRY_WAIT 秒（默认 180）重试，最多 BACKUP_SSH_TRIES 次（默认 3），都失败才报失败；落地机上的命令自己报错不重试。落地机上被中断的拉取留下的旧暂存目录（超过 2 小时，里面是整库副本）下次清掉，中断时也尽量当场删掉。起因：前置机到落地机的线路在北京时间晚高峰丢包，2026-10-05 14:05 那轮传到一半断开。
# 1.2.0: 包里 RESTORE.md 的起容器改为从 container-inspect.json 生成命令（原先手写示例漏了原机另加的环境变量，如 STREAMING_TIMEOUT；真机演练发现），并写明后台要用正式域名登录、渠道测试失败怎么分辨。
# 1.1.0: 改为 GFS 分级保留（每小时一次时全留 2 天），防重入锁，包内新增 images.tsv（镜像 digest）。
# ENV-REQUIRED: NEWAPI_HOST NEWAPI_SSH_PORT NEWAPI_DATA_DIR BACKUP_PASS_FILE MAIL_TO
# 定时任务调用已安装的本地脚本；SQLite 使用在线备份生成一致性快照。

set -o pipefail
# 暂存区里是明文的 one-api.db（含上游渠道 Key）：解包期间目录还没收紧，
# 文件是 644。之后新建的目录一律 700、文件 600。
umask 077

# 公共库：分级保留。opsget -i 安装本脚本时会同步到同一版本。
# 先加载，下面本脚本自己的 log / warn / finish 等会覆盖库里的同名函数。
LIB_OK=0
# shellcheck disable=SC1091
{ . /usr/local/lib/ops-common.sh || . "$(dirname "$0")/../lib/common.sh"; } 2>/dev/null && LIB_OK=1

# 配置载入
ENV_FILE=/etc/ops-scripts/env.conf
[ -r "$ENV_FILE" ] && . "$ENV_FILE"

TS="$(date -u +%Y%m%d_%H%M%S)"
LOG="${NEWAPI_BACKUP_LOG:-/var/log/newapi-fullbackup.log}"
# 分级保留：每小时一次，全留期短一些；日 / 周档与 vw、xboard 共用
# 本机 <BACKUP_LOCAL_ROOT>/newapi、网盘 <BACKUP_CLOUD_ROOT>/newapi（与公共库 bk_local_dir / bk_cloud_dir 一致）
NEWAPI_BAK_DIR="${BACKUP_LOCAL_ROOT:-/box/backup}/newapi"
CLOUD_DIR="${BACKUP_CLOUD_ROOT:-Backups}/newapi"
# 分级保留：全留 / 每天一份 / 每周一份（天），之后每月一份到本机、网盘各自的上限
read -r KEEP_ALL_DAYS KEEP_DAILY_DAYS KEEP_WEEKLY_DAYS <<< "${NEWAPI_KEEP_TIERS:-3 30 90}"
LOCAL_KEEP_DAYS="${BACKUP_KEEP_LOCAL_DAYS:-180}"
CLOUD_KEEP_DAYS="${BACKUP_KEEP_CLOUD_DAYS:-400}"
RCLONE_REMOTES="${NEWAPI_RCLONE_REMOTES:-onedrive gdrive}"
CONTAINER="${NEWAPI_CONTAINER:-new-api}"
# one-api.db 里只收表结构、不收数据的历史表（空格分隔；写成空就全收）。logs 是计费对账依据，默认不在里面
NEWAPI_HIST="${NEWAPI_HISTORY_TABLES-quota_data audit_logs perf_metrics}"
NEWAPI_HIST_SQL="''"; for t in $NEWAPI_HIST; do
  [[ $t =~ ^[A-Za-z0-9_]+$ ]] && NEWAPI_HIST_SQL="$NEWAPI_HIST_SQL,'$t'"
done
ALERT_FALLBACK_FILE="${ALERT_FALLBACK_FILE:-/var/log/backup-alerts.log}"

WARN=0
FAIL=0

# 日志与告警
# 时间戳在调用时计算，不用启动时冻结的变量
log()  { printf '%s [INFO] %s\n' "$(date -u '+%F %T')" "$*" | tee -a "$LOG"; }
warn() { printf '%s [WARN] %s\n' "$(date -u '+%F %T')" "$*" | tee -a "$LOG"; WARN=$((WARN+1)); }
fail() { printf '%s [FAIL] %s\n' "$(date -u '+%F %T')" "$*" | tee -a "$LOG"; FAIL=$((FAIL+1)); }

# 心跳：成功 ping 根路径，失败 ping /fail，开始 ping /start
hb() {
  [ -z "${NEWAPI_HEARTBEAT_URL:-}" ] && return 0
  curl -fsS -m 10 --retry 2 "${NEWAPI_HEARTBEAT_URL}$1" >/dev/null 2>&1 || true
}

# webhook 的 JSON 要转义：正文是日志尾部，含引号、反斜杠或换行时原样拼进去
# JSON 就坏了，webhook 静默失败，告警只剩本地落盘那一份
json_esc() {
  printf '%s' "$1" | tr -d '\r' \
    | awk 'BEGIN{ORS=""} {gsub(/\\/,"\\\\"); gsub(/"/,"\\\""); gsub(/\t/,"\\t"); if (NR>1) print "\\n"; print}'
}

# 三次重试 + webhook 兜底 + 落盘兜底
send_mail() {
  local subject="$1" body="$2"
  if command -v msmtp >/dev/null 2>&1 && [ -n "${MAIL_TO:-}" ]; then
    for _ in 1 2 3; do
      printf 'To: %s\nSubject: %s\n\n%s\n' "$MAIL_TO" "$subject" "$body" \
        | msmtp -t 2>>"$LOG" && return 0
      sleep 20
    done
  fi
  if [ -n "${ALERT_WEBHOOK:-}" ]; then
    curl -fsS -m 15 -X POST "$ALERT_WEBHOOK" \
      -H 'Content-Type: application/json' \
      --data "{\"text\":\"$(json_esc "$subject"$'\n'"$body")\"}" \
      >/dev/null 2>&1 && return 0
  fi
  printf '%s %s\n%s\n---\n' "$(date -u '+%F %T')" "$subject" "$body" \
    >> "$ALERT_FALLBACK_FILE" 2>/dev/null
  return 1
}

finish() {
  local rc=$1
  if [ "$FAIL" -gt 0 ] || [ "$rc" -ne 0 ]; then
    hb /fail
    send_mail "[FAIL] new-api backup $TS" "$(tail -n 60 "$LOG")"
    log "结束：FAIL=$FAIL WARN=$WARN 传入码=$rc 实际退出码=1"
    exit 1
  elif [ "$WARN" -gt 0 ]; then
    hb /fail
    send_mail "[WARN] new-api backup $TS" "$(tail -n 60 "$LOG")"
    log "结束：WARN=$WARN"
    exit 0
  else
    hb ""
    log "结束：正常"
    exit 0
  fi
}

require_env() {
  local k v
  for k in "$@"; do
    eval "v=\${$k:-}"
    [ -z "$v" ] && { fail "env.conf 缺少必填项 $k"; finish 1; }
  done
}

# 防重入：每小时一次，上一轮若因上传慢还没结束，两轮会同时清理同一批包。
# 撞上就直接退出、不报心跳：偶尔一次无妨，一直撞上时由心跳监控发现「没按时完成」。
mkdir -p /run/lock
exec 9>/run/lock/newapi-fullbackup.lock || { fail "无法创建锁文件 /run/lock/newapi-fullbackup.lock"; finish 1; }
flock -n 9 || { log "上一轮备份还在运行，本次跳过"; exit 0; }

hb /start
log "===== new-api 备份开始 $TS ====="
[ "$LIB_OK" -eq 1 ] && declare -F bk_gfs_select >/dev/null \
  || { fail "公共库缺失或版本过旧（需要 1.2.0 起，含 bk_* 函数），先运行 opsget -u"; finish 1; }

require_env NEWAPI_HOST NEWAPI_SSH_PORT NEWAPI_DATA_DIR BACKUP_PASS_FILE MAIL_TO

# 预检
for c in 7z rclone ssh tar sha256sum; do
  command -v "$c" >/dev/null 2>&1 || { fail "本机缺少命令：$c"; finish 1; }
done

[ -r "$BACKUP_PASS_FILE" ] || { fail "读不到密码文件 $BACKUP_PASS_FILE"; finish 1; }
PASS="$(tr -d '\r\n' < "$BACKUP_PASS_FILE")"
[ "${#PASS}" -ge 16 ] || { fail "备份密码长度不足 16 位"; finish 1; }

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=30)
# 线路短时抖动（晚高峰丢包）时 SSH 会握手超时或传到一半断开，ssh 退出码是 255：隔一会儿重试，
# 都失败才算失败。落地机上的命令自己报错（退出码不是 255）不是线路问题，不重试
SSH_TRIES="${BACKUP_SSH_TRIES:-3}"
SSH_WAIT="${BACKUP_SSH_RETRY_WAIT:-180}"
ssh_retry() {  # ssh_retry <说明> <命令...>：命令返回 255 时等 SSH_WAIT 秒再试，最多 SSH_TRIES 次
  local what=$1 i=1 rc
  shift
  while :; do
    "$@"; rc=$?
    [ "$rc" -eq 255 ] || return "$rc"
    [ "$i" -lt "$SSH_TRIES" ] || return 255
    log "${what}：连接中断或超时（第 ${i}/${SSH_TRIES} 次），${SSH_WAIT} 秒后重试"
    sleep "$SSH_WAIT"; i=$((i + 1))
  done
}
probe() { ssh -n "${SSH_OPTS[@]}" -p "$NEWAPI_SSH_PORT" "root@$NEWAPI_HOST" true 2>>"$LOG"; }
ssh_retry "SSH 连接" probe \
  || { fail "SSH 连不上 $NEWAPI_HOST:$NEWAPI_SSH_PORT（试了 $SSH_TRIES 次）"; finish 1; }
log "落地机 SSH 可达"

mkdir -p "$NEWAPI_BAK_DIR" || { fail "建不了 $NEWAPI_BAK_DIR"; finish 1; }
STAGE="$NEWAPI_BAK_DIR/.staging_$TS"
mkdir -p "$STAGE/payload" || { fail "建不了暂存目录"; finish 1; }

cleanup() { rm -rf "$STAGE"; }
trap cleanup EXIT

# 在落地机生成一致性快照并流式拉回
log "在落地机生成 SQLite 一致性快照并打包"

REMOTE_SNAP=$(cat <<REMOTE_EOF
set -o pipefail
# 上次连接中途断开时，落地机上的临时目录可能没来得及删（里面是整库副本，落地机盘小）
find /tmp -maxdepth 1 -name 'newapi-snap-*' -mmin +120 -exec rm -rf {} + 2>/dev/null
D="\$(mktemp -d /tmp/newapi-snap-XXXXXX)" || exit 1
trap 'rm -rf "\$D"' EXIT
trap 'exit 1' HUP TERM PIPE   # 连接断开：走 EXIT 删临时目录
SRC="${NEWAPI_DATA_DIR}"

# SQLite 在线备份：不停容器，自动合并 WAL
if [ -f "\$SRC/one-api.db" ]; then
  python3 - "\$SRC/one-api.db" "\$D/one-api.db" <<'PY' || exit 1
import sqlite3, sys
src = sqlite3.connect("file:%s?mode=ro" % sys.argv[1], uri=True)
dst = sqlite3.connect(sys.argv[2])
with dst:
    src.backup(dst)
src.close()
# 历史统计只留表结构：在副本上清空，生产库不动。quota_data 是按 logs 汇总的按小时用量，能重算；
# logs（调用明细）是计费对账的依据，照留
for (t,) in dst.execute("SELECT name FROM sqlite_master WHERE type='table' AND name IN (${NEWAPI_HIST_SQL})").fetchall():
    with dst:
        dst.execute('DELETE FROM "%s"' % t)
    print("HIST %s" % t, file=sys.stderr)
dst.execute("VACUUM")
dst.close()
PY
else
  echo "落地机上找不到 \$SRC/one-api.db" >&2
  exit 1
fi

# 其余数据目录内容（排除 db 本体与 WAL/SHM，它们已由快照覆盖；logs/ 是程序日志，历史，不收）
if command -v rsync >/dev/null 2>&1; then
  rsync -a --exclude 'one-api.db' --exclude 'one-api.db-wal' --exclude 'one-api.db-shm' --exclude '/logs' \
    "\$SRC/" "\$D/data-rest/" 2>/dev/null || true
else
  mkdir -p "\$D/data-rest"
  (cd "\$SRC" && tar cf - --exclude='one-api.db' --exclude='one-api.db-wal' \
      --exclude='one-api.db-shm' --exclude='./logs' .) | (cd "\$D/data-rest" && tar xf -) 2>/dev/null || true
fi

# 容器还原线索：镜像 tag、完整 inspect、端口与挂载
mkdir -p "\$D/system"
docker inspect ${CONTAINER} > "\$D/system/container-inspect.json" 2>/dev/null || true
docker inspect --format '{{.Config.Image}}' ${CONTAINER} > "\$D/system/image-tag.txt" 2>/dev/null || true
docker ps -a --filter name=${CONTAINER} --format '{{.Names}}\t{{.Image}}\t{{.Status}}' \
  > "\$D/system/container-ps.txt" 2>/dev/null || true
uname -a > "\$D/system/uname.txt" 2>/dev/null || true
(. /etc/os-release 2>/dev/null && echo "\$PRETTY_NAME") > "\$D/system/os-release.txt" 2>/dev/null || true
df -h "\$SRC" > "\$D/system/df.txt" 2>/dev/null || true
# 镜像 digest：还原时按 digest 拉，不按可能已漂移的标签
{
  printf '# container\timage\trepo_digest\n'
  img=\$(docker inspect -f '{{.Config.Image}}' ${CONTAINER} 2>/dev/null)
  id=\$(docker inspect -f '{{.Image}}' ${CONTAINER} 2>/dev/null)
  dig=\$(docker image inspect -f '{{if .RepoDigests}}{{index .RepoDigests 0}}{{end}}' "\$id" 2>/dev/null)
  printf '%s\t%s\t%s\n' ${CONTAINER} "\${img:--}" "\${dig:--}"
} > "\$D/images.tsv"

tar czf - -C "\$D" . || exit 1
rm -rf "\$D"
REMOTE_EOF
)

pull_snap() {  # 每次重新拉：上一次断在半路的不要
  local st
  rm -rf "$STAGE/payload"; mkdir -p "$STAGE/payload" || return 1
  printf '%s' "$REMOTE_SNAP" \
    | ssh "${SSH_OPTS[@]}" -p "$NEWAPI_SSH_PORT" "root@$NEWAPI_HOST" "bash -s" 2>>"$LOG" \
    | tar xzf - -C "$STAGE/payload" 2>>"$LOG"
  st=("${PIPESTATUS[@]}")
  [ "${st[1]}" -eq 255 ] && return 255
  [ "${st[1]}" -eq 0 ] && [ "${st[2]}" -eq 0 ]
}
ssh_retry "拉取快照" pull_snap; rc=$?
if [ "$rc" -ne 0 ]; then
  if [ "$rc" -eq 255 ]; then fail "快照生成或传输失败（试了 $SSH_TRIES 次，每次的原因见上）"
  else fail "快照生成或传输失败"; fi
  finish 1
fi

[ -s "$STAGE/payload/one-api.db" ] || { fail "拉回的快照为空"; finish 1; }
DBSIZE=$(stat -c %s "$STAGE/payload/one-api.db")
log "快照到手：one-api.db ${DBSIZE} 字节"
[ -z "$NEWAPI_HIST" ] || log "历史表只收结构（数据在副本上清空，生产库不动）：$NEWAPI_HIST；程序日志 logs/ 不收"

# 快照完整性自检
if command -v sqlite3 >/dev/null 2>&1; then
  R=$(sqlite3 "$STAGE/payload/one-api.db" 'PRAGMA integrity_check;' 2>>"$LOG")
  [ "$R" = "ok" ] && log "SQLite integrity_check: ok" || warn "SQLite integrity_check 返回：$R"
elif command -v python3 >/dev/null 2>&1; then
  R=$(python3 -c "
import sqlite3,sys
c=sqlite3.connect(sys.argv[1])
print(c.execute('PRAGMA integrity_check').fetchone()[0])" "$STAGE/payload/one-api.db" 2>>"$LOG")
  [ "$R" = "ok" ] && log "SQLite integrity_check: ok" || warn "SQLite integrity_check 返回：$R"
else
  warn "本机无 sqlite3/python3，跳过完整性校验"
fi

# 记录配置项数量作为内容抽样（不打印任何值）
if command -v python3 >/dev/null 2>&1; then
  N=$(python3 -c "
import sqlite3,sys
c=sqlite3.connect(sys.argv[1])
try: print(c.execute('SELECT COUNT(*) FROM options').fetchone()[0])
except Exception: print('?')" "$STAGE/payload/one-api.db" 2>/dev/null)
  log "options 表条目数：$N"
fi

# 清单与还原说明
{
  echo "new-api backup manifest"
  echo "打包时间(UTC): $(date -u '+%F %T')"
  echo "落地机: $NEWAPI_HOST:$NEWAPI_SSH_PORT"
  echo "数据目录: $NEWAPI_DATA_DIR"
  echo "容器名: $CONTAINER"
  echo "镜像: $(cat "$STAGE/payload/system/image-tag.txt" 2>/dev/null || echo 未知)"
  echo "只收表结构的历史表: ${NEWAPI_HIST:-无}（恢复后从零开始记）；程序日志 logs/ 不收"
  echo "---- 文件清单 ----"
  (cd "$STAGE/payload" && find . -type f -printf '%10s  %p\n' | sort -k2)
} > "$STAGE/payload/manifest.txt"

# heredoc 加引号：避免 $ 被展开；需替换处用 {{占位符}}，生成后再 sed
cat > "$STAGE/payload/RESTORE.md" <<'RESTORE_EOF'
# new-api 恢复步骤

## 前置
新机需要 docker。数据目录默认 `{{DATA_DIR}}`，容器名 `{{CONTAINER}}`。

## 1. 解包
```bash
7z x newapi_<时间戳>.7z -p'<备份密码>'
```

## 2. 还原数据目录
```bash
mkdir -p {{DATA_DIR}}
cp one-api.db {{DATA_DIR}}/one-api.db
# data-rest 里是数据目录的其余内容（程序日志 logs/ 不在包里），按需复制
cp -a data-rest/. {{DATA_DIR}}/ 2>/dev/null || true
```

**注意**：不要把 `one-api.db-wal` / `one-api.db-shm` 一起放回去。快照已经合并过 WAL，
放回旧的 WAL 文件会让 SQLite 拿到不一致的状态。包里本来就没有这两个文件。

## 3. 起容器
**照原容器的参数起**：镜像 tag 在 `system/image-tag.txt`，环境变量、端口、挂载、重启策略在
`system/container-inspect.json`。在解包目录里用下面这段从 inspect 生成启动命令，不会漏掉原机另加的
环境变量（例如 `STREAMING_TIMEOUT`；手写命令漏过，真机演练里发现）：

```bash
python3 - > run-newapi.sh <<'PY'
import json, shlex
c = json.load(open("system/container-inspect.json"))
c = c[0] if isinstance(c, list) else c
hc = c["HostConfig"]
a = ["docker", "run", "-d", "--name", c["Name"].lstrip("/"),
     "--restart", (hc.get("RestartPolicy") or {}).get("Name") or "always"]
for port, binds in (hc.get("PortBindings") or {}).items():
    for b in binds or []:
        a += ["-p", ((b.get("HostIp") or "") + ":" if b.get("HostIp") else "") + b["HostPort"] + ":" + port.split("/")[0]]
for e in c["Config"].get("Env") or []:
    if not e.startswith("PATH="):
        a += ["-e", e]
for m in c.get("Mounts") or []:
    if m.get("Type") == "bind":
        a += ["-v", m["Source"] + ":" + m["Destination"]]
a.append(open("system/image-tag.txt").read().strip())
print(" ".join(shlex.quote(x) for x in a))
PY
cat run-newapi.sh     # 核对：镜像是具体版本（不是 latest），端口只绑 127.0.0.1；环境变量里可能有密钥，别贴给别人
bash run-newapi.sh
```

原机的命令大致是 `docker run -d --name {{CONTAINER}} --restart always -p 127.0.0.1:3000:3000 -e TZ=UTC -v {{DATA_DIR}}:/data calciumion/new-api:<版本>`，
另加原机设过的环境变量。**锁死具体版本号，不要用 :latest** —— 版本漂移后 migration 可能不可逆。

## 4. 自检
```bash
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3000/
```
返回 200 即容器正常。

## 5. 换机时必须同步改的地方
如果落地机 IP 变了：

1. 前置机的 SSH 隧道 systemd 单元 `/etc/systemd/system/newapi-tunnel.service`
   里的目标 IP 和端口，改完 `systemctl daemon-reload && systemctl restart newapi-tunnel`
2. `env.conf` 里的 `NEWAPI_HOST` / `NEWAPI_SSH_PORT`
3. 确认新机能直连官方 API（不在被拒地区），判据是无 Key 请求
   `https://api.openai.com/v1/models` 返回 401 而不是 403

如果对外域名变了：

1. 后台「系统信息 → 服务器地址」
2. 「身份验证 → 通行密钥认证」里的主域名与允许网站，**旧 passkey 会失效**，
   需要重新注册；动手前先确认密码登录可用，否则会把自己锁在外面
3. 前置机 nginx 的 vhost 与证书
4. Turnstile 站点的 Hostname

## 6. 恢复后要自己核对的
- **后台要用正式域名登录**：人机验证（Turnstile）和通行密钥都绑定了域名，用 `IP:3000` 或 `127.0.0.1:3000`
  打开登不上；前置机的隧道和 nginx 接好后按正式域名（https）登录，或经 SSH 通道让浏览器把正式域名解析到本机
- 渠道里的上游 Key 是否还在（加密存于 DB，跟包一起恢复）：管理员在「渠道」逐个点「测试」。失败的分清
  「地区不支持」（换上游支持的地区）和「key 绑了来源 IP」（去厂商控制台加新落地机的 IP）
- 令牌是否还有效
- 额度与速率限制设置
RESTORE_EOF

sed -i -e "s|{{DATA_DIR}}|${NEWAPI_DATA_DIR}|g" \
       -e "s|{{CONTAINER}}|${CONTAINER}|g" \
       "$STAGE/payload/RESTORE.md"

# env.conf 的结构副本（只留键名与非敏感值，供还原时对照）
if [ -r "$ENV_FILE" ]; then
  grep -vE '(PASS|SECRET|TOKEN|KEY|HEARTBEAT|WEBHOOK)' "$ENV_FILE" \
    > "$STAGE/payload/system/env.conf.sample" 2>/dev/null || true
fi

# 打包
ARCHIVE="$NEWAPI_BAK_DIR/newapi_${TS}.7z"
log "打包为 $ARCHIVE"
if ! 7z a -t7z -m0=lzma2 -mx=5 -mhe=on -p"$PASS" "$ARCHIVE" "$STAGE/payload/"* \
     >>"$LOG" 2>&1; then
  fail "7z 打包失败"
  finish 1
fi

# -mhe=on 的包在管道里不喂 stdin 会挂住
if ! 7z t -p"$PASS" "$ARCHIVE" < /dev/null >>"$LOG" 2>&1; then
  fail "7z 自检未通过，包可能损坏"
  finish 1
fi
PKGSIZE=$(stat -c %s "$ARCHIVE")
log "打包完成并自检通过，体积 ${PKGSIZE} 字节"

# 校验和旁注：避开 SHA256SUMS 自引用
( cd "$NEWAPI_BAK_DIR" && sha256sum "$(basename "$ARCHIVE")" > "$(basename "$ARCHIVE").sha256" )
log "已生成 .sha256 旁注文件"

# 上传
if [ "${BACKUP_ROTATION_ENABLED:-0}" = 1 ]; then
  UPLOADED="按轮转结果"
  bk_rotation_run "$ARCHIVE" newapi "$NEWAPI_BAK_DIR" "$RCLONE_REMOTES" \
    || fail "新轮转：有网盘未完成；已成功的网盘和本机按各自结果处理"
else
UPLOADED=0
for R in $RCLONE_REMOTES; do
  log "上传到 ${R}:${CLOUD_DIR}"
  if rclone copy "$ARCHIVE" "${R}:${CLOUD_DIR}/" >>"$LOG" 2>&1 \
     && rclone copy "${ARCHIVE}.sha256" "${R}:${CLOUD_DIR}/" >>"$LOG" 2>&1; then
    # Google Drive 元数据有延迟，立刻 check 会误报
    sleep 10
    if rclone check "$NEWAPI_BAK_DIR" "${R}:${CLOUD_DIR}" \
         --include "$(basename "$ARCHIVE")" --include "$(basename "$ARCHIVE").sha256" >>"$LOG" 2>&1; then
      log "${R} 校验通过"
      UPLOADED=$((UPLOADED+1))
    else
      warn "${R} 上传后校验失败"
    fi
  else
    warn "${R} 上传失败"
  fi
done
[ "$UPLOADED" -eq 0 ] && fail "所有云端目标都没上传成功"

# 分级保留（GFS，按文件名里的时间戳）。有任何远端没传成功就一个都不删：
# 这时旧包可能是某个远端上唯一完好的那份。
read -r -a REMOTE_LIST <<< "$RCLONE_REMOTES"
NREMOTES=${#REMOTE_LIST[@]}
if [ "$FAIL" -gt 0 ] || [ "$UPLOADED" -lt "$NREMOTES" ]; then
  log "本次有失败（成功上传 ${UPLOADED}/${NREMOTES}），跳过清理"
else
  log "分级保留：全留 ${KEEP_ALL_DAYS} 天，每天一份至 ${KEEP_DAILY_DAYS} 天，每周一份至 ${KEEP_WEEKLY_DAYS} 天，每月一份至上限"
  bk_prune_local "$NEWAPI_BAK_DIR" newapi "$KEEP_ALL_DAYS" "$KEEP_DAILY_DAYS" "$KEEP_WEEKLY_DAYS" "$LOCAL_KEEP_DAYS"
  for R in $RCLONE_REMOTES; do
    bk_prune_remote "${R}:${CLOUD_DIR}" newapi "$KEEP_ALL_DAYS" "$KEEP_DAILY_DAYS" "$KEEP_WEEKLY_DAYS" "$CLOUD_KEEP_DAYS"
  done
fi
fi

log "汇总：包体 ${PKGSIZE} 字节，上传 ${UPLOADED}，WARN=${WARN} FAIL=${FAIL}"
finish 0
