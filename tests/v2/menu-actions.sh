#!/bin/bash
# 运行真实主菜单，只替换外部系统命令。递归用例保持各自的 errexit。
# shellcheck disable=SC1090,SC2317
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
if [ "${1:-}" != --case ]; then
    failures=0
    for name in add-cron-failure remove-cron-failure replace-ports-confirm billing-numbered billing-legacy; do
        if bash "$0" --case "$name"; then printf 'PASS %s\n' "$name"
        else printf 'FAIL %s\n' "$name"; failures=$((failures + 1)); fi
    done
    printf 'menu-actions: failures=%s\n' "$failures"
    [ "$failures" -eq 0 ]
    exit
fi

parent=$(realpath "${TMPDIR:-/tmp}")
T=$(mktemp -d "$parent/dog-menu-actions.XXXXXX")
cleanup() {
    local target
    target=$(realpath -- "$T") || return 1
    [[ "$target" = "$T" && "$target" = "$parent"/dog-menu-actions.* ]] || return 1
    rm -rf -- "$target"
}
trap cleanup EXIT
export NO_COLOR=1 COLUMNS=100 PORT_TRAFFIC_DOG_CONFIG_DIR="$T/config"
export PORT_TRAFFIC_DOG_LOCK_FILE="$T/dog.lock" PORT_TRAFFIC_DOG_INSTALL_PATH="$T/installed.sh"
export TRAFFIC_TOOLS_CRONTAB_LOCK_FILE="$T/shared-crontab.lock" TRAFFIC_TOOLS_TC_LOCK_FILE="$T/shared-tc.lock"
export TRAFFICCOP_TC_STATE_FILE="$T/ntc-state" TRAFFICCOP_CONFIG_FILE="$T/ntc-config"
export TRAFFICCOP_MONITOR_SCRIPT="$T/ntc-monitor.sh"
source <(sed '$d' "$ROOT/port-traffic-dog.sh")
mkdir -p "$CONFIG_DIR"
default_config_json | jq '.monitors.m1={ports:["8443"],remark:"示例",billing_mode:"double",quota:{enabled:false,monthly_limit:"unlimited"},bandwidth_limit:{enabled:false,rate:"unlimited"},reset_policy:{type:"none"},expiry_date:"",created_at:""} | .global.next_monitor_id=2' > "$CONFIG_FILE"
printf '%s\n' '0 3 * * * /opt/example-backup.sh' > "$T/cron"
printf '%s\n' '{"nftables":[{"counter":{"name":"ptd_m1_in","bytes":10}},{"counter":{"name":"ptd_m1_out","bytes":20}}]}' > "$T/nft.json"

nft() {
    case "$*" in
        '-j list table inet port_traffic_monitor') cat "$T/nft.json" ;;
        'list table inet port_traffic_monitor') return 0 ;;
        '-f -') cat >> "$T/nft-writes" ;;
        *) printf '%s\n' 'unexpected nft call' >> "$T/unexpected"; return 99 ;;
    esac
}
crontab() {
    case "$*" in
        -l) cat "$T/cron" ;;
        -) cat > "$T/cron-attempt"; return 5 ;;
        *) printf '%s\n' 'unexpected crontab call' >> "$T/unexpected"; return 99 ;;
    esac
}
ip() { return 1; }
ss() { return 0; }
tc() { printf '%s\n' 'unexpected tc call' >> "$T/unexpected"; return 99; }
systemctl() { printf '%s\n' 'unexpected systemctl call' >> "$T/unexpected"; return 0; }
curl() { printf '%s\n' 'unexpected curl call' >> "$T/unexpected"; return 99; }

run_menu() {
    (show_main_menu) <<< "$1" > "$T/output" 2>&1
    [ "$(grep -Fc "${SCRIPT_NAME} v${SCRIPT_VERSION}" "$T/output")" -ge 2 ]
    [ ! -s "$T/unexpected" ]
}

case "$2" in
    add-cron-failure)
        cp "$T/cron" "$T/cron-before"
        run_menu $'1\n9443\n合成\nn\n0'
        jq -e '.monitors.m1.ports == ["8443"] and .monitors.m2.ports == ["9443"]' "$CONFIG_FILE" >/dev/null
        grep -Fq 'ptd_m2_in' "$T/nft-writes"
        grep -Fq '# port-traffic-dog tick' "$T/cron-attempt"
        cmp -s "$T/cron" "$T/cron-before"
        printf '添加配置与规则已保存，定时任务写入失败，主菜单仍可退出。\n'
        grep -F '已添加，但定时任务没有更新。请运行 dog --repair 修复。' "$T/output"
        grep -Fq '错误：定时任务未能更新：共享锁不可用或 crontab 读写失败' "$NOTIFY_LOG_FILE" ;;
    remove-cron-failure)
        desired_dog_cron_lines >> "$T/cron"
        cp "$T/cron" "$T/cron-before"
        run_menu $'3\nm1\ny\n0'
        jq -e '.monitors == {}' "$CONFIG_FILE" >/dev/null
        grep -Fq 'delete counter inet port_traffic_monitor ptd_m1_in' "$T/nft-writes"
        printf '%s\n' '0 3 * * * /opt/example-backup.sh' | cmp -s - "$T/cron-attempt"
        cmp -s "$T/cron" "$T/cron-before"
        printf '删除配置与规则已保存，定时任务写入失败，主菜单仍可退出。\n'
        grep -F '已删除，但定时任务没有更新。请运行 dog --repair 修复。' "$T/output"
        grep -Fq '错误：定时任务未能更新：共享锁不可用或 crontab 读写失败' "$NOTIFY_LOG_FILE" ;;
    replace-ports-confirm)
        cp "$CONFIG_FILE" "$T/config-before"
        run_menu $'2\nm1\n3\n9443\nn\n0\n0'
        if ! cmp -s "$CONFIG_FILE" "$T/config-before" || [ -s "$T/nft-writes" ]; then
            printf '拒绝替换后，端口配置或规则仍被修改。\n' >&2
            exit 1
        fi
        run_menu $'2\nm1\n3\n9443\ny\n0\n0'
        jq -e '.monitors.m1.ports == ["9443"]' "$CONFIG_FILE" >/dev/null
        grep -Fq '9443' "$T/nft-writes" ;;
    billing-numbered|billing-legacy)
        cp "$CONFIG_FILE" "$T/config-before"
        run_menu $'7\nm1\n1\n\n0'
        cmp -s "$CONFIG_FILE" "$T/config-before"
        if [ "$2" = billing-numbered ]; then second=2; first=1; else second=single; first=double; fi
        run_menu "$(printf '7\nm1\n1\n%s\n0' "$second")"
        if ! jq -e '.monitors.m1.billing_mode == "single"' "$CONFIG_FILE" >/dev/null; then
            printf '选择 %s 后，没有保存单向计费。\n' "$second" >&2
            exit 1
        fi
        run_menu "$(printf '7\nm1\n1\n%s\n0' "$first")"
        jq -e '.monitors.m1.billing_mode == "double"' "$CONFIG_FILE" >/dev/null ;;
    *) printf '未知用例：%s\n' "$2" >&2; exit 2 ;;
esac
