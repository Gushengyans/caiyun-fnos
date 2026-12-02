#!/bin/bash
# caiyun-report.sh — 跑批结束推送（P0-1）
#
# 解决什么问题
# ------------
# 一次完整跑批 15–25 分钟，期间界面云朵数不动、状态一直"处理中"，人只能反复刷新。
# 而且上游有个坑：只要批次里有任意一个子任务失败，整个 operation 就被标成
# failed（哪怕 22/32 都成功），所以「只看 operation.status」会天天报失败、毫无信息量。
# 这里改为解析 task_logs 的真实成功/待办/失败分布。
#
# 为什么带"静默期"
# ----------------
# 每个账号是一个独立 operation，5 个账号会先后结束。逐条推送一天要收 5 条消息，
# 所以先攒起来，等所有账号都静默 REPORT_IDLE_SEC（默认 180 秒）后合并成一条。
#
# 用法
#   caiyun-report.sh            # 正常 tick（cron 每 5 分钟）
#   caiyun-report.sh --flush    # 立刻合并推送，不等静默期
#   caiyun-report.sh --dry-run  # 只打印消息内容，不推送
#   caiyun-report.sh --test     # 发一条测试消息，验证推送通道
set -u
. "$(dirname "$0")/caiyun-env.sh"

MODE="${1:-tick}"
cfg_load
# 面板可在 /notify 页面改这些；环境变量仍可临时覆盖
IDLE_SEC="${REPORT_IDLE_SEC:-${N_IDLE:-180}}"
SKIP_TYPES="${REPORT_SKIP_TYPES:-${N_SKIP:-migu_noon,migu_night}}"
LOOKBACK_H="${REPORT_LOOKBACK_HOURS:-${N_LOOKBACK:-12}}"

mkdir -p "$STATE_DIR" 2>/dev/null
PENDING_FILE="${STATE_DIR}/pending_ops"
REPORTED_FILE="${STATE_DIR}/reported_ops"
LASTNEW_FILE="${STATE_DIR}/last_new"

touch "$PENDING_FILE" "$REPORTED_FILE" 2>/dev/null
NOW="$(date +%s)"

# --dry-run 只是预演：绝不能写真实队列，否则稍后 cron 会把同一批再推一遍。
if [ "$MODE" = "--dry-run" ]; then
    WORK_PENDING="$(mktemp)"
    cp -f "$PENDING_FILE" "$WORK_PENDING" 2>/dev/null || : > "$WORK_PENDING"
    DRY_LASTNEW="$(mktemp)"
    cp -f "$LASTNEW_FILE" "$DRY_LASTNEW" 2>/dev/null || echo 0 > "$DRY_LASTNEW"
    WORK_LASTNEW="$DRY_LASTNEW"
    trap 'rm -f "$WORK_PENDING" "$DRY_LASTNEW"' EXIT
else
    WORK_PENDING="$PENDING_FILE"
    WORK_LASTNEW="$LASTNEW_FILE"
fi

if [ "$MODE" = "tick" ] && [ "${N_ENABLED:-1}" != "1" ]; then
    exit 0
fi

if [ "$MODE" = "--test" ]; then
    if push "【云盘助手】推送通道测试" "如果你看到这条消息，说明跑批完成推送已经接通。$(date '+%F %T')"; then
        echo "测试消息已推送"
    else
        case "$?" in
            2) echo "通知未启用或渠道未配置：改 ${VAR_DIR}/notify.json，或打开面板 /notify/ 设置" ;;
            *) echo "推送失败，详情看 ${LOG_FILE}" ;;
        esac
    fi
    exit 0
fi

# ---------- 1. 收集新完成的 operation ----------
# 注意：IFS=$'\\t' 会把连续 tab 当空白折叠（tab 属于 IFS 空白类），
# 手机号/备注为空时字段会整体左移。所以统一用 concat_ws('|', ...) 输出单字段。
NEW="$(
    sql "select concat_ws('|', o.id, o.account_id, ifnull(a.phone,''), ifnull(a.remark,''),
                          ifnull(a.cloud_count,0),
                          cast(unix_timestamp(o.started_at) as signed),
                          cast(unix_timestamp(o.completed_at) as signed))
         from operations o left join accounts a on a.id = o.account_id
         where o.status not in ('queued','running')
           and o.completed_at is not null
           and o.completed_at >= now() - interval ${LOOKBACK_H} hour
         order by o.completed_at"
)"

