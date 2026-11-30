#!/bin/bash
# 2.2 新功能：走真实 CLI / 菜单 / 业务函数，仅用临时配置。
# shellcheck disable=SC1090,SC2317
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
if [ "${1:-}" != --case ]; then
    failures=0
    for name in bill-day-cli bill-day-menu cron-shared-concurrency cron-shared-order cron-shared-failure cron-shared-restore; do
        if bash "$0" --case "$name"; then echo "PASS $name"; else echo "FAIL $name"; failures=$((failures + 1)); fi
    done
    echo "features-2.2: failures=$failures"
    [ "$failures" -eq 0 ]
    exit
fi
T=$(mktemp -d)
trap 'rm -rf -- "${T:?}"' EXIT
export PORT_TRAFFIC_DOG_CONFIG_DIR="$T/config" PORT_TRAFFIC_DOG_LOCK_FILE="$T/dog.lock"
export PORT_TRAFFIC_DOG_LOG_FILE="$T/log/traffic.log" NO_COLOR=1
export TRAFFIC_TOOLS_CRONTAB_LOCK_FILE="$T/shared-crontab.lock"
source <(sed '$d' "$ROOT/port-traffic-dog.sh")
mkdir -p "$CONFIG_DIR"
default_config_json | jq '.monitors.m1={ports:["8443"],remark:"",billing_mode:"double",quota:{enabled:false,monthly_limit:"unlimited"},bandwidth_limit:{enabled:false,rate:"unlimited"},reset_policy:{type:"none"},expiry_date:"",created_at:""} | .global.next_monitor_id=2' > "$CONFIG_FILE"
# 即使故意破坏锁顺序，服务探测的回退也只会进入外部桩。
service() { return 1; }
rc-update() { return 1; }
rc-service() { return 1; }
cron() { return 1; }
crond() { return 1; }
pgrep() { return 1; }
hint='小月没有这一天，会在当月最后一天结算'
check_hint() {
    local expected="$1" count
    count=$(grep -Fc "$hint" "$T/out" || true)
    [ "$count" -eq "$expected" ]
    if [ "$expected" -gt 0 ]; then grep -Fx "$hint" "$T/out" >/dev/null; fi
    ! grep -q $'\033' "$T/out"
}
case "$2" in
    bill-day-cli)
        for day in 1 28 29 30 31; do
            cli_edit m1 --reset "monthly:$day" > "$T/out" 2>&1
            expected=0; [ "$day" -lt 29 ] || expected=1
            check_hint "$expected"
            jq -e --argjson d "$day" '.monitors.m1.reset_policy.day==$d' "$CONFIG_FILE" >/dev/null
        done
        for spec in months:3@2028-01-29:29 yearly:3-31; do
            cli_edit m1 --reset "$spec" > "$T/out" 2>&1
            check_hint 1
        done
        cli_edit m1 --reset once:2028-02-29 > "$T/out" 2>&1
        check_hint 0 ;;
    bill-day-menu)
        for day in 1 28 29 30 31; do
            menu_quota_for m1 <<< $'\ny\n1\n'"$day" > "$T/out" 2>&1
            expected=0; [ "$day" -lt 29 ] || expected=1
            check_hint "$expected"
            jq -e --argjson d "$day" '.monitors.m1.reset_policy.day==$d' "$CONFIG_FILE" >/dev/null
        done ;;
    cron-shared-concurrency)
        printf '%s\n' '0 3 * * * /opt/example-backup.sh' > "$T/cron"
        mkfifo "$T/ready" "$T/event"
        crontab() {
            if [ "$1" = -l ]; then
                if [ "${ROLE:-}" = dog ]; then
                    cp "$T/cron" "$T/read-snapshot"
                    if [ ! -f "$T/ntc-done" ]; then printf 'read\n' > "$T/event"; fi
                    local n=0
                    while [ ! -f "$T/ntc-done" ] && [ "$n" -lt 500 ]; do sleep 0.01; n=$((n + 1)); done
                    [ -f "$T/ntc-done" ] || return 1
                    cat "$T/read-snapshot"
                else cat "$T/cron"; fi
            else cat > "$T/cron"; fi
        }
        flock() {
            local fd="${!#}" owner="$BASHPID" path
            path=$(readlink "/proc/$owner/fd/$fd" 2>/dev/null || true)
            if [ "${ROLE:-}" = dog ] && [ "$path" = "$TRAFFIC_TOOLS_CRONTAB_LOCK_FILE" ]; then
                printf 'lock\n' > "$T/event"
            fi
            command flock "$@"
        }
        systemctl() { return 0; }
        # 对端按 NTC 契约：先自己的锁，再共享锁。FIFO 让旧 Dog 确定性读取过期快照。
        (
            exec 4> "$T/ntc.lock"; command flock 4
            exec 7> "$TRAFFIC_TOOLS_CRONTAB_LOCK_FILE"; command flock 7
            saved=$(crontab -l)
            printf 'ready\n' > "$T/ready"
            read -r _ < "$T/event"
            printf '%s\n%s\n' "$saved" '* * * * * /etc/trafficcop-lite/trafficcop-lite-monitor.sh --check' | crontab -
            touch "$T/ntc-done"
        ) & ntc_pid=$!
        read -r _ < "$T/ready"
        ( ROLE=dog; cron_sync ) > "$T/out" 2>&1 & dog_pid=$!
        rc=0; wait "$dog_pid" || rc=1; wait "$ntc_pid" || rc=1
        [ "$rc" -eq 0 ]
        grep -F '/opt/example-backup.sh' "$T/cron" >/dev/null
        grep -F '/etc/trafficcop-lite/trafficcop-lite-monitor.sh --check' "$T/cron" >/dev/null
        [ "$(grep -Fc '# port-traffic-dog tick' "$T/cron")" -eq 1 ] ;;
    cron-shared-order)
        printf '%s\n' '0 3 * * * /opt/example-backup.sh' > "$T/cron"
        crontab() { if [ "$1" = -l ]; then cat "$T/cron"; else cat > "$T/cron"; fi; }
        flock() {
            local fd="${!#}" owner="$BASHPID" path
            path=$(readlink "/proc/$owner/fd/$fd" 2>/dev/null || true)
            if [ "$path" = "$TRAFFIC_TOOLS_CRONTAB_LOCK_FILE" ]; then
                if command flock -n "$DOG_LOCK_FILE" true; then return 1; fi
                [ "$1" = -w ] && [ "$2" = 30 ] || return 1
                touch "$T/order-checked"
            fi
            command flock "$@"
        }
        systemctl() {
            command flock -n "$TRAFFIC_TOOLS_CRONTAB_LOCK_FILE" true || return 1
            command flock -n "$DOG_LOCK_FILE" true || return 1
            touch "$T/service-unlocked"
        }
        cron_sync
        [ -f "$T/order-checked" ]
        [ -f "$T/service-unlocked" ]
        cron_remove_all
        ! grep -F '# port-traffic-dog' "$T/cron" >/dev/null
        grep -F '/opt/example-backup.sh' "$T/cron" >/dev/null ;;
    cron-shared-failure)
        printf '%s\n' '0 3 * * * /opt/example-backup.sh' > "$T/cron"
        before=$(sha256sum "$T/cron")
        crontab() { if [ "$1" = -l ]; then cat "$T/cron"; else touch "$T/wrote"; cat > "$T/cron"; fi; }
        systemctl() { return 0; }
        flock() {
            local fd="${!#}" owner="$BASHPID" path
            path=$(readlink "/proc/$owner/fd/$fd" 2>/dev/null || true)
            [ "$path" != "$TRAFFIC_TOOLS_CRONTAB_LOCK_FILE" ] || return 1
            command flock "$@"
        }
        if cron_sync > "$T/out" 2>&1; then exit 1; fi
        if cron_remove_all >> "$T/out" 2>&1; then exit 1; fi
        [ ! -f "$T/wrote" ] && [ "$(sha256sum "$T/cron")" = "$before" ] ;;
    cron-shared-restore)
        mkdir -p "$T/state"
        cp "$CONFIG_FILE" "$T/state/config.json"; touch "$T/state/state-complete"
        printf '%s\n' '0 3 * * * /opt/example-backup.sh' '* * * * * /usr/local/bin/port-traffic-dog.sh --snapshot-traffic' > "$T/state/crontab.txt"
        printf '%s\n' '0 3 * * * /opt/example-backup.sh' '* * * * * /etc/trafficcop-lite/trafficcop-lite-monitor.sh --check' '* * * * * /usr/local/bin/port-traffic-dog.sh --tick # port-traffic-dog tick' > "$T/cron"
        crontab() { if [ "$1" = -l ]; then cat "$T/cron"; elif [ "$1" = - ]; then cat > "$T/cron"; else cp "$1" "$T/cron"; fi; }
        nft() { return 1; }
        dog_lock
        rc=0; restore_dog_state "$T/state" || rc=1
        dog_unlock
        [ "$rc" -eq 0 ]
        grep -F '/etc/trafficcop-lite/trafficcop-lite-monitor.sh --check' "$T/cron" >/dev/null
        grep -F -- '--snapshot-traffic' "$T/cron" >/dev/null
        ! grep -F '# port-traffic-dog tick' "$T/cron" >/dev/null ;;
    *) echo "未知用例：$2" >&2; exit 2 ;;
esac
