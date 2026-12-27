# 版本迭代记录

各文件独立编号。本次按现有头注释建立目录记录；旧注释未标日期的版本保持日期未记载，不补造历史。

## 2026-12-27：两步验证的注释照现状改

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `common.sh` | 1.6.3 → 1.6.4 | 只改注释：`bk_system` 收 `/etc/pam.d/sshd`、`/root/.google_authenticator` 处原写「两步验证只管密码登录」，前置机 2026-12-27 起 root 要密钥 + 验证码，改为两种情况都写明。代码不变 |

## 2026-12-27：线上 SQLite 只读备份，不再删掉服务的 WAL

生产 Komari 实测：进程对 `komari.db` 已经没有 POSIX 锁，备份时宿主机 `sqlite3` 普通方式打开再关闭，判断自己是最后一个连接，做检查点后删掉了 `-wal`、`-shm`；Komari 继续写已删除的 WAL，重启就丢，之后的备份也一直读到旧库。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `common.sh` | 1.6.2 → 1.6.3 | 新增 `bk_sqlite_uri`、`bk_sqlite_backup`（`file:…?mode=ro&readonly_shm=1`，不行退回 `mode=ro`；校验完整性；失败重试 3 次）、`bk_sqlite_detached_wal`（进程开着库而 `-wal` 已删时告警）；`bk_file` 的 `sqlite` 与 `bk_dir` 目录里的库都改用它 |

## 2026-12-20：上级目录整个进包时，不再误报 compose 项目没有备份

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `common.sh` | 1.6.1 → 1.6.2 | 新增 `bk_in_packed_dir`；`bk_compose_projects` 遇到上级目录以 `dir` 整个进包、且项目目录确实在 `rootfs/` 里时算已覆盖，不告警并记 `compose-project`。同名前缀不算；被 `EXTRA_SNAPSHOT_EXCLUDES` 排除的、只是软链接的、只收了 compose 配置的仍告警 |

## 2026-11-28：`EXTRA_SNAPSHOT_EXCLUDES` 对所有收进包的目录生效

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `common.sh` | 1.6.0 → 1.6.1 | 排除项改由 `bk_dir` 统一处理：内置先收的目录（`/etc/ufw`、`WWWROOT` 等）里写了排除也生效，原先只对 `EXTRA_SNAPSHOT_PATHS` 循环里的目录生效；通配原样交给 `find -path`；只在确有匹配时记进 `rootfs-skipped.txt`，同一行只记一次 |

## 2026-11-21：自动备份轮转入口

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `common.sh` | 1.5.2 → 1.6.0 | 新增 `bk_rotation_run`，由备份脚本显式调用已安装的轮转入口；旧上传和分级函数保留 |

## 2026-11-13：`bk_upload` 带上 rclone 报错原文；`ensure_rclone` 默认最低版本升到 1.76.0

2026-11-12 晚 OneDrive 个人版 `createUploadSession` 分片上传因微软后端 `tempauth` 故障返回 `HTTP 401`，`bk_upload` 原先将 `rclone copy` / `rclone check` 的 stderr 重定向到 `/dev/null`，日志和告警邮件里只看得到「上传失败」，看不出具体原因。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `common.sh` | 1.5.1 → 1.5.2 | `bk_upload` 在 `rclone copy` 或 `rclone check` 失败时，把 stderr 最后一行非空报错附在 `warn` 告警后面；`ensure_rclone` 默认 `RCLONE_MIN_VERSION` 从 `1.75.0` 升到 `1.76.0` |

## 2026-10-18：版本常量跟上头部

`OPS_COMMON_VERSION` 在 1.4.1、1.5.0 两次升级时都没跟着改，一直是 1.4.0。目前没有调用方读它，但它就是给调用方查版本用的，读到的会是错的。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `common.sh` | 1.5.0 → 1.5.1 | `OPS_COMMON_VERSION` 改为与 `# VERSION:` 头一致；`tests/lint.sh` 1.1.0 起检查两者一致。函数行为不变 |

## 2026-10-18：宝塔 PostgreSQL 进包

