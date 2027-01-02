#!/bin/bash
# AllPlay (CarPlay) PlaidBox 安装器 / 守护助手
#
# 设计原则（重要）：
#   1. 本文件是全部“我们自己的代码”。作者原包的 11 个文件原样放在 payload/ 里，一个字符都不改。
#   2. 不做界面、不做网页、不做本地 HTTP 服务；车上的入口只有作者原生的 AllPlay 视图。
#   3. 运行目录仍然是 /tmp/allplay-tesla（作者脚本写死），但我们先把持久目录 bind 上去，
#      这样配对记录、日志、缓存都原地持久，重启不丢 iPhone 配对。
#   4. 作者发新版时，把新 tar 丢进 incoming/ 就自动升级，不用改包、不用重新签名。
#
# 子命令：boot | reconcile | start | stop | upgrade <tar.gz> | status | uninstall | prefs
set -uo pipefail

APP_ID="allplay.carplay"
PERSIST="/opt/games/usr/allplay-tesla"      # 我们拥有的持久目录（内容会被替换，目录本身不删）
RUNDIR="/tmp/allplay-tesla"                 # 作者写死的运行目录，bind 到上面
KEEP="/opt/games/usr/allplay-tesla-keep"    # 卸载/升级时暂存配对信息，别被清掉（商店更新会先调 uninstall）
STATE="/opt/games/var/Plugin.${APP_ID}"     # 持久状态（不在 payload 里，卸载时才清）
LOG="${STATE}/installer.log"
INCOMING="${STATE}/incoming"                # 把作者新 tar 丢这里，自动升级
FAILS="${STATE}/fail_count"
COOLDOWN=600                                # 启动失败后最短重试间隔（秒）
MAX_FAILS=3                                 # 每轮最多重试次数，超了就等下次开机

PKG_DIR=""
for d in "/opt/games/usr/appstore/webapps/${APP_ID}" "/opt/games/usr/appstore/services/${APP_ID}"; do
    [ -d "$d" ] && { PKG_DIR="$d"; break; }
done
# 兜底：helper.sh 一定在 <包根>/backend/ 下，不依赖商店的目录命名
[ -n "$PKG_DIR" ] || PKG_DIR="$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)"

PAYLOAD="${PKG_DIR}/payload/allplay-tesla"
# 有的上游 tar 把内容直接平铺在 payload/ 下，两种布局都认
if [ ! -f "${PAYLOAD}/restart_media.sh" ] && [ -f "${PKG_DIR}/payload/restart_media.sh" ]; then
    PAYLOAD="${PKG_DIR}/payload"
fi

mkdir -p "$STATE" "$INCOMING" 2>/dev/null || true
exec 2>>"$LOG"

log() { printf '%s %s\n' "$(date -Iseconds)" "$*" >>"$LOG" 2>/dev/null || true; }
die() { log "ERROR $*"; printf 'ERROR %s\n' "$*"; exit 1; }

mounted() { awk -v p="$RUNDIR" '$5==p{found=1} END{exit !found}' /proc/self/mountinfo; }

# 摘掉所有“源在本应用持久目录里”的挂载：
#   /tmp/allplay-tesla   —— 我们的 bind
#   /usr/tesla/UI/apps   —— rootd 挂的（源是 PERSIST/ui-apps）
# 必须先摘再清目录：如果直接清内容，活着的挂载就变成 //deleted 僵尸，
# rootd 之后 mount /usr/tesla/UI/apps 会 ENOENT，连原厂图标一起消失。
umount_ours() {
    local mp
    # 挂得深的先摘；商店给钩子的超时只有 8 秒，不能在这里长等
    for mp in $(awk '$4 ~ /^\/allplay-tesla(\/|$)/ && $5 != "/opt/games/usr/allplay-tesla" {print length($5), $5}' /proc/self/mountinfo | sort -rn | awk '{print $2}'); do
        if umount "$mp" 2>/dev/null; then log "umount $mp"; continue; fi
        sleep 0.3
        if umount "$mp" 2>/dev/null; then log "umount $mp"; continue; fi
        umount -l "$mp" 2>/dev/null && log "umount lazy $mp"
    done
    return 0
}

