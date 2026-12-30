# port-traffic-dog

[简体中文](README.md) | English

Per-port traffic accounting, quotas, expiry blocking and bandwidth limiting for Linux servers. A single Bash script built on nftables and tc.

- Upstream: <https://github.com/zywe03/realm-xwPF> (`port-traffic-dog.sh` and `notifications/`)
- 2.4.7 fixes changing a port range to one that overlaps the old range on Debian 11 and Ubuntu 22.04, and traffic being counted twice when old rules were left behind. On Alpine, the preinstall script now installs a working `flock`, and scheduled tasks can be written with the built-in crontab. The minimum nftables version is now 0.9.8.
- 2.4.6 fixes the direct download address turning into the proxy address after updating through a self-hosted GitHub proxy; older versions can now update to this one through such a proxy without checksum failures.
- 2.4.5 fixes checksum failures when updating through a self-hosted GitHub proxy: the proxy may prepend its own prefix to GitHub URLs in the script, and any other change is still rejected.
- 2.4.4 rewrites the text in menus, status pages and prompts with consistent terms and full wrapping in narrow windows. Billing mode can be picked by number, replacing ports explains the effect and asks first, an online IP / connection limit with both values set to 0 is no longer saved, and a cron update failure is now reported. Menu numbers, commands and the config format are unchanged.
- 2.4.3 is a bug-fix release: new notification channels need an address before they can be enabled, a failed cron update now says the settings were saved and how to repair it, the menu can clear the request header, signing secret and keyword, the connect timeout is 5 seconds, and WeCom and Telegram show the shared status markers.
- 2.4.2 adds Feishu, DingTalk and generic Webhook notifications (items 6, 7 and 8 of menu 9, or `dog notify`), sends WeCom through the same safe path, and fixes several small issues.
- 2.4.1 is a bug-fix release: unadmitted local connections no longer take an IP Guard source slot, removing the last limit no longer leaves the service shown as failed, and a notification channel with empty credentials no longer retries quota warnings every tick.
- 2.4.0 adds multiple Telegram recipients, per-recipient quota warning retries, and read-only IP Guard status and port details. Editing a quota to an equivalent byte count keeps its warning history.
- 2.3.0 records host NIC usage per day and sums it over a billing cycle. Set the reset day and retention from menu 4 (enter `n`) or with `dog machine`. When upgrading from an earlier version, NIC records start at the first collection.
- 2.2.0: safer update rollback and counter backups, better narrow-terminal and error-state display, a read-only `dog status --json`, 80%/90% quota warnings, and a crontab lock shared with TrafficCop Lite 2.1.
- 2.0 is a core rewrite: monitors have stable IDs, so **ports can be added to or removed from an existing monitor without losing traffic**. Upgrading in place from 1.5.x migrates counters, quotas and settings.
- 2.1: redesigned interface (two grouped menu columns, monitor tables aligned by display width, consistent sub-menus) and **per-monitor notification switches** (see "6) Notifications").
- For the 1.5.x changelog, see the README at 1.5.23 (commit `8371863`).

The interface and notification messages are in Chinese.

## What changed in 2.0

| | 1.5.x | 2.0 |
| --- | --- | --- |
| Monitor identity | Port string (`"7031,7032"`); changing ports means delete and recreate, traffic resets | Stable IDs `m1`, `m2`…; ports are members and can be changed any time with `--add/--del/--set` |
| nft rules | One rule set per port; two-way billing doubled counters with duplicate rules | Interval verdict map dispatches to a chain per monitor; changing ports only edits map elements; counters store raw bytes and the billing multiplier is applied in software |
| Cron jobs | 7 or more (snapshot, reset, expiry, host traffic…) | One `--tick` per minute and one `@reboot --boot`, plus one `--send-status` per enabled notification channel |
| Notifications | External `telegram.sh` / `wecom.sh` modules | Built in; when counters cannot be read it sends an explicit error, **never an empty report** |
| Updates | Downloaded from the main branch | Only GitHub Release assets, verified against `SHA256SUMS` |
| Runtime | Relied on a `PATH=` first line in crontab | The script sets a full system PATH itself (1.5.x sent empty reports when that line was missing) |
| Other | | Split and merge monitors; audit log for config changes; `--repair` removes orphaned TC classes; fixed Beijing time (no tzdata needed) |

