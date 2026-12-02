# 下面三个 PORT_TRAFFIC_DOG_MACHINE_* 读路径覆盖只供测试夹具使用；绝不写入这些路径。
list_machine_interfaces() {
    # 只取有 device 链接的真物理网卡。隧道、网桥、veth、lo、ifb 不参与，避免重复计数。
    local path iface
    for path in "${PORT_TRAFFIC_DOG_MACHINE_SYS_NET_DIR:-/sys/class/net}"/*; do
        [ -e "$path/device" ] || continue
        iface=${path##*/}
        printf '%s\n' "$iface"
    done
}

# 输出“当前周期起点 下次重置日”；重置当天属于新周期，小月按月末。
machine_period_dates() {
    local day="$1" today="$2" year month candidate next from
    validate_day_1_31 "$day" && is_valid_date "$today" || return 1
    day=$((10#$day))
    read -r year month _ <<< "$(date_parts "$today")"
    candidate=$(format_date "$year" "$month" "$(clamp_day_to_month "$year" "$month" "$day")") || return 1
    if date_lt "$today" "$candidate"; then
        read -r year month <<< "$(normalize_year_month "$year" "$((month - 1))")"
        candidate=$(format_date "$year" "$month" "$(clamp_day_to_month "$year" "$month" "$day")") || return 1
    fi
    from=$(add_days_to_date "$today" 1) || return 1
    next=$(calculate_monthly_next_date "$day" "$from") || return 1
    printf '%s %s\n' "$candidate" "$next"
}

machine_reset_day() {
    local day
    day=$(cfg '.global.machine_reset_day // 1' 2>/dev/null) || day=1
    validate_day_1_31 "$day" || day=1
    printf '%s\n' "$((10#$day))"
}

machine_keep_days() {
    local days
    days=$(stats_retention_days) || return 1
    [ "$days" -ge 31 ] || days=31
    printf '%s\n' "$days"
}

# 采集与展示共用结构校验；缺失基准仍可作为首次采集处理。
machine_read_data() {
    jq -ces '
        def bytes_ok: type == "number" and . >= 0 and floor == .;
        def iface_ok: type == "object" and (.rx_bytes | bytes_ok) and (.tx_bytes | bytes_ok);
        def raw_ok: type == "object" and (.boot_id | type) == "string" and
          (.ifaces | type) == "object" and all(.ifaces[]; iface_ok);
        select(length == 1) | .[0] |
        select(type == "object" and (.daily == null or
          ((.daily | type) == "object" and all(.daily[];
            type == "object" and (.rx | bytes_ok) and (.tx | bytes_ok)))) and
          ((has("lifetime_raw") | not) or (.lifetime_raw | raw_ok)))' "$MACHINE_TRAFFIC_FILE" 2>/dev/null
}

# 只读快照；旧 monthly 完全不参与计算，无文件时返回 null。
machine_traffic_json() {
    [ -f "$MACHINE_TRAFFIC_FILE" ] || { printf 'null\n'; return 0; }
    local data today day keep start next
    data=$(machine_read_data) || { printf 'null\n'; return 0; }
    today=$(get_current_date) || return 1
    day=$(machine_reset_day) || return 1
    keep=$(machine_keep_days) || return 1
    read -r start next <<< "$(machine_period_dates "$day" "$today")"
    [ -n "$start" ] && [ -n "$next" ] || return 1
    jq -cn --argjson data "$data" --arg start "$start" --arg next "$next" --argjson day "$day" --argjson keep "$keep" '
        ($data.daily // {}) as $daily | ($daily | keys | min // null) as $earliest |
        [$daily | to_entries[] | select(.key >= $start) | .value] as $values |
        {period_start:$start, next_reset:$next, reset_day:$day, keep_days:$keep,
         rx:($values | map(.rx) | add // 0), tx:($values | map(.tx) | add // 0),
         complete:($earliest != null and $earliest <= $start), earliest:$earliest}'
}

# 子 shell 持有独立网卡锁，失败也会释放；成功写入才推进下一次采样基准。
collect_machine_traffic() (
    local interfaces=()
    mapfile -t interfaces < <(list_machine_interfaces)
    [ "${#interfaces[@]}" -gt 0 ] || return 0

    mkdir -p "$CONFIG_DIR" 2>/dev/null || return 1
    exec 6>"$CONFIG_DIR/.machine_traffic.lock" 2>/dev/null || return 1
    flock -n 6 2>/dev/null || return 0

    local current_boot_id now today cutoff keep data='{}' first_run=false
    current_boot_id=$(cat "${PORT_TRAFFIC_DOG_MACHINE_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}" 2>/dev/null || echo unknown)
    now=$(date +%s) || return 1
    today=$(get_current_date) || return 1
    keep=$(machine_keep_days) || return 1
    cutoff=$(add_days_to_date "$today" "-$keep") || return 1
    if [ -f "$MACHINE_TRAFFIC_FILE" ]; then
        if ! data=$(machine_read_data); then
            # 坏文件留副本后重新建基准，避免每分钟解析失败而永久停采。
            local corrupt_copy
            corrupt_copy=$(mktemp "$MACHINE_TRAFFIC_FILE.corrupt.$(date +%Y%m%d%H%M%S).XXXXXX") || return 1
            cp "$MACHINE_TRAFFIC_FILE" "$corrupt_copy" 2>/dev/null || return 1
            log_notification "machine_traffic.json 无法解析，已保留副本 $corrupt_copy 并从新基准继续"
            data='{}'
        fi
    fi
    # 2.2 升级、首次安装或缺少基准时只刷新基准，不迁移 monthly。
    # 已有 daily={} 且有有效基准时仍按正常增量处理，不能丢掉这轮流量。
    if jq -e '.daily == null or .lifetime_raw == null or .lifetime_raw.boot_id == ""' <<< "$data" >/dev/null; then first_run=true; fi

    local last_boot_id new_data="$data" samples=0
    last_boot_id=$(jq -r '.lifetime_raw.boot_id // ""' <<< "$data") || return 1
    local iface line rx tx last_rx last_tx known_iface delta_rx delta_tx
    for iface in "${interfaces[@]}"; do
        line=$(awk -v dev="${iface}:" '$1 == dev {print $2" "$10; exit}' "${PORT_TRAFFIC_DOG_MACHINE_PROC_NET_DEV:-/proc/net/dev}" 2>/dev/null) || return 1
        [ -n "$line" ] || continue
        rx=${line%% *}; tx=${line##* }
        [[ "$rx" =~ ^[0-9]+$ ]] && [[ "$tx" =~ ^[0-9]+$ ]] || continue
        last_rx=$(jq -r --arg i "$iface" '.lifetime_raw.ifaces[$i].rx_bytes // 0' <<< "$new_data") || return 1
        last_tx=$(jq -r --arg i "$iface" '.lifetime_raw.ifaces[$i].tx_bytes // 0' <<< "$new_data") || return 1
        known_iface=$(jq -r --arg i "$iface" '.lifetime_raw.ifaces[$i] != null' <<< "$new_data") || return 1
        [[ "$last_rx" =~ ^[0-9]+$ ]] || last_rx=0
        [[ "$last_tx" =~ ^[0-9]+$ ]] || last_tx=0
        if [ "$first_run" = true ]; then
            delta_rx=0; delta_tx=0
        elif [ -n "$last_boot_id" ] && [ "$last_boot_id" != "$current_boot_id" ]; then
            delta_rx=$rx; delta_tx=$tx
        elif [ "$last_boot_id" = "$current_boot_id" ] && [ "$known_iface" = false ]; then
            # 同次开机新发现的网卡先记基准，不把发现前的累计量灌入今天。
            delta_rx=0; delta_tx=0
        elif [ "$rx" -lt "$last_rx" ] || [ "$tx" -lt "$last_tx" ]; then
            delta_rx=$rx; delta_tx=$tx
        else
            delta_rx=$((rx - last_rx)); delta_tx=$((tx - last_tx))
        fi
        new_data=$(jq -c --arg i "$iface" --arg today "$today" --argjson lrx "$rx" --argjson ltx "$tx" \
            --argjson drx "$delta_rx" --argjson dtx "$delta_tx" '
            .lifetime_raw.ifaces[$i] = {rx_bytes:$lrx, tx_bytes:$ltx} |
            .daily[$today].rx = ((.daily[$today].rx // 0) + $drx) |
            .daily[$today].tx = ((.daily[$today].tx // 0) + $dtx)' <<< "$new_data") || return 1
        samples=$((samples + 1))
    done
    [ "$samples" -gt 0 ] || return 0
    new_data=$(jq -c --arg boot "$current_boot_id" --argjson now "$now" --arg cutoff "$cutoff" '
        .lifetime_raw.boot_id = $boot | .lifetime_raw.updated_at = $now |
        .daily |= with_entries(select(.key >= $cutoff))' <<< "$new_data") || return 1
    printf '%s\n' "$new_data" | atomic_write "$MACHINE_TRAFFIC_FILE" 600
)

machine_traffic_summary() {
    local data rx tx
    data=$(machine_traffic_json) || return 1
    [ "$data" != null ] || return 0
    read -r rx tx <<< "$(jq -r '[.rx,.tx] | map(tostring) | join(" ")' <<< "$data")"
    printf '入 %s / 出 %s' "$(format_bytes "$rx")" "$(format_bytes "$tx")"
}
