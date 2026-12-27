# 版本迭代记录

各文件独立编号。本次按现有头注释建立目录记录；旧注释未标日期的版本保持日期未记载，不补造历史。

## 2026-12-27：前置机登录改为「密钥 + 验证码」后，两步验证的提示照实说

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `restore-from-backup.sh` | 2.1.1 → 2.1.2 | 放回的 sshd 配置里 `AuthenticationMethods` 要求公钥和 `keyboard-interactive` 两样都要时，PAM 模块装不上、TOTP 密钥不在的提示改为「密钥加验证码的登录会失败」（模块不在时连密钥也登不进），测试登录的提示写明先输密钥口令、再输验证码；只管密码登录的原机仍按原来的说法。原先一律写「密钥登录不受影响」，照着做会在重启 SSH 时把自己锁在外面 |
| `live-migrate.sh` | 2.0.1 → 2.0.2 | 只改注释，代码不变 |

## 2026-12-20：外部网络不存在时不启动，列进手动步骤

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `restore-from-backup.sh` | 2.1.0 → 2.1.1 | 起容器前用 `docker compose config` 查外部网络，本机没有就等其余项目起完再看一次，还没有才跳过该项目并列进手动步骤，不自动建网络，也不记告警（原先 `up` 失败报「启动失败」：恢复本身会继续，但告警让退出码变成 1，一键迁移会因此中止）；上级目录整个替换时，先停掉里面在跑的 compose 项目 |

## 2026-10-18：恢复宝塔 PostgreSQL

2026-10-17 前置机上线了 Open WebUI（数据在宝塔 PostgreSQL 17 的 openwebui 库，向量用 pgvector），LobeHub 也要用这套 PostgreSQL 和宝塔 Redis；hk-host 包原先只导 MySQL，这些都不在备份里，hk-host-backup 每晚报「compose 项目 /opt/open-webui 的数据没有备份」。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `restore-from-backup.sh` | 2.0.2 → 2.1.0 | 新类型 `pg-globals`（导角色，本机 `postgres` 不动）、`pg-db`（按原属主、编码、排序规则建库，`pg_restore --single-transaction`，导完重放 `<库>.props.sql`（库级权限与设置，出错告警；旧包没有就告警连接权限是默认的）；locale 建不出来退回默认并告警；已有非空库算冲突）、`pg-conf`（本机装好 PostgreSQL 才放回，放完 `PG_RESTART_CMD` 重启）；库要的扩展本机没有就在动手前停；PostgreSQL 不可用时列进手动步骤、其余照常；ufw 放行容器网段访问 PostgreSQL 端口；宝塔 Redis 目录里的文件等装好 Redis（`REDIS_SERVER_BIN`）才放，没装列进手动步骤、check 提示，放回后提示重启；logind drop-in 放回后提示重启 systemd-logind；演练 teardown 删 PostgreSQL 库与角色 |

## 2026-10-16：MySQL 客户端优先用宝塔自带的

2026-10-15 UTC 20:00 生产 hk-host-backup 失败：PATH 里的 `mysql` 变成了 MariaDB 客户端，它默认找 `/run/mysqld/mysqld.sock`，宝塔的 MySQL 在 `/tmp/mysql.sock`（`--defaults-file` 不读 `/etc/my.cnf`），于是「连不上 MySQL」；同一时间 vault-backup 走 TCP，照常成功。另外 newapi-linkcheck 单次不通就报 `/fail`，Healthchecks 收到失败信号立刻 DOWN，用户觉得「掉线率很高」——实际 10-11 到 10-15 每天 288 次全通，10-16 失败 2 次。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `restore-from-backup.sh` | 2.0.1 → 2.0.2 | `/www/server/mysql/bin` 有就放到 PATH 最前（原先只在 PATH 里没有 mysql 时才加） |
| `live-migrate.sh` | 2.0.0 → 2.0.1 | 同上 |

## 2026-10-10：缺 .sha256 改为告警；旧格式包的后备用法

用户 2026-10-10 要求「所有备份文件都要 sha256」：五类包（vault、hk-host、newapi、litellm、面板整机）在本机和两个网盘都配 `.sha256`，每周校验要核对，恢复与演练下载后要核对。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `restore-from-backup.sh` | 2.0.0 → 2.0.1 | 包旁边没有 `.sha256` 从提示改为告警，恢复照常继续（7z 的 CRC 兜底）。挪到 `Old-Backups/` 的旧 `srvbak_` / `xboard_` 包不会自动找，手动下载后传路径，用法写进灾难恢复手册 4.6 |

