# ── 状态报告与通知菜单 ──────────────────────────────────────────────
# 关键约束：读数失败时绝不发送“空报告”。要么发送完整报告，要么发送带原因的告警并返回非零。

readonly NOTIFY_RETRIES=2
readonly NOTIFY_CONNECT_TIMEOUT=10
readonly NOTIFY_MAX_TIME=30

monitor_status_tags() {
    local id="$1" tags="" remark mode limit label exp rate
    remark=$(mget "$id" .remark "")
    [ -n "$remark" ] && tags+="[备注:${remark}]"
    mode=$(mget "$id" .billing_mode double)
    limit=$(mget "$id" .quota.monthly_limit unlimited)
    [ "$(mget "$id" .quota.enabled false)" = "true" ] || limit=unlimited
    if [ "$limit" != "unlimited" ]; then
        if [ "$mode" = "single" ]; then tags+="[单向${limit}]"; else tags+="[双向${limit}]"; fi
    else
        if [ "$mode" = "single" ]; then tags+="[单向计费]"; else tags+="[双向计费]"; fi
    fi
    label=$(monitor_reset_label "$id" 2>/dev/null) && tags+="[${label}]"
    exp=$(monitor_expiry_label "$id" 2>/dev/null) && tags+="[${exp}]"
    rate=$(monitor_tc_rate "$id" 2>/dev/null) && tags+="[限速:${rate}]"
    printf '%s' "$tags"
}

build_usage_progress_bar() {
    local percent="${1:-0}" width=20 filled i bar=""
    [ "$percent" -gt 100 ] && percent=100
    filled=$((percent * width / 100))
    for ((i = 0; i < width; i++)); do
        if [ "$i" -lt "$filled" ]; then bar+="█"; else bar+="░"; fi
    done
    printf '%s' "$bar"
}

