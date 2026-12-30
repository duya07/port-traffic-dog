#!/bin/bash
# 旧版 nft、残留规则、busybox crontab 与 Alpine 预装的回归测试。
# 在独立网络命名空间中使用真实的 nft；crontab、tc、服务命令用桩，不触碰宿主。
# 端口段重叠的用例只有在 nft 0.9.8、1.0.2 等旧版上才能抓到问题，新版 nft 本来就能通过。
# 用法：sudo tests/v2/compat.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
if [ "${PTD_IN_NETNS:-}" != 1 ]; then
    exec unshare -n env PTD_IN_NETNS=1 bash "$0" "$@"
fi
ip link set lo up

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/stub" "$T/bin"
export PORT_TRAFFIC_DOG_CONFIG_DIR="$T/etc"
export PORT_TRAFFIC_DOG_LOCK_FILE="$T/dog.lock"
export PORT_TRAFFIC_DOG_SHORTCUT_PATH="$T/bin/dog"
export PORT_TRAFFIC_DOG_INSTALL_PATH="$T/bin/port-traffic-dog.sh"
export TRAFFIC_TOOLS_TC_LOCK_FILE="$T/tc.lock"
export TRAFFIC_TOOLS_CRONTAB_LOCK_FILE="$T/shared-crontab.lock"
export TRAFFICCOP_TC_STATE_FILE="$T/ntc.state"
export TRAFFICCOP_CONFIG_FILE="$T/ntc.conf"
export TRAFFIC_TOOLS_TC_RECOVERY_RUNNER="$T/runner.sh"
export TRAFFIC_TOOLS_TC_RECOVERY_UNIT_FILE="$T/runner.service"
export NO_COLOR=1

# 与 busybox 的 crontab 一致：没有任务文件时报 can't open，而不是 no crontab for root。
cat > "$T/stub/crontab" <<EOF
#!/bin/bash
f="$T/crontab"
case "\${1:-}" in
    -l) if [ -e "$T/cron-broken" ]; then cat "$T/cron-broken" >&2; exit 1; fi
        [ -f "\$f" ] && cat "\$f" || { echo "crontab: can't open 'root': No such file or directory" >&2; exit 1; } ;;
    -) cat > "\$f" ;;
    *) cp "\$1" "\$f" ;;
esac
EOF
printf '#!/bin/sh\ncase "$*" in *-j*) echo "[]" ;; esac\nexit 0\n' > "$T/stub/tc"
for c in systemctl service rc-service rc-update cron crond modprobe; do printf '#!/bin/sh\nexit 1\n' > "$T/stub/$c"; done
chmod +x "$T/stub/"*
export PATH="$T/stub:$PATH"

DOG=(bash "$ROOT/port-traffic-dog.sh")
CONFIG="$PORT_TRAFFIC_DOG_CONFIG_DIR/config.json"
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok   - $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL - $*"; }
check() { local d="$1" out; shift; if out=$("$@" 2>&1); then ok "$d"; else bad "$d：$(head -n 3 <<< "$out")"; fi; }
same() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1：期望 [$3]，实际 [$2]"; fi; }
nft_bytes() { nft -j list counter inet port_traffic_monitor "$1" 2>/dev/null | jq -r '.nftables[] | .counter? // empty | .bytes'; }
ports() { jq -r --arg i "$1" '.monitors[$i].ports | join(",")' "$CONFIG"; }
# 映射以外的全部内容：计数器、配额（含已用量）、链与规则。
objects() { nft -j list table inet port_traffic_monitor | jq -cS '[.nftables[] | select(has("map") or has("metainfo") | not) | del(.. | .handle?)] | sort_by(tostring)'; }
maps() { nft -j list table inet port_traffic_monitor | jq -cS '[.nftables[] | .map? // empty | {(.name): (.elem // [])}] | add'; }
drift() { bash -c 'source <(sed "\$d" "$1"); set +e; nft_runtime_drift' _ "$ROOT/port-traffic-dog.sh"; }
send_udp() {
    python3 - "$@" <<'PY'
import socket, sys
port, size, count = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])
r = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); r.bind(("127.0.0.1", port)); r.settimeout(1)
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
for _ in range(count):
    s.sendto(b"x" * size, ("127.0.0.1", port))
    try:
        r.recvfrom(65535)
    except socket.timeout:
        pass
PY
}

