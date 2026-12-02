#!/bin/bash
# caiyun-watch.sh — 跑批实时进度（P1）
#
# 为什么不做成"第 12/32 个任务"
# ---------------------------
# 上游是「整批跑完才一次性写 task_logs」（实测 20:41:26–29 三秒内写入 5 条），
# 中途查库拿不到任务计数。真实可用的信号只有两路：
#   数据库  operations.status        → 谁在跑、跑了多久（权威）
#   日志    worker stdout            → 当前在做什么（细节）
# 所以这里显示「账号维度进度 + 当前动作」，不给假的百分比。
#
# 用法
#   caiyun-watch.sh              # 持续刷新，Ctrl-C 退出
#   caiyun-watch.sh --once       # 只打印一帧
#   caiyun-watch.sh --since 40m  # 用更长的日志窗口统计
set -u
export LC_ALL="${LC_ALL:-C.UTF-8}"
. "$(dirname "$0")/caiyun-env.sh"

ONCE=0
SINCE="45m"
while [ $# -gt 0 ]; do
    case "$1" in
        --once) ONCE=1; shift ;;
        --since) SINCE="${2:-45m}"; shift 2 ;;
        *) shift ;;
    esac
done

strip_ansi() { sed -e 's/\x1b\[[0-9;]*m//g'; }

frame() {
    local running queued started finished total elapsed started_ts now act batch_note cur_acct

    running="$(sql "select count(*) from operations where status='running'" 2>/dev/null)"
    queued="$(sql "select count(*) from operations where status='queued'" 2>/dev/null)"
    total="$(sql "select count(*) from accounts where is_active=1 and deleted_at is null" 2>/dev/null)"
    started_ts="$(sql "select ifnull(min(cast(unix_timestamp(started_at) as signed)),0) from operations where status='running'" 2>/dev/null)"

    : "${running:=0}"; : "${queued:=0}"; : "${total:=?}"; : "${started_ts:=0}"

    now="$(date +%s)"
    elapsed=""
    [ "${started_ts:-0}" -gt 0 ] 2>/dev/null && elapsed=$(( (now - started_ts) / 60 ))

    local raw body
    raw="$($DK logs --since "$SINCE" caiyun-worker 2>&1 | strip_ansi)"

    # 有「开始执行第 N 批」就把统计范围收窄到这一批；手工单账号触发没有这行，就统计整窗
    local scope
    if printf '%s\n' "$raw" | grep -q '开始执行第'; then
        scope="$(printf '%s\n' "$raw" | awk '/开始执行第/ {n=NR} {a[NR]=$0} END {if (n) for (i=n; i<=NR; i++) print a[i]}')"
        batch_note="按最后一轮批次统计"
    else
        scope="$raw"
        batch_note="按最近 ${SINCE} 日志统计"
    fi

    # 两条代码路径的日志不同：
    #   每日批次  → [Worker N] 开始执行账号 X 的任务 / 账号 X 任务执行完成
    #   队列触发  → 任务开始: X_all_tasks / 任务完成|任务失败: X_all_tasks
    # 两个都算，取较大的那个口径。
    started="$(printf '%s\n' "$scope" | grep -cE '开始执行账号|任务开始:')"
    finished="$(printf '%s\n' "$scope" | grep -cE '任务执行完成|任务完成:|任务失败:')"
    cur_acct="$(printf '%s\n' "$scope" | grep -oE '任务开始: [0-9]+_|开始执行账号 [0-9]+' | tail -n 1 | grep -oE '[0-9]+')"

    act="$(printf '%s\n' "$scope" \
        | grep -E '服务端确认任务已完成|任务尚未确认完成|任务进度更新|已领取|正在' \
        | tail -n 1 \
        | sed -E 's/^[[:space:]]+//; s/^\[[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}\] //; s/^[0-9]{4}\/[0-9]{2}\/[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} //; s/^\{.*"msg":"//; s/","time".*$//; s/ \| build=.*$//')"
    [ ${#act} -gt 76 ] && act="${act:0:76}…"

    printf '\033[H\033[2J'
    printf '云盘助手 · 跑批实时进度            %s\n' "$(date '+%H:%M:%S')"
    printf '────────────────────────────────────────────────────────\n'
    if [ "$running" -gt 0 ] 2>/dev/null; then
        printf '状态      : 运行中%s\n' "$([ "$queued" -gt 0 ] && echo "（另有 ${queued} 个排队）")"
    elif [ "$queued" -gt 0 ] 2>/dev/null; then
        printf '状态      : 排队中（%s 个待执行）\n' "$queued"
    else
        printf '状态      : 空闲（没有进行中的批次）\n'
    fi
    printf '账号进度  : %s 已结束 / %s 已启动   %s\n' "$finished" "$started" "$batch_note"
    printf '激活账号  : 共 %s 个%s\n' "$total" "${cur_acct:+    当前账号: ${cur_acct}}"
    [ -n "$elapsed" ] && printf '已用时    : 约 %s 分钟\n' "$elapsed"
    printf '最近动作  : %s\n' "${act:-（暂无）}"
    printf '────────────────────────────────────────────────────────\n'
    printf '提示：整批跑完才写库，网页云朵数中途不动是正常的；单账号约 15–25 分钟。\n'
    printf '      Ctrl-C 退出。\n'
}

if [ "$ONCE" = "1" ]; then
    frame
    exit 0
fi

trap 'printf "\033[?25h"; echo; exit 0' INT TERM
printf '\033[?25l'
while true; do
    frame
    sleep 3
done