Requirements: Bash 4+, nftables ≥ 0.9.8, jq, iproute2, cron, flock, curl. Tested on real kernels: Debian 12 (6.1, nft 1.0.6) and Debian 13 (6.12, nft 1.1.3). On Debian 11 (nft 0.9.8), Ubuntu 22.04 (nft 1.0.2) and Alpine 3.18 and 3.22, the core tests pass in containers with real nft; bandwidth limiting was not tested there. Bandwidth limiting needs the kernel modules `sch_htb`, `cls_fw`, `cls_flower`, `ifb` and `act_mirred`.

## 1) Install

```bash
wget -O port-traffic-dog.sh https://github.com/duya07/port-traffic-dog/releases/latest/download/port-traffic-dog.sh
bash port-traffic-dog.sh            # first run installs to /usr/local/bin and creates the dog command
```

From mainland China networks you can prefix the URL with `https://v6.gh-proxy.org/`.

On Alpine, run the preinstall script first. It installs the dependencies (bash, nftables, iproute2, jq, dcron, curl, flock…) and starts `crond`:

```bash
wget -O alpine-port-traffic-dog-preinstall.sh https://raw.githubusercontent.com/duya07/port-traffic-dog/main/alpine-port-traffic-dog-preinstall.sh
sh alpine-port-traffic-dog-preinstall.sh
```

## 2) Upgrade to 2.4.7

Upgrades from 1.5.23, 2.0.0, 2.1.0, 2.2.0, 2.3.0, 2.4.0, 2.4.1, 2.4.2, 2.4.3, 2.4.4, 2.4.5 and 2.4.6 are tested. Custom builds older than 1.5.x should upgrade to 1.5.23 first.

1. Use the update menu of the installed version or `dog --update`. The new script then runs migration and restores rules. `telegram.sh` and `wecom.sh` exist only for the 1.5.x updater's checks; 2.x uses built-in notifications.
2. Or run `migrate-to-custom.sh`, which also supports the original upstream 1.4.x/1.5.x:

   ```bash
   wget -O migrate-to-custom.sh https://raw.githubusercontent.com/duya07/port-traffic-dog/main/migrate-to-custom.sh
   sudo bash migrate-to-custom.sh            # --yes skips confirmation; --from-dir DIR uses an offline release directory
   ```

   Downloads are verified against the Release `SHA256SUMS`, and a backup is written to `/etc/port-traffic-dog-migration-backup/<time>/`. If the new version fails during maintenance, the script tries to roll back and reports the result.
3. After installing a verified script by hand, run `dog --post-update` to migrate, restore rules and sync cron jobs.

What 1.5.x migration does:

- Each old port key becomes a monitor (`m1`, `m2`… in port order). Remark, billing mode, quota, reset policy, expiry date, bandwidth limit and notification settings are kept.
- Counters are read from the kernel and converted to raw bytes. Old two-way billing counters were doubled by duplicate rules, so they are halved; billed traffic shown in the interface and reports matches the pre-upgrade value. If kernel counters cannot be read, `traffic_data.json` is used.
- Old nft objects, old cron jobs and the `notifications/` directory are replaced. Other root crontab entries and the `PATH=` line are left alone.
- A pre-migration snapshot is saved in `/etc/port-traffic-dog/backups/migrate-1.5-<time>.<suffix>/`, including the old config, cron jobs, nft table, counter backup, history and notification files.
- Port-group counters from upstream 1.4.x cannot be split per port; only values in `traffic_data.json` are used. `migrate-to-custom.sh` warns before continuing.