nft --version
echo "# busybox crontab 没有任务文件"
check "添加 m1（7031-7035）" "${DOG[@]}" add 7031-7035
[ "$(grep -c '# port-traffic-dog' "$T/crontab" 2>/dev/null)" = 2 ] && ok "首次写入定时任务" || bad "定时任务没有写入"
for msg in "crontab: can't change directory to '/var/spool/cron/crontabs': No such file or directory" \
           "crontab: can't open 'root': Permission denied"; do
    before=$(cat "$T/crontab" 2>/dev/null)
    printf '%s\n' "$msg" > "$T/cron-broken"
    "${DOG[@]}" --refresh-port-reset-cron >/dev/null 2>&1 && bad "读取失败却当成空任务：$msg" || ok "读取失败仍报错：${msg#crontab: }"
    [ "$(cat "$T/crontab" 2>/dev/null)" = "$before" ] && ok "读取失败时不改任务" || bad "读取失败时改了任务"
    rm -f "$T/cron-broken"
done

# 迁移失败回滚时，busybox 没有任务文件也要能恢复原来的 Dog 任务。
(
    eval "$(awk '/^restore_crontab\(\) \(/{p=1} p{print} p&&/^\)/{exit}' "$ROOT/migrate-to-custom.sh")"
    BACKUP_DIR="$T/mig"; mkdir -p "$BACKUP_DIR"
    # shellcheck disable=SC2034  # 由 eval 载入的 restore_crontab 读取
    had_crontab=true
    grep '# port-traffic-dog' "$T/crontab" > "$BACKUP_DIR/root.crontab"
    mv "$T/crontab" "$T/crontab.keep"
    restore_crontab && cmp -s "$T/crontab" "$BACKUP_DIR/root.crontab"; rc=$?
    mv "$T/crontab.keep" "$T/crontab"; exit "$rc"
) && ok "迁移回滚能恢复定时任务" || bad "迁移回滚没有恢复定时任务"

echo "# 端口段与原来重叠"
check "添加 m2（8080-8087），已超额" "${DOG[@]}" add 8080-8087
check "添加 m3（9001,9100-9200），已到期" "${DOG[@]}" add 9001,9100-9200
check "m1 配额 1GB" "${DOG[@]}" edit m1 --quota 1GB
# 桩 tc 建不了限速树，直接写入限速标记，由 tick 按配置建立打标映射。
jq '.monitors.m1.bandwidth_limit = {enabled: true, rate: "10mbit", class_id: "1:4001", mark_id: 1409290240}' "$CONFIG" > "$T/c" && cat "$T/c" > "$CONFIG"
check "m1 限速（建立打标映射）" "${DOG[@]}" --tick
check "m2 配额 1MB" "${DOG[@]}" edit m2 --quota 1MB
check "m3 到期" "${DOG[@]}" edit m3 --expiry 2020-01-01
send_udp 7031 972 3; send_udp 8080 60000 20
used=$(nft -j list quota inet port_traffic_monitor ptd_m2_quota | jq '.nftables[] | .quota? // empty | .used')
[ "${used:-0}" -ge 524288 ] && ok "m2 已超额封锁" || bad "m2 未超额：$used"
[ "$(nft_bytes ptd_m1_in)" = 3000 ] && ok "m1 已有计数" || bad "m1 计数 $(nft_bytes ptd_m1_in)"
same "m1 的打标映射已建立" "$(jq '[.ptd_mark_sport, .ptd_mark_dport] | map(length)' -c <<< "$(maps)")" "[1,1]"
before=$(objects)
for set in 7031-7036 7031-7033 7031,7032,7033 7030-7040 7035-7050 7031,7033-7035 7031-7035; do
    check "m1 改为 $set" "${DOG[@]}" edit m1 --set "$set"
    same "  配置已更新" "$(ports m1)" "$set"
    same "  计数、配额、封锁与规则都没有变" "$(objects)" "$before"
    same "  端口映射与配置一致" "$(drift)" ""
done
check "m2 改为 8080-8090" "${DOG[@]}" edit m2 --set 8080-8090
same "  超额的 m2 仍封锁、计数未变" "$(objects)" "$before"
check "m3 改为 9000-9150" "${DOG[@]}" edit m3 --set 9000-9150
same "  到期的 m3 仍封锁、计数未变" "$(objects)" "$before"
check "拆出 m1 的 7031-7035 前先加 7040" "${DOG[@]}" edit m1 --add 7040
check "拆分 m1 的 7031-7035" "${DOG[@]}" split m1 7031-7035
check "合并回 m1" "${DOG[@]}" merge m4 m1
same "合并后映射一致" "$(drift)" ""