2026-10-17 前置机上线了 Open WebUI（数据在宝塔 PostgreSQL 17 的 openwebui 库，向量用 pgvector），LobeHub 也要用这套 PostgreSQL 和宝塔 Redis；hk-host 包原先只导 MySQL，这些都不在备份里，hk-host-backup 每晚报「compose 项目 /opt/open-webui 的数据没有备份」。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `common.sh` | 1.4.1 → 1.5.0 | 新增 `bk_pg`（角色 `pg_dumpall --globals-only`、每库 `pg_dump -Fc` 并 `pg_restore --list` 校验、库本身的权限与设置导成 `<库>.props.sql`（`bk_pg_props_sql`，已在 PostgreSQL 17.11 上验证生成再重放前后一致）、`pg-databases.tsv`、配置记 `pg-conf`、`postgresql.conf` 只作参考），`PG_BIN_DIR` 没配就跳过；`_bk_try` 统一 MySQL / PostgreSQL 的重试与报错原文；`bk_compose_env_files`，`bk_compose_projects` 收 `env_file` 引用的文件；`EXTRA_SNAPSHOT_EXCLUDES`；系统配置多收 `/etc/systemd/logind.conf.d` |

## 2026-10-16：MySQL 客户端优先用宝塔自带的；连不上时重试

2026-10-15 UTC 20:00 生产 hk-host-backup 失败：PATH 里的 `mysql` 变成了 MariaDB 客户端，它默认找 `/run/mysqld/mysqld.sock`，宝塔的 MySQL 在 `/tmp/mysql.sock`（`--defaults-file` 不读 `/etc/my.cnf`），于是「连不上 MySQL」；同一时间 vault-backup 走 TCP，照常成功。另外 newapi-linkcheck 单次不通就报 `/fail`，Healthchecks 收到失败信号立刻 DOWN，用户觉得「掉线率很高」——实际 10-11 到 10-15 每天 288 次全通，10-16 失败 2 次。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `common.sh` | 1.4.0 → 1.4.1 | 新增 `bk_mysql_bin`（优先 `/www/server/mysql/bin`，`BK_MYSQL_BIN_DIR` 可改）；`bk_mysql_ready` 连不上隔 `BK_MYSQL_RETRY_WAIT`（30）秒重试、共 `BK_MYSQL_TRIES`（3）次，告警带客户端路径和报错原文 |

## 2026-10-10：备份重新规划的公共部分

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `common.sh` | 1.3.0 → 1.4.0 | 新增 `BK_PKGS`、`bk_local_dir` / `bk_cloud_dir`（`<BACKUP_LOCAL_ROOT>/<包名>`、`<BACKUP_CLOUD_ROOT>/<包名>`）、`bk_stamp`（UTC，不看系统时区）、`bk_tiers`（按包的档位，`<包名>_KEEP_TIERS` 可改）、`bk_upload`（包与 `.sha256` 传到每个网盘并校验）、`bk_prune_all`；`bk_init` 把 `BACKUP_LOCAL_ROOT` 当落盘目录排除，结尾显式 `return 0`。用户 2026-10-10 确认的备份重新规划：OneDrive（5GB）快满，查下来 Server 包和 Xboard 包都是整台前置机、内容重复。按轻重缓急重排频率、重新拆包和命名，时间一律 UTC，旧包在新方案观察 24 小时通过后全部删除。 |

## 2026-10-10：历史数据只收表结构

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `common.sh` | 1.2.9 → 1.3.0 | `bk_mysql_dbs` 对清单里的历史表只导结构（先 `--ignore-table` 导全库，再 `--no-data` 补这几张表的结构），记进 `rootfs-skipped.txt`。默认清单 `bk_history_default`：Xboard 的日志、统计、负载曲线、审计、流量重置、失败队列，vaultwarden 的 `event`；`BACKUP_HISTORY_TABLES` 可整个改写，写成空就全收。新增 `bk_sqlite_strip`（在包里的 SQLite 副本上清空历史表）。起因：用户 2026-10-10 决定备份包只留核心资料和配置，日志、统计这类历史数据一律不要（OneDrive 只有 5GB）。表结构照留，恢复后应用照常启动，只是这些记录从零开始。订单、支付、佣金和 new-api 的调用明细 logs 和钱有关，不算历史，照留（logs 由用户确认保留）。 |

