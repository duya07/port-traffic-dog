# port-traffic-dog

简体中文 | [English](README.en.md)

端口流量监控、配额、到期封锁与限速脚本（单文件 Bash，基于 nftables + tc）。

- 上游来源：<https://github.com/zywe03/realm-xwPF>（`port-traffic-dog.sh` 与 `notifications/`）
- 2.4.7 修复 Debian 11、Ubuntu 22.04 上端口段改成与原来重叠的范围时失败，以及残留旧规则时流量重复计数；Alpine 预装脚本装上可用的 `flock`，自带的 crontab 也能写入定时任务。最低 nftables 版本改为 0.9.8。
- 2.4.6 修复经自建加速源更新后，直连地址也变成加速源的问题；旧版经加速源更新到本版不再报校验失败。
- 2.4.5 修复经自建加速源更新时校验失败：允许加速源给脚本里的 GitHub 地址加上自己的前缀，其他改动仍会拒绝；日志和自检统一使用“限速”叫法。
- 2.4.4 重写了菜单、状态和提示里的文字，叫法统一，窄窗口里会完整折行；计费模式可以直接选编号；替换端口前会先说明后果并确认；在线 IP 与连接数限制两项都填 0 时不再保存；定时任务没有更新时会给出提示。菜单编号、命令和配置格式不变。
- 2.4.3 是修复版：新通知渠道开启时必须填地址，定时任务更新失败时会说明配置已保存和修复办法，菜单里可以清除请求头、签名密钥和关键词，连接超时缩短为 5 秒，并补齐企业微信和 Telegram 的状态符号。
- 2.4.2 新增飞书、钉钉和通用 Webhook 通知（菜单 9 的 6、7、8 项或 `dog notify`），企业微信改为同样的安全发送，并修复若干小问题。
- 2.4.1 是修复版：IP Guard 本机未准入的连接不再占用来源名额，删除最后一条限制后服务不再显示 failed，凭据为空的通知渠道不再每轮重试配额告警。
- 2.4.0 支持多个 Telegram 接收者和按人补发配额告警。等字节的配额改写保留已发档位。IP Guard 新增准入统计、只读状态与端口详情。
- 2.3.0 本机网卡按每日记录和账单日计算用量，可在菜单 4 输入 `n` 或用 `dog machine` 设置重置日与保存天数。从更早的版本升级时，网卡日记录从首次采集开始。
- 2.2.0 加强升级回滚和计数灾备，改善窄屏和异常状态显示，加入只读 `dog status --json`、80%/90% 配额提前告警，以及与 TrafficCop Lite 2.1 共用的定时任务锁。
- 2.0 是一次核心重写：监控项改用稳定 ID，**已有监控项可以直接增删端口而不丢流量**；从 1.5.x 原地升级会无损迁移计数、配额与设置。
- 2.1：界面重排（主菜单两组竖排编号、监控项表格按显示宽度对齐、子菜单统一样式），可以**按监控项关闭推送**（见“6) 通知”）。
- 1.5.x 的逐条改动记录见 1.5.23（提交 `8371863`）的 README。

## 2.0 有什么不同

| | 1.5.x | 2.0 |
| --- | --- | --- |
| 监控项身份 | 端口字符串（`"7031,7032"`），改端口 = 删了重建、流量清零 | 稳定 ID `m1`、`m2`…，端口只是成员，可随时 `--add/--del/--set` |
| nft 规则 | 每端口一组规则，双向计费靠重复规则把计数翻倍 | 区间 verdict map 分派到每个监控项的链；增删端口只改 map 元素；计数器存原始字节，计费倍率在软件里乘 |
| 定时任务 | 7 条以上（快照、重置、到期、机器流量…） | 每分钟一个 `--tick`、一个 `@reboot --boot`，开了推送再各加一条 `--send-status` |
| 通知 | 外置 `telegram.sh` / `wecom.sh` 模块 | 内置；读不到计数时发明确的异常提示，**不会再推送空报告** |
| 更新 | 下载 main 分支 | 只下载 GitHub Release 资产，并按 `SHA256SUMS` 校验 |
| 运行环境 | 依赖 crontab 首行 `PATH=` | 脚本自己补齐系统 PATH（1.5.x 曾因该行丢失推送空消息） |
| 其他 | | 拆分 / 合并监控项；配置变更写审计日志；`--repair` 清理孤儿 TC 类；时区固定北京时间（不依赖 tzdata） |

