#!/bin/bash
# Tesla in-car WiFi hotspot controller for PlaidBox (L4).
# Backend dynamically discovers the STA interface / AP-capable phy and creates a
# non-conflicting virtual AP (legacy name ve-cp0 when it is free).
set -uo pipefail
exec 6>&- 7>&- 8>&- 9>&- 2>/dev/null || true

APP_ID="kaiser.wifihotspot"
DATA_DIR="/opt/games/var/Plugin.${APP_ID}"
RUN_DIR="/run/appstore/services/${APP_ID}"
BIN_DIR="${RUN_DIR}/bin"
CONF_FILE="${DATA_DIR}/config.conf"
PKG_DIR="/opt/games/usr/appstore/webapps/${APP_ID}"
[ -d "$PKG_DIR" ] || PKG_DIR="/opt/games/usr/appstore/services/${APP_ID}"
LOG="${RUN_DIR}/ap-control.log"
ERROR_FILE="${RUN_DIR}/last_error"
DIAG_FILE="${RUN_DIR}/ap-diagnostic.txt"
AP_PID="${RUN_DIR}/ve-cp0-ap.pid"
DHCP_PID="${RUN_DIR}/ve-cp0-udhcpd.pid"
WPA_CONF="${RUN_DIR}/ve-cp0-ap.conf"
WPA_LOG="${RUN_DIR}/ve-cp0-ap.log"
APPLIED_SIG="${RUN_DIR}/applied.sig"
UPSTREAM_FILE="${RUN_DIR}/upstream_iface"
UPGW_FILE="${RUN_DIR}/upstream_gw"
LEASES="${RUN_DIR}/ve-cp0.leases"
DHCP_CONF="${RUN_DIR}/ve-cp0-udhcpd.conf"
DHCP_LOG="${RUN_DIR}/ve-cp0-udhcpd.log"
AP_IF_FILE="${RUN_DIR}/ap_iface"
AP_OWNED_FILE="${RUN_DIR}/ap_owned"
AP_PHY_FILE="${RUN_DIR}/ap_phy"
DEFAULT_AP_IF="ve-cp0"
AP_IF="$DEFAULT_AP_IF"
AP_OWNED=0
AP_PHY=""
STA_IF=""
IW="/usr/sbin/iw"
IPT="/usr/sbin/iptables"
SS="/usr/sbin/ss"
[ -x "$SS" ] || SS="/bin/ss"
[ -x "$SS" ] || SS=""
IP="/sbin/ip"
DEFAULT_SSID_HEX="5465736c612d436172506c61792d32424445"
DEFAULT_PSK_HEX="6561666b716274704241"

mkdir -p "$DATA_DIR" "$RUN_DIR" "$BIN_DIR" 2>/dev/null || true
exec 2>>"$LOG"

log() { printf '%s %s\n' "$(date -Iseconds)" "$*" >>"$LOG" 2>/dev/null || true; }
set_error() { printf '%s\n' "$1" >"$ERROR_FILE" 2>/dev/null || true; log "ERROR $1"; }
clear_error() { rm -f "$ERROR_FILE" 2>/dev/null || true; }

ENABLED=1
SSID_HEX="$DEFAULT_SSID_HEX"
PSK_HEX="$DEFAULT_PSK_HEX"

load_config() {
    ENABLED=1
    SSID_HEX="$DEFAULT_SSID_HEX"
    PSK_HEX="$DEFAULT_PSK_HEX"
    if [ -f "$CONF_FILE" ]; then
        local k v
        while IFS='=' read -r k v; do
            case "$k" in
                enabled) ENABLED="$v" ;;
                ssid_hex) SSID_HEX="$v" ;;
                psk_hex) PSK_HEX="$v" ;;
            esac
        done < "$CONF_FILE"
        [ "$ENABLED" = "1" ] || ENABLED=0
    fi
    validate_ssid_hex "$SSID_HEX" || SSID_HEX="$DEFAULT_SSID_HEX"
    validate_psk_hex "$PSK_HEX" || PSK_HEX="$DEFAULT_PSK_HEX"
}

