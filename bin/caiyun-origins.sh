#!/bin/bash
# caiyun-origins.sh — 重算 ALLOWED_ORIGINS 并写回 .env
#
# 为什么需要
# ---------
# 后端的跨域校验是「精确字符串匹配」。Oracle 一条都不匹配时，
# 页面静态资源照常加载（不经过接口），但每个 /api 请求都被 403 拒成
# 「跨域来源未被允许」——看起来就像"没有权限"。
#
# 本机换 IP、改用主机名访问、前面加了反向代理，都可能让列表过期。
# 这个脚本现场重算，不靠人记。
#
# 覆盖：所有非 docker 网卡的 IPv4 + 主机名 + 80 端口形态 + allowed-origins.extra
#
# 用法
#   caiyun-origins.sh            # 重算并写回 .env（不重启）
#   caiyun-origins.sh --apply    # 重算 + 重建 api 生效
set -u
. "$(dirname "$0")/caiyun-env.sh"

PORT="$(env_get CAIYUN_HTTP_PORT)"; [ -z "$PORT" ] && PORT=8790

_is_docker_if() {
    case "$1" in
        docker0|veth*|virbr*|lo) return 0 ;;
        br-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f])
            return 0 ;;
    esac
    return 1
}

kept_ips=""
while IFS='|' read -r dev ip; do
    [ -z "$dev" ] && continue
    ip="${ip%%/*}"
    case "$ip" in 127.*|169.254.*|"") continue ;; esac
    _is_docker_if "$dev" && continue
    kept_ips="${kept_ips}${ip}"$'\n'
done <<EOF
$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $2"|"$4}')
EOF

[ -z "$kept_ips" ] && kept_ips="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1)"

# http://caiyun.internal 是 nginx 反向代理时统一写入的 Origin（见 nginx.conf），
# 让飞牛中继/DDNS/任意域名访问都能过跨域校验，必须始终在名单里。
out="http://caiyun.internal,http://127.0.0.1:${PORT},http://localhost:${PORT},http://127.0.0.1,http://localhost"
while IFS= read -r ip; do
    [ -z "$ip" ] && continue
    out="${out},http://${ip}:${PORT}"
done <<< "$kept_ips"

h="$(hostname 2>/dev/null)"
[ -n "$h" ] && out="${out},http://${h}:${PORT},http://${h}.local:${PORT}"

while IFS= read -r ip; do
    [ -z "$ip" ] && continue
    out="${out},http://${ip}"
done <<< "$kept_ips"

extras="${VAR_DIR}/allowed-origins.extra"
if [ -f "$extras" ]; then
    while IFS= read -r entry; do
        entry="$(printf '%s' "$entry" | tr -d ' \r\t')"
        case "$entry" in ''|'#'*) continue ;; esac
        out="${out},${entry}"
    done < "$extras"
fi

NEW="$(printf '%s' "$out" | tr ',' '\n' | awk 'NF && !seen[$0]++' | paste -sd, -)"

OLD="$(env_get ALLOWED_ORIGINS)"
if [ "$NEW" = "$OLD" ]; then
    echo "ALLOWED_ORIGINS 无变化：$NEW"
else
    cp -a "$ENV_FILE" "${ENV_FILE}.bak" 2>/dev/null
if grep -q '^ALLOWED_ORIGINS=' "$ENV_FILE"; then
    python3 - "$ENV_FILE" "$NEW" <<'PY'
import sys
path, new = sys.argv[1], sys.argv[2]
lines = open(path, encoding="utf-8").read().splitlines()
out = [("ALLOWED_ORIGINS=" + new) if l.startswith("ALLOWED_ORIGINS=") else l for l in lines]
open(path, "w", encoding="utf-8").write("\n".join(out) + "\n")
PY
    else
        printf 'ALLOWED_ORIGINS=%s\n' "$NEW" >> "$ENV_FILE"
    fi
    chmod 600 "$ENV_FILE" 2>/dev/null
    echo "已更新 ALLOWED_ORIGINS："
    printf '%s' "$NEW" | tr ',' '\n' | sed 's/^/  /'
    log_line "ALLOWED_ORIGINS 更新为 ${NEW}"
fi

if [ "${1:-}" = "--apply" ]; then
    echo "→ 重建 api 容器使其生效…"
    if $DK compose -p caiyun --env-file "$ENV_FILE" -f "$COMPOSE_FILE" up -d backend-api >/dev/null 2>&1; then
        echo "  已重建 backend-api"
        # nginx 只在启动时解析一次上游域名（backend-api），api 换了 IP 后
        # 不重启 frontend 就会一直 502 Host is unreachable。踩过一次。
        $DK restart caiyun-frontend >/dev/null 2>&1 && echo "  已重启 frontend 重新解析上游"
    else
        echo "  重建失败，手动执行 manage.sh restart"
    fi
fi
