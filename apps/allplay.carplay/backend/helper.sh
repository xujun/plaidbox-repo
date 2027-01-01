#!/bin/bash
# AllPlay (CarPlay) controller for PlaidBox (L4).
# 载荷随包安装在持久目录；每次开机把载荷铺回 /tmp/allplay-tesla 并调用上游 restart_media.sh。
# 上游脚本把运行目录写死为 /tmp/allplay-tesla，故这里不做软链接，直接就地复制（1.9MB，秒级）。
set -uo pipefail
exec 6>&- 7>&- 8>&- 9>&- 2>/dev/null || true

APP_ID="allplay.carplay"
PKG_DIR="/opt/games/usr/appstore/webapps/${APP_ID}"
[ -d "$PKG_DIR" ] || PKG_DIR="/opt/games/usr/appstore/services/${APP_ID}"
PAYLOAD="${PKG_DIR}/payload/allplay-tesla"
DATA_DIR="/opt/games/var/Plugin.${APP_ID}"
RUN_DIR="/run/appstore/services/${APP_ID}"

STAGE="/tmp/allplay-tesla"
LOG="${RUN_DIR}/allplay-control.log"
START_LOG="${RUN_DIR}/start.log"
LAST_START="${RUN_DIR}/last_start"
LAST_ERR="${RUN_DIR}/last_error"
STAGED_VER="${DATA_DIR}/staged.version"
LOCK_DIR="${RUN_DIR}/.stage.lock"

mkdir -p "$DATA_DIR" "$RUN_DIR" 2>/dev/null || true
[ -d "$(dirname "$LOG")" ] && [ -w "$(dirname "$LOG")" ] || LOG="/tmp/allplay-control.log"
exec 2>>"$LOG"
# PlaidBox 的 exec 通道是 `timeout ... 2>&1`，stderr 会被合并进 stdout；
# 这里把真 stdout 存到 fd3，再把 1 指向日志，保证调用方只收到最后那一行 JSON。
exec 3>&1 1>&2

log() { printf '%s %s\n' "$(date -Iseconds)" "$*" >>"$LOG" 2>/dev/null || true; }
set_err() { printf '%s\n' "$1" >"$LAST_ERR" 2>/dev/null || true; log "ERROR $1"; }
clear_err() { rm -f "$LAST_ERR" 2>/dev/null || true; }

