# 测试

`opsctl.bats` 在一次性 Debian 12 容器里启动真实 sshd，覆盖 OpsDeck 受限账号、主机指纹、JSON 动作、审计和密钥吊销。它只使用容器内生成的测试密钥、密码与回环地址，不连接生产机。

`tests/run.sh` 一次跑完静态检查和端到端测试。需要 Linux 与 docker；Windows 开发机上在 WSL 里运行，命令见仓库根目录的 `CLAUDE.md`。CI 跑的是同一份。

| 文件 | 版本 | 作用 |
| --- | --- | --- |
| `run.sh` | 1.0.0 | 入口：`--lint` 只跑静态检查，`--e2e` 只跑端到端，第二个参数按用例名过滤 |
| `lint.sh` | 1.1.0 | 换行符、语法、shellcheck、VERSION 头（含脚本里的版本常量与头部一致）、MANIFEST、菜单归类、ENV-REQUIRED 键 |
| `Dockerfile` | — | 端到端用的一次性 Debian 12 环境 |
| `helpers.bash` | — | 模拟仓库、本地 HTTP 服务、脚本桩、断言 |
| `drive.py` | — | 在伪终端里运行交互命令并逐行送入按键（菜单读 `/dev/tty`，管道喂不进去） |
| `opsget.bats` | — | 引导器：安装、`-u`、固定旧版本、配置预检、菜单入口 |
| `opsbox.bats` | — | 菜单：界面、说明卡片、两段式与主机名确认、缺配置引导、各联动流程、向导进度 |
| `opsctl.bats` | — | 真实 sshd 隔离测试：安装、受限账号、动作协议、任务验收语义（service.control 停用、只写记录的模板做记录一致性验收）、审计与密钥吊销 |
| `opsctl-journal.py` | — | 测试容器内接收 journald 格式消息，供审计断言使用 |
| `opsctl-dev-server.py` | — | 启动一次性 SSH 联调容器及仅限回环端口的测试跳板 |
| `backup.bats` | — | 备份包公共函数（`lib/common.sh` 的 `bk_*`）：GFS 分级保留逐档校验与 60 天滚动、各包的档位与 UTC 包名、上传（含 `.sha256`）与按包清理、历史表只导结构（MySQL 与 SQLite）、rootfs 权限属主、解密密码排除、SQLite 在线备份、systemd 单元归类、MySQL 账号 SQL 格式、连不上 MySQL 时重试与告警原文、PostgreSQL 角色与库导出（没配跳过、重试、单库失败）、compose 的 `env_file`、`EXTRA_SNAPSHOT_EXCLUDES`、优先用宝塔自带的 MySQL 客户端、线上 SQLite 只读备份（真进程有锁、丢锁两种情况下都不删 `-wal`、不改 `-shm`，`-wal` 已被删时告警，路径转义）、`set -u` 兼容 |
| `backup-rotation.bats` | — | 新轮转的双盘独立上传、只读接管、配额与永久删除边界、Google `Other` 和面板 4/3 保留 |
| `fake-rclone.py` | — | 隔离网盘、配额、哈希、上传和删除故障注入 |
| `live-migrate.bats` | — | 真跑 `migrate/live-migrate` 与 `vault-backup`、`hk-host-backup` 的 `--local-only`（包里只有自己该收的东西、历史表只有结构）：旧机是这台容器（真 crontab、真出加密包），新机由假 ssh 扮演（只读与改防火墙的动作真跑，恢复、验收、停服只记录）；覆盖预检拒绝、演练不动旧机、切换暂停备份任务并停容器、回滚复原、放行名单的增删、DNS 复核 |
| `restore.bats` | — | 真跑 `migrate/restore-from-backup` 与 `ops/install-backup-cron`：现场打加密包，MySQL、PostgreSQL 换成记录语句的假实现，恢复一律 `--no-start`（PostgreSQL 重启那条用假 docker、假 nginx 走完整启动） |
| `litellm.bats` | — | 真跑 `backup/litellm-fullbackup`、`ops/litellm-drill`、`ops/verify-backup-pass`（含 `.sha256` 缺失与不符、网盘报不报 sha256 两种情况、面板整机备份目录）：ssh 在本机执行远端命令，docker、rclone、curl 换成假实现，7z 与公共库是真的；假 ssh 能注入握手超时、传到一半断开，验证重试与放弃 |
| `init-fstab.bats` | — | `init/` 01、02、04 的 fstab 校验归类（findmnt 换成桩）：三份 `fstab_verify` 一致、「systemd still uses the old version」算无害而真坏的挂载点照样算、01 与 02 写入后先 reload 再校验；真实 systemd 下的顺序另在特权容器里手动验证 |
| `linkcheck.bats` | — | 真跑 `ops/newapi-linkcheck`：curl、systemctl、sleep 换成假实现；覆盖不通先重探、重探恢复不报失败、两次都不通才报 `/fail`、内层重探仍不通才重启隧道 |
| `sqlite-holder.py` | — | 扮演开着 WAL 库的线上服务进程（可让它丢掉 POSIX 锁），`backup.bats` 用 |
| `fake-pg.bash` | — | 假的宝塔 PostgreSQL（`psql`、`pg_dump`、`pg_dumpall`、`pg_restore`）：记录调用、按状态目录作答，`backup.bats` 与 `restore.bats` 共用 |
| `newapi.bats` | — | 真跑 `backup/newapi-fullbackup`：ssh 在本机执行远端命令（SQLite 在线快照是真的），docker、rclone、curl 换成假实现；覆盖出包上传、线路抖动时的重试与放弃、落地机报错不重试、残留暂存清理 |

