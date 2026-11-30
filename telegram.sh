#!/bin/bash

# Telegram通知模块

# 网络参数：防止重复source时的readonly冲突
if [[ -z "${TELEGRAM_MAX_RETRIES:-}" ]]; then
    readonly TELEGRAM_MAX_RETRIES=2
    readonly TELEGRAM_CONNECT_TIMEOUT=5
    readonly TELEGRAM_MAX_TIMEOUT=15
fi

telegram_update_config_file() (
    if declare -F update_config_file >/dev/null 2>&1; then
        update_config_file "$@"
        return
    fi
    local jq_filter="$1" temp_file
    shift
    # 独立加载旧模块时也串行读改写，临时文件与配置同目录。
    exec 7>>"${CONFIG_FILE}.lock" || return 1
    flock -x 7 || return 1
    temp_file=$(mktemp "${CONFIG_FILE}.tmp.XXXXXX") || return 1
    trap 'rm -f "$temp_file"' EXIT
    jq -e "$@" "$jq_filter" "$CONFIG_FILE" > "$temp_file" || return 1
    jq -es 'length == 1 and (.[0] | type == "object")' "$temp_file" >/dev/null || return 1
    chmod 600 "$temp_file" || return 1
    mv -f "$temp_file" "$CONFIG_FILE"
)

telegram_is_enabled() {
    local enabled=$(jq -r '.notifications.telegram.enabled // false' "$CONFIG_FILE")
    [ "$enabled" = "true" ]
}

get_telegram_api_route() {
    local route=$(jq -r '.notifications.telegram.api_route // "official"' "$CONFIG_FILE" 2>/dev/null || echo "official")
    if [ "$route" != "official" ] && [ "$route" != "custom" ]; then
        route="official"
    fi
    echo "$route"
}

normalize_telegram_api_base() {
    local raw_base="$1"
    raw_base=$(echo "$raw_base" | tr -d ' ')
    raw_base="${raw_base%/}"
    echo "$raw_base"
}

