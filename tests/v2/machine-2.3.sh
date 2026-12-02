#!/bin/bash
# 2.3 网卡日记录与周期：真实业务函数 + 临时 sys/proc/config；仅桩外部命令。
# shellcheck disable=SC1090
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
CASES=(period-dates daily-accumulate period-rollover reset-day-recompute incomplete-records retention-floor retention-config first-sample empty-daily boot-and-rollback legacy-upgrade null-daily physical-only write-failure corrupt-recover corrupt-read new-interface corrupt-daily-entry corrupt-raw-state empty-daily-no-baseline reset-day-default)
if [ "${1:-}" != --case ]; then
    failures=0
    for name in "${CASES[@]}"; do
        if bash "$0" --case "$name"; then printf 'PASS %s\n' "$name"; else printf 'FAIL %s\n' "$name"; failures=$((failures + 1)); fi
    done
    printf 'machine-2.3: cases=%s failures=%s\n' "${#CASES[@]}" "$failures"
    [ "$failures" -eq 0 ]
    exit
fi
TMP_BASE=$(realpath "${TMPDIR:-/tmp}")
T=$(mktemp -d "$TMP_BASE/machine23.XXXXXX")
cleanup() {
    local resolved
    resolved=$(realpath "$T") || return
    case "$resolved" in "$TMP_BASE"/machine23.*) rm -rf -- "$resolved" ;; *) return 1 ;; esac
}
trap cleanup EXIT
export PORT_TRAFFIC_DOG_CONFIG_DIR="$T/config" PORT_TRAFFIC_DOG_INSTALL_PATH="$T/installed.sh"
export PORT_TRAFFIC_DOG_SHORTCUT_PATH="$T/dog" PORT_TRAFFIC_DOG_LOCK_FILE="$T/dog.lock" NO_COLOR=1
export TRAFFIC_TOOLS_CRONTAB_LOCK_FILE="$T/cron.lock" TRAFFIC_TOOLS_TC_LOCK_FILE="$T/tc.lock"
export TRAFFICCOP_CONFIG_FILE="$T/ntc.conf" TRAFFICCOP_TC_STATE_FILE="$T/ntc.state"
export TRAFFICCOP_MONITOR_SCRIPT="$T/ntc-monitor" TRAFFIC_TOOLS_TC_RECOVERY_RUNNER="$T/recover"
export TRAFFIC_TOOLS_TC_RECOVERY_UNIT_FILE="$T/recovery.service"
export PORT_TRAFFIC_DOG_MACHINE_SYS_NET_DIR="$T/sys/net"
export PORT_TRAFFIC_DOG_MACHINE_PROC_NET_DEV="$T/proc-net-dev"
export PORT_TRAFFIC_DOG_MACHINE_BOOT_ID_FILE="$T/boot-id"
export TEST_MACHINE_TODAY=2026-12-02
mkdir -p "$T/config" "$T/sys/net/ens3/device" "$T/sys/net/ens4/device" "$T/sys/net/lo" "$T/sys/net/wg0"
printf 'boot-a\n' > "$T/boot-id"
source <(sed '$d' "$ROOT/port-traffic-dog.sh")
# 只替换外部 date，业务日期函数仍为原实现。
date() {
    case "$*" in +%Y-%m-%d) printf '%s\n' "$TEST_MACHINE_TODAY" ;; *) command date "$@" ;; esac
}
# 旧版本还不认识读路径覆盖；红态也不读取真实 /proc 计数。
cat() {
    if [ "${1:-}" = /proc/sys/kernel/random/boot_id ]; then command cat "$T/boot-id"
    elif [ "${1:-}" = /proc/net/dev ]; then command cat "$T/proc-net-dev"
    else command cat "$@"; fi
}
awk() {
    local args=() arg
    for arg in "$@"; do [ "$arg" != /proc/net/dev ] || arg="$T/proc-net-dev"; args+=("$arg"); done
    command awk "${args[@]}"
}
# 一旦误入网络/服务/cron 操作立即失败，不接触宿主。
nft() { printf 'unexpected nft\n' >> "$T/unexpected"; return 99; }
tc() { printf 'unexpected tc\n' >> "$T/unexpected"; return 99; }
systemctl() { printf 'unexpected systemctl\n' >> "$T/unexpected"; return 99; }
crontab() { printf 'unexpected crontab\n' >> "$T/unexpected"; return 99; }
curl() { printf 'unexpected curl\n' >> "$T/unexpected"; return 99; }
default_config_json > "$CONFIG_FILE"
netdev() {
    printf 'Inter-| Receive | Transmit\n face |bytes packets errs drop fifo frame compressed multicast|bytes packets errs drop fifo colls carrier compressed\n' > "$T/proc-net-dev"
    printf 'ens3: %s 0 0 0 0 0 0 0 %s 0 0 0 0 0 0 0\n' "$1" "$2" >> "$T/proc-net-dev"
    printf 'ens4: %s 0 0 0 0 0 0 0 %s 0 0 0 0 0 0 0\n' "${3:-0}" "${4:-0}" >> "$T/proc-net-dev"
    printf 'lo: 999999 0 0 0 0 0 0 0 999999 0 0 0 0 0 0 0\nwg0: 888888 0 0 0 0 0 0 0 888888 0 0 0 0 0 0 0\n' >> "$T/proc-net-dev"
}
seed() {
    printf '%s\n' '{"lifetime_raw":{"boot_id":"boot-a","ifaces":{"ens3":{"rx_bytes":1000,"tx_bytes":2000},"ens4":{"rx_bytes":100,"tx_bytes":200}}},"daily":{},"monthly":{"ifaces":{"ens3":{"rx_bytes":999999999,"tx_bytes":888888888}},"reset_at":12345}}' > "$MACHINE_TRAFFIC_FILE"
}
summary() { machine_traffic_json; }
case "$2" in
    period-dates)
        while read -r day today expected_start expected_next; do
            got=$(machine_period_dates "$day" "$today")
            [ "$got" = "$expected_start $expected_next" ] || { printf 'period %s/%s: %s != %s %s\n' "$day" "$today" "$got" "$expected_start" "$expected_next"; exit 1; }
        done <<'EOF'
