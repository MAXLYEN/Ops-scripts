#!/usr/bin/env bats
# tests/restore.bats — 真跑 migrate/restore-from-backup 与 ops/install-backup-cron（不是桩）。
# 包按 backup/ 脚本的布局现场打出来、真的 7z 加密；MySQL 换成记录语句的假实现，
# docker / nginx / systemd 不在容器里，恢复一律带 --no-start。
# 能证明：解包校验、两种布局的翻译、冲突拦截、幂等重跑、账号 host、镜像锁版本、env 合并、
# crontab 合并与统一时间表、演练清理。证明不了：真实 MySQL 导入、容器启动、nginx、宝塔、systemd。

load helpers
load fake-pg

setup_file() { mock_build; http_start; }
teardown_file() { http_stop; }

R=/tmp/dr                         # 恢复的目标都在这下面
PASSF=/root/bp
FDB=/tmp/fakedb
export DR_ROOT=$R/stage

setup() {
  reset_host
  rm -rf "$R" "$FDB" /tmp/pkgsrc /tmp/pkgs /root/ops-backups /root/.ssh /root/.ssh.bak.* /root/.my.cnf* /root/deploy \
         /usr/local/sbin/ops-drill-egress /etc/systemd/system/ops-drill-egress.service /tmp/ipt.rules \
         /tmp/docker.calls /tmp/docker.down-fails /tmp/docker.ext /tmp/docker.nets /tmp/docker.creates /tmp/docker.running /tmp/nginx.calls /tmp/fakepg
  mkdir -p /tmp/pkgs "$R/vhost"
  printf 'correct-horse-battery-staple-01\n' > "$PASSF"; chmod 600 "$PASSF"
  touch /root/.my.cnf
  env_conf \
    "BACKUP_PASS_FILE=$PASSF" "DB_CLIENT_HOST='172.%'" "DOCKER_CIDR=172.16.0.0/12" \
    "MYSQL_DEFAULTS_FILE=/root/.my.cnf" "PANEL_VHOST_DIR=$R/vhost" "PANEL_CERT_DIR=$R/cert" \
    "SVC_VW_DIR=$R/opt/vaultwarden" 'SVC_KOMARI_DATA=""' "BACKUP_DEPS='p7zip-full sqlite3'"
  fake_mysql
  # 恢复会检查 rclone 版本，缺了或太旧就去官网下载；测试里放一个版本够新的假 rclone（ensure_rclone 另见 rclone.bats）
  printf '#!/bin/sh\necho "rclone v9.9.9"\n' > /usr/local/bin/rclone; chmod 755 /usr/local/bin/rclone
  # xboard 骨架要从 GitHub 拉；测试里不联网，让它确定地失败
  printf '#!/bin/sh\nexit 1\n' > /usr/local/bin/git; chmod 755 /usr/local/bin/git
}

env_conf() {
  mkdir -p /etc/ops-scripts
  printf '%s\n' "$@" > /etc/ops-scripts/env.conf
  chmod 600 /etc/ops-scripts/env.conf
}

# 假 MySQL：库是 $FDB/db/<库>/（tables 记表数），账号是 $FDB/user/<账号>@<host>，语句都记进 $FDB/log
fake_mysql() {
  cat > /usr/local/bin/mysql <<'SH'
#!/usr/bin/env bash
D=/tmp/fakedb; mkdir -p "$D/db" "$D/user"
q="" db="" prev=""
for a in "$@"; do
  if [ "$prev" = -e ]; then q=$a
  else case "$a" in -e|-N|-B|--defaults-file=*) ;; *) db=$a ;; esac; fi
  prev=$a
done
if [ -z "$q" ]; then
  in=$(cat)
  if [ -n "$db" ]; then
    mkdir -p "$D/db/$db"; printf '%s\n' "$in" > "$D/db/$db/import.sql"   # 导入的 SQL 原文，用例据此看表与数据
    echo "$(grep -c '^CREATE TABLE' <<<"$in")" > "$D/db/$db/tables"; echo "IMPORT $db" >> "$D/log"; exit 0
  fi
  q=$in