# upstream 的 restart_media.sh 把 /run/runit/runsvdir/* 换成指向 /run/allplay-tesla/run-modes/<mode>。
# 我们 uninstall 时如果直接 rm -rf /run/allplay-tesla，这些软链就悬空，runsvdir 的 current
# 指不到目录 → sv/qtcar 全部找不到，连守护进程一起乱。删之前先把链子指回商店/固件的目录。
# 也用于启动前自愈：上一次旧版 helper 卸载后留下的悬空链，在这里修回来。
runit_modes_restore() {
    local force="${1:-}" l name tgt base cand
    for l in /run/runit/runsvdir/*; do
        [ -L "$l" ] || continue
        name=${l##*/}
        tgt=$(readlink "$l" 2>/dev/null) || continue
        case "$tgt" in
            /run/allplay-tesla/run-modes/*) ;;
            *) continue ;;
        esac
        base=${tgt##*/}
        # 目标还在（我们自己的 run-modes 正常）就不动它；带 force 时卸载前强制还原
        if [ -z "$force" ] && [ -d "$tgt" ]; then continue; fi
        for cand in "/etc/sv/run-modes/$base" "/run/appstore/run-modes/$base"; do
            [ -d "$cand" ] || continue
            ln -sfn "$cand" "$l.restore.$$" 2>/dev/null && mv -Tf "$l.restore.$$" "$l" 2>/dev/null && log "runit link $name -> $cand"
            break
        done
    done
    return 0
}

# 配对信息（phone-state）在商店“更新”时会先跑 uninstall 被清掉，导致要重新配 iPhone。
# 卸载/覆盖前先存一份到 KEEP，下次铺载荷后若发现是全新的 phone-state 再还原回去。
save_phone_state() {
    [ -s "${PERSIST}/phone-state/pairing_id" ] || return 0
    mkdir -p "$KEEP" 2>/dev/null || return 0
    rm -rf "${KEEP}/phone-state.new"
    cp -a "${PERSIST}/phone-state" "${KEEP}/phone-state.new" 2>/dev/null || return 0
    rm -rf "${KEEP}/phone-state"
    mv "${KEEP}/phone-state.new" "${KEEP}/phone-state" 2>/dev/null || return 0
    chmod 700 "$KEEP" "$KEEP/phone-state" 2>/dev/null
    log "phone-state saved"
}
restore_phone_state() {
    [ -s "${KEEP}/phone-state/pairing_id" ] || return 0
    [ -s "${PERSIST}/phone-state/pairing_id" ] && return 0   # 已有配对，不覆盖
    mkdir -p "${PERSIST}/phone-state" || return 0
    cp -a "${KEEP}/phone-state/." "${PERSIST}/phone-state/" 2>/dev/null
    chown -R tesla:tesla "${PERSIST}/phone-state" 2>/dev/null
    chmod 700 "${PERSIST}/phone-state" 2>/dev/null
    log "phone-state restored"
}

# ---------------------------------------------------------------------------
# 开关记忆（2.0.7）
# 作者原版 rootd 每次重启都会把「Wi-Fi 热点」和「热点共享 SIM 流量」复位成关：
#   - 状态文件 /run/allplay-rootd.state 在 tmpfs，重启即清；
#   - rootd_state_open() 明确写着 Never restore a previous sharing request（SIM 共享永不恢复）。
# 这里不动作者 payload 一个字节，只在商店伴生服务里做一层“记忆”：
#   1) 每 5 秒读一次 rootd 发布的只读状态快照（/run/allplay-rootd.state，v5：
#      v5 <蓝牙> <热点> <pending> <hci> <role> <wifi> <va-block> <sim_share> <mfi>）；
#   2) 某个值连续两轮（≥10 秒）不变且与基线不同，才认定是你手动拨的开关，记到持久目录
#      （/opt/games/var/Plugin.allplay.carplay/pref.hotspot、pref.sim，重启/更新都不清）；
#   3) rootd 换新 pid 后，若你上次开着、现在却被复位成关，就用作者自带的正式控制命令
#      allplay-rootd --request hotspot on / --request sim-share on 拨回去（每个 rootd 实例
#      最多试 2 次，热点间隔 40 秒、共享间隔 15 秒）。
# 首次安装没有记录 → 保持作者默认（都关）；只有你手动开过才记、才会恢复。
RSTATE="/run/allplay-rootd.state"
RSOCK="/run/allplay-rootd.sock"