# 生成状态报告正文：只包含开启推送的监控项（.notify != false）。报告头的数量与周期总流量也只统计这些项，
# 接收方看不到被关闭项的数量和流量；计数缺失也只检查这些项。
# 返回 0 正常；2 读数失败（正文为告警）；3 没有开启推送的监控项（正文为说明，调用方不应发送）。
build_status_report() {
    local server="${1:-$(hostname)}" now values total=0 count body="" id idx=0
    local in_b out_b mult billed_in billed_out billed ports limit lbytes pct
    local -a ids=()
    mapfile -t ids < <(notify_monitor_ids)
    count=${#ids[@]}
    if [ "$count" -eq 0 ]; then
        if has_monitors; then
            printf '所有监控项均已关闭推送，没有可发送的内容（查看全部监控项：dog list）\n'
        else
            printf '暂无监控项\n'
        fi
        return 3
    fi
    now=$(beijing_date '+%Y-%m-%d %H:%M:%S')
    if ! nft_available; then
        printf '⚠️ 服务器: %s | ⏰ %s\n流量读取失败：找不到 nft 命令（PATH=%s）\n请登录服务器运行 dog --self-check\n' "$server" "$now" "$PATH"
        return 2
    fi
    if ! nft_table_exists; then
        printf '⚠️ 服务器: %s | ⏰ %s\n流量读取失败：nftables 表 %s 不存在（规则可能被清空或重启后未恢复）\n请运行 dog --repair\n' "$server" "$now" "$NFT_TABLE"
        return 2
    fi
    values=$(nft_read_values)
    for id in "${ids[@]}"; do
        if ! jq -e --arg id "$id" 'has($id)' <<< "$values" >/dev/null; then
            printf '⚠️ 服务器: %s | ⏰ %s\n流量读取失败：监控项 %s 的计数器缺失\n请运行 dog --repair\n' "$server" "$now" "$id"
            return 2
        fi
        idx=$((idx + 1))
        read -r in_b out_b < <(jq -r --arg id "$id" '.[$id] | "\(.in) \(.out)"' <<< "$values")
        mult=$(monitor_billing_multiplier "$id")
        billed_in=$((in_b * mult)); billed_out=$((out_b * mult)); billed=$((billed_in + billed_out))
        total=$((total + billed))
        ports=$(monitor_ports_csv "$id")
        [ -n "$body" ] && body+=$'\n\n'
        body+="${idx}. [${id}]$(monitor_status_tags "$id") | 端口:${ports}"$'\n'
        body+="总流量:$(format_bytes "$billed") | 入站(下载):$(format_bytes "$billed_in") | 出站(上传):$(format_bytes "$billed_out")"
        limit=$(mget "$id" .quota.monthly_limit unlimited)
        if [ "$(mget "$id" .quota.enabled false)" = "true" ] && [ "$limit" != "unlimited" ] &&
           lbytes=$(parse_size_to_bytes "$limit") && [ "$lbytes" -gt 0 ]; then
            pct=$((billed * 100 / lbytes))
            body+=$'\n'"$(format_bytes "$billed")/${limit} | ${pct}%$([ "$pct" -ge 100 ] && echo ' (超限)') | $(monitor_cycle_range "$id")"
            body+=$'\n'"[$(build_usage_progress_bar "$pct")]"
        fi
    done
    printf '🔗 服务器: %s | ⏰ %s\n' "$server" "$now"
    printf '────────────────────────────────────────\n'
    printf '状态: 监控中 | 监控项: %s个 | 周期总流量: %s\n' "$count" "$(format_bytes "$total")"
    printf '────────────────────────────────────────\n'
    printf '%s\n' "$body"
}

# 按行截断到不超过 max_bytes 字节，不会切断多字节字符。
truncate_lines_bytes() {
    local max="$1"
    LC_ALL=C awk -v max="$max" 'BEGIN { n = 0 }
        { len = length($0) + 1 }
        n + len > max { print "[消息过长，已截断]"; exit }
        { print; n += len }'
}

# ── Telegram ──

readonly TELEGRAM_IDS_JQ='
    def telegram_ids:
        (.notifications.telegram.chat_ids // []) as $ids |
        if ($ids | type) == "array" and ($ids | length) > 0 then $ids
        else [(.notifications.telegram.chat_id // "") | select(length > 0)] end;
    def telegram_ready:
        ((.notifications.telegram.bot_token // "") | tostring | length > 0) and (telegram_ids | length > 0);'

telegram_chat_ids_json() {
    jq -c "$TELEGRAM_IDS_JQ telegram_ids" "$CONFIG_FILE"
}

telegram_chat_ids() {
    telegram_chat_ids_json | jq -r '.[]'
}

# 先验证整个输入，再输出 JSON；失败时不会留下可被调用方误用的前缀。
telegram_parse_chat_ids() {
    local raw="$1"
    [[ "$raw" != *$'\n'* && "$raw" != *$'\r'* ]] || return 2
    jq -cn --arg raw "$raw" '
        $raw | gsub("[,，]"; " ") | [splits("[[:space:]]+") | select(length > 0)] as $ids |
        if ($ids | length) > 0 and all($ids[]; test("^(-?[0-9]+|@[A-Za-z0-9_]+)$")) then
            reduce $ids[] as $id ([]; if index($id) == null then . + [$id] else . end) |
            if length <= 10 then . else error("too many recipients") end
        else error("invalid recipients") end' 2>/dev/null || return 2
}

telegram_mask_chat_id() {
    local value="$1"
    if [ "${#value}" -le 4 ]; then printf '%s' '****'; else printf '%s***%s' "${value:0:2}" "${value: -2}"; fi
}

telegram_show_recipients() {
    local ids id
    ids=$(telegram_chat_ids_json) || return 1
    printf 'Telegram 接收者：%s 个\n' "$(jq 'length' <<< "$ids")"
    while IFS= read -r id; do printf '  %s\n' "$(telegram_mask_chat_id "$id")"; done < <(jq -r '.[]' <<< "$ids")
}

# 列表、旧档位展开、增删槽位及可选 token 必须在同一个事务中保存。
telegram_save_configuration_locked() {
    local ids="$1" token="${2:-}" enable="${3:-false}" old added initial='[]' reached='[]' materialize=true
    old=$(telegram_chat_ids_json) || return 1
    if [ "$ids" = null ]; then ids=$old; materialize=false; fi
    jq -e 'length > 0 and length <= 10' <<< "$ids" >/dev/null || return 2
    added=$(jq -cn --argjson ids "$ids" --argjson old "$old" '$ids - $old') || return 1
    if ! quota_alert_has_state; then initial=$(quota_alert_events) || return 1; fi
    # 只有渠道保存前就能发送时，新接收者才登记当期已越档位；否则补齐凭据后与原有接收者一样收到告警。
    if [ "$(jq 'length' <<< "$added")" -gt 0 ] && channel_enabled telegram &&
       [ -n "$(cfg '.notifications.telegram.bot_token // ""')" ] && [ "$(jq 'length' <<< "$old")" -gt 0 ]; then
        reached=$(quota_alert_events '' telegram '' '' true "$added") || {
            dog_error '无法读取当前配额，Telegram 接收者未保存'; return 1;
        }
    fi
    config_update "$TELEGRAM_ALERT_MIGRATION_JQ$QUOTA_ALERT_RECORD_JQ"'
        if (.notifications.quota_alerts.state | type) != "object" then
            .notifications.quota_alerts.state = (reduce $initial[] as $e ({}; record($e; true)))
        else . end |
        expand_telegram($old) |
        .notifications.quota_alerts.state |= with_entries(
            if ((try .value.sent.telegram catch null) | type) == "object" then
                .value.sent.telegram |= with_entries(
                    .value |= with_entries(select(.key as $c | ($ids | index($c)) != null)) |
                    select(.value | length > 0))
            else . end) |
        reduce $reached[] as $e (.; .notifications.quota_alerts.state |= record($e; true)) |
        if $materialize then .notifications.telegram.chat_ids=$ids | .notifications.telegram.chat_id=$ids[0] else . end |
        if $token != "" then .notifications.telegram.bot_token=$token else . end |
        if $enable then .notifications.telegram.enabled=true else . end' \
        --argjson old "$old" --argjson ids "$ids" --argjson initial "${initial:-[]}" --argjson reached "${reached:-[]}" \
        --argjson materialize "$materialize" --arg token "$token" --argjson enable "$enable"
}

telegram_set_chat_ids() {
    local ids
    ids=$(telegram_parse_chat_ids "$1") || { dog_error 'Telegram 接收者无效（1-10 个数字或 @频道名）'; return 2; }
    with_dog_lock telegram_save_configuration_locked "$ids" || return "$?"
    telegram_show_recipients
}

telegram_migrate_chat_id_locked() {
    local old="$1" new="$2" ids updated
    ids=$(telegram_chat_ids_json) || return 1
    updated=$(jq -c --arg old "$old" --arg new "$new" '
        map(if . == $old then $new else . end) |
        reduce .[] as $id ([]; if index($id) == null then . + [$id] else . end)' <<< "$ids") || return 1
    config_update "$TELEGRAM_ALERT_MIGRATION_JQ"'
        expand_telegram($ids) |
        .notifications.telegram.chat_ids=$updated | .notifications.telegram.chat_id=$updated[0] |
        .notifications.quota_alerts.state |= (if type == "object" then with_entries(
            if ((try .value.sent.telegram catch null) | type) == "object" then
                .value.sent.telegram |= map_values(
                    if type == "object" and has($old) then
                        (if has($new) then . else .[$new]=.[$old] end) | del(.[$old])
                    else . end)
            else . end) else . end)' \
        --argjson ids "$ids" --argjson updated "$updated" --arg old "$old" --arg new "$new"
}

# 无第二参数时发送全部接收者；配额路径显式传一个接收者，避免成功者被重复投递。
telegram_send() {
    local text="$1" ids chat rc=0
    if [ "$#" -ge 2 ]; then telegram_send_to "$text" "$2"; return; fi
    ids=$(telegram_chat_ids_json) || return 1
    [ "$(jq 'length' <<< "$ids")" -gt 0 ] || { log_notification 'Telegram 配置不完整'; return 1; }
    local -A sent_to=()
    while IFS= read -r chat; do
        [ -z "${sent_to[$chat]+x}" ] || continue
        TELEGRAM_DELIVERY_CHAT=$chat
        telegram_send_to "$text" "$chat" || rc=1
        sent_to[$TELEGRAM_DELIVERY_CHAT]=1
    done < <(jq -r '.[]' <<< "$ids")
    return "$rc"
}

telegram_api_base() {
    local route base
    route=$(cfg '.notifications.telegram.api_route // "official"')
    if [ "$route" != "custom" ]; then echo "https://api.telegram.org"; return 0; fi
    base=$(cfg '.notifications.telegram.custom_api_base // ""' | tr -d ' ')
    base="${base%/}"
    [[ "$base" =~ ^https:// ]] || [[ "$base" =~ ^http://(localhost|127\.0\.0\.1|\[::1\])(:[0-9]+)?(/|$) ]] || return 1
    echo "$base"
}

telegram_send_to() {
    local text="$1" chat="$2" token base url resp rc attempt=0 masked token_preview='***'
    TELEGRAM_DELIVERY_CHAT=$chat
    token=$(cfg '.notifications.telegram.bot_token // ""')
    if [ -z "$token" ] || [ -z "$chat" ]; then log_notification "Telegram 配置不完整"; return 1; fi
    base=$(telegram_api_base) || { log_notification "Telegram 自定义线路无效（必须是 https://，http 仅限本机回环）"; return 1; }
    [[ "$base" == */bot ]] || base+='/bot'
    url="${base}${token}/sendMessage"
    if [ "${#token}" -gt 6 ]; then token_preview="${token:0:6}***"; fi
    masked="${base}${token_preview}/sendMessage"
    text=$(printf '%s\n' "$text" | truncate_lines_bytes 3900)
    while [ "$attempt" -le "$NOTIFY_RETRIES" ]; do
        rc=0
        # URL（含 token）经 -K - 从标准输入传给 curl，不出现在进程参数里。
        resp=$(printf 'url = "%s"\n' "$url" | curl -sS -K - --connect-timeout "$NOTIFY_CONNECT_TIMEOUT" \
            --max-time "$NOTIFY_MAX_TIME" --data-urlencode "chat_id=${chat}" --data-urlencode "text=${text}" 2>&1) || rc=$?
        if [ "$rc" -eq 0 ] && jq -e '.ok == true' <<< "$resp" >/dev/null 2>&1; then
            log_notification "Telegram 发送成功（接收者 $(telegram_mask_chat_id "$chat")，$masked）"
            return 0
        fi
        local migrated
        migrated=$(jq -r '.parameters.migrate_to_chat_id // empty' <<< "$resp" 2>/dev/null || true)
        if [[ "$migrated" =~ ^-?[0-9]+$ ]] && [ "$migrated" != "$chat" ]; then
            with_dog_lock telegram_migrate_chat_id_locked "$chat" "$migrated" || return 1
            chat="$migrated"
            TELEGRAM_DELIVERY_CHAT=$chat
            log_notification "Telegram 群已升级为超级群，接收者已更新为 $(telegram_mask_chat_id "$chat")"
            attempt=$((attempt + 1))
            continue
        fi
        # curl 或接口错误也可能回显原 URL。
        resp=${resp//"$token"/"$token_preview"}
        log_notification "Telegram 发送失败（接收者 $(telegram_mask_chat_id "$chat")，curl=$rc，$masked）：$(tr '\n' ' ' <<< "$resp" | cut -c1-200)"
        attempt=$((attempt + 1))
        [ "$attempt" -le "$NOTIFY_RETRIES" ] && sleep 2
    done
    return 1
}

channel_enabled() {
    local c="$1"
    [ "$(cfg ".notifications.${c}.enabled // false")" = "true" ]
}

channel_status_enabled() {
    local c="$1"
    channel_enabled "$c" && [ "$(cfg ".notifications.${c}.status_notifications.enabled // false")" = "true" ] || return 1
    if webhook_channel "$c"; then webhook_has_url "$c"; else return 0; fi
}

any_channel_status_enabled() {
    local channel
    for channel in "${NOTIFICATION_CHANNELS[@]}"; do channel_status_enabled "$channel" && return 0; done
    return 1
}

channel_server_name() {
    local n
    n=$(cfg ".notifications.${1}.server_name // \"\"")
    [ -n "$n" ] || n=$(hostname)
    echo "$n"
}

# 发送状态报告。返回码：0 成功或无需发送，1 发送失败，2 已发送读数告警。
send_status_report() {
    local channel="$1" report rc=0 send_rc=0 severity=info
    if [ "$channel" != telegram ]; then
        webhook_channel "$channel" || return 1
        webhook_has_url "$channel" || return 0
    fi
    has_monitors || return 0
    if ! has_notify_monitors; then
        # 不发空报告：所有监控项都关闭推送时只记日志，返回 0，cron 不报错。
        log_notification "$channel 状态报告未发送：所有监控项均已关闭推送"
        return 0
    fi
    report=$(build_status_report "$(channel_server_name "$channel")") || rc=$?
    [ "$rc" -ne 3 ] || return 0
    if [ "$channel" = telegram ]; then
        telegram_send "$report" || send_rc=1
    else
        [ "$rc" -eq 0 ] || severity=warning
        webhook_send "$channel" "$report" status "$severity" '状态报告' || send_rc=1
    fi
    if [ "$rc" -ne 0 ]; then
        if [ "$send_rc" -ne 0 ]; then
            log_notification "$channel 状态报告读数失败，告警发送失败"
            return 1
        fi
        log_notification "$channel 状态报告读数失败，已发送告警：$(head -n 2 <<< "$report" | tail -n 1)"
        return 2
    fi
    return "$send_rc"
}

notification_interval_cron_expression() {
    case "$1" in
        1m) echo "* * * * *" ;;
        15m) echo "*/15 * * * *" ;;
        30m) echo "*/30 * * * *" ;;
        1h) echo "0 * * * *" ;;
        2h) echo "0 */2 * * *" ;;
        6h) echo "0 */6 * * *" ;;
        12h) echo "0 */12 * * *" ;;
        24h) echo "0 0 * * *" ;;
        *) return 1 ;;
    esac
}

notification_interval_label() {
    case "$1" in
        1m) echo "1 分钟" ;; 15m) echo "15 分钟" ;; 30m) echo "30 分钟" ;; 1h) echo "1 小时" ;;
        2h) echo "2 小时" ;; 6h) echo "6 小时" ;; 12h) echo "12 小时" ;; 24h) echo "24 小时" ;;
        *) echo "$1" ;;
    esac
}