## 2026-10-09：面板入侵检测日志不进包

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `common.sh` | 1.2.8 → 1.2.9 | `bk_panel_data` 不收 `hids_data/log/`（含 `high/`），记进 `rootfs-skipped.txt`；`hids_data` 下的其余配置照收。起因：宝塔 10-01 升到 13.1.0 后，入侵检测每天在面板 `data/hids_data/log/` 新增一个约 250MB 的 `YYYY-MM-DD.json`（10-10 时整个目录 2.3G），vw、xboard 包各带一份，xboard 包从约 80KB 涨到 88MB、srvbak 从 6.7MB 涨到 94MB，5GB 的 OneDrive 用到 4.1GiB。与 1.2.4 不收 `system.db` 监控历史是同一类问题 |

## 2026-10-01：收尾时列出告警原文

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `common.sh` | 1.2.7 → 1.2.8 | `warn` 记下每条告警原文，`finish` 在「完成（N 条告警）」下面逐条再列一遍（`  - <原文>`，不带 `[警告]` 前缀，按这个前缀数告警的不会重复计数）；只累加了 `OPS_WARNINGS`、没走 `warn` 的（如 `08-post-start-check`），另起一行说明有几条。退出码不变。起因：2026-09-30 整套演练里 teardown 报了 1 条告警，原文早已滚出终端，演练机销毁后查不到是哪条 |

## 2026-09-30：按真机大演练（整套从零恢复）的发现修复

在两台临时机上按灾难恢复手册从零恢复了前置机、new-api 落地机和 LiteLLM，并把前置机到落地机的隧道串起来端到端调用成功。暴露出的问题里，下面这些在脚本侧修掉；手册侧的改动见 `docs/disaster-recovery.md`。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `common.sh` | 1.2.6 → 1.2.7 | 新增 `ensure_rclone`：rclone 缺失或低于 `RCLONE_MIN_VERSION`（默认 1.75.0）时，从 downloads.rclone.org 取当前版本，按同目录 `SHA256SUMS` 校验后装到 `/usr/local/bin/rclone`（`RCLONE_DL_BASE` 可换下载源，测试用）；新增 `rclone_version`、`ver_ge`。起因：备份包不收 rclone 二进制，新机从 apt 装到的是 Debian 12 的 1.60，对 OneDrive 能列目录、下载却报 `unauthenticated`，面板整机备份（只在 OneDrive）这条兜底路径因此断了；同一份授权换官方 1.75 立刻正常 |

## 2026-09-30：确认提示容忍空格、大小写与全角字符

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `common.sh` | 1.2.5 → 1.2.6 | 新增 `is_yes`：处理退格、去掉首尾空白（含回车、全角空格）、全角转半角、不分大小写后等于 `yes` 才算同意；空输入、`y`、`yess` 仍然不算。`confirm` 改用它。起因：生产机上一次确认明明输了 yes，却被当成「取消」（多半是前后带了空格或输入法字符） |

## 2026-09-29：面板的项目类站点进包

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `common.sh` | 1.2.4 → 1.2.5 | 新增 `bk_panel_projects`，由 `bk_system` 调用：收面板上级目录下的 `*_project`（反向代理项目 `proxy_project/sites/<站点>/<站点>.json` 等），每个不超过 5MB 才收，超过的记进 `rootfs-skipped.txt`。真机演练发现：面板把反向代理项目的记录放在这里，不收的话 nginx 照常转发，面板里却看不到、改不了这些站点 |

## 2026-09-29：面板监控历史不进包

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `common.sh` | 1.2.3 → 1.2.4 | 新增 `bk_panel_data`：面板 `data/` 照收，但 `system.db`（监控历史）只收表结构，`warning/`（漏洞扫描库）与 `firewall/GeoLite2-Country.json` 不收，都记进 `rootfs-skipped.txt`。生产机首轮新版备份里 rootfs 291MB，其中 `system.db` 209MB、`warning/` 28MB、GeoLite2 9MB；vw 与 xboard 包各带一份（压缩后 37MB 与 31MB），每 6 小时一次、按分级保留约 70 份，会在几周内塞满 5GB 的 OneDrive |

