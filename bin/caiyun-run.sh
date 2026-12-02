#!/bin/bash
# caiyun-run.sh — 立刻触发跑批（不用等到定时点）
#
# 走官方 HTTP 接口而不是直接塞队列，这样 operation 记录、SSE 推送、
# 前端「后台任务」角标的行为和手动点按钮完全一致。
#
# 管理员密码来源（按优先级）：
#   1) $VAR_DIR/admin.pass 文件（推荐，Web 上改过密码后写这里）
#   2) .env 里的 BOOTSTRAP_ADMIN_PASSWORD（只在从未改过密码时有效）
#
# 用法
#   caiyun-run.sh               # 触发所有激活账号
#   caiyun-run.sh 6             # 只触发账号 6
set -u
. "$(dirname "$0")/caiyun-env.sh"

PORT="$(env_get CAIYUN_HTTP_PORT)"; [ -z "$PORT" ] && PORT=8790
BASE="http://127.0.0.1:${PORT}"

PASS=""
[ -f "${VAR_DIR}/admin.pass" ] && PASS="$(head -n 1 "${VAR_DIR}/admin.pass" | tr -d '\r\n')"
[ -z "$PASS" ] && PASS="$(env_get BOOTSTRAP_ADMIN_PASSWORD)"
[ -z "$PASS" ] && { echo "找不到管理员密码：写入 ${VAR_DIR}/admin.pass" >&2; exit 1; }

JAR="$(mktemp)"
trap 'rm -f "$JAR"' EXIT

code="$(curl -s -o /dev/null -w '%{http_code}' -c "$JAR" -X POST \
    -H 'Content-Type: application/json' \
    --data-binary "$(python3 -c 'import json,sys; print(json.dumps({"username":"admin","password":sys.argv[1]}))' "$PASS")" \
    "${BASE}/api/v1/auth/login" 2>/dev/null)"

if [ "$code" != "200" ]; then
    echo "登录失败（HTTP ${code}）：管理员密码不对。请在 Web 里确认后写进 ${VAR_DIR}/admin.pass" >&2
    exit 1
fi

CSRF="$(awk -F'\t' '/csrf_token/{print $7}' "$JAR" | tail -n 1)"

if [ -n "${1:-}" ]; then
    IDS="$1"
else
    IDS="$(curl -s -b "$JAR" "${BASE}/api/v1/accounts" 2>/dev/null \
        | python3 -c 'import json,sys
d=json.load(sys.stdin)
data=d.get("data") or {}
items=data.get("accounts") or data.get("items") or d.get("accounts") or []
print(" ".join(str(i["id"]) for i in items if i.get("is_active",True)))' 2>/dev/null)"
fi

[ -z "$IDS" ] && { echo "没有可用账号（先在 Web 界面添加）" >&2; exit 1; }

for id in $IDS; do
    r="$(curl -s -o /dev/null -w '%{http_code}' -X POST -b "$JAR" \
        -H "X-CSRF-Token: ${CSRF}" "${BASE}/api/v1/accounts/${id}/trigger" 2>/dev/null)"
    case "$r" in
        200|201|202) echo "账号 ${id} 已排队（HTTP ${r}）" ;;
        *)           echo "账号 ${id} 触发失败（HTTP ${r}）" ;;
    esac
done

echo
echo "看实时进度：  ./manage.sh watch"
echo "跑完会自动推送汇总（需已 install-cron 或手动 ./manage.sh report --flush）"