select_notification_interval() {
    local choice
    {
        ui_title "推送周期"
        ui_option 1 "1 分钟"; ui_option 2 "15 分钟"; ui_option 3 "30 分钟"; ui_option 4 "1 小时"
        ui_option 5 "2 小时"; ui_option 6 "6 小时"; ui_option 7 "12 小时"; ui_option 8 "24 小时"
    } >&2
    read -r -p " 请选择 [1-8，回车默认 4]: " choice || return 1
    case "${choice:-4}" in
        1) echo 1m ;; 2) echo 15m ;; 3) echo 30m ;; 4) echo 1h ;;
        5) echo 2h ;; 6) echo 6h ;; 7) echo 12h ;; 8) echo 24h ;;
        *) return 1 ;;
    esac
}

# 通道状态摘要（菜单显示用）。
channel_summary() {
    local c="$1"
    channel_enabled "$c" || { echo "未开启"; return 0; }
    if channel_status_enabled "$c"; then
        echo "已开启 · 定时报告每 $(notification_interval_label "$(cfg ".notifications.${c}.status_notifications.interval // \"1h\"")")"
    else
        echo "已开启 · 定时报告关闭"
    fi
}

telegram_route_label() {
    if [ "$(cfg '.notifications.telegram.api_route // "official"')" = custom ]; then
        echo "自定义 $(cfg '.notifications.telegram.custom_api_base // ""')"
    else
        echo "直连 Telegram 官方服务器"
    fi
}