# 输出 "<热点> <sim共享>"（热点 -1/0/1，sim -1 不可用/0 关/>0 已请求），读不到返回 1
state_now() {
    local line
    IFS= read -r line < "$RSTATE" 2>/dev/null || return 1
    set -- $line
    case "${1:-}" in v4|v5) ;; *) return 1 ;; esac
    case "$(printf '%s' "${9:-}" | tr -d '[:space:]')" in ''|*[!0-9-]*) return 1 ;; esac
    printf '%s %s\n' "${3:-x}" "$(printf '%s' "${9:-x}" | tr -d '[:space:]')"
}

pref_get() {
    local f="${STATE}/pref.$1"
    [ -f "$f" ] || return 0
    tr -d '[:space:]' < "$f" 2>/dev/null
}

pref_set() {
    local cur
    cur="$(pref_get "$1")"
    [ "$cur" = "$2" ] && return 0
    printf '%s\n' "$2" > "${STATE}/pref.$1.tmp.$$" &&
        mv -f "${STATE}/pref.$1.tmp.$$" "${STATE}/pref.$1" && log "pref $1=$2"
}

# 用作者自带的 --request 控制口（UDP 到 /run/allplay-rootd.sock），参数必须是 on/off
rootd_request() {
    ( cd "${RUNDIR}/bin" 2>/dev/null && ./allplay-rootd --request "$1" "$2" ) >>"$LOG" 2>&1
}

prefs_restore() {
    local pid="$1" sh="$2" ss="$3" now="$4"
    local ph ps rp rh rt rs st sent=0
    ph="$(pref_get hotspot)"; ps="$(pref_get sim)"
    if [ "$ph" != "1" ] && [ "$ps" != "1" ]; then return 0; fi
    [ -S "$RSOCK" ] || return 0
    [ -x "${RUNDIR}/bin/allplay-rootd" ] || return 0
    set -- $(cat "${STATE}/switch-restore" 2>/dev/null)
    if [ "${1:-}" != "$pid" ]; then rp="$pid"; rh=0; rt=0; rs=0; st=0
    else rp="$1"; rh="${2:-0}"; rt="${3:-0}"; rs="${4:-0}"; st="${5:-0}"; fi
    # 热点：上次是你开着（pref=1），而 rootd 现在报实际是关（sh=0）→ 拨回去
    if [ "$ph" = "1" ] && [ "$sh" = "0" ] && [ "$rh" -lt 2 ] && [ $((now - rt)) -ge 40 ]; then
        if rootd_request hotspot on; then
            rh=$((rh + 1)); rt="$now"; sent=1
            log "pref restore: request hotspot on (#$rh)"
        fi
    fi
    # SIM 共享放在热点恢复之后：等热点已经起来（sh=1）或热点这次不再恢复/已放弃再发，
    # 避免两条请求挤在同一轮——热点开启会阻塞 rootd 主循环十几秒，共享请求 3 秒就过期
    if [ "$ps" = "1" ] && [ "$ss" = "0" ] && [ "$rs" -lt 2 ] && [ $((now - st)) -ge 15 ] && [ "$sent" = "0" ] &&
        { [ "$sh" = "1" ] || [ "$ph" != "1" ] || [ "$rh" -ge 2 ]; }; then
        if rootd_request sim-share on; then
            rs=$((rs + 1)); st="$now"
            log "pref restore: request sim-share on (#$rs)"
        fi
    fi
    printf '%s %s %s %s %s\n' "$pid" "$rh" "$rt" "$rs" "$st" > "${STATE}/switch-restore.tmp.$$" &&
        mv -f "${STATE}/switch-restore.tmp.$$" "${STATE}/switch-restore"
    return 0
}

