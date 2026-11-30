#!/bin/bash
# 2.2 审查回归：真实业务函数；仅替换 curl/nft/cp/sleep 等外部命令。
# shellcheck disable=SC1090,SC2317
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
if [ "${1:-}" != --case ]; then
    failures=0
    for name in legacy-quota-disabled legacy-backup-fallback backup-query-failure backup-partial download-atomic update-backup-failure months-invalid notify-bounded notify-alert-failure migrate-backup-failure telegram-atomic wecom-atomic telegram-cancel wecom-cancel config-guards telegram-save wecom-save; do
        if bash "$0" --case "$name"; then echo "PASS $name"; else echo "FAIL $name"; failures=$((failures + 1)); fi
    done
    echo "audit-2.2: failures=$failures"
    [ "$failures" -eq 0 ]
    exit
fi
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export PORT_TRAFFIC_DOG_CONFIG_DIR="$T/config" PORT_TRAFFIC_DOG_LOCK_FILE="$T/dog.lock"
export PORT_TRAFFIC_DOG_INSTALL_PATH="$T/install/port-traffic-dog.sh" PORT_TRAFFIC_DOG_SHORTCUT_PATH="$T/bin/dog"
export PORT_TRAFFIC_DOG_IP_GUARD_PATH="$T/port-ip-guard.sh" PORT_TRAFFIC_DOG_LOG_FILE="$T/log/traffic.log"
export TRAFFIC_TOOLS_CRONTAB_LOCK_FILE="$T/shared-crontab.lock"
export NO_COLOR=1
source <(sed '$d' "$ROOT/port-traffic-dog.sh")
mkdir -p "$CONFIG_DIR" "$T/install" "$T/bin"
default_config_json > "$CONFIG_FILE"
crontab() { return 1; }
systemctl() { return 1; }
legacy='{"global":{},"ports":{"8443":{"billing_mode":"double","quota":{"enabled":false,"monthly_limit":"5GB"}}}}'
add_monitor_fixture() {
    jq '.monitors.m1={ports:["8443"],remark:"",billing_mode:"double",quota:{enabled:false,monthly_limit:"unlimited"},bandwidth_limit:{enabled:false,rate:"unlimited"},reset_policy:{type:"none"},expiry_date:"",created_at:""} | .global.next_monitor_id=2' "$CONFIG_FILE" > "$T/cfg"
    mv "$T/cfg" "$CONFIG_FILE"
}
case "$2" in
    legacy-quota-disabled)
        legacy_build_config "$legacy" | jq -e '.config.monitors.m1.quota.enabled == false and .config.monitors.m1.reset_policy.type == "none"' >/dev/null ;;
    legacy-backup-fallback)
        nft() { echo '{"nftables":[]}'; }
        legacy_read_values "$legacy" '{"8443":{"input":246,"output":90}}' | jq -e '.["8443"] == {in:123,out:45,quota_used:168,source:"backup"}' >/dev/null ;;
    backup-query-failure|backup-partial)
        add_monitor_fixture
        echo '{"schema":2,"monitors":{"m1":{"in":123,"out":45,"quota_used":168}}}' > "$TRAFFIC_DATA_FILE"
        before=$(sha256sum "$TRAFFIC_DATA_FILE")
        mode="$2"
        nft() {
            if [ "$1" != -j ]; then return 0; fi
            [ "$mode" = backup-partial ] || return 1
            echo '{"nftables":[{"counter":{"name":"ptd_m1_in","bytes":7}}]}'
        }
        if traffic_backup_save; then echo 'unexpected successful backup' >&2; exit 1; fi
        [ "$(sha256sum "$TRAFFIC_DATA_FILE")" = "$before" ] ;;
    download-atomic)
        echo original > "$T/asset"
        curl() {
            local out=""
            while [ "$#" -gt 0 ]; do if [ "$1" = -o ]; then out="$2"; shift; fi; shift; done
            echo truncated > "$out"; return 22
        }
        if download_url https://example.invalid/asset "$T/asset"; then exit 1; fi
        [ "$(< "$T/asset")" = original ]
        curl() {
            local out=""
            while [ "$#" -gt 0 ]; do if [ "$1" = -o ]; then out="$2"; shift; fi; shift; done
            : > "$out"
        }
        if download_url https://example.invalid/asset "$T/asset"; then exit 1; fi
        [ "$(< "$T/asset")" = original ]
        curl() {
            local out=""
            while [ "$#" -gt 0 ]; do if [ "$1" = -o ]; then out="$2"; shift; fi; shift; done
            echo complete > "$out"
        }
        download_url https://example.invalid/asset "$T/asset"
        [ "$(< "$T/asset")" = complete ] ;;
    update-backup-failure)
        printf '#!/bin/bash\nreadonly SCRIPT_VERSION="99.0.0"\nexit 0\n' > "$T/release"
        printf '#!/bin/bash\nexit 0\n' > "$INSTALLED_SCRIPT_PATH"
        chmod +x "$INSTALLED_SCRIPT_PATH"
        before=$(sha256sum "$INSTALLED_SCRIPT_PATH")
        curl() {
            local out="" arg sums=false
            for arg in "$@"; do [[ "$arg" == */SHA256SUMS ]] && sums=true; done
            while [ "$#" -gt 0 ]; do if [ "$1" = -o ]; then out="$2"; shift; fi; shift; done
            if [ "$sums" = true ]; then printf '%s  port-traffic-dog.sh\n' "$(sha256sum "$T/release" | cut -d' ' -f1)" > "$out"; else command cp "$T/release" "$out"; fi
        }
        cp() { return 1; }
        if update_dog --force > "$T/update.out" 2>&1; then echo 'update ignored missing rollback backup' >&2; exit 1; fi
        [ "$(sha256sum "$INSTALLED_SCRIPT_PATH")" = "$before" ] ;;
    months-invalid)
        if parse_reset_spec 'months:1@x' > "$T/policy" 2> "$T/error"; then exit 1; fi
        [ ! -s "$T/policy" ]
        if grep -Eq '10#|arithmetic|算术' "$T/error"; then exit 1; fi ;;
    notify-bounded)
        config_update '.notifications.telegram += {bot_token:"synthetic-token",chat_id:"-1001"}'
        echo 0 > "$T/calls"
        sleep() { :; }
        curl() {
            cat >/dev/null
            local n
            n=$(< "$T/calls"); n=$((n + 1)); echo "$n" > "$T/calls"
            if [ "$n" -gt 6 ]; then echo '{"ok":true}'; else printf '{"ok":false,"parameters":{"migrate_to_chat_id":%s}}\n' "$((-1001 - n))"; fi
        }
        if telegram_send audit; then echo 'migration redirects bypassed retry bound' >&2; exit 1; fi
        [ "$(< "$T/calls")" -le "$((NOTIFY_RETRIES + 1))" ] ;;
    notify-alert-failure)
        add_monitor_fixture
        config_update '.notifications.telegram += {bot_token:"synthetic-token",chat_id:"-1001"}'
        nft() { return 1; }
        curl() { cat >/dev/null; return 22; }
        sleep() { :; }
        rc=0; send_status_report telegram || rc=$?
        [ "$rc" -eq 1 ]
        if grep -q '已发送告警' "$NOTIFY_LOG_FILE"; then exit 1; fi ;;
    migrate-backup-failure)
        printf '%s\n' "$legacy" > "$CONFIG_FILE"
        before=$(sha256sum "$CONFIG_FILE")
        cp() { return 1; }
        ip() { return 1; }
        tc() { return 0; }
        nft() { if [ "$1" = -j ]; then echo '{"nftables":[]}'; else cat >/dev/null; fi; }
        if migrate_from_legacy > "$T/migrate.out" 2>&1; then echo 'migration ignored incomplete backup' >&2; exit 1; fi
        [ "$(sha256sum "$CONFIG_FILE")" = "$before" ] ;;
    telegram-atomic|wecom-atomic)
        channel="${2%-atomic}"
        source "$ROOT/$channel.sh"
        helper="${channel}_update_config_file"
        before=$(sha256sum "$CONFIG_FILE")
        for filter in empty false 'invalid['; do
            if "$helper" "$filter" >/dev/null 2>&1; then echo 'invalid output accepted' >&2; exit 1; fi
            [ "$(sha256sum "$CONFIG_FILE")" = "$before" ]
        done
        echo '{"counter":0}' > "$CONFIG_FILE"
        for _ in {1..12}; do "$helper" '.counter += 1' & done
        wait
        [ "$(jq -r .counter "$CONFIG_FILE")" = 12 ] ;;
    telegram-cancel|wecom-cancel)
        channel="${2%-cancel}"
        source "$ROOT/$channel.sh"
        BLUE=''
        before=$(sha256sum "$CONFIG_FILE")
        sleep() { :; }
        curl() { return 22; }
        nft() { return 1; }
        if [ "$channel" = telegram ]; then
            printf '12345:SYNTHETIC_TOKEN\n-1001\n合成服务器\n9\n' > "$T/input"
            if telegram_configure_bot < "$T/input" > "$T/configure.out" 2>&1; then :; fi
        else
            printf 'https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=SYNTHETIC_KEY\n合成服务器\n9\n' > "$T/input"
            if wecom_configure_webhook < "$T/input" > "$T/configure.out" 2>&1; then :; fi
        fi
        [ "$(sha256sum "$CONFIG_FILE")" = "$before" ] ;;
    config-guards)
        add_monitor_fixture
        before=$(sha256sum "$CONFIG_FILE")
        for filter in empty false null 'invalid['; do
            if config_update "$filter" >/dev/null 2>&1; then exit 1; fi
            [ "$(sha256sum "$CONFIG_FILE")" = "$before" ]
        done
        for _ in {1..12}; do config_update '.global.data_retention_days += 1' & done
        wait
        [ "$(jq -r .global.data_retention_days "$CONFIG_FILE")" = 412 ]
        remark='引号"与反斜线\及中文'
        monitor_set_remark m1 "$remark"
        [ "$(jq -r .monitors.m1.remark "$CONFIG_FILE")" = "$remark" ] ;;
    telegram-save|wecom-save)
        channel="${2%-save}"
        source "$ROOT/$channel.sh"
        BLUE=''
        sleep() { :; }
        curl() { return 22; }
        nft() { return 1; }
        echo 0 > "$T/writes"
        mv() {
            local n
            if [ "${!#}" = "$CONFIG_FILE" ]; then n=$(< "$T/writes"); echo "$((n + 1))" > "$T/writes"; fi
            command mv "$@"
        }
        if [ "$channel" = telegram ]; then
            printf '12345:SYNTHETIC_TOKEN\n-1001\n合成"名称\n4\n' > "$T/input"
            if telegram_configure_bot < "$T/input" > "$T/configure.out" 2>&1; then :; fi
        else
            printf 'https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=SYNTHETIC_KEY\n合成"名称\n4\n' > "$T/input"
            if wecom_configure_webhook < "$T/input" > "$T/configure.out" 2>&1; then :; fi
        fi
        jq -e --arg c "$channel" '.notifications[$c] | .enabled and .server_name == "合成\"名称" and .status_notifications.enabled and .status_notifications.interval == "1h"' "$CONFIG_FILE" >/dev/null
        [ "$(< "$T/writes")" = 1 ] ;;
    *) exit 2 ;;
esac
