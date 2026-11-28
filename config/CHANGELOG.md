# 版本迭代记录

各文件独立编号。本次按现有头注释建立目录记录；旧注释未标日期的版本保持日期未记载，不补造历史。

## 2026-11-28：`EXTRA_SNAPSHOT_EXCLUDES` 说明

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `env.example.conf` | 2.4.0 → 2.4.1 | 注释改为对所有收进包的目录生效（`common.sh` 1.6.1），键与默认值不变 |

## 2026-11-21：自动备份轮转配置

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `env.example.conf` | 2.3.0 → 2.4.0 | 增加双重启用开关、OneDrive/Google Drive 远端映射和上传校验等待时间；默认关闭 |

## 2026-10-31：服务端口只写在用的

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `env.example.conf` | 2.2.0 → 2.3.0 | `SVC_TCP_RANGES` 改为 `"80 443"`、`SVC_UDP_RANGES` 改为空（不放行 UDP），与 `init/03` 1.5.0 的默认值一致；注释说明代理节点只填在用的端口（例如 `"443 2053 8443"`）、不写端口段，加 Hysteria2 时只放行它用的 UDP 端口或跳跃段。各机的 `/etc/ops-scripts/env.conf` 不随模板变化，需另行核对 |

## 2026-10-18：PostgreSQL 与目录排除的键

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `env.example.conf` | 2.1.0 → 2.2.0 | 新增 `REDIS_DIR`、`REDIS_SERVER_BIN`、`PG_BIN_DIR`、`PG_HOST`、`PG_PORT`、`PG_SUPERUSER`、`PG_OS_USER`、`PG_DATA_DIR`、`PG_SKIP_DBS`、`PG_RESTART_CMD`、`BK_PG_TRIES`、`BK_PG_RETRY_WAIT`、`EXTRA_SNAPSHOT_EXCLUDES` |

## 2026-10-16：MySQL 重试与链路重探的可选键

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `env.example.conf` | 2.0.0 → 2.1.0 | 新增 `BK_MYSQL_TRIES`、`BK_MYSQL_RETRY_WAIT`、`BK_MYSQL_BIN_DIR`、`NEWAPI_LINK_RETRY_WAIT`，都可不填 |

## 2026-10-10：备份重新规划的配置

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `env.example.conf` | 1.14.0 → 2.0.0 | 新增 `BACKUP_LOCAL_ROOT`（默认 `/box/backup`）、`BACKUP_CLOUD_ROOT`（默认 `Backups`）、`<包名>_KEEP_TIERS`、`VAULT_*` / `HKHOST_*` 的心跳与日志键；去掉各脚本自己的落盘 / 云端目录键与旧的保留档位键（新脚本不再读，老机器留着无害）；`BACKUP_SCRIPTS` 的注释改为列四个新脚本；`PANEL_BACKUP_REMOTE_PATH` 默认留空（= `Backups/panel`） |

## 2026-10-10：历史数据清单

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `env.example.conf` | 1.13.0 → 1.14.0 | 新增可选的 `BACKUP_HISTORY_TABLES`、`NEWAPI_HISTORY_TABLES`、`LITELLM_HISTORY_TABLES`（注释掉，不填就用默认清单） |

## 2026-10-05：备份经 SSH 拉取时的重试参数

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `env.example.conf` | 1.12.0 → 1.13.0 | 新增可选的 `BACKUP_SSH_TRIES`（默认 3）、`BACKUP_SSH_RETRY_WAIT`（默认 180 秒），供 litellm / newapi 备份在线路抖动时重试 |

## 2026-09-30：按真机大演练（整套从零恢复）的发现修复

在两台临时机上按灾难恢复手册从零恢复了前置机、new-api 落地机和 LiteLLM，并把前置机到落地机的隧道串起来端到端调用成功。暴露出的问题里，下面这些在脚本侧修掉；手册侧的改动见 `docs/disaster-recovery.md`。

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `env.example.conf` | 1.11.0 → 1.12.0 | `BACKUP_DEPS` 去掉 rclone（一律装官方版），新增可选 `RCLONE_MIN_VERSION` 的说明 |