Rolling back to 1.5.x (rarely needed): restore cron jobs from `crontab.txt` in the migration backup, delete the `inet port_traffic_monitor` table, put the backed-up files back in `/etc/port-traffic-dog/`, reinstall the 1.5.x script, then run `port-traffic-dog.sh --restore-nft-runtime`. To keep traffic recorded after the upgrade, multiply the 2.x raw counters (`dog list --json`) by the billing multiplier and write them into `traffic_data.json` first.

## 3) Usage

`dog` opens the menu. Every action also has a command-line form; add `--yes` to skip confirmation:

```text
dog list [--json]                     list monitors
dog status                            print the status report (same as notifications, not sent)
dog status --json                     read-only JSON of monitors, rule health and host NIC usage
dog machine [--json]                  current NIC billing cycle, usage, earliest record
dog machine --reset-day 15 --keep-days 400 [--yes]  set NIC reset day and shared retention
dog telegram --chat-ids '123456,-100123456,@example_channel'  set Telegram recipients
dog add 8080                          one port
dog add 80,443 --remark web           one monitor with several ports
dog add "80;443"                      two monitors
dog add 8000-8010                     port range
dog edit m1 --add 8443                add a port (traffic continues)
dog edit m1 --del 80 | --set 80,8443  remove a port / replace the whole set
dog edit m1 --quota 500GB | 0         quota (0 = unlimited)
dog edit m1 --billing double|single   billing: two-way (in+out)×2, one-way in+out
dog edit m1 --limit 100Mbps | 0       bandwidth limit (applies to upload and download separately)
dog edit m1 --expiry 2027-12-31 | 0   service expiry date
dog edit m1 --reset monthly:1 | days:30[@start] | months:3[@start][:billing-day] | yearly:1-1 | once:YYYY-MM-DD | none
dog split m1 8443 [--copy]            move a port to a new monitor (--copy copies quota/reset/expiry)
dog merge m2 m1                       merge: traffic is added, m1's settings are kept
dog reset m1                          reset this cycle's traffic now (next reset date unchanged)
dog remove m1
dog edit m1 --notify off              exclude from status notifications (default on; stats and quota unaffected)
```

`edit/remove/reset` also accept a port number instead of an ID. A port can belong to only one monitor; overlaps are rejected.

`dog status --json` prints a read-only schema 1 object with `version`, `generated_at` (ISO 8601, Beijing time), all `monitors` (including those with notifications off) and `health.nft_table`, `health.nft_drift`, `health.cron_in_sync`. It does not install dependencies, write config, take locks or restore rules. If the config cannot be read it reports to stderr and exits non-zero.

Each monitor has `id`, `ports`, `remark`, `billing_mode`, `in_bytes`, `out_bytes`, `used_bytes`, `quota_bytes`, `used_percent`, `period_start`, `period_end`, `expiry_date`, `bandwidth_limit`, `notify` and `state`. In and out are raw integer counters; `used_bytes` applies the billing multiplier. Without a quota, the quota and percentage are `null`; without automatic reset, `period_end` is `null`. `state` depends only on quota and expiry: `expired`, then `over` (quota reached), then `warn` (80% or more), otherwise `ok`. It is not affected by rule or cron drift. When nft cannot be read the object is still printed with `nft_table=false`, `nft_drift=null`, unknown counters, usage and percentage as `null`, and `state=unknown` (still `expired` if expired). A single missing counter also stays unknown rather than being reported as zero. When the table is readable, `nft_drift` is a boolean for rule drift. `cron_in_sync` is `null` when crontab cannot be read, otherwise a boolean. Plain `dog status` and `dog list --json` keep their formats. Byte counts are JSON integers; precision is not guaranteed above `2^53`.

The menu has two numbered columns. Left, "Monitors": 1 add, 2 edit ports (add, remove, replace, split, merge), 3 delete, 4 quota and reset, 5 rate limits, 6 expiry, 7 billing and remark, 8 reset now, 9 notifications. Right, "Maintenance": 10 self-check/repair, 11 rate limit conflicts and boot recovery, 12 online IP and connection limits, 13 dependencies, 14 import/export, 15 audit log, 16 update, 17 uninstall (same numbers as 2.0). When the terminal is too narrow for two columns it switches to one. The monitor table shows usage bars on wide terminals, only percentages when narrower, and two lines per monitor when narrower still.