telegram_api_base_is_secure() {
    local api_base="$1"
    [[ "$api_base" =~ ^https:// ]] ||
        [[ "$api_base" =~ ^http://(localhost|127\.0\.0\.1|\[::1\])(:[0-9]+)?(/|$) ]]
}

get_telegram_api_base() {
    local route=$(get_telegram_api_route)
    local custom_base=$(jq -r '.notifications.telegram.custom_api_base // ""' "$CONFIG_FILE" 2>/dev/null || true)
    custom_base=$(normalize_telegram_api_base "$custom_base")

    if [ "$route" = "official" ]; then
        echo "https://api.telegram.org"
        return 0
    fi
    [ -n "$custom_base" ] && [ "$custom_base" != "null" ] &&
        telegram_api_base_is_secure "$custom_base" || return 1
    echo "$custom_base"
}

build_telegram_send_url() {
    local api_base="$1"
    local bot_token="$2"

    if [[ "$api_base" =~ /bot$ ]]; then
        echo "${api_base}${bot_token}/sendMessage"
    else
        echo "${api_base}/bot${bot_token}/sendMessage"
    fi
}

mask_telegram_token() {
    local token="$1"
    local token_len=${#token}

    if [ "$token_len" -le 10 ]; then
        echo "***"
        return
    fi

    local head="${token:0:6}"
    local tail="${token: -4}"
    echo "${head}***${tail}"
}

build_telegram_send_url_preview() {
    local api_base="$1"
    local bot_token="$2"
    local send_url
    send_url=$(build_telegram_send_url "$api_base" "$bot_token")
    local masked_token
    masked_token=$(mask_telegram_token "$bot_token")
    echo "${send_url//$bot_token/$masked_token}"
}

telegram_do_post() {
    local send_url="$1"
    local chat_id="$2"
    local message="$3"
    local parse_mode="${4:-}"

    local curl_exit=0
    local curl_output=""

    if [ -n "$parse_mode" ]; then
        curl_output=$(curl -sS --connect-timeout $TELEGRAM_CONNECT_TIMEOUT --max-time $TELEGRAM_MAX_TIMEOUT -X POST \
            "$send_url" \
            --data-urlencode "chat_id=${chat_id}" \
            --data-urlencode "text=${message}" \
            -d "parse_mode=${parse_mode}" \
            2>&1) || curl_exit=$?
    else
        curl_output=$(curl -sS --connect-timeout $TELEGRAM_CONNECT_TIMEOUT --max-time $TELEGRAM_MAX_TIMEOUT -X POST \
            "$send_url" \
            --data-urlencode "chat_id=${chat_id}" \
            --data-urlencode "text=${message}" \
            2>&1) || curl_exit=$?
    fi

    printf '%s\n' "$curl_exit"
    printf '%s' "$curl_output"
}

escape_telegram_html_text() {
    local text="$1"
    text="${text//&/&amp;}"
    text="${text//</&lt;}"
    text="${text//>/&gt;}"
    echo "$text"
}

truncate_telegram_message() {
    local text="$1"
    local max_len=3900
    local text_len
    text_len=$(printf '%s' "$text" | wc -m | awk '{print $1}')
    if [ "$text_len" -le "$max_len" ]; then
        echo "$text"
        return
    fi
    local truncated="${text:0:$max_len}"
    echo "${truncated}

[消息过长，已截断]"
}

send_telegram_message() {
    local message="$1"

    local bot_token=$(jq -r '.notifications.telegram.bot_token // ""' "$CONFIG_FILE" 2>/dev/null || echo "")
    local chat_id=$(jq -r '.notifications.telegram.chat_id // ""' "$CONFIG_FILE" 2>/dev/null || echo "")
    if [ -z "$bot_token" ] || [ -z "$chat_id" ]; then
        log_notification "Telegram配置不完整"
        return 1
    fi

    local api_base
    if ! api_base=$(get_telegram_api_base); then
        log_notification "Telegram自定义线路无效，已拒绝发送"
        return 1
    fi
    local send_url
    send_url=$(build_telegram_send_url "$api_base" "$bot_token")

    local route=$(get_telegram_api_route)
    local send_url_preview
    send_url_preview=$(build_telegram_send_url_preview "$api_base" "$bot_token")
    log_notification "Telegram发送线路: ${route} | endpoint: ${send_url_preview}"

    local safe_message
    safe_message=$(truncate_telegram_message "$message")
    local html_message
    html_message=$(escape_telegram_html_text "$safe_message")

    local migrated_once=false
    local retry_count=0

    # 重试机制
    while [ $retry_count -le $TELEGRAM_MAX_RETRIES ]; do
        local post_result
        post_result=$(telegram_do_post "$send_url" "$chat_id" "$html_message" "HTML")
        local curl_exit
        curl_exit=$(echo "$post_result" | head -n1)
        local curl_output
        curl_output=$(echo "$post_result" | tail -n +2)

        if [ $curl_exit -ne 0 ]; then
            local curl_error
            curl_error=$(echo "$curl_output" | tr '\n' ' ' | cut -c1-220)
            log_notification "Telegram请求失败(curl=$curl_exit) | endpoint: ${send_url_preview} | error: ${curl_error}"
            retry_count=$((retry_count + 1))
            if [ $retry_count -le $TELEGRAM_MAX_RETRIES ]; then
                sleep 2  # 避免频繁请求被限流
            fi
            continue
        fi

        if [ "$migrated_once" = "false" ]; then
            local migrated_chat_id
            migrated_chat_id=$(echo "$curl_output" | jq -r '.parameters.migrate_to_chat_id // empty' 2>/dev/null || true)
            if [ -n "$migrated_chat_id" ]; then
                chat_id="$migrated_chat_id"
                if ! telegram_update_config_file \
                    '.notifications.telegram.chat_id = $chat_id' \
                    --arg chat_id "$migrated_chat_id"; then
                    log_notification "Telegram群升级chat_id写入配置失败: ${migrated_chat_id}"
                fi
                log_notification "Telegram群已升级为supergroup，已自动更新chat_id为: ${migrated_chat_id}，正在重试"
                migrated_once=true
                continue
            fi
        fi

        if echo "$curl_output" | grep -q '"ok":true'; then
            if [ $retry_count -gt 0 ]; then
                log_notification "Telegram消息发送成功 (重试第${retry_count}次后成功)"
            else
                log_notification "Telegram消息发送成功"
            fi
            return 0
        else
            local api_error
            api_error=$(echo "$curl_output" | jq -r '.description // empty' 2>/dev/null || true)
            if [ -z "$api_error" ]; then
                api_error=$(echo "$curl_output" | tr '\n' ' ' | cut -c1-220)
            fi

            if echo "$api_error" | grep -Eqi "parse entities|can't parse|parse_mode|Unsupported parse mode"; then
                log_notification "Telegram检测到HTML格式不兼容，尝试降级纯文本发送 | endpoint: ${send_url_preview} | error: ${api_error}"
                local fallback_result
                fallback_result=$(telegram_do_post "$send_url" "$chat_id" "$safe_message")
                local fallback_exit
                fallback_exit=$(echo "$fallback_result" | head -n1)
                local fallback_output
                fallback_output=$(echo "$fallback_result" | tail -n +2)

                if [ $fallback_exit -eq 0 ] && echo "$fallback_output" | grep -q '"ok":true'; then
                    log_notification "Telegram纯文本降级发送成功"
                    return 0
                fi

                local fallback_error
                fallback_error=$(echo "$fallback_output" | jq -r '.description // empty' 2>/dev/null || true)
                if [ -z "$fallback_error" ]; then
                    fallback_error=$(echo "$fallback_output" | tr '\n' ' ' | cut -c1-220)
                fi
                log_notification "Telegram纯文本降级也失败 | endpoint: ${send_url_preview} | error: ${fallback_error}"
            else
                log_notification "Telegram接口返回失败 | endpoint: ${send_url_preview} | error: ${api_error}"
            fi
        fi

        retry_count=$((retry_count + 1))
        if [ $retry_count -le $TELEGRAM_MAX_RETRIES ]; then
            sleep 2  # 避免频繁请求被限流
        fi
    done

    log_notification "Telegram消息发送失败 (已重试${TELEGRAM_MAX_RETRIES}次)"
    return 1
}

# 标准通知接口：主脚本通过此函数调用Telegram通知
telegram_send_status_notification() {
    if ! telegram_is_enabled; then
        log_notification "Telegram通知未启用"
        return 1
    fi

    local status_enabled=$(jq -r '.notifications.telegram.status_notifications.enabled // false' "$CONFIG_FILE")
    if [ "$status_enabled" != "true" ]; then
        log_notification "Telegram状态通知未启用"
        return 1
    fi

    # 使用HTML格式消息
    local server_name=$(jq -r '.notifications.telegram.server_name // ""' "$CONFIG_FILE" 2>/dev/null || echo "$(hostname)")
    local message=$(format_status_message "$server_name")
    if send_telegram_message "$message"; then
        log_notification "Telegram状态通知发送成功"
        return 0
    else
        log_notification "Telegram状态通知发送失败"
        return 1
    fi
}

# 向后兼容
telegram_send_status() {
    telegram_send_status_notification
}

telegram_test() {
    echo -e "${BLUE}=== 发送测试消息 ===${NC}"
    echo

    if ! telegram_is_enabled; then
        echo -e "${RED}请先配置Telegram Bot信息${NC}"
        sleep 2
        return 1
    fi

    echo "正在发送测试消息..."

    # 测试通信本身，不受周期状态通知开关影响。
    local server_name
    server_name=$(jq -r '.notifications.telegram.server_name // ""' "$CONFIG_FILE" 2>/dev/null || hostname)
    local message
    message=$(format_status_message "$server_name")
    if send_telegram_message "$message"; then
        echo -e "${GREEN}状态通知发送成功！${NC}"
    else
        echo -e "${RED}状态通知发送失败${NC}"
    fi

    sleep 3
}

telegram_configure() {
    while true; do
        local status_notifications_enabled=$(jq -r '.notifications.telegram.status_notifications.enabled // false' "$CONFIG_FILE")
        local bot_token=$(jq -r '.notifications.telegram.bot_token // ""' "$CONFIG_FILE")

        # 判断配置状态
        local config_status="[未配置]"
        if [ -n "$bot_token" ] && [ "$bot_token" != "" ] && [ "$bot_token" != "null" ]; then
            config_status="[已配置]"
        fi

        # 判断开关状态
        local enable_status="[关闭]"
        if [ "$status_notifications_enabled" = "true" ]; then
            enable_status="[开启]"
        fi

        local status_interval=$(jq -r '.notifications.telegram.status_notifications.interval' "$CONFIG_FILE")

        echo -e "${BLUE}=== Telegram通知配置 ===${NC}"
        local interval_display="未设置"
        if [ -n "$status_interval" ] && [ "$status_interval" != "null" ]; then
            interval_display="每${status_interval}"
        fi
        echo -e "当前状态: ${enable_status} | ${config_status} | 状态通知: ${interval_display}"
        echo
        echo "1. 配置Bot信息 (Token + Chat ID + 服务器名称)"
        echo "2. 通知设置管理"
        echo "3. 发送测试消息"
        echo "4. 查看通知日志"
        echo "0. 返回上级菜单"
        echo
        read -p "请选择操作 [0-4]: " choice

        case $choice in
            1) telegram_configure_bot ;;
            2) telegram_manage_settings ;;
            3) telegram_test ;;
            4) telegram_view_logs ;;
            0) return 0 ;;
            *) echo -e "${RED}无效选择${NC}"; sleep 1 ;;
        esac
    done
}