json_escape() { sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\r//g' -e 's/\t/ /g'; }
tail_json() {
    tail -n 40 "$1" 2>/dev/null | json_escape | awk 'BEGIN{ORS=""}{print $0 "\\n"}'
}

payload_version() { tr -d '[:space:]' < "${PKG_DIR}/payload/VERSION" 2>/dev/null; }
staged_version()  { tr -d '[:space:]' < "$STAGED_VER" 2>/dev/null; }
core_pids()       { pgrep -f "${STAGE}/bin/carplay-allplay" 2>/dev/null | tr '\n' ' '; }
all_pids()        { pgrep -f "${STAGE}/bin/" 2>/dev/null | tr '\n' ' '; }
is_running()      { [ -n "$(core_pids)" ]; }

take_lock() {
    local i=0
    while ! mkdir "$LOCK_DIR" 2>/dev/null; do
        i=$((i + 1))
        [ "$i" -lt 60 ] || return 1
        sleep 0.5
    done
    return 0
}
drop_lock() { rmdir "$LOCK_DIR" 2>/dev/null || true; }

# /tmp 运行态里的配对状态镜像回持久目录，重启后还能还原
sync_state_out() {
    if [ -d "${STAGE}/phone-state" ]; then
        rm -rf "${DATA_DIR}/phone-state.tmp"
        if cp -a "${STAGE}/phone-state" "${DATA_DIR}/phone-state.tmp" 2>/dev/null; then
            rm -rf "${DATA_DIR}/phone-state"
            mv "${DATA_DIR}/phone-state.tmp" "${DATA_DIR}/phone-state"
        else
            rm -rf "${DATA_DIR}/phone-state.tmp"
        fi
    fi
}

check_payload() {
    [ -d "$PAYLOAD" ] || { set_err PAYLOAD_MISSING; return 1; }
    local f
    for f in restart_media.sh PROC_ICE_X_REBOOT.py bin/carplay-allplay bin/carplay-view \
             bin/allplay-rootd bin/allplay-usb apps/AllPlayView/app.conf \
             apps/AllPlayView/allplay.png apps/AllPlayView/libAllPlayView.so \
             inject/allplay_sched4.so inject/ptrace_call; do
        [ -s "${PAYLOAD}/${f}" ] || { set_err "PAYLOAD_INCOMPLETE:${f}"; return 1; }
    done
    return 0
}

# 把载荷铺到 /tmp/allplay-tesla；$1=force 强制重铺（用于版本升级或修复）
stage_payload() {
    local force="${1:-}" pv
    pv="$(payload_version)"; [ -n "$pv" ] || pv="unknown"
    if [ "$force" != "force" ] && [ "$(staged_version)" = "$pv" ] && [ -f "${STAGE}/restart_media.sh" ]; then
        return 0
    fi
    check_payload || return 1
    take_lock || { set_err STAGE_BUSY; return 1; }
    sync_state_out
    rm -rf "$STAGE"
    if ! mkdir -p "$STAGE"; then drop_lock; set_err STAGE_CREATE_FAILED; return 1; fi
    if ! cp -a "${PAYLOAD}/." "$STAGE/" 2>>"$LOG"; then
        drop_lock; set_err STAGE_COPY_FAILED; return 1
    fi
    chmod 755 "${STAGE}/restart_media.sh" "${STAGE}/inject/ptrace_call" 2>/dev/null || true
    chmod 755 "${STAGE}/bin/"* 2>/dev/null || true
    if [ -d "${DATA_DIR}/phone-state" ]; then
        rm -rf "${STAGE}/phone-state"
        cp -a "${DATA_DIR}/phone-state" "${STAGE}/phone-state" 2>/dev/null || true
    fi
    printf '%s\n' "$pv" > "$STAGED_VER"
    drop_lock
    log "staged payload ${pv} -> ${STAGE}"
    return 0
}

start_allplay() {
    if is_running; then clear_err; return 0; fi
    take_lock || { set_err START_BUSY; return 1; }
    if ! stage_payload ""; then drop_lock; return 1; fi
    log "restart_media.sh begin"
    if ! ( cd "$STAGE" && /bin/sh "${STAGE}/restart_media.sh" ) >>"$START_LOG" 2>&1; then
        drop_lock
        sed -n '$p' "$START_LOG" 2>/dev/null | grep -q 'already in progress' && { set_err START_IN_PROGRESS; return 1; }
        set_err START_FAILED
        return 1
    fi
    date +%s > "$LAST_START"
    drop_lock
    if is_running; then clear_err; log "allplay running"; return 0; fi
    set_err START_NO_PROCESS
    return 1
}

stop_allplay() {
    log "stop requested"
    sync_state_out
    if command -v sv >/dev/null 2>&1; then
        sv -w 10 down allplay >>"$LOG" 2>&1 || true
    fi
    local p
    for p in $(all_pids); do
        kill "$p" 2>/dev/null || true
    done
    return 0
}

print_status() {
    local pv sv staged running pids have_state pair_n tail last_err last_start ctx
    pv="$(payload_version)"; sv="$(staged_version)"
    [ -f "${STAGE}/restart_media.sh" ] && staged=true || staged=false
    is_running && running=true || running=false
    pids="$(all_pids)"; pids="${pids% }"
    [ -d "${DATA_DIR}/phone-state" ] && have_state=true || have_state=false
    pair_n=$(ls -1 "${DATA_DIR}/phone-state" 2>/dev/null | wc -l | tr -d ' ')
    tail="$(tail_json "${STAGE}/restart_media.log")"
    last_err="$(cat "$LAST_ERR" 2>/dev/null | json_escape)"
    last_start="$(cat "$LAST_START" 2>/dev/null | tr -d '[:space:]')"
    ctx="${1:-status}"
    printf '{"ok":true,"context":"%s","app_id":"%s","payload_version":"%s","staged_version":"%s","staged":%s,"running":%s,"pids":"%s","phone_state":%s,"pair_files":%s,"last_start_epoch":"%s","last_error":"%s","log_tail":"%s"}\n' \
        "$ctx" "$APP_ID" "$pv" "$sv" "$staged" "$running" "$pids" "$have_state" "$pair_n" "$last_start" "$last_err" "$tail" >&3
}

# 把耗时操作甩到后台，父进程立刻返回状态，绕开 exec 通道的 12s 硬超时
start_detached() {
    local self="$0"
    [ -f "$self" ] || self="$PKG_DIR/backend/helper.sh"
    ( setsid /bin/bash "$self" do-start >/dev/null 2>&1 & ) 2>/dev/null \
        || ( nohup /bin/bash "$self" do-start >/dev/null 2>&1 & ) 2>/dev/null \
        || /bin/bash "$self" do-start >/dev/null 2>&1 &
    return 0
}

cooldown_ok() {
    local last now
    last="$(cat "$LAST_START" 2>/dev/null | tr -d '[:space:]')"
    [ -n "$last" ] || return 0
    now="$(date +%s)"
    [ $((now - last)) -ge 120 ] || return 1
    return 0
}

CMD="${1:-status}"
case "$CMD" in
    boot)
        sync_state_out
        stage_payload "" || exit 0
        start_allplay || exit 0
        exit 0
        ;;
    reconcile)
        sync_state_out
        if [ ! -f "${STAGE}/restart_media.sh" ]; then
            stage_payload "" || exit 0
        fi
        if ! is_running && cooldown_ok; then
            start_allplay || true
        fi
        exit 0
        ;;
    start)
        # exec 通道有 12s 硬超时，而 restart_media.sh 注入 ptrace 通常要十几秒；
        # 所以这里立刻返回，把真正的启动丢到后台，前端靠轮询 status 看结果。
        start_detached
        print_status command
        ;;
    do-start)
        start_allplay || true
        exit 0
        ;;
    restart|repair)
        sync_state_out
        [ "$CMD" = "repair" ] && stage_payload force >/dev/null 2>&1
        stop_allplay
        sleep 1
        start_detached
        print_status command
        ;;
    stop)
        stop_allplay
        clear_err
        print_status command
        ;;
    status)
        print_status status
        ;;
    save-state)
        sync_state_out
        print_status command
        ;;
    on-stop)
        sync_state_out
        exit 0
        ;;
    on-uninstall)
        stop_allplay
        rm -rf "$STAGE" 2>/dev/null || true
        exit 0
        ;;
    *)
        printf '{"ok":false,"error":"UNKNOWN_COMMAND"}\n' >&3
        ;;
esac
exit 0