## 2026-10-10：恢复与迁移改用 hk-host + vault 两个包

用户 2026-10-10 确认的备份重新规划：OneDrive（5GB）快满，查下来 Server 包和 Xboard 包都是整台前置机、内容重复。按轻重缓急重排频率、重新拆包和命名，时间一律 UTC，旧包在新方案观察 24 小时通过后全部删除。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `restore-from-backup.sh` | 1.5.1 → 2.0.0 | 目标 `hk-host` / `vault` / `all`（默认），从 `Backups/<包名>` 各取最新的一个并核对 `.sha256`；跳过清单里的历史表汇总成一行说明，「在 vault 包里」的条目在 vault 包也给了时不再列成手动步骤；恢复后装 `vault-backup` / `hk-host-backup` 与新时间表；系统时区不是 UTC 时改成 UTC（`--no-start` 时列进手动步骤） |
| `live-migrate.sh` | 1.1.1 → 2.0.0 | 现做的包改为 hk-host 与 vault；切换时暂停的备份定时任务也认 `vault-backup`、`hk-host-backup`、`panel-backup-create`（原先只认 `*-fullbackup`，新脚本会漏停） |

## 2026-10-02：一键迁移演练时新机不冒充原机上报监控

读代码发现：一键迁移的演练在新机上用 `--no-cron --no-egress` 恢复（不是 `--drill`），只有 `--drill` 才跳过 systemd 单元，所以新机会启用原机的全部单元，其中 `komari-agent` 用原机的凭据连 Komari，新机就在监控里冒充原机上报。`--no-egress` 只拦容器（DOCKER-USER），拦不住宿主机进程；演练收尾的 standby 只停容器、暂停定时任务，它会一直跑着。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `restore-from-backup.sh` | 1.5.0 → 1.5.1 | `--no-egress` 时，用原机身份往外上报的宿主机单元（名单 `REPORT_UNITS`，目前是 `komari-agent.service`）只放文件、不启用，并说明切换时会启用。隧道等其他单元照常启用（演练核对要经隧道访问落地机）；不带 `--no-egress` 的恢复照常全部启用 |
| `live-migrate.sh` | 1.1.0 → 1.1.1 | 新机的 standby（演练结束、回滚时）还停用并取消自启 `komari-agent`：切换后再回滚时它在新机上跑着，会和恢复服务的原机一起上报。名单与 `REPORT_UNITS` 一致，隧道单元不动 |

## 2026-09-30：按真机大演练（整套从零恢复）的发现修复

在两台临时机上按灾难恢复手册从零恢复了前置机、new-api 落地机和 LiteLLM，并把前置机到落地机的隧道串起来端到端调用成功。暴露出的问题里，下面这些在脚本侧修掉；手册侧的改动见 `docs/disaster-recovery.md`。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `restore-from-backup.sh` | 1.4.0 → 1.5.0 | 备份依赖原先写在装定时任务的步骤里，`--drill` / `--no-cron` 时整段跳过，恢复后 msmtp、rclone 都没有（告警发不出、`verify-backup-pass` 跑不了）；改成独立的「备份依赖」步骤，任何模式都装（只装软件，不装定时任务）。rclone 不再从 apt 装，改用 `ensure_rclone`，从云端取包时也一样；装依赖前说明 apt 锁被占用时最多等 5 分钟 |
| `09-restore-backup-stack.sh` | 2.0.1 → 2.1.0 | 同上：rclone 改用 `ensure_rclone`，默认依赖去掉 rclone，`BACKUP_DEPS` 里写了也跳过 |

## 2026-09-30：一键迁移演练时新机的容器也不许主动连外网

一键迁移的演练在新机上用正式恢复（`--no-cron`，不是 `--drill`）起容器，这时旧机还在服务：新机上 Xboard 的定时任务会重复给用户发提醒邮件，Komari 看到被控端全都离线（它们还在向旧机上报）会发告警，之前没有拦。演练机那套外连限制做成可单独开关，一键迁移在演练时加上、切换时撤掉、回滚时加回。回滚时加回而不是撤掉：回滚后新机回到「停着容器、带生产数据、旧机在服务」的待命状态，新机一重启，`restart: always` 的容器会被 dockerd 拉起来。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `restore-from-backup.sh` | 1.3.1 → 1.4.0 | 新增 `--no-egress`：正式恢复也在起容器前加上与 `--drill` 相同的外连限制（加不上就不起容器），列进手动步骤；正式恢复时不记成要 `teardown` 的文件。不带 `--no-egress` 的正式恢复发现本机有这套限制时，起容器前撤掉（撤不掉告警并列出 `egress off`）。新增 `egress on\|off`：单独加上（失败返回非零）/ 撤掉；演练机上拒绝 `off`。撤的时候先按本版重写脚本再 `stop`（脚本被删过或是旧版写的也撤得掉），单元 `disable --now`；`teardown` 改用同一套 |
| `live-migrate.sh` | 1.0.0 → 1.1.0 | 演练时新机恢复带 `--no-egress`（上次恢复出来的重跑也带），停容器后限制留着；切换那次 `restore --force` 不带，由恢复脚本起容器前撤掉；回滚脚本第 1 步先在新机 `egress on` 再 `standby`，加不上照样停容器、复原本机，并提示补做。计划、回滚说明同步。「DNS 已经改好」的确认改用公共库的 `is_yes`（`lib/common.sh` 1.2.6），前后空格、大小写、全角字符不再让 yes 被当成否 |