if [ -n "$NEW" ]; then
    while IFS='|' read -r oid aid phone remark cloud st et; do
        [ -z "$oid" ] && continue
        # started_at 为空的 operation 从没真正跑过（比如排队时被去重掉），没有统计意义
        [ "${st:-0}" = "0" ] && continue
        grep -qF "$oid|" "$WORK_PENDING" 2>/dev/null && continue
        grep -qxF "$oid" "$REPORTED_FILE" 2>/dev/null && continue
        printf '%s|%s|%s|%s|%s|%s|%s\n' "$oid" "$aid" "$phone" "$remark" "$cloud" "$st" "$et" >> "$WORK_PENDING"
        echo "$NOW" > "$WORK_LASTNEW"
        log_line "捕获新完成 operation: $oid (account=$aid)"
    done <<< "$NEW"
fi

[ -s "$WORK_PENDING" ] || { [ "$MODE" != "tick" ] && echo "没有待推送的跑批"; exit 0; }

LASTNEW="$(cat "$WORK_LASTNEW" 2>/dev/null || echo 0)"
QUIET=$(( NOW - LASTNEW ))
if [ "$MODE" = "tick" ] && [ "$QUIET" -lt "$IDLE_SEC" ]; then
    log_line "待推送 $(wc -l < "$WORK_PENDING") 条，静默 ${QUIET}s < ${IDLE_SEC}s，继续等待"
    exit 0
fi

# ---------- 2. 组装消息 ----------
BODY=""
TOTAL_OK=0; TOTAL_PEND=0; TOTAL_FAIL=0; TOTAL_CLOUD=0; N=0; SKIPPED=0; REPORTED_N=0; ANOMALY_N=0
IDS=""

# 同一账号可能有多条 operation（批次失败后重试、手动补跑），
# 只保留最后完成的那一条，否则会重复统计、消息也乱。
declare -A LATEST=()
declare -A ORDER=()
while IFS='|' read -r oid aid phone remark cloud st et; do
    [ -z "$oid" ] && continue
    [ "${aid:-0}" = "0" ] && continue
    if [ -z "${LATEST[$aid]:-}" ]; then
        ORDER[$N]="$aid"
        N=$(( N + 1 ))
    fi
    LATEST[$aid]="${oid}|${phone}|${remark}|${cloud}|${st}|${et}"
    IDS="${IDS}${oid}"$'\n'
done < "$WORK_PENDING"
ACCT="$N"

i=0
while [ "$i" -lt "$N" ]; do
    aid="${ORDER[$i]}"
    i=$(( i + 1 ))
    IFS='|' read -r oid phone remark cloud st et <<< "${LATEST[$aid]}"

    win_end=$(( ${et:-0} + 120 ))
    agg="$(sql "select concat_ws('|', status, count(*), ifnull(sum(cloud_gained),0))
                from task_logs
                where deleted_at is null
                  and account_id = ${aid}
                  and created_at between from_unixtime(${st:-0}) and from_unixtime(${win_end})
                group by status")"

    # 该窗口内实际跑过哪些任务
    types="$(sql "select ifnull(group_concat(distinct task_type),'') from task_logs
                  where deleted_at is null and account_id = ${aid}
                    and created_at between from_unixtime(${st:-0}) and from_unixtime(${win_end})")"

    # 窗口内没有任何任务记录：
    #   跑了几十秒就走完的 -> 咪咕那种窗口任务，跳过即可
    #   跑了很久却没有记录  -> 属于异常（例如 token 失效、批次直接中断），必须报出来
    if [ -z "$types" ]; then
        _dur=$(( ${et:-0} - ${st:-0} ))
        if [ "$_dur" -lt 120 ]; then
            log_line "跳过 operation ${oid}：窗口内无任务记录且仅耗时 ${_dur}s（窗口任务）"
            SKIPPED=$(( SKIPPED + 1 ))
            continue
        fi
        types="__NO_TASK_RECORD__"
        ANOMALY_N=$(( ANOMALY_N + 1 ))
        log_line "operation ${oid} 耗时 ${_dur}s 但无任务记录，按异常推送"
    fi
    _only_skip=1
    [ "$types" = "__NO_TASK_RECORD__" ] && _only_skip=0
    for _t in $(printf '%s' "$types" | tr ',' ' '); do
        case ",${SKIP_TYPES}," in
            *",${_t},"*) : ;;
            *) _only_skip=0; break ;;
        esac
    done
    if [ "$_only_skip" = "1" ]; then
        log_line "跳过 operation ${oid}：只含窗口任务（${types}）"
        SKIPPED=$(( SKIPPED + 1 ))
        continue
    fi

    REPORTED_N=$(( REPORTED_N + 1 ))
    ok=0; pend=0; fail=0; gained=0
    while IFS='|' read -r st2 c g; do
        [ -z "$st2" ] && continue
        case "$st2" in
            success) ok="${c:-0}" ;;
            pending) pend="${c:-0}" ;;
            failed)  fail="${c:-0}" ;;
        esac
        gained=$(( gained + ${g:-0} ))
    done <<< "$agg"

    fails="$(sql "select ifnull(group_concat(distinct task_type order by task_type separator '、'),'')
                  from task_logs
                  where deleted_at is null
                    and account_id = ${aid} and status = 'failed'
                    and created_at between from_unixtime(${st:-0}) and from_unixtime(${win_end})")"

    dur=""
    if [ "${st:-0}" -gt 0 ] && [ "${et:-0}" -gt 0 ]; then
        m=$(( (et - st) / 60 ))
        [ "$m" -lt 1 ] && m=1
        dur="⏱${m}分"
    fi

    who="$(mask_phone "$phone")"
    [ -n "${remark:-}" ] && who="${who}（${remark}）"

    BODY="${BODY}▪ ${who} ${dur}
  云朵 +${gained} → 当前 ${cloud:-?}
  成功 ${ok} · 待办 ${pend} · 失败 ${fail}