echo "# 内核拒绝时"
nft add element inet port_traffic_monitor ptd_in_dport '{ 7060 : jump ptd_m2_in }'
before=$(objects); before_maps=$(maps); before_cfg=$(jq -cS . "$CONFIG")
out=$("${DOG[@]}" edit m1 --set 7031-7070 2>&1); rc=$?
[ "$rc" -ne 0 ] && ok "冲突时返回失败" || bad "冲突时返回成功"
grep -q 'nftables 事务失败：.*Error' <<< "$out" && ok "显示 nft 的原始报错" || bad "没有显示原因：$out"
same "失败后配置不变" "$(jq -cS . "$CONFIG")" "$before_cfg"
same "失败后规则不变" "$(objects)" "$before"
same "失败后映射不变" "$(maps)" "$before_maps"
nft delete element inet port_traffic_monitor ptd_in_dport '{ 7060 }'
nft delete table inet port_traffic_monitor
"${DOG[@]}" edit m1 --set 7031-7070 > "$T/out" 2>&1 && bad "规则表缺失时返回成功" || ok "规则表缺失时返回失败"
grep -q -- '--repair' "$T/out" && ok "规则表缺失时提示修复命令" || bad "规则表缺失时没有提示：$(cat "$T/out")"
same "规则表缺失时配置不变" "$(jq -cS . "$CONFIG")" "$before_cfg"
check "修复" "${DOG[@]}" --boot

echo "# 残留旧规则时重新添加"
rm -rf "$PORT_TRAFFIC_DOG_CONFIG_DIR"
check "重新添加 7031（同一 ID，端口段重叠）" "${DOG[@]}" add 7031
same "从 0 开始计数" "$(nft_bytes ptd_m1_in)" 0
send_udp 7031 972 3
same "流量只记一次" "$(nft_bytes ptd_m1_in)" 3000
same "没有残留映射" "$(drift)" ""
grep -q 'ptd_m[23]_' <<< "$(nft list table inet port_traffic_monitor)" && bad "仍有不属于配置的旧规则" || ok "不属于配置的旧规则已清除"
check "添加 8080（旧规则曾占用）" "${DOG[@]}" add 8080
same "新增不影响已有计数" "$(nft_bytes ptd_m1_in)" 3000
# 旧灾备里同 ID 的数据不能算进新监控项。
"${DOG[@]}" --tick >/dev/null 2>&1
rm -f "$CONFIG"; nft delete table inet port_traffic_monitor
check "只剩旧灾备时添加 7031" "${DOG[@]}" add 7031
same "不继承旧灾备的计数" "$(nft_bytes ptd_m1_in)" 0
# 拆分得到的新 ID 也可能碰上残留。
check "给 m1 加 7033" "${DOG[@]}" edit m1 --add 7033
nft -f - <<'NFT'
add counter inet port_traffic_monitor ptd_m2_in { packets 1 bytes 5000 }
add chain inet port_traffic_monitor ptd_m2_in
add rule inet port_traffic_monitor ptd_m2_in counter name "ptd_m2_in"
NFT
send_udp 7031 972 1
check "拆出 7033（新 ID 有残留规则）" "${DOG[@]}" split m1 7033
send_udp 7033 972 1
same "拆出的新项只记一次" "$(nft_bytes ptd_m2_in)" 1000
same "原项计数保留" "$(nft_bytes ptd_m1_in)" 1000
same "拆分后没有残留" "$(drift)" ""

echo "# Alpine 预装脚本"
mkdir -p "$T/apk"
printf '#!/bin/sh\necho "$*" >> "%s"\n' "$T/apk.log" > "$T/apk/apk"
# busybox 的 flock 不认 -w。
printf '#!/bin/sh\ncase "$1" in -w) echo "flock: unrecognized option: w" >&2; exit 1 ;; esac\nexit 0\n' > "$T/apk/flock"
for c in id:0 crond: cron: crontab: pgrep: ss:; do printf '#!/bin/sh\necho %s\n' "${c#*:}" > "$T/apk/${c%%:*}"; done
chmod +x "$T/apk/"*
out=$(PATH="$T/apk:$PATH" sh "$ROOT/alpine-port-traffic-dog-preinstall.sh" 2>&1); rc=$?
[ "$rc" -ne 0 ] && grep -q 'flock' <<< "$(grep 仍缺少 <<< "$out")" && ok "flock 不支持 -w 时预装报错" || bad "预装没发现 flock 不可用：rc=$rc $out"
grep -qw flock "$T/apk.log" && ok "安装 flock 包" || bad "没有安装 flock 包：$(cat "$T/apk.log")"
rm "$T/apk/flock"
out=$(PATH="$T/apk:$PATH" sh "$ROOT/alpine-port-traffic-dog-preinstall.sh" 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok "flock 可用时预装通过" || bad "预装误报：$out"

echo
echo "通过 $PASS，失败 $FAIL"
[ "$FAIL" -eq 0 ]
