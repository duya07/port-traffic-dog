#!/bin/bash
# 只替换外部命令，定时任务、写配置、重置及通知均走产品入口。
# shellcheck disable=SC1090,SC2317
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
if [ "${1:-}" != --case ]; then
    failures=0
    for name in thresholds partial-failure skip reset cycle-change period-stable quota-edit quota-equivalent billing-edit reset-policy-edit reuse topology upgrade upgrade-first-tick menu concurrency validation empty-credentials add-receiver-unconfigured; do
        if bash "$0" --case "$name"; then echo "PASS $name"; else echo "FAIL $name"; failures=$((failures + 1)); fi
    done
    echo "quota-alerts: failures=$failures"
    [ "$failures" -eq 0 ]
    exit
fi
T=$(mktemp -d)
trap 'rm -rf -- "${T:?}"' EXIT
export T ROOT NO_COLOR=1
export PORT_TRAFFIC_DOG_CONFIG_DIR="$T/config" PORT_TRAFFIC_DOG_LOCK_FILE="$T/dog.lock"
export PORT_TRAFFIC_DOG_INSTALL_PATH="$T/dog.sh" PORT_TRAFFIC_DOG_SHORTCUT_PATH="$T/dog"
export TRAFFIC_TOOLS_CRONTAB_LOCK_FILE="$T/shared-cron.lock" TRAFFIC_TOOLS_TC_LOCK_FILE="$T/shared-tc.lock"
export TRAFFICCOP_TC_STATE_FILE="$T/ntc.state" TRAFFICCOP_CONFIG_FILE="$T/ntc.conf"
export TRAFFIC_TOOLS_TC_RECOVERY_RUNNER="$T/runner.sh" TRAFFIC_TOOLS_TC_RECOVERY_UNIT_FILE="$T/runner.service"
source <(sed '$d' "$ROOT/port-traffic-dog.sh")
mkdir -p "$CONFIG_DIR"
touch "$PORT_TRAFFIC_DOG_INSTALL_PATH" "$T/cron" "$T/sent" "$T/attempts"
export PTD_DATE=2028-01-25

# 外部 nft 按当前期望拓扑返回确定读数，执行事务时记录规则，重置计数。
nft() {
    case "$*" in
        '-j list table inet port_traffic_monitor')
            local want bytes
            want=$(nft_desired_json) || return 1
            bytes=$(cat "$T/bytes") || return 1
            jq -c --argjson b "$bytes" '
               {nftables: ([.counters[] | {counter:{name:.,bytes:(if endswith("_in") then $b else 0 end)}}] +
                            [.quotas | to_entries[] | {quota:{name:.key,bytes:.value,used:$b}}] +
                            [.chains | keys[] | {chain:{name:.}}] +
                            [.chains | to_entries[] | .key as $c | .value[] | split("#") as $p |
                             {rule:{chain:$c,comment:($p[1] // ""),expr:($p[0] | split("+") | map({(.):null}))}}] +
                            [.maps | to_entries[] | {map:{name:.key,elem:[.value | to_entries[] |
                             [(if (.key | contains("-")) then {range:(.key|split("-")|map(tonumber))}
                               else (.key|tonumber) end),{jump:{target:.value}}]]}}])}' <<< "$want" ;;
        'list table inet port_traffic_monitor') return 0 ;;
        '-f -')
            cat > "$T/nft-transaction"
            if grep -Eq '^add counter .* ptd_m1_in \{ packets 0 bytes 0 ' "$T/nft-transaction"; then echo 0 > "$T/bytes"; fi ;;
        *) return 1 ;;
    esac
}
crontab() {
    case "$*" in -l) cat "$T/cron" ;; -) cat > "$T/cron" ;; *) return 1 ;; esac
}
# 不接触真实 TC 或任何服务。测试没有限速配置，不需要 TC 输出。
ip() { return 1; }
tc() { return 1; }
systemctl() { [ "${1:-}" = is-active ]; }
service() { return 1; }
rc-service() { return 1; }
rc-update() { return 1; }
cron() { return 1; }
crond() { return 1; }
pgrep() { return 1; }
modprobe() { return 1; }
hostname() { echo node.example.invalid; }
sleep() { :; }
date() {
    case "$*" in
        '+%Y-%m-%d') echo "$PTD_DATE" ;;
        '+%Y-%m-%dT%H:%M:%S+08:00') echo "${PTD_DATE}T08:00:00+08:00" ;;
        *) command date "$@" ;;
    esac
}
curl() {
    local route channel text='' threshold arg
    read -r route || return 1
    case "$route" in
        *example.invalid/telegram*) channel=telegram ;;
        *example.invalid/wecom*) channel=wecom ;;
        *) return 1 ;;
    esac
    while [ "$#" -gt 0 ]; do
        arg="$1"; shift
        case "$arg" in
            --data-urlencode) case "$1" in text=*) text="${1#text=}" ;; esac; shift ;;
            --data-binary) text=$(jq -er '.text.content' "${1#@}") || return 1; shift ;;
        esac
    done
    threshold=$(sed -nE 's/^配额提前告警：已达 ([0-9]+)%$/\1/p' <<< "$text")
    [[ "$threshold" =~ ^(80|90)$ ]] || return 1
    # 先落档，且网络调用不占用 Dog 状态锁。
    if ! jq -e --arg c "$channel" --arg t "$threshold" '.notifications.quota_alerts.state.m1.sent[$c][$t] != null' \
        "$PORT_TRAFFIC_DOG_CONFIG_DIR/config.json" >/dev/null || ! command flock -n "$PORT_TRAFFIC_DOG_LOCK_FILE" true; then
        touch "$T/unsafe-delivery"; return 1
    fi
    printf '%s %s\n' "$channel" "$threshold" >> "$T/attempts"
    if [ -f "$T/hold" ] && [ ! -f "$T/delivery-started" ]; then
        touch "$T/delivery-started"
        local n=0
        while [ ! -f "$T/release" ] && [ "$n" -lt 6000 ]; do command sleep .02; n=$((n + 1)); done
        [ -f "$T/release" ] || return 1
    fi
    [ ! -f "$T/fail-$channel" ] || return 1
    printf '%s %s\n' "$channel" "$threshold" >> "$T/sent"
    if [ "$channel" = telegram ]; then echo '{"ok":true}'; else printf '{"errcode":0}\n200'; fi
}
export -f nft crontab ip tc systemctl service rc-service rc-update cron crond pgrep modprobe hostname sleep date curl

