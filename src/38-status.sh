# ── 只读、机器可读的状态快照 ───────────────────────────────────────
# 不调用 ensure_config / monitor_next_reset；缺失日期只计算，不落盘。
status_monitor_period() {
    local monitor="$1" today="$2" type day every anchor start next created month from end=""
    read -r type day every anchor start next created month < <(jq -r '
        [.reset_policy.type // "none", .reset_policy.day // 0, .reset_policy.every // 1,
         .reset_policy.anchor_date // "", .reset_policy.last_reset_date // "",
         .reset_policy.next_reset_date // "", (.created_at // "")[0:10], .reset_policy.month // 1] |
        map(if . == "" then "-" else tostring end) | join(" ")' <<< "$monitor")
    is_valid_date "$created" || created="$today"
    if ! is_valid_date "$start"; then
        start="$anchor"
        is_valid_date "$start" && date_le "$start" "$today" || start="$created"
    fi
    if [ "$type" != none ] && ! is_valid_date "$next"; then
        from=$(add_days_to_date "$today" 1) || return 1
        is_valid_date "$anchor" || anchor="$created"
        case "$type" in
            monthly)
                [ "$day" -gt 0 ] || day=1
                next=$(calculate_monthly_next_date "$day" "$from") || return 1 ;;
            interval_days)
                next=$(calculate_interval_days_next_date "$anchor" "$every" "$from") || return 1 ;;
            interval_months)
                [ "$day" -gt 0 ] || day=$((10#${anchor:8:2}))
                next=$(calculate_interval_months_next_date "$anchor" "$every" "$day" "$from") || return 1 ;;
            yearly)
                [ "$day" -gt 0 ] || day=1
                next=$(calculate_yearly_next_date "$month" "$day" "$from") || return 1 ;;
            fixed_date) next=$(jq -r '.reset_policy.date // ""' <<< "$monitor") ;;
        esac
    fi
    if [ "$type" != none ] && is_valid_date "$next"; then
        end=$(add_days_to_date "$next" -1) || return 1
        date_lt "$end" "$start" && end="$next"
        date_lt "$end" "$start" && end=""
    fi
    jq -cn --arg start "$start" --arg period_end "$end" '{start:$start, end:(if $period_end == "" then null else $period_end end)}'
}

cli_status_json() {
    local config errors rt=null table=false drift=null cron=null today now rows='[]' id monitor period quota limit row
    local current desired actual machine
    config=$(jq -ce '.' "$CONFIG_FILE" 2>/dev/null) || { printf '无法读取有效配置：%s\n' "$CONFIG_FILE" >&2; return 1; }
    errors=$(jq -c "$CONFIG_VALIDATOR_JQ" <<< "$config" 2>/dev/null) || errors='["配置校验失败"]'
    if [ "$errors" != '[]' ]; then
        printf '无法生成状态：配置无效\n' >&2
        return 1
    fi
    today=$(get_current_date) || return 1
    now=$(beijing_date '+%Y-%m-%dT%H:%M:%S%:z') || return 1
    rt=$(nft_runtime_json 2>/dev/null) || rt=null
    if [ "$rt" != null ]; then
        table=true; drift=true
        if nft_runtime_drift "$rt" >/dev/null 2>&1; then drift=false; fi
    fi
    if current=$(read_root_crontab 2>/dev/null); then
        desired=$(desired_dog_cron_lines) || return 1
        actual=$(printf '%s\n' "$current" | grep -F "$DOG_CRON_TAG" || true)
        cron=false
        [ "$actual" != "$desired" ] || cron=true
    fi
    while IFS= read -r id; do
        monitor=$(jq -c --arg id "$id" '.monitors[$id]' <<< "$config") || return 1
        period=$(status_monitor_period "$monitor" "$today") || { printf '无法计算监控项 %s 的周期\n' "$id" >&2; return 1; }
        quota=null
        if jq -e '.quota.enabled == true and .quota.monthly_limit != "unlimited"' <<< "$monitor" >/dev/null; then
            limit=$(jq -r '.quota.monthly_limit' <<< "$monitor") || return 1
            quota=$(parse_size_to_bytes "$limit") || return 1
            [ "$quota" -gt 0 ] || quota=null
        fi
        row=$(jq -cn --arg id "$id" --arg today "$today" --argjson m "$monitor" --argjson rt "$rt" \
            --argjson period "$period" --argjson quota "$quota" '
            def count($name): $rt.counters[$name] | if type == "number" and . >= 0 then floor else null end;
            count("ptd_" + $id + "_in") as $in | count("ptd_" + $id + "_out") as $out |
            (if $in == null or $out == null then null
             else ($in + $out) * (if $m.billing_mode == "single" then 1 else 2 end) end) as $used |
            (if $quota == null or $used == null then null else ($used * 100 / $quota | floor) end) as $pct |
            {id:$id, ports:$m.ports, remark:($m.remark // ""), billing_mode:$m.billing_mode,
             in_bytes:$in, out_bytes:$out, used_bytes:$used, quota_bytes:$quota, used_percent:$pct,
             period_start:$period.start, period_end:$period.end, expiry_date:($m.expiry_date // ""),
             bandwidth_limit:($m.bandwidth_limit // {enabled:false,rate:"unlimited"}), notify:($m.notify != false),
             state:(if ($m.expiry_date // "") != "" and $m.expiry_date <= $today then "expired"
                    elif $used == null then "unknown"
                    elif $pct != null and $pct >= 100 then "over"
                    elif $pct != null and $pct >= 80 then "warn" else "ok" end)}') || return 1
        rows=$(jq -cn --argjson rows "$rows" --argjson row "$row" '$rows + [$row]') || return 1
    done < <(jq -r '.monitors | keys | sort_by(ltrimstr("m") | tonumber)[]' <<< "$config")
    machine=$(machine_traffic_json) || return 1
    jq -cn --arg version "$SCRIPT_VERSION" --arg generated "$now" --argjson monitors "$rows" \
        --argjson table "$table" --argjson drift "$drift" --argjson cron "$cron" --argjson machine "$machine" \
        '{schema:1,version:$version,generated_at:$generated,monitors:$monitors,machine:$machine,
          health:{nft_table:$table,nft_drift:$drift,cron_in_sync:$cron}}'
}