## 2026-09-29：两个包重复的内容只处理一遍

vw 包与 xboard 包都收系统配置、全部业务库与账号、全部 compose 项目。文件和库原先就按「较新的包说了算」标成被覆盖，compose 项目和账号没有，锁版本又在去重之前做。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `restore-from-backup.sh` | 1.3.0 → 1.3.1 | compose 项目与内容相同的一批账号也按较新的包去重；锁版本只处理每个项目、每个 compose 文件最新的那一条（原先每个项目锁两到四遍，镜像清单重复，第二遍还会报 `cp: are the same file`）；启动容器、Xboard 启动后步骤、建账号、记录 PLACED 都跳过被覆盖的条目（原先各做两遍）；被覆盖的库不再报「已恢复过，跳过」；手动步骤同样的一条只列一次；演练时本机本来就有、内容相同的 systemd 单元（面板自己的服务）不再提示，其余的提示改为「原机启用的单元，隧道这类会连到生产机」 |

## 2026-09-29：真机演练发现的三处

第一次在真机（Vultr 东京，Debian 12 + 宝塔 13.1 + MySQL 5.7.44）上做 `--drill` 演练，恢复本身 1 分 11 秒、0 告警，但有三处要人工补救。以前的测试一律带 `--no-start`，启动、重载 nginx 与 teardown 停容器这几条路径从没跑过；这次用记录调用的假 docker、假 nginx 补上。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `restore-from-backup.sh` | 1.2.0 → 1.3.0 | 新布局把面板的整个 `vhost/` 作为一个目录放回，nginx 这一步只认单个 `vhost/nginx/*.conf` 条目，直接跳过了检查与重载，本机访问各站点全是 000；改为放下的路径与站点目录互为上下级就按本机站点目录里现有的 `*.conf` 检查引用、`nginx -t` 后重载。Komari 指标库（`METRICS_DB_NAME`）按设计不进包，它的账号却因「对恢复的库没有授权」被跳过，新机既无库也无账号，Komari 报 Access denied 起不来；改为账号照原机恢复（host 照 `DB_CLIENT_HOST`），恢复出的授权里有它、本机又没有这个库时建空库（utf8mb4，记入状态，teardown 一并删），Komari 启动时自己建表。teardown 判断 compose 文件用的 `ls compose.y*ml docker-compose.y*ml` 在只有其中一种文件名时就失败，容器一个都没停、也不告警，随后撤掉外连限制；改为任一文件名都认，`down -v --rmi all` 失败时退回只删容器，仍停不下就中止，外连限制、库和文件都不动，手动处理后可重跑 |

## 2026-09-29：演练机的容器不许主动连外网

演练机上起的 Xboard、Komari、Vaultwarden 用的是生产数据：Xboard 的定时任务会给真实用户发到期提醒邮件，Komari 看到被控端全都离线（它们还在向生产机上报）会往告警渠道发通知。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `restore-from-backup.sh` | 1.1.0 → 1.2.0 | `--drill` 起容器前装 `/usr/local/sbin/ops-drill-egress` 与同名 systemd 单元（开机自启，排在 docker 之前），在 `DOCKER-USER` 链拒绝从容器网桥发起、去往网桥以外的新连接（IPv4 必须成功，IPv6 尽力）；回包、宿主机 nginx 反代到容器、容器连宿主机 MySQL、dockerd 拉镜像都不受影响。加不上就不起容器并告警；`--no-start` 时列进手动步骤。用 host 网络的项目告警说明拦不住。重跑不叠加规则；`teardown` 撤掉规则并删掉脚本与单元。正式恢复不加 |

## 2026-09-28：原机还在时的一键迁移