"
    [ "$types" = "__NO_TASK_RECORD__" ] && BODY="${BODY}  ⚠ 本次无任何任务记录，请查看 worker 日志
"
    [ -n "$fails" ] && BODY="${BODY}  失败项：${fails}
"

    TOTAL_OK=$(( TOTAL_OK + ok ))
    TOTAL_PEND=$(( TOTAL_PEND + pend ))
    TOTAL_FAIL=$(( TOTAL_FAIL + fail ))
    TOTAL_CLOUD=$(( TOTAL_CLOUD + gained ))
done

ACCT="$REPORTED_N"
if [ "$ACCT" = "0" ]; then
    if [ "$MODE" = "--dry-run" ]; then
        echo "没有需要推送的跑批（${SKIPPED} 个操作均为咪咕窗口任务或无任务记录）"
        exit 0
    fi
    : > "$WORK_PENDING"
    printf '%s' "$IDS" >> "$REPORTED_FILE"
    tail -n 500 "$REPORTED_FILE" > "${REPORTED_FILE}.tmp" 2>/dev/null && mv -f "${REPORTED_FILE}.tmp" "$REPORTED_FILE"
    log_line "本批无可汇总内容（跳过 ${SKIPPED} 个窗口任务），已清理队列、不推送"
    exit 0
fi

TITLE="【移动云盘】$(date '+%m-%d %H:%M') 跑批完成 ${ACCT} 个账号"
BODY="${BODY}
合计：云朵 +${TOTAL_CLOUD} · 成功 ${TOTAL_OK} · 待办 ${TOTAL_PEND} · 失败 ${TOTAL_FAIL}
（待办=等时间窗或需下次继续，不是失败）"

if [ "$MODE" = "--dry-run" ]; then
    printf '%s\n\n%s\n' "$TITLE" "$BODY"
    echo "（--dry-run：未推送、未清理待推送队列）"
    exit 0
fi

if [ "${ANOMALY_N:-0}" -gt 0 ] && [ "${ANOMALY_N:-0}" = "$ACCT" ]; then
    push "$TITLE" "$BODY" anomaly
else
    push "$TITLE" "$BODY" batch_summary
fi

# ---------- 3. 记账：已推送的 operation 不再重复 ----------
: > "$PENDING_FILE"
printf '%s' "$IDS" >> "$REPORTED_FILE"
# 只保留最近 500 条，避免状态文件无限增长
tail -n 500 "$REPORTED_FILE" > "${REPORTED_FILE}.tmp" 2>/dev/null && mv -f "${REPORTED_FILE}.tmp" "$REPORTED_FILE"
log_line "已推送跑批汇总：${ACCT} 个账号，云朵 +${TOTAL_CLOUD}，失败 ${TOTAL_FAIL}"
exit 0