要求：Bash 4+、nftables ≥ 0.9.8、jq、iproute2、cron、flock、curl。真实内核实测：Debian 12（6.1，nft 1.0.6）与 Debian 13（6.12，nft 1.1.3）；Debian 11（nft 0.9.8）、Ubuntu 22.04（nft 1.0.2）、Alpine 3.18 和 3.22 在容器里用真实 nft 跑过核心测试，没有测限速。限速需要内核 `sch_htb`、`cls_fw`、`cls_flower`、`ifb`、`act_mirred`。

## 1) 安装

```bash
wget -O port-traffic-dog.sh https://github.com/duya07/port-traffic-dog/releases/latest/download/port-traffic-dog.sh
bash port-traffic-dog.sh            # 首次运行自动安装到 /usr/local/bin 并创建 dog 命令
```

国内网络可在 URL 前加 `https://v6.gh-proxy.org/`。

Alpine 先运行预装脚本补齐依赖（bash、nftables、iproute2、jq、dcron、curl、flock 等）并启动 `crond`：

```bash
wget -O alpine-port-traffic-dog-preinstall.sh https://raw.githubusercontent.com/duya07/port-traffic-dog/main/alpine-port-traffic-dog-preinstall.sh
sh alpine-port-traffic-dog-preinstall.sh
```

## 2) 升级到 2.4.7

已验证从 1.5.23、2.0.0、2.1.0、2.2.0、2.3.0、2.4.0、2.4.1、2.4.2、2.4.3、2.4.4、2.4.5 和 2.4.6 升级。自定义版早于 1.5.x 时，请先升到 1.5.23。

1. 用已安装版本的更新菜单或 `dog --update` 安装新脚本，再由新版执行迁移与恢复。`telegram.sh` 和 `wecom.sh` 供 1.5.x 更新器检查，2.x 使用内置通知。
2. 运行 `migrate-to-custom.sh`。此入口也支持旧版上游 1.4.x/1.5.x。

   ```bash
   wget -O migrate-to-custom.sh https://raw.githubusercontent.com/duya07/port-traffic-dog/main/migrate-to-custom.sh
   sudo bash migrate-to-custom.sh            # --yes 跳过确认；--from-dir DIR 使用离线发布目录
   ```

   脚本按 Release 的 `SHA256SUMS` 校验下载，备份到 `/etc/port-traffic-dog-migration-backup/<时间>/`。新版维护失败时尝试回滚并报告恢复结果。
3. 手动安装已校验的脚本后，运行 `dog --post-update` 执行迁移、恢复规则和同步定时任务。

1.5.x 配置的迁移内容

- 每个旧端口键变成一个监控项（按端口排序分配 `m1`、`m2`…），备注、计费方式、配额、重置策略、到期日、限速、通知配置原样保留。
- 计数从内核读取并换算成原始字节：旧双向计费的计数器本来就被重复规则翻倍，迁移时 ÷2，界面和推送显示的计费流量与升级前一致。读不到内核计数时用 `traffic_data.json` 灾备。
- 旧 nft 对象、旧定时任务和 `notifications/` 目录被替换；root crontab 里的其他任务和 `PATH=` 行不动。
- 迁移前快照保存在 `/etc/port-traffic-dog/backups/migrate-1.5-<时间>.<随机后缀>/`，包含原配置、定时任务、nft 表、计数灾备、历史和通知目录中已有的内容。
- 上游 1.4.x 的端口组计数无法逐项拆分，只能使用 `traffic_data.json` 中的值；`migrate-to-custom.sh` 会先提示再继续。

回退到 1.5.x（不常用）：先用迁移备份里的 `crontab.txt` 恢复定时任务，删除 `inet port_traffic_monitor` 表，把迁移备份里的文件放回 `/etc/port-traffic-dog/`、装回 1.5.x 脚本，再运行 `port-traffic-dog.sh --restore-nft-runtime`。想保留升级后产生的流量，需先把 2.x 的原始计数（`dog list --json`）乘以计费倍率写进 `traffic_data.json`。

## 3) 使用

`dog` 打开菜单；所有操作也有命令行入口，加 `--yes` 可跳过确认：