## 2026-09-28：LiteLLM 备份用到的公共函数

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `common.sh` | 1.2.2 → 1.2.3 | `bk_images` 可只列给定的容器（不给就和原来一样列全部），不存在的容器记 `-` 并告警；赋值失败不再让开着 `set -e` 的调用方中止。它只依赖 docker 与 `warn`，`litellm-fullbackup` 用 `declare -f` 把它送到节点上执行。新增 `vps_host_port`：按 `~/.vps-hosts.txt`（`user@host:端口`）取端口，主机整段比较、跳过注释，不会像正则匹配那样让 `1.2.3.4` 命中 `11.2.3.45`。`LITELLM_BACKUP_DIR` 算作备份落盘目录，vw / xboard 采集时不会把它收进包 |

## 2026-09-28：备份包收 SSH 两步验证

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `common.sh` | 1.2.1 → 1.2.2 | `bk_system` 新收 `/etc/pam.d/sshd` 与 `/root/.google_authenticator`（TOTP 密钥与应急码）。原机 SSH 的密码登录开了 Google 两步验证（密钥登录不需要验证码），缺这两样在新机上重启 SSH 后密码登录就过不去；密钥原样放回，手机上原来的验证器条目继续可用 |

## 2026-09-28：/usr/local/bin 同名文件不进包

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `common.sh` | 1.2.0 → 1.2.1 | `bk_usr_local_bin` 跳过与 `/usr/bin`、`/bin`、`/usr/sbin`、`/sbin` 同名的文件并记进 `rootfs-skipped.txt`。`/usr/local/bin` 在 PATH 里排在前面，这类文件（如调试用的 docker 桩）放回新机会遮住真命令。只收 `*.sh` 不可行：`opsget`、`opsbox` 没有扩展名 |

## 2026-09-28：备份包公共函数

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `common.sh` | 1.1.4 → 1.2.0 | 新增 `bk_*` 一组函数，供 `backup/` 下三个脚本共用：rootfs 采集与 `restore-manifest.tsv`（`bk_init`、`bk_file`、`bk_dir`、`bk_link`、`bk_opt`、`bk_system`、`bk_systemd_units`、`bk_compose_projects`），MySQL 全部账号（带密码哈希）与业务库导出（`bk_mysql_users`、`bk_mysql_dbs`），镜像 digest（`bk_images`），GFS 分级保留（`bk_gfs_select`、`bk_prune_local`、`bk_prune_remote`）。原有函数未改 |

## 2026-09-24：清理 shellcheck 警告

CI 的 shellcheck 门槛由 error 收紧到 warning。仓库根目录新增 `.shellcheckrc` 关闭 SC1090（source 的是运行时才存在的文件）。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `common.sh` | 1.1.3 → 1.1.4 | `sha_write` 改用 glob 收集文件：修正文件名含空格被拆开（校验和漏记）、子目录导致报错、空目录时 sha256sum 转读 stdin 卡住三个问题。`backup_file` 的 local 声明与赋值拆开；两个输出变量标注用途 |

## 2026-09-24：版本固定

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `common.sh` | 1.1.2 → 1.1.3 | 新增 `ops_base()`，按与 opsget 相同的顺序判定 ref 并给出云端地址 |

## 2026-09-24：注释与目录文档整理

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `common.sh` | 1.1.1 → 1.1.2 | 精简注释，同步库内版本常量 |

历史条目仅迁移原脚本头部已有的版本说明。保留在正文中的注释用于解释关键判断或写入配置文件。

## 既有版本（日期未记录）

### `common.sh`

- **1.1.1**：server_name 里的 IP 字面量、localhost、通配符不再被当成域名 ——
  面板会给站点的 server_name 带上 127.0.0.1，它进不了 wwwroot 也申不了证书。
  这类跳过项会列出来但不计告警：它是正常配置，不该污染告警计数。
- **1.1.0**：新增 scan_vhost_domains / resolve_domains —— 手维护的域名清单会双向漂移
  （多出废域名 = 噪音，漏掉真站点 = 静默不检查），统一在这里处理

后续更新按文件记录版本、日期、改动原因和行为变化。
