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
    [ "$days" -le 3650 ] || days=3650
    printf '%s\n' "$days"
}

# 采集与展示共用结构校验；缺失基准仍可作为首次采集处理。
machine_read_data() {
    jq -ces '
        def bytes_ok: type == "number" and . >= 0 and floor == .;
        def date_key_ok:
          if length == 10 and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$") then
            (.[0:4] | tonumber) as $yr | (.[5:7] | tonumber) as $mo | (.[8:10] | tonumber) as $dy |
            if $mo < 1 or $mo > 12 then false else
              [31,(if ($yr % 400 == 0 or ($yr % 4 == 0 and $yr % 100 != 0)) then 29 else 28 end),31,30,31,30,31,31,30,31,30,31][$mo - 1] as $days |
              $dy >= 1 and $dy <= $days
            end
          else false end;
        def iface_ok: type == "object" and (.rx_bytes | bytes_ok) and (.tx_bytes | bytes_ok);
        def raw_ok: type == "object" and (.boot_id | type) == "string" and
          (.ifaces | type) == "object" and all(.ifaces[]; iface_ok);
        select(length == 1) | .[0] |
        select(type == "object" and (.daily == null or
          ((.daily | type) == "object" and all(.daily | to_entries[]; (.key | date_key_ok) and
                (.value | type == "object" and (.rx | bytes_ok) and (.tx | bytes_ok))))) and
          ((has("lifetime_raw") | not) or (.lifetime_raw | raw_ok)))' "$MACHINE_TRAFFIC_FILE" 2>/dev/null
}

machine_validate_options() {
    local day="${1:-}" keep="${2:-}"
    if [ -n "$day" ]; then
        validate_day_1_31 "$day" || { printf '网卡重置日必须是 1-31 的整数\n' >&2; return 2; }
    fi
    if [ -n "$keep" ]; then
        [[ "$keep" =~ ^[0-9]+$ ]] && [ "$keep" -ge 31 ] && [ "$keep" -le 3650 ] || {
            printf '网卡记录保存天数必须是 31-3650 的整数\n' >&2; return 2;
        }
    fi
}

machine_set_config() {
    local day="${1:-}" keep="${2:-}"
    machine_validate_options "$day" "$keep" || return "$?"
    [ -n "$day$keep" ] || return 0
    [ -f "$CONFIG_FILE" ] || { printf '尚未初始化，请先运行 dog 完成安装或迁移\n' >&2; return 1; }
    [ -z "$day" ] || day=$((10#$day))
    [ -z "$keep" ] || keep=$((10#$keep))
    config_update '
        (if $day != null then .global.machine_reset_day=$day else . end) |
        (if $keep != null then .global.data_retention_days=$keep else . end)' \
        --argjson day "${day:-null}" --argjson keep "${keep:-null}" || return 1
    if [ -n "$day" ] && [ "$day" -ge 29 ]; then
        printf '小月没有这一天，会在当月最后一天结算\n' >&2
    fi
}

# 只读快照；旧 monthly 不参与计算。不可用时仍给出配置周期，字节为 null。
machine_traffic_json() {
    local data=null today day keep start next
    today=$(get_current_date) || return 1
    day=$(machine_reset_day) || return 1
    keep=$(machine_keep_days) || return 1
    read -r start next <<< "$(machine_period_dates "$day" "$today")"
    [ -n "$start" ] && [ -n "$next" ] || return 1
    if [ -f "$MACHINE_TRAFFIC_FILE" ]; then
        data=$(machine_read_data | jq -ce 'select((.daily | type) == "object")') || data=null
    fi
    jq -cn --argjson data "$data" --arg start "$start" --arg next "$next" --argjson day "$day" --argjson keep "$keep" '
        {period_start:$start, next_reset:$next, reset_day:$day, keep_days:$keep} as $period |
        if $data == null then
          $period + {available:false, rx:null, tx:null, complete:false, earliest:null}
        else
          $data.daily as $daily | ($daily | keys | min // null) as $earliest |
          [$daily | to_entries[] | select(.key >= $start) | .value] as $values |
          $period + {available:true,
            rx:($values | map(.rx) | add // 0), tx:($values | map(.tx) | add // 0),
            complete:($earliest != null and $earliest <= $start), earliest:$earliest}
        end'
}

machine_print_status() {
    local data="$1" start next day keep rx tx earliest
    read -r start next day keep <<< "$(jq -r '[.period_start,.next_reset,.reset_day,.keep_days] | map(tostring) | join(" ")' <<< "$data")"
    printf '本机网卡\n当前周期：%s 起，下次重置 %s\n重置日：每月 %s 日\n保存天数：%s 天\n' "$start" "$next" "$day" "$keep"
    printf '新保存天数同时应用于监控项日统计。\n'
    if [ "$(jq -r '.available' <<< "$data")" != true ]; then
        printf '入/出：尚无可用记录\n记录起点：暂无\n'
        return 0
    fi
    read -r rx tx earliest <<< "$(jq -r '[.rx,.tx,(.earliest // "暂无")] | map(tostring) | join(" ")' <<< "$data")"
    printf '入站：%s\n出站：%s\n记录起点：%s\n' "$(format_bytes "$rx")" "$(format_bytes "$tx")" "$earliest"
    if [ "$(jq -r '.complete' <<< "$data")" != true ] && [ "$earliest" != 暂无 ]; then
        printf '记录不完整，自 %s 起有记录\n' "$earliest"
    fi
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
    [ "$(jq -r '.available' <<< "$data")" = true ] || { printf '暂无数据'; return 0; }
    read -r rx tx <<< "$(jq -r '[.rx,.tx] | map(tostring) | join(" ")' <<< "$data")"
    printf '入 %s / 出 %s' "$(format_bytes "$rx")" "$(format_bytes "$tx")"
}