```text
dog list [--json]                     列出监控项
dog status                            打印状态报告（与推送内容相同，不发送）
dog status --json                     只读监控项、规则健康和本机网卡 JSON
dog machine [--json]                  当前网卡账单周期、用量、记录起点
dog machine --reset-day 15 --keep-days 400 [--yes]  设置网卡重置日和共享保存天数
dog telegram --chat-ids '123456,-100123456,@example_channel'  设置 Telegram 接收者
dog add 8080                          一个端口
dog add 80,443 --remark web           一个监控项包含多个端口
dog add "80;443"                      两个监控项
dog add 8000-8010                     端口段
dog edit m1 --add 8443                增加端口（流量连续）
dog edit m1 --del 80 | --set 80,8443  删除端口 / 整组替换
dog edit m1 --quota 500GB | 0         配额（0 = 不限）
dog edit m1 --billing double|single   计费：双向 (入+出)×2，单向 入+出
dog edit m1 --limit 100Mbps | 0       限速（上下行各自生效）
dog edit m1 --expiry 2027-12-31 | 0   服务到期日
dog edit m1 --reset monthly:1 | days:30[@起始日] | months:3[@起始日][:结算日] | yearly:1-1 | once:YYYY-MM-DD | none
dog split m1 8443 [--copy]            把端口拆成新监控项（--copy 复制配额/重置/到期）
dog merge m2 m1                       合并：流量相加，保留 m1 的设置
dog reset m1                          立即清零本周期流量（不改下次重置日）
dog remove m1
dog edit m1 --notify off              不出现在状态推送中（默认 on；只影响推送，统计与配额照常）
```

`edit/remove/reset` 也接受端口号代替 ID。一个端口只能属于一个监控项，重叠会被拒绝。

`dog status --json` 输出只读的 schema 1 对象，包含 `version`、北京时间 ISO 8601 `generated_at`、全部 `monitors`（包括关闭推送的项）以及 `health.nft_table`、`health.nft_drift`、`health.cron_in_sync`。不会安装依赖、补写配置、加锁或恢复规则；读取配置失败时仅向 stderr 报错并返回非零。

每项包含 `id`、`ports`、`remark`、`billing_mode`、`in_bytes`、`out_bytes`、`used_bytes`、`quota_bytes`、`used_percent`、`period_start`、`period_end`、`expiry_date`、`bandwidth_limit`、`notify`、`state`。入站/出站是原始整数计数，`used_bytes` 是按计费倍率计算的合计；无配额时阈值和百分比为 `null`，无自动重置时 `period_end` 为 `null`。`state` 只看配额与到期，优先为到期 `expired`、达到配额 `over`、用量达到80%的 `warn`，其余为 `ok`，不受规则或 cron 漂移影响。nft 不可读时仍输出对象：`nft_table=false`、`nft_drift=null`，未知的计数、用量与百分比均为 `null`，`state=unknown`（已到期仍为 `expired`）；单项计数器缺失时，同样保留未知值，避免误报零用量。表可读时 `nft_drift` 为是否存在规则漂移的布尔值；crontab 读不到时 `cron_in_sync=null`，可读时为是否一致的布尔值。普通 `dog status` 和 `dog list --json` 保持原格式。字节数为 JSON 整数，超过 `2^53` 时精度无法保证。

菜单分两组，编号竖排：左列“监控项”——1 添加、2 修改端口（增删、替换、拆分、合并）、3 删除、4 配额与重置、5 限速、6 到期日、7 计费与备注、8 立即重置、9 通知；右列“系统维护”——10 自检/修复、11 限速冲突与开机恢复、12 在线 IP 与连接数限制、13 依赖管理、14 导入导出、15 操作日志、16 更新、17 卸载（编号与 2.0 相同）。终端宽度不够两列时自动改为单列；监控项表格宽屏显示用量条，较窄时只显示百分比，再窄时每项占两行。

### Telegram 多接收者

在通知菜单一次输入以逗号或空格分隔的 Chat ID，或运行 `dog telegram --chat-ids '123456,-100123456,@example_channel'`。最多保存 10 个接收者，支持数字（包括负数群 ID）和 `@频道名`，重复项保留第一次出现的位置；菜单回车保持原列表，展示时逐项打码。Bot Token 仍在菜单配置，不作为 CLI 参数。

