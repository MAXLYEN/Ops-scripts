#!/bin/bash
# init/02-system-network.sh — 配置时区、网络、磁盘和内核参数
# VERSION: 1.2.2
# 1.2.2: 3b 写入 /proc 条目后先 systemctl daemon-reload 再校验：原先 Debian 12 上 findmnt 多报一句「systemd still uses the old version」，被算成新问题，条目被还原、重启后 hidepid 消失；这句提示另归为无害。还原后同样 reload。
# 1.2.1: 服务端口默认值改为 "80 443"，与 init/03 1.5.0 对任意来源放行的端口一致（原先是 10000:11000 50000:60000，机群已不再放行这些端口段）。临时端口重叠检查对单个端口同样成立（区间两端取到同一个数），逻辑未改。
# 1.2.0: 新增 /proc hidepid：普通用户看不到其他用户的进程与命令行（7z 在命令行传备份密码），写入 fstab 并立即生效。
# 用法: 以 root 执行；已存在的 env.conf 可覆盖服务端口（SVC_TCP_RANGES）。

set -e
[ "$(id -u)" -eq 0 ] || { echo "❌ 需要 root"; exit 1; }
TS=$(date +%Y%m%d-%H%M%S)
export DEBIAN_FRONTEND=noninteractive

# 已有 env.conf 时沿用其中的服务端口，避免与防火墙规划不一致；默认值与 init/03 相同。
# 可以是单个端口或 起:止 端口段，下面的临时端口重叠检查两种都认（单个端口两端是同一个数）。
SVC_RANGES="80 443"
[ -f /etc/ops-scripts/env.conf ] && . /etc/ops-scripts/env.conf 2>/dev/null || true
SVC_RANGES="${SVC_TCP_RANGES:-$SVC_RANGES}"

MEM_MB=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo)
CORES=$(nproc)
echo "════════ 02 · 系统与网络调优 ════════"
echo "内存 ${MEM_MB}MB | CPU ${CORES} 核 | 服务端口段 $SVC_RANGES"

# 将 Debian 光驱模板和 swapfile 语义误报单独归类；只把真实挂载错误计为失败。
fstab_verify() {
  local raw
  raw=$(findmnt --verify --verbose 2>&1)
  printf '%s\n' "$raw" | awk '
    # 无缩进且非计数行 = 一个挂载目标的小节标题
    /^[^ \t]/ && !/parse error/ {
      target = $0
      next
    }
    /\[E\]|\[W\]/ {
      msg = $0
      sub(/^[ \t]+/, "", msg)
      harmless = 0
      # /media/cdrom* 是 Debian 安装留下的模板条目，noauto 从不挂载
      if (target ~ /^\/media\/cdrom/) harmless = 1
      # findmnt 不理解 swap 语义，总把 swapfile 报成「非 bind 挂载源是普通文件」
      if (msg ~ /non-bind mount source/ && msg ~ /swap|swapfile/) harmless = 1
      if (target == "none" && msg ~ /non-bind mount source/) harmless = 1
      # 改完 fstab、systemd 还没 daemon-reload 时 findmnt 会提醒一句，不是挂载错误
      if (msg ~ /systemd still uses the old version/) harmless = 1
      if (harmless) { hn++; hlist = hlist "\n      " target ": " msg }
      else          { rn++; rlist = rlist "\n      " target ": " msg }
    }
    END {
      print "REAL=" rn
      print "HARM=" hn
      if (rn) printf "RLIST=%s\n", rlist
      if (hn) printf "HLIST=%s\n", hlist
    }'
}

# systemd 按 fstab 生成挂载单元：改完 fstab 先 reload 再校验，否则 findmnt 多报一句
# 「systemd still uses the old version」，重启时也按旧版挂载。没有 systemd 时跳过
fstab_reload() { [ -d /run/systemd/system ] && systemctl daemon-reload 2>/dev/null; return 0; }

fstab_report() {   # $1: 缩进前缀
  local pre="${1:-  }" out real harm
  out=$(fstab_verify)
  real=$(printf '%s\n' "$out" | sed -n 's/^REAL=//p')
  harm=$(printf '%s\n' "$out" | sed -n 's/^HARM=//p')
  if [ "${real:-0}" -eq 0 ]; then
    printf '%s✅ 真实挂载点校验通过\n' "$pre"
    [ "${harm:-0}" -gt 0 ] && \
      printf '%sℹ️  另有 %s 项已知无害（虚拟光驱模板 / swapfile 语义），不影响启动\n' "$pre" "$harm"
    return 0
  fi
  printf '%s❌ 真实挂载点有 %s 项问题:\n' "$pre" "$real"
  printf '%s\n' "$out" | sed -n '/^RLIST=/,$p' | sed '1s/^RLIST=//' | sed '/^HLIST=/,$d'
  [ "${harm:-0}" -gt 0 ] && \
    printf '%s（另有 %s 项已知无害，已忽略）\n' "$pre" "$harm"
  return 1
}
echo
echo "─ 1. 时区与时间同步 ─"
# 统一 UTC：多机日志时间戳可直接对比，cron 表达式跨机器语义一致。
# 注意数据库进程的 system_time_zone 是启动时读的，改完时区需重启数据库。
timedatectl set-timezone UTC 2>/dev/null || {
  rm -f /etc/localtime
  ln -sf /usr/share/zoneinfo/UTC /etc/localtime
  echo UTC > /etc/timezone
}
if systemctl list-unit-files 2>/dev/null | grep -qE '^(chrony|chronyd|ntpsec)\.service'; then
  echo "  检测到 chrony/ntpsec，保持现有时间同步方案不动"
