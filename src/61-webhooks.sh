# ── Webhook 通知 ─────────────────────────────────────────────────────

readonly WEBHOOK_CONNECT_TIMEOUT=5
readonly WEBHOOK_MAX_TIME=10

webhook_channel() {
    case "$1" in wecom|feishu|dingtalk|webhook) return 0 ;; *) return 1 ;; esac
}

webhook_supports_signing() {
    [ "$1" = feishu ] || [ "$1" = dingtalk ]
}

notification_channel_name() {
    case "$1" in
        telegram) printf 'Telegram' ;;
        wecom) printf '企业微信' ;;
        feishu) printf '飞书' ;;
        dingtalk) printf '钉钉' ;;
        webhook) printf '通用 Webhook' ;;
    esac
}

webhook_has_url() {
    jq -e --arg c "$1" "$WEBHOOK_URL_JQ"'
        .notifications[$c].webhook_url | webhook_url_ok($c)' "$CONFIG_FILE" >/dev/null 2>&1
}

webhook_mask_url() {
    local url="$1" scheme rest host suffix
    scheme=${url%%://*}
    rest=${url#*://}
    host=${rest%%[/?]*}
    suffix=${rest#"$host"}
    if [[ "$suffix" == *\?* ]]; then suffix=${suffix##*[?&=]}; else suffix=${suffix##*/}; fi
    if [ "${#suffix}" -gt 4 ]; then suffix=${suffix: -4}; else suffix=''; fi
    printf '%s://%s/…%s' "$scheme" "$host" "$suffix"
}

# Bash 变量存十六进制、printf 直接向管道写二进制，避免丢掉摘要中的 NUL。
webhook_hmac_sha256() {
    local LC_ALL=C key="$1" message="$2" digest key_octets i octet escaped
    local inner_pad='' outer_pad='' binary=''
    local -a bytes=()
    if [ "${#key}" -gt 64 ]; then
        digest=$(printf '%s' "$key" | sha256sum) || return 1
        for ((i=0; i<64; i+=2)); do bytes+=("$((16#${digest:i:2}))"); done
    else
        key_octets=$(printf '%s' "$key" | od -An -v -tu1) || return 1
        read -r -a bytes <<< "${key_octets//$'\n'/ }"
    fi
    for ((i=0; i<64; i++)); do
        octet=${bytes[i]:-0}
        printf -v escaped '\\x%02x' "$((octet ^ 0x36))"
        inner_pad+="$escaped"
        printf -v escaped '\\x%02x' "$((octet ^ 0x5c))"
        outer_pad+="$escaped"
    done
    digest=$({ printf '%b' "$inner_pad"; printf '%s' "$message"; } | sha256sum) || return 1
    for ((i=0; i<64; i+=2)); do binary+="\\x${digest:i:2}"; done
    digest=$(printf '%b%b' "$outer_pad" "$binary" | sha256sum) || return 1
    binary=''
    for ((i=0; i<64; i+=2)); do binary+="\\x${digest:i:2}"; done
    printf '%b' "$binary" | base64
}

dingtalk_signed_url() {
    local url="$1" secret="$2" timestamp signature separator
    if ! timestamp=$(date +%s%3N 2>/dev/null) || ! [[ "$timestamp" =~ ^[0-9]+$ ]]; then
        timestamp=$(date +%s) || return 1
        timestamp+='000'
    fi
    signature=$(webhook_hmac_sha256 "$secret" "$timestamp"$'\n'"$secret") || return 1
    signature=$(printf '%s' "$signature" | jq -sRr @uri) || return 1
    case "$url" in
        *\?|*\?*\&) separator='' ;;
        *\?*) separator='&' ;;
        *) separator='?' ;;
    esac
    printf '%s%stimestamp=%s&sign=%s' "$url" "$separator" "$timestamp" "$signature"
}

# 飞书和钉钉限制整个 JSON 请求体。企业微信只限制 content 的 UTF-8 字节数。
webhook_text_payload() {
    local channel="$1" text="$2" timestamp="$3" signature="$4"
    printf '%s\0%s\0%s\0.' "$text" "$timestamp" "$signature" | jq -Rsc --arg c "$channel" '
        split("\u0000") as $args |
        def payload:
            if $c == "feishu" then
                {msg_type:"text",content:{text:.}} |
                if $args[1] == "" then . else . + {timestamp:$args[1],sign:$args[2]} end
            else {msgtype:"text",text:{content:.}} end;
        def size: if $c == "wecom" then .text.content | utf8bytelength else tojson | utf8bytelength end;
        (if $c == "wecom" then 2048 else 20000 end) as $max |
        $args[0] as $text | "…（已截断）" as $suffix |
        def longest_prefix($lo; $hi):
            if $lo >= $hi then $lo else
                ((($lo + $hi + 1) / 2) | floor) as $mid |
                if (($text[:$mid] + $suffix) | payload | size) <= $max
                then longest_prefix($mid; $hi) else longest_prefix($lo; $mid - 1) end
            end;
        if ($text | payload | size) <= $max then $text | payload
        else longest_prefix(0; $text | length) as $end_at | ($text[:$end_at] + $suffix) | payload end'
}

webhook_event_payload() {
    local text="$1" event="$2" level="$3" title="$4" host="$5" now
    now=$(beijing_date '+%Y-%m-%dT%H:%M:%S+08:00') || return 1
    printf '%s\0%s\0%s\0%s\0%s\0%s\0.' "$text" "$event" "$level" "$title" "$host" "$now" |
        jq -Rsc --arg version "$SCRIPT_VERSION" 'split("\u0000") as $fields |
            {source:"port-traffic-dog", version:$version, host:$fields[4], event:$fields[1],
             level:$fields[2], title:$fields[3], text:$fields[0], time:$fields[5]}'
}

webhook_post() {
    local channel="$1" url="$2" payload="$3" display="$4" header="${5:-}" title response http body
    local protocols='=https' rc=0 reason
    [ "$channel" != webhook ] || protocols='=http,https'
    title=$(notification_channel_name "$channel")
    url=${url//\\/\\\\}
    url=${url//\"/\\\"}
    header=${header//\\/\\\\}
    header=${header//\"/\\\"}
    response=$({
        printf 'url = "%s"\n' "$url"
        if [ -n "$header" ]; then printf 'header = "%s"\n' "$header"; fi
    } | curl -q -sS -K - --globoff --proto "$protocols" \
        --connect-timeout "$WEBHOOK_CONNECT_TIMEOUT" --max-time "$WEBHOOK_MAX_TIME" \
        -H 'Content-Type: application/json' --data-binary @/dev/fd/3 \
        --write-out $'\n%{http_code}' 3< <(printf '%s' "$payload") 2>/dev/null) || rc=$?
    if [ "$rc" -ne 0 ]; then
        case "$rc" in
            6) reason='DNS 解析失败' ;;
            7) reason='连接失败' ;;
            28) reason='传输超时' ;;
            *) reason='连接或传输失败' ;;
        esac
        log_notification "$title 发送失败（$display，$reason）"
        return 1
    fi
    http=${response##*$'\n'}
    if ! [[ "$http" =~ ^2[0-9]{2}$ ]]; then
        [[ "$http" =~ ^[0-9]{3}$ ]] || http=未知
        log_notification "$title 发送失败（$display，HTTP $http）"
        return 1
    fi
    body=${response%$'\n'*}
    if [ "$channel" != webhook ] && ! jq -se --arg c "$channel" '
        length == 1 and (.[0] | type == "object" and
          if $c == "feishu" then if has("code") then .code == 0 else .StatusCode == 0 end
          else .errcode == 0 end)' <<< "$body" >/dev/null 2>&1; then
        log_notification "$title 发送失败（$display，HTTP $http，平台未确认成功）"
        return 1
    fi
    log_notification "$title 发送成功（$display）"
}

webhook_send() {
    local channel="$1" text="$2" settings url display keyword secret timestamp='' signature='' payload header
    settings=$(jq -ce --arg c "$channel" "$WEBHOOK_URL_JQ"'
        .notifications[$c] | select(.webhook_url | webhook_url_ok($c))' "$CONFIG_FILE" 2>/dev/null) || return 1
    url=$(jq -r '.webhook_url' <<< "$settings") || return 1
    display=$(webhook_mask_url "$url")
    if [ "$channel" = webhook ]; then
        if ! header=$(jq -er "$WEBHOOK_URL_JQ"'
            .header | if . == null then "" else select(webhook_header_ok) end' <<< "$settings" 2>/dev/null); then
            log_notification "通用 Webhook 发送失败（$display，自定义请求头无效）"
            return 1
        fi
        payload=$(webhook_event_payload "$text" "$3" "$4" "$5" "$(channel_server_name "$channel")") || return 1
        webhook_post "$channel" "$url" "$payload" "$display" "$header"
        return
    fi
    if webhook_supports_signing "$channel"; then
        keyword=$(jq -r '.keyword // ""' <<< "$settings") || return 1
        # 保留从已有 JSON 读取的签名密钥尾部换行。
        secret=$(jq -j '(.secret // ""), "."' <<< "$settings") || return 1
        secret=${secret%.}
        [ -z "$keyword" ] || text="$keyword $text"
        if [ -n "$secret" ]; then
            if [ "$channel" = feishu ]; then
                timestamp=$(date +%s) || return 1
                signature=$(webhook_hmac_sha256 "$timestamp"$'\n'"$secret" '') || return 1
            else
                url=$(dingtalk_signed_url "$url" "$secret") || return 1
            fi
        fi
    fi
    payload=$(webhook_text_payload "$channel" "$text" "$timestamp" "$signature") || return 1
    webhook_post "$channel" "$url" "$payload" "$display"
}

# 在同一把 Dog 锁内检查并保存合并后的配置。旧配置只读时无需迁移。
webhook_update_configuration_locked() {
    local channel="$1" updated
    updated=$(jq -c --arg c "$channel" --slurpfile changes /dev/stdin '
        ((.notifications[$c] // {}) + $changes[0]) |
        if .enabled == true and (.webhook_url // "") == "" then null else . end' "$CONFIG_FILE") || return 1
    if [ "$updated" = null ]; then
        printf '请先填写地址再开启。\n' >&2
        return 2
    fi
    [ -n "$updated" ] || return 1
    config_update '.notifications[$c] = $updated[0]' \
        --arg c "$channel" --slurpfile updated /dev/stdin <<< "$updated"
}

# 私密输入和配置内容只经标准输入传给 jq；所有字段校验后只提交一次。
webhook_save_configuration() {
    local channel="$1" patch key value
    shift
    local -a fields=("$@")
    for ((key=0; key<${#fields[@]}; key+=2)); do
        value=${fields[key+1]}
        case "${fields[key]}" in
            webhook_url)
                if [ -n "$value" ] && ! printf '%s' "$value" | jq -Rse --arg c "$channel" \
                    "$WEBHOOK_URL_JQ webhook_url_ok(\$c)" >/dev/null 2>&1; then
                    if [ "$channel" = webhook ]; then printf 'Webhook 地址无效，须使用 HTTP 或 HTTPS。\n' >&2
                    else printf 'Webhook 地址无效，须使用 HTTPS。\n' >&2; fi
                    return 2
                fi ;;
            header)
                if ! printf '%s' "$value" | jq -Rse "$WEBHOOK_URL_JQ webhook_header_ok" >/dev/null 2>&1; then
                    printf '%s\n' '自定义请求头无效，须为一行 Name: Value。' \
                        '以下请求头名称不可使用，匹配时忽略大小写。' \
                        '  proxy-*、host、content-type、content-length、transfer-encoding' \
                        '  expect、connection、upgrade、trailer、te、keep-alive' >&2
                    return 2
                fi ;;
            secret)
                if [[ "$value" == *[[:cntrl:]]* ]]; then printf '签名密钥须为单行。\n' >&2; return 2; fi ;;
            keyword)
                if ! printf '%s' "$value" | jq -Rse "$WEBHOOK_URL_JQ webhook_keyword_ok" >/dev/null 2>&1; then
                    printf '关键词须为单行，最多 32 字符。\n' >&2
                    return 2
                fi ;;
        esac
    done
    # jq 1.6 的 split 会丢弃最后一个空字段，末尾加非空哨兵保留空值。
    patch=$({ printf '%s\0' "${fields[@]}"; printf '.'; } | jq -Rsc '
        split("\u0000") as $fields |
        reduce range(0; ($fields | length) - 1; 2) as $i
            ({}; $fields[$i] as $key | $fields[$i + 1] as $value |
                 .[$key] = (if $key == "enabled" then $value == "true" else $value end))') || return 1
    with_dog_lock webhook_update_configuration_locked "$channel" <<< "$patch" || return
    # 配置已提交，不回滚；只说明定时任务未同步和修复办法，返回值保持非 0。
    local rc=0 warning
    cron_sync || rc=$?
    if [ "$rc" -ne 0 ]; then
        warning="$(notification_channel_name "$channel")配置已保存，但定时任务没有更新。请运行 dog --repair 修复。"
        printf '%s\n' "$warning" >&2
        log_notification "$warning"
    fi
    return "$rc"
}

webhook_test() {
    local channel="$1" title
    title=$(notification_channel_name "$channel")
    if ! webhook_has_url "$channel"; then
        printf '%s未设置有效的 Webhook 地址。\n' "$title" >&2
        return 1
    fi
    if ! webhook_send "$channel" "端口流量狗测试消息 · $(channel_server_name "$channel")" test info '测试消息'; then
        printf '%s测试消息发送失败，详见通知日志。\n' "$title" >&2
        return 1
    fi
    printf '%s测试消息已发送。\n' "$title"
}

cli_webhook_notify() {
    local channel="${1:-}" field value flag
    local -a changes=()
    local -A seen=()
    if [ "$channel" = test ]; then
        [ "$#" = 2 ] && webhook_channel "$2" || { printf '请指定有效的通知渠道。\n' >&2; return 2; }
        webhook_test "$2"
        return
    fi
    webhook_channel "$channel" && [ "$#" -gt 1 ] || { printf '请指定有效的通知渠道及设置。\n' >&2; return 2; }
    config_exists && [ "$(config_schema)" = 2 ] || { printf '请先运行 dog 完成初始化或迁移。\n' >&2; return 1; }
    shift
    while [ "$#" -gt 0 ]; do
        flag="$1"
        case "$flag" in
            --url|--secret|--header)
                [ "${2:-}" = '-' ] || { printf '凭据参数须用 - 从标准输入逐行读取。\n' >&2; return 2; }
                if [ "$flag" = --secret ]; then
                    webhook_supports_signing "$channel" || { printf '此渠道不使用签名密钥。\n' >&2; return 2; }
                    field=secret
                elif [ "$flag" = --header ]; then
                    [ "$channel" = webhook ] || { printf '仅通用 Webhook 支持自定义请求头。\n' >&2; return 2; }
                    field=header
                else field=webhook_url; fi
                value=''
                if [ -t 0 ]; then
                    IFS= read -r -s -p ' 输入凭据：' value || { printf '\n' >&2; return 2; }
                    printf '\n' >&2
                else
                    IFS= read -r value || [ -n "$value" ] || { printf '缺少凭据输入。\n' >&2; return 2; }
                fi
                shift 2 ;;
            --keyword)
                webhook_supports_signing "$channel" && [ "$#" -ge 2 ] || { printf '此渠道或参数不支持关键词。\n' >&2; return 2; }
                field=keyword; value="$2"; shift 2 ;;
            --enable|--disable)
                field=enabled
                if [ "$flag" = --enable ]; then value=true; else value=false; fi
                shift ;;
            *) printf '未知的通知选项。\n' >&2; return 2 ;;
        esac
        [ -z "${seen[$field]:-}" ] || { printf '同一配置项只能设置一次。\n' >&2; return 2; }
        seen[$field]=1
        changes+=("$field" "$value")
    done
    webhook_save_configuration "$channel" "${changes[@]}"
}