# 伴生服务每 5 秒调一次：观察 rootd 状态快照 → 记录你手动拨的开关 → 必要时恢复
prefs_tick() {
    local pid line h s now sh ss ch cs cn_h cn_s
    pid="$(pgrep -x allplay-rootd 2>/dev/null | head -n 1)"
    if [ -z "$pid" ]; then rm -f "${STATE}/switch-seen"; return 0; fi
    line="$(state_now)" || return 0
    set -- $line; h="$1"; s="$2"
    case "$h" in 0|1) ;; *) h="?" ;; esac        # -1 = 还没探测到，当未知
    case "$s" in 0) ;; -1) s="?" ;; [1-9]) s="1" ;; *) s="?" ;; esac
    now="$(date +%s)"
    set -- $(cat "${STATE}/switch-seen" 2>/dev/null)
    if [ "${1:-}" != "$pid" ]; then
        # 新的 rootd 实例：先只记 pid，下一轮（≥5 秒后）再取基线，避开启动瞬间 /run 里残留的旧快照
        printf '%s - - - - 0 0\n' "$pid" > "${STATE}/switch-seen"
        rm -f "${STATE}/switch-restore"
        return 0
    fi
    sh="${2:--}"; ss="${3:--}"; ch="${4:--}"; cs="${5:--}"; cn_h="${6:-0}"; cn_s="${7:-0}"
    # 热点 0/1：连续两轮一致才采信；首次拿到的有效值只做基线，不写偏好
    if [ "$h" != "?" ]; then
        if [ "$sh" = "-" ] || [ "$h" = "$sh" ]; then
            [ "$sh" = "-" ] && sh="$h"
            ch="$h"; cn_h=0
        else
            if [ "$h" = "$ch" ]; then cn_h=$((cn_h + 1)); else ch="$h"; cn_h=1; fi
            if [ "$cn_h" -ge 2 ]; then sh="$h"; cn_h=0; pref_set hotspot "$h"; fi
        fi
    fi
    # SIM 共享 0/1：0=关，>0=已请求（含等待热点/等待蜂窝/共享中/配置异常）
    if [ "$s" != "?" ]; then
        if [ "$ss" = "-" ] || [ "$s" = "$ss" ]; then
            [ "$ss" = "-" ] && ss="$s"
            cs="$s"; cn_s=0
        else
            if [ "$s" = "$cs" ]; then cn_s=$((cn_s + 1)); else cs="$s"; cn_s=1; fi
            if [ "$cn_s" -ge 2 ]; then ss="$s"; cn_s=0; pref_set sim "$s"; fi
        fi
    fi
    printf '%s %s %s %s %s %s %s\n' "$pid" "$sh" "$ss" "$ch" "$cs" "$cn_h" "$cn_s" > "${STATE}/switch-seen.tmp.$$" &&
        mv -f "${STATE}/switch-seen.tmp.$$" "${STATE}/switch-seen"
    # 先记录再恢复：这样你刚手动关掉的那一轮不会又被拨回去
    prefs_restore "$pid" "$sh" "$ss" "$now"
}

# /opt/games/usr 本身是 noexec,nosuid,nodev 挂载，bind 出来的 /tmp/allplay-tesla 会继承这些标志，
# 结果 allplay-rootd 等二进制一执行就是 "Permission denied"（rootd.log 刷屏、图标永远不出现）。
# 只对这一条 bind 挂载把 exec 放回来，源分区保持原样。
ensure_mount() {
    mkdir -p "$PERSIST" "$RUNDIR" || die "mkdir failed"
    if ! mounted; then
        mount --bind "$PERSIST" "$RUNDIR" || die "bind mount $PERSIST -> $RUNDIR failed"
        log "bind $PERSIST -> $RUNDIR"
    fi
    if awk -v p="$RUNDIR" '$5==p && $6 ~ /(^|,)noexec(,|$)/{bad=1} END{exit !bad}' /proc/self/mountinfo; then
        mount -o remount,exec "$RUNDIR" || die "remount exec $RUNDIR failed"
        log "remount exec $RUNDIR"
    fi
    restore_phone_state
}

payload_version() { cat "${PKG_DIR}/payload/VERSION" 2>/dev/null | tr -d '[:space:]'; }
persist_version() { cat "${PERSIST}/VERSION" 2>/dev/null | tr -d '[:space:]'; }
pinned()          { [ -f "${STATE}/pinned" ]; }

