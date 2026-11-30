#!/bin/bash
# 2.2 新功能：走真实 CLI / 菜单 / 业务函数，仅用临时配置。
# shellcheck disable=SC1090
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
if [ "${1:-}" != --case ]; then
    failures=0
    for name in bill-day-cli bill-day-menu; do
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
source <(sed '$d' "$ROOT/port-traffic-dog.sh")
mkdir -p "$CONFIG_DIR"
default_config_json | jq '.monitors.m1={ports:["8443"],remark:"",billing_mode:"double",quota:{enabled:false,monthly_limit:"unlimited"},bandwidth_limit:{enabled:false,rate:"unlimited"},reset_policy:{type:"none"},expiry_date:"",created_at:""} | .global.next_monitor_id=2' > "$CONFIG_FILE"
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
    *) echo "未知用例：$2" >&2; exit 2 ;;
esac
