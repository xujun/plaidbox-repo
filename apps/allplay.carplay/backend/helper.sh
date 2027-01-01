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
RUNTIME="/run/allplay-tesla"
READY="${RUNTIME}/ready"
SVC="${RUNTIME}/sv/allplay"
SUPERVISE_PID="${SVC}/supervise/pid"
UI_APP="/usr/tesla/UI/apps/AllPlayView"
LOG="${RUN_DIR}/allplay-control.log"
START_LOG="${RUN_DIR}/start.log"
DIAG_LOG="${RUN_DIR}/diag.log"
LAST_START="${RUN_DIR}/last_start"LAST_ERR="${RUN_DIR}/last_error"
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
# 上游 restart_media.sh 从 /tmp/allplay-tesla/bin 里 `cd` 后 exec ./allplay-rootd，
# 进程名（comm）是 allplay-rootd / carplay-allplay，命令行里没有绝对路径，
# 所以只能用 -x 按 comm 匹配，不能按 -f 全路径匹配。
core_pids()       { pgrep -x carplay-allplay 2>/dev/null | tr '\n' ' '; }
all_pids() {
    local n p out=""
    for n in allplay-rootd allplay-usb carplay-allplay carplay-view; do
        p="$(pgrep -x "$n" 2>/dev/null | tr '\n' ' ')"
        [ -z "$p" ] || out="${out}${p}"
    done
    printf '%s' "$out"
}
# 上游跑完会在 /run/allplay-tesla/ready 里写 `rootd usb rx view` 四个 pid，那是最可靠的判据
is_running() {
    [ -s "$READY" ] && return 0
    pgrep -x carplay-allplay >/dev/null 2>&1 && return 0
    pgrep -x allplay-rootd   >/dev/null 2>&1 && return 0
    return 1
}
rootd_alive() { pgrep -x allplay-rootd >/dev/null 2>&1; }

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
    chmod 755 "${STAGE}/inject/"*.so 2>/dev/null || true
    chown -R 0:0 "$STAGE" 2>/dev/null || true
    if id tesla >/dev/null 2>&1; then
        mkdir -p "${STAGE}/phone-state"
        chown -R tesla:tesla "${STAGE}/phone-state" 2>/dev/null || true
        chmod 700 "${STAGE}/phone-state" 2>/dev/null || true
    fi
    if [ -d "${DATA_DIR}/phone-state" ]; then
        rm -rf "${STAGE}/phone-state"
        cp -a "${DATA_DIR}/phone-state" "${STAGE}/phone-state" 2>/dev/null || true
        chown -R tesla:tesla "${STAGE}/phone-state" 2>/dev/null || true
        chmod 700 "${STAGE}/phone-state" 2>/dev/null || true
    fi
    printf '%s\n' "$pv" > "$STAGED_VER"
    drop_lock
    log "staged payload ${pv} -> ${STAGE}"
    return 0
}

# 官方 allplay-deploy.sh 在跑 restart_media.sh 之前会先重启一次 QtCar 清掉旧注入状态。
# 不重启的话，老 QtCar 进程里可能残留上一次失败的 dlopen/ptrace 痕迹，注入永远不生效。
qtcar_restart() {
    command -v sv >/dev/null 2>&1 || { log "sv not found, skip qtcar restart"; return 0; }
    log "sv restart qtcar (pre-deploy)"
    sv restart qtcar >>"$LOG" 2>&1 || log "sv restart qtcar returned nonzero"
    sleep 8
}