### Telegram recipients

Enter comma- or space-separated Chat IDs in the notification menu, or run `dog telegram --chat-ids '123456,-100123456,@example_channel'`. The list holds up to 10 numeric IDs (including negative group IDs) or `@channel` names. Duplicate entries keep their first position. Pressing Enter in the menu keeps the current list, and the menu masks each entry. Configure the bot token in the menu.

`notifications.telegram.chat_ids` stores the list, and `chat_id` stores its first entry. Old configs without the list still use `chat_id`. After a downgrade to 2.3 or earlier, only the first recipient receives messages. The list is included in config export, import and update backups and rollback.

Dog sends the same status report to each recipient and records each result. Quota warnings retry only failed deliveries. On upgrade, previous channel-wide claims are carried over to the recipients configured at that time. New recipients start with levels already reached in the current cycle recorded, and removed recipients' warning entries are cleared. If Telegram upgrades a group to a supergroup, Dog replaces its ID and moves its warning entries. A list change that adds recipients requires a readable quota snapshot to save.

### Host NIC billing cycle

Host NIC usage is the raw inbound and outbound delta of all physical interfaces, recorded per day (Beijing time) in `machine_traffic.json`. By default a cycle starts on the 1st of each month. To match your provider's billing day, enter `n` in menu 4 (works with no monitors) or run `dog machine --reset-day 15 --keep-days 400`. The reset day is 1–31; short months use their last day. Changing the day re-sums existing daily records. The main screen shows the cycle start and monthly reset day, and notes "records since MM-DD" when records begin later than the cycle start.

Retention can be 31–3650 days (default 400) and applies to both monitor and NIC daily stats. If an old config sets 1–30, NIC records keep at least 31 days and monitors keep the configured value. Values above 3650 set by hand are treated as 3650 for NIC display and collection; monitors use the configured value. Pressing Enter in the menu keeps the current value. Before install or migration, setting values asks you to run `dog` first; querying reads the default NIC settings.

When upgrading from a version without daily records, Dog keeps the old `.monthly` data. The first collection records a baseline, and later deltas go into daily records. Usage for that first cycle may be low, and the record start is shown when it is later than the cycle start. An upgrade from 2.3.0 keeps existing daily records. Export includes the reset day and retention. Update backups and rollback include the whole NIC file.

The `machine` object in `dog status --json` equals `dog machine --json`. `period_start` and `next_reset` give the cycle start and next reset date; `reset_day` and `keep_days` give the settings. `rx` and `tx` are raw inbound and outbound bytes for the cycle, `earliest` is the earliest record date, and `complete` means that date is not later than the cycle start. With no usable records the settings are still given, `available` and `complete` are `false`, and `rx`, `tx` and `earliest` are `null`. When daily records are an empty object, `available` is `true`, bytes are 0 and `earliest` is `null`. Queries only read existing files.

### Maintenance commands

| Command | Purpose |
| --- | --- |
| `dog --self-check` | Check dependencies, whether cron's minimal environment finds nft, the cron service, config, nft rules vs config, bandwidth objects, cron jobs, counter backup age and notification settings |
| `dog --repair` | Install dependencies (asks unless `--yes`), migrate old config, rebuild nft rules and limits, remove orphaned TC classes, refresh cron jobs, then self-check |
| `dog --tc-status` / `--recover-tc --manual` | Read-only view of the shared HTB state / explicit rebuild (may delete a conflicting root qdisc) |
| `dog --restore-runtime` | Restore nft and TC from config and counter backup |
| `dog --export [dir]` / `--import file` | Export / import a config bundle (a failed import rolls back completely; archives with unsafe paths such as `..` are rejected) |
| `dog --dependencies check\|install\|owned\|remove` | Check dependencies, install missing ones, list packages this script added, remove them by ledger |
| `dog --logs` | Recent audit log |
| `dog --update [--force]` | Update from the Release (`SHA256SUMS` verified, rollback on failure; same version is not reinstalled and downgrades are refused unless `--force`) |
| `dog --uninstall [--keep-config]` | Remove rules, limits, cron jobs and scripts; config is removed too by default |

