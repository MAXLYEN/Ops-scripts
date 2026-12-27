#!/usr/bin/env bats
# tests/init-fstab.bats — init/ 里 fstab 校验的归类（01、02、04 各带一份 fstab_verify）。
# findmnt 换成桩，给出 Debian 12 上真实出现过的输出。证明不了：真实 systemd 下写入、reload、回滚的顺序
# （那一段在带 systemd 的特权容器里手动验证过，见 init/CHANGELOG.md 2026-12-26）。

setup() {
  T=$(mktemp -d)
  mkdir -p "$T/bin"
  # 写完 fstab、还没 daemon-reload：systemd 提示一句；另有一个真坏的挂载点和 swapfile 的恒定误报
  cat > "$T/bin/findmnt" <<'SH'
#!/bin/sh
cat <<'OUT'
/
   [ ] target exists
none
   [W] your fstab has been modified, but systemd still uses the old version;
       use 'systemctl daemon-reload' to reload
/swapfile
   [W] non-bind mount source /swapfile is a directory or regular file
/mnt/bad
   [E] unreachable source: /dev/nope: No such file or directory

0 parse errors, 1 error, 2 warnings
OUT
SH
  chmod +x "$T/bin/findmnt"
}
teardown() { rm -rf "$T"; }

verify_of() {  # verify_of <脚本>：只取出它的 fstab_verify 来跑
  sed -n '/^fstab_verify() {/,/^}/p' "/src/init/$1" > "$T/fv.sh"
  PATH="$T/bin:$PATH" bash -c ". $T/fv.sh; fstab_verify"
}

@test "fstab 校验：01、02、04 的 fstab_verify 一字不差" {
  a=$(sed -n '/^fstab_verify() {/,/^}/p' /src/init/01-swap-memory.sh)
  [ -n "$a" ]
  [ "$a" = "$(sed -n '/^fstab_verify() {/,/^}/p' /src/init/02-system-network.sh)" ]
  [ "$a" = "$(sed -n '/^fstab_verify() {/,/^}/p' /src/init/04-verify.sh)" ]
}

@test "fstab 校验：「systemd still uses the old version」算无害，真坏的挂载点照样算问题" {
  for f in 01-swap-memory.sh 02-system-network.sh 04-verify.sh; do
    run verify_of "$f"
    [ "$status" -eq 0 ]
    grep -qx 'REAL=1' <<<"$output"
    grep -qx 'HARM=2' <<<"$output"
    grep -q '/mnt/bad: \[E\] unreachable source' <<<"$output"
    grep -q 'none: \[W\] your fstab has been modified' <<<"$(sed -n '/^HLIST=/,$p' <<<"$output")"
  done
}

@test "fstab 校验：01、02 写入 fstab 后、校验之前先 reload" {
  # 01：追加 swap 条目之后，下一次 fstab_real_count 之前要有 fstab_reload
  awk '/>> \/etc\/fstab/ {w=1} w && /fstab_reload/ {r=1} w && /POST_REAL=\$\(fstab_real_count\)/ {exit !r}' /src/init/01-swap-memory.sh
  awk '/>> \/etc\/fstab/ {w=1} w && /fstab_reload/ {r=1} w && /POST_REAL=\$\(fstab_verify/ {exit !r}' /src/init/02-system-network.sh
}