# QtCar 只会从 /usr/tesla/UI/apps/AllPlayView 里加载界面插件，rootd 自己会用
# `cp -a ... && mount --bind <overlay> /usr/tesla/UI/apps` 把包内那一份铺上去。
# 车机上这条 mount 实测报 `mount() failed: No such file or directory`（旧挂载残留 /
# 目标目录被重建），rootd 只在自己的 rootd.log 里留一句 preparing failed，
# 结果是 ready / 7000 / socket 全过、插件却永远不出现。
# 这里由 helper 提前替它挂好：bind 不行就退回到“直接复制文件”——rootd 只要能读到
# UI_APP/app.conf 就会跳过挂载，照样继续做 sched4 注入。
prepare_appbox_mount() {
    local abl="${RUN_DIR}/appbox.log" ov rc
    : >"$abl" 2>/dev/null || abl="/tmp/allplay-appbox.log"
    {
        echo "== 目标目录 =="
        ls -ld /usr/tesla/UI /usr/tesla/UI/apps 2>&1
        echo "-- 目标内容 --"
        ls -la /usr/tesla/UI/apps 2>&1 | head -20
        echo "-- /proc/mounts 相关行 --"
        grep -F ' /usr/tesla/UI/apps' /proc/mounts 2>/dev/null || echo "(无)"
        if [ -f "${UI_APP}/app.conf" ]; then
            echo "app.conf 已可见，跳过挂载"
        fi
    } >>"$abl" 2>&1

    if [ -f "${UI_APP}/app.conf" ]; then
        log "appbox already visible, skip mount"
        return 0
    fi

    # 清掉可能残留的绑定挂载，再确保目标目录是新建的 dentry
    timeout 6 umount -l /usr/tesla/UI/apps >>"$abl" 2>&1 || true
    mkdir -p "$UI_APP" >>"$abl" 2>&1 || true

    ov="${STAGE}/ui-apps"
    rm -rf "$ov" >>"$abl" 2>&1 || true
    mkdir -p "$ov" >>"$abl" 2>&1 || true
    cp -a /usr/tesla/UI/apps/. "$ov/" >>"$abl" 2>&1 || echo "警告：复制 /usr/tesla/UI/apps 内容失败" >>"$abl"
    cp -a "${STAGE}/apps/AllPlayView/." "${ov}/AllPlayView/" >>"$abl" 2>&1 \
        || echo "警告：复制 AllPlayView 到 overlay 失败" >>"$abl"
    chmod -R a+rX "$ov" 2>/dev/null || true

    mount --bind "$ov" /usr/tesla/UI/apps >>"$abl" 2>&1; rc=$?
    echo "mount --bind rc=$rc" >>"$abl"
    if [ "$rc" != "0" ]; then
        mount -t none -o bind "$ov" /usr/tesla/UI/apps >>"$abl" 2>&1; rc=$?
        echo "mount -t none -o bind rc=$rc" >>"$abl"
    fi
    if [ "$rc" != "0" ]; then
        mount --rbind "$ov" /usr/tesla/UI/apps >>"$abl" 2>&1; rc=$?
        echo "mount --rbind rc=$rc" >>"$abl"
    fi
    if [ -f "${UI_APP}/app.conf" ]; then
        log "appbox mounted by helper (bind)"
        return 0
    fi

    # 挂不上就直接把文件放进目标目录：rootd 只按 app.conf 是否存在判断
    cp -a "${STAGE}/apps/AllPlayView/." "${UI_APP}/" >>"$abl" 2>&1; rc=$?
    echo "copy fallback rc=$rc" >>"$abl"
    if [ -f "${UI_APP}/app.conf" ]; then
        log "appbox installed by copy (mount unavailable)"
        return 0
    fi
    log "appbox unavailable: mount and copy both failed"
    return 1
}

# 官方脚本成功后都会显式请求打开热点与蓝牙；rootd 没收到请求时不会开 SAP，
# iPhone 就搜不到车机。放在 runit 服务起来之后发。
request_radios() {
    rootd_alive || return 0
    if [ -x "${STAGE}/bin/allplay-rootd" ]; then
        timeout 8 "${STAGE}/bin/allplay-rootd" --request hotspot on >>"$LOG" 2>&1 \
            || log "request hotspot on failed"
        timeout 8 "${STAGE}/bin/allplay-rootd" --request bluetooth on >>"$LOG" 2>&1 \
            || log "request bluetooth on failed"
        log "radio request sent"
    fi
}