配置新增 `notifications.telegram.chat_ids` 数组，同时保持 `chat_id` 等于首项。旧配置没有数组时继续使用原 `chat_id`，降级到 2.3 或更早版本只发第一人。列表随配置导出、导入、更新备份与回滚保存。

状态正文不变，依次发送给每个接收者并逐人记录结果。配额提前告警按“监控项、周期、档位、接收者”认领；某人失败时下次只补失败者。升级时把旧渠道级认领展开到当时的接收者，新接收者会登记当前周期已越过的档位，不补发历史；删除接收者会清除各监控项的相应槽位。群升级只替换对应项并迁移认领状态。新增接收者时如无法读取当前配额，整次修改不保存。

### 本机网卡账单周期

本机网卡用量来自所有物理网卡的原始入站、出站增量，按北京时间每天记入 `machine_traffic.json`。默认每月 1 日开始一个周期。在菜单 4 输入 `n`（没有监控项也能进入），或运行 `dog machine --reset-day 15 --keep-days 400`，可按服务商的账单日设置。重置日范围 1–31，小月取月末。改日后按已有每日记录重新求和。主界面显示周期起始日和每月重置日，记录起点较晚时另显示“自 MM-DD 起有记录”。

保存天数可设为 31–3650，默认 400，同时用于监控项和网卡的日统计。旧配置设为 1–30 时，网卡至少保留 31 天，监控项沿用原值。手工配置大于 3650 时，网卡展示与采集都按 3650 处理，监控项沿用配置值。菜单回车保留原值。尚未安装或迁移时，设置请求会提示先运行 `dog`，查询可读取默认网卡配置。

从没有日记录的旧版本升级时保留旧 `.monthly`。首次采集建立读数基准，此后的增量进入每日记录。升级当期用量可能偏少，最早记录日晚于周期起点时会标明起点。2.3.0 已有的网卡日记录会保留。修改重置日会使用已有日记录重新计算。导出包含配置中的重置日和保存天数。更新备份与回滚包含整个网卡文件。

`dog machine --json` 与 `dog status --json` 中的 `machine` 对象相等。`period_start` 和 `next_reset` 分别给出周期起始日和下次重置日，`reset_day` 与 `keep_days` 给出重置日和保存天数。`rx`、`tx` 是周期原始入出字节，`earliest` 是最早记录日，`complete` 表示该日不晚于周期起点。没有可用记录时仍给出配置字段，`available` 和 `complete` 均为 `false`，`rx`、`tx` 和 `earliest` 均为 `null`。每日记录为空对象时，`available` 为 `true`，字节为 0，`earliest` 为 `null`。查询只读取已有文件。

### 维护命令

| 命令 | 作用 |
| --- | --- |
| `dog --self-check` | 检查依赖、cron 最小环境能否找到 nft、cron 服务、配置、nft 规则与配置是否一致、限速对象、定时任务、灾备时效、通知配置 |
| `dog --repair` | 补依赖（不加 `--yes` 时先询问）、迁移旧配置、重建 nft 规则与限速、清理孤儿 TC 类、刷新定时任务，然后自检 |
| `dog --tc-status` / `--recover-tc --manual` | 只读查看统一 HTB 状态 / 显式重建（可能删除冲突的 root qdisc） |
| `dog --restore-runtime` | 按配置与灾备恢复 nft 与 TC |
| `dog --export [目录]` / `--import 文件` | 导出 / 导入配置包（导入失败整体回滚，拒绝含 `..` 等不安全路径的归档） |
| `dog --dependencies check\|install\|owned\|remove` | 依赖检测、安装缺失项、查看本脚本新增的包、按账本卸载 |
| `dog --logs` | 最近的操作审计日志 |
| `dog --update [--force]` | 从 Release 更新（校验 `SHA256SUMS`，失败回滚；同版本不重装、拒绝降级，`--force` 可强制） |
| `dog --uninstall [--keep-config]` | 删除规则、限速、定时任务和脚本；默认连配置一起删 |

1.5.x 的命令名（`--snapshot-traffic`、`--send-telegram-status`、`--restore-nft-runtime` 等）仍可调用，映射到 2.x 的对应功能。

## 4) 统计、配额、重置与到期

