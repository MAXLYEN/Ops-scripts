# 版本迭代记录

各文件独立编号。本次按现有头注释建立目录记录；旧注释未标日期的版本保持日期未记载，不补造历史。

## 2026-12-27：komari.db 只读在线备份

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `hk-host-backup.sh` | 1.2.0 → 1.2.1 | `komari.db` 改用公共库 `bk_sqlite_backup`（公共库 1.6.3）：原先普通方式打开，Komari 进程的锁丢了时会删掉线上的 `-wal`、`-shm`；`-wal` 已被删掉时告警 |

## 2026-11-21：五类自动备份接入显式轮转

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `vault-backup.sh` | 1.0.1 → 1.1.0 | 显式启用后改用逐盘配额、已验证台账和本地缓冲轮转 |
| `hk-host-backup.sh` | 1.1.0 → 1.2.0 | 同上；OneDrive 采用 30 天保留上限 |
| `newapi-fullbackup.sh` | 2.0.1 → 2.1.0 | 显式启用后走统一轮转，未启用保持旧流程 |
| `litellm-fullbackup.sh` | 2.0.1 → 2.1.0 | 显式启用后走统一轮转，未启用保持旧流程 |

## 2026-10-18：hk-host 包加宝塔 PostgreSQL

2026-10-17 前置机上线了 Open WebUI（数据在宝塔 PostgreSQL 17 的 openwebui 库，向量用 pgvector），LobeHub 也要用这套 PostgreSQL 和宝塔 Redis；hk-host 包原先只导 MySQL，这些都不在备份里，hk-host-backup 每晚报「compose 项目 /opt/open-webui 的数据没有备份」。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `hk-host-backup.sh` | 1.0.1 → 1.1.0 | 调 `bk_pg` 导宝塔 PostgreSQL（连不上告警不中断）；`manifest.txt` 列出 `db/pg/` 与 PostgreSQL 版本；包里 `RESTORE.md` 写明先装同版本 PostgreSQL 与 pgvector；需要公共库 1.5.0 |

## 2026-10-16：MySQL 客户端优先用宝塔自带的

2026-10-15 UTC 20:00 生产 hk-host-backup 失败：PATH 里的 `mysql` 变成了 MariaDB 客户端，它默认找 `/run/mysqld/mysqld.sock`，宝塔的 MySQL 在 `/tmp/mysql.sock`（`--defaults-file` 不读 `/etc/my.cnf`），于是「连不上 MySQL」；同一时间 vault-backup 走 TCP，照常成功。另外 newapi-linkcheck 单次不通就报 `/fail`，Healthchecks 收到失败信号立刻 DOWN，用户觉得「掉线率很高」——实际 10-11 到 10-15 每天 288 次全通，10-16 失败 2 次。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `hk-host-backup.sh` | 1.0.0 → 1.0.1 | mysql / mysqldump 用 `bk_mysql_bin` 选；连不上 MySQL 重试并带报错原文（公共库 1.4.1） |
| `vault-backup.sh` | 1.0.0 → 1.0.1 | mysql / mysqldump 用 `bk_mysql_bin` 选 |

## 2026-10-10：上传校验连 .sha256 一起比

用户 2026-10-10 要求「所有备份文件都要 sha256」：五类包（vault、hk-host、newapi、litellm、面板整机）在本机和两个网盘都配 `.sha256`，每周校验要核对，恢复与演练下载后要核对。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `newapi-fullbackup.sh` | 2.0.0 → 2.0.1 | 上传后的校验连 `.sha256` 一起比 |
| `litellm-fullbackup.sh` | 2.0.0 → 2.0.1 | 同上 |

## 2026-10-10：备份重新规划（四类包、UTC、去重）