else
  systemctl list-unit-files 2>/dev/null | grep -q systemd-timesyncd || {
    apt-get -o DPkg::Lock::Timeout=300 update -qq
    apt-get -o DPkg::Lock::Timeout=300 install -y -qq systemd-timesyncd
  }
  mkdir -p /etc/systemd/timesyncd.conf.d
  cat > /etc/systemd/timesyncd.conf.d/99-ntp.conf << 'INNER'
[Time]
NTP=time.cloudflare.com time.google.com
FallbackNTP=0.pool.ntp.org 1.pool.ntp.org
INNER
  timedatectl set-ntp true 2>/dev/null || true
  systemctl enable --now systemd-timesyncd >/dev/null 2>&1 || true
  systemctl restart systemd-timesyncd 2>/dev/null || true
fi
hwclock --systohc --utc 2>/dev/null || true
echo "  $(date -u '+%F %T UTC') | 已同步=$(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo 未知)"

echo
echo "─ 2. IPv4 优先解析 ─"
if ip -6 addr show scope global 2>/dev/null | grep -q inet6; then
  echo "  有全局 IPv6，本配置将实际生效"
else
  echo "  无全局 IPv6，写入但不产生实际影响"
fi
[ -f /etc/gai.conf ] && cp -a /etc/gai.conf "/etc/gai.conf.bak.$TS"
cat > /etc/gai.conf << 'INNER'
# IPv4-first —— 必须写完整表
# glibc 中只要存在任一 precedence，内置默认表即整体失效
label ::1/128 0
label ::/0 1
label 2002::/16 2
label ::/96 3
label ::ffff:0:0/96 4
precedence ::1/128 50
precedence ::/0 40
precedence 2002::/16 30
precedence ::/96 20
precedence ::ffff:0:0/96 100
INNER
for h in deb.debian.org github.com; do
  A=$(getent ahosts "$h" 2>/dev/null | head -1 | awk '{print $1}')
  case "$A" in
    "")      echo "  ⚠️  $h 解析失败" ;;
    *.*.*.*) echo "  ✅ $h → $A (IPv4)" ;;
    *)       echo "  ⚠️  $h → $A (IPv6 在前)" ;;
  esac
done

echo
echo "─ 3. SUID 加固 ─"
N=0
for f in /usr/bin/chfn /usr/bin/chsh /usr/bin/newgrp /usr/bin/gpasswd; do
  [ -e "$f" ] || continue
  if command -v dpkg-statoverride >/dev/null 2>&1; then
    dpkg-statoverride --list "$f" >/dev/null 2>&1 || {
      dpkg-statoverride --update --add root root 0755 "$f" 2>/dev/null && {
        echo "  已登记去除 SUID: $f"; N=$((N+1)); }
    }
  else
    [ -u "$f" ] && chmod u-s "$f" && { echo "  已去除 SUID: $f"; N=$((N+1)); }
  fi
done
[ "$N" -eq 0 ] && echo "  已全部处理过，无需变更"
echo "  （保留 mount/umount 的 SUID，摘除会破坏 fstab 的 user 选项）"

echo
echo "─ 3b. /proc 进程隐藏（hidepid）─"
# 普通用户看不到其他用户的进程，也就读不到它们的命令行。备份脚本经 7z -p 传密码
# （7z 没有别的可靠传法），没有这层保护时，同机任何用户（如被攻破的 www 站点）
# 在备份窗口内都能从 ps 读到备份密码。root 与各服务自身不受影响。
# 用 PROC_HIDEPID=0 关闭。已有 /proc 条目的 fstab 不改，只提示。
if [ "${PROC_HIDEPID:-1}" = 0 ]; then
  echo "  已按 PROC_HIDEPID=0 跳过"