fi
printf '%s\n' "$q" >> "$D/log"
case "$q" in
  "SELECT 1") echo 1 ;;
  *information_schema.TABLES*) n=$(sed -n "s/.*TABLE_SCHEMA='\([^']*\)'.*/\1/p" <<<"$q"); cat "$D/db/$n/tables" 2>/dev/null || echo 0 ;;
  *information_schema.SCHEMATA*) n=$(sed -n "s/.*SCHEMA_NAME='\([^']*\)'.*/\1/p" <<<"$q"); [ -d "$D/db/$n" ] && echo 1 || echo 0 ;;
  *"FROM mysql.user"*) u=$(sed -n "s/.*User='\([^']*\)' AND Host='\([^']*\)'.*/\1@\2/p" <<<"$q"); [ -e "$D/user/$u" ] && echo 1 || echo 0 ;;
  *) while read -r l; do
       case "$l" in
         "CREATE DATABASE"*) n=$(cut -d'`' -f2 <<<"$l"); mkdir -p "$D/db/$n"; echo 0 > "$D/db/$n/tables" ;;
         "DROP DATABASE"*) rm -rf "$D/db/$(cut -d'`' -f2 <<<"$l")" ;;
         "DROP USER"*) rm -f "$D/user/$(sed -n "s/.*'\([^']*\)'@'\([^']*\)'.*/\1@\2/p" <<<"$l")" ;;
         "CREATE USER"*) touch "$D/user/$(sed -n "s/CREATE USER \(IF NOT EXISTS \)\{0,1\}'\([^']*\)'@'\([^']*\)'.*/\2@\3/p" <<<"$l")" ;;
       esac
     done <<<"$q" ;;
esac
SH
  printf '#!/bin/sh\necho "-- dump of $*"\n' > /usr/local/bin/mysqldump
  chmod 755 /usr/local/bin/mysql /usr/local/bin/mysqldump
}

seal() {  # seal <内容目录> <包文件> [tar]：照备份脚本打包加密；tar = vw 那样先打 payload.tar.gz
  local src=$1 out=$2 pack=/tmp/pkgsrc/pack
  rm -rf "$pack"; mkdir -p "$pack"
  if [ "${3:-}" = tar ]; then
    tar czf "$pack/payload.tar.gz" -C "$src" .
    cp "$src/manifest.txt" "$src/RESTORE.md" "$pack/" 2>/dev/null
  else
    cp -a "$src/." "$pack/"
  fi
  (cd "$pack" && 7z a -t7z -mhe=on -p"$(head -1 "$PASSF")" "$out" ./* ./.[!.]* >/dev/null 2>&1) || true
  [ -s "$out" ]
  (cd "$(dirname "$out")" && sha256sum "$(basename "$out")" > "$(basename "$out").sha256")   # 和备份脚本一样，每个包都配 .sha256
}

make_vw() {  # make_vw [时间戳]：照 vw-fullbackup 的布局打一个包，路径放 $VW
  local ts=${1:-20260927_033000} s=/tmp/pkgsrc/vw
  rm -rf "$s"; mkdir -p "$s"/{db,vaultwarden/data,komari,system/nginx,system/cert/a.example.com}
  printf -- '-- MySQL dump\nCREATE TABLE `users` (id int);\nCREATE TABLE `ciphers` (id int);\n-- Dump completed on 2026-09-27\n' \
    | gzip > "$s/db/vaultwarden.sql.gz"
  echo 'vaultwarden@172.%' > "$s/db/vaultwarden-grants.txt"
  echo KEY > "$s/vaultwarden/data/rsa_key.pem"
  echo "DATABASE_URL=mysql://vaultwarden:s3cr#e't@host.docker.internal:3306/vaultwarden" > "$s/vaultwarden/vaultwarden.env"
  printf 'services:\n  vaultwarden:\n    image: vaultwarden/server:latest\n    container_name: vaultwarden\n' > "$s/vaultwarden/compose.yaml"
  sqlite3 "$s/komari/komari.db" "CREATE TABLE configs(value text); INSERT INTO configs VALUES ('x');"
  printf 'services:\n  komari:\n    image: ghcr.io/komari-monitor/komari:latest\n    container_name: komari\n' > "$s/komari/compose.yaml"
  echo 'server { server_name a.example.com; }' > "$s/system/nginx/a.example.com.conf"
  echo CERT > "$s/system/cert/a.example.com/fullchain.pem"
  printf '%s\n' 'PATH=/usr/bin:/bin' \
    '30 3 * * * flock -w 3600 /var/lock/fb.lock /usr/local/bin/vw-fullbackup.sh >> /var/log/x.log 2>&1' \
    '0 4 * * * /www/server/cron/abc123 >> /www/server/cron/abc123.log 2>&1' > "$s/system/crontab.txt"
  printf '%s\n' 'SVC_VW_DIR="/elsewhere"' "SVC_KOMARI_DATA=\"$R/opt/komari/data\"" 'MAIL_TO="ops@example.com"' > "$s/system/env.conf"
  echo '# 还原步骤' > "$s/RESTORE.md"
  { echo "备份时间   : 2026-09-27 03:30:00 UTC"; echo; echo "---- 容器 ----"
    printf 'vaultwarden\tvaultwarden/server:latest\tUp 3 days\nkomari\tghcr.io/komari-monitor/komari:latest\tUp 3 days\n'
    echo; echo "---- 版本 ----"; echo "Vaultwarden 1.32.0"; echo
    echo "---- 内容校验和 ----"; (cd "$s" && find . -type f -exec sha256sum {} \; | sort -k2)
  } > "$s/manifest.txt"
  VW=/tmp/pkgs/srvbak_$ts.7z
  seal "$s" "$VW" tar
}

make_v2() {  # make_v2 [时间戳] [附加内容]：新布局，照 backup/README.md「包结构」（payload.tar.gz 里是 rootfs/ + restore-manifest.tsv），路径放 $V2
  local s=/tmp/pkgsrc/v2 h ts=${1:-20260928_000000}
  rm -rf "$s"; mkdir -p "$s/rootfs$R/opt/app/data" "$s/rootfs$R/etc/sys" "$s/db" "$s/system" \
    "$s/rootfs/etc/ops-scripts" "$s/rootfs/root/.ssh" "$s/rootfs/usr/local/bin" "$s/rootfs/root"
  printf 'services:\n  app:\n    image: nginx:latest\n' > "$s/rootfs$R/opt/app/compose.yaml"
  sqlite3 "$s/rootfs$R/opt/app/data/app.db" 'CREATE TABLE t(x);'
  echo 'secret=1' > "$s/rootfs$R/etc/app.conf"
  echo 'from-original' > "$s/rootfs$R/etc/sys/sysfile.conf"
  printf '%s\n' 'SVC_VW_DIR="/elsewhere"' 'NEW_KEY_FROM_ORIGINAL="yes"' > "$s/rootfs/etc/ops-scripts/env.conf"
  echo v2026.01.01 > "$s/rootfs/etc/ops-scripts/ref"
  echo 'ssh-ed25519 AAAA-original-key' > "$s/rootfs/root/.ssh/authorized_keys"
  [ -n "${2:-}" ] && echo "$2" >> "$s/rootfs/root/.ssh/authorized_keys"
  echo '#!/bin/sh # 原机的旧 opsget' > "$s/rootfs/usr/local/bin/opsget"
  printf '[client]\npassword="original-root"\n' > "$s/rootfs/root/.my.cnf"
  printf -- 'CREATE TABLE `t1` (id int);\n-- Dump completed\n' | gzip > "$s/db/appdb.sql.gz"
  printf 'appdb\tlatin1\tlatin1_swedish_ci\n' > "$s/db/databases.tsv"
  cat > "$s/db/mysql-users.sql" <<'SQL'
CREATE USER IF NOT EXISTS 'app'@'%' IDENTIFIED WITH 'caching_sha2_password' AS 0x2441243030350A;
ALTER USER 'app'@'%' IDENTIFIED WITH 'caching_sha2_password' AS 0x2441243030350A;
GRANT ALL PRIVILEGES ON `appdb`.* TO `app`@`%`;
CREATE USER IF NOT EXISTS 'app'@'localhost' IDENTIFIED WITH 'mysql_native_password' AS '*ABC';
ALTER USER 'app'@'localhost' IDENTIFIED WITH 'mysql_native_password' AS '*ABC';
GRANT SELECT ON `appdb`.* TO `app`@`localhost`;
CREATE USER IF NOT EXISTS 'root'@'localhost' IDENTIFIED WITH 'mysql_native_password' AS '*ROOT';
ALTER USER 'root'@'localhost' IDENTIFIED WITH 'mysql_native_password' AS '*ROOT';
GRANT ALL PRIVILEGES ON *.* TO `root`@`localhost` WITH GRANT OPTION;
CREATE USER IF NOT EXISTS 'root'@'%' IDENTIFIED BY 'x';
GRANT ALL PRIVILEGES ON *.* TO `root`@`%`;
CREATE USER IF NOT EXISTS 'other'@'%' IDENTIFIED BY 'y';
GRANT ALL PRIVILEGES ON `otherdb`.* TO `other`@`%`;
CREATE USER IF NOT EXISTS `bkroot`@`localhost` IDENTIFIED BY PASSWORD '*BK';
GRANT ALL PRIVILEGES ON *.* TO `bkroot`@`localhost` IDENTIFIED BY PASSWORD '*BK' WITH GRANT OPTION;
GRANT PROXY ON ''@'%' TO 'root'@'localhost' WITH GRANT OPTION;
FLUSH PRIVILEGES;
SQL
  h=$(printf 'a%.0s' $(seq 64))
  printf '# container\timage\trepo_digest\napp-app-1\tnginx:latest\tnginx@sha256:%s\n' "$h" > "$s/images.tsv"
  printf '%s\n' '# restore-manifest v1：path mode owner kind' \
    "/etc/ops-scripts	700	root:root	dir" \
    "/root/.ssh	700	root:root	dir" \
    "/usr/local/bin/opsget	755	root:root	file" \
    "/root/.my.cnf	600	root:root	file" \
    "$R/etc/app.conf	600	nobody:nogroup	file" \
    "$R/etc/sys	755	root:root	dir" \
    "$R/opt/app	755	root:root	dir" \
    "$R/opt/app/compose.yaml	644	root:root	file" \
    "$R/opt/app/data/app.db	640	nobody:nogroup	sqlite" \
    "db/mysql-users.sql	-	-	mysql-user" \
    "db/appdb.sql.gz	-	-	mysql-db" \
    "$R/opt/app	-	-	compose-project" > "$s/restore-manifest.tsv"
  # V2_EXTRA_SQL：追加到账号 SQL；V2_VHOST=1：像生产机那样把整个站点目录（PANEL_VHOST_DIR）作为一个 dir 条目
  [ -n "${V2_EXTRA_SQL:-}" ] && printf '%s\n' "$V2_EXTRA_SQL" >> "$s/db/mysql-users.sql"
  if [ -n "${V2_VHOST:-}" ]; then
    mkdir -p "$s/rootfs$R/vhost"
    echo 'server { server_name v.example.com; }' > "$s/rootfs$R/vhost/v.example.com.conf"
    printf '%s\t755\troot:root\tdir\n' "$R/vhost" >> "$s/restore-manifest.tsv"
  fi
  printf '/root/bp\t备份解密密码，按约定不进包\n/usr/local/bin/rclone\t超过 5MB 的二进制，换机时重新安装\n' > "$s/system/rootfs-skipped.txt"
  echo '备份时间 : 2026-09-28' > "$s/manifest.txt"; echo '# 还原' > "$s/RESTORE.md"
  V2=/tmp/pkgs/srvbak_$ts.7z
  seal "$s" "$V2" tar
}

restore() { run bash "$SRC/migrate/restore-from-backup.sh" "$@"; }
# none <正则> <文本>：文本里不能有匹配的行（bats 里写在中间的 `! 命令` 不会让用例失败）
none() {
  grep -qE -- "$1" <<<"$2" || return 0
  printf '不该出现: %s
%s
' "$1" "$2" >&2
  return 1
}

# ── 取包与校验 ──────────────────────────────────────────────
@test "check：解开、校验、列出计划，本机什么都不留" {
  make_vw
  restore check "$VW"
  has "解密与 CRC 校验通过"
  has "内容校验和"
  has "项全部一致"
  has "vaultwarden.sql.gz：2 张表，结尾完整"
  has "放置"
  has "没有冲突，可以 restore"
  [ ! -e "$R/opt" ]
  [ ! -e "$DR_ROOT" ]
  [ ! -e /var/lib/ops-scripts/dr-restore.state ]
  [ -z "$(ls "$R/vhost")" ]
}

@test "check：内容和清单里的校验和对不上就停" {
  make_vw
  s=/tmp/pkgsrc/vw
  echo tampered >> "$s/vaultwarden/vaultwarden.env"
  rm -f "$VW"; seal "$s" "$VW" tar
  restore check "$VW"
  [ "$status" -ne 0 ]
  has "校验和不符"
}

@test "check：密码不对就停，不往下走" {
  make_vw
  echo 'wrong-password-wrong-password' > "$PASSF"
  restore check "$VW"
  [ "$status" -ne 0 ]
  has "解不开"
}

# ── 正式恢复 ────────────────────────────────────────────────
@test "restore：放回数据、建库导入、账号用 DB_CLIENT_HOST 加回环、env.conf 只补空键" {
  make_vw
  restore restore "$VW" --no-start
  [ -f "$R/opt/vaultwarden/data/rsa_key.pem" ]
  [ -f "$R/opt/komari/data/komari.db" ]
  [ -f "$R/vhost/a.example.com.conf" ]
  [ -f "$R/cert/a.example.com/fullchain.pem" ]
  has "integrity_check ok"
  grep -qx 'IMPORT vaultwarden' "$FDB/log"
  [ "$(cat "$FDB/db/vaultwarden/tables")" = 2 ]
  [ -e "$FDB/user/vaultwarden@172.%" ]
  [ -e "$FDB/user/vaultwarden@127.0.0.1" ]      # 备份脚本从本机经 127.0.0.1 连库
  none '@%$' "$(ls "$FDB/user")"
  grep -q "IDENTIFIED BY 's3cr#e\\\\'t'" "$FDB/log"   # 密码里的 # 和 ' 原样带过去
  # env.conf：本机填过的不动，本机空着的用原机的
  grep -q "^SVC_VW_DIR=$R/opt/vaultwarden" /etc/ops-scripts/env.conf
  grep -q "^SVC_KOMARI_DATA=\"$R/opt/komari/data\"" /etc/ops-scripts/env.conf
  grep -q '^MAIL_TO="ops@example.com"' /etc/ops-scripts/env.conf
  ls /etc/ops-scripts/env.conf.bak.* >/dev/null
}

@test "restore：镜像按清单锁版本，锁不住的标出来并列进手动步骤" {
  make_vw
  restore restore "$VW" --no-start
  grep -q 'image: vaultwarden/server:1.32.0' "$R/opt/vaultwarden/compose.yaml"
  grep -q 'image: ghcr.io/komari-monitor/komari:latest' "$R/opt/komari/compose.yaml"
  has "锁不住"
  has "komari 镜像锁不住版本，不启动"
  has "绝不拉 latest"
  lacks "cd $R/opt/komari && docker compose"
  has "cd $R/opt/vaultwarden && docker compose pull && docker compose up -d"
}

@test "restore：--image 给锁不住的容器指定版本；没版本号的 --image 直接拒绝" {
  make_vw
  restore restore "$VW" --no-start --image komari=ghcr.io/komari-monitor/komari:latest
  [ "$status" -ne 0 ]
  has "没锁版本"
  [ ! -e "$R/opt" ]
  restore restore "$VW" --no-start --image komari=ghcr.io/komari-monitor/komari:1.0.5
  grep -q 'image: ghcr.io/komari-monitor/komari:1.0.5' "$R/opt/komari/compose.yaml"
}

@test "restore：原机定时任务并入，面板任务列为手动；备份装新脚本、按统一时间表重排，旧脚本的行换掉" {
  make_vw
  restore restore "$VW" --no-start
  [ -x /usr/local/bin/vault-backup.sh ]
  crontab -l | grep -qx '15 \* \* \* \* /usr/bin/flock -n /var/lock/vault-backup-cron.lock /usr/local/bin/vault-backup.sh >> /var/log/vault-backup-cron.log 2>&1'
  none 'vw-fullbackup' "$(crontab -l)"
  none '^30 3' "$(crontab -l)"
  none '/www/server/cron' "$(crontab -l)"
  crontab -l | grep -qx 'PATH=/usr/bin:/bin'
  has "面板计划任务：0 4 * * * /www/server/cron/abc123"
  has "宝塔面板里「添加站点」"
  has "逐站重新申请证书"
  has "DNS 解析改到本机"
}

@test "restore --no-cron：照常恢复，但不装定时任务，列进手动步骤" {
  make_vw
  restore restore "$VW" --no-start --no-cron
  [ -f "$R/opt/vaultwarden/data/rsa_key.pem" ]
  grep -qx 'IMPORT vaultwarden' "$FDB/log"
  [ -z "$(crontab -l 2>/dev/null)" ]
  [ ! -e /usr/local/bin/vault-backup.sh ]
  has "--no-cron：不装定时任务"
  has "不带 --no-cron 再跑一次恢复"
  grep -qx 'MODE	real' /var/lib/ops-scripts/dr-restore.state
  lacks "手动跑一次 /usr/local/bin/vw-fullbackup.sh"
}

@test "restore：重跑不冲突、不重导、crontab 不重复" {
  make_vw
  restore restore "$VW" --no-start
  echo "runtime" > "$R/opt/vaultwarden/data/icon.png"     # 服务跑起来之后改了数据目录
  crontab -l > /tmp/cron1
  restore restore "$VW" --no-start
  lacks "冲突"
  has "已恢复·跳过"
  [ "$(grep -c '^IMPORT vaultwarden' "$FDB/log")" = 1 ]
  [ -f "$R/opt/vaultwarden/data/icon.png" ]
  crontab -l | diff /tmp/cron1 -
}

@test "restore：导了一半中断的库，重跑时删掉重导" {
  make_vw
  restore restore "$VW" --no-start
  sed -i '/^DBDONE/d' /var/lib/ops-scripts/dr-restore.state    # 模拟导入到一半被打断
  restore restore "$VW" --no-start
  has "上次没导完的，删掉重导"
  [ "$(grep -c '^IMPORT vaultwarden' "$FDB/log")" = 2 ]
}

@test "restore：本机已有数据就拒绝，什么都不动；--force 才覆盖并把原有的留成 .bak" {
  make_vw
  mkdir -p "$R/opt/vaultwarden/data"; echo live > "$R/opt/vaultwarden/data/live.txt"
  mkdir -p "$FDB/db/vaultwarden"; echo 5 > "$FDB/db/vaultwarden/tables"
  restore restore "$VW" --no-start
  [ "$status" -ne 0 ]
  has "冲突"
  has "--force"
  [ ! -e "$R/vhost/a.example.com.conf" ]
  none '^IMPORT' "$(cat "$FDB/log" 2>/dev/null)"
  OPS_YES=1 restore restore "$VW" --no-start --force
  [ -f "$R/opt/vaultwarden/data/rsa_key.pem" ]
  ls "$R"/opt/vaultwarden/data.bak.*/live.txt >/dev/null
  ls "$DR_ROOT"/before-vaultwarden-*.sql.gz >/dev/null
  grep -qx 'IMPORT vaultwarden' "$FDB/log"
}

# ── 演练 ────────────────────────────────────────────────────
@test "演练：本机有数据就拒绝，--force 也不行" {
  make_vw
  mkdir -p "$R/opt/vaultwarden/data"; echo live > "$R/opt/vaultwarden/data/live.txt"
  restore restore "$VW" --no-start --drill
  [ "$status" -ne 0 ]
  has "演练只在干净的机器上做"
  restore restore "$VW" --no-start --drill --force
  [ "$status" -ne 0 ]
  [ ! -e "$R/vhost/a.example.com.conf" ]
}

@test "演练 + teardown：不装定时任务；清理只删恢复出来的，env.conf 还原" {
  make_vw
  echo 'default' > "$R/vhost/0.default.conf"
  cp /etc/ops-scripts/env.conf /tmp/env.before
  restore restore "$VW" --no-start --drill
  [ -f "$R/opt/vaultwarden/data/rsa_key.pem" ]
  [ -z "$(crontab -l 2>/dev/null)" ]
  has "演练：不装定时任务"
  restore teardown
  OPS_YES=1 restore teardown
  [ ! -e "$R/opt" ]
  [ ! -e "$R/cert" ]
  [ ! -e "$R/vhost/a.example.com.conf" ]
  [ -f "$R/vhost/0.default.conf" ]
  [ ! -d "$FDB/db/vaultwarden" ]
  [ -z "$(ls "$FDB/user")" ]
  cmp /tmp/env.before /etc/ops-scripts/env.conf
  [ ! -e /var/lib/ops-scripts/dr-restore.state ]
  [ ! -e "$DR_ROOT" ]
}

# 假 iptables / ip6tables：规则按「命令 链 参数」一行记进 /tmp/ipt.rules；-D 删掉一条，没有就失败（跟真的一样）
fake_iptables() {
  cat > /usr/local/bin/iptables <<'SH'
#!/usr/bin/env bash
f=/tmp/ipt.rules; touch "$f"; me=$(basename "$0")
[ "$1" = -w ] && shift
op=$1; shift
case "$op" in
  -N) exit 0 ;;
  -I) printf '%s %s\n' "$me" "$*" >> "$f" ;;
  -D) l="$me $*"; grep -qxF -- "$l" "$f" || exit 1
      awk -v l="$l" '!d && $0 == l { d = 1; next } { print }' "$f" > "$f.t" && mv "$f.t" "$f" ;;