用户 2026-10-10 确认的备份重新规划：OneDrive（5GB）快满，查下来 Server 包和 Xboard 包都是整台前置机、内容重复。按轻重缓急重排频率、重新拆包和命名，时间一律 UTC，旧包在新方案观察 24 小时通过后全部删除。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `vault-backup.sh` | 新增 → 1.0.0 | 只收 Vaultwarden（库、`data/`、`vaultwarden.env`、compose），每小时 :15。包名 `vault_YYYYMMDD_HHMMSS.7z`（UTC），本机 `/box/backup/vault`，网盘 `Backups/vault`，配 `.sha256`；全留 3 天 → 每天到 30 天 → 每周到 90 天 → 每月 |
| `hk-host-backup.sh` | 新增 → 1.0.0 | 前置机整机：系统（`bk_system`）、面板、nginx 与证书、ufw、全部账号与业务库（Xboard 等，Vaultwarden 的库除外）、Xboard 目录、Komari、SubConverter、站点，每天 20:00。由 vw 包与 xboard 包合并去重；不再带旧布局副本。每天 1 份到 30 天 → 每周到 90 天 → 每月 |
| `newapi-fullbackup.sh` | 1.4.0 → 2.0.0 | 目录改为 `/box/backup/newapi`、`Backups/newapi`（不再读 `NEWAPI_BAK_DIR` / `NEWAPI_CLOUD_DIR`）；每 6 小时（04:30 起）；全留 3 天；历史表清单加上 `audit_logs`、`perf_metrics` |
| `litellm-fullbackup.sh` | 1.2.0 → 2.0.0 | 目录改为 `/box/backup/litellm`、`Backups/litellm`（不再读 `LITELLM_BACKUP_DIR` / `LITELLM_CLOUD_DIR`）；每周日 20:40；每周 1 份到 90 天 → 每月 |
| `vw-fullbackup.sh`、`xboard-fullbackup.sh` | 删除 | 由上面两个取代。回滚用 `opsget --pin v2026.10.10`，那个 tag 里还有它们 |

## 2026-10-10：历史数据只收表结构

起因：用户 2026-10-10 决定备份包只留核心资料和配置，日志、统计这类历史数据一律不要（OneDrive 只有 5GB）。表结构照留，恢复后应用照常启动，只是这些记录从零开始。订单、支付、佣金和 new-api 的调用明细 logs 和钱有关，不算历史，照留（logs 由用户确认保留）。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `vw-fullbackup.sh` | 2.6.0 → 2.7.0 | vaultwarden 的 `event` 只导结构；komari.db 的 `logs`、`task_results` 在包里的副本上清空（`clients`、`sessions`、`offline_notifications` 等照留）。包里其余业务库（含 xboard）由公共库按清单处理 |
| `xboard-fullbackup.sh` | 2.5.0 → 2.6.0 | 自己的库：`v2_log`、`v2_mail_log`、`v2_stat`、`v2_stat_server`、`v2_stat_user`、`v2_server_machine_load_history`、`v2_admin_audit_log`、`v2_traffic_reset_logs`、`failed_jobs` 只导结构（`v2_user` 的已用流量、`v2_order`、`v2_payment`、`v2_commission_log`、`v2_gift_card_usage`、`migrations` 照导） |
| `newapi-fullbackup.sh` | 1.3.0 → 1.4.0 | `quota_data`（按 logs 汇总的按小时用量，可重算）在落地机的快照副本上清空；`logs` 照留；数据目录里的程序日志 `logs/` 不进包 |
| `litellm-fullbackup.sh` | 1.1.0 → 1.2.0 | `LiteLLM_SpendLogs`、`LiteLLM_Daily*Spend`、`LiteLLM_HealthCheckTable`、`LiteLLM_ErrorLogs`、`LiteLLM_AuditLog` 只导结构；key / user / team 表里的累计花费照导 |

## 2026-10-05：经 SSH 拉取的备份在线路抖动时自动重试

生产上 LiteLLM 备份 10-03、10-05 两次在 12:40 UTC 那轮失败（一次导出时连接卡住 17 分钟后断开，一次 SSH 握手超时），new-api 备份 10-05 14:05 那轮传到一半断开。两台节点当时负载、内存正常，sshd 没有限流，出事都在北京时间晚高峰，下一轮又都正常；判断是前置机到节点的线路短时丢包（推断，未在晚高峰实测确认）。一次抖动就让整轮失败、发告警，LiteLLM 还要等 6 小时才有下一份。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `litellm-fullbackup.sh` | 1.0.0 → 1.1.0 | 连接探测和拉取快照遇到 SSH 握手超时、传到一半断开（ssh 退出码 255）时，隔 `BACKUP_SSH_RETRY_WAIT` 秒（默认 180）重试，最多 `BACKUP_SSH_TRIES` 次（默认 3），每次重新拉；都失败才报失败并说明试了几次。重试后成功只记日志，不算告警。节点上的命令自己报错（pg_dump 失败等）不重试。节点上被中断的拉取留下的临时目录：断开时尽量当场删，超过 2 小时的下次开始前清掉 |
| `newapi-fullbackup.sh` | 1.2.0 → 1.3.0 | 同上（落地机上的临时目录里是整库副本，落地机盘小，更要清） |

## 2026-09-30：按真机大演练（整套从零恢复）的发现修复