- 计数器保存原始字节；计费流量 = 原始字节 × 倍率（双向 2、单向 1）。配额在 nft 中按 `配额 ÷ 倍率` 下发，界面进度与内核阻断用同一口径。
- 每分钟 `--tick`：规则缺失时自动恢复、同步到期封锁、执行到期的重置、保存灾备 `traffic_data.json` 与自然日统计 `traffic_stats.json`（保留 `.global.data_retention_days` 天，默认 400）、采集整机流量。
- 重置策略：每月某日、每 N 天、每 N 月（可指定结算日）、每年某日、指定日期一次。31 日遇小月按月末，2 月 29 日遇平年按 28 日。同一到期日只清零一次（`reset_history.json`）。菜单或 CLI 设置 29–31 日时，会提示“小月没有这一天，会在当月最后一天结算”，仍正常保存策略。
- 服务到期：北京时间到期日 00:00 起封锁该监控项全部端口的 TCP/UDP 入站、出站与转发；不影响流量与配额；延期或取消立即解封。
- 所有日期按北京时间（固定 UTC+8），与 VPS 时区和是否安装 tzdata 无关。

## 5) 限速与 TrafficCop Lite

- 出向：nft 给命中端口的包打 fw mark（`0x50000000 | minor<<12`，只占高 20 位，保留低 12 位给其他程序），`tc` fw 过滤器送进该监控项的 HTB 类（`1:4001` 起）。入向：通过 `ifb0` 重定向，每个端口 8 条 flower 过滤器。增删端口时出向随 nft map 自动生效，入向过滤器同步重建。
- 与 [TrafficCop Lite](https://github.com/duya07/trafficcop-lite)（NTC）共用统一 HTB：NTC 管 `1:1` 整机上限和 `1:30` 默认类，Dog 管端口子类；改同一张网卡的 TC 时共用 `/run/lock/traffic-tools-tc.lock`。Dog 在锁内把限速类写进 `/etc/port-traffic-dog/tc-interop.json`（`traffic-tools-dog-classes-v1`）供 NTC 核对。
- Dog 2.2 及以上与 NTC 2.1 读改写 root crontab 时共用 `/run/lock/traffic-tools-crontab.lock`，等待最多 30 秒；先持有各自的锁，再获取共享锁，只在锁内读取、合并并写回 crontab。更新或迁移失败时只恢复 Dog 自己的任务，保留其他工具新增的行。测试可用 `TRAFFIC_TOOLS_CRONTAB_LOCK_FILE` 覆写路径。混用旧版本时，旧版仍按原方式写入，不能获得这层互斥保护。
- **Dog 2.0 设置限速需要 NTC 1.2.0+**；检测到旧版 NTC 会拒绝并提示先升级。
- 外部程序改了 root qdisc 时，普通操作和开机恢复都拒绝覆盖，需在菜单 11 确认后重建。**不要与上游原版 TrafficCop 的 TC 模式同时运行**：它在流量正常时每分钟删除网卡 root qdisc。
- 可选的 `traffic-tools-tc-recovery.service`（Dog/NTC 共用，默认不启用）在开机网络就绪后恢复一次。

## 6) 通知

菜单 9 配置 Telegram、企业微信、飞书（6）、钉钉（7）和通用 Webhook（8）。各渠道可设置定时报告和间隔。Telegram 可使用官方或自定义 HTTPS 线路，HTTP 只允许本机回环。状态推送使用 `dog status` 的正文。nft 表或计数器缺失时，Dog 会发送包含修复提示的告警。

```bash
dog notify wecom --url - --enable
dog notify feishu --url - --secret - --keyword 通知 --enable
dog notify dingtalk --url - --secret - --keyword 通知 --enable
dog notify webhook --url - --header - --enable
dog notify test webhook
```

每个 `-` 按参数顺序从标准输入读取一行，终端输入会隐藏。飞书和钉钉可选填签名密钥和关键词。通用 Webhook 可选填写一条 `Name: Value` 请求头。在菜单设置请求头、签名密钥或关键词时，直接回车保留原值，输入单个 `-` 清除。CLI 为 `--header -` 输入空行可清除请求头。企业微信、飞书、钉钉和通用 Webhook 均支持 `--disable` 和 `dog notify test <渠道>`。启用但未填有效地址时，自检会提示补齐配置。

企业微信、飞书和钉钉使用 HTTPS，以 HTTP 2xx 和机器人确认接收为成功。通用 Webhook 支持 HTTPS 和 HTTP，以 HTTP 2xx（包括 204）为成功。菜单会提示 HTTP 明文传输。四个渠道每次投递最多等待 10 秒。飞书和钉钉请求体最多 20,000 字节，企业微信文本最多 2,048 字节。导出包及包内配置权限均为 `0600`，包含完整通知凭据，请按私密备份保存。

通用 Webhook 用 `POST application/json` 发送固定的八个字段。`source` 固定为 `port-traffic-dog`，`version` 为脚本版本，`host` 为该渠道配置的服务器名称或系统主机名，`title` 和 `text` 为标题和正文，`time` 为北京时间 ISO 8601（`+08:00`）。其余字段取值如下。

| `event` | `level` | 场景 |
| --- | --- | --- |
| `status` | `info` / `warning` | 状态报告，流量读数异常时为 `warning` |
| `quota_warning` | `warning` / `critical` | 配额用量达到 80% / 90% |
| `test` | `info` | 从菜单或 CLI 发送测试消息 |

按监控项开关推送（2.1）：菜单 9 →“选择推送的监控项”勾选（输入序号切换，可一次输入多个；`a` 全部推送、`n` 全部不推送），或 `dog edit m2 --notify off`。关闭的监控项不出现在推送里，报告头的“监控项 N 个”和周期总流量也不计入，接收方看不到它；它的计数器缺失也不会触发告警。所有监控项都关闭时不发送（不发空报告），只在 `notification.log` 记一条“状态报告未发送”。拆分出的新监控项继承原项的推送开关；合并以目标项为准。配置字段为 `.monitors.<id>.notify`（缺省为 true）；降级回 2.0.0 时该字段被忽略，即恢复全部推送。

配额提前告警默认开启。每个计费周期达到 80% 和 90% 时，Dog 向启用的每位 Telegram 接收者及每个已配置的其他启用渠道各发一次。下一轮只重试发送失败的接收者或渠道。流量重置后重新计算档位，等字节的配额改写（如 `1GB` 改成 `1024MB`）保留原档位。可以在菜单 9 的「配额提前告警」切换，单项 `notify=false` 会同时关闭该项的提前告警。从 2.0 或 2.1 升级时，Dog 会根据恢复后的用量登记已达到的档位，避免补发。如果进程在认领后、发送完成前被终止，已认领的发送在本周期内会跳过该档位。

## 7) IP Guard（在线 IP 与连接数限制）

菜单 12 管理独立组件 `/etc/port-traffic-dog/port-ip-guard.sh`：按本机 TCP 服务端口限制在线 IP 数和并发连接数（IPv4/IPv6 合计，`0` 为不限）。新 SYN 经 NFQUEUE（默认队列 `47683`）串行准入，超限拒绝新连接、不断开已有连接；消费者不可用或队列满时放行。需要 Python 3 与 `libnetfilter-queue1`，使用独立 nft 表与 systemd 服务 `port-traffic-dog-ip-guard.service`。不统计 UDP，不保护 FORWARD/DNAT 流量。配置示例：

```json
{"schema": "port-traffic-dog-ip-guard-v1",
 "ports": {"8443": {"max_ips": 2, "max_connections": 20, "idle_timeout": 300}}}
```

组件提供只读状态入口，不会创建配置、安装服务或重建规则：

```bash
sudo bash /etc/port-traffic-dog/port-ip-guard.sh --status
sudo bash /etc/port-traffic-dog/port-ip-guard.sh --status --json
sudo bash /etc/port-traffic-dog/port-ip-guard.sh --list
sudo bash /etc/port-traffic-dog/port-ip-guard.sh --logs
```

状态、列表、日志和只查看菜单不会创建配置或修改目录权限；尚未配置时显示“尚未设置任何限制”。日志中的损坏行会跳过，后续有效记录仍可查看。交互输入遇到 EOF 会取消当前操作并返回；限制当前 SSH 端口仍须完成两次确认。

删除最后一条有效策略会停止并禁用服务、解除本组件规则，随后重新添加策略会恢复安装和自检。组件卸载会清除自己的配置、状态、运行锁、日志及其轮转、服务和安装脚本，保留 Dog 主配置及其他日志；菜单 12 可再次安装进入。服务未停止或运行锁仍被占用时拒绝删除。

JSON 给出 `installed`、`service`（`active` / `inactive` / `absent` / `unknown`）、`engine_live`、`queue`、`started_at`、`rejected_total`、`last_reject` 及各端口上限、空闲保留秒数、在线 IP 数、连接数、空闲 IP 数和拒绝数。运行态必须通过原有 PID、队列、配置摘要及新鲜度核验；无法核验时运行数值为 `null`，仍保留可读的配置上限。旧运行态没有新增统计字段时对应值也为 `null`。参数错误返回 2，状态不可读仍返回对象并退出 0。

拒绝次数和最近拒绝记录均为“自服务启动以来”，重启清零，不是今日统计。0600 的私有运行态还保存每端口最多 50 个来源（按连接数降序，包含空闲保留中的来源）；公开 JSON 不含来源列表，最近拒绝也只给时间、端口和原因，不含来源 IP。交互菜单会按终端宽度降级布局，菜单 6 可查看来源详情；详情页最多显示 50 条并标出截断，来源 IP 只在该本地详情页出现。


## 8) 文件

```text
/usr/local/bin/port-traffic-dog.sh   主脚本
/usr/local/bin/dog                   快捷命令
/etc/port-traffic-dog/
  config.json                        配置（schema 2）
  traffic_data.json                  计数灾备
  traffic_stats.json                 自然日统计
  machine_traffic.json               网卡每日统计、读数基准与保留的旧累计
  reset_history.json                 重置历史
  tc-interop.json                    给 NTC 的限速类清单
  tc-root-qdisc.owner                Dog 创建的 root qdisc 归属标记
  backups/                           迁移与更新前备份
  logs/traffic.log                   操作审计（1 MiB 轮转）
  logs/notification.log              推送记录
  port-ip-guard.sh                   IP Guard 组件
/var/lib/port-traffic-dog/dependencies/   本脚本新增软件包的账本
```

nft 对象都在 `inet port_traffic_monitor` 表中，名字以 `ptd_` 开头。卸载后的兜底检查：

```bash
sudo nft list table inet port_traffic_monitor 2>/dev/null && echo "nft 表仍在"
IFACE=$(ip route | awk '/default/ {print $5; exit}'); sudo tc qdisc show dev "$IFACE"; ip link show ifb0 2>/dev/null
sudo crontab -l | grep -E 'port-traffic-dog' || echo "cron 已清理"
```

## 9) 开发

源码在 `src/`（按编号拼接），`port-traffic-dog.sh` 是构建产物，**改完 `src/` 后运行 `tools/build.sh` 并提交两者**（`tools/build.sh --check` 校验一致）。

```bash
tools/build.sh
bash tests/v2/unit.sh                 # 纯函数
bash tests/v2/machine-2.3.sh          # 网卡采集、周期、只读 CLI 与菜单（外部命令桩）
bash tests/v2/telegram-multi.sh       # 多接收者、逐人告警与兼容旧配置（外部命令桩）
sudo bash tests/v2/core.sh            # unshare -n 中跑真实 nft
sudo bash tests/v2/compat.sh          # 旧版 nft、残留规则、busybox crontab 与 Alpine 预装
sudo bash tests/v2/upgrade-1.5.sh     # 私有挂载中验证 1.5.23、2.0.0、2.1.0、2.2.0、2.3.0、2.4.0、2.4.1、2.4.2、2.4.3、2.4.4、2.4.5、2.4.6 更新与迁移
bash tests/logging.sh; python3 tests/dependencies.py; python3 tests/menu-layout.py; bash tests/ip-guard-regression.sh
```

真实 TC 测试（会让内核加载 ifb/sch_htb 等全局模块）只在可丢弃的测试机上跑，入口在 TrafficCop Lite 的 `tests/integration-netns.sh`（`DOG_SCRIPT=…/port-traffic-dog.sh`）。

发布时运行 `tools/release.sh v2.4.7` 生成 `dist/port-traffic-dog.sh`、`dist/port-ip-guard.sh`、`dist/SHA256SUMS`，再用 `gh release create v2.4.7 dist/*` 上传。`--update` 与 `migrate-to-custom.sh` 只接受与 `SHA256SUMS` 一致的 Release 资产。