1.5.x command names (`--snapshot-traffic`, `--send-telegram-status`, `--restore-nft-runtime`…) still work and map to the 2.x equivalents.

## 4) Stats, quotas, resets and expiry

- Counters store raw bytes; billed traffic = raw bytes × multiplier (two-way 2, one-way 1). Quotas are pushed to nft as `quota ÷ multiplier`, so the interface and kernel blocking use the same measure.
- Every minute `--tick` restores missing rules, syncs expiry blocking, runs due resets, saves the counter backup `traffic_data.json` and daily stats `traffic_stats.json` (kept for `.global.data_retention_days`, default 400), and collects host NIC traffic.
- Reset policies: a day of each month, every N days, every N months (optional billing day), a day each year, or once on a date. Day 31 in short months uses the last day; Feb 29 in non-leap years uses the 28th. Each due date resets only once (`reset_history.json`). Setting day 29–31 in the menu or CLI shows a note that short months settle on their last day; the policy is saved normally.
- Expiry: from 00:00 Beijing time on the expiry date, all TCP/UDP inbound, outbound and forwarded traffic on the monitor's ports is blocked. Traffic and quota are unaffected. Extending or clearing the date unblocks immediately.
- All dates use Beijing time (fixed UTC+8), regardless of the server time zone or tzdata.

## 5) Bandwidth limits and TrafficCop Lite

