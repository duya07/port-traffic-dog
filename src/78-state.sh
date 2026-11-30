# ── 更新与迁移的共同恢复点 ────────────────────────────────────────
# 只在持有 Dog 锁时调用；目录须新建，避免把两次操作的备份混在一起。
# 新增状态文件时，备份与恢复必须共用这份白名单。
readonly DOG_STATE_FILES=(config.json traffic_data.json traffic_stats.json reset_history.json reset_history.log tc-interop.json machine_traffic.json)

backup_dog_state() {
    local dir="$1" name tables
    mkdir -p "$dir" && chmod 700 "$dir" || return 1
    for name in "${DOG_STATE_FILES[@]}"; do
        if [ -f "$CONFIG_DIR/$name" ]; then cp -p "$CONFIG_DIR/$name" "$dir/$name" || return 1; fi
    done
    if [ -d "$CONFIG_DIR/notifications" ]; then cp -rp "$CONFIG_DIR/notifications" "$dir/notifications" || return 1; fi
    # 读取失败不留下可供回滚使用的空文件；无法区分权限错误时停止变更。
    if ! read_root_crontab > "$dir/crontab.txt"; then rm -f "$dir/crontab.txt"; return 1; fi
    if ! nft list table "$NFT_FAMILY" "$NFT_TABLE" > "$dir/nft-table.nft" 2>/dev/null; then
        rm -f "$dir/nft-table.nft"
        tables=$(nft -j list tables 2>/dev/null) || return 1
        jq -e --arg f "$NFT_FAMILY" --arg n "$NFT_TABLE" '
            [.nftables[] | .table? // empty | select(.family == $f and .name == $n)] | length == 0
        ' <<< "$tables" >/dev/null || return 1
    elif [ ! -s "$dir/nft-table.nft" ]; then
        return 1
    fi
    printf 'complete\n' > "$dir/state-complete"
}

restore_dog_state() {
    local dir="$1" name rc=0
    [ -f "$dir/state-complete" ] || return 1
    for name in "${DOG_STATE_FILES[@]}"; do
        if [ -f "$dir/$name" ]; then cp -p "$dir/$name" "$CONFIG_DIR/$name" || rc=1
        else rm -f "$CONFIG_DIR/$name" || rc=1
        fi
    done
    rm -rf "$CONFIG_DIR/notifications" || rc=1
    if [ -d "$dir/notifications" ]; then cp -rp "$dir/notifications" "$CONFIG_DIR/notifications" || rc=1; fi
    if [ -s "$dir/nft-table.nft" ]; then
        { printf 'add table %s\ndelete table %s\n' "$(nft_t)" "$(nft_t)"; cat "$dir/nft-table.nft"; } | nft -f - 2>/dev/null || rc=1
    elif nft_table_exists; then
        nft delete table "$NFT_FAMILY" "$NFT_TABLE" || rc=1
    fi
    if [ -f "$dir/crontab.txt" ]; then cron_restore_from_backup "$dir/crontab.txt" || rc=1; fi
    return "$rc"
}