else
  # 5.8 起用 invisible（连目录都不列出）；更早的内核只认数字写法
  KV=$(uname -r | awk -F. '{print $1*100+$2}')
  if [ "${KV:-0}" -ge 508 ]; then HP=invisible; else HP=2; fi
  # 显式写出 nosuid/nodev/noexec：写 defaults 会在 remount 时把它们冲掉
  PROC_LINE="proc /proc proc nosuid,nodev,noexec,relatime,hidepid=$HP 0 0"
  if grep -qE '^[[:space:]]*[^#[:space:]]+[[:space:]]+/proc[[:space:]]' /etc/fstab; then
    echo "  fstab 已有 /proc 条目，未改动: $(grep -E '^[[:space:]]*[^#[:space:]]+[[:space:]]+/proc[[:space:]]' /etc/fstab | head -1)"
  else
    PRE_REAL=$(fstab_verify | sed -n 's/^REAL=//p'); PRE_REAL=${PRE_REAL:-0}
    FBK=/etc/fstab.bak.$TS
    cp -a /etc/fstab "$FBK"
    printf '%s\n' "$PROC_LINE" >> /etc/fstab
    fstab_reload
    POST_REAL=$(fstab_verify | sed -n 's/^REAL=//p'); POST_REAL=${POST_REAL:-0}
    # 不带 hidepid 参数地 remount，逼 mount 按 fstab 的选项来 —— 能过才说明重启后也能生效
    if [ "$POST_REAL" -gt "$PRE_REAL" ] || ! mount -o remount /proc 2>/dev/null; then
      cp -a "$FBK" /etc/fstab
      echo "  ❌ fstab 新条目校验或 remount 失败，已还原自 $FBK"
    else
      echo "  已写入 fstab（备份 $FBK）: $PROC_LINE"
    fi
    fstab_reload   # 还原了的话，让 systemd 也回到还原后的版本
  fi
  if findmnt -no OPTIONS /proc | grep -q 'hidepid='; then
    echo "  ✅ 当前生效: $(findmnt -no OPTIONS /proc | grep -o 'hidepid=[a-z0-9]*')"
  else
    mount -o remount,hidepid=$HP /proc 2>/dev/null \
      && echo "  ✅ 已临时 remount 为 hidepid=$HP（未写入 fstab，重启后失效）" \
      || echo "  ⚠️  remount 失败，未启用"
  fi
  id polkitd >/dev/null 2>&1 && \
    echo "  ℹ️  装有 polkit：若出现授权异常，给 /proc 加 gid=<polkitd 的组> 让它能看到进程"
fi

echo
echo "─ 4. 磁盘调度器与预读 ─"
cat > /etc/udev/rules.d/60-disk-tuning.rules << INNER
# disk tuning $TS
# 注意：udev 的 KERNEL 不支持 | 分隔多模式，必须逐类分开写
ACTION=="add|change", KERNEL=="nvme[0-9]*n[0-9]*", ATTR{queue/scheduler}="none", ATTR{queue/read_ahead_kb}="256"
ACTION=="add|change", KERNEL=="sd[a-z]", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="mq-deadline", ATTR{queue/read_ahead_kb}="256"
ACTION=="add|change", KERNEL=="sd[a-z]", ATTR{queue/rotational}=="1", ATTR{queue/scheduler}="mq-deadline", ATTR{queue/read_ahead_kb}="1024"
ACTION=="add|change", KERNEL=="vd[a-z]", ATTR{queue/scheduler}="mq-deadline", ATTR{queue/read_ahead_kb}="256"
ACTION=="add|change", KERNEL=="xvd[a-z]", ATTR{queue/scheduler}="mq-deadline", ATTR{queue/read_ahead_kb}="256"
INNER
udevadm control --reload-rules
udevadm trigger --subsystem-match=block --action=change 2>/dev/null || true
sleep 2
BAD=0
for d in /sys/block/*; do
  n=$(basename "$d")
  case $n in loop*|ram*|sr*|zram*|dm-*) continue ;; esac
  [ -e "$d/queue/scheduler" ] || continue
  RA=$(cat "$d/queue/read_ahead_kb")
  ROT=$([ "$(cat "$d/queue/rotational" 2>/dev/null)" = 1 ] && echo HDD || echo SSD)
  echo "  $n ($ROT): $(sed 's/.*\[\(.*\)\].*/\1/' "$d/queue/scheduler") | 预读 ${RA}KB"
  case "$RA" in 256|1024) ;; *) BAD=1 ;; esac
done
[ "$BAD" -eq 1 ] && echo "  ⚠️  预读未按预期变化，设备名可能不匹配任何规则"

echo
echo "─ 5. 网络与拥塞控制 ─"
modprobe tcp_bbr 2>/dev/null || true
if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control; then
  CC=bbr
  mkdir -p /etc/modules-load.d
  echo tcp_bbr > /etc/modules-load.d/bbr.conf
  echo "  使用 BBR（已写 modules-load.d，重启自动加载）"
