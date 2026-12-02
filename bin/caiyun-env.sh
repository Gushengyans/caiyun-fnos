#!/bin/bash
# 云盘助手运维脚本共享环境（被 bin/*.sh 与 manage.sh source）
#
# 设计要点：
#   1. 同时支持两种布局——手工部署（.env 在应用目录）和 FPK 安装（.env 在
#      /volN/@appdata/caiyun）。所有路径都现场推导，不写死卷号。
#   2. MySQL 口令走 MYSQL_PWD 环境变量而不是 -p 参数，避免出现在 ps 里、
#      也不会每次都刷 "Using a password on the command line" 警告。
#   3. 推送渠道按优先级自动挑：WxPusher（用户现役主通道）> 通用 webhook。
#      凭据缺失时不报错、只落盘，绝不让「通知发不出去」影响主流程。

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$(cd "${SCRIPTS_DIR}/.." && pwd)"

APPNAME="caiyun"

_resolve_var_dir() {
    local v
    # FPK 安装布局：状态在 /volN/@appdata/caiyun
    for v in /vol[0-9]*; do
        if [ -d "${v}/@appdata/${APPNAME}" ]; then
            printf '%s' "${v}/@appdata/${APPNAME}"
            return 0
        fi
    done
    # 手工部署布局：.env 与 compose 同目录
    printf '%s' "$APP_DIR"
}

VAR_DIR="${CAIYUN_VAR_DIR:-$(_resolve_var_dir)}"
ENV_FILE="${VAR_DIR}/.env"
STATE_DIR="${VAR_DIR}/state"
LOG_FILE="${VAR_DIR}/scripts.log"
BACKUP_DIR="${VAR_DIR}/backups"
COMPOSE_FILE="${APP_DIR}/compose/docker-compose.yml"
[ -f "$COMPOSE_FILE" ] || COMPOSE_FILE="${APP_DIR}/docker-compose.yml"

# docker 命令：root 直接用，普通用户退回 sudo -n
if [ "$(id -u)" = "0" ] || docker ps >/dev/null 2>&1; then
    DK="docker"
else
    DK="sudo -n docker"
fi

env_get() { sed -n "s/^$1=//p" "$ENV_FILE" 2>/dev/null | tail -n 1; }

MYSQL_PW="${MYSQL_PW:-$(env_get MYSQL_ROOT_PASSWORD)}"

log_line() {
    mkdir -p "$VAR_DIR" 2>/dev/null
    printf '[%s] %s\n' "$(date '+%F %T')" "$*" >> "$LOG_FILE" 2>/dev/null
}

# sql <SQL>  输出制表符分隔、无表头的行
sql() {
    [ -n "$MYSQL_PW" ] || { log_line "缺少 MYSQL_ROOT_PASSWORD"; return 1; }
    # 末尾 < /dev/null 是必须的：docker exec -i 会把调用方 stdin 里的剩余内容
    # 全部吃掉，在 while read 循环里调用 sql 会直接截断循环（踩过）。
    $DK exec -i -e MYSQL_PWD="$MYSQL_PW" caiyun-mysql \
        mysql -uroot --default-character-set=utf8mb4 -N -B -e "use caiyun; $1" 2>/dev/null < /dev/null
}

# 手机号脱敏：138****1234
mask_phone() {
    local p="$1"
    if [ ${#p} -ge 7 ]; then
        printf '%s****%s' "${p:0:3}" "${p: -4}"
    else
        printf '%s' "$p"
    fi
}

# 载入通知配置（notify.json）为 N_* 变量。
# 面板（notify-admin）改的就是这份文件，脚本这边只读，保证"面板配置立即生效"。
cfg_load() {
    local out
    out="$(CAIYUN_VAR_DIR="$VAR_DIR" python3 "$SCRIPTS_DIR/notify-config.py" env 2>/dev/null)" || out=""
    if [ -z "$out" ]; then
        log_line "读取 notify.json 失败，退回默认配置"
        N_ENABLED=1; N_CHANNEL=wxpusher; N_APPTOKEN=""; N_UIDS=""; N_WEBHOOK=""
        N_EV_BATCH=1; N_EV_AUTOTUNE=1; N_EV_ANOMALY=1
        N_IDLE=180; N_LOOKBACK=12; N_SKIP="migu_noon,migu_night"
        N_AT_ENABLED=1; N_AT_DAYS=3
        return 0
    fi
    eval "$out"
    # 面板写出的 notify.json 是 root:600。非 root 进程读不到时不能拿默认值
    # 假装知道配置，更不能去覆盖它——这里明确降级为"不推送"并记日志。
    if [ "${N_STATE:-ok}" = "unreadable" ]; then
        log_line "notify.json 读取被拒（权限），本次不推送；请用 root 运行或用面板修改"
        N_ENABLED=0
    fi
}

# push <标题> <正文> [事件名]
#   事件名用于面板里按事件开关（batch_summary / autotune / anomaly）
#   返回：0 已发送；2 未启用或无渠道（不记失败）；1 发送失败（落盘兜底）
push() {
    local title="$1" body="$2" event="${3:-}" rc=0 tag=""
    [ -n "$event" ] && tag="[$event]"
    mkdir -p "$VAR_DIR" 2>/dev/null
    if [ -n "$event" ]; then
        CAIYUN_VAR_DIR="$VAR_DIR" python3 "$SCRIPTS_DIR/notify_push.py" --event "$event" "$title" "$body" >/dev/null 2>&1
        rc=$?
    else
        CAIYUN_VAR_DIR="$VAR_DIR" python3 "$SCRIPTS_DIR/notify_push.py" "$title" "$body" >/dev/null 2>&1
        rc=$?
    fi
    case "$rc" in
        0) log_line "已推送${tag}: $title"; return 0 ;;
        2) log_line "未推送${tag}（通知关闭或无渠道）: $title"; return 2 ;;
    esac
    # 发送失败才落盘，避免消息丢失；关掉通知时不该产生垃圾文件
    mkdir -p "$STATE_DIR" 2>/dev/null
    printf '[%s] %s\n%s\n\n' "$(date '+%F %T')" "$title" "$body" >> "$STATE_DIR/undelivered.log" 2>/dev/null
    log_line "推送失败${tag}，已落盘: $title"
    return 1
}