原机还活着、计划内换机器时，只有 `01`–`09` 这条多步手动流程：建立在 `03` 冷快照上（从停服那一刻起一直停着），`07` 只恢复 `CONTAINER_DATA_DIRS`、只生成启动命令，比每日包的 rootfs + 还原清单与 `restore-from-backup` 覆盖得少。决定：`01`–`09` 保留为旧流程（服务不在备份包里的机器还要用），前置机换机器改用下面的一键迁移，它调用 `08`，不调用其余几步（取舍见 README「01–09 怎么处理」）。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `live-migrate.sh` | 新增 → 1.0.0 | 在旧机上运行。预检两台机器（密钥登录、Debian 12、init/、opsget 固定版本、docker、MySQL 大版本、nginx / 宝塔、磁盘、备份密码、新机没有别人的数据），不合要求拒绝且两台都不动；演练时旧机照常服务：备份脚本 `--local-only` 现做加密包、SSH 直传并核对 sha256，新机 `restore --no-cron` 恢复并起服务，`check` 比对、`08` 验收、经 `--resolve` 逐站对比两台、检查隧道后停掉新机容器；切换时先写回滚脚本，备份任务的 cron 行加 `#MIGRATE-PAUSED `（与 `03` 同一个标记）、停全部容器，再出包传过去，新机 `restore --force` 并启动；DNS 列出要改的记录，终端里亲手确认后经公共 DNS（DoH）复核；DNS 切换前 `rollback` 随时回到旧机，之后拒绝并说明怎么切回。SSH 放行名单：每次恢复后在新机上临时放行旧机、复核通过后删掉；落地机、LiteLLM 节点与主机清单里只放行旧前置机的机器，照旧机的规则给新机出口 IP 放行，复核通过后删掉旧机的；操作者自己的 IP 交给恢复脚本核对。known_hosts 预先记上旧机的主机密钥（恢复后新机用它） |
| `restore-from-backup.sh` | 1.0.2 → 1.1.0 | 新增 `--no-cron`：正式恢复并启动，但不装定时任务，列进手动步骤；这时结尾不再提示手动跑一次备份（会从这台机器往网盘传包）。头部说明改为原机还在时用 `live-migrate` |

## 2026-09-28：LiteLLM 包的去向

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `restore-from-backup.sh` | 1.0.1 → 1.0.2 | `litellm_*` 包明确拒绝，指明正式恢复照包里的 `RESTORE.md` 在 LiteLLM 节点上做、演练用 `ops/litellm-drill`（原先会报「认不出的包布局」） |

## 2026-09-28：恢复时别把自己锁在 SSH 外面

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `restore-from-backup.sh` | 1.0.0 → 1.0.1 | 放回的 `/etc/pam.d/sshd` 用到 `pam_google_authenticator.so` 时自动装 `libpam-google-authenticator`（模块不在，重启 SSH 后密码登录会失败；密钥登录不受影响），缺 `/root/.google_authenticator` 时列进手动步骤；放回 SSH / PAM 配置后跑 `sshd -t`，不通过就告警并要求修好前不要重启 SSH。原机 ufw 只放行部分 IP 连 SSH 时，核对当前会话的来源 IP，不在名单里就给出带端口的 `ufw allow` 命令。仍不自动重载 SSH 与防火墙；手动步骤提醒保持旧会话、新窗口测试登录 |

## 2026-09-28：从备份包恢复整机

原机已经没了时，只有 `03` 冷快照能用的 `07` / `09` 无从下手；new-api 有 `ops/newapi-drill`，Vaultwarden 等服务与 Xboard 的每日加密包却没有对应的恢复与演练脚本。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `restore-from-backup.sh` | 新增 → 1.0.0 | `check` / `restore` / `status` / `teardown`。取本地包或网盘最新包，解密并核对 sha256、清单校验和、dump 完整性；按包还原 `env.conf` 缺的键、库与账号（容器账号用 `DB_CLIENT_HOST`，备份脚本用的回环账号照建；系统账号与无关账号不碰）、数据目录、compose（镜像按 RepoDigest / 清单版本锁定，锁不住不启动）、SQLite（`integrity_check`）、站点配置与证书、systemd 单元、定时任务（并入原机的，再按统一时间表重排备份），然后起容器、`nginx -t` 后重载、本机预演访问；DNS、面板站点记录、证书重签列为手动步骤并写明原因。本机已有数据时拒绝，`--force` 才覆盖并留 `.bak.<时间>`；状态文件支持重跑；`--drill` 演练（不装定时任务、不启用单元）与 `teardown` 清理。同时认现有包布局与 `rootfs/` + `restore-manifest.tsv` 新布局；新布局里业务数据算冲突，系统配置留 `.bak` 后替换，工具箱与凭据保留本机的，`/root/.ssh` 并回恢复前的公钥，root 在正式恢复的最后改成原机的并换用原机的凭据文件 |