else
  CC=$(sysctl -n net.ipv4.tcp_congestion_control)
  echo "  ⚠️  内核不支持 BBR，保持 $CC"
fi
LO=32768; HI=49999
for r in $SVC_RANGES; do
  RS=${r%%:*}; RE=${r##*:}
  [ "$RS" -le "$HI" ] && [ "$RE" -ge "$LO" ] && \
    echo "  ⚠️  临时端口段 $LO-$HI 与服务端口 $r 重叠"
done
echo "  临时端口段 $LO-$HI（已避开 $SVC_RANGES）"
SOMAX=$((CORES*1024)); [ $SOMAX -lt 4096 ] && SOMAX=4096
BUF=33554432
cat > /etc/sysctl.d/99-zz-network.conf << INNER
# Network tuning - $TS
# zz 前缀确保排在 Debian 自带的 99-sysctl.conf 之后
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = $CC
net.core.somaxconn = $SOMAX
net.core.netdev_max_backlog = $((CORES*2000))
# socket 缓冲上限固定 32MB，不随总内存线性放大
net.core.rmem_max = $BUF
net.core.wmem_max = $BUF
net.ipv4.tcp_rmem = 4096 131072 $BUF
net.ipv4.tcp_wmem = 4096 16384 $BUF
net.ipv4.tcp_max_syn_backlog = $((CORES*2048))
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 30
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
# 避开服务端口段: $SVC_RANGES
net.ipv4.ip_local_port_range = $LO $HI
# tcp_max_tw_buckets 保持内核默认，调小会导致 TIME_WAIT 溢出
INNER

echo
echo "─ 6. 内核参数 ─"
PIDMAX=$((CORES*16384))
[ $PIDMAX -lt 65536 ] && PIDMAX=65536
[ $PIDMAX -gt 4194304 ] && PIDMAX=4194304
SHMMAX=$((MEM_MB*1024*1024/2))
cat > /etc/sysctl.d/99-zz-kernel.conf << INNER
# Kernel tuning - $TS
kernel.pid_max = $PIDMAX
# 176 = sync + remount-ro + 进程管理，不含 reboot/crash
kernel.sysrq = 176
kernel.core_uses_pid = 1
kernel.shmmax = $SHMMAX
# shmall 单位是页(4KB)，必须与 shmmax 换算一致
kernel.shmall = $((SHMMAX/4096))
fs.file-max = $((MEM_MB*256))
fs.inotify.max_user_watches = 524288
INNER
sysctl --system >/dev/null
echo "  已应用"

echo
echo "─ 7. 日志上限 ─"
LOGMAX=$(((MEM_MB/1024+1)*50))
[ $LOGMAX -lt 100 ] && LOGMAX=100
[ $LOGMAX -gt 500 ] && LOGMAX=500
mkdir -p /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/99-size.conf << INNER
[Journal]
SystemMaxUse=${LOGMAX}M
SystemMaxFileSize=$((LOGMAX/5))M
SystemKeepFree=200M
INNER
systemctl restart systemd-journald 2>/dev/null || true
journalctl --vacuum-size=${LOGMAX}M >/dev/null 2>&1 || true
echo "  上限 ${LOGMAX}MB"

echo
echo "─ 8. fstab 校验（本阶段只在 3b 追加 /proc 条目）─"
fstab_report "  " || true

echo
echo "════════ 验证实际生效值 ════════"
MIS=""
for kv in "net.ipv4.tcp_congestion_control=$CC" "net.core.default_qdisc=fq" \
          "net.core.somaxconn=$SOMAX" "net.core.rmem_max=$BUF" \
          "kernel.sysrq=176" "kernel.pid_max=$PIDMAX"; do
  k=${kv%%=*}; w=${kv#*=}
  g=$(sysctl -n "$k" 2>/dev/null)
  printf '  %-32s = %s\n' "$k" "$g"
  [ "$g" = "$w" ] || MIS="$MIS $k"
done
PR=$(sysctl -n net.ipv4.ip_local_port_range | tr -s '[:space:]' ' ' | sed 's/ $//')
printf '  %-32s = %s\n' net.ipv4.ip_local_port_range "$PR"
[ "$PR" = "$LO $HI" ] || MIS="$MIS net.ipv4.ip_local_port_range"
echo
if [ -n "$MIS" ]; then
  echo "  ⚠️  以下参数未生效，覆盖来源:"
  for k in $MIS; do
    echo "    $k:"
    grep -rln "^[[:space:]]*$k" /etc/sysctl.conf /etc/sysctl.d/ \
      /run/sysctl.d/ /usr/lib/sysctl.d/ 2>/dev/null | sed 's/^/      /'
  done
else
  echo "  ✅ 全部生效"
fi
echo
echo "⚠️  时区若刚从别的时区改成 UTC，记得重启数据库让 system_time_zone 跟上"
echo "✅ 阶段 02 完成"
