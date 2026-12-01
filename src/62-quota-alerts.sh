# ── 配额提前告警 ────────────────────────────────────────────────────
readonly QUOTA_ALERT_PERIOD_JQ='def quota_alert_period: {created_at, last_reset_date: .reset_policy.last_reset_date};'

# 调用方持有 Dog 锁。有符合条件的监控项时输出待发事件数组，未跨过档位则为 []。
quota_alert_events() {
    local only_id="${1:-}" only_channel="${2:-}" only_level="${3:-}"
    local options monitors values today monitor limit bytes percent
    options=$(jq -c --arg c "$only_channel" --arg t "$only_level" '
        (.notifications // {}) as $n |
        {enabled: ($n.quota_alerts.enabled != false),
         channels: (["telegram", "wecom"] | map(select(($c == "" or . == $c) and $n[.].enabled == true))),
         thresholds: (($n.quota_alerts.thresholds // [80, 90]) | sort |
                      map(select($t == "" or tostring == $t)))}' "$CONFIG_FILE") || return 1
    jq -e '.enabled and (.channels | length > 0) and (.thresholds | length > 0)' <<< "$options" >/dev/null || return 0
    today=$(get_current_date) || return 1
    monitors=$(jq -c --arg id "$only_id" --arg today "$today" '
        .monitors | to_entries[] | select($id == "" or .key == $id) |
        select(.value | .notify != false and .quota.enabled == true and
               (.quota.monthly_limit // "unlimited") != "unlimited" and
               ((.expiry_date // "") == "" or .expiry_date > $today))' "$CONFIG_FILE") || return 1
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
            $m.key as $id |
            ($m.value | quota_alert_period) as $cycle |
            .notifications.quota_alerts.state[$id] as $record |
            $opts.thresholds[] | select(. <= $percent) | tostring as $level |
            $opts.channels[] as $channel |
            select($record.period != $cycle or $record.sent[$channel][$level] == null) |
            {id:$id, channel:$channel, level:$level, percent:$percent, limit:$limit,
             period:$cycle, label:($m.value | monitor_label)}' \
            --argjson m "$monitor" --argjson opts "$options" --argjson percent "$percent" --arg limit "$limit" \
            "$CONFIG_FILE" || return 1
    done <<< "$monitors" | jq -cs '.'
}

readonly QUOTA_ALERT_RECORD_JQ='
    def record($event; $claim):
        .[$event.id] |= (
            if .period == $event.period then . else {period:$event.period, sent:{}} end |
            .sent[$event.channel][$event.level] = $claim
        );'

# 发送前重新在锁内检查计数、周期和档位，防止并发 tick 重复认领或发送重置前的读数。
quota_alert_claim() {
    local id="$1" channel="$2" level="$3" claim="$4" event
    event=$(quota_alert_events "$id" "$channel" "$level" | jq -c '.[0] // empty') || return 1
    [ -n "$event" ] || return 0
    config_update "$QUOTA_ALERT_RECORD_JQ"'
        .notifications.quota_alerts.state |= record($event; $claim)' \
        --argjson event "$event" --arg claim "$claim" || return 1
    printf '%s\n' "$event"
}

quota_alerts_tick() {
    local pending event id channel level claim percent limit label report failed=0
    pending=$(with_dog_lock quota_alert_scan_locked | jq -c '.[]') || return 1
    [ -n "$pending" ] || return 0
    claim="$BASHPID:$(date -u +%s)"
    while IFS= read -r event; do
        read -r id channel level < <(jq -r '[.id, .channel, .level] | join(" ")' <<< "$event") || return 1
        if ! event=$(with_dog_lock quota_alert_claim "$id" "$channel" "$level" "$claim"); then
            failed=1; continue
        fi
        [ -n "$event" ] || continue
        read -r percent limit < <(jq -r '[.percent, .limit] | join(" ")' <<< "$event") || return 1
        label=$(jq -r '.label' <<< "$event") || return 1
        report=$(printf '配额提前告警：已达 %s%%\n服务器：%s\n监控项：%s %s\n本周期已使用 %s%%，配额 %s' \
            "$level" "$(channel_server_name "$channel")" "$id" "$label" "$percent" "$limit")
        # curl 可能重试。网络调用不持有 Dog 锁。
        if ! "${channel}_send" "$report"; then
            failed=1
            # 只撤自己的档位，保留成功渠道以及重置后其他进程认领的新档位。
            if ! config_update '
                ["notifications","quota_alerts","state",$id,"sent",$channel,$level] as $path |
                if getpath($path) == $claim then delpaths([$path]) else . end' \
                --arg id "$id" --arg channel "$channel" --arg level "$level" --arg claim "$claim"; then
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
        .notifications.quota_alerts.state = (reduce $events[] as $event ({}; record($event; true)))' \
        --argjson events "$1"
}

# 后置维护读取恢复后的档位；没有可推送的项也标为初始化完成。
quota_alert_initialize_locked() {
    local pending
    if quota_alert_has_state; then return 0; fi
    pending=$(quota_alert_events) || return 1
    quota_alert_seed_locked "${pending:-[]}"
}

# 若旧 cron 先于 post-update 运行，仅初始化存在可推送的项，不发送历史档位。
quota_alert_scan_locked() {
    local pending
    pending=$(quota_alert_events) || return 1
    if quota_alert_has_state; then
        printf '%s\n' "$pending"
    elif [ -n "$pending" ]; then
        quota_alert_seed_locked "$pending"
    fi
}