telegram_configure_bot() {
    echo -e "${BLUE}=== 配置Telegram Bot信息 ===${NC}"
    echo
    echo -e "${GREEN}配置步骤说明:${NC}"
    echo "1. 与 @BotFather 对话创建机器人"
    echo "2. 获取 Bot Token (格式: 123456789:ABCdefGHIjklMNOpqrsTUVwxyz)"
    echo "3. 获取 Chat ID (个人聊天或群组ID)"
    echo "4. 设置服务器名称用于标识"
    echo

    local current_token=$(jq -r '.notifications.telegram.bot_token' "$CONFIG_FILE")
    local current_chat_id=$(jq -r '.notifications.telegram.chat_id' "$CONFIG_FILE")
    local current_server_name=$(jq -r '.notifications.telegram.server_name' "$CONFIG_FILE")

    if [ "$current_token" != "" ] && [ "$current_token" != "null" ]; then
        # 安全显示：隐藏Token中间部分防止泄露
        local masked_token="${current_token:0:10}...${current_token: -10}"
        echo -e "${GREEN}当前Token: $masked_token${NC}"
    fi
    if [ "$current_chat_id" != "" ] && [ "$current_chat_id" != "null" ]; then
        echo -e "${GREEN}当前Chat ID: $current_chat_id${NC}"
    fi
    if [ "$current_server_name" != "" ] && [ "$current_server_name" != "null" ]; then
        echo -e "${GREEN}当前服务器名: $current_server_name${NC}"
    fi
    echo

    read -p "请输入Bot Token: " bot_token
    if [ -z "$bot_token" ]; then
        echo -e "${RED}Token不能为空${NC}"
        sleep 2
        telegram_configure_bot
        return
    fi

    if ! [[ "$bot_token" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]]; then
        echo -e "${RED}Token格式错误，请检查${NC}"
        sleep 2
        telegram_configure_bot
        return
    fi

    read -p "请输入Chat ID: " chat_id
    if [ -z "$chat_id" ]; then
        echo -e "${RED}Chat ID不能为空${NC}"
        sleep 2
        telegram_configure_bot
        return
    fi

    if ! [[ "$chat_id" =~ ^-?[0-9]+$ ]]; then
        echo -e "${RED}Chat ID格式错误，必须是数字${NC}"
        sleep 2
        telegram_configure_bot
        return
    fi

    local default_server_name=$(hostname)
    read -p "请输入服务器名称 (回车默认: $default_server_name): " server_name
    if [ -z "$server_name" ]; then
        server_name="$default_server_name"
    fi

    echo -e "${BLUE}=== 状态通知间隔设置 ===${NC}"
    local interval
    interval=$(select_notification_interval) || return 1

    # 全部输入成功后一次性保存，取消/输入失败不留下半套配置。
    if ! telegram_update_config_file '.notifications.telegram.bot_token = $bot_token |
        .notifications.telegram.chat_id = $chat_id |
        .notifications.telegram.server_name = $server_name |
        .notifications.telegram.enabled = true |
        .notifications.telegram.status_notifications.enabled = true |
        .notifications.telegram.status_notifications.interval = $interval' \
       --arg bot_token "$bot_token" \
       --arg chat_id "$chat_id" \
       --arg server_name "$server_name" --arg interval "$interval"; then
        echo -e "${RED}配置保存失败，请检查 $CONFIG_FILE${NC}"
        return 1
    fi

    echo -e "${GREEN}基本配置保存成功！${NC}"
    echo

    echo -e "${GREEN}状态通知间隔已设置为: $interval${NC}"

    # 立即生效
    setup_telegram_notification_cron

    echo
    echo "正在发送测试通知..."

    # 配置完成后立即测试：验证配置正确性
    if telegram_send_status_notification; then
        echo -e "${GREEN}状态通知发送成功！${NC}"
    else
        echo -e "${RED}状态通知发送失败${NC}"
    fi

    sleep 3
}