在两台临时机上按灾难恢复手册从零恢复了前置机、new-api 落地机和 LiteLLM，并把前置机到落地机的隧道串起来端到端调用成功。暴露出的问题里，下面这些在脚本侧修掉；手册侧的改动见 `docs/disaster-recovery.md`。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `newapi-fullbackup.sh` | 1.1.0 → 1.2.0 | 包里 `RESTORE.md` 的「起容器」改为用一段 python 从 `container-inspect.json` 生成 `docker run`（环境变量、端口、挂载、重启策略、镜像都照原容器）。原先手写的示例漏了原机另加的 `STREAMING_TIMEOUT`。另写明后台要用正式域名登录（Turnstile、通行密钥绑定域名，`IP:3000` 登不上），以及渠道测试失败时分清「地区不支持」与「key 绑了来源 IP」 |

## 2026-09-28：只在本地出包（一键迁移用）

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `vw-fullbackup.sh` | 2.5.0 → 2.6.0 | 新增 `--local-only <目录>`：包写到该目录（该目录也不进包），不上传、不清理、不报心跳、不发告警；防重入锁改为等上一轮结束（最多 2 小时），因为调用方等着要包。不带参数时行为不变；参数写错直接退出，不出包 |
| `xboard-fullbackup.sh` | 2.4.1 → 2.5.0 | 同上 |

## 2026-09-28：LiteLLM 节点备份

LiteLLM 节点原先没有任何备份：面板里加的模型与上游 Key 存在 Postgres 里、用 `LITELLM_SALT_KEY` 加密，节点一丢、或 `.env` 一丢，就只能重新部署、重新填，存量凭据永远解不开。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `litellm-fullbackup.sh` | 新增 → 1.0.0 | 在汇总机运行，SSH 到 `LITELLM_HOST`（端口取 `LITELLM_SSH_PORT` → `~/.vps-hosts.txt` → 22）。节点上 `docker exec litellm-postgres pg_dump -U litellm -Fc litellm` 一致性导出（不复制运行中的 `pgdata/`），用容器自己的 `pg_restore --list` 读一遍、算校验和，读不开或导出为空整轮失败；拉回后核对 `PGDMP` 文件头与校验和，目录里没有 `LiteLLM_ProxyModelTable` 的数据时告警。工作目录除 `pgdata/` 与日志外全收（`.env` 缺 `LITELLM_SALT_KEY` 时失败）。三个容器的镜像与 RepoDigest（公共库的 `bk_images` 送到节点上执行）、`docker inspect`，并生成镜像换成 digest 的 `system/docker-compose.pinned.yml`。Redis 只是缓存且关了持久化，不备份。包里的 `RESTORE.md` 自包含：装 docker → 先放回工作目录与 `.env` → `docker compose up -d postgres` → `pg_restore --clean --if-exists` → 按 digest 起全部 → `/health/liveliness` 与带 master key 列模型，并在开头警告盐值必须用原来那一个（附指纹）。7z `-mhe=on` 加密、`.sha256` 旁注、逐个远端上传并校验、GFS 分级保留（档位与 vw / xboard 共用，任一远端失败不清理）、防重入锁、心跳 `LITELLM_HEARTBEAT_URL`。 |

## 2026-09-28：xboard 包不再带指标库

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `xboard-fullbackup.sh` | 2.4.0 → 2.4.1 | 导出其余业务库时跳过 `METRICS_DB_NAME`（默认 `metrics`），与 `vw-fullbackup` 一致。2.4.0 漏了这一项，每 6 小时会把整个 Komari 指标库（生产机上约 185MB）打进包并上传两个网盘，而按方案它只留本地。 |

## 2026-09-28：整机可还原的包结构与分级保留

目标：新机按包还原后与原机一致，还原尽量自动。包结构、覆盖范围与保留规则见 [README.md](README.md)。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `vw-fullbackup.sh` | 2.4.0 → 2.5.0 | 新增 `rootfs/`、`restore-manifest.tsv`、`images.tsv`、`db/mysql-users.sql`（全部账号带密码哈希）、其余业务库 dump；系统配置补齐 SSH（含主机密钥与 root 私钥）、fail2ban、sysctl、面板整个 `vhost/`（旧版漏了 proxy、rewrite、extension、well-known）、面板 `config/` 与 `data/`、nginx 主配置、自定义 systemd 单元等。业务数据硬链接进 rootfs，包不变大。清理改为 GFS 分级保留，上传有失败时不清理。加防重入锁。 |
| `xboard-fullbackup.sh` | 2.3.3 → 2.4.0 | 同上的 rootfs、还原清单、账号与业务库、镜像 digest；整个 Xboard 目录进 rootfs；新增 crontab（旧版没收）。**包内改为先打 `payload.tar.gz` 再 7z 加密**：7z 不记属主，旧版解开后容器数据属主全变 root（RESTORE.md 里「Redis 属主修复」即因此而来）；包内路径不变，多解一层。上传失败时不清理，GFS 分级保留，防重入锁。 |
| `newapi-fullbackup.sh` | 1.0.4 → 1.1.0 | GFS 分级保留（全留 2 天，供每小时一次使用），任一远端上传失败时不清理；远端生成 `images.tsv`；防重入锁 |