esac
SH
  chmod 755 /usr/local/bin/iptables; ln -sf iptables /usr/local/bin/ip6tables
}

@test "演练：起容器前拦下容器主动外连（开机自启、排在 docker 前），重跑不叠加；teardown 撤掉；正式恢复不加" {
  fake_iptables
  make_vw
  restore restore "$VW" --no-start --drill
  has "容器主动外连已拦下"
  has "发信测试这类要连外网的功能会失败"
  [ "$(grep -c '^iptables DOCKER-USER -i docker0 ! -o docker0 -m conntrack --ctstate NEW .*-j REJECT$' /tmp/ipt.rules)" = 1 ]
  [ "$(grep -c '^iptables DOCKER-USER -i br-+ ! -o br-+ -m conntrack --ctstate NEW .*-j REJECT$' /tmp/ipt.rules)" = 1 ]
  [ "$(grep -c '^ip6tables DOCKER-USER' /tmp/ipt.rules)" = 2 ]
  grep -qx 'Before=docker.service' /etc/systemd/system/ops-drill-egress.service
  grep -qx 'WantedBy=multi-user.target docker.service' /etc/systemd/system/ops-drill-egress.service
  grep -qx 'ExecStart=/usr/local/sbin/ops-drill-egress start' /etc/systemd/system/ops-drill-egress.service
  restore restore "$VW" --no-start --drill
  [ "$(wc -l < /tmp/ipt.rules)" = 4 ]
  OPS_YES=1 restore teardown
  has "撤掉演练时加的容器外连限制"
  [ ! -s /tmp/ipt.rules ]
  [ ! -e /usr/local/sbin/ops-drill-egress ]
  [ ! -e /etc/systemd/system/ops-drill-egress.service ]
  make_vw
  restore restore "$VW" --no-start
  [ ! -s /tmp/ipt.rules ]
  [ ! -e /etc/systemd/system/ops-drill-egress.service ]
  none "外连" "$output"
}

# 假 docker：调用记成「所在目录|参数」；compose down 在 /tmp/docker.down-fails 存在时失败。
# 有了它（和假 nginx）才能不带 --no-start 走真正的启动、重载与 teardown 路径
fake_docker() {
  cat > /usr/local/bin/docker <<'SH'
#!/usr/bin/env bash
echo "$PWD|$*" >> /tmp/docker.calls
case "$*" in
  "compose down"*) [ -e /tmp/docker.down-fails ] && exit 1 ;;
esac
exit 0
SH
  chmod 755 /usr/local/bin/docker
}
fake_nginx() {  # 假 nginx：调用记进 /tmp/nginx.calls，-t 总是通过
  printf '#!/bin/sh\necho "nginx $*" >> /tmp/nginx.calls\nexit 0\n' > /usr/local/bin/nginx
  chmod 755 /usr/local/bin/nginx
}

@test "新布局整棵放回站点目录：检查并重载 nginx（不带 --no-start，docker 与 nginx 是桩）" {
  fake_docker; fake_nginx
  V2_VHOST=1 make_v2; v2_local
  restore restore "$V2"
  [ -f "$R/vhost/v.example.com.conf" ]
  grep -qx 'nginx -t' /tmp/nginx.calls
  grep -qx 'nginx -s reload' /tmp/nginx.calls
  has "nginx 已重载"
  grep -qx "$R/opt/app|compose up -d" /tmp/docker.calls
}

# 假 docker，带外部网络：compose config 报 /tmp/docker.ext 里的网络；存在的网络列在 /tmp/docker.nets；
# up 时缺网络就失败（和真的一样），/tmp/docker.creates 里的「目录|网络」表示这个项目 up 会建出该网络；
# ps 按 /tmp/docker.running 里的目录报在跑
fake_docker_net() {
  : > /tmp/docker.nets; : > /tmp/docker.creates; : > /tmp/docker.running
  cat > /usr/local/bin/docker <<'SH'
#!/usr/bin/env bash
echo "$PWD|$*" >> /tmp/docker.calls
ext=$(sed -n "s#^$PWD|##p" /tmp/docker.ext)
case "$*" in
  "compose config --format json")
    if [ -n "$ext" ]; then printf '{"networks":{"n":{"name":"%s","external":true},"own":{"name":"p_own"}}}\n' "$ext"
    else echo '{"networks":{"own":{"name":"p_own"}}}'; fi ;;
  "network inspect "*) grep -qxF -- "$3" /tmp/docker.nets ;;
  "compose up -d")
    [ -z "$ext" ] || grep -qxF -- "$ext" /tmp/docker.nets || exit 1
    sed -n "s#^$PWD|##p" /tmp/docker.creates >> /tmp/docker.nets ;;
  "compose ps -q --status running") grep -qxF -- "$PWD" /tmp/docker.running && echo c1 ;;
esac
exit
SH
  chmod 755 /usr/local/bin/docker
}
# 在 make_v2 的包里加一个项目 $R/opt/aaa（排在 app 前面启动），随上级目录 $R/opt 整个进包
v2_parent() {
  local s=/tmp/pkgsrc/v2 h; h=$(printf 'a%.0s' $(seq 64))
  make_v2
  mkdir -p "$s/rootfs$R/opt/aaa"
  printf 'services:\n  a:\n    image: nginx@sha256:%s\n' "$h" > "$s/rootfs$R/opt/aaa/compose.yaml"
  sed -i "s#^$R/opt/app\t755.*#$R/opt\t755\troot:root\tdir\n$R/opt/aaa/compose.yaml\t644\troot:root\tfile\n$R/opt/aaa\t-\t-\tcompose-project#" "$s/restore-manifest.tsv"
  rm -f "$V2" "$V2.sha256"; seal "$s" "$V2" tar
}

@test "外部网络本机没有：不启动那个项目、列进手动步骤，不建网络，其余照常启动，退出码不受影响" {
  fake_docker_net; fake_nginx
  v2_parent; v2_local
  echo "$R/opt/aaa|blocks" > /tmp/docker.ext
  restore restore "$V2"
  has "本机没有它要用的外部网络 blocks"
  has "照原机的参数建好外部网络 blocks，再启动：cd $R/opt/aaa && docker compose pull && docker compose up -d"
  lacks "$R/opt/aaa 启动失败"
  grep -qx "$R/opt/app|compose up -d" /tmp/docker.calls
  [ "$(grep -c "^$R/opt/aaa|compose up -d$" /tmp/docker.calls)" = 0 ]
  [ "$(grep -c 'network create' /tmp/docker.calls)" = 0 ]
  none '^  - .*外部网络' "$output"    # 不进收尾的告警清单（有告警就退出 1，一键迁移会中止）
  # 建好网络再重跑：起来了，手动步骤里不再有它
  echo blocks > /tmp/docker.nets
  restore restore "$V2"
  grep -qx "$R/opt/aaa|compose up -d" /tmp/docker.calls
  lacks "照原机的参数建好外部网络"
}

@test "外部网络由另一个 compose 项目建：等它起来再启动依赖它的项目" {
  fake_docker_net; fake_nginx
  v2_parent; v2_local
  echo "$R/opt/aaa|login" > /tmp/docker.ext
  echo "$R/opt/app|login" > /tmp/docker.creates
  restore restore "$V2"
  [ "$(grep 'compose up -d$' /tmp/docker.calls | tr '\n' ' ')" = "$R/opt/app|compose up -d $R/opt/aaa|compose up -d " ]
  lacks "照原机的参数建好外部网络"
}

@test "上级目录整个替换时，先停掉里面在跑的 compose 项目" {
  fake_docker_net; fake_nginx; : > /tmp/docker.ext
  v2_parent; v2_local
  mkdir -p "$R/opt/aaa"; echo old > "$R/opt/aaa/old"
  cp "/tmp/pkgsrc/v2/rootfs$R/opt/aaa/compose.yaml" "$R/opt/aaa/"      # compose 文件与包里相同：只有上级目录要换
  echo "$R/opt/aaa" > /tmp/docker.running
  OPS_YES=1 restore restore "$V2" --force
  grep -qx "$R/opt/aaa|compose stop" /tmp/docker.calls
  [ ! -e "$R/opt/aaa/old" ]
}