telegram_manage_settings() {
    while true; do
        local route=$(get_telegram_api_route)
        local route_display="官方"
        if [ "$route" = "custom" ]; then
            route_display="自定义"
        fi

        echo -e "${BLUE}=== 通知设置管理 ===${NC}"
        echo "1. 状态通知间隔"
        echo "2. 开启/关闭切换"
        echo "3. 通信线路切换 (当前: ${route_display})"
        echo "0. 返回上级菜单"
        echo
        read -p "请选择操作 [0-3]: " choice

        case $choice in
            1) telegram_configure_interval ;;
            2) telegram_toggle_status_notifications ;;
            3) telegram_switch_api_route ;;
            0) return 0 ;;
            *) echo -e "${RED}无效选择${NC}"; sleep 1 ;;
        esac
    done
}

telegram_switch_api_route() {
    local current_route=$(get_telegram_api_route)
    local custom_base=$(jq -r '.notifications.telegram.custom_api_base // ""' "$CONFIG_FILE" 2>/dev/null || true)
    custom_base=$(normalize_telegram_api_base "$custom_base")

    local current_route_display="官方"
    if [ "$current_route" = "custom" ]; then
        current_route_display="自定义"
    fi

    echo -e "${BLUE}=== Telegram通信线路切换 ===${NC}"
    echo "当前线路: ${current_route_display}"
    if [ -n "$custom_base" ] && [ "$custom_base" != "null" ]; then
        echo "当前自定义地址: $custom_base"
    fi
    echo
    echo "1. 官方线路 (https://api.telegram.org)"
    echo "2. 自定义线路"
    echo "0. 返回"
    echo
    read -p "请选择 [0-2]: " route_choice

    case "$route_choice" in
        1)
            update_config ".notifications.telegram.api_route = \"official\""
            echo -e "${GREEN}已切换到官方线路${NC}"
            sleep 1
            ;;
        2)
            local default_custom="$custom_base"
            if [ -n "$default_custom" ] && [ "$default_custom" != "null" ]; then
                read -p "请输入自定义API基础地址 (回车沿用: $default_custom): " input_custom
            else
                read -p "请输入自定义API基础地址: " input_custom
            fi
            if [ -z "$input_custom" ] && [ -n "$default_custom" ] && [ "$default_custom" != "null" ]; then
                input_custom="$default_custom"
            fi
            if [ -z "$input_custom" ]; then
                echo -e "${RED}自定义API基础地址不能为空${NC}"
                sleep 2
                return 1
            fi

            local normalized_custom
            normalized_custom=$(normalize_telegram_api_base "$input_custom")
            if [[ ! "$normalized_custom" =~ ^https?:// ]]; then
                echo -e "${RED}地址格式错误，必须以 http:// 或 https:// 开头${NC}"
                sleep 2
                return 1
            fi
            if ! telegram_api_base_is_secure "$normalized_custom"; then
                echo -e "${RED}地址不安全：远程线路必须使用 HTTPS，HTTP 仅允许本机回环地址${NC}"
                sleep 2
                return 1
            fi

            if ! telegram_update_config_file \
                '.notifications.telegram.custom_api_base = $base | .notifications.telegram.api_route = "custom"' \
                --arg base "$normalized_custom"; then
                echo -e "${RED}配置保存失败，请检查 $CONFIG_FILE${NC}"
                return 1
            fi

            echo -e "${GREEN}已切换到自定义线路${NC}"
            echo "当前地址: $normalized_custom"
            sleep 1
            ;;
        0|"")
            return 0
            ;;
        *)
            echo -e "${RED}无效选择${NC}"
            sleep 1
            return 1
            ;;
    esac
}