start_allplay() {
    if is_running; then clear_err; return 0; fi
    take_lock || { set_err START_BUSY; return 1; }
    if ! stage_payload ""; then drop_lock; return 1; fi
    prepare_appbox_mount
    qtcar_restart
    : >"$START_LOG" 2>/dev/null || true
    log "restart_media.sh begin"
    if ! ( cd "$STAGE" && /bin/sh "${STAGE}/restart_media.sh" ) >>"$START_LOG" 2>&1; then
        drop_lock
        if grep -q 'already in progress' "$START_LOG" 2>/dev/null; then
            set_err START_IN_PROGRESS; return 1
        fi
        if grep -q 'Only AllPlay USB diagnostics started' "$START_LOG" 2>/dev/null; then
            # preflight 没过（PipeWire mediaserver 或 audioctl 不可用），上游只起了诊断用的 allplay-usb
            set_err START_PREFLIGHT_FAILED; return 1
        fi
        if grep -q 'System runit is unavailable' "$START_LOG" 2>/dev/null; then
            set_err START_RUNIT_UNAVAILABLE; return 1
        fi
        if grep -q 'AllPlay startup failed' "$START_LOG" 2>/dev/null; then
            # runit 服务已经起来，但上游的 15 秒 ready 校验没过（ready/socket/7000 端口/UI 插件比对）。
            # 进程可能还活着，这里不清场，交给“诊断日志”看 rootd.log 定位。
            request_radios
            set_err START_NOT_READY
            return 1
        fi
        set_err START_FAILED
        return 1
    fi
    date +%s > "$LAST_START"
    drop_lock
    # restart_media.sh 自己会等到 ready/套接字/7000 端口全部就绪才 exit 0，
    # 所以 rc=0 即视为成功；再给 ready 一点落盘余量。
    local i=0
    while [ "$i" -lt 20 ] && ! is_running; do sleep 1; i=$((i + 1)); done
    if is_running; then
        request_radios
        clear_err; log "allplay running"; return 0
    fi
    set_err START_NO_PROCESS
    return 1
}

stop_allplay() {
    log "stop requested"
    sync_state_out
    if command -v sv >/dev/null 2>&1; then
        sv -w 10 down "$SVC" >>"$LOG" 2>&1 || sv -w 10 down allplay >>"$LOG" 2>&1 || true
    fi
    local p
    for p in $(all_pids); do
        kill "$p" 2>/dev/null || true
    done
    return 0
}