@test "Komari 指标库不进包：恢复时建空库、恢复它的账号；teardown 一并删掉；没有这个账号就不建库" {
  make_v2; v2_local
  restore restore "$V2" --no-start --drill
  [ ! -d "$FDB/db/metrics" ]
  OPS_YES=1 restore teardown
  V2_EXTRA_SQL="CREATE USER IF NOT EXISTS 'metrics'@'%' IDENTIFIED WITH 'mysql_native_password' AS '*MET';
GRANT ALL PRIVILEGES ON \`metrics\`.* TO \`metrics\`@\`%\`;" make_v2; v2_local
  restore restore "$V2" --no-start --drill
  [ -d "$FDB/db/metrics" ]
  [ -e "$FDB/user/metrics@172.%" ]
  has "建空的指标库 metrics"
  none "不恢复账号 metrics" "$output"
  OPS_YES=1 restore teardown
  [ ! -d "$FDB/db/metrics" ]
  [ ! -e "$FDB/user/metrics@172.%" ]
}

@test "演练 teardown：真的停掉只有 compose.yaml 的项目；停不下就中止，外连限制、库、文件都不动，修好后重跑能清完" {
  fake_docker; fake_iptables
  make_v2; v2_local
  restore restore "$V2" --drill
  has "容器主动外连已拦下"
  grep -qx "$R/opt/app|compose up -d" /tmp/docker.calls
  touch /tmp/docker.down-fails
  OPS_YES=1 restore teardown
  [ "$status" -ne 0 ]
  has "容器停不下来"
  [ -s /tmp/ipt.rules ]
  [ -d "$FDB/db/appdb" ]
  [ -d "$R/opt/app" ]
  [ -e /var/lib/ops-scripts/dr-restore.state ]
  rm -f /tmp/docker.down-fails
  OPS_YES=1 restore teardown
  has "$R/opt/app 已停并删除容器与镜像"
  [ ! -s /tmp/ipt.rules ]
  [ ! -d "$FDB/db/appdb" ]
  [ ! -e "$R/opt/app" ]
}

@test "演练：加不上外连限制时，--no-start 列进手动步骤、不算告警" {
  make_vw
  restore restore "$VW" --no-start --drill
  has "起容器之前先让 /usr/local/sbin/ops-drill-egress start 成功"
  none "外连限制没加上" "$output"
}

@test "--no-egress：正式恢复也在起容器前拦下外连（一键迁移的演练）；不带它再恢复一次（切换）先撤掉" {
  fake_iptables
  make_vw
  restore restore "$VW" --no-start --no-cron --no-egress
  has "--no-egress：容器主动外连已拦下"
  has "接手服务时不带 --no-egress 再恢复一次"
  [ "$(grep -c '^iptables DOCKER-USER .*-j REJECT$' /tmp/ipt.rules)" = 2 ]
  grep -qx 'Before=docker.service' /etc/systemd/system/ops-drill-egress.service
  [ -x /usr/local/sbin/ops-drill-egress ]
  # 正式恢复：不记成 teardown 要删的文件
  none 'ops-drill-egress' "$(grep '^CREATED' /var/lib/ops-scripts/dr-restore.state)"
  # 切换：同一批包不带 --no-egress 再恢复
  restore restore "$VW" --no-start --force
  has "撤掉上次 --no-egress 加的容器外连限制"
  [ ! -s /tmp/ipt.rules ]
  [ ! -e /usr/local/sbin/ops-drill-egress ]
  [ ! -e /etc/systemd/system/ops-drill-egress.service ]
  lacks "接手服务时不带 --no-egress"
}

@test "--no-egress：用原机身份对外上报的宿主机单元（komari-agent）只放文件不启用，隧道等照常启用；切换那次全部启用" {
  fake_iptables
  make_v2
  local s=/tmp/pkgsrc/v2 u
  mkdir -p "$s/rootfs/etc/systemd/system"
  for u in komari-agent newapi-tunnel; do
    printf '[Service]\nExecStart=/bin/true\n' > "$s/rootfs/etc/systemd/system/$u.service"
    printf '/etc/systemd/system/%s.service\t644\troot:root\tsystemd-unit\n' "$u" >> "$s/restore-manifest.tsv"
  done
  seal "$s" "$V2" tar
  v2_local
  restore restore "$V2" --no-start --no-cron --no-egress
  [ -f /etc/systemd/system/komari-agent.service ]
  none 'systemctl enable --now komari-agent' "$output"
  has 'systemctl enable --now newapi-tunnel.service'
  has '--no-egress：komari-agent.service 只放文件，不启用'
  restore restore "$V2" --no-start --force
  has 'systemctl enable --now komari-agent.service'
  has 'systemctl enable --now newapi-tunnel.service'
  lacks '只放文件，不启用'
  rm -f /etc/systemd/system/komari-agent.service /etc/systemd/system/newapi-tunnel.service
}

@test "egress on|off：单独加上、撤掉；重复加不叠加；脚本被删了也撤得掉；演练机上拒绝 off" {
  fake_iptables
  restore egress on
  [ "$status" -eq 0 ]
  restore egress on
  [ "$(wc -l < /tmp/ipt.rules)" = 4 ]
  [ -e /etc/systemd/system/ops-drill-egress.service ]
  rm -f /usr/local/sbin/ops-drill-egress
  restore egress off
  [ "$status" -eq 0 ]
  has "撤掉了容器外连限制"
  [ ! -s /tmp/ipt.rules ]
  [ ! -e /usr/local/sbin/ops-drill-egress ]
  [ ! -e /etc/systemd/system/ops-drill-egress.service ]
  restore egress off
  [ "$status" -eq 0 ]
  has "本机没有容器外连限制"
  restore egress
  [ "$status" -ne 0 ]
  # 没有 iptables：加不上就返回失败（一键迁移的回滚据此提示补做）
  rm -f /usr/local/bin/iptables /usr/local/bin/ip6tables
  restore egress on
  [ "$status" -ne 0 ]
  has "容器外连限制没加上"
  fake_iptables; : > /tmp/ipt.rules
  make_vw
  restore restore "$VW" --no-start --drill
  restore egress off
  [ "$status" -ne 0 ]
  has "teardown 时一起撤掉"
  [ "$(wc -l < /tmp/ipt.rules)" = 4 ]
}

@test "teardown：正式恢复过的机器拒绝清理" {
  make_vw
  restore restore "$VW" --no-start
  OPS_YES=1 restore teardown
  [ "$status" -ne 0 ]
  has "拒绝"
  [ -f "$R/opt/vaultwarden/data/rsa_key.pem" ]
}

@test "正式恢复与演练不能在同一台机器上混用" {
  make_vw
  restore restore "$VW" --no-start --drill
  restore restore "$VW" --no-start
  [ "$status" -ne 0 ]
  has "先 teardown"
}

make_xboard() {  # make_xboard [.env 的 APP_KEY 行]：照 xboard-fullbackup 的布局打一个包（不套 payload），路径放 $XB
  local s=/tmp/pkgsrc/xb
  rm -rf "$s"; mkdir -p "$s"/{db,app/.docker/.data,app/plugins,nginx/vhost,nginx/cert/b.example.com,nginx/assets-site,deploy}
  printf -- 'CREATE TABLE `v2_user` (id int);\n-- Dump completed\n' > "$s/db/xboard.sql"
  echo 'xboard@127.0.0.1' > "$s/db/xboard-grants.txt"
  printf '%s\n' "${1:-APP_KEY=base64:abc}" 'DB_HOST=127.0.0.1' 'DB_DATABASE=xboard' 'DB_USERNAME=xboard' 'DB_PASSWORD="xb pass"' > "$s/app/.env"
  printf 'services:\n  xboard:\n    image: ghcr.io/cedar2025/xboard:new\n' > "$s/app/compose.yaml"
  echo 'server { server_name b.example.com; }' > "$s/nginx/vhost/b.example.com.conf"
  echo CERT > "$s/nginx/cert/b.example.com/fullchain.pem"
  echo logo > "$s/nginx/assets-site/logo.png"
  echo 'node1 1.2.3.4' > "$s/deploy/nodes.txt"
  printf '%s\n' "SVC_XBOARD_DIR=\"$R/opt/xboard\"" "XBOARD_DB_PASS_FILE=\"$R/etc/xboard-db-pass\"" "WWWROOT=\"$R/wwwroot\"" > "$s/deploy/env.conf"
  echo 'Xboard 备份包' > "$s/MANIFEST.txt"
  printf '# Xboard 恢复步骤\n\n    cp -a nginx/assets-site %s/wwwroot/assets.example.com\n' "$R" > "$s/RESTORE.md"
  XB=/tmp/pkgs/xboard_20260927_040000.7z
  seal "$s" "$XB"
}

@test "xboard 包与 vw 包一起恢复：库账号、应用目录、静态站、部署元数据、库密码文件、定时任务" {
  rm -rf /root/deploy
  make_vw; make_xboard
  restore restore "$VW" "$XB" --no-start
  grep -q '^APP_KEY=base64:abc' "$R/opt/xboard/.env"
  [ -f "$R/opt/xboard/compose.yaml" ]
  has "拉不到 Xboard compose 分支"
  grep -qx 'IMPORT xboard' "$FDB/log"
  [ -e "$FDB/user/xboard@172.%" ]
  [ -e "$FDB/user/xboard@127.0.0.1" ]
  [ -f "$R/vhost/b.example.com.conf" ]
  [ -f "$R/cert/b.example.com/fullchain.pem" ]
  [ -f "$R/wwwroot/assets.example.com/logo.png" ]
  [ "$(stat -c %a /root/deploy/nodes.txt)" = 600 ]
  [ "$(cat "$R/etc/xboard-db-pass")" = "xb pass" ]
  [ "$(stat -c %a "$R/etc/xboard-db-pass")" = 600 ]
  has "xboard 镜像锁不住版本，不启动"
  crontab -l | grep -q '^0 20 \* \* \* /usr/bin/flock -n /var/lock/hk-host-backup-cron.lock /usr/local/bin/hk-host-backup.sh'
  crontab -l | grep -q '^15 \* \* \* \* .*vault-backup.sh'
  none 'xboard-fullbackup|vw-fullbackup' "$(crontab -l)"
  rm -rf /root/deploy
}

@test "xboard 包：.env 里没有 APP_KEY 就拒绝，什么都不动" {
  make_xboard 'APP_KEY='
  restore restore "$XB" --no-start
  [ "$status" -ne 0 ]
  has "没有 APP_KEY"
  [ ! -e "$R/opt" ]
  none '^IMPORT' "$(cat "$FDB/log" 2>/dev/null)"
}

# ── 2026-10 起的两个包：hk-host（整机，不含 Vaultwarden）+ vault（只有 Vaultwarden）──
# 布局照 backup/hk-host-backup.sh、backup/vault-backup.sh 的产物：payload.tar.gz 里 rootfs/ + restore-manifest.tsv，
# 历史表只有 CREATE TABLE 没有数据，rootfs-skipped.txt 记着原因
make_split() {  # 路径放 $HK、$VA
  local s=/tmp/pkgsrc/hk v=/tmp/pkgsrc/va h
  h=$(printf 'b%.0s' $(seq 64))
  rm -rf "$s" "$v"
  mkdir -p "$s/rootfs$R/opt/xboard/.docker/.data" "$s/rootfs$R/etc/sys" "$s/rootfs/root/.ssh" "$s/db" "$s/system"
  printf '%s\n' 'APP_KEY=base64:abc' 'DB_DATABASE=xboard' > "$s/rootfs$R/opt/xboard/.env"
  printf 'services:\n  xboard:\n    image: ghcr.io/cedar2025/xboard:new\n' > "$s/rootfs$R/opt/xboard/compose.yaml"
  echo 'from-original' > "$s/rootfs$R/etc/sys/sysfile.conf"
  echo 'ssh-ed25519 AAAA-original-key' > "$s/rootfs/root/.ssh/authorized_keys"
  { printf -- 'CREATE TABLE `v2_user` (id int, u bigint, d bigint);\nINSERT INTO `v2_user` VALUES (1,100,200);\n'
    printf -- 'CREATE TABLE `v2_order` (id int);\nINSERT INTO `v2_order` VALUES (7);\n-- Dump completed\n'
    printf -- 'CREATE TABLE `v2_log` (id int);\nCREATE TABLE `v2_stat_user` (id int);\n-- Dump completed\n'; } | gzip > "$s/db/xboard.sql.gz"
  printf 'xboard\tutf8mb4\tutf8mb4_unicode_ci\n' > "$s/db/databases.tsv"
  cat > "$s/db/mysql-users.sql" <<'SQL'
CREATE USER IF NOT EXISTS 'xboard'@'%' IDENTIFIED WITH 'mysql_native_password' AS '*XB';
GRANT ALL PRIVILEGES ON `xboard`.* TO `xboard`@`%`;
CREATE USER IF NOT EXISTS 'vaultwarden'@'%' IDENTIFIED WITH 'mysql_native_password' AS '*VW';
GRANT ALL PRIVILEGES ON `vaultwarden`.* TO `vaultwarden`@`%`;
FLUSH PRIVILEGES;
SQL
  printf '# container\timage\trepo_digest\nxboard-xboard-1\tghcr.io/cedar2025/xboard:new\tghcr.io/cedar2025/xboard@sha256:%s\n' "$h" > "$s/images.tsv"
  printf '%s\n' '# restore-manifest v1：path mode owner kind' \
    "/root/.ssh	700	root:root	dir" \
    "$R/etc/sys	755	root:root	dir" \
    "$R/opt/xboard	755	root:root	dir" \
    "$R/opt/xboard/compose.yaml	644	root:root	file" \
    "db/mysql-users.sql	-	-	mysql-user" \
    "db/xboard.sql.gz	-	-	mysql-db" \
    "$R/opt/xboard	-	-	compose-project" > "$s/restore-manifest.tsv"
  printf '%s\t%s\n' "mysql:xboard.v2_log" "历史数据，只收表结构；恢复后从零开始记" \
    "mysql:xboard.v2_stat_user" "历史数据，只收表结构；恢复后从零开始记" \
    "$R/opt/vaultwarden" "Vaultwarden 在 vault 包里（每小时一次）" \
    "mysql:vaultwarden" "Vaultwarden 的库在 vault 包里" > "$s/system/rootfs-skipped.txt"
  echo '包 hk-host' > "$s/manifest.txt"; echo '# hk-host 包' > "$s/RESTORE.md"
  HK=/tmp/pkgs/hk-host_20261010_200000.7z
  seal "$s" "$HK" tar
  ( cd /tmp/pkgs && sha256sum "$(basename "$HK")" > "$(basename "$HK").sha256" )

  mkdir -p "$v/rootfs$R/opt/vaultwarden/data" "$v/db" "$v/system"
  echo KEY > "$v/rootfs$R/opt/vaultwarden/data/rsa_key.pem"
  echo 'DATABASE_URL=mysql://vaultwarden:pw@host.docker.internal:3306/vaultwarden' > "$v/rootfs$R/opt/vaultwarden/vaultwarden.env"
  printf 'services:\n  vaultwarden:\n    image: vaultwarden/server:latest\n' > "$v/rootfs$R/opt/vaultwarden/compose.yaml"
  { printf -- 'CREATE TABLE `users` (id int);\nINSERT INTO `users` VALUES (1);\n-- Dump completed\n'
    printf -- 'CREATE TABLE `event` (id int);\n-- Dump completed\n'; } | gzip > "$v/db/vaultwarden.sql.gz"
  printf 'vaultwarden\tutf8mb4\tutf8mb4_unicode_ci\n' > "$v/db/databases.tsv"
  printf '# container\timage\trepo_digest\nvaultwarden\tvaultwarden/server:latest\tvaultwarden/server@sha256:%s\n' "$h" > "$v/images.tsv"
  printf '%s\n' '# restore-manifest v1：path mode owner kind' \
    "db/vaultwarden.sql.gz	-	-	mysql-db" \
    "$R/opt/vaultwarden/data	700	root:root	dir" \
    "$R/opt/vaultwarden/vaultwarden.env	600	root:root	file" \
    "$R/opt/vaultwarden/compose.yaml	644	root:root	file" \
    "$R/opt/vaultwarden	-	-	compose-project" > "$v/restore-manifest.tsv"
  printf '%s\t%s\n' "mysql:vaultwarden.event" "历史数据，只收表结构；恢复后从零开始记" > "$v/system/rootfs-skipped.txt"
  echo '包 vault' > "$v/manifest.txt"; echo '# vault 包' > "$v/RESTORE.md"
  VA=/tmp/pkgs/vault_20261010_201500.7z
  seal "$v" "$VA" tar
}

@test "hk-host 加 vault 两个包从零恢复前置机：系统、账号、两个库、两个应用都在；历史表恢复后是空表；两个应用都按锁定的版本启动" {
  make_split; v2_local
  restore restore "$HK" "$VA" --no-start
  echo "$output"
  [ "$status" -eq 0 ]
  # 系统部分（hk-host）
  [ "$(cat "$R/etc/sys/sysfile.conf")" = from-original ]
  grep -q 'AAAA-original-key' /root/.ssh/authorized_keys
  # 两个库都导入，账号都建（Vaultwarden 的账号由 hk-host 包建）
  grep -qx 'IMPORT xboard' "$FDB/log"
  grep -qx 'IMPORT vaultwarden' "$FDB/log"
  [ -e "$FDB/user/xboard@172.%" ]
  [ -e "$FDB/user/vaultwarden@172.%" ]
  # 业务数据在（用户已用流量、订单），历史表只有结构
  grep -q 'INSERT INTO `v2_user` VALUES (1,100,200)' "$FDB/db/xboard/import.sql"
  grep -q 'INSERT INTO `v2_order`' "$FDB/db/xboard/import.sql"
  grep -q 'CREATE TABLE `v2_log`' "$FDB/db/xboard/import.sql"
  none 'INSERT INTO `v2_log`' "$(cat "$FDB/db/xboard/import.sql")"
  grep -q 'CREATE TABLE `event`' "$FDB/db/vaultwarden/import.sql"
  none 'INSERT INTO `event`' "$(cat "$FDB/db/vaultwarden/import.sql")"
  [ "$(cat "$FDB/db/xboard/tables")" = 4 ]
  has "只有表结构的历史表（恢复后是空表，从零开始记）：xboard.v2_log xboard.v2_stat_user"
  # 应用数据与配置
  [ -f "$R/opt/vaultwarden/data/rsa_key.pem" ]
  grep -q '^APP_KEY=base64:abc' "$R/opt/xboard/.env"
  # 两个应用都按 images.tsv 的 digest 锁版本、列出启动步骤（--no-start 只打印）
  grep -q 'image: ghcr.io/cedar2025/xboard@sha256:bbbb' "$R/opt/xboard/compose.yaml"
  grep -q 'image: vaultwarden/server@sha256:bbbb' "$R/opt/vaultwarden/compose.yaml"
  has "cd $R/opt/xboard && docker compose pull && docker compose up -d"
  has "cd $R/opt/vaultwarden && docker compose pull && docker compose up -d"
  lacks "锁不住版本"
  # 「在 vault 包里」的条目这次 vault 包也在，不列成手动步骤；历史表也不列
  lacks "这一项在 vault 包里"
  lacks "备份没收 mysql:"
}

@test "只给 hk-host 包：提示 Vaultwarden 在 vault 包里、这次没给" {
  make_split; v2_local
  restore restore "$HK" --no-start
  [ "$status" -eq 0 ]
  has "这一项在 vault 包里，这次没给：$R/opt/vaultwarden"
  [ ! -e "$R/opt/vaultwarden" ]
}

@test "新机时区不是 UTC：恢复把它列进手动步骤（--no-start 不动系统）；是 UTC 就不提" {
  make_split; v2_local
  TZ=Asia/Shanghai restore restore "$HK" "$VA" --no-start
  has "timedatectl set-timezone Etc/UTC"
  has "原机的定时任务按 UTC 写"
  has "系统时区不是 UTC"                     # 定时任务安装器同样提醒（告警，所以退出码非零）
  [ -f "$R/opt/vaultwarden/data/rsa_key.pem" ]  # 其余照常恢复
  rm -rf "$R" "$FDB" /var/lib/ops-scripts/dr-restore.state; crontab -r 2>/dev/null; make_split; v2_local
  restore restore "$HK" "$VA" --no-start
  lacks "timedatectl set-timezone"
}

@test "包旁边没有 .sha256 时告警，恢复照常；.sha256 和包对不上就停" {
  make_split
  rm "$VA.sha256"
  restore check "$HK" "$VA"
  has "vault_20261010_201500.7z 旁边没有 .sha256"
  has "sha256 与旁挂的 .sha256 一致"
  has "===== 恢复计划 ====="
  sed -i 's/^0/1/; t; s/^./0/' "$HK.sha256"   # 改掉首字符（本来是 0 就改成 1，否则哈希没变）
  restore check "$HK" "$VA"
  [ "$status" -ne 0 ]
  has "sha256 与 $HK.sha256 不符"
}

@test "不给包名：从网盘的 Backups/hk-host 与 Backups/vault 各取最新的一个（连 .sha256）" {
  make_split; v2_local
  local c=/tmp/fakecloud
  rm -rf "$c"; mkdir -p "$c/r1/Backups/hk-host" "$c/r1/Backups/vault"
  cp "$HK" "$HK.sha256" "$c/r1/Backups/hk-host/"; cp "$VA" "$c/r1/Backups/vault/"
  cat > /usr/local/bin/rclone <<'SH'
#!/bin/bash
C=/tmp/fakecloud
loc() { local r=${1%%:*} p=${1#*:}; p=${p#/}; printf '%s/%s/%s' "$C" "$r" "${p%/}"; }
case "$1" in
  version) echo "rclone v9.9.9" ;;
  lsf) d=$(loc "$2"); pat='*'; [ "$3" = --include ] && pat=$4; for f in "$d"/$pat; do [ -f "$f" ] && echo "${f##*/}"; done ;;
  copy) s=$(loc "$2"); [ -f "$s" ] || exit 1; mkdir -p "$3"; cp "$s" "$3/" ;;
esac
SH
  chmod 755 /usr/local/bin/rclone
  printf 'RCLONE_REMOTES=r1\n' >> /etc/ops-scripts/env.conf
  restore check
  echo "$output"
  has "没有冲突，可以 restore"
  has "r1:Backups/hk-host 最新：hk-host_20261010_200000.7z"
  has "r1:Backups/vault 最新：vault_20261010_201500.7z"
  has "sha256 与旁挂的 .sha256 一致"
  printf '#!/bin/sh\necho "rclone v9.9.9"\n' > /usr/local/bin/rclone
}

# ── 新布局：rootfs + restore-manifest.tsv ───────────────────
v2_local() {  # 新机的样子：引导用的公钥、配好的 .my.cnf、init/ 写过的系统文件
  mkdir -p /root/.ssh "$R/etc/sys"
  echo 'ssh-ed25519 AAAA-bootstrap-key' > /root/.ssh/authorized_keys
  printf '[client]\npassword="new-root"\n' > /root/.my.cnf
  echo 'written-by-init' > "$R/etc/sys/sysfile.conf"
}

@test "新布局：权限属主照清单，库字符集照原机，账号 host 只改 %、回环保留，系统与无关账号不碰，digest 锁版本" {
  make_v2; v2_local
  restore restore "$V2" --no-start
  [ "$(stat -c '%a %U' "$R/etc/app.conf")" = "600 nobody" ]
  [ "$(stat -c '%a %U' "$R/opt/app/data/app.db")" = "640 nobody" ]
  grep -q 'CHARACTER SET latin1 COLLATE latin1_swedish_ci' "$FDB/log"
  [ -e "$FDB/user/app@172.%" ]
  [ -e "$FDB/user/app@localhost" ]
  none '^(other)@' "$(ls "$FDB/user")"
  none "'root'@'%'" "$(cat "$FDB/log")"
  none "DROP USER IF EXISTS 'root'" "$(cat "$FDB/log")"
  grep -q "DROP USER IF EXISTS 'app'@'172.%'" "$FDB/log"
  grep -q 'image: nginx@sha256:aaaa' "$R/opt/app/compose.yaml"
  has "不恢复账号 other@'%'：对恢复的库没有授权"
  has "备份没收 /usr/local/bin/rclone"
  lacks "备份没收 /root/bp"
}

@test "新布局：系统配置留 .bak 后替换、不算冲突；工具箱与凭据保留本机的；env.conf 只按键合并" {
  make_v2; v2_local
  echo '#!/bin/sh # 新机的 opsget' > /tmp/opsget.new; cp /usr/local/bin/opsget /tmp/opsget.local
  restore restore "$V2" --no-start
  lacks "冲突"
  [ "$(cat "$R/etc/sys/sysfile.conf")" = from-original ]
  [ "$(cat "$R"/etc/sys.bak.*/sysfile.conf)" = written-by-init ]
  cmp /usr/local/bin/opsget /tmp/opsget.local                  # 正在用的工具箱不被原机的旧版换掉
  grep -q '原机的旧 opsget' /usr/local/bin/opsget.from-backup
  [ "$(cat /etc/ops-scripts/ref 2>/dev/null)" != v2026.01.01 ]  # 版本固定保留本机的
  grep -q '^NEW_KEY_FROM_ORIGINAL="yes"' /etc/ops-scripts/env.conf
  grep -q "^SVC_VW_DIR=$R/opt/vaultwarden" /etc/ops-scripts/env.conf
}

@test "新布局：/root/.ssh 换成原机的，恢复前能登录的公钥并回去" {
  make_v2; v2_local
  restore restore "$V2" --no-start
  grep -q 'AAAA-original-key' /root/.ssh/authorized_keys
  grep -q 'AAAA-bootstrap-key' /root/.ssh/authorized_keys
  [ "$(stat -c %a /root/.ssh)" = 700 ]
}

@test "新布局：正式恢复最后把 root 改成原机的并换用原机的 .my.cnf；演练不动 root" {
  make_v2; v2_local
  restore restore "$V2" --no-start --drill
  none "'root'@'localhost'" "$(cat "$FDB/log")"
  grep -q 'new-root' /root/.my.cnf
  OPS_YES=1 restore teardown
  rm -rf "$FDB"; v2_local
  restore restore "$V2" --no-start
  grep -q "ALTER USER 'root'@'localhost'" "$FDB/log"
  grep -q 'original-root' /root/.my.cnf
  grep -q 'new-root' /root/.my.cnf.bak.*
  has "root@localhost 已按原机设置"
  has "换成原机的（试连通过"
}

@test "新布局演练 + teardown：替换过的系统配置和 .ssh 都还原" {
  make_v2; v2_local
  restore restore "$V2" --no-start --drill
  [ "$(cat "$R/etc/sys/sysfile.conf")" = from-original ]
  OPS_YES=1 restore teardown
  [ "$(cat "$R/etc/sys/sysfile.conf")" = written-by-init ]
  [ "$(cat /root/.ssh/authorized_keys)" = 'ssh-ed25519 AAAA-bootstrap-key' ]
  [ ! -e "$R/opt" ]
  [ ! -e /usr/local/bin/opsget.from-backup ]
  [ -z "$(ls -d "$R"/etc/sys.bak.* 2>/dev/null)" ]
}

@test "新布局：两个包带同一个目录和库，只按较新的包放一次，.bak 只有一份且没嵌套" {
  make_v2 20260928_000000; local older=$V2
  make_v2 20260928_060000 'ssh-ed25519 AAAA-newer-key'
  v2_local
  restore restore "$older" "$V2" --no-start
  has "20260928_060000 的包里也有，用它的"
  [ "$(ls -d /root/.ssh.bak.* | wc -l)" = 1 ]
  [ ! -e /root/.ssh.bak.*/.ssh ]
  grep -q 'AAAA-bootstrap-key' /root/.ssh.bak.*/authorized_keys
  grep -q 'AAAA-newer-key' /root/.ssh/authorized_keys
  [ "$(grep -c '^IMPORT appdb' "$FDB/log")" = 1 ]
}

@test "两个包带同一个 compose 项目与同一批账号：锁版本、启动、建账号都只做一遍，手动步骤不重复" {
  fake_docker; fake_nginx
  make_v2 20260928_000000; local older=$V2
  make_v2 20260928_060000
  v2_local
  restore restore "$older" "$V2"
  [ "$(grep -c "^$R/opt/app|compose up -d$" /tmp/docker.calls)" = 1 ]
  [ "$(sed -n '/===== 镜像版本/,/^===== 写入配置/p' <<<"$output" | grep -c "$R/opt/app 的 app")" = 1 ]
  none 'are the same file' "$output"
  none '已恢复过，跳过' "$output"
  [ "$(grep -c "账号 app@'172.%'" <<<"$output")" = 1 ]
  [ "$(grep -c '备份没收 /usr/local/bin/rclone' <<<"$output")" = 1 ]
  has "20260928_060000 的包里也有这批账号，用它的"
}

@test "新布局：本机登录的管理账号（只有全局权限）也恢复；MariaDB 的 root 代理授权不当成跳过项" {
  make_v2; v2_local
  restore restore "$V2" --no-start
  [ -e "$FDB/user/bkroot@localhost" ]
  lacks "不恢复账号 ''"
  lacks "不恢复账号 root@'localhost'"
  none "PROXY" "$(grep -v '^GRANT PROXY' "$FDB/log" | grep PROXY)"
}

@test "new-api 包明确拒绝，指向 newapi-drill" {
  printf x > /tmp/pkgs/newapi_20260928_000000.7z
  restore check /tmp/pkgs/newapi_20260928_000000.7z
  [ "$status" -ne 0 ]
  has "ops/newapi-drill"
}

@test "LiteLLM 包明确拒绝，指向 litellm-drill 与包里的 RESTORE.md" {
  printf x > /tmp/pkgs/litellm_20260928_000000.7z
  restore check /tmp/pkgs/litellm_20260928_000000.7z
  [ "$status" -ne 0 ]
  has "ops/litellm-drill"
  has "RESTORE.md"
}

# ── 定时任务安装器 ──────────────────────────────────────────
cron_install() { run bash "$SRC/ops/install-backup-cron.sh" "$@"; }

@test "安装器：预演不写入；--apply 补 PATH、按时间表（UTC）写入、沿用原锁；再跑不重复" {
  local_stub vault-backup; local_stub newapi-fullbackup
  printf '%s\n' '30 3 * * * flock -w 3600 /var/lock/fullbackup.lock /usr/local/bin/vault-backup.sh >> /var/log/vault-backup-cron.log 2>&1' \
    '15 2 * * * /usr/local/bin/other.sh >/dev/null 2>&1' | crontab -
  crontab -l > /tmp/c0
  cron_install
  has "预演结束，未写入"
  crontab -l | diff /tmp/c0 -
  cron_install --apply
  crontab -l | head -1 | grep -q '^PATH='
  crontab -l | grep -qx '15 \* \* \* \* /usr/bin/flock -n /var/lock/fullbackup.lock /usr/local/bin/vault-backup.sh >> /var/log/vault-backup-cron.log 2>&1'
  crontab -l | grep -qx '30 4,10,16,22 \* \* \* /usr/bin/flock -n /var/lock/newapi-fullbackup-cron.lock /usr/local/bin/newapi-fullbackup.sh >> /var/log/newapi-fullbackup-cron.log 2>&1'
  crontab -l | grep -q '/usr/local/bin/other.sh'
  none 'hk-host-backup' "$(crontab -l)"
  [ "$(crontab -l | grep -c 'vault-backup.sh')" = 1 ]
  ls /root/ops-backups/crontab.* >/dev/null
  crontab -l > /tmp/c1
  cron_install --apply
  has "无需改动"
  crontab -l | diff /tmp/c1 -
}

@test "安装器：opsget 写法的旧行也换掉，日志路径里的同名不误伤" {
  local_stub vault-backup
  printf '%s\n' '0 1 * * * opsget backup/vault-backup' '0 9 * * * tail -5 /var/log/vault-backup.log > /tmp/x' | crontab -
  cron_install --apply
  none opsget "$(crontab -l)"
  crontab -l | grep -q 'tail -5 /var/log/vault-backup.log'
  [ "$(crontab -l | grep -c '/usr/local/bin/vault-backup.sh')" = 1 ]
}

@test "安装器：外层锁不用脚本自己的 /run/lock/<名>.lock（同一把锁会让备份一启动就退出）" {
  local_stub vault-backup; local_stub hk-host-backup
  printf '%s\n' '0 3 * * * /usr/bin/flock -n /run/lock/vault-backup.lock /usr/local/bin/vault-backup.sh' \
    '0 4 * * * flock -n /var/lock/hk-host-backup.lock /usr/local/bin/hk-host-backup.sh' | crontab -
  cron_install --apply
  none 'flock -n /(run|var)/lock/(vault|hk-host)-backup\.lock' "$(crontab -l)"
  crontab -l | grep -q 'flock -n /var/lock/vault-backup-cron.lock /usr/local/bin/vault-backup.sh'
  crontab -l | grep -qx '0 20 \* \* \* /usr/bin/flock -n /var/lock/hk-host-backup-cron.lock /usr/local/bin/hk-host-backup.sh >> /var/log/hk-host-backup-cron.log 2>&1'
  has "心跳监控的周期"
}

@test "安装器：litellm-fullbackup 每周日 UTC 20:40，旧行换掉，再跑不重复" {
  local_stub litellm-fullbackup
  echo '40 */6 * * * /usr/local/bin/litellm-fullbackup.sh >> /tmp/x.log 2>&1' | crontab -
  cron_install --apply
  crontab -l | grep -qx '40 20 \* \* 0 /usr/bin/flock -n /var/lock/litellm-fullbackup-cron.lock /usr/local/bin/litellm-fullbackup.sh >> /var/log/litellm-fullbackup-cron.log 2>&1'
  [ "$(crontab -l | grep -c 'litellm-fullbackup.sh')" = 1 ]
  none '^40 \*/6 ' "$(crontab -l)"
  has "litellm 与面板整机备份 1 周"
  crontab -l > /tmp/c1
  cron_install --apply
  has "无需改动"
  crontab -l | diff /tmp/c1 -
}

@test "安装器：panel-backup-create 每周日 UTC 19:30，锁与日志各用各的" {
  local_stub panel-backup-create
  cron_install --apply
  crontab -l | grep -qx '30 19 \* \* 0 /usr/bin/flock -n /var/lock/panel-backup-create-cron.lock /usr/local/bin/panel-backup-create.sh >> /var/log/panel-backup-create-cron.log 2>&1'
  has "litellm 与面板整机备份 1 周"
}

@test "安装器：装了 vault-backup / hk-host-backup 就换掉旧的 vw / xboard 行（命令前的环境变量照留、旧锁不沿用）；没装新的旧行不动" {
  local_stub hk-host-backup
  printf '%s\n' \
    '0 */6 * * * /usr/bin/flock -n /var/lock/vw-fullbackup-cron.lock /usr/local/bin/vw-fullbackup.sh >> /var/log/vw-fullbackup-cron.log 2>&1' \
    '20 */6 * * * MAIL_TO=ops-xboard@example.com /usr/bin/flock -n /var/lock/xboard-fullbackup-cron.lock /usr/local/bin/xboard-fullbackup.sh >> /var/log/xboard-fullbackup-cron.log 2>&1' | crontab -
  cron_install --apply
  crontab -l | grep -qx '0 20 \* \* \* MAIL_TO=ops-xboard@example.com /usr/bin/flock -n /var/lock/hk-host-backup-cron.lock /usr/local/bin/hk-host-backup.sh >> /var/log/hk-host-backup-cron.log 2>&1'
  none 'xboard-fullbackup' "$(crontab -l)"
  has "取代旧的 xboard-fullbackup 行"
  # vault-backup 还没装：旧的 vw 行留着，备份不断
  crontab -l | grep -q '/usr/local/bin/vw-fullbackup.sh'
  local_stub vault-backup
  cron_install --apply
  none 'vw-fullbackup\.sh' "$(crontab -l)"
  crontab -l | grep -qx '15 \* \* \* \* /usr/bin/flock -n /var/lock/vault-backup-cron.lock /usr/local/bin/vault-backup.sh >> /var/log/vault-backup-cron.log 2>&1'
}

@test "安装器：系统时区不是 UTC 时告警（cron 按系统时区解释时间表）" {
  local_stub vault-backup
  TZ=Asia/Shanghai cron_install
  has "系统时区不是 UTC"
  cron_install
  lacks "系统时区不是 UTC"
}

@test "安装器：一个备份脚本都没装时说清楚，不动 crontab" {
  echo '15 2 * * * /usr/local/bin/other.sh' | crontab -
  cron_install --apply
  has "一个备份脚本都没装"
  [ "$(crontab -l)" = '15 2 * * * /usr/local/bin/other.sh' ]
}

# ── SSH 两步验证 ─────────────────────────────────────────────
make_v2_2fa() {  # 在 make_v2 的新布局包里加上 Google 两步验证的 PAM 配置与 TOTP 密钥
  make_v2
  local s=/tmp/pkgsrc/v2
  mkdir -p "$s/rootfs/etc/pam.d"
  printf '%s\n' '@include common-auth' 'auth required pam_google_authenticator.so nullok' > "$s/rootfs/etc/pam.d/sshd"
  printf 'TOTPSECRET\n" TOTP_AUTH\n12345678\n' > "$s/rootfs/root/.google_authenticator"
  chmod 400 "$s/rootfs/root/.google_authenticator"
  printf '%s\t%s\t%s\t%s\n' /etc/pam.d/sshd 644 root:root file /root/.google_authenticator 400 root:root file \
    >> "$s/restore-manifest.tsv"
  rm -f "$V2"; seal "$s" "$V2" tar
}
fake_apt() {  # apt-get 只记录调用，不联网
  printf '#!/bin/sh\necho "$*" >> /tmp/apt.log\n' > /usr/local/bin/apt-get
  chmod 755 /usr/local/bin/apt-get; : > /tmp/apt.log
}

@test "SSH 两步验证：PAM 配置与 TOTP 密钥照原机放回，自动装 PAM 模块，提醒先用新窗口测试登录" {
  rm -f /etc/pam.d/sshd /root/.google_authenticator
  make_v2_2fa; v2_local; fake_apt
  restore restore "$V2" --no-start
  [ "$status" -eq 0 ]
  grep -q pam_google_authenticator /etc/pam.d/sshd
  [ "$(stat -c '%a %U' /root/.google_authenticator)" = "400 root" ]
  grep -q 'install .*libpam-google-authenticator' /tmp/apt.log
  has "另开一个窗口测试登录"
  lacks "先输密钥口令"
  lacks "/root/.google_authenticator 不在本机"
  rm -f /etc/pam.d/sshd /root/.google_authenticator
}

@test "SSH 两步验证：原机要求密钥 + 验证码时照实提示，模块装不上就说明连密钥也登不进" {
  rm -f /etc/pam.d/sshd /root/.google_authenticator /etc/ssh/sshd_config.d/90-ops-test-2fa.conf
  make_v2_2fa
  local s=/tmp/pkgsrc/v2
  mkdir -p "$s/rootfs/etc/ssh/sshd_config.d"
  printf '%s\n' 'Match User root' '  AuthenticationMethods publickey,keyboard-interactive' > "$s/rootfs/etc/ssh/sshd_config.d/90-ops-test-2fa.conf"
  printf '%s\t%s\t%s\t%s\n' /etc/ssh/sshd_config.d/90-ops-test-2fa.conf 644 root:root file >> "$s/restore-manifest.tsv"
  rm -f "$V2"; seal "$s" "$V2" tar
  v2_local
  printf '#!/bin/sh\necho "$*" >> /tmp/apt.log\nexit 100\n' > /usr/local/bin/apt-get; chmod 755 /usr/local/bin/apt-get; : > /tmp/apt.log
  restore restore "$V2" --no-start
  grep -q 'AuthenticationMethods publickey,keyboard-interactive' /etc/ssh/sshd_config.d/90-ops-test-2fa.conf
  has "否则密钥加验证码的登录会失败"
  has "模块不在时密钥也登不进"
  has "先输密钥口令，再输验证码"
  lacks "密钥登录不受影响"
  fake_apt
  rm -f /etc/pam.d/sshd /root/.google_authenticator /etc/ssh/sshd_config.d/90-ops-test-2fa.conf
}

@test "SSH：放回的配置过不了 sshd -t 时告警，要求修好之前不要重启 SSH" {
  rm -f /etc/pam.d/sshd /root/.google_authenticator
  make_v2_2fa; v2_local; fake_apt
  printf '#!/bin/sh\nexit 1\n' > /usr/local/bin/sshd; chmod 755 /usr/local/bin/sshd
  restore restore "$V2" --no-start
  has "sshd -t 没通过"
  has "修好 sshd 配置"
  rm -f /etc/pam.d/sshd /root/.google_authenticator
}

@test "SSH：原机没开两步验证时不装 PAM 模块，也不出相关提示" {
  rm -f /etc/pam.d/sshd /root/.google_authenticator
  make_v2; v2_local; fake_apt
  restore restore "$V2" --no-start
  none 'libpam-google-authenticator' "$(cat /tmp/apt.log)"
  lacks "验证码"
}

# ── SSH 来源 IP 放行名单 ─────────────────────────────────────
make_v2_ufw() {  # 在 make_v2 的包里加上原机的 sshd 端口与只放行两个 IP 的 ufw 规则
  make_v2
  local s=/tmp/pkgsrc/v2
  mkdir -p "$s/rootfs/etc/ssh" "$s/rootfs/etc/ufw"
  printf 'Port 2222\nPubkeyAuthentication yes\n' > "$s/rootfs/etc/ssh/sshd_config"
  printf '%s\n' '*filter' ':ufw-user-input - [0:0]' \
    '-A ufw-user-input -p tcp --dport 2222 -s 198.51.100.7 -j ACCEPT' \
    '-A ufw-user-input -p tcp --dport 2222 -s 203.0.113.9 -j ACCEPT' \
    '-A ufw-user-input -p tcp --dport 443 -j ACCEPT' 'COMMIT' > "$s/rootfs/etc/ufw/user.rules"
  printf '%s\t%s\t%s\t%s\n' /etc/ssh/sshd_config 644 root:root file /etc/ufw 755 root:root dir \
    >> "$s/restore-manifest.tsv"
  rm -f "$V2"; seal "$s" "$V2" tar
}
ufw_cleanup() { rm -rf /etc/ufw /etc/ufw.bak.* /etc/ssh/sshd_config.bak.*; }

@test "SSH 放行名单：当前会话的 IP 不在原机名单里时，给出带端口的放行命令" {
  ufw_cleanup; make_v2_ufw; v2_local
  SSH_CONNECTION="192.0.2.50 51000 10.0.0.2 2222" restore restore "$V2" --no-start
  has "原机的 SSH 放行名单里没有你现在的 IP（192.0.2.50）"   # 告警，所以退出码非零
  has "ufw allow from 192.0.2.50 to any port 2222 proto tcp"
  ufw_cleanup
}

@test "SSH 放行名单：当前会话的 IP 在名单里时不打扰" {
  ufw_cleanup; make_v2_ufw; v2_local
  SSH_CONNECTION="203.0.113.9 51000 10.0.0.2 2222" restore restore "$V2" --no-start
  has "SSH 放行名单里有你现在的 IP（203.0.113.9）"
  lacks "ufw allow from 203.0.113.9"
  ufw_cleanup
}

@test "安装器：旧行命令前的环境变量（MAIL_TO=...）照留到新行" {
  local_stub hk-host-backup
  printf '%s\n' '50 3 * * * MAIL_TO=ops-xboard@example.com flock -w 3600 /var/lock/xb.lock /usr/local/bin/hk-host-backup.sh >> /var/log/hk-host-backup-cron.log 2>&1' | crontab -
  cron_install --apply
  crontab -l | grep -qx '0 20 \* \* \* MAIL_TO=ops-xboard@example.com /usr/bin/flock -n /var/lock/xb.lock /usr/local/bin/hk-host-backup.sh >> /var/log/hk-host-backup-cron.log 2>&1'
  has "沿用旧行的环境变量 MAIL_TO=ops-xboard@example.com"
  crontab -l > /tmp/c1; cron_install --apply; has "无需改动"; crontab -l | diff /tmp/c1 -
}

@test "安装器：几个备份脚本共用的外层锁不沿用，各用各的（-n 下共用会互相挤掉）" {
  local_stub vault-backup; local_stub hk-host-backup; local_stub newapi-fullbackup
  printf '%s\n' \
    '30 3 * * * flock -w 3600 /var/lock/fullbackup.lock /usr/local/bin/vault-backup.sh >> /var/log/vault-backup-cron.log 2>&1' \
    '50 3 * * * flock -w 3600 /var/lock/fullbackup.lock /usr/local/bin/hk-host-backup.sh >> /var/log/hk-host-backup-cron.log 2>&1' \
    '10 4 * * * flock -w 3600 /var/lock/fullbackup.lock /usr/local/bin/newapi-fullbackup.sh >> /var/log/newapi-fullbackup-cron.log 2>&1' | crontab -
  cron_install --apply
  none 'fullbackup\.lock' "$(crontab -l)"
  crontab -l | grep -q -- '-n /var/lock/vault-backup-cron.lock /usr/local/bin/vault-backup.sh'
  crontab -l | grep -q -- '-n /var/lock/hk-host-backup-cron.lock /usr/local/bin/hk-host-backup.sh'
  crontab -l | grep -q -- '-n /var/lock/newapi-fullbackup-cron.lock /usr/local/bin/newapi-fullbackup.sh'
  has "原来和其他备份脚本共用外层锁 /var/lock/fullbackup.lock"
  crontab -l > /tmp/c1; cron_install --apply; has "无需改动"; crontab -l | diff /tmp/c1 -
}

# ── 宝塔 PostgreSQL（hk-host 1.1.0 起的包）──────────────────
PGB=/tmp/fakepg/bin
PGS=/tmp/fakepg/st
# 在 make_split 打出的 hk-host 包里加上 PostgreSQL：角色、openwebui 库（带 pgvector）、pg_hba.conf 与 auto.conf
add_pg_to_hk() {
  local s=/tmp/pkgsrc/hk
  mkdir -p "$s/db/pg" "$s/rootfs$R/pgdata" "$s/system/ref/pgsql"
  printf '%s\n' 'SET default_transaction_read_only = off;' 'CREATE ROLE openwebui;' \
    "ALTER ROLE openwebui WITH NOSUPERUSER LOGIN PASSWORD 'SCRAM-SHA-256\$4096:ow';" \
    'CREATE ROLE postgres;' "ALTER ROLE postgres WITH SUPERUSER LOGIN PASSWORD 'SCRAM-SHA-256\$4096:pg';" > "$s/db/pg-globals.sql"
  printf '%s\t%s\tUTF8\tC.UTF-8\tC.UTF-8\n' openwebui openwebui postgres postgres > "$s/db/pg-databases.tsv"
  pg_dump_body > "$s/db/pg/openwebui.dump"
  printf '%s\n' 'REVOKE ALL ON DATABASE "openwebui" FROM PUBLIC;' 'GRANT CONNECT ON DATABASE "openwebui" TO "openwebui";' \
    "ALTER DATABASE \"openwebui\" SET statement_timeout TO '60s';" > "$s/db/pg/openwebui.props.sql"
  [ -z "${PG_PROPS:-}" ] || printf '%s\n' "$PG_PROPS" > "$s/db/pg/openwebui.props.sql"
  [ "${PG_PROPS-x}" != none ] || rm -f "$s/db/pg/openwebui.props.sql"
  echo 'host openwebui openwebui 172.16.0.0/12 scram-sha-256' > "$s/rootfs$R/pgdata/pg_hba.conf"
  echo "listen_addresses = '*'" > "$s/rootfs$R/pgdata/postgresql.auto.conf"
  echo 17.11 > "$s/system/ref/pgsql/server_version"
  printf '%s\n' "db/pg-globals.sql	-	-	pg-globals" "db/pg/openwebui.dump	-	-	pg-db" \
    "$R/pgdata/pg_hba.conf	600	root:root	pg-conf" "$R/pgdata/postgresql.auto.conf	600	root:root	pg-conf" >> "$s/restore-manifest.tsv"
  seal "$s" "$HK" tar
}
pg_local() {  # 新机：宝塔已装好 PostgreSQL（数据目录有 PG_VERSION、默认的 pg_hba.conf），本机只有 postgres 角色
  fake_pg "$PGB" "$PGS"
  touch "$PGS/role/postgres"
  mkdir -p "$R/pgdata"; echo 17 > "$R/pgdata/PG_VERSION"; echo 'local all all trust' > "$R/pgdata/pg_hba.conf"
  printf '%s\n' "PG_BIN_DIR=$PGB" "PG_DATA_DIR=$R/pgdata" "PG_RESTART_CMD='touch $PGS/restarted'" >> /etc/ops-scripts/env.conf
}

@test "PostgreSQL：先导角色（本机的 postgres 不动），再按原属主、编码、排序规则建库导入；配置放回并重启 PostgreSQL" {
  make_split; add_pg_to_hk; v2_local; pg_local
  restore check "$HK" "$VA"
  echo "$output"
  has "openwebui.dump：PostgreSQL 导出，文件头完整"
  has "PostgreSQL 可用（17.11；原机 17.11）"
  [ ! -e "$PGS/role/openwebui" ]
  [ ! -d "$PGS/db/openwebui" ]         # check 不改本机
  fake_docker; fake_nginx                                                    # 不带 --no-start 才会真的重启 PostgreSQL
  restore restore "$HK" "$VA"
  echo "$output"
  [ "$status" -eq 0 ]
  [ -e "$PGS/role/openwebui" ]
  grep -q "SQL ALTER ROLE openwebui WITH NOSUPERUSER LOGIN PASSWORD 'SCRAM-SHA-256" "$PGS/log"
  none 'SQL (CREATE|ALTER) ROLE postgres' "$(cat "$PGS/log")"
  grep -qF "SQL CREATE DATABASE \"openwebui\" OWNER \"openwebui\" ENCODING 'UTF8' LC_COLLATE 'C.UTF-8' LC_CTYPE 'C.UTF-8' TEMPLATE template0" "$PGS/log"
  grep -qx 'RESTORE openwebui' "$PGS/log"
  # 先角色、再建库、再导入
  [ "$(grep -n '^SQL CREATE ROLE openwebui' "$PGS/log" | cut -d: -f1)" -lt "$(grep -n '^SQL CREATE DATABASE' "$PGS/log" | cut -d: -f1)" ]
  [ "$(grep -n '^SQL CREATE DATABASE' "$PGS/log" | cut -d: -f1)" -lt "$(grep -n '^RESTORE openwebui' "$PGS/log" | cut -d: -f1)" ]
  has "PostgreSQL 角色 1 个（含密码哈希；本机的 postgres 不动）"
  has "PostgreSQL 库 openwebui：2 张表"
  # 库本身的权限（原机 REVOKE CONNECT FROM PUBLIC）与设置在导入之后重放
  grep -qxF 'SQL REVOKE ALL ON DATABASE "openwebui" FROM PUBLIC;' "$PGS/log"
  grep -qxF 'SQL GRANT CONNECT ON DATABASE "openwebui" TO "openwebui";' "$PGS/log"
  [ "$(grep -n '^RESTORE openwebui' "$PGS/log" | cut -d: -f1)" -lt "$(grep -n '^SQL REVOKE ALL ON DATABASE' "$PGS/log" | cut -d: -f1)" ]
  has "PostgreSQL 库 openwebui：库级权限与设置照原机（3 条）"
  # 配置：宝塔的默认 pg_hba.conf 留 .bak 再换成原机的，放完重启
  grep -q 'scram-sha-256' "$R/pgdata/pg_hba.conf"
  ls "$R/pgdata"/pg_hba.conf.bak.* >/dev/null
  [ "$(stat -c %a "$R/pgdata/pg_hba.conf")" = 600 ]
  [ -e "$PGS/restarted" ]
  has "PostgreSQL 已按原机配置重启"
  # 重跑：库已恢复过，跳过
  rm -f "$PGS/restarted"; : > "$PGS/log"
  restore restore "$HK" "$VA"
  [ "$status" -eq 0 ]
  has "PostgreSQL 库 openwebui：已恢复过，跳过"
  none '^RESTORE' "$(cat "$PGS/log")"
}

@test "PostgreSQL 还没装：配置不放（不碰空的数据目录），角色和库列进手动步骤，其余照常恢复" {
  make_split; add_pg_to_hk; v2_local
  restore restore "$HK" "$VA" --no-start
  echo "$output"
  [ "$status" -eq 0 ]
  [ ! -e "$R/pgdata" ]
  has "本机还没装 PostgreSQL"
  has "在面板装 PostgreSQL（原机 17.11）并把 pgvector 编译装进去，再重跑本脚本导入角色和库"
  grep -qx 'IMPORT xboard' "$FDB/log"                                       # MySQL 那边照常
}

@test "PostgreSQL 库要的扩展（pgvector）本机没有：check 提示，restore 动手前就停，本机没有改动" {
  make_split; add_pg_to_hk; v2_local; pg_local
  touch "$PGS/no-ext-vector"
  restore check "$HK" "$VA"
  has "本机 PostgreSQL 没有这些库要的扩展（库:扩展）： openwebui:vector"
  restore restore "$HK" "$VA" --no-start
  [ "$status" -ne 0 ]
  has "pgvector 要手动编译装进宝塔的 PostgreSQL"
  [ ! -e "$PGS/role/openwebui" ]
  none '^IMPORT [a-z]' "$(cat "$FDB/log" 2>/dev/null)"
  grep -qx 'local all all trust' "$R/pgdata/pg_hba.conf"
}

@test "PostgreSQL：原机的排序规则本机建不出来就用默认的并告警；--no-start 时重启列进手动步骤" {
  make_split; add_pg_to_hk; v2_local; pg_local
  touch "$PGS/no-locale"
  restore restore "$HK" "$VA" --no-start
  echo "$output"
  has "PostgreSQL 库 openwebui：2 张表"
  has "按原机的排序规则 C.UTF-8 建不出来"
  grep -qF "SQL CREATE DATABASE \"openwebui\" OWNER \"openwebui\" ENCODING 'UTF8' TEMPLATE template0" "$PGS/log"
  has "重启 PostgreSQL 让放回的配置生效：touch $PGS/restarted"
  [ ! -e "$PGS/restarted" ]
}

@test "PostgreSQL：本机已有同名库、里面有表算冲突，不带 --force 拒绝" {
  make_split; add_pg_to_hk; v2_local; pg_local
  mkdir -p "$PGS/db/openwebui"; echo 5 > "$PGS/db/openwebui/tables"
  restore restore "$HK" "$VA" --no-start
  [ "$status" -ne 0 ]
  has "库已存在，有 5 张表"
  none '^RESTORE' "$(cat "$PGS/log")"
}

@test "演练 teardown：删掉恢复出来的 PostgreSQL 库与角色，本机原有的 postgres 角色不动" {
  make_split; add_pg_to_hk; v2_local; pg_local
  restore restore "$HK" "$VA" --no-start --drill
  echo "$output"
  [ -d "$PGS/db/openwebui" ]
  [ -e "$PGS/role/openwebui" ]
  OPS_YES=1 restore teardown
  echo "$output"
  [ ! -d "$PGS/db/openwebui" ]
  [ ! -e "$PGS/role/openwebui" ]
  [ -e "$PGS/role/postgres" ]
  has "删 PostgreSQL 库 openwebui"
  has "删 PostgreSQL 角色 openwebui"
}

@test "PostgreSQL 库级权限：重放出错就告警并说怎么补" {
  make_split; PG_PROPS='REVOKE ALL ON DATABASE "openwebui" FROM PUBLIC;
GRANT BROKEN;' add_pg_to_hk; v2_local; pg_local
  restore restore "$HK" "$VA" --no-start
  echo "$output"
  has 'ERROR:  syntax error at or near "BROKEN"'
  has "PostgreSQL 库 openwebui 的库级权限与设置没恢复完整"
}

@test "PostgreSQL 库级权限：旧包没有 .props.sql 时告警（连接权限回到默认）" {
  make_split; PG_PROPS=none add_pg_to_hk; v2_local; pg_local
  restore restore "$HK" "$VA" --no-start
  echo "$output"
  has "包里没有 openwebui.props.sql：PostgreSQL 库 openwebui 的连接权限是默认的（PUBLIC 能连）"
}

# 宝塔 Redis 的配置：本机没装 Redis 时不放（宝塔之后装 Redis 会覆盖或装失败），装了才放并提示重启
add_redis_to_hk() {
  local s=/tmp/pkgsrc/hk
  mkdir -p "$s/rootfs$R/redis"
  printf 'requirepass original-secret\n' > "$s/rootfs$R/redis/redis.conf"
  printf '%s\n' "$R/redis/redis.conf	600	root:root	file" >> "$s/restore-manifest.tsv"
  seal "$s" "$HK" tar
  printf '%s\n' "REDIS_DIR=$R/redis" "REDIS_SERVER_BIN=$R/redis/src/redis-server" >> /etc/ops-scripts/env.conf
}

@test "宝塔 Redis 还没装：redis.conf 不放（目录都不建），check 提示、恢复列进手动步骤" {
  make_split; add_redis_to_hk; v2_local
  restore check "$HK" "$VA"
  has "本机还没装宝塔 Redis：$R/redis 下的配置先不放"
  restore restore "$HK" "$VA" --no-start
  echo "$output"
  [ ! -e "$R/redis" ]
  has "在面板装好 Redis 后重跑本脚本，放回原机的 redis.conf（含密码）"
  lacks "重启宝塔 Redis"
}

@test "宝塔 Redis 装好了：redis.conf 换成原机的（600），提示重启 Redis" {
  make_split; add_redis_to_hk; v2_local
  mkdir -p "$R/redis/src"; printf '#!/bin/sh\n' > "$R/redis/src/redis-server"; chmod 755 "$R/redis/src/redis-server"
  echo 'requirepass panel-default' > "$R/redis/redis.conf"
  restore restore "$HK" "$VA" --no-start
  echo "$output"
  grep -qx 'requirepass original-secret' "$R/redis/redis.conf"
  [ "$(stat -c %a "$R/redis/redis.conf")" = 600 ]
  has "重启宝塔 Redis：/etc/init.d/redis restart"
  lacks "在面板装好 Redis 后重跑"
}