## 2026-09-28：告警邮件配置与 new-api 隧道单元进每日包

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `vw-fullbackup.sh` | 2.3.8 → 2.4.0 | 包内新增 `system/msmtprc`（以 600 写入暂存区，原文件可能是 640）与 `system/systemd/<单元>`（取自 `NEWAPI_TUNNEL_UNIT`，连同 `<单元>.d/` drop-in；不按 `*tunnel*` 通配猜测）。缺 msmtprc 且配置了 `MAIL_TO`、或配置的单元文件不存在时计一条告警；未配置对应项则只记日志、不告警。`RESTORE.md` 补还原步骤：msmtprc 归位并 `chmod 600`、隧道单元 `daemon-reload && enable --now`，并提示 SSH 私钥与 host key 不在包内 |

## 2026-09-25：低风险问题清理

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `newapi-fullbackup.sh` | 1.0.3 → 1.0.4 | `umask 077`：解包期间暂存区原先有几秒对其他用户可读，其中 `one-api.db` 含上游渠道 Key；成品包也改为 600。webhook 的 JSON 改为正确转义（正文含引号或换行时原先生成非法 JSON，webhook 发送失败） |
| `xboard-fullbackup.sh` | 2.3.2 → 2.3.3 | option 文件的 `password` 加双引号并转义 `\` 与 `"`（含 `#` 时原先会被当注释截断）；`ASSETS_SITE` 为空时原先会把整个 wwwroot 收进包，现改为跳过并记录 |

## 2026-09-24：备份暂存区收紧权限

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `vw-fullbackup.sh` | 2.3.7 → 2.3.8 | 开头设 `umask 077`。原先暂存目录 755、生成文件 644，备份窗口内明文数据库 dump、含环境变量密钥的 `docker inspect`、证书私钥与 `payload.tar.gz` 对本机任何用户可读（生产机备份目录整条路径均为 755，已确认可达）。现在新建目录 700、文件 600，成品 7z 也为 600。修正「env.conf 里没有密码」的注释 |

## 2026-09-24：清理 shellcheck 警告

CI 的 shellcheck 门槛由 error 收紧到 warning。仓库根目录新增 `.shellcheckrc` 关闭 SC1090（source 的是运行时才存在的文件）。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `newapi-fullbackup.sh` | 1.0.2 → 1.0.3 | 未使用的重试计数改为 `_`，执行逻辑未变 |
| `vw-fullbackup.sh` | 2.3.6 → 2.3.7 | 清单里的站点列表由 `ls | xargs basename` 改为 glob 循环，输出不变 |

## 2026-09-24：dump 校验改看解压内容

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `vw-fullbackup.sh` | 2.3.5 → 2.3.6 | 原 `[ -s x.sql.gz ]` 恒为真（gzip 压缩空输入也有 20 字节头），空 dump 会被放行。改为解压后统计 `CREATE TABLE`：为 0 则中止；末尾缺 `-- Dump completed` 标记则告警（与 `xboard-fullbackup.sh` 一致）。成功日志附带表数。先读完整个流再判断，避免 pipefail 下 `zcat \| grep -q` 的 SIGPIPE 把好 dump 判坏 |

## 2026-09-24：修正 2.3.4 数据库导出失败

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `vw-fullbackup.sh` | 2.3.4 → 2.3.5 | 2.3.4 用 `--defaults-extra-file` 传密码，但 MySQL 之后还会读 `~/.my.cnf`，其中 `[client]` 的 root 密码覆盖了 vaultwarden 的密码，mysqldump 报 `Access denied (using password: YES)`，备份中止。改用 `--defaults-file` 只读临时文件，先 `!include` 存在的 `/etc/my.cnf`、`/etc/mysql/my.cnf` 保留全局设置，password 放在最后。**2.3.4 不要使用** |

