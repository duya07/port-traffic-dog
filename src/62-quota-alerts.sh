# ── 配额提前告警 ────────────────────────────────────────────────────
readonly QUOTA_ALERT_PERIOD_JQ='def quota_alert_period: {created_at, last_reset_date: .reset_policy.last_reset_date};'
readonly TELEGRAM_ALERT_MIGRATION_JQ='
    def expand_telegram($ids):
        if (.notifications.quota_alerts.state | type) == "object" then
            .notifications.quota_alerts.state |= with_entries(
                if ((try .value.sent.telegram catch null) | type) == "object" then
                    .value.sent.telegram |= map_values(
                        if type == "object" then .
                        else . as $value | reduce $ids[] as $id ({}; .[$id]=$value) end)
                else . end)
        else . end;'

# 调用方持有 Dog 锁。all_reached 只用于新增接收者的当前档位登记。
quota_alert_events() {
    local only_id="${1:-}" only_channel="${2:-}" only_level="${3:-}" only_recipient="${4:-}" all_reached="${5:-false}" recipients="${6:-null}"
    local options monitors values today monitor limit bytes percent
    # 已开启但凭据为空的渠道按未配置处理：不认领、不计失败，避免每轮定时任务重试；自检单独报错。
    options=$(jq -c "$TELEGRAM_IDS_JQ$WEBHOOK_URL_JQ"'
        . as $root | (.notifications // {}) as $n |
        def ready: if . == "telegram"
            then (($n.telegram.bot_token // "") | tostring | length > 0) and ($root | telegram_ids | length > 0)
            else . as $channel | $n[$channel].webhook_url | webhook_url_ok($channel) end;
        {enabled: ($all or $n.quota_alerts.enabled != false),
         channels: (if $all then ["telegram"] else
             $channels | split(" ") | map(select(($c == "" or . == $c) and $n[.].enabled == true and ready)) end),
         recipients: (if $ids == null then telegram_ids else $ids end),
         thresholds: (($n.quota_alerts.thresholds // [80,90]) | sort | map(select($t == "" or tostring == $t)))}' \
        --arg c "$only_channel" --arg t "$only_level" --arg channels "${NOTIFICATION_CHANNELS[*]}" \
        --argjson all "$all_reached" --argjson ids "$recipients" "$CONFIG_FILE") || return 1
    jq -e '.enabled and (.channels | length > 0) and (.thresholds | length > 0)' <<< "$options" >/dev/null || return 0
    today=$(get_current_date) || return 1
    monitors=$(jq -c --arg id "$only_id" --arg today "$today" '
        .monitors | to_entries[] | select($id == "" or .key == $id) |
        select(.value | .quota.enabled == true and (.quota.monthly_limit // "unlimited") != "unlimited" and
               .notify != false and ((.expiry_date // "") == "" or .expiry_date > $today))' "$CONFIG_FILE") || return 1
    [ -n "$monitors" ] || return 0
    values=$(nft_read_values_checked) || return 1
    while IFS= read -r monitor; do
        limit=$(jq -r '.value.quota.monthly_limit' <<< "$monitor") || return 1
        bytes=$(parse_size_to_bytes "$limit") || return 1
        [ "$bytes" -gt 0 ] || continue
        percent=$(jq -nr --argjson v "$values" --argjson m "$monitor" --argjson b "$bytes" '
            $v[$m.key] as $r | ($r.in + $r.out) *
            (if $m.value.billing_mode == "single" then 1 else 2 end) * 100 / $b | floor') || return 1
        jq -c "$MONITOR_LABEL_JQ$QUOTA_ALERT_PERIOD_JQ"'
            $m.key as $id | ($m.value | quota_alert_period) as $cycle |
            .notifications.quota_alerts.state[$id] as $record |
            $opts.thresholds[] | select(. <= $percent) | tostring as $level |
            $opts.channels[] as $channel |
            (if $channel == "telegram" then $opts.recipients[] else "" end) as $recipient |
            select($only == "" or $recipient == $only) |
            ($record.sent[$channel][$level] | if $channel == "telegram" and type == "object" then .[$recipient] else . end) as $sent |
            select($all or $record.period != $cycle or $sent == null) |
            {id:$id, channel:$channel, recipient:$recipient, level:$level, percent:$percent, limit:$limit,
             period:$cycle, label:($m.value | monitor_label)}' \
            --argjson m "$monitor" --argjson opts "$options" --argjson percent "$percent" --arg limit "$limit" \
            --arg only "$only_recipient" --argjson all "$all_reached" "$CONFIG_FILE" || return 1
    done <<< "$monitors" | jq -cs '.'
}

readonly QUOTA_ALERT_RECORD_JQ='
    def record($event; $claim):
        .[$event.id] |= (
            if .period == $event.period then . else {period:$event.period, sent:{}} end |
            if $event.channel == "telegram" then
                .sent.telegram[$event.level] |= (if type == "object" then . else {} end) |
                .sent.telegram[$event.level][$event.recipient]=$claim
            else .sent[$event.channel][$event.level]=$claim end
        );'

quota_alert_expand_telegram_locked() {
    local ids
    ids=$(telegram_chat_ids_json) || return 1
    config_update "$TELEGRAM_ALERT_MIGRATION_JQ expand_telegram(\$ids)" --argjson ids "$ids"
}

# 发送前重查计数、周期和指定接收者，避免并发 tick 重复认领。
quota_alert_claim() {
    local id="$1" channel="$2" level="$3" claim="$4" recipient="${5:-}" event
    event=$(quota_alert_events "$id" "$channel" "$level" "$recipient" | jq -c '.[0] // empty') || return 1
    [ -n "$event" ] || return 0
    config_update "$QUOTA_ALERT_RECORD_JQ"'
        .notifications.quota_alerts.state |= record($event; $claim)' \
        --argjson event "$event" --arg claim "$claim" || return 1
    printf '%s\n' "$event"
}

quota_alerts_tick() {
    local pending event id channel level recipient claim percent limit label report failed=0
    pending=$(with_dog_lock quota_alert_scan_locked | jq -c '.[]') || return 1
    [ -n "$pending" ] || return 0
    claim="$BASHPID:$(date -u +%s)"
    while IFS= read -r event; do
        read -r id channel level recipient < <(jq -r '[.id, .channel, .level, .recipient] | join(" ")' <<< "$event") || return 1
        if ! event=$(with_dog_lock quota_alert_claim "$id" "$channel" "$level" "$claim" "$recipient"); then failed=1; continue; fi
        [ -n "$event" ] || continue
        read -r percent limit < <(jq -r '[.percent, .limit] | join(" ")' <<< "$event") || return 1
        label=$(jq -r '.label' <<< "$event") || return 1
        report=$(printf '配额提前告警：已达 %s%%\n服务器：%s\n监控项：%s %s\n本周期已使用 %s%%，配额 %s' \
            "$level" "$(channel_server_name "$channel")" "$id" "$label" "$percent" "$limit")
        # 网络调用不占用 Dog 锁。失败只撤自己的接收者槽，迁群后使用新槽。
        local rc=0 path
        if [ "$channel" = telegram ]; then
            TELEGRAM_DELIVERY_CHAT=$recipient
            telegram_send "$report" "$recipient" || rc=1
            path=$(jq -cn --arg id "$id" --arg level "$level" --arg chat "$TELEGRAM_DELIVERY_CHAT" \
                '["notifications","quota_alerts","state",$id,"sent","telegram",$level,$chat]') || return 1
        else
            local severity=warning
            [ "$level" -lt 90 ] || severity=critical
            webhook_send "$channel" "$report" quota_warning "$severity" "配额提前告警 ${level}%" || rc=1
            path=$(jq -cn --arg id "$id" --arg c "$channel" --arg level "$level" \
                '["notifications","quota_alerts","state",$id,"sent",$c,$level]') || return 1
        fi
        if [ "$rc" -ne 0 ]; then
            failed=1
            if ! config_update 'if getpath($path) == $claim then delpaths([$path]) else . end' --argjson path "$path" --arg claim "$claim"; then
                log_notification "配额提前告警失败后无法撤回档位（$id $channel ${level}%）"
            fi
        fi
    done <<< "$pending"
    return "$failed"
}

quota_alert_has_state() {
    jq -e '(.notifications.quota_alerts.state | type) == "object"' "$CONFIG_FILE" >/dev/null
}

quota_alert_seed_locked() {
    config_update "$QUOTA_ALERT_RECORD_JQ"'
        .notifications.quota_alerts.state = (reduce $events[] as $event ({}; record($event; true)))' --argjson events "$1"
}

quota_alert_initialize_locked() {
    local pending
    quota_alert_expand_telegram_locked || return 1
    if quota_alert_has_state; then return 0; fi
    pending=$(quota_alert_events) || return 1
    quota_alert_seed_locked "${pending:-[]}"
}

quota_alert_scan_locked() {
    local pending
    quota_alert_expand_telegram_locked || return 1
    pending=$(quota_alert_events) || return 1
    if quota_alert_has_state; then printf '%s\n' "$pending"
    elif [ -n "$pending" ]; then quota_alert_seed_locked "$pending"; fi
}