- Outbound: nft sets an fw mark on matching packets (`0x50000000 | minor<<12`, upper 20 bits only, leaving the lower 12 bits for other programs), and a tc fw filter sends them to the monitor's HTB class (from `1:4001`). Inbound: redirected through `ifb0`, with 8 flower filters per port. When ports change, outbound follows the nft map automatically and inbound filters are rebuilt.
- Shares one HTB tree with [TrafficCop Lite](https://github.com/duya07/trafficcop-lite) (NTC): NTC owns the `1:1` host limit and the `1:30` default class, Dog owns the per-port child classes. Both take `/run/lock/traffic-tools-tc.lock` when changing TC on the same interface. Inside the lock Dog writes its classes to `/etc/port-traffic-dog/tc-interop.json` (`traffic-tools-dog-classes-v1`) for NTC to check.
- Dog 2.2+ and NTC 2.1 share `/run/lock/traffic-tools-crontab.lock` (waiting up to 30 seconds) when editing root crontab. Each takes its own lock first, then the shared lock, and reads, merges and writes crontab inside it. A failed update or migration restores only Dog's own jobs and keeps lines added by other tools. Tests can override the path with `TRAFFIC_TOOLS_CRONTAB_LOCK_FILE`. Older versions do not take this lock and are not protected.
- **Bandwidth limits in Dog 2.0 need NTC 1.2.0+**; with an older NTC, Dog refuses and asks you to upgrade it first.
- If another program changed the root qdisc, normal operations and boot recovery refuse to overwrite it; confirm in menu 11 to rebuild. **Do not run alongside the TC mode of the original upstream TrafficCop**: it deletes the interface root qdisc every minute while traffic is normal.
- The optional `traffic-tools-tc-recovery.service` (shared by Dog and NTC, off by default) restores once at boot after the network is up.

## 6) Notifications

Use menu 9 to configure Telegram, WeCom, Feishu (6), DingTalk (7) and the generic webhook (8). Each channel has its own report setting and interval. Telegram can use the official API or a custom HTTPS endpoint. Plain HTTP is allowed on loopback. Notifications reuse the `dog status` report text. If the nft table or counters are missing, Dog sends a warning with repair instructions.

```bash
dog notify wecom --url - --enable
dog notify feishu --url - --secret - --keyword Notice --enable
dog notify dingtalk --url - --secret - --keyword Notice --enable
dog notify webhook --url - --header - --enable
dog notify test webhook
```

Each `-` reads one line from standard input in option order, with hidden input on a terminal. Feishu and DingTalk support an optional signing secret and keyword. The generic webhook accepts one optional `Name: Value` header. When editing the header, signing secret, or keyword in the menu, press Enter to keep the current value or enter a single `-` to clear it. For `--header -` in the CLI, enter a blank line to clear the header. All four channels support `--disable` and `dog notify test <channel>`. Self-check reports enabled channels that are missing a valid URL.

WeCom, Feishu and DingTalk use HTTPS and require HTTP 2xx and a platform acknowledgement. The generic webhook supports HTTPS and HTTP and treats HTTP 2xx, including 204, as success. The menu identifies plain HTTP. All four channels allow up to 10 seconds per delivery. Feishu and DingTalk requests are limited to 20,000 bytes and WeCom text to 2,048 bytes. The export archive and the configuration inside are both mode `0600` and contain complete notification credentials. Keep the archive private.

The generic webhook sends eight fields via `POST application/json`. `source` is `port-traffic-dog`, `version` is the script version, `host` is the server name configured for that channel or the system hostname, `title` and `text` contain the message, and `time` is ISO 8601 in Beijing time (`+08:00`). The remaining fields describe the event.

| `event` | `level` | When sent |
| --- | --- | --- |
| `status` | `info` / `warning` | Status report, with `warning` when traffic readings are unavailable |
| `quota_warning` | `warning` / `critical` | Quota reaches 80% / 90% |
| `test` | `info` | Test message from the menu or CLI |

Per-monitor switches (2.1): in menu 9, "select monitors to report", toggle by number (several at once; `a` for all, `n` for none), or run `dog edit m2 --notify off`. A disabled monitor is left out of reports, the monitor count and the cycle total; its missing counters do not trigger alerts either. If every monitor is disabled nothing is sent (no empty report); `notification.log` records "status report not sent". A monitor split off inherits the switch; a merge keeps the target's setting. The field is `.monitors.<id>.notify` (default true); 2.0.0 ignores it, which means all monitors are reported after a downgrade.

Quota warnings are on by default. At 80% and 90% in each billing cycle, Dog sends one message to each enabled Telegram recipient and to each other channel that is enabled and configured. The next cron run retries only recipients or channels whose delivery failed. Traffic resets recalculate the levels, and equivalent quota edits (such as `1GB` to `1024MB`) keep recorded levels. Toggle quota warnings in menu 9. Setting `notify=false` on a monitor also turns off its warnings. When upgrading from 2.0 or 2.1, Dog records levels already reached using the restored usage. If the process is killed after claiming a delivery and before completing it, that delivery is skipped for the rest of the cycle.

## 7) IP Guard (online IP and concurrent connection limits)

Menu 12 manages the separate component `/etc/port-traffic-dog/port-ip-guard.sh`. It limits online IPs and concurrent connections per local TCP service port (IPv4 and IPv6 combined; `0` means unlimited). New SYNs are admitted one at a time through NFQUEUE (default queue `47683`); over the limit, new connections are refused and existing ones are kept. If the consumer is unavailable or the queue is full, packets are accepted. It needs Python 3 and `libnetfilter-queue1`, and uses its own nft table and the systemd service `port-traffic-dog-ip-guard.service`. UDP is not counted and FORWARD/DNAT traffic is not covered. Example config:

```json
{"schema": "port-traffic-dog-ip-guard-v1",
 "ports": {"8443": {"max_ips": 2, "max_connections": 20, "idle_timeout": 300}}}
```

The component provides read-only status, limits and log queries. These commands leave configuration and services untouched.

```bash
sudo bash /etc/port-traffic-dog/port-ip-guard.sh --status
sudo bash /etc/port-traffic-dog/port-ip-guard.sh --status --json
sudo bash /etc/port-traffic-dog/port-ip-guard.sh --list
sudo bash /etc/port-traffic-dog/port-ip-guard.sh --logs
```

Viewing the component's own menu leaves its config untouched. An unconfigured component reports that no limits are set. The log view skips malformed lines. EOF cancels the current operation, and limiting the current SSH port requires two confirmations.

Deleting the last effective policy stops and disables the service and removes its rules. Adding a policy again reinstalls the service and checks the rules. Uninstall removes the component's own config, state, lock, logs and rotations, service and installed script. It preserves the main Dog config and other logs. Removal proceeds once the service has stopped and its lock can be acquired. Menu 12 can reinstall the component.

Status JSON includes `installed`, `service` (`active`, `inactive`, `absent` or `unknown`), `engine_live`, `queue`, `started_at`, `rejected_total`, `last_reject` and the limits and usage for each port. Runtime data is verified against the PID, queue, config hash and freshness. Unavailable runtime fields are `null`, and readable limits are still reported. Invalid arguments exit 2. Unavailable status still returns an object and exits 0.

Reject totals and the latest rejection cover the current service run and reset when it restarts. Private state stores up to 50 sources per port in descending connection-count order, including idle sources. Public JSON omits source IPs. The interactive menu fits the terminal width, and option 6 shows the local source list and indicates when it was truncated.

## 8) Files

```text
/usr/local/bin/port-traffic-dog.sh   main script
/usr/local/bin/dog                   shortcut command
/etc/port-traffic-dog/
  config.json                        config (schema 2)
  traffic_data.json                  counter backup
  traffic_stats.json                 daily stats
  machine_traffic.json               NIC daily stats, counter baseline and old cumulative data
  reset_history.json                 reset history
  tc-interop.json                    bandwidth classes for NTC
  tc-root-qdisc.owner                marker for a root qdisc created by Dog
  backups/                           backups before migration and update
  logs/traffic.log                   audit log (rotated at 1 MiB)
  logs/notification.log              notification log
  port-ip-guard.sh                   IP Guard component
/var/lib/port-traffic-dog/dependencies/   ledger of packages this script installed
```

All nft objects are in the `inet port_traffic_monitor` table with names starting with `ptd_`. To check after uninstalling:

```bash
sudo nft list table inet port_traffic_monitor 2>/dev/null && echo "nft table still present"
IFACE=$(ip route | awk '/default/ {print $5; exit}'); sudo tc qdisc show dev "$IFACE"; ip link show ifb0 2>/dev/null
sudo crontab -l | grep -E 'port-traffic-dog' || echo "cron cleaned"
```

## 9) Development

Sources are in `src/` (concatenated in numeric order); `port-traffic-dog.sh` is the build output. **After editing `src/`, run `tools/build.sh` and commit both** (`tools/build.sh --check` verifies they match).

```bash
tools/build.sh
bash tests/v2/unit.sh                 # pure functions
bash tests/v2/machine-2.3.sh          # NIC collection, cycles, read-only CLI and menu (command stubs)
bash tests/v2/telegram-multi.sh       # multiple recipients, per-recipient warnings and legacy configs (command stubs)
sudo bash tests/v2/core.sh            # real nft inside unshare -n
sudo bash tests/v2/compat.sh          # older nft, leftover rules, busybox crontab and Alpine preinstall
sudo bash tests/v2/upgrade-1.5.sh     # private-mount upgrades and migrations from 1.5.23 and 2.0.0 through 2.4.6
bash tests/logging.sh; python3 tests/dependencies.py; python3 tests/menu-layout.py; bash tests/ip-guard-regression.sh
```

Real TC tests load global kernel modules (ifb, sch_htb…), so run them only on disposable test machines. The entry point is TrafficCop Lite's `tests/integration-netns.sh` (`DOG_SCRIPT=…/port-traffic-dog.sh`).

To release, run `tools/release.sh v2.4.7` to produce `dist/port-traffic-dog.sh`, `dist/port-ip-guard.sh` and `dist/SHA256SUMS`, then upload with `gh release create v2.4.7 dist/*`. `--update` and `migrate-to-custom.sh` only accept Release assets matching `SHA256SUMS`.