## 2026-09-24：凭据移出进程命令行

同机任何用户都能读 `/proc/*/cmdline`；面板上以 www 运行的站点被攻破后，可在任务运行窗口拿到凭据。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `vw-fullbackup.sh` | 2.3.3 → 2.3.4 | 数据库密码改写入 `mktemp` 建的 600 临时 option 文件，经 `--defaults-extra-file` 传给 mysqldump/mysql，退出时删除；7z 的 `-p` 暂未处理 |

## 2026-09-24：注释与目录文档整理

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `newapi-fullbackup.sh` | 1.0.1 → 1.0.2 | 精简注释，执行逻辑未变 |
| `vw-fullbackup.sh` | 2.3.2 → 2.3.3 | 精简注释，执行逻辑未变 |
| `xboard-fullbackup.sh` | 2.3.1 → 2.3.2 | 精简注释，执行逻辑未变 |

历史条目仅迁移原脚本头部已有的版本说明。保留在正文中的注释用于解释关键判断或写入配置文件。

## 既有版本（日期未记录）

### `newapi-fullbackup.sh`

- **1.0.1**：rclone check 两边都必须是目录，原先传单个文件路径导致 "is a file not a directory" 误报失败

### `vw-fullbackup.sh`

- **2.3.1**：ENV-REQUIRED 里的密码键改写成 BACKUP_PASS_FILE|VW_PASS_FILE 二选一 ——
  脚本内部本就有回落，声明按字面写会让 opsget 把能跑的机器拦下来。
- **2.3.0**：备份加密密码改读 BACKUP_PASS_FILE，VW_PASS_FILE 作回落。原来两个备份
  脚本共用 VW_PASS_FILE，一台只跑 Xboard、根本没有 Vaultwarden 的机器
  也被要求填一个名字里带 VW 的键，报错时人会先去找 Vaultwarden 在哪。
  老机器的 env.conf 不用改。
- **2.2.1**：头部加 ENV-REQUIRED 声明，供 opsget 按需预检配置项（脚本逻辑未变）
- **2.2.0**：加反向监控心跳（dead man's switch）。正向告警盖不住「脚本压根没跑」
  —— 宕机、cron 挂掉、crontab 被面板重写，这三种情况一封邮件都不会有。
  心跳由外部观察者盯着：约定时间没收到就由它告警。
- **2.1.0**：告警发送加重试与落盘兜底 —— 实测遇到过一次瞬时 ENETUNREACH，
  单次网络抖动不该让告警丢掉（告警丢了 = 静默失效）
- **2.0.0**：环境相关的值全部外置到 /etc/ops-scripts/env.conf，**主体逻辑一行未动**。
  RESTORE.md 里的账号 host 从写死的 '%' 改为按配置生成，并补了三处提醒。

### `xboard-fullbackup.sh`

- **2.3.1**：ENV-REQUIRED 里的密码键改写成 BACKUP_PASS_FILE|VW_PASS_FILE 二选一 ——
  脚本内部本就有回落，声明按字面写会让 opsget 把能跑的机器拦下来。
- **2.3.0**：备份加密密码改读 BACKUP_PASS_FILE，VW_PASS_FILE 作回落。这台机器可能
  根本没有 Vaultwarden，却被要求填一个名字里带 VW 的键 —— 报错时人会
  先去找 Vaultwarden 在哪。老机器的 env.conf 不用改。
- **2.2.2**：头部加 ENV-REQUIRED 声明，供 opsget 按需预检配置项（脚本逻辑未变）
- **2.2.1**：XBOARD_SITES 留空时改为**自动扫描 vhost 目录**收集全部站点与证书。
  写死列表的毛病是：每次在面板增删域名都要记得同步改配置，
  忘了就报假警（或更糟——静默漏备份一个站）。
- **2.2.0**：加反向监控心跳（同 vw-fullbackup）
- **2.1.0**：告警发送加重试与落盘兜底（同 vw-fullbackup，实测遇到过瞬时 ENETUNREACH）
- **2.0.1**：vhost 改为按 server_name 反查，不再假设文件名等于域名
  （实测漏了一个站点的 vhost —— 面板给它的文件名带了前缀）
- **2.0.0**：环境相关的值全部外置到 /etc/ops-scripts/env.conf，**主体逻辑一行未动**。
  RESTORE.md 里的域名与 host 段改为按配置生成；补 sleep 10 再校验；
  7z 自检加 </dev/null（-mhe=on 的包缺密码会交互式等输入）。

后续更新按文件记录版本、日期、改动原因和行为变化。