## 2026-09-25：补全配置声明

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `03-pre-migrate.sh` | 2.0.3 → 2.0.4 | 声明 `ENV-REQUIRED: MYSQL_DEFAULTS_FILE`：`mysql_ready` 需要它，原先漏声明，opsget 预检与菜单都当它不缺配置，执行后才报错。执行逻辑未变 |
| `04-verify-migration.sh` | 2.0.2 → 2.0.3 | 声明 `ENV-REQUIRED: MYSQL_DEFAULTS_FILE`：`mysql_ready` 需要它，原先漏声明，opsget 预检与菜单都当它不缺配置，执行后才报错。执行逻辑未变 |
| `05-fix-db-grants.sh` | 2.0.2 → 2.0.3 | 声明 `ENV-REQUIRED: MYSQL_DEFAULTS_FILE`：`mysql_ready` 需要它，原先漏声明，opsget 预检与菜单都当它不缺配置，执行后才报错。执行逻辑未变 |
| `08-post-start-check.sh` | 2.1.1 → 2.1.2 | 声明 `ENV-REQUIRED: MYSQL_DEFAULTS_FILE`：`mysql_ready` 需要它，原先漏声明，opsget 预检与菜单都当它不缺配置，执行后才报错。执行逻辑未变 |

## 2026-09-24：快照权限与 WAL 保护

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `03-pre-migrate.sh` | 2.0.2 → 2.0.3 | 设 `umask 077`：快照目录 700、文件 600。原先全部库的明文 dump 与含备份密码文件、MySQL root 凭据、rclone token 的 `files.tar.gz` 为 755/644，快照留存期间本机任何用户可读。临时用户列表由 `/tmp/.ops_users.$$` 改为 `mktemp` |

## 2026-09-24：注释与目录文档整理

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `01-inventory.sh` | 2.0.0 → 2.0.1 | 精简注释，执行逻辑未变 |
| `02-nat-probe.sh` | 2.0.1 → 2.0.2 | 精简注释，执行逻辑未变 |
| `03-pre-migrate.sh` | 2.0.1 → 2.0.2 | 精简注释，执行逻辑未变 |
| `04-verify-migration.sh` | 2.0.1 → 2.0.2 | 精简注释，执行逻辑未变 |
| `05-fix-db-grants.sh` | 2.0.1 → 2.0.2 | 精简注释，执行逻辑未变 |
| `06-export-images.sh` | 2.0.0 → 2.0.1 | 精简注释，执行逻辑未变 |
| `07-restore-containers.sh` | 2.0.1 → 2.0.2 | 精简注释，执行逻辑未变 |
| `08-post-start-check.sh` | 2.1.0 → 2.1.1 | 精简注释，执行逻辑未变 |
| `09-restore-backup-stack.sh` | 2.0.0 → 2.0.1 | 精简注释，执行逻辑未变 |

历史条目仅迁移原脚本头部已有的版本说明。保留在正文中的注释用于解释关键判断或写入配置文件。

## 既有版本（日期未记录）

### `02-nat-probe.sh`

- **2.0.1**：头部加 ENV-REQUIRED 声明，供 opsget 按需预检配置项（脚本逻辑未变）

### `03-pre-migrate.sh`

- **2.0.1**：头部加 ENV-REQUIRED 声明，供 opsget 按需预检配置项（脚本逻辑未变）

### `04-verify-migration.sh`

- **2.0.1**：头部加 ENV-REQUIRED 声明，供 opsget 按需预检配置项（脚本逻辑未变）

### `05-fix-db-grants.sh`

- **2.0.1**：头部加 ENV-REQUIRED 声明，供 opsget 按需预检配置项（脚本逻辑未变）

### `07-restore-containers.sh`

- **2.0.1**：头部加 ENV-REQUIRED 声明，供 opsget 按需预检配置项（脚本逻辑未变）

### `08-post-start-check.sh`

- **2.1.0**：第 3 节的域名来源改用 resolve_domains()。原来直接遍历 DOMAINS ——
  配置漏了哪个站点，那个站点就不会被探测，而输出仍然全绿。
  切换前的最后一道验收出这种假绿，代价太大。

后续更新按文件记录版本、日期、改动原因和行为变化。
