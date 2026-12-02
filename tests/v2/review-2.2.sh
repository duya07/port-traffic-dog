#!/bin/bash
# 审查复核：只桩外部命令，所有持久状态位于任务 TMPDIR。
# shellcheck disable=SC1090,SC2317
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
if [ "${1:-}" != --case ]; then
    failures=0
    for name in migrate-rollback-data migrate-rollback-history migrate-rollback-cron update-legacy-rollback backup-quota-missing stats-quota-missing rebuild-quota-missing migrate-cron-read update-cron-read update-serialized; do
        if bash "$0" --case "$name"; then echo "PASS $name"; else echo "FAIL $name"; failures=$((failures + 1)); fi
    done
    echo "review-2.2: failures=$failures"
    [ "$failures" -eq 0 ]; exit
fi
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export T PORT_TRAFFIC_DOG_CONFIG_DIR="$T/config" PORT_TRAFFIC_DOG_LOCK_FILE="$T/dog.lock" PORT_TRAFFIC_DOG_LOCK_WAIT=60
export PORT_TRAFFIC_DOG_INSTALL_PATH="$T/install/port-traffic-dog.sh" PORT_TRAFFIC_DOG_SHORTCUT_PATH="$T/bin/dog"
export TRAFFIC_TOOLS_TC_LOCK_FILE="$T/tc.lock" TRAFFICCOP_TC_STATE_FILE="$T/ntc-state" TRAFFICCOP_CONFIG_FILE="$T/ntc-config" TRAFFICCOP_MONITOR_SCRIPT="$T/ntc-monitor"
export TRAFFIC_TOOLS_TC_RECOVERY_RUNNER="$T/runner" TRAFFIC_TOOLS_TC_RECOVERY_UNIT_FILE="$T/runner.service" NO_COLOR=1
export TRAFFIC_TOOLS_CRONTAB_LOCK_FILE="$T/shared-crontab.lock"
source <(sed '$d' "$ROOT/port-traffic-dog.sh")
mkdir -p "$CONFIG_DIR/notifications" "$T/install" "$T/bin"
printf '%s\n' '{"global":{},"ports":{"8443":{"billing_mode":"double","quota":{"enabled":false,"monthly_limit":"unlimited"}}},"notifications":{"telegram":{"enabled":false,"bot_token":"","chat_id":"-100001","chat_ids":["-100001","-100002"]}}}' > "$CONFIG_FILE"
printf '%s\n' '{"8443":{"input":246,"output":90}}' > "$TRAFFIC_DATA_FILE"
printf '%s\n' '{}' > "$TRAFFIC_STATS_FILE"
printf '%s\n' 'time|8443|unused|2099-01-01|unused' > "$CONFIG_DIR/reset_history.log"
printf '%s\n' 'synthetic old module' > "$CONFIG_DIR/notifications/old.sh"
printf '%s\n' '0 3 * * * /usr/local/bin/backup.sh' > "$T/cron"
printf '%s\n' 'table inet port_traffic_monitor { # legacy_state' '}' > "$T/old-nft"
cp "$T/old-nft" "$T/nft-state"
ip() { return 1; }
tc() { return 0; }
systemctl() { return 0; }
crontab() {
    if [ "$1" = -l ]; then
        [ "${PTD_CRON_READ_FAIL:-0}" = 0 ] || return 1
        cat "$T/cron"
    else
        if [ "${PTD_CRON_WRITE_FAIL:-0}" = 1 ] && [ ! -f "$T/cron-failed" ]; then touch "$T/cron-failed"; return 1; fi
        if [ "$1" = - ]; then cat > "$T/cron"; else cp "$1" "$T/cron"; fi
    fi
}
nft() {
    if [ "$1" = -f ]; then
        local text
        text=$(cat)
        if [ "${PTD_NFT_FAIL:-0}" = 1 ] && [ ! -f "$T/nft-failed" ]; then touch "$T/nft-failed"; return 1; fi
        if grep -q legacy_state <<< "$text"; then cp "$T/old-nft" "$T/nft-state"; else printf '%s\n' "$text" > "$T/nft-state"; fi
    elif [ "$1" = -j ]; then
        if [ "$3" = tables ]; then echo '{"nftables":[{"table":{"family":"inet","name":"port_traffic_monitor"}}]}'
        else echo '{"nftables":[{"counter":{"name":"ptd_m1_in","bytes":7}},{"counter":{"name":"ptd_m1_out","bytes":9}}]}'
        fi
    else cat "$T/nft-state"
    fi
}
make_release() {
    if [ "$1" = migrate ]; then
        sed '$d' "$ROOT/port-traffic-dog.sh" > "$T/release"
        printf '\npost_update || exit 8\nprintf migrated > "$T/post-succeeded"\nexit 9\n' >> "$T/release"
    else printf '#!/bin/bash\nreadonly SCRIPT_VERSION="99.0.0"\nexit %s\n' "$1" > "$T/release"
    fi
    printf '#!/bin/bash\nexit 0\n' > "$INSTALLED_SCRIPT_PATH"
    chmod +x "$INSTALLED_SCRIPT_PATH"
}
curl() {
    local out='' arg sums=false
    for arg in "$@"; do [[ "$arg" == */SHA256SUMS ]] && sums=true; done
    while [ "$#" -gt 0 ]; do if [ "$1" = -o ]; then out="$2"; shift; fi; shift; done
    if [ "$sums" = true ]; then printf '%s  port-traffic-dog.sh\n' "$(sha256sum "$T/release" | cut -d' ' -f1)" > "$out"; else command cp "$T/release" "$out"; fi
}
state_hash() { sha256sum "$CONFIG_FILE" "$TRAFFIC_DATA_FILE" "$TRAFFIC_STATS_FILE" "$CONFIG_DIR/reset_history.log" "$CONFIG_DIR/notifications/old.sh" "$T/cron" "$T/nft-state"; }
case "$2" in
    migrate-rollback-data|migrate-rollback-history|migrate-rollback-cron|migrate-cron-read|update-legacy-rollback|update-cron-read)
        before=$(state_hash)
        case "$2" in
            migrate-rollback-data|migrate-rollback-history)
                if [ "$2" = migrate-rollback-data ]; then fail_target="$TRAFFIC_DATA_FILE"; else fail_target="$RESET_HISTORY_FILE"; fi
                mv() { if [ "${!#}" = "$fail_target" ] && [ ! -f "$T/mv-failed" ]; then touch "$T/mv-failed"; return 1; fi; command mv "$@"; } ;;
            migrate-rollback-cron) export PTD_CRON_WRITE_FAIL=1 ;;
            migrate-cron-read) export PTD_CRON_READ_FAIL=1 PTD_NFT_FAIL=1 ;;
            update-cron-read) export PTD_CRON_READ_FAIL=1 ;;
        esac
        if [[ "$2" == update-* ]]; then
            if [ "$2" = update-legacy-rollback ]; then make_release migrate; else make_release 9; fi
            export -f nft crontab ip tc systemctl
            if update_dog --force > "$T/result" 2>&1; then echo 'failed update accepted' >&2; exit 1; fi
        else
            if migrate_from_legacy > "$T/result" 2>&1; then echo 'failed migration accepted' >&2; exit 1; fi
        fi
        if [ "$2" = update-legacy-rollback ] && [ ! -f "$T/post-succeeded" ]; then cat "$T/result" >&2; exit 1; fi
        [ "$(state_hash)" = "$before" ]
        jq -e '.notifications.telegram.chat_ids==["-100001","-100002"] and .notifications.telegram.chat_id=="-100001"' "$CONFIG_FILE" >/dev/null
        [ ! -e "$RESET_HISTORY_FILE" ] ;;
    backup-quota-missing|stats-quota-missing|rebuild-quota-missing)
        default_config_json > "$CONFIG_FILE"
        config_update '.monitors.m1={ports:["8443"],remark:"",billing_mode:"double",quota:{enabled:true,monthly_limit:"5GB"},bandwidth_limit:{enabled:false,rate:"unlimited"},reset_policy:{type:"none"},expiry_date:"",created_at:""} | .global.next_monitor_id=2'
        echo '{"schema":2,"monitors":{"m1":{"in":123,"out":45,"quota_used":168}}}' > "$TRAFFIC_DATA_FILE"
        echo '{"schema":2,"monitors":{}}' > "$TRAFFIC_STATS_FILE"
        before=$(sha256sum "$TRAFFIC_DATA_FILE" "$TRAFFIC_STATS_FILE")
        case "$2" in
            backup-quota-missing) if traffic_backup_save; then exit 1; fi ;;
            stats-quota-missing) if stats_snapshot; then exit 1; fi ;;
            rebuild-quota-missing)
                nft_rebuild_all
                grep -q 'ptd_m1_quota .* used 168 bytes' "$T/nft-state"
                grep -q 'ptd_m1_in { packets 0 bytes 7 }' "$T/nft-state" ;;
        esac
        [ "$(sha256sum "$TRAFFIC_DATA_FILE" "$TRAFFIC_STATS_FILE")" = "$before" ] ;;
    update-serialized)
        make_release 0
        curl() {
            local out='' arg sums=false
            if ! mkdir "$T/in-curl" 2>/dev/null; then touch "$T/collision"; fi
            sleep 0.15
            for arg in "$@"; do [[ "$arg" == */SHA256SUMS ]] && sums=true; done
            while [ "$#" -gt 0 ]; do if [ "$1" = -o ]; then out="$2"; shift; fi; shift; done
            if [ "$sums" = true ]; then printf '%s  port-traffic-dog.sh\n' "$(sha256sum "$T/release" | cut -d' ' -f1)" > "$out"; else command cp "$T/release" "$out"; fi
            rmdir "$T/in-curl" 2>/dev/null || true
        }
        date() { if [ "${1:-}" = +%Y%m%d-%H%M%S ]; then echo 20261130-120000; else command date "$@"; fi; }
        update_dog --force > "$T/update1" 2>&1 & first=$!
        update_dog --force > "$T/update2" 2>&1 & second=$!
        rc=0; wait "$first" || rc=1; wait "$second" || rc=1
        [ "$rc" = 0 ] && [ ! -f "$T/collision" ]
        count=0; for directory in "$BACKUP_DIR"/update-*; do [ ! -d "$directory" ] || count=$((count + 1)); done
        [ "$count" -eq 2 ] ;;
    *) exit 2 ;;
esac