percent() { echo "$((512 * $1))" > "$T/bytes"; }
sent_count() { [ "$(grep -Fxc "$1" "$T/sent" || true)" -eq "$2" ]; }
check_count() { [ "$(wc -l < "$T/sent")" -eq "$1" ]; }
tick() { cron_tick || return; [ ! -f "$T/unsafe-delivery" ]; }
monitor='{"ports":["8443"],"billing_mode":"double","quota":{"enabled":true,"monthly_limit":"100KB"},"reset_policy":{"type":"none"},"created_at":"2028-01-25T08:00:00+08:00"}'
default_config_json | jq --argjson m "$monitor" '
    .monitors.m1=$m | .global.next_monitor_id=2 |
    .notifications.telegram += {enabled:true,bot_token:"123456:synthetic",chat_id:"-100001",api_route:"custom",custom_api_base:"https://example.invalid/telegram"} |
    .notifications.wecom.webhook_url="https://example.invalid/wecom"' > "$CONFIG_FILE"
percent 80

case "$2" in
    thresholds)
        percent 79; tick; check_count 0
        percent 80; tick; sent_count 'telegram 80' 1
        # 新进程仅从落盘配置恢复档位；本轮使用相同的合成计数。
        bash -c 'source <(sed '\''$d'\'' "$ROOT/port-traffic-dog.sh"); cron_tick'
        check_count 1
        percent 85; tick; check_count 1
        percent 90; tick; sent_count 'telegram 90' 1
        percent 100; tick; check_count 2 ;;
    partial-failure)
        config_update '.notifications.wecom.enabled=true'
        touch "$T/fail-wecom"
        if cron_tick; then exit 1; fi
        [ ! -f "$T/unsafe-delivery" ]
        sent_count 'telegram 80' 1
        sent_count 'wecom 80' 0
        jq -e '.notifications.quota_alerts.state.m1.sent.wecom["80"] == null' "$CONFIG_FILE" >/dev/null
        rm -f "$T/fail-wecom"
        tick; sent_count 'telegram 80' 1; sent_count 'wecom 80' 1 ;;
    skip)
        config_update '.monitors.m1.notify=false | del(.notifications.quota_alerts)'
        before=$(sha256sum "$CONFIG_FILE"); tick; check_count 0
        [ "$before" = "$(sha256sum "$CONFIG_FILE")" ]; [ ! -s "$T/attempts" ]
        config_update '.monitors.m1.notify=true | .notifications.telegram.enabled=false'
        before=$(sha256sum "$CONFIG_FILE"); tick; check_count 0
        [ "$before" = "$(sha256sum "$CONFIG_FILE")" ]; [ ! -s "$T/attempts" ]
        config_update '.notifications.telegram.enabled=true | .notifications.quota_alerts.enabled=false'
        before=$(sha256sum "$CONFIG_FILE"); tick; check_count 0
        [ "$before" = "$(sha256sum "$CONFIG_FILE")" ]; [ ! -s "$T/attempts" ]
        config_update 'del(.notifications.quota_alerts)'
        percent 79; post_update
        percent 80; tick; sent_count 'telegram 80' 1 ;;
    reset)
        tick; sent_count 'telegram 80' 1
        reset_monitor m1
        grep -F 'add counter inet port_traffic_monitor ptd_m1_in { packets 0 bytes 0 }' "$T/nft-transaction" >/dev/null
        jq -e '.notifications.quota_alerts.state.m1 == null' "$CONFIG_FILE" >/dev/null
        percent 80; tick; sent_count 'telegram 80' 2
        config_update '.monitors.m1.reset_policy={type:"monthly",day:25,next_reset_date:"2028-01-25"}'
        tick
        jq -e '.monitors.m1.reset_policy.last_reset_date=="2028-01-25" and .notifications.quota_alerts.state.m1==null' "$CONFIG_FILE" >/dev/null
        percent 80; tick; sent_count 'telegram 80' 3 ;;
    cycle-change)
        config_update '.monitors.m1.reset_policy={type:"monthly",day:1,last_reset_date:"2028-01-01",next_reset_date:"2028-02-01"}'
        tick; sent_count 'telegram 80' 1
        export PTD_DATE=2028-02-02
        config_update '.monitors.m1.reset_policy |= (.last_reset_date="2028-02-01" | .next_reset_date="2028-03-01")'
        tick; sent_count 'telegram 80' 2 ;;
    period-stable)
        config_update 'del(.monitors.m1.created_at)'
        tick; sent_count 'telegram 80' 1
        export PTD_DATE=2028-01-26
        tick; sent_count 'telegram 80' 1 ;;
    quota-edit)
        tick; sent_count 'telegram 80' 1
        monitor_set_quota m1 100kb
        tick; check_count 1
        monitor_set_quota m1 90KB
        jq -e '.notifications.quota_alerts.state | type == "object" and (has("m1") | not)' "$CONFIG_FILE" >/dev/null
        tick; sent_count 'telegram 80' 2; check_count 2
        monitor_set_quota m1 0
        jq -e '.notifications.quota_alerts.state | has("m1") | not' "$CONFIG_FILE" >/dev/null
        tick; check_count 2 ;;
    quota-equivalent)
        config_update '.notifications.wecom.enabled=true'
        while read -r old_limit new_limit; do
            config_update 'del(.notifications.quota_alerts.state.m1)'
            : > "$T/sent"
            : > "$T/attempts"
            monitor_set_quota m1 "$old_limit"
            bytes=$(parse_size_to_bytes "$old_limit")
            echo "$((bytes * 96 / 100 / 2))" > "$T/bytes"
            tick
            check_count 4
            sent=$(jq -cS '.notifications.quota_alerts.state.m1' "$CONFIG_FILE")
            [ "$(parse_size_to_bytes "$new_limit")" = "$bytes" ]
            monitor_set_quota m1 "$new_limit"
            [ "$(mget m1 .quota.monthly_limit)" = "${new_limit^^}" ]
            if [ "$(jq -cS '.notifications.quota_alerts.state.m1' "$CONFIG_FILE")" != "$sent" ]; then
                echo "同字节配额 $old_limit → $new_limit 清空了已发送档位" >&2
                exit 1
            fi
            tick
            check_count 4
        done <<'PAIRS'