# 推送范围摘要，如“2/3 个监控项（不推送：m2）”。
notify_scope_summary() {
    local total on off
    total=$(monitor_ids | grep -c . || true)
    [ "$total" -gt 0 ] || { echo "暂无监控项"; return 0; }
    on=$(notify_monitor_ids | grep -c . || true)
    off=$(jq -r '[.monitors | to_entries[] | select(.value.notify == false) | .key] |
        sort_by(ltrimstr("m") | tonumber) | join(", ")' "$CONFIG_FILE")
    if [ "$on" -eq "$total" ]; then echo "全部 $total 个监控项"
    elif [ "$on" -eq 0 ]; then echo "0/$total 个监控项（都不推送，不发报告）"
    else echo "$on/$total 个监控项（不推送：$off）"; fi
}

# 勾选参与推送的监控项：输入序号切换，可一次输入多个；a 全部推送，n 全部不推送；回车返回。
menu_notify_monitors() {
    local input token id value i n idw changes bad box
    local -a ids=() tokens=()
    local -A cur=() want=()
    while true; do
        ids=(); cur=(); idw=2
        while IFS=$'\t' read -r id value; do
            [ -n "$id" ] || continue
            ids+=("$id"); cur[$id]=$value
            [ "${#id}" -le "$idw" ] || idw=${#id}
        done < <(jq -r '.monitors // {} | to_entries | sort_by(.key | ltrimstr("m") | tonumber)[] |
            "\(.key)\t\(.value.notify != false)"' "$CONFIG_FILE")
        n=${#ids[@]}
        [ "$n" -gt 0 ] || { echo -e "${YELLOW}暂无监控项${NC}"; return 0; }
        ui_title "选择推送的监控项" "定时报告只包含已勾选的监控项"
        for ((i = 0; i < n; i++)); do
            id="${ids[i]}"
            if [ "${cur[$id]}" = true ]; then box="${GREEN}[✓]${NC}"; else box="${DIM}[ ]${NC}"; fi
            printf '   %b%2d.%b %b %s  %s\n' "$CYAN" $((i + 1)) "$NC" "$box" "$(ui_pad "$id" "$idw")" \
                "$(ui_truncate "$(monitor_label "$id")" 48)"
        done
        read -r -p "$(ui_input_prompt '输入序号切换（可多个，如 1 3；a 全部推送，n 全部不推送；回车取消）')" input || return 0
        [ -n "${input//[[:space:]]/}" ] || return 0
        want=(); bad=""
        for id in "${ids[@]}"; do want[$id]=${cur[$id]}; done
        read -ra tokens <<< "${input//[,，]/ }"
        for token in "${tokens[@]}"; do
            case "$token" in
                a|A) for id in "${ids[@]}"; do want[$id]=true; done ;;
                n|N) for id in "${ids[@]}"; do want[$id]=false; done ;;
                *)
                    if [[ "$token" =~ ^[0-9]+$ ]] && [ "$token" -ge 1 ] && [ "$token" -le "$n" ]; then
                        id="${ids[10#$token - 1]}"   # 10#：08、09 不能按八进制解析（会中止整个命令）
                        if [ "${want[$id]}" = true ]; then want[$id]=false; else want[$id]=true; fi
                    else
                        bad+=" $token"
                    fi ;;
            esac
        done
        if [ -n "$bad" ]; then
            printf '%b%s%b\n' "$RED" "$(ui_wrap "无法识别：${bad# }。序号只能是 1-$n，这次没有改动。" 0)" "$NC"
            continue
        fi
        changes=$(for id in "${ids[@]}"; do
                [ "${want[$id]}" = "${cur[$id]}" ] || printf '%s\t%s\n' "$id" "${want[$id]}"
            done | jq -Rn '[inputs | split("\t") | {(.[0]): (.[1] == "true")}] | add // {}')
        [ "$changes" != "{}" ] || continue
        if monitors_set_notify "$changes"; then
            echo -e "${GREEN}推送范围已更新：$(notify_scope_summary)${NC}"
            if ! has_notify_monitors && any_channel_status_enabled; then
                printf '%b%s%b\n' "$YELLOW" "$(ui_wrap '所有监控项都设为不推送，定时报告不再发送。' 0)" "$NC"
            fi
        fi
    done
}

manage_notification_channel() {
    local c="$1" title choice v chat base interval rc ids last=6 display action width address_width
    title=$(notification_channel_name "$c")
    if webhook_supports_signing "$c"; then last=8; elif [ "$c" = webhook ]; then last=7; fi
    while true; do
        ui_title "$title 通知"
        ui_kv "渠道" "$(channel_enabled "$c" && echo 已开启 || echo 未开启)"
        ui_kv "定时报告" "$(channel_status_enabled "$c" && echo "每 $(notification_interval_label "$(cfg ".notifications.${c}.status_notifications.interval // \"1h\"")")" || echo 关闭)"
        ui_kv "服务器名" "$(channel_server_name "$c")"
        if [ "$c" = telegram ]; then
            ui_kv "连接方式" "$(ui_wrap "$(telegram_route_label)" 12)"
            while IFS= read -r chat; do ui_kv "接收者" "$(telegram_mask_chat_id "$chat")"; done < <(telegram_chat_ids)
        else
            display='未设置有效地址'
            if webhook_has_url "$c"; then display=$(webhook_mask_url "$(cfg ".notifications.${c}.webhook_url")"); fi
            width=$(( $(ui_columns) - 12 ))
            ui_measure address_width "$display"
            if [ "$address_width" -le "$width" ]; then
                ui_kv '地址' "$display"
            else
                ui_kv '地址' ''
                printf '  %s\n' "$(ui_truncate "$display" "$((width + 10))")"
            fi
            if [ "$c" = webhook ]; then
                ui_kv '请求头' "$(jq -r '.notifications.webhook.header | if type == "string" and length > 0 then "已设置" else "未设置" end' "$CONFIG_FILE")"
                if [[ "$display" == http://* ]]; then ui_note 'HTTP 明文传输'; fi
            fi
            if webhook_supports_signing "$c"; then
                ui_kv '签名' "$(jq -r --arg c "$c" '.notifications[$c].secret | if type == "string" and length > 0 then "已设置" else "未设置" end' "$CONFIG_FILE")"
                ui_kv '关键词' "$(ui_truncate "$(cfg ".notifications.${c}.keyword // \"未设置\"")" "$width")"
            fi
        fi
        echo
        if [ "$c" = telegram ]; then ui_option 1 "设置 Bot Token 与接收者"; else ui_option 1 "设置 Webhook 地址"; fi
        ui_option 2 "设置服务器名称"
        ui_option 3 "开关定时报告并设置周期"
        if webhook_channel "$c" && [ "$c" != wecom ]; then ui_option 4 '发送测试消息'; else ui_option 4 '立即发送一次定时报告'; fi
        [ "$c" != telegram ] || ui_option 5 "设置连接方式"
        if webhook_channel "$c" && ! channel_enabled "$c"; then action='开启'; else action='关闭'; fi
        ui_option 6 "${action}此渠道"
        if webhook_supports_signing "$c"; then ui_option 7 '设置签名密钥'; ui_option 8 '设置关键词'
        elif [ "$c" = webhook ]; then ui_option 7 '设置自定义请求头'; fi
        ui_rule
        ui_option 0 "返回"
        ui_prompt "$last" choice || return 0
        case "$choice" in
            1)
                if [ "$c" = telegram ]; then
                    read -r -p "$(ui_input_prompt 'Bot Token（在 Telegram 找 @BotFather 创建机器人后获得；回车不变）')" v || continue
                    [ -n "$v" ] || v=$(cfg '.notifications.telegram.bot_token // ""')
                    if [ -z "$v" ]; then
                        printf '%b%s%b\n' "$RED" '还没有 Bot Token，请先填写。' "$NC" >&2
                        log_notification '错误：请先设置 Bot Token'
                        continue
                    fi
                    read -r -p "$(ui_input_prompt '接收者（Chat ID 或 @频道名，多个用逗号分开；回车不变）')" chat || continue
                    ids=null
                    if [ -n "$chat" ]; then
                        ids=$(telegram_parse_chat_ids "$chat") || {
                            printf '%b%s%b\n' "$RED" "$(ui_wrap '接收者格式不对：要填数字 Chat ID（群组以 -100 开头）或 @频道名。' 0)" "$NC" >&2
                            log_notification '错误：Telegram 接收者无效'
                            continue
                        }
                    fi
                    with_dog_lock telegram_save_configuration_locked "$ids" "$v" true && echo -e "${GREEN}已保存${NC}"
                else
                    IFS= read -r -s -p ' Webhook 地址（回车不变）: ' v || return 0
                    printf '\n'
                    [ -n "$v" ] || continue
                    webhook_save_configuration "$c" webhook_url "$v" enabled true && echo -e "${GREEN}已保存${NC}"
                fi ;;
            2)
                read -r -p " 服务器名称（留空则使用主机名）: " v || continue
                config_update ".notifications.${c}.server_name = \$n" --arg n "$v" && echo -e "${GREEN}已保存${NC}" ;;
            3)
                if channel_status_enabled "$c" && confirm " 定时报告已开启，要关闭吗？"; then
                    config_update ".notifications.${c}.status_notifications.enabled = false"
                else
                    interval=$(select_notification_interval) || {
                        printf '%b请输入 1-8 的编号。%b\n' "$RED" "$NC" >&2
                        continue
                    }
                    config_update ".notifications.${c}.status_notifications = {enabled: true, interval: \$i}" --arg i "$interval"
                fi
                cron_sync || true ;;
            4)
                if webhook_channel "$c"; then
                    if ! webhook_has_url "$c" || [ "$c" != wecom ] || ! has_monitors; then
                        webhook_test "$c" || true
                        continue
                    fi
                fi
                if has_monitors && ! has_notify_monitors; then
                    printf '%b%s%b\n' "$YELLOW" "$(ui_wrap '所有监控项都设为不推送，没有内容可发。可在 通知管理 → 3 里打开。' 0)" "$NC"
                    continue
                fi
                rc=0
                send_status_report "$c" || rc=$?
                case "$rc" in
                    0) echo -e "${GREEN}已发出，平台返回成功。${NC}" ;;
                    2) printf '%b%s%b\n' "$YELLOW" "$(ui_wrap '读取流量失败，已改发一条告警。运行 dog --self-check 查看原因。' 0)" "$NC" ;;
                    *) printf '%b%s%b\n' "$RED" "$(ui_wrap '发送失败，原因见通知日志（通知管理 → 4）。' 0)" "$NC" ;;
                esac ;;
            5)
                [ "$c" = telegram ] || continue
                ui_option 1 "直连 Telegram 官方服务器"
                ui_option 2 "通过自建转发地址（服务器连不上 Telegram 时用）"
                read -r -p " 请选择 [1-2]: " v || continue
                if [ "$v" = 2 ]; then
                    read -r -p "$(ui_input_prompt '转发地址（https:// 开头，如 https://tg.example.com）')" base || continue
                    base="${base%/}"
                    [[ "$base" =~ ^https:// ]] || [[ "$base" =~ ^http://(localhost|127\.0\.0\.1|\[::1\])(:[0-9]+)?(/|$) ]] ||
                        { echo -e "${RED}转发地址要以 https:// 开头。${NC}"; continue; }
                    config_update '.notifications.telegram.api_route = "custom" | .notifications.telegram.custom_api_base = $b' --arg b "$base"
                elif [ "$v" = 1 ]; then
                    config_update '.notifications.telegram.api_route = "official"'
                fi ;;
            6)
                if [ "$action" = '开启' ]; then
                    webhook_save_configuration "$c" enabled true || true
                else
                    if webhook_channel "$c"; then
                        webhook_save_configuration "$c" enabled false || true
                    else
                        config_update ".notifications.${c}.enabled = false" && cron_sync || true
                    fi
                fi ;;
            7)
                if [ "$c" = webhook ]; then
                    IFS= read -r -s -p ' 自定义请求头（回车不变，输入 - 清除）: ' v || return 0
                    printf '\n'
                    [ -n "$v" ] || continue
                    [ "$v" != '-' ] || v=''
                    webhook_save_configuration "$c" header "$v" && echo -e "${GREEN}已保存${NC}"
                    continue
                fi
                webhook_supports_signing "$c" || continue
                IFS= read -r -s -p "$(ui_input_prompt '签名密钥（机器人开了“加签”才需要；回车不变，输入 - 清除）')" v || return 0
                printf '\n'
                [ -n "$v" ] || continue
                [ "$v" != '-' ] || v=''
                webhook_save_configuration "$c" secret "$v" && echo -e "${GREEN}已保存${NC}" ;;
            8)
                webhook_supports_signing "$c" || continue
                IFS= read -r -p "$(ui_input_prompt '关键词（机器人设了“自定义关键词”才需要，会加在消息开头；回车不变，输入 - 清除）')" v || return 0
                [ -n "$v" ] || continue
                [ "$v" != '-' ] || v=''
                webhook_save_configuration "$c" keyword "$v" && echo -e "${GREEN}已保存${NC}" ;;
            0|"") return 0 ;;
            *) ui_menu_number_error "$last" ;;
        esac
    done
}