## 端到端怎么测

容器里起一个 HTTP 服务当作仓库：`main` 是当前工作区（包括没提交的改动），旧 tag 从 git 里取。每个用例开始前把机器恢复成「只装了 opsget」。

菜单调用的运维脚本换成**桩**：它只把自己被调用的方式记进 `/tmp/calls`，然后按指定的退出码退出。用例断言调用记录，例如「备份体检里云端校验失败时，接着调用了 mail-doctor」「没确认就没有 `--apply`」。

这证明的是菜单按正确的顺序、带正确的参数调用了脚本；运维脚本本身在真实服务上的行为不在这里测。

`restore.bats` 例外：它真跑恢复脚本，证明解包校验、包布局（含 hk-host 加 vault 两个包从零恢复前置机、历史表恢复后只有结构、从网盘取最新包）、PostgreSQL 的导入顺序与拦截（先角色后库、库级权限重放、缺扩展动手前停、没装 PostgreSQL 不碰数据目录）、宝塔 Redis 没装不放配置、冲突拦截、重跑、账号 host、镜像锁版本、`env.conf` 合并、时区、定时任务与演练清理的逻辑；真实 MySQL 导入、容器启动、nginx、宝塔、systemd 仍然测不到。

`litellm.bats` 同样真跑脚本：证明远端导出与校验的调用、包的内容与加密、上传校验、GFS 清理、失败时不出包、锁与心跳，以及演练的拦截、恢复顺序与清理；真实的 `pg_dump` / `pg_restore`、LiteLLM、SSH、rclone、Docker 测不到。

`live-migrate.bats` 也真跑：旧机的定时任务、容器停启、现做加密包、传包与 sha 核对、放行名单增删哪几条规则的判断（ufw 本身是记录调用的假实现）都是真执行的。同一台容器既当旧机又当新机，所以新机上会动服务、库、定时任务的动作（恢复、验收、停服）只记录不执行，这部分由 `restore.bats` 覆盖；两台真机器之间的 SSH（两步验证、放行名单生效）测不到。

## 新增用例

```bash
@test "两段式：确认后才带 --apply 执行" {
  stub ops/cleanup-tidy 0                  # 仓库路径、退出码、可选的 ENV-REQUIRED 键
  drive opsbox 5 1 "" y "" 0 q             # 按屏幕顺序送入按键
  calls_are "ops/cleanup-tidy" "ops/cleanup-tidy --apply"
}
```

写完先故意把被测逻辑改坏，确认用例会失败，再改回来。

断言一行一个检查。bats 靠 `set -e` 判失败，而 bash 不管 `a && b` 里前面那个的失败，也不管 `! 命令`：`[ -f x ] && [ -d y ]` 只有最后一个不成立才算失败，写在中间的 `! grep -q 词 文件` 永远不会让用例失败。

- 多个条件拆成多行：`[ -f x ]`、`[ -d y ]` 各占一行
- 「不能有」写成 `[ -z "$(grep -F 词 文件)" ]`，或用 `lacks`（查 `$output`）、各测试文件里的 `none <正则> <文本>`
- 「退出码必须非 0」用 `run 命令` 再 `[ "$status" -eq 1 ]`（写明期望的码，免得命令本身出错也算通过）

`if`、`for`、`while` 的条件和假实现脚本里的 `&&` 是有意的条件分支，不受此限。