telegram_configure_interval() {
    local current_interval=$(jq -r '.notifications.telegram.status_notifications.interval' "$CONFIG_FILE")

    echo -e "${BLUE}=== 状态通知间隔设置 ===${NC}"
    local interval_display="未设置"
    if [ -n "$current_interval" ] && [ "$current_interval" != "null" ]; then
        interval_display="$current_interval"
    fi
    echo -e "当前间隔: $interval_display"
    echo
    local interval=$(select_notification_interval)

    update_config ".notifications.telegram.status_notifications.interval = \"$interval\""
    echo -e "${GREEN}状态通知间隔已设置为: $interval${NC}"

    setup_telegram_notification_cron

    sleep 2
}

telegram_toggle_status_notifications() {
    local current_status=$(jq -r '.notifications.telegram.status_notifications.enabled // false' "$CONFIG_FILE")

    if [ "$current_status" = "true" ]; then
        update_config ".notifications.telegram.status_notifications.enabled = false"
        echo -e "${GREEN}状态通知已关闭${NC}"
    else
        update_config ".notifications.telegram.status_notifications.enabled = true"
        echo -e "${GREEN}状态通知已开启${NC}"
    fi

    setup_telegram_notification_cron
    sleep 2
}

telegram_view_logs() {
    echo -e "${BLUE}=== 通知日志 ===${NC}"
    echo

    local log_file="$CONFIG_DIR/logs/notification.log"
    if [ ! -f "$log_file" ]; then
        echo -e "${YELLOW}暂无通知日志${NC}"
        sleep 2
        return
    fi

    echo "最近20条通知日志:"
    echo "────────────────────────────────────────────────────────"
    tail -n 20 "$log_file"
    echo "────────────────────────────────────────────────────────"
    echo
    read -p "按回车键返回..."
}