ui_notification_summary() {
    local channel="$1" color='' mark description
    if ! channel_enabled "$channel"; then
        mark='○'; description='未开启'
    elif [ "$channel" = telegram ] && ! jq -e "$TELEGRAM_IDS_JQ telegram_ready" "$CONFIG_FILE" >/dev/null; then
        color=$YELLOW; mark='▲'; description='未填写 Bot Token 或接收者'
    elif [ "$channel" != telegram ] && ! webhook_has_url "$channel"; then
        color=$YELLOW; mark='▲'; description='未设置有效地址'
    else
        color=$GREEN; mark='●'; description=$(channel_summary "$channel")
    fi
    printf '  %b%s%b  %b%s%b %s\n' "$DIM" "$(ui_pad "$(notification_channel_name "$channel")" 8)" "$NC" \
        "$color" "$mark" "$NC" "$(ui_truncate "$description" "$(( $(ui_columns) - 14 ))")"
}

manage_notifications() {
    local choice alerts channel
    while true; do
        ui_title "通知管理"
        for channel in "${NOTIFICATION_CHANNELS[@]}"; do ui_notification_summary "$channel"; done
        ui_kv "推送范围" "$(ui_wrap "$(notify_scope_summary)" 12)"
        if [ "$(cfg '.notifications.quota_alerts.enabled != false')" = true ]; then
            alerts="已开启（选这项关闭）"
        else
            alerts="已关闭（选这项开启）"
        fi
        echo
        ui_option 1 "Telegram 设置"
        ui_option 2 "企业微信设置"
        ui_option 3 "选择推送的监控项"
        ui_option 4 "查看通知日志"
        ui_option 5 "配额提前告警：${alerts}"
        ui_option 6 '飞书设置'
        ui_option 7 '钉钉设置'
        ui_option 8 '通用 Webhook 设置'
        ui_rule
        ui_option 0 "返回"
        ui_prompt 8 choice || return 0
        case "$choice" in
            1) manage_notification_channel telegram ;;
            2) manage_notification_channel wecom ;;
            3) menu_notify_monitors ;;
            4) ui_title "通知日志" "最近 40 条"
               tail -n 40 "$NOTIFY_LOG_FILE" 2>/dev/null || echo "  暂无日志"
               pause ;;
            5) config_update '.notifications.quota_alerts.enabled = (.notifications.quota_alerts.enabled == false)' ;;
            6) manage_notification_channel feishu ;;
            7) manage_notification_channel dingtalk ;;
            8) manage_notification_channel webhook ;;
            0|"") return 0 ;;
            *) ui_menu_number_error 8 ;;
        esac
    done
}