# 诊断报告：把上游日志和关键判据拼成纯文本塞进 log_tail，前端直接显示。
# 必须快（exec 通道 12s 硬超时），每条命令都套 timeout。
diag_report() {
    {
        echo "== 时间 =="; date -Iseconds 2>/dev/null
        echo; echo "== 进程（comm）=="
        ps -eo pid=,ppid=,comm= 2>/dev/null | grep -E 'allplay|carplay' || echo "(无 allplay/carplay 进程)"
        echo; echo "== runsv 服务状态 =="
        if command -v sv >/dev/null 2>&1; then
            timeout 4 sv status "$SVC" 2>&1 || echo "sv status 失败"
        else
            echo "sv 不可用"
        fi
        echo; echo "== supervise/pid =="
        cat "$SUPERVISE_PID" 2>/dev/null || echo "(无)"
        echo; echo "== /run/allplay-tesla/ready =="
        cat "$READY" 2>/dev/null || echo "(缺失)"
        echo; echo "== rootd socket / 7000 端口 =="
        if [ -S /run/allplay-rootd.sock ]; then echo "socket: 存在"; else echo "socket: 缺失"; fi
        timeout 4 ss -ltn 2>/dev/null | grep ':7000 ' || echo "7000: 未监听"
        echo; echo "== QtCar AppBox（/usr/tesla/UI/apps）=="
        ls -ld /usr/tesla/UI /usr/tesla/UI/apps "$UI_APP" 2>&1
        echo "-- 目标目录内容 --"
        ls -la /usr/tesla/UI/apps 2>&1 | head -20
        if grep -qF ' /usr/tesla/UI/apps' /proc/mounts 2>/dev/null; then
            grep -F ' /usr/tesla/UI/apps' /proc/mounts 2>/dev/null | head -3
        else
            echo "bind mount: 未挂载（rootd 没做成 overlay，UI 插件不会被 QtCar 加载）"
        fi
        if [ -f "${UI_APP}/app.conf" ]; then
            echo "app.conf: 可见（rootd 会跳过挂载）"
        else
            echo "app.conf: 不可见"
        fi
        if [ -f "${STAGE}/apps/AllPlayView/libAllPlayView.so" ] && [ -f "${UI_APP}/libAllPlayView.so" ]; then
            if cmp -s "${STAGE}/apps/AllPlayView/libAllPlayView.so" "${UI_APP}/libAllPlayView.so"; then
                echo "libAllPlayView.so: 与 UI 目录一致"
            else
                echo "libAllPlayView.so: 与 UI 目录不一致"
            fi
        else
            echo "libAllPlayView.so: 有一侧不存在"
        fi
        echo; echo "== QtCar 进程 =="
        ps -eo pid=,comm= 2>/dev/null | grep -i qtcar || echo "(无 QtCar)"
        echo; echo "== /usr/tesla/UI/apps/AllPlayView 内容 =="
        ls -la "$UI_APP" 2>&1 | head -15
        echo; echo "== /tmp/allplay-tesla/rootd-inject.log（末尾 25 行）=="
        tail -n 25 "${STAGE}/rootd-inject.log" 2>/dev/null || echo "(无 rootd-inject.log)"
        echo; echo "== /var/log/qtcar/current（末尾 60 行，QtCar 与插件的日志）=="
        tail -n 60 /var/log/qtcar/current 2>/dev/null || echo "(读不到 /var/log/qtcar/current)"
        echo; echo "== /var/log/qtcar/current 里的 AllPlay 相关行（末尾 30 条）=="
        grep -i allplay /var/log/qtcar/current 2>/dev/null | tail -n 30 || echo "(无)"
        echo; echo "== /run/appstore/services/allplay.carplay/appbox.log（末尾 30 行）=="
        tail -n 30 "${RUN_DIR}/appbox.log" 2>/dev/null || echo "(无 appbox.log)"
        echo; echo "== /tmp/allplay-tesla/rootd.log（末尾 40 行）=="
        tail -n 40 "${STAGE}/rootd.log" 2>/dev/null || echo "(无 rootd.log)"
        echo; echo "== /tmp/allplay-tesla/media.log（末尾 30 行）=="
        tail -n 30 "${STAGE}/media.log" 2>/dev/null || echo "(无 media.log)"
        echo; echo "== /tmp/allplay-tesla/restart_media.log（末尾 20 行）=="
        tail -n 20 "${STAGE}/restart_media.log" 2>/dev/null || echo "(无 restart_media.log)"
        echo; echo "== 本次 start.log（末尾 25 行）=="
        tail -n 25 "$START_LOG" 2>/dev/null || echo "(无 start.log)"
    } 2>&1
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
        prepare_appbox_mount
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
    diag)
        rep="$(diag_report | json_escape | awk 'BEGIN{ORS=""}{print $0 "\\n"}')"
        printf '{"ok":true,"context":"diag","app_id":"%s","running":%s,"last_error":"%s","log_tail":"%s"}\n' \
            "$APP_ID" "$(is_running && echo true || echo false)" \
            "$(cat "$LAST_ERR" 2>/dev/null | json_escape)" "$rep" >&3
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