## 2026-09-29：面板整机备份自动化

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `env.example.conf` | 1.10.0 → 1.11.0 | 新增 `PANEL_BACKUP_KEEP`（默认 3）、`PANEL_BACKUP_HEARTBEAT_URL`，面板整机备份区块注明 `ops/panel-backup-create` 也读 |

## 2026-09-28：LiteLLM 备份

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `env.example.conf` | 1.9.0 → 1.10.0 | 新增 `LITELLM_SSH_PORT`、`LITELLM_BACKUP_DIR`、`LITELLM_CLOUD_DIR`（默认 `Backup-LiteLLM`）、`LITELLM_HEARTBEAT_URL`；LiteLLM 区块注明三个脚本共用；`BACKUP_KEEP_*` 注明 litellm 与 vw / xboard 共用；`RCLONE_PATHS` 注明漏列的备份目录会被自动并入校验 |

## 2026-09-28：备份分级保留与完整性

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `env.example.conf` | 1.8.0 → 1.9.0 | 新增分级保留档位 `BACKUP_KEEP_ALL_DAYS`、`BACKUP_KEEP_DAILY_DAYS`、`BACKUP_KEEP_WEEKLY_DAYS`、`NEWAPI_KEEP_ALL_DAYS`，模板里补上 new-api 早已读取的 `NEWAPI_LOCAL_KEEP_DAYS`、`NEWAPI_CLOUD_KEEP_DAYS`；新增 `BACKUP_SKIP_DBS`、`BACKUP_IGNORE_CONTAINERS`。`MYSQL_DEFAULTS_FILE` 注明备份脚本也会用它 |

## 2026-09-25：/proc hidepid

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `env.example.conf` | 1.7.0 → 1.8.0 | 新增 `PROC_HIDEPID` |

## 2026-09-25：云端备份每周校验

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `env.example.conf` | 1.6.0 → 1.7.0 | 新增 `VERIFY_HEARTBEAT_URL`、`VERIFY_MAX_AGE_DAYS`、`VERIFY_MAX_MB` |

## 2026-09-24：fail2ban 封禁白名单

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `env.example.conf` | 1.5.1 → 1.6.0 | 新增 `ADMIN_IPS`（fail2ban 永不封禁的固定出口）；补上 init/03 早已读取、模板里却缺失的 `SSH_IDLE_TIMEOUT` |

## 2026-09-24：注释与目录文档整理

| 文件 | 原版本 → 当前版本 | 变更 |
| --- | --- | --- |
| `env.example.conf` | 1.5.0 → 1.5.1 | 配置键与默认值未变 |

历史条目仅迁移原脚本头部已有的版本说明。保留在正文中的注释用于解释关键判断或写入配置文件。

## 既有版本（日期未记录）

### `env.example.conf`

- **1.5.0**：补 LITELLM_HOST / LITELLM_WORKDIR / LITELLM_PORT 与 KOMARI_SITE /
  SUBCONV_SITE —— ops/deploy-litellm 与 ops/containerize-and-pin 本轮
  把写死的目标机、服务目录、自检域名全部外置，这些是它们要读的键。
- **1.4.0**：补全 NEWAPI_* 区块 —— backup/newapi-fullbackup、ops/newapi-linkcheck、
  ops/newapi-drill 三个脚本早已依赖这些键，模板里却一个都没有，按模板配
  新机器时这三个脚本直接报缺配置。同时新增日志清理用的两个键。
- **1.3.0**：新增 LITELLM_SITE / NEWAPI_SITE / ALLOW_EXTRA_IPS —— ops/sync-llm-allowlist
  用，站点名与固定 IP 不写进脚本（脚本要公开托管）。
- **1.2.0**：新增 BACKUP_PASS_FILE —— 原来两个备份脚本共用 VW_PASS_FILE，一台只跑
  Xboard、根本没有 Vaultwarden 的机器会被要求填一个名字里带 VW 的键，
  报错时人会先去找 Vaultwarden 在哪。VW_PASS_FILE 保留作回落，老机器不用改。
- **1.1.0**：DOMAINS 支持留空自动扫描 vhost（与 XBOARD_SITES 同一套约定）

后续更新按文件记录版本、日期、改动原因和行为变化。
