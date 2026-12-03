#!/bin/bash
# 真实通知、配额、配置及 CLI；只桩外部命令，合成接收者和 token。
# shellcheck disable=SC1090,SC2317
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
CASES="validation cli menu status-many quota-partial legacy-first-tick legacy-post add-receiver add-receiver-skip-disabled add-receiver-skip-expired delete-receiver migration migration-nonfirst single-compat storage concurrency atomic-failure seed-read-failure selfcheck short-token"
if [ "${1:-}" != --case ]; then
    failures=0
    for name in $CASES; do
        if bash "$0" --case "$name"; then echo "PASS $name"; else echo "FAIL $name"; failures=$((failures + 1)); fi
    done
    echo "telegram-multi: failures=$failures"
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
        'list table inet port_traffic_monitor') echo 'table inet port_traffic_monitor {}' ;;
        '-f '*)
            if [ "$2" = - ]; then cat > "$T/nft-transaction"; else cat "$2" > "$T/nft-transaction"; fi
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
        '+%Y-%m-%d %H:%M:%S') echo "${PTD_DATE} 08:00:00" ;;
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


# 每次外部投递保存目标及正文，不保存 URL 或 token；认领必须已落盘且锁已释放。
curl() {
    local route channel chat='' text='' arg level target
    route=$(command cat) || return 1
    case "$route" in
        *example.invalid/telegram*) channel=telegram ;;
        *example.invalid/wecom*) channel=wecom ;;
        *) return 1 ;;
    esac
    while [ "$#" -gt 0 ]; do
        arg=$1; shift
        case "$arg" in
            --data-urlencode)
                case "$1" in chat_id=*) chat=${1#chat_id=} ;; text=*) text=${1#text=} ;; esac
                shift ;;
            --data-binary) text=$(jq -er '.text.content' "${1#@}") || return 1; shift ;;
        esac
    done
    [ "$channel" != wecom ] || chat=wecom
    level=$(sed -nE 's/^配额提前告警：已达 ([0-9]+)%$/\1/p' <<< "$text")
    if [ -n "$level" ]; then
        if ! jq -e --arg c "$chat" --arg t "$level" --arg channel "$channel" '
            .notifications.quota_alerts.state.m1.sent |
            if $channel == "telegram" then .telegram[$t][$c] != null else .wecom[$t] != null end' "$CONFIG_FILE" >/dev/null ||
           ! command flock -n "$PORT_TRAFFIC_DOG_LOCK_FILE" true; then
            touch "$T/unsafe-delivery"; return 1
        fi
    fi
    jq -cn --arg c "$chat" --arg t "$text" --arg l "$level" '{chat:$c,text:$t,level:$l}' >> "$T/attempts.jsonl"
    if [ -f "$T/hold" ] && [ ! -f "$T/delivery-started" ]; then
        touch "$T/delivery-started"
        local n=0
        while [ ! -f "$T/release" ] && [ "$n" -lt 3000 ]; do command sleep .02; n=$((n + 1)); done
        [ -f "$T/release" ] || return 1
    fi
    if [ -f "$T/migrate-$chat" ]; then
        target=$(command cat "$T/migrate-$chat") || return 1
        jq -cn --argjson c "$target" '{ok:false,parameters:{migrate_to_chat_id:$c}}'
        return 0
    fi
    if [ -f "$T/fail-$chat" ]; then echo '{"ok":false,"description":"synthetic failure"}'; return 0; fi
    jq -cn --arg c "$chat" --arg t "$text" --arg l "$level" '{chat:$c,text:$t,level:$l}' >> "$T/sent.jsonl"
    if [ "$channel" = telegram ]; then echo '{"ok":true}'; else printf '{"errcode":0}\n200'; fi
}
export -f curl
: > "$T/attempts.jsonl"
: > "$T/sent.jsonl"
setup_many() {
    config_update '.notifications.telegram.chat_ids=["-100001","-100002"] | .notifications.telegram.chat_id="-100001"'
}
count_chat() { [ "$(jq -s --arg c "$1" '[.[]|select(.chat==$c)]|length' "$T/sent.jsonl")" -eq "$2" ]; }
assert_ids() { jq -e --argjson ids "$1" '.notifications.telegram.chat_ids==$ids and .notifications.telegram.chat_id==$ids[0]' "$CONFIG_FILE" >/dev/null; }
case "$2" in
    validation)
        before=$(sha256sum "$CONFIG_FILE")
        for filter in '.notifications.telegram.chat_ids="42"' '.notifications.telegram.chat_ids=[42]' \
            '.notifications.telegram.chat_ids=["bad"]' '.notifications.telegram.chat_ids=["42\n"]' \
            '.notifications.telegram.chat_ids=["42","42"]' '.notifications.telegram.chat_ids=["42"]' \
            '.notifications.telegram.chat_ids=[range(1;12)|tostring]'; do
            if config_update "$filter" > "$T/error" 2>&1; then echo "应拒绝：$filter"; exit 1; fi
            [ "$before" = "$(sha256sum "$CONFIG_FILE")" ]
        done
        config_update '.notifications.telegram.chat_ids=["-100001","@synthetic_channel"]'
        validate_config_file "$CONFIG_FILE"
        config_update '.notifications.telegram.chat_ids=[] | .notifications.telegram.chat_id="legacy"'
        validate_config_file "$CONFIG_FILE" ;;
    cli)
        main telegram --chat-ids '-100001, -100002 @synthetic_channel,-100001' > "$T/cli"
        assert_ids '["-100001","-100002","@synthetic_channel"]'
        before=$(sha256sum "$CONFIG_FILE")
        for raw in '42 bad' '-100001,'$'\n''42' '' '1 2 3 4 5 6 7 8 9 10 11'; do
            rc=0; main telegram --chat-ids "$raw" > "$T/error" 2>&1 || rc=$?
            [ "$rc" -eq 2 ]
            [ "$before" = "$(sha256sum "$CONFIG_FILE")" ]
        done
        grep -F -- '***' "$T/cli" >/dev/null
        if grep -F -- '-100001' "$T/cli" >/dev/null; then exit 1; fi
        mv "$CONFIG_FILE" "$T/saved-config.json"
        rc=0; main telegram --chat-ids 42 > "$T/missing" 2>&1 || rc=$?
        [ "$rc" -eq 1 ]
        [ ! -e "$CONFIG_FILE" ] ;;
    menu)
        manage_notification_channel telegram <<< $'1\n123456:synthetic-new\n-100001, -100002\n0' > "$T/menu"
        assert_ids '["-100001","-100002"]'
        grep -F -- '***' "$T/menu" >/dev/null
        if grep -F -- '-100002' "$T/menu" >/dev/null; then exit 1; fi
        manage_notification_channel telegram <<< $'1\n123456:synthetic-new\n\n0' > "$T/menu-kept"
        assert_ids '["-100001","-100002"]' ;;
    status-many)
        setup_many
        expected=$(build_status_report "$(channel_server_name telegram)")
        send_status_report telegram
        count_chat -100001 1; count_chat -100002 1
        jq -se --arg text "$expected" 'length==2 and all(.[];.text==$text)' "$T/sent.jsonl" >/dev/null
        grep -F -- '-1***01' "$NOTIFY_LOG_FILE" >/dev/null
        grep -F -- '-1***02' "$NOTIFY_LOG_FILE" >/dev/null ;;
    quota-partial)
        setup_many
        touch "$T/fail--100002"
        if quota_alerts_tick; then exit 1; fi
        [ ! -f "$T/unsafe-delivery" ]
        count_chat -100001 1; count_chat -100002 0
        jq -e '.notifications.quota_alerts.state.m1.sent.telegram["80"] | .["-100001"]!=null and .["-100002"]==null' "$CONFIG_FILE" >/dev/null
        rm "$T/fail--100002"
        quota_alerts_tick
        count_chat -100001 1; count_chat -100002 1 ;;
    legacy-first-tick|legacy-post)
        setup_many
        config_update '.notifications.quota_alerts.state.m1={period:{created_at:"2028-01-25T08:00:00+08:00",last_reset_date:null},sent:{telegram:{"80":true,"90":"legacy-claim"},wecom:{"80":true}}}'
        if [ "$2" = legacy-post ]; then post_update; else quota_alerts_tick; fi
        jq -e '.notifications.quota_alerts.state.m1.sent | .telegram["80"]=={"-100001":true,"-100002":true} and .telegram["90"]=={"-100001":"legacy-claim","-100002":"legacy-claim"} and .wecom["80"]==true' "$CONFIG_FILE" >/dev/null
        [ ! -s "$T/attempts.jsonl" ]
        before=$(sha256sum "$CONFIG_FILE")
        quota_alerts_tick
        [ "$before" = "$(sha256sum "$CONFIG_FILE")" ] ;;
    add-receiver)
        percent 95
        config_update '.notifications.quota_alerts.state.m1={period:{created_at:"2028-01-25T08:00:00+08:00",last_reset_date:null},sent:{telegram:{"80":true}}}'
        main telegram --chat-ids '-100001,-100002' > "$T/cli"
        jq -e '.notifications.quota_alerts.state.m1.sent.telegram | .["80"]=={"-100001":true,"-100002":true} and .["90"]=={"-100002":true}' "$CONFIG_FILE" >/dev/null
        quota_alerts_tick
        count_chat -100001 1; count_chat -100002 0
        # 没有任何旧接收者成功时，也不能向新接收者补历史。
        config_update '.notifications.quota_alerts.state.m1.sent.telegram={}'
        main telegram --chat-ids '-100001,-100002,-100003' > "$T/cli"
        quota_alerts_tick
        count_chat -100003 0 ;;
    add-receiver-skip-disabled|add-receiver-skip-expired)
        percent 95
        config_update '.monitors.m1.expiry_date="2028-01-26" |
                       .monitors.m2=(.monitors.m1 | .ports=["8444"]) | .global.next_monitor_id=3'
        if [ "$2" = add-receiver-skip-disabled ]; then
            config_update '.monitors.m2.notify=false'
        else
            config_update '.monitors.m2.expiry_date="2028-01-24" |
                           .monitors.m3=(.monitors.m2 | .ports=["8445"] | .expiry_date="2028-01-25") |
                           .global.next_monitor_id=4'
        fi
        main telegram --chat-ids '-100001,-100002' > "$T/cli"
        assert_ids '["-100001","-100002"]'
        if ! jq -e '.notifications.quota_alerts.state |
             keys == ["m1"] and .m1.sent.telegram == {"80":{"-100002":true},"90":{"-100002":true}}' \
             "$CONFIG_FILE" >/dev/null; then
            printf '新人登记名单含不具备通知资格的监控项（%s）\n' "$2" >&2
            exit 1
        fi
        [ ! -s "$T/attempts.jsonl" ]
        quota_alerts_tick
        jq -se 'map(.chat)==["-100001","-100001"] and map(.level)==["80","90"]' "$T/sent.jsonl" >/dev/null ;;
    delete-receiver)
        setup_many
        quota_alerts_tick
        config_update '.notifications.quota_alerts.state.m2=.notifications.quota_alerts.state.m1'
        main telegram --chat-ids -100002 > "$T/cli"
        assert_ids '["-100002"]'
        jq -e 'all(.notifications.quota_alerts.state[].sent.telegram[]; has("-100001")|not)' "$CONFIG_FILE" >/dev/null
        quota_alerts_tick
        count_chat -100001 1; count_chat -100002 1 ;;
    migration)
        setup_many
        echo -100009 > "$T/migrate--100001"
        quota_alerts_tick
        assert_ids '["-100009","-100002"]'
        count_chat -100009 1; count_chat -100002 1
        jq -e '.notifications.quota_alerts.state.m1.sent.telegram["80"] | has("-100001")|not' "$CONFIG_FILE" >/dev/null
        before=$(wc -l < "$T/sent.jsonl")
        quota_alerts_tick
        [ "$before" -eq "$(wc -l < "$T/sent.jsonl")" ] ;;
    migration-nonfirst)
        setup_many
        echo -100009 > "$T/migrate--100002"
        quota_alerts_tick
        assert_ids '["-100001","-100009"]'
        jq -e '.notifications.quota_alerts.state.m1.sent.telegram["80"] | keys == ["-100001","-100009"]' "$CONFIG_FILE" >/dev/null
        jq -se 'map(.chat) == ["-100001","-100002","-100009"]' "$T/attempts.jsonl" >/dev/null
        jq -se 'map(.chat) == ["-100001","-100009"]' "$T/sent.jsonl" >/dev/null
        quota_alerts_tick
        [ "$(wc -l < "$T/attempts.jsonl")" -eq 3 ]
        send_status_report telegram
        assert_ids '["-100001","-100009"]'
        jq -se '[.[] | select(.level == "") | .chat] == ["-100001","-100009"]' "$T/sent.jsonl" >/dev/null ;;
    single-compat)
        source_script="$T/old.sh"
        git -C "$ROOT" show 816d03f:port-traffic-dog.sh > "$source_script"
        expected=$(build_status_report "$(channel_server_name telegram)")
        send_status_report telegram
        count_chat -100001 1
        cp "$T/sent.jsonl" "$T/new-delivery.jsonl"
        : > "$T/sent.jsonl"
        # 新 bash 加载原版本真实单发函数，仍只桩外部 curl。
        bash -c 'source <(sed '\''$d'\'' "$T/old.sh"); send_status_report telegram'
        cmp "$T/new-delivery.jsonl" "$T/sent.jsonl"
        [ -n "$expected" ] ;;
    storage)
        main telegram --chat-ids '-100001,-100002' > "$T/cli"
        backup_dog_state "$T/backup"
        config_update '.notifications.telegram.chat_ids=["42"] | .notifications.telegram.chat_id="42"'
        restore_dog_state "$T/backup"
        assert_ids '["-100001","-100002"]'
        export_config "$T" > "$T/export"
        archive=$(printf '%s\n' "$T"/port-traffic-dog-config-*.tar.gz)
        tar -xzf "$archive" -C "$T/backup"
        jq -e '.notifications.telegram.chat_ids==["-100001","-100002"]' "$T/backup/port-traffic-dog-config/config.json" >/dev/null
        config_update '.notifications.telegram.chat_ids=["42"] | .notifications.telegram.chat_id="42"'
        DOG_NONINTERACTIVE=true import_config "$archive" > "$T/import"
        assert_ids '["-100001","-100002"]' ;;
    concurrency)
        setup_many
        touch "$T/hold"
        quota_alerts_tick > "$T/first-tick" 2>&1 & pid=$!
        n=0
        while [ ! -f "$T/delivery-started" ] && [ "$n" -lt 3000 ]; do command sleep .02; n=$((n+1)); done
        rc=0
        if [ -f "$T/delivery-started" ]; then quota_alerts_tick || rc=1; else rc=1; fi
        touch "$T/release"
        wait "$pid" || rc=1
        [ "$rc" -eq 0 ]
        count_chat -100001 1; count_chat -100002 1
        [ ! -f "$T/unsafe-delivery" ] ;;
    atomic-failure)
        main telegram --chat-ids -100001 > "$T/control"
        before=$(sha256sum "$CONFIG_FILE")
        mv() { return 1; }
        if main telegram --chat-ids '-100001,-100002' > "$T/error" 2>&1; then exit 1; fi
        [ "$before" = "$(sha256sum "$CONFIG_FILE")" ]
        command flock -n "$PORT_TRAFFIC_DOG_LOCK_FILE" true ;;
    seed-read-failure)
        main telegram --chat-ids -100001 > "$T/control"
        before=$(sha256sum "$CONFIG_FILE")
        nft() { return 1; }
        if main telegram --chat-ids '-100001,-100002' > "$T/error" 2>&1; then exit 1; fi
        [ "$before" = "$(sha256sum "$CONFIG_FILE")" ] ;;
    selfcheck)
        setup_many
        self_check > "$T/selfcheck" 2>&1 || true
        grep -F '接收者 2 个' "$T/selfcheck" >/dev/null ;;
    short-token)
        # The mock echoes the URL on failure, as curl's diagnostics can do.
        curl() {
            local route
            IFS= read -r route || return 1
            command cat >/dev/null
            [ "$route" = "url = \"$expected_url\"" ] || return 1
            if [ "$reject" = true ]; then
                jq -cn --arg url "$expected_url" '{ok:false,description:("synthetic transport failure: "+$url)}'
            else
                echo '{"ok":true}'
            fi
        }
        for token in 'z' 'sKey5' 'uKey06' 'longQ7x'; do
            config_update '.notifications.telegram.bot_token=$token' --arg token "$token"
            expected_url="https://example.invalid/telegram/bot${token}/sendMessage"
            : > "$NOTIFY_LOG_FILE"
            reject=false
            telegram_send 'synthetic message'
            reject=true
            if telegram_send 'synthetic message'; then exit 1; fi
            if grep -Fq "/bot${token}/sendMessage" "$NOTIFY_LOG_FILE"; then
                printf '日志留有完整合成 token（长度 %s）\n' "${#token}" >&2
                exit 1
            fi
            prefix=''
            if [ "${#token}" -gt 6 ]; then prefix=${token:0:6}; fi
            grep -Fq "/bot${prefix}***/sendMessage" "$NOTIFY_LOG_FILE"
            grep -Fq 'Telegram 发送成功' "$NOTIFY_LOG_FILE"
            grep -Fq 'Telegram 发送失败' "$NOTIFY_LOG_FILE"
        done ;;
    *) exit 2 ;;
esac
