#!/bin/bash
# caiyun-autotune.sh — 连败任务自动下架（P0-3）
#
# 为什么需要
# ---------
# 上游活动下线后，对应任务每次跑批都会失败：既浪费时间（每个 30–60 秒），
# 又刷满日志和「失败项」，把真正需要关注的失败埋掉。
# 手工判断一次要去看日志、一个个点开关，这里改成自动。
#
# 判定规则（保守，宁可漏杀不可错杀）
#   - 最近 N 天（默认 3）内，该任务在 ≥N 个不同日期都跑过
#   - 这 N 天里每一天都有 failed
#   - 这 N 天里从来没有 success，也没有 pending
#   → 判定为死任务，自动下架并推送一条说明
#
# 刻意不自动「重新上架」：上游哪天恢复了活动，人工确认后再开，
# 避免来回抖动（开了又关、关了又开）。
#
# 用法
#   caiyun-autotune.sh              # 按规则执行
#   caiyun-autotune.sh --dry-run    # 只报告，不改
#   caiyun-autotune.sh --days 1 --dry-run   # 临时降低门槛看效果
set -u
. "$(dirname "$0")/caiyun-env.sh"

cfg_load
DRY=0
DAYS="${N_AT_DAYS:-3}"
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY=1; shift ;;
        --apply) DRY=0; shift ;;
        --days) DAYS="${2:-3}"; shift 2 ;;
        *) shift ;;
    esac
done

# 面板里关掉自动下架就只做预演，不动任何任务开关
if [ "${N_AT_ENABLED:-1}" != "1" ] && [ "$DRY" != "1" ]; then
    echo "自动下架已在面板中关闭（notify.json → autotune.enabled=false），仅做预演："
    DRY=1
fi

log_line "autotune 开始（days=${DAYS} dry_run=${DRY}）"

# 一次查出所有候选死任务
ROWS="$(
    sql "select task_type, task_name, d, d_fail, d_ok, d_pend from (
            select l.task_type,
                   ifnull(c.task_name, l.task_type) as task_name,
                   count(distinct date(l.created_at)) as d,
                   count(distinct if(l.status='failed',  date(l.created_at), null)) as d_fail,
                   count(distinct if(l.status='success', date(l.created_at), null)) as d_ok,
                   count(distinct if(l.status='pending', date(l.created_at), null)) as d_pend
            from task_logs l
            left join task_configs c on c.task_type = l.task_type and c.deleted_at is null
            where l.deleted_at is null
              and l.created_at >= curdate() - interval ${DAYS} day
            group by l.task_type, c.task_name
         ) t
         where d >= ${DAYS} and d_fail >= ${DAYS} and d_ok = 0 and d_pend = 0
         order by task_type"
)"

if [ -z "$ROWS" ]; then
    echo "没有连败任务（近 ${DAYS} 天无「天天失败且从未成功」的任务）"
    log_line "autotune 结束：无候选"
    exit 0
fi

DISABLED=""
N=0
HIT=0
while IFS=$'\t' read -r ttype tname d dfail dok dpend; do
    [ -z "$ttype" ] && continue
    enabled="$(sql "select is_enabled from task_configs where task_type='${ttype}' and deleted_at is null limit 1")"
    [ "$enabled" = "1" ] || continue

    HIT=$(( HIT + 1 ))
    if [ "$DRY" = "1" ]; then
        echo "[dry-run] 将下架 ${tname}(${ttype})：近 ${d} 天全部失败，无成功"
        continue
    fi

    if sql "update task_configs set is_enabled=0, updated_at=now()
            where task_type='${ttype}' and is_enabled=1 and deleted_at is null" >/dev/null 2>&1; then
        DISABLED="${DISABLED}• ${tname}(${ttype})：近 ${d} 天全部失败
"
        N=$(( N + 1 ))
        log_line "自动下架 ${ttype}（近 ${d} 天连续失败，无成功）"
    else
        log_line "下架 ${ttype} 失败"
    fi
done <<< "$ROWS"

if [ "$DRY" = "1" ]; then
    if [ "$HIT" = "0" ]; then
        echo "没有需要下架的任务"
    else
        echo
        echo "（预演：以上 ${HIT} 个任务会被下架。加 --apply 或去掉 --dry-run 才真正执行）"
    fi
    exit 0
fi

if [ "$N" = "0" ]; then
    echo "没有需要下架的任务"
    exit 0
fi

echo "已自动下架 ${N} 个连败任务"
[ -n "$DISABLED" ] && push "【移动云盘】自动下架 ${N} 个连败任务" "以下任务连续多天全部失败、从未成功，已自动下架（不影响其他任务）：

${DISABLED}
确认是上游活动下线就不用管；若想再试，去「管理 → 任务管理」手动打开。" autotune

exit 0