save_config() {
    local tmp="${CONF_FILE}.tmp.$$"
    (
        umask 077
        printf 'enabled=%s\nssid_hex=%s\npsk_hex=%s\n' "$ENABLED" "$SSID_HEX" "$PSK_HEX" > "$tmp"
    ) || { rm -f "$tmp"; return 1; }
    mv -f "$tmp" "$CONF_FILE"
}

validate_ssid_hex() {
    local h="${1:-}" n
    [[ "$h" =~ ^[0-9a-f]+$ ]] || return 1
    [ $(( ${#h} % 2 )) -eq 0 ] || return 1
    n=$(( ${#h} / 2 ))
    [ "$n" -ge 1 ] && [ "$n" -le 32 ]
}

validate_psk_hex() {
    local h="${1:-}" n pass i c code
    [[ "$h" =~ ^[0-9a-f]+$ ]] || return 1
    [ $(( ${#h} % 2 )) -eq 0 ] || return 1
    n=$(( ${#h} / 2 ))
    [ "$n" -ge 8 ] && [ "$n" -le 63 ] || return 1
    pass=$(printf '%s' "$h" | /usr/bin/xxd -r -p 2>/dev/null) || return 1
    [ "${#pass}" -eq "$n" ] || return 1
    for (( i=0; i<n; i++ )); do
        c="${pass:i:1}"
        code=$(LC_ALL=C printf '%d' "'$c" 2>/dev/null) || return 1
        # printable ASCII, forbid double-quote and backslash for wpa_supplicant config safety
        if [ "$code" -lt 32 ] || [ "$code" -gt 126 ] || [ "$code" -eq 34 ] || [ "$code" -eq 92 ]; then
            return 1
        fi
    done
    return 0
}

ensure_tools() {
    local wpa="$BIN_DIR/wpa_supplicant_ap" bb="$BIN_DIR/busybox"
    if [ ! -x "$wpa" ]; then
        cp -f /usr/sbin/wpa_supplicant "$wpa" 2>/dev/null || return 1
        chmod 755 "$wpa" 2>/dev/null || return 1
    fi
    if [ ! -x "$bb" ]; then
        if [ -f "${PKG_DIR}/bin/busybox" ]; then
            cp -f "${PKG_DIR}/bin/busybox" "$bb" 2>/dev/null || return 1
        elif [ -x /tmp/busybox-ap ]; then
            cp -f /tmp/busybox-ap "$bb" 2>/dev/null || return 1
        else
            return 1
        fi
        chmod 755 "$bb" 2>/dev/null || return 1
    fi
    return 0
}

iface_exists() { [ -e "/sys/class/net/$1" ]; }
iface_wireless() { [ -e "/sys/class/net/$1/phy80211" ] || [ -e "/sys/class/net/$1/wireless" ]; }
iface_is_ap() { "$IW" dev "$1" info 2>/dev/null | grep -q 'type AP'; }

iface_phy() {
    local p
    p=$(readlink -f "/sys/class/net/$1/phy80211" 2>/dev/null || true)
    [ -n "$p" ] && [ "$p" != "." ] || return 1
    p=${p##*/}
    [[ "$p" == phy* ]] && [ -d "/sys/class/ieee80211/$p" ] || return 1
    printf '%s\n' "$p"
    return 0
}

# Prefer the Wi-Fi STA interface actually exposed by this firmware. Older AMD
# Model 3/Y uses wlan0; newer platforms may use ce-cp0 or another name, while
# some Model YL firmware exposes only a wlan0@eth0 VLAN with no ieee80211 phy.
find_sta_iface() {
    local c i
    for c in wlan0 ce-cp0 wlan1; do
        if iface_exists "$c" && iface_is_ap "$c"; then continue; fi
        if iface_exists "$c" && iface_wireless "$c"; then
            printf '%s\n' "$c"
            return 0
        fi
    done
    for i in /sys/class/net/*; do
        [ -e "$i" ] || continue
        c=${i##*/}
        case "$c" in lo) continue ;; esac
        if iface_is_ap "$c"; then continue; fi
        if iface_wireless "$c"; then
            printf '%s\n' "$c"
            return 0
        fi
    done
    return 1
}

phy_supports_ap() {
    "$IW" phy "$1" info 2>/dev/null | grep -qE '^[[:space:]]*\* AP([[:space:]]|$)'
}

# Choose an AP-capable phy. Prefer the STA's own phy (dual-band / dual-MAC
# radios such as QCA6595); otherwise any other AP-capable phy (for example an
# external USB Wi-Fi dongle). If none advertises AP, the platform physically
# cannot host an internal SoftAP via nl80211.
find_ap_phy() {
    local phy p
    STA_IF=$(find_sta_iface 2>/dev/null || true)
    if [ -n "$STA_IF" ]; then
        if phy=$(iface_phy "$STA_IF"); then
            if phy_supports_ap "$phy"; then
                printf '%s\n' "$phy"
                return 0
            fi
        fi
    fi
    for p in /sys/class/ieee80211/phy*; do
        [ -d "$p" ] || continue
        phy=${p##*/}
        if phy_supports_ap "$phy"; then
            printf '%s\n' "$phy"
            return 0
        fi
    done
    return 1
}

ap_name_valid() {
    case "${1:-}" in
        ''|*/*|*' '*) return 1 ;;
    esac
    [ "${#1}" -le 15 ]
}

load_ap_state() {
    local saved="" owned=""
    STA_IF=$(find_sta_iface 2>/dev/null || true)
    [ -f "$AP_IF_FILE" ] || return 1
    saved=$(head -n1 "$AP_IF_FILE" 2>/dev/null | tr -d '\r\n' || true)
    ap_name_valid "$saved" || return 1
    [ "$saved" != "$STA_IF" ] || return 1
    AP_IF="$saved"
    owned=$(head -n1 "$AP_OWNED_FILE" 2>/dev/null | tr -d '\r\n' || true)
    case "$owned" in
        0|1) AP_OWNED="$owned" ;;
        *) AP_OWNED=0 ;;
    esac
    if [ -f "$AP_PHY_FILE" ]; then
        AP_PHY=$(head -n1 "$AP_PHY_FILE" 2>/dev/null | tr -d '\r\n' || true)
    fi
    return 0
}

choose_ap_iface_name() {
    local c
    for c in ve-cp0 ce-ap0 ap0 wlan-ap0; do
        [ "$c" = "$STA_IF" ] && continue
        if ! iface_exists "$c"; then
            AP_IF="$c"
            AP_OWNED=0
            return 0
        fi
        # Adopt the legacy interface only if it is already an AP (state lost).
        if [ "$c" = "ve-cp0" ] && [ "$c" != "$STA_IF" ] && iface_is_ap "$c"; then
            AP_IF="$c"
            AP_OWNED=1
            return 0
        fi
    done
    return 1
}

resolve_ap_iface() {
    if load_ap_state; then
        if iface_exists "$AP_IF"; then
            return 0
        fi
    fi
    choose_ap_iface_name
}

write_ap_state() {
    printf '%s\n' "$AP_IF" > "$AP_IF_FILE" 2>/dev/null || true
    printf '%s\n' "$AP_OWNED" > "$AP_OWNED_FILE" 2>/dev/null || true
    if [ -n "$AP_PHY" ]; then
        printf '%s\n' "$AP_PHY" > "$AP_PHY_FILE" 2>/dev/null || true
    fi
}

clear_ap_state() {
    rm -f "$AP_IF_FILE" "$AP_OWNED_FILE" "$AP_PHY_FILE" 2>/dev/null || true
}

write_diagnostics() {
    {
        printf 'date=%s\n' "$(date -Iseconds 2>/dev/null || true)"
        printf 'STA_IF=%s AP_IF=%s AP_PHY=%s AP_OWNED=%s\n' "${STA_IF:-}" "${AP_IF:-}" "${AP_PHY:-}" "${AP_OWNED:-}"
        printf '%s\n' '--- iw dev ---'
        "$IW" dev 2>&1 || true
        printf '%s\n' '--- /sys/class/ieee80211 ---'
        ls -l /sys/class/ieee80211 2>&1 || true
        printf '%s\n' '--- /sys/class/net wireless links ---'
        for d in /sys/class/net/*; do
            printf '%s -> %s\n' "${d##*/}" "$(readlink "$d/phy80211" 2>/dev/null || echo none)"
        done
        printf '%s\n' '--- iw phy info ---'
        for p in /sys/class/ieee80211/phy*; do
            [ -d "$p" ] || continue
            printf '## %s\n' "${p##*/}"
            "$IW" phy "${p##*/}" info 2>&1 | head -70 || true
        done
        printf '%s\n' '--- dmesg tail ---'
        dmesg 2>/dev/null | tail -20 || true
    } > "$DIAG_FILE" 2>&1
}

is_active() {
    local p
    [ -n "${AP_IF:-}" ] || return 1
    [ -f "$AP_PID" ] || return 1
    p=$(cat "$AP_PID" 2>/dev/null || true)
    [[ "$p" =~ ^[0-9]+$ ]] || return 1
    kill -0 "$p" 2>/dev/null || return 1
    iface_is_ap "$AP_IF"
}

dhcp_socket_ok() {
    # 进程存活不等于服务可用：AP 接口被重建后，旧 udhcpd 会带着一个指向已删除
    # 接口的 UDP:67 套接字继续存活，进程在、端口也在，但一个 DHCP 请求都收不到。
    local p line
    [ -n "${SS:-}" ] && [ -x "$SS" ] || return 0
    p=$(cat "$DHCP_PID" 2>/dev/null || true)
    [[ "$p" =~ ^[0-9]+$ ]] || return 1
    "$SS" -lunp 2>/dev/null | grep -q "pid=$p,"
}

dhcp_alive() {
    local p
    [ -f "$DHCP_PID" ] || return 1
    p=$(cat "$DHCP_PID" 2>/dev/null || true)
    [[ "$p" =~ ^[0-9]+$ ]] || return 1
    kill -0 "$p" 2>/dev/null
}

remove_nat_rules() {
    local ap="${1:-$AP_IF}" up="${2:-wlan0}"
    [ -n "$ap" ] || ap="$DEFAULT_AP_IF"
    "$IPT" -D FORWARD -i "$ap" -o "$up" -s 192.168.49.0/24 -j ACCEPT 2>/dev/null || true
    "$IPT" -D FORWARD -i "$up" -o "$ap" -d 192.168.49.0/24 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
    "$IPT" -t nat -D POSTROUTING -s 192.168.49.0/24 -o "$up" -j MASQUERADE 2>/dev/null || true
}

remove_dhcp_input() {
    local ap="${1:-$AP_IF}" spec
    [ -n "$ap" ] || return 0
    for spec in "-p udp --dport 67" "-p udp --dport 68" "-p icmp"; do
        while "$IPT" -C INPUT -i "$ap" $spec -j ACCEPT 2>/dev/null; do
            "$IPT" -D INPUT -i "$ap" $spec -j ACCEPT 2>/dev/null || break
        done
    done
}

remove_cellular_policy() {
    "$IP" rule del from 192.168.49.0/24 lookup cellular pref 32763 2>/dev/null || true
}

stop_ap() {
    local pf p u up="" old_ap old_owned
    STA_IF=$(find_sta_iface 2>/dev/null || true)
    AP_IF="$DEFAULT_AP_IF"
    AP_OWNED=0
    if [ -f "$AP_IF_FILE" ]; then
        load_ap_state || true
    else
        AP_OWNED=1
    fi
    old_ap="$AP_IF"
    old_owned="$AP_OWNED"
    [ -f "$UPSTREAM_FILE" ] && up=$(cat "$UPSTREAM_FILE" 2>/dev/null || echo "")
    for pf in "$DHCP_PID" "$AP_PID"; do
        if [ -f "$pf" ]; then
            p=$(cat "$pf" 2>/dev/null || true)
            if [[ "$p" =~ ^[0-9]+$ ]]; then kill "$p" 2>/dev/null || true; fi
        fi
    done
    sleep 0.35
    for pf in "$DHCP_PID" "$AP_PID"; do
        if [ -f "$pf" ]; then
            p=$(cat "$pf" 2>/dev/null || true)
            if [[ "$p" =~ ^[0-9]+$ ]]; then kill -9 "$p" 2>/dev/null || true; fi
            rm -f "$pf"
        fi
    done
    for u in wlan0 eth0.2 ce-cp0 "$up"; do
        [ -n "$u" ] || continue
        remove_nat_rules "$old_ap" "$u"
    done
    remove_dhcp_input "$old_ap"
    remove_cellular_policy
    # Never delete an existing STA interface (for example ce-cp0 on Model YL)
    # and never delete an interface we did not create.
    if [ "$old_owned" = "1" ] && [ -n "$old_ap" ] && [ "$old_ap" != "$STA_IF" ] && \
       iface_exists "$old_ap" && iface_wireless "$old_ap"; then
        "$IW" dev "$old_ap" del 2>/dev/null || "$IP" link del "$old_ap" 2>/dev/null || true
    fi
    rm -f "$APPLIED_SIG" "$LEASES" "$UPSTREAM_FILE" "$UPGW_FILE" "$WPA_CONF" 2>/dev/null || true
    clear_ap_state
    AP_PHY=""
    log "stopped hotspot on $old_ap"
    return 0
}

ensure_dhcp_and_nat() {
    local up="" gw="" dns1 dns2 route_table="main" bb="$BIN_DIR/busybox" other ap="$AP_IF" fwd p
    [ -n "$ap" ] || { set_error AP_IFACE_FAILED; return 1; }
    fwd=$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo 0)
    [ "$fwd" = "1" ] || printf '1\n' > /proc/sys/net/ipv4/ip_forward 2>/dev/null || true
    # 优先走车机自带蜂窝网络：Tesla ConnMan 在 table cellular 中提供 4G 默认路由。
    up=$("$IP" route show table cellular default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1);exit}}')
    if [ -n "$up" ] && [ "$up" != "$ap" ]; then
        route_table="cellular"
        gw=$("$IP" route show table cellular default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="via"){print $(i+1);exit}}')
        dns1="223.5.5.5"
        dns2="119.29.29.29"
        if ! "$IP" rule show 2>/dev/null | grep -q 'from 192.168.49.0/24 lookup cellular'; then
            "$IP" rule add from 192.168.49.0/24 lookup cellular pref 32763 || { set_error CELLULAR_ROUTE_FAILED; return 1; }
        fi
    else
        # 没有蜂窝路由时回退到车机主路由（可能是 Wi-Fi STA 或外接网卡）。
        up=$("$IP" route show table main default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1);exit}}')
        gw=$("$IP" route show table main default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="via"){print $(i+1);exit}}')
        [ -n "$up" ] || up="$STA_IF"
        [ -n "$up" ] || up="wlan0"
        [ -n "$gw" ] || gw="192.168.137.1"
        dns1="$gw"
        dns2=""
        remove_cellular_policy
    fi
    printf '%s\n' "$up" >"$UPSTREAM_FILE"
    printf '%s\n' "$gw" >"$UPGW_FILE"
    printf '%s\n' "$route_table" >"${RUN_DIR}/upstream_table"
    if dhcp_alive && ! dhcp_socket_ok; then
        log "udhcpd pid alive but UDP:67 socket is gone, restarting"
        p=$(cat "$DHCP_PID" 2>/dev/null || true)
        [ -n "$p" ] && kill -9 "$p" 2>/dev/null
        rm -f "$DHCP_PID"
        sleep 0.3
    fi
    if ! dhcp_alive; then
        : > "$LEASES"
        cat > "$DHCP_CONF" <<EOF
start 192.168.49.20
end 192.168.49.100
interface $ap
max_leases 80
option subnet 255.255.255.0
option router 192.168.49.1
option dns $dns1 $dns2
option lease 43200
lease_file $LEASES
EOF
        rm -f "$DHCP_PID"
        setsid "$bb" udhcpd -f -S "$DHCP_CONF" >>"$DHCP_LOG" 2>&1 </dev/null 9>&- &
        echo $! > "$DHCP_PID"
        sleep 0.45
        if ! dhcp_alive || ! dhcp_socket_ok; then
            log "udhcpd failed to start on $ap"
            set_error DHCP_START_FAILED
            return 1
        fi
        log "started DHCP on $ap (egress=$route_table:$up gw=$gw dns=$dns1 $dns2)"
    fi
    # 只保留所选出口的 NAT/FORWARD 规则，移除其他出口上的旧规则。
    for other in wlan0 eth0.2 ce-cp0; do
        [ "$other" = "$up" ] || [ "$other" = "$ap" ] || remove_nat_rules "$ap" "$other"
    done
    if [ "$up" != "$ap" ] && [ "$up" != "lo" ]; then
        "$IPT" -C FORWARD -i "$ap" -o "$up" -s 192.168.49.0/24 -j ACCEPT 2>/dev/null || \
            "$IPT" -I FORWARD 1 -i "$ap" -o "$up" -s 192.168.49.0/24 -j ACCEPT || { set_error NAT_FAILED; return 1; }
        "$IPT" -C FORWARD -i "$up" -o "$ap" -d 192.168.49.0/24 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
            "$IPT" -I FORWARD 2 -i "$up" -o "$ap" -d 192.168.49.0/24 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT || { set_error NAT_FAILED; return 1; }
        "$IPT" -t nat -C POSTROUTING -s 192.168.49.0/24 -o "$up" -j MASQUERADE 2>/dev/null || \
            "$IPT" -t nat -I POSTROUTING 1 -s 192.168.49.0/24 -o "$up" -j MASQUERADE || { set_error NAT_FAILED; return 1; }
    fi
    # 客户端在拿到地址前只会发广播 DISCOVER（源 0.0.0.0），Tesla 自带 INPUT 规则
    # 有可能把它丢掉，表现为"能连上、手动填 IP 能上网，但 DHCP 永远超时"。
    for spec in "-p udp --dport 67" "-p udp --dport 68" "-p icmp"; do
        "$IPT" -C INPUT -i "$ap" $spec -j ACCEPT 2>/dev/null || \
            "$IPT" -I INPUT 1 -i "$ap" $spec -j ACCEPT 2>/dev/null || true
    done
    return 0
}

start_ap() {
    local phy sig psk_text rc ok i created
    [ "$ENABLED" = "1" ] || { stop_ap; return 0; }
    if [ ! -f "$CONF_FILE" ]; then save_config || true; fi
    ensure_tools || { set_error TOOLS_MISSING; return 1; }
    sig="${SSID_HEX}:${PSK_HEX}"
    if resolve_ap_iface && is_active && [ -f "$APPLIED_SIG" ] && [ "$(cat "$APPLIED_SIG" 2>/dev/null || true)" = "$sig" ]; then
        if ! "$IP" addr replace 192.168.49.1/24 brd 192.168.49.255 dev "$AP_IF" >/dev/null 2>&1; then
            "$IP" link set "$AP_IF" up >/dev/null 2>&1 || true
            "$IP" addr add 192.168.49.1/24 brd 192.168.49.255 dev "$AP_IF" >/dev/null 2>&1 || true
        fi
        "$IP" addr show "$AP_IF" 2>/dev/null | grep -q '192.168.49.1/' || {
            log "cannot apply 192.168.49.1/24 on $AP_IF"
            set_error IP_CONFIG_FAILED
            return 1
        }
        ensure_dhcp_and_nat || return 1
        clear_error
        return 0
    fi
    stop_ap
    clear_error
    if ! phy=$(find_ap_phy); then
        set_error NO_AP_RADIO
        write_diagnostics
        return 1
    fi
    AP_PHY="$phy"
    if ! choose_ap_iface_name; then
        set_error AP_IFACE_FAILED
        write_diagnostics
        return 1
    fi
    # A stale owned interface must be removed before recreating it.
    if iface_exists "$AP_IF"; then
        if [ "$AP_IF" != "$STA_IF" ] && iface_wireless "$AP_IF"; then
            "$IW" dev "$AP_IF" del 2>/dev/null || "$IP" link del "$AP_IF" 2>/dev/null || true
            sleep 0.2
        fi
    fi
    if iface_exists "$AP_IF"; then
        set_error AP_IFACE_FAILED
        write_diagnostics
        return 1
    fi
    created=0
    if "$IW" phy "$phy" interface add "$AP_IF" type __ap >>"$LOG" 2>&1; then
        created=1
        log "created $AP_IF type __ap on phy=$phy"
    elif "$IW" phy "$phy" interface add "$AP_IF" type managed >>"$LOG" 2>&1; then
        created=1
        log "created $AP_IF type managed on phy=$phy; wpa_supplicant will switch it to AP"
    fi
    if [ "$created" != "1" ]; then
        set_error AP_IFACE_FAILED
        write_diagnostics
        return 1
    fi
    AP_OWNED=1
    write_ap_state
    if ! "$IP" link set dev "$AP_IF" up >/dev/null 2>&1; then
        stop_ap
        set_error AP_IFACE_FAILED
        write_diagnostics
        return 1
    fi
    psk_text=$(printf '%s' "$PSK_HEX" | /usr/bin/xxd -r -p 2>/dev/null) || { stop_ap; set_error INVALID_PSK; return 1; }
    (
        umask 077
        cat > "$WPA_CONF" <<EOF
ctrl_interface=${RUN_DIR}/wpa_ctrl
ctrl_interface_group=0
ap_scan=2
country=CN
network={
    ssid=$SSID_HEX
    mode=2
    frequency=5745
    key_mgmt=WPA-PSK
    proto=RSN
    pairwise=CCMP
    group=CCMP
    psk="$psk_text"
}
EOF
    ) || { stop_ap; set_error CONFIG_WRITE_FAILED; return 1; }
    rm -f "$AP_PID" "$WPA_LOG"
    "$BIN_DIR/wpa_supplicant_ap" -B -D nl80211 -i "$AP_IF" -c "$WPA_CONF" -P "$AP_PID" -f "$WPA_LOG" >>"$LOG" 2>&1 9>&-
    rc=$?
    if [ "$rc" -ne 0 ]; then
        stop_ap
        set_error AP_START_FAILED
        write_diagnostics
        return 1
    fi
    ok=0
    for i in $(seq 1 32); do
        sleep 0.2
        if is_active && "$IW" dev "$AP_IF" info 2>/dev/null | grep -q 'ssid '; then ok=1; break; fi
    done
    if [ "$ok" -ne 1 ]; then
        stop_ap
        set_error AP_START_FAILED
        write_diagnostics
        return 1
    fi
    if ! "$IP" addr replace 192.168.49.1/24 brd 192.168.49.255 dev "$AP_IF" >>"$LOG" 2>&1; then
        stop_ap
        set_error IP_CONFIG_FAILED
        return 1
    fi
    if ! ensure_dhcp_and_nat; then
        stop_ap
        return 1
    fi
    printf '%s' "$sig" > "$APPLIED_SIG"
    log "hotspot started on phy=$phy iface=$AP_IF ch=149 ssid_hex=$SSID_HEX"
    clear_error
    return 0
}

count_clients() {
    local c=0
    if [ -f "$LEASES" ]; then
        c=$(awk 'NF>=3 && $1 != "expires" {n++} END{print n+0}' "$LEASES" 2>/dev/null || echo 0)
    fi
    echo "$c"
}

print_status() {
    local mode="${1:-status}" active=false ok=true err="" c=0 up="" upstream_type="none" ap=""
    STA_IF=$(find_sta_iface 2>/dev/null || true)
    if ! load_ap_state; then
        choose_ap_iface_name >/dev/null 2>&1 || true
    fi
    ap="${AP_IF:-$DEFAULT_AP_IF}"
    is_active && active=true
    if [ "$mode" = "command" ] && [ "$ENABLED" = "1" ] && [ "$active" != "true" ]; then ok=false; fi
    if [ -f "$ERROR_FILE" ]; then err=$(tr -cd 'A-Z0-9_' < "$ERROR_FILE" 2>/dev/null || true); fi
    c=$(count_clients)
    if [ -f "$UPSTREAM_FILE" ]; then up=$(cat "$UPSTREAM_FILE" 2>/dev/null || true); fi
    if [ -n "$up" ]; then
        if "$IP" route show table cellular default 2>/dev/null | grep -q "dev $up"; then upstream_type="cellular"; else upstream_type="wifi"; fi
    fi
    printf '{"ok":%s,"enabled":%s,"active":%s,"iface":"%s","phy":"%s","ssid_hex":"%s","psk_hex":"%s","security":"WPA2-PSK","cipher":"AES-CCMP","band":"5 GHz","channel":149,"frequency_mhz":5745,"ip":"192.168.49.1","clients":%s,"upstream":"%s","upstream_type":"%s","error":"%s"}\n' \
        "$ok" "$([ "$ENABLED" = "1" ] && echo true || echo false)" "$active" "$ap" "${AP_PHY:-}" "$SSID_HEX" "$PSK_HEX" "$c" "$up" "$upstream_type" "$err"
}

emit_error() {
    printf '{"ok":false,"error":"%s"}\n' "$1"
}

acquire_lock() {
    exec 9>"${RUN_DIR}/ap-control.lock" || return 1
    /usr/bin/flock -w 9 9 || return 1
    return 0
}

RAW_ARGS="${1:-status}"
read -r -a ARGS <<< "$RAW_ARGS"
CMD="${ARGS[0]:-status}"

case "$CMD" in
    status)
        load_config
        print_status status
        ;;
    reconcile)
        acquire_lock || exit 0
        load_config
        start_ap || true
        ;;
    enable)
        acquire_lock || exit 0
        load_config
        ENABLED=1
        save_config || true
        start_ap || true
        print_status command
        ;;
    disable)
        acquire_lock || exit 0
        load_config
        ENABLED=0
        save_config || true
        stop_ap
        clear_error
        print_status command
        ;;
    toggle)
        acquire_lock || exit 0
        load_config
        if [ "$ENABLED" = "1" ]; then ENABLED=0; else ENABLED=1; fi
        save_config || true
        if [ "$ENABLED" = "1" ]; then start_ap || true; else stop_ap; clear_error; fi
        print_status command
        ;;
    set)
        acquire_lock || exit 0
        load_config
        new_ssid="${ARGS[1]:-}"
        new_psk="${ARGS[2]:-}"
        if ! validate_ssid_hex "$new_ssid"; then emit_error INVALID_SSID; exit 0; fi
        if [ "$new_psk" != "-" ]; then
            if ! validate_psk_hex "$new_psk"; then emit_error INVALID_PSK; exit 0; fi
            PSK_HEX="$new_psk"
        fi
        SSID_HEX="$new_ssid"
        save_config || { emit_error SAVE_FAILED; exit 0; }
        if [ "$ENABLED" = "1" ]; then start_ap || true; else clear_error; fi
        print_status command
        ;;
    on-stop|on-uninstall)
        acquire_lock || exit 0
        stop_ap
        clear_error
        ;;
    *)
        emit_error UNKNOWN_COMMAND
        ;;
esac
exit 0