1 2026-12-02 2026-12-01 2027-01-01
1 2026-12-01 2026-12-01 2027-01-01
15 2026-12-14 2026-11-15 2026-12-15
15 2026-12-15 2026-12-15 2027-01-15
31 2026-02-27 2026-01-31 2026-02-28
31 2026-02-28 2026-02-28 2026-03-31
31 2028-02-28 2028-01-31 2028-02-29
31 2028-02-29 2028-02-29 2028-03-31
31 2026-04-30 2026-04-30 2026-05-31
15 2026-01-01 2025-12-15 2026-01-15
08 2026-08-08 2026-08-08 2026-09-08
29 2026-02-27 2026-01-29 2026-02-28
29 2026-02-28 2026-02-28 2026-03-29
30 2026-02-27 2026-01-30 2026-02-28
30 2026-02-28 2026-02-28 2026-03-30
29 2028-02-28 2028-01-29 2028-02-29
29 2028-02-29 2028-02-29 2028-03-29
30 2028-02-28 2028-01-30 2028-02-29
30 2028-02-29 2028-02-29 2028-03-30
EOF
        ;;
    daily-accumulate)
        seed; netdev 1050 2060 110 220; collect_machine_traffic
        jq -e '.daily["2026-12-02"]=={rx:60,tx:80}' "$MACHINE_TRAFFIC_FILE" >/dev/null
        netdev 1080 2100 130 250; collect_machine_traffic
        jq -e '.daily["2026-12-02"]=={rx:110,tx:150}' "$MACHINE_TRAFFIC_FILE" >/dev/null
        TEST_MACHINE_TODAY=2026-12-03; netdev 1100 2130 140 260; collect_machine_traffic
        jq -e '.daily["2026-12-02"]=={rx:110,tx:150} and .daily["2026-12-03"]=={rx:30,tx:40}' "$MACHINE_TRAFFIC_FILE" >/dev/null ;;
    period-rollover)
        seed
        jq '.daily={"2026-11-30":{rx:100,tx:200}}' "$MACHINE_TRAFFIC_FILE" > "$T/new"
        mv "$T/new" "$MACHINE_TRAFFIC_FILE"
        TEST_MACHINE_TODAY=2026-11-30
        summary | jq -e '.period_start=="2026-11-01" and .next_reset=="2026-12-01" and .rx==100 and .tx==200' >/dev/null
        TEST_MACHINE_TODAY=2026-12-01
        jq '.daily["2026-12-01"]={rx:7,tx:9}' "$MACHINE_TRAFFIC_FILE" > "$T/new"; mv "$T/new" "$MACHINE_TRAFFIC_FILE"
        summary | jq -e '.period_start=="2026-12-01" and .next_reset=="2027-01-01" and .rx==7 and .tx==9' >/dev/null ;;
    reset-day-recompute)
        seed
        jq '.daily={"2026-11-15":{rx:100,tx:200},"2026-12-01":{rx:7,tx:9}}' "$MACHINE_TRAFFIC_FILE" > "$T/new"; mv "$T/new" "$MACHINE_TRAFFIC_FILE"
        summary | jq -e '.rx==7 and .tx==9' >/dev/null
        config_update '.global.machine_reset_day=15'
        summary | jq -e '.period_start=="2026-11-15" and .next_reset=="2026-12-15" and .rx==107 and .tx==209' >/dev/null ;;
    incomplete-records)
        seed; netdev 1050 2060 110 220; collect_machine_traffic
        summary | jq -e '.complete==false and .earliest=="2026-12-02" and .period_start=="2026-12-01" and .rx==60' >/dev/null
        TEST_MACHINE_TODAY=2027-01-01
        summary | jq -e '.complete==true and .period_start=="2027-01-01" and .rx==0' >/dev/null ;;
    retention-floor)
        config_update '.global.data_retention_days=2'
        seed
        jq '.daily={"2026-10-31":{rx:1,tx:1},"2026-11-01":{rx:2,tx:2},"2026-11-30":{rx:3,tx:3}}' "$MACHINE_TRAFFIC_FILE" > "$T/new"; mv "$T/new" "$MACHINE_TRAFFIC_FILE"
        netdev 1000 2000 100 200; collect_machine_traffic
        jq -e '(.daily|has("2026-10-31")|not) and (.daily|has("2026-11-01")) and (.daily|has("2026-11-30"))' "$MACHINE_TRAFFIC_FILE" >/dev/null
        summary | jq -e '.keep_days==31' >/dev/null
        [ "$(stats_retention_days)" = 2 ] ;;
    retention-config)
        seed
        jq '.daily={"2025-10-27":{rx:1,tx:1},"2025-10-28":{rx:2,tx:2}}' "$MACHINE_TRAFFIC_FILE" > "$T/new"; mv "$T/new" "$MACHINE_TRAFFIC_FILE"
        netdev 1000 2000 100 200; collect_machine_traffic
        jq -e '(.daily|has("2025-10-27")|not) and (.daily|has("2025-10-28"))' "$MACHINE_TRAFFIC_FILE" >/dev/null
        summary | jq -e '.reset_day==1 and .keep_days==400' >/dev/null ;;
    first-sample)
        netdev 1000 2000 100 200; collect_machine_traffic
        jq -e '.daily["2026-12-02"]=={rx:0,tx:0} and .lifetime_raw.ifaces.ens3=={rx_bytes:1000,tx_bytes:2000} and (has("monthly")|not)' "$MACHINE_TRAFFIC_FILE" >/dev/null
        netdev 1050 2060 110 220; collect_machine_traffic
        jq -e '.daily["2026-12-02"]=={rx:60,tx:80}' "$MACHINE_TRAFFIC_FILE" >/dev/null ;;
    empty-daily)
        seed; netdev 1050 2060 110 220; collect_machine_traffic
        jq -e '.daily["2026-12-02"]=={rx:60,tx:80}' "$MACHINE_TRAFFIC_FILE" >/dev/null ;;
    boot-and-rollback)
        seed; printf 'boot-b\n' > "$T/boot-id"; netdev 50 70 10 20; collect_machine_traffic
        jq -e '.daily["2026-12-02"]=={rx:60,tx:90} and .lifetime_raw.boot_id=="boot-b"' "$MACHINE_TRAFFIC_FILE" >/dev/null
        netdev 5 7 1 2; collect_machine_traffic
        jq -e '.daily["2026-12-02"]=={rx:66,tx:99}' "$MACHINE_TRAFFIC_FILE" >/dev/null
        collect_machine_traffic
        jq -e '.daily["2026-12-02"]=={rx:66,tx:99}' "$MACHINE_TRAFFIC_FILE" >/dev/null ;;
    legacy-upgrade|null-daily)
        seed
        if [ "$2" = null-daily ]; then jq '.daily=null' "$MACHINE_TRAFFIC_FILE" > "$T/new"
        else jq 'del(.daily)' "$MACHINE_TRAFFIC_FILE" > "$T/new"; fi
        mv "$T/new" "$MACHINE_TRAFFIC_FILE"
        old_monthly=$(jq -cS .monthly "$MACHINE_TRAFFIC_FILE")
        netdev 1050 2060 110 220; collect_machine_traffic
        jq -e '.daily["2026-12-02"]=={rx:0,tx:0}' "$MACHINE_TRAFFIC_FILE" >/dev/null
        [ "$(jq -cS .monthly "$MACHINE_TRAFFIC_FILE")" = "$old_monthly" ]
        netdev 1080 2100 130 250; collect_machine_traffic
        jq -e '.daily["2026-12-02"]=={rx:50,tx:70}' "$MACHINE_TRAFFIC_FILE" >/dev/null
        [ "$(jq -cS .monthly "$MACHINE_TRAFFIC_FILE")" = "$old_monthly" ]
        summary | jq -e '.earliest=="2026-12-02" and .complete==false' >/dev/null ;;
    physical-only)
        [ "$(list_machine_interfaces)" = $'ens3\nens4' ]
        netdev 1000 2000 100 200; collect_machine_traffic
        netdev 1050 2060 110 220; collect_machine_traffic
        jq -e '.daily["2026-12-02"]=={rx:60,tx:80} and (.lifetime_raw.ifaces|keys)==["ens3","ens4"]' "$MACHINE_TRAFFIC_FILE" >/dev/null ;;
    write-failure)
        seed; netdev 1050 2060 110 220
        before=$(sha256sum "$MACHINE_TRAFFIC_FILE")
        mv() { return 1; }
        rc=0; collect_machine_traffic || rc=$?
        [ "$rc" -ne 0 ]
        [ "$(sha256sum "$MACHINE_TRAFFIC_FILE")" = "$before" ]
        (exec 5>"$CONFIG_DIR/.machine_traffic.lock"; command flock -n 5) ;;
    corrupt-recover)
        shopt -s nullglob
        expected_copies=0
        for broken in '{' '[]' 'null' '{"daily":[]}'; do
            printf '%s\n' "$broken" > "$MACHINE_TRAFFIC_FILE"
            cp "$MACHINE_TRAFFIC_FILE" "$T/broken-original"
            netdev 1050 2060 110 220; collect_machine_traffic
            jq -e '.daily["2026-12-02"]=={rx:0,tx:0} and .lifetime_raw.ifaces.ens3=={rx_bytes:1050,tx_bytes:2060}' "$MACHINE_TRAFFIC_FILE" >/dev/null
            copies=("$MACHINE_TRAFFIC_FILE".corrupt.*)
            expected_copies=$((expected_copies + 1))
            [ "${#copies[@]}" -eq "$expected_copies" ]
            matched=0
            for copy in "${copies[@]}"; do
                if cmp -s "$T/broken-original" "$copy"; then matched=$((matched + 1)); fi
            done
            [ "$matched" -eq 1 ]
            grep -F 'machine_traffic.json 无法解析' "$NOTIFY_LOG_FILE" >/dev/null
            netdev 1080 2100 130 250; collect_machine_traffic
            jq -e '.daily["2026-12-02"]=={rx:50,tx:70}' "$MACHINE_TRAFFIC_FILE" >/dev/null
        done ;;
    corrupt-read)
        shopt -s nullglob
        for broken in '{' '[]' 'null' '{"daily":[]}' '{"daily":{"2026-12-02":{"rx":"bad","tx":1}}}' '{"daily":{},"lifetime_raw":"bad"}' '{"daily":{},"lifetime_raw":{"boot_id":7,"ifaces":{}}}' '{} {}'; do
            printf '%s\n' "$broken" > "$MACHINE_TRAFFIC_FILE"
            before=$(sha256sum "$MACHINE_TRAFFIC_FILE")
            [ "$(machine_traffic_json 2>"$T/read-error")" = null ]
            [ ! -s "$T/read-error" ]
            [ -z "$(machine_traffic_summary 2>"$T/read-error")" ]
            [ ! -s "$T/read-error" ]
            [ "$(sha256sum "$MACHINE_TRAFFIC_FILE")" = "$before" ]
        done
        copies=("$MACHINE_TRAFFIC_FILE".corrupt.*)
        [ "${#copies[@]}" -eq 0 ]
        [ ! -e "$CONFIG_DIR/.machine_traffic.lock" ]
        [ ! -e "$NOTIFY_LOG_FILE" ] ;;
    new-interface)
        seed
        jq 'del(.lifetime_raw.ifaces.ens4)' "$MACHINE_TRAFFIC_FILE" > "$T/new"; mv "$T/new" "$MACHINE_TRAFFIC_FILE"
        netdev 1050 2060 5000 6000; collect_machine_traffic
        jq -e '.daily["2026-12-02"]=={rx:50,tx:60} and .lifetime_raw.ifaces.ens4=={rx_bytes:5000,tx_bytes:6000}' "$MACHINE_TRAFFIC_FILE" >/dev/null
        netdev 1080 2100 5010 6020; collect_machine_traffic
        jq -e '.daily["2026-12-02"]=={rx:90,tx:120}' "$MACHINE_TRAFFIC_FILE" >/dev/null
        printf 'boot-b\n' > "$T/boot-id"
        netdev 20 30 40 50; collect_machine_traffic
        jq -e '.daily["2026-12-02"]=={rx:150,tx:200}' "$MACHINE_TRAFFIC_FILE" >/dev/null ;;
    corrupt-daily-entry)
        shopt -s nullglob
        netdev 1000 2000 100 200
        printf '{"daily":{"2026-12-02":{"rx":0,"tx":1}}}\n' > "$MACHINE_TRAFFIC_FILE"
        collect_machine_traffic
        printf 'valid-daily-control: PASS\n'
        expected_copies=0
        for broken in '{"daily":{"2026-12-02":{"rx":"bad","tx":1}}}' '{"daily":{"2026-12-02":false}}' '{"daily":{"2026-12-02":{"rx":-1,"tx":1}}}' '{"daily":{"2026-12-02":{"rx":0.5,"tx":1}}}' '{} {}'; do
            printf '%s\n' "$broken" > "$MACHINE_TRAFFIC_FILE"
            cp "$MACHINE_TRAFFIC_FILE" "$T/broken-original"
            collect_machine_traffic
            summary | jq -e '.rx==0 and .tx==0' >/dev/null
            copies=("$MACHINE_TRAFFIC_FILE".corrupt.*)
            expected_copies=$((expected_copies + 1))
            [ "${#copies[@]}" -eq "$expected_copies" ]
            matched=0
            for copy in "${copies[@]}"; do
                if cmp -s "$T/broken-original" "$copy"; then matched=$((matched + 1)); fi
            done
            [ "$matched" -eq 1 ]
            grep -F 'machine_traffic.json 无法解析' "$NOTIFY_LOG_FILE" >/dev/null
        done ;;
    corrupt-raw-state)
        shopt -s nullglob
        raw_base='{"daily":{},"lifetime_raw":{"boot_id":"boot-a","ifaces":{"ens3":{"rx_bytes":1000,"tx_bytes":2000}}}}'
        printf '%s\n' "$raw_base" > "$MACHINE_TRAFFIC_FILE"
        netdev 1000 2000 100 200; collect_machine_traffic
        printf 'valid-raw-control: PASS\n'
        expected_copies=0
        for edit in '.lifetime_raw="bad"' '.lifetime_raw=[]' '.lifetime_raw=null' \
            '.lifetime_raw.ifaces="bad"' '.lifetime_raw.ifaces=[]' '.lifetime_raw.ifaces=null' 'del(.lifetime_raw.ifaces)' \
            '.lifetime_raw.ifaces.ens3="bad"' '.lifetime_raw.ifaces.ens3={}' \
            '.lifetime_raw.ifaces.ens3.rx_bytes="bad"' '.lifetime_raw.ifaces.ens3.rx_bytes=-1' '.lifetime_raw.ifaces.ens3.rx_bytes=0.5' \
            '.lifetime_raw.ifaces.ens3.tx_bytes="bad"' '.lifetime_raw.ifaces.ens3.tx_bytes=-1' '.lifetime_raw.ifaces.ens3.tx_bytes=0.5' \
            '.lifetime_raw.boot_id=7' '.lifetime_raw.boot_id=false' '.lifetime_raw.boot_id=null' 'del(.lifetime_raw.boot_id)'; do
            jq -c "$edit" <<< "$raw_base" > "$MACHINE_TRAFFIC_FILE"
            cp "$MACHINE_TRAFFIC_FILE" "$T/broken-original"
            collect_machine_traffic
            summary | jq -e '.rx==0 and .tx==0' >/dev/null
            copies=("$MACHINE_TRAFFIC_FILE".corrupt.*)
            expected_copies=$((expected_copies + 1))
            [ "${#copies[@]}" -eq "$expected_copies" ]
            matched=0
            for copy in "${copies[@]}"; do
                if cmp -s "$T/broken-original" "$copy"; then matched=$((matched + 1)); fi
            done
            [ "$matched" -eq 1 ]
            grep -F 'machine_traffic.json 无法解析' "$NOTIFY_LOG_FILE" >/dev/null
        done ;;
    empty-daily-no-baseline)
        shopt -s nullglob
        for raw in '{"daily":{}}' '{"daily":{},"lifetime_raw":{"boot_id":"","ifaces":{"ens3":{"rx_bytes":1000,"tx_bytes":2000}}}}'; do
            printf '%s\n' "$raw" > "$MACHINE_TRAFFIC_FILE"
            netdev 1000 2000 100 200; collect_machine_traffic
            summary | jq -e '.rx==0 and .tx==0' >/dev/null
            copies=("$MACHINE_TRAFFIC_FILE".corrupt.*)
            [ "${#copies[@]}" -eq 0 ]
            [ ! -e "$NOTIFY_LOG_FILE" ]
            netdev 1050 2060 110 220; collect_machine_traffic
            summary | jq -e '.rx==60 and .tx==80' >/dev/null
        done ;;
    reset-day-default)
        for bad in 0 32 '"a"' null false 1.5; do
            jq --argjson day "$bad" '.global.machine_reset_day=$day' "$CONFIG_FILE" > "$T/new"; mv "$T/new" "$CONFIG_FILE"
            [ "$(machine_reset_day)" = 1 ]
        done
        jq 'del(.global.machine_reset_day)' "$CONFIG_FILE" > "$T/new"; mv "$T/new" "$CONFIG_FILE"
        [ "$(machine_reset_day)" = 1 ] ;;
    *) printf 'unknown case: %s\n' "$2" >&2; exit 2 ;;
esac
[ ! -e "$T/unexpected" ]