# 铺载荷：只清内容，绝不删目录本身 —— 目录 inode 一变，已有的 bind 挂载就会指向 //deleted
# 清之前必须先停服务并摘掉挂在 PERSIST 上的挂载（/usr/tesla/UI/apps、/tmp/allplay-tesla）
sync_payload() {
    local pv
    pv="$(payload_version)"
    if pinned && [ -f "${PERSIST}/restart_media.sh" ]; then
        return 0    # inbox 升级过的版本优先，别被商店里的旧 payload 覆盖
    fi
    if [ -n "$pv" ] && [ "$pv" = "$(persist_version)" ] && [ -f "${PERSIST}/restart_media.sh" ]; then
        return 0
    fi
    [ -f "${PAYLOAD}/restart_media.sh" ] || die "payload missing: ${PAYLOAD}"
    log "install payload ${pv:-unknown} -> $PERSIST"
    stop_service
    save_phone_state
    umount_ours
    find "$PERSIST" -mindepth 1 -maxdepth 1 -exec rm -rf {} \; 2>/dev/null
    cp -a "${PAYLOAD}/." "$PERSIST/" || die "copy payload failed"
    chmod 755 "${PERSIST}/restart_media.sh" "${PERSIST}/inject/ptrace_call" 2>/dev/null
    chmod 755 "${PERSIST}"/bin/* 2>/dev/null
    printf '%s\n' "${pv:-unknown}" > "${PERSIST}/VERSION"
    restore_phone_state
}

# 上游 run 脚本先 cd 到 bin 再 exec ./carplay-allplay --service，命令行里只有相对路径，
# 所以不能用 pgrep -f 全路径，只能按进程名（comm）认。
running() { pgrep -x carplay-allplay >/dev/null 2>&1; }
all_pids() { pgrep -x allplay-rootd 2>/dev/null; pgrep -x allplay-usb 2>/dev/null; pgrep -x carplay-allplay 2>/dev/null; pgrep -x carplay-view 2>/dev/null; }

wait_ready() {
    local i=0
    while [ "$i" -lt 120 ]; do
        sleep 1; i=$((i + 1))
        running || continue
        [ -s /run/allplay-tesla/ready ] || continue
        ss -ltn 2>/dev/null | grep -q ':7000 ' && return 0
    done
    return 1
}

start() {
    sync_payload
    # 没有在跑的时候，先摘掉残留挂载：上一次（旧版/中断的）卸载可能把 /usr/tesla/UI/apps
    # 留成 //deleted 僵尸，占着挂载点导致 rootd 再 mount 报 ENOENT、图标全消失。
    # 同理 /tmp/allplay-tesla 若有损坏的旧 bind 也在此清掉，下面 ensure_mount 会重新挂。
    running || umount_ours
    ensure_mount
    runit_modes_restore      # 悬空的 runit 链先修好，否则 restart_media.sh 的 register_service 会直接失败
    if running; then return 0; fi
    log "restart_media.sh begin"
    # 作者脚本自己会 setsid 分身 + flock 串行，我们只负责发起，不阻塞、不包超时
    ( cd "$PERSIST" && setsid -f /bin/sh ./restart_media.sh ) >/dev/null 2>&1
    return 0
}

stop_service() {
    log "stop requested"
    # sv 的默认服务目录里没有 allplay，必须给 /run/allplay-tesla/sv/allplay 全路径
    # 商店调钩子只给 8 秒，sv 的等待压到 2 秒
    if command -v sv >/dev/null 2>&1; then
        sv -w 2 down /run/allplay-tesla/sv/allplay >>"$LOG" 2>&1 || true
    fi
    sleep 0.3
    local p
    for p in $(all_pids); do kill "$p" 2>/dev/null || true; done
    sleep 0.3
    for p in $(all_pids); do kill -9 "$p" 2>/dev/null || true; done
    return 0
}

# 作者新包直接拿来用：tar 里必须能找到 restart_media.sh 和 bin/
upgrade() {
    local tar="${1:-}" tmp src
    [ -f "$tar" ] || die "upgrade: 找不到文件 $tar"
    tmp="/opt/games/usr/.allplay-upgrade.$$"
    rm -rf "$tmp"; mkdir -p "$tmp" || die "upgrade: mkdir failed"
    tar xzf "$tar" -C "$tmp" || { rm -rf "$tmp"; die "upgrade: 解包失败"; }
    src="$tmp/allplay-tesla"
    [ -f "${src}/restart_media.sh" ] || src="$tmp"
    [ -f "${src}/restart_media.sh" ] || { rm -rf "$tmp"; die "upgrade: 这不是 AllPlay 发布包"; }
    ls "${src}/bin" >/dev/null 2>&1 || { rm -rf "$tmp"; die "upgrade: 缺 bin/"; }

    log "upgrade begin: $tar"
    stop_service
    save_phone_state
    umount_ours
    find "$PERSIST" -mindepth 1 -maxdepth 1 -exec rm -rf {} \; 2>/dev/null
    cp -a "${src}/." "$PERSIST/" || { rm -rf "$tmp"; die "upgrade: 复制失败"; }
    chmod 755 "${PERSIST}/restart_media.sh" "${PERSIST}/inject/ptrace_call" 2>/dev/null
    chmod 755 "${PERSIST}"/bin/* 2>/dev/null
    printf '%s\n' "$(basename "$tar" .tar.gz)" > "${PERSIST}/VERSION"
    printf '%s\n' "$(basename "$tar" .tar.gz)" > "${STATE}/pinned"
    rm -rf "$tmp"
    log "upgrade staged -> ${PERSIST}/VERSION=$(persist_version)"

    if start && wait_ready; then
        log "upgrade ok"
        return 0
    fi
    log "upgrade start failed"
    return 1
}

consume_incoming() {
    local t
    for t in "${INCOMING}"/*.tar.gz; do
        [ -f "$t" ] || continue
        if upgrade "$t"; then
            mkdir -p "${STATE}/archive"; mv -f "$t" "${STATE}/archive/" 2>/dev/null
        else
            mv -f "$t" "${STATE}/failed-upgrade.tar.gz" 2>/dev/null
        fi
    done
}

uninstall() {
    log "uninstall"
    stop_service
    save_phone_state
    umount_ours
    runit_modes_restore force        # 先把 runit 链还原，才能安全删掉 /run/allplay-tesla
    rm -rf /run/allplay-tesla /run/service/allplay 2>/dev/null
    rm -rf "${RUNDIR}" 2>/dev/null
    find "$PERSIST" -mindepth 1 -maxdepth 1 -exec rm -rf {} \; 2>/dev/null
    rm -f "${STATE}/pinned" "${STATE}/fail_count" 2>/dev/null
    sv -w 3 restart qtcar 2>/dev/null || true
    return 0
}

status() {
    local pids
    pids="$(all_pids | tr '\n' ' ')"
    printf 'app=%s version=%s pinned=%s mounted=%s running=%s pids=%s\n' \
        "$APP_ID" "$(persist_version)" "$(pinned && echo yes || echo no)" \
        "$(mounted && echo yes || echo no)" "$(running && echo yes || echo no)" "${pids:-none}"
    tail -n 3 "$LOG" 2>/dev/null
}

case "${1:-status}" in
    boot)
        sync_payload || exit 0
        ensure_mount || exit 0
        consume_incoming
        if start && wait_ready; then
            printf '0\n' > "$FAILS"; log "boot ok"; exit 0
        fi
        printf '%s\n' "$(( $(cat "$FAILS" 2>/dev/null || echo 0) + 1 ))" > "$FAILS"
        log "boot failed (count=$(cat "$FAILS" 2>/dev/null))"
        exit 0
        ;;
    reconcile)
        consume_incoming
        if running; then
            printf '0\n' > "$FAILS"; exit 0
        fi
        n="$(cat "$FAILS" 2>/dev/null || echo 0)"
        [ "$n" -lt "$MAX_FAILS" ] || exit 0
        last="$(stat -c %Y "$LOG" 2>/dev/null || echo 0)"
        [ $(( $(date +%s) - last )) -ge "$COOLDOWN" ] || exit 0
        start
        if wait_ready; then printf '0\n' > "$FAILS"; log "reconcile ok"; else
            printf '%s\n' "$((n + 1))" > "$FAILS"; log "reconcile failed (count=$((n + 1)))"
        fi
        ;;
    start)     start;      wait_ready && log "start ok"  || log "start failed"; status ;;
    prefs)     prefs_tick ;;
    stop)      stop_service; status ;;
    upgrade)   upgrade "${2:-}"; status ;;
    uninstall) uninstall ;;
    on-stop)      log "on-stop"; exit 0 ;;
    on-uninstall) log "on-uninstall"; save_phone_state; exit 0 ;;
    *)         status ;;
esac
exit 0