1GB 1024MB
1024MB 1GB
1.5TB 1536GB
1536GB 1.5T
1MB 1024KB
0.1GB 102.4MB
PAIRS
        ;;
    billing-edit)
        tick; sent_count 'telegram 80' 1
        monitor_set_billing m1 double
        tick; check_count 1
        monitor_set_billing m1 single
        jq -e '.notifications.quota_alerts.state | type == "object" and (has("m1") | not)' "$CONFIG_FILE" >/dev/null
        percent 160; tick; sent_count 'telegram 80' 2; check_count 2 ;;
    reset-policy-edit)
        config_update '.monitors.m1.reset_policy={type:"monthly",day:1,last_reset_date:"2028-01-01",next_reset_date:"2028-02-01"}'
        tick; sent_count 'telegram 80' 1
        sent=$(jq -c '.notifications.quota_alerts.state.m1.sent' "$CONFIG_FILE")
        monitor_set_reset_policy m1 '{"type":"monthly","day":2}'
        jq -e --argjson sent "$sent" '
            .monitors.m1.reset_policy as $p | .notifications.quota_alerts.state.m1 as $r |
            (($p | has("last_reset_date")) | not) and $p.next_reset_date=="2028-02-02" and
            $r.period.last_reset_date==null and $r.sent==$sent' "$CONFIG_FILE" >/dev/null
        percent 90; tick; sent_count 'telegram 80' 1; sent_count 'telegram 90' 1
        # 已实际换期的旧记录不能随设置迁入当前周期。
        config_update '.monitors.m1.reset_policy.last_reset_date="2028-01-15"'
        monitor_set_reset_policy m1 '{"type":"none"}'
        tick; sent_count 'telegram 80' 2; sent_count 'telegram 90' 2
        config_update '.notifications.quota_alerts.state.m1="无效记录"'
        monitor_set_reset_policy m1 '{"type":"none"}'
        jq -e '.notifications.quota_alerts.state | has("m1") | not' "$CONFIG_FILE" >/dev/null ;;
    reuse)
        tick; sent_count 'telegram 80' 1
        saved=$(jq -c '.notifications.quota_alerts.state.m1' "$CONFIG_FILE")
        monitor_remove m1
        jq -e '.notifications.quota_alerts.state.m1==null' "$CONFIG_FILE" >/dev/null
        config_update '.global.next_monitor_id=1 | .notifications.quota_alerts.state.m1=$old' --argjson old "$saved"
        [ "$(monitor_add 8443)" = m1 ]
        jq -e '.notifications.quota_alerts.state.m1==null' "$CONFIG_FILE" >/dev/null
        monitor_set_quota m1 100KB
        percent 80; tick; sent_count 'telegram 80' 2 ;;
    topology)
        monitor_edit_ports m1 8444
        tick; sent_count 'telegram 80' 1
        config_update '.notifications.quota_alerts.state.m2 = .notifications.quota_alerts.state.m1'
        split_id=$(monitor_split m1 8444 "" copy)
        [ "$split_id" = m2 ]
        jq -e '.notifications.quota_alerts.state | has("m1") and (has("m2") | not)' "$CONFIG_FILE" >/dev/null
        config_update '.notifications.quota_alerts.state.m2 = .notifications.quota_alerts.state.m1'
        monitor_merge m2 m1
        jq -e '.notifications.quota_alerts.state | has("m1") and (has("m2") | not)' "$CONFIG_FILE" >/dev/null ;;
    upgrade)
        config_update 'del(.notifications.quota_alerts) | .notifications.wecom.enabled=true'
        percent 95
        post_update
        check_count 0; [ ! -s "$T/attempts" ]
        jq -e '.notifications.quota_alerts.state.m1.sent | .telegram["80"] and .telegram["90"] and .wecom["80"] and .wecom["90"]' "$CONFIG_FILE" >/dev/null
        before=$(sha256sum "$CONFIG_FILE")
        post_update
        [ "$before" = "$(sha256sum "$CONFIG_FILE")" ]
        tick; check_count 0; [ ! -s "$T/attempts" ] ;;
    upgrade-first-tick)
        config_update 'del(.notifications.quota_alerts)'
        percent 85; tick; check_count 0
        jq -e '.notifications.quota_alerts.state.m1.sent.telegram["80"]' "$CONFIG_FILE" >/dev/null
        post_update
        percent 90; tick; sent_count 'telegram 90' 1; check_count 1 ;;
    menu)
        manage_notifications <<< $'5\n0' > "$T/menu"
        grep -F '配额提前告警' "$T/menu" >/dev/null
        jq -e '.notifications.quota_alerts.enabled==false' "$CONFIG_FILE" >/dev/null
        manage_notifications <<< $'5\n0' > "$T/menu"
        jq -e '.notifications.quota_alerts.enabled==true' "$CONFIG_FILE" >/dev/null ;;
    concurrency)
        touch "$T/hold"
        cron_tick > "$T/first-tick" 2>&1 & first_pid=$!
        n=0; while [ ! -f "$T/delivery-started" ] && [ "$n" -lt 3000 ]; do command sleep .02; n=$((n + 1)); done
        rc=0
        if [ -f "$T/delivery-started" ]; then
            tick || rc=1
            [ "$(wc -l < "$T/attempts")" -eq 1 ] || rc=1
        else rc=1; fi
        touch "$T/release"
        wait "$first_pid" || rc=1
        [ "$rc" -eq 0 ]; sent_count 'telegram 80' 1 ;;
    validation)
        before=$(sha256sum "$CONFIG_FILE")
        for filter in '.notifications.quota_alerts="bad"' '.notifications.quota_alerts.enabled="false"' \
            '.notifications.quota_alerts.thresholds=[true,90]' '.notifications.quota_alerts.thresholds=[80,80]' \
            '.notifications.quota_alerts.thresholds=[80,100]' '.notifications.quota_alerts.state=[]'; do
            if config_update "$filter" > "$T/validator" 2>&1; then exit 1; fi
            [ "$before" = "$(sha256sum "$CONFIG_FILE")" ]
        done
        config_update '.notifications.quota_alerts={enabled:false,thresholds:[85],state:null}'
        config_update 'del(.notifications.quota_alerts)'
        validate_config_file "$CONFIG_FILE" ;;
    empty-credentials)
        # 渠道已开但凭据为空视为未配置：不认领、不算失败、不改配置；自检仍报错。
        config_update '.notifications.telegram.bot_token="" |
            .notifications.wecom.enabled=true | .notifications.wecom.webhook_url="" |
            .notifications.feishu={enabled:true,webhook_url:"",status_notifications:{enabled:true,interval:"1h"}}'
        before=$(sha256sum "$CONFIG_FILE"); tick; tick; check_count 0
        [ "$before" = "$(sha256sum "$CONFIG_FILE")" ]; [ ! -s "$T/attempts" ]
        ! grep -Fq '配置不完整' "$NOTIFY_LOG_FILE" 2>/dev/null
        self_check > "$T/selfcheck" 2>&1 || true
        grep -Fq 'Telegram 已开启但 Token/接收者不完整' "$T/selfcheck"
        grep -Fq '企业微信已开启但未设置 Webhook' "$T/selfcheck"
        grep -Fq '飞书已开启但未设置 Webhook' "$T/selfcheck"
        send_status_report feishu
        expected_cron=$(desired_dog_cron_lines)
        [[ "$expected_cron" != *'--send-status feishu'* ]]
        config_update '.notifications.telegram.bot_token="123456:synthetic" | .notifications.telegram.chat_id="" | .notifications.telegram.chat_ids=[]'
        before=$(sha256sum "$CONFIG_FILE"); tick; check_count 0
        [ "$before" = "$(sha256sum "$CONFIG_FILE")" ]; [ ! -s "$T/attempts" ]
        # 补齐 Telegram 后正常告警，其他空地址通道仍不占槽。
        config_update '.notifications.telegram.chat_ids=["-100001"] | .notifications.telegram.chat_id="-100001"'
        tick; sent_count 'telegram 80' 1; sent_count 'wecom 80' 0
        jq -e '.notifications.quota_alerts.state.m1.sent | .wecom == null and .feishu == null' "$CONFIG_FILE" >/dev/null ;;
    add-receiver-unconfigured)
        # 渠道尚不能发送时新增的接收者不预登记档位；补齐凭据后与原有接收者一样收到当期告警。
        config_update '.notifications.telegram.bot_token=""'
        tick; check_count 0
        telegram_set_chat_ids '-100001,-100002' >/dev/null
        jq -e '.notifications.quota_alerts.state.m1.sent.telegram == null' "$CONFIG_FILE" >/dev/null
        config_update '.notifications.telegram.bot_token="123456:synthetic"'
        tick; sent_count 'telegram 80' 2
        jq -e '.notifications.quota_alerts.state.m1.sent.telegram["80"] | keys == ["-100001","-100002"]' "$CONFIG_FILE" >/dev/null
        # 渠道可发送时新增接收者仍只登记、不补发。
        telegram_set_chat_ids '-100001,-100002,-100003' >/dev/null
        tick; sent_count 'telegram 80' 2 ;;
    *) exit 2 ;;
esac
