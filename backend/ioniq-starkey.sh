#!/bin/sh
# ioniq-starkey.sh - Physical Console Star (0x17), Steering-Wheel Star (0x02), Console MAP (0x15),
# Console NAV (0x16), Console MEDIA (0x12), Steering-Wheel MODE (0x07) button mapper &
# Steering-Wheel Track Rocker swap for Gen5W_L.
# Listens to:
#   - system D-Bus com.lge.car.micom.can (fallback when libhudshim.so is not installed):
#       NotifyKeyFrontPannelEvent (0x17 0x01 = press) -> Console / faceplate Star (★)
#       NotifyKeySWRCEvent        (0x02 0x01 = press) -> Steering-wheel Star (★)
#   - /run/iap2bt/hwkey.fifo (written by libhudshim.so when suppressed at UART):
#       "panel" -> Console / faceplate Star (★, 0x17)
#       "wheel" -> Steering-wheel Star (★, SWRC 0x02)
#       "map"   -> Console MAP button (0x15)
#       "nav"   -> Console NAV button (0x16)
#       "media" -> Console MEDIA button (0x12)
#       "mode"  -> Steering-wheel MODE button (SWRC 0x07)
# Modes (independent for panel, wheel, map, nav, media, mode):
#   control            -> writes press counter + epoch to /run/ioniqapp/starkey.n (HomeScreen opens IONIQ Control)
#   carplay            -> switches foreground to Apple CarPlay or Android Auto (screen-only OEM transition)
#   carplay_home       -> writes "\n" ("") to /run/iap2bt/cpaac.requi (CarPlay Home / App Grid) + brings CarPlay front if needed
#   carplay_maps       -> writes "maps:\n" to /run/iap2bt/cpaac.requi + brings CarPlay front if needed
#   carplay_music      -> writes "music:\n" to /run/iap2bt/cpaac.requi (Apple Music) + brings CarPlay front if needed
#   carplay_nowplaying -> writes "nowplaying:\n" to /run/iap2bt/cpaac.requi + brings CarPlay front if needed
#   carplay_next       -> cycles to the next paired phone via iap2bt 127.0.0.1:7099/switch-next (with vbtd + /switch?addr= fallback)
#   climate            -> switches foreground to native Climate screen (APP_CLIMATE = 13 / 0x0d, reason = 801 / 0x321)
#   precond            -> toggles manual battery pre-conditioning + native Hyundai system pop-up
#   sli                -> sends Speed Limit Info (ISLA mute / SLI) command + native Hyundai pop-up
#   script             -> runs /rw_data/ioniqapp/star.sh or star.sh from USB stick + native Hyundai pop-up
#   off                -> stock Hyundai behavior only
# With "toggle on", a second press of carplay / control / climate returns to Home (or previous CarPlay/AA screen from Climate).
# Usage:
#   ioniq-starkey.sh {control|carplay|carplay_home|carplay_maps|carplay_music|carplay_nowplaying|carplay_next|climate|precond|sli|script|off|state|wheel_state|map_state|nav_state|media_state|mode_state|watcher_state|watch|restart|simulate [panel|wheel|map|nav|media|mode]}
#   ioniq-starkey.sh {wheel|map|nav|media|mode} <mode>
#   ioniq-starkey.sh {toggle|swrc_swap} {on|off|state}
#   ioniq-starkey.sh tunekey {off|up_next|up_prev|state}
set -u

PATH=/usr/sbin:/sbin:/usr/bin:/bin:$PATH
export PATH

BASE=${IONIQAPP_BASE:-/rw_data/ioniqapp}
BIN="$BASE/bin"
LOGDIR="$BASE/logs"
RUNDIR=${IONIQAPP_RUNDIR:-/run/ioniqapp}
if ! mkdir -p "$LOGDIR" 2>/dev/null || [ ! -w "$LOGDIR" ]; then
    LOGDIR=/tmp
fi
if ! mkdir -p "$RUNDIR" 2>/dev/null || [ ! -w "$RUNDIR" ]; then
    RUNDIR=/tmp
fi

SETTINGS_FILE="$BASE/settings.conf"
[ -f "${0%/*}/ioniq-lang.sh" ] && . "${0%/*}/ioniq-lang.sh"
. "${0%/*}/ioniq-vehicle.sh"

LOG="$LOGDIR/starkey.log"
FLAG="$BASE/starkey_mode"
WFLAG="$BASE/wheelkey_mode"
MFLAG="$BASE/mapkey_mode"
NFLAG="$BASE/navkey_mode"
EFLAG="$BASE/mediakey_mode"
KFLAG="$BASE/modekey_mode"
TFLAG="$BASE/star_toggle"
SWAPFLAG="$BASE/swrc_swap"
TUNEFLAG="$BASE/tunekey_mode"
ADDIO_TUNEFLAG=${IONIQAPP_ADDIO_TUNEKEY_MODE:-/rw_data/om/iap2/tunekey_mode}
IAP2_RUN="${IONIQAPP_IAP2_RUN:-/run/iap2bt}"
IAP2_SWITCH_URL="${IONIQ_IAP2_URL:-http://127.0.0.1:7099}"
LAST_SWITCH_MAC_FILE="${IONIQ_LAST_SWITCH_MAC:-/tmp/ioniqapp_last_switch_mac}"
HWKEY_FIFO="$IAP2_RUN/hwkey.fifo"
REQU_FILE="$IAP2_RUN/cpaac.requi"
CLIMATE_APP_ID=13
CLIMATE_REASON=801
DBUS_SEND=${IONIQ_DBUS_SEND:-dbus-send}
PGF="$RUNDIR/starkey.pgid"
CNT="$RUNDIR/starkey.n"
FRONT="$RUNDIR/starkey.front"   # "<app in front> <the one before> <uptime of the change, 1/100 s>"
UPTIME_FILE=${IONIQ_UPTIME_FILE:-/proc/uptime}

log_sk() {
    printf '[%s] %s\n' "$(date '+%H:%M:%S' 2>/dev/null || echo 00:00:00)" "$*" >> "$LOG" 2>/dev/null || true
    chsmack -a '_' "$LOG" 2>/dev/null || true
}

is_running() {
    [ -f "$PGF" ] || return 1
    _p=$(cat "$PGF" 2>/dev/null || echo "")
    case "$_p" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$_p" 2>/dev/null && [ -r "/proc/$_p/cmdline" ] && tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null | grep -q 'ioniq-starkey'
}

valid_mode() {
    case "$1" in
        control|carplay|carplay_home|carplay_maps|carplay_music|carplay_nowplaying|carplay_next|climate|precond|sli|script|off) return 0 ;;
        *) return 1 ;;
    esac
}

read_mode_file() {
    [ -f "$1" ] || { echo "off"; return; }
    _m=$(tr -d '\r\n ' < "$1" 2>/dev/null)
    [ "$_m" = "precond" ] && ! has_ev_features && _m="off"
    if valid_mode "$_m" && [ "$_m" != "off" ]; then
        echo "$_m"
    else
        echo "off"
    fi
}

get_mode() {
    read_mode_file "$FLAG"
}

get_wheel_mode() {
    read_mode_file "$WFLAG"
}

get_map_mode() {
    read_mode_file "$MFLAG"
}

get_nav_mode() {
    read_mode_file "$NFLAG"
}

get_media_mode() {
    read_mode_file "$EFLAG"
}

get_modekey_mode() {
    read_mode_file "$KFLAG"
}

# Preconditioning does nothing in a car that is not electric. addioCable takes every key with a mode file away
# from the car, so such a file is put aside: the key does what it does in the car. It comes back for an electric car.
park_precond() {
    _ev=""
    for _f in "$FLAG" "$WFLAG" "$MFLAG" "$NFLAG" "$EFLAG" "$KFLAG"; do
        [ -f "$_f" ] || [ -f "$_f.ev" ] || continue
        [ -n "$_ev" ] || { has_ev_features && _ev=1 || _ev=0; }
        if [ "$_ev" = 1 ]; then
            [ -f "$_f.ev" ] || continue
            if [ -s "$_f" ]; then rm -f "$_f.ev"; else mv -f "$_f.ev" "$_f" 2>/dev/null || true; fi
        elif [ -f "$_f" ] && [ "$(tr -d '\r\n ' < "$_f" 2>/dev/null)" = precond ]; then
            mv -f "$_f" "$_f.ev" 2>/dev/null && log_sk "${_f##*/}: precond needs an electric car - the key is the car's again"
        fi
    done
}

any_armed() {
    [ "$(get_mode)" != "off" ] || [ "$(get_wheel_mode)" != "off" ] || \
        [ "$(get_map_mode)" != "off" ] || [ "$(get_nav_mode)" != "off" ] || \
        [ "$(get_media_mode)" != "off" ] || [ "$(get_modekey_mode)" != "off" ]
}

helper_bin() {
    if [ -x "$BIN/$1" ]; then
        echo "$BIN/$1"
    else
        _sd=${0%/*}
        [ -x "$_sd/$1" ] && echo "$_sd/$1" || echo "$BIN/$1"
    fi
}

bump_control_counter() {
    _who=$1
    _cur=$(cat "$CNT" 2>/dev/null || echo "0 0")
    set -- $_cur
    _n=$((${1:-0} + 1))
    _ts=$(date +%s 2>/dev/null || echo 0)
    printf '%s %s\n' "$_n" "$_ts" > "$CNT.tmp" 2>/dev/null && mv -f "$CNT.tmp" "$CNT" 2>/dev/null || true
    chmod 644 "$CNT" 2>/dev/null || true
    chsmack -a '_' "$CNT" 2>/dev/null || true
    log_sk "$_who pressed (#$_n) -> open IONIQ Control"
}

find_star_script() {
    if [ -f "$BASE/star.sh" ]; then
        echo "$BASE/star.sh"
        return 0
    fi
    for _m in $(awk '$2 ~ "^/media/usb" || $2 ~ "^/run/media" || $2 ~ "^/mnt/usb" {print $2}' /proc/mounts 2>/dev/null); do
        if [ -f "$_m/star.sh" ]; then
            echo "$_m/star.sh"
            return 0
        fi
    done
    if [ "${IONIQAPP_MOCK:-0}" = "1" ] && [ -f /tmp/mock-usb/star.sh ]; then
        echo "/tmp/mock-usb/star.sh"
        return 0
    fi
    return 1
}

run_star_script() {
    _pop=$(helper_bin ioniq-popup.sh)
    _sf=$(find_star_script 2>/dev/null || echo "")
    if [ -z "$_sf" ]; then
        log_sk "$1 star pressed -> star.sh not found"
        if [ -x "$_pop" ]; then
            /bin/sh "$_pop" "$(msg star_script_missing_title)" "$(msg star_script_missing_body)" 6000 </dev/null >/dev/null 2>&1 &
        fi
        return 0
    fi
    _rundir="$BASE/run"
    _slog="$LOGDIR/star-script.log"
    mkdir -p "$_rundir" "$LOGDIR" 2>/dev/null || true
    cp -f "$_sf" "$_rundir/star.sh" 2>/dev/null || return 0
    chmod 755 "$_rundir/star.sh" 2>/dev/null || true
    chsmack -a '_' "$_rundir/star.sh" 2>/dev/null || true
    log_sk "$1 star pressed -> running $_sf"
    (
        {
            echo "[$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo 0)] STAR RUN $_sf"
            /bin/sh "$_rundir/star.sh"; rc=$?
            echo "[exit $rc]"
        } > "$_slog" 2>&1
        chsmack -a '_' "$_slog" 2>/dev/null || true
        res=$(grep -a "RESULT:" "$_slog" 2>/dev/null | tail -n 1 | sed 's/.*RESULT: *//')
        [ -n "$res" ] || res=$(grep -a -v '^\[exit ' "$_slog" 2>/dev/null | grep -a '[^[:space:]]' | tail -n 1)
        if [ -x "$_pop" ]; then
            if [ "$rc" = "0" ]; then
                /bin/sh "$_pop" "$(msg usb_done_title star.sh)" "${res:-$(msg usb_done_body)}" 5000
            else
                /bin/sh "$_pop" "$(msg usb_failed_title star.sh) (exit $rc)" "${res:-$(msg usb_failed_body)}" 7000
            fi
        fi
    ) </dev/null >/dev/null 2>&1 &
}

session_bus() {
    [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ] && return 0
    [ -s /tmp/session_appmgr.env ] && . /tmp/session_appmgr.env 2>/dev/null
    [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ] || DBUS_SESSION_BUS_ADDRESS=$(head -n 1 /tmp/session_appmgr 2>/dev/null | tr -d '\r\n')
    [ -n "$DBUS_SESSION_BUS_ADDRESS" ] || return 1
    export DBUS_SESSION_BUS_ADDRESS
}

now_cs() {   # uptime in 1/100 s, without a process
    read -r _cs _x 2>/dev/null < "$UPTIME_FILE" || return 1
    case "$_cs" in *[!0-9.]*|*.*.*|'') return 1 ;; *.[0-9][0-9]) ;; *) return 1 ;; esac
    _ci=${_cs%.*}; _cf=${_cs#*.}
    echo "$((_ci * 100 + ${_cf#0}))"
}

# Reads dbus-monitor on stdin and keeps $FRONT up to date. Only the first number of each signal is the app.
track_front() {
    _cur=0; _want=""
    while read -r _a _b _c; do
        case "$_a $_b $_c" in *member=front_drawing_application*) _want=1; continue ;; esac
        [ -n "$_want" ] && [ "$_a" = int32 ] || continue
        _want=""
        case "$_b" in ''|*[!0-9]*) continue ;; esac
        [ "$_b" != "$_cur" ] || continue
        printf '%s %s %s\n' "$_b" "$_cur" "$(now_cs)" > "$FRONT.tmp" 2>/dev/null && mv -f "$FRONT.tmp" "$FRONT" 2>/dev/null
        _cur=$_b
    done
}

# The car has its own action for the button, at the same moment. When the screen changed less than a second ago,
# that was this press: then $_fr becomes the app from before it.
front_before_press() {
    [ "${_taken:-0}" != 1 ] || return 0     # the car did not see this press, so the change was not its doing
    [ -s "$FRONT" ] && read -r _f_now _f_old _f_at < "$FRONT" || return 0
    case "$_f_now$_f_old$_f_at" in *[!0-9]*) return 0 ;; esac
    [ -n "$_f_at" ] && [ "$_f_old" != 0 ] && _t=$(now_cs) || return 0
    [ "$((_t - _f_at))" -ge 0 ] && [ "$((_t - _f_at))" -lt 100 ] || return 0
    _fr="int32 $_f_old"
}

# In toggle mode: 0 when CarPlay (110) or Android Auto (111) is on the front screen and Home (11) was asked for.
back_home() {
    [ -f "$TFLAG" ] && command -v "$DBUS_SEND" >/dev/null 2>&1 || return 1
    session_bus || return 1
    _fr=$("$DBUS_SEND" --session --print-reply --reply-timeout=1000 --dest=com.lge.hyundai.avn.appmanager /Information \
        com.lge.avn.appmanager.info.ask_drawing_application int32:1 2>/dev/null | tail -n 1)
    _raw_fr="$_fr"
    front_before_press
    case "$_fr" in *"int32 110"|*"int32 111") ;; *) return 1 ;; esac
    # Standalone installs without libhudshim.so: stock ★ ("Home") may already have transitioned
    # 110/111 -> 11 (<1 s ago). Do NOT send a second Home transition, because reason=30 when
    # AppHomeScreen's previousAppID == 11 bounces Page 1 (6x2 App Grid) back to Page 0 (Widgets).
    case "$_raw_fr" in *"int32 11") return 0 ;; esac
    "$DBUS_SEND" --session --print-reply --reply-timeout=2500 --dest=com.lge.hyundai.avn.appmanager /transition \
        com.lge.avn.appmanager.screentransition.request int32:304 int32:11 int32:30 int32:1 int32:0 >/dev/null 2>&1 || true
    return 0
}

# Atomically request a CarPlay UI page ("" / "maps:" / "music:" / "nowplaying:") via libcpaac.so
write_requi() {
    mkdir -p "$IAP2_RUN" 2>/dev/null || true
    chmod 777 "$IAP2_RUN" 2>/dev/null || true
    chsmack -a '*' "$IAP2_RUN" 2>/dev/null || true
    if printf '%s\n' "$1" > "$REQU_FILE.tmp" 2>/dev/null; then
        chmod 644 "$REQU_FILE.tmp" 2>/dev/null || true
        chsmack -a '*' "$REQU_FILE.tmp" 2>/dev/null || true
        mv -f "$REQU_FILE.tmp" "$REQU_FILE" 2>/dev/null || true
    fi
}

# 0 when Apple CarPlay (110) is already the foreground screen.
carplay_is_front() {
    command -v "$DBUS_SEND" >/dev/null 2>&1 || return 1
    session_bus || return 1
    _fr=$("$DBUS_SEND" --session --print-reply --reply-timeout=1000 --dest=com.lge.hyundai.avn.appmanager /Information \
        com.lge.avn.appmanager.info.ask_drawing_application int32:1 2>/dev/null | tail -n 1)
    case "$_fr" in *"int32 110") return 0 ;; esac
    return 1
}

# Jump to a specific CarPlay sub-page (Home/Apps, Maps, Apple Music, Now Playing).
# Never toggles back to Hyundai Home; skips carplay_front when CarPlay (110) is already foreground
# so ApplicationManager isn't poked while libcpaac.so executes RequestUI().
open_carplay_subpage() {
    _which=$1
    _url=$2
    _desc=$3
    write_requi "$_url"
    if carplay_is_front; then
        log_sk "$_which pressed, CarPlay already front -> $_desc (cpaac.requi=$_url)"
        return 0
    fi
    _ctl=$(helper_bin ioniqapp-ctl.sh)
    log_sk "$_which pressed -> $_desc (cpaac.requi=$_url)"
    if [ -x "$_ctl" ] || [ -f "$_ctl" ]; then
        IONIQ_CP_PAGE=$_url /bin/sh "$_ctl" carplay_front </dev/null >/dev/null 2>&1 &
    fi
}

# Non-blocking loopback HTTP GET for iap2bt (127.0.0.1:7099).
# Sets $_http_body and $_http_rc (0 on 2xx, 404 on HTTP 404, 1 otherwise).
http_fetch() {
    _url=$1
    _http_body=""
    _http_rc=1
    _ef="$RUNDIR/sk_http.$$.err"
    if [ -n "${IONIQ_WGET:-}" ]; then
        _rc=0
        _http_body=$($IONIQ_WGET -O- -T 3 "$_url" 2>"$_ef") || _rc=$?
        if [ "$_rc" = "0" ]; then
            _http_rc=0
        elif grep -q '404' "$_ef" 2>/dev/null; then
            _http_rc=404
        fi
        rm -f "$_ef" 2>/dev/null || true
        return 0
    fi
    _appd="${IONIQ_HTTP_BIN:-$(helper_bin ioniqappd)}"
    if [ -n "$_appd" ] && [ -x "$_appd" ]; then
        _rc=0
        _http_body=$("$_appd" --http-get "$_url" 2>/dev/null) || _rc=$?
        case "$_rc" in
            0)  _http_rc=0 ;;
            44) _http_rc=404 ;;
            *)  _http_rc=1 ;;
        esac
        return 0
    fi
    _wg=""
    if [ -x "$BASE/bin/busybox" ]; then
        _wg="$BASE/bin/busybox wget"
    elif command -v wget >/dev/null 2>&1; then
        _wg="wget"
    fi
    if [ -n "$_wg" ]; then
        _rc=0
        _http_body=$($_wg -O- -T 3 "$_url" 2>"$_ef") || _rc=$?
        if [ "$_rc" = "0" ]; then
            _http_rc=0
        elif grep -q '404' "$_ef" 2>/dev/null; then
            _http_rc=404
        fi
        rm -f "$_ef" 2>/dev/null || true
        return 0
    fi
    if command -v curl >/dev/null 2>&1; then
        _out=$(curl -sS --max-time 3 -w '\n__HTTP_CODE__%{http_code}' "$_url" 2>/dev/null || echo "")
        _code=${_out##*__HTTP_CODE__}
        if [ "$_code" != "$_out" ]; then
            _http_body=${_out%__HTTP_CODE__*}
            _http_body=$(printf '%s' "$_http_body" | sed '$s/\r$//')
            case "$_code" in
                200|204) _http_rc=0 ;;
                404)     _http_rc=404 ;;
                *)       _http_rc=1 ;;
            esac
        fi
    fi
    return 0
}

notify_switch_phone() {
    _body=$1
    _pop=$(helper_bin ioniq-popup.sh)
    _title=$(msg switch_phone_title)
    if [ -x "$_pop" ] || [ -f "$_pop" ]; then
        /bin/sh "$_pop" "$_title" "$_body" 3500 >/dev/null 2>&1 || true
    fi
    if [ -p "$IAP2_RUN/vs.notice" ]; then
        ( exec 3<>"$IAP2_RUN/vs.notice" && printf 'phone.arrow.up.right|%s|%s\n' "$_title" "$_body" >&3 ) 2>/dev/null || true
    fi
}

# Fallback paired BT device enumeration via vbtd CommonAPI names on session bus (sorted uppercase MACs).
list_paired_macs_vbtd() {
    command -v "$DBUS_SEND" >/dev/null 2>&1 || return 0
    session_bus || return 0
    "$DBUS_SEND" --session --print-reply --reply-timeout=1500 \
        --dest=org.freedesktop.DBus /org/freedesktop/DBus \
        org.freedesktop.DBus.ListNames 2>/dev/null | \
        sed -n 's/.*dev_\([0-9A-Fa-f][0-9A-Fa-f]_[0-9A-Fa-f][0-9A-Fa-f]_[0-9A-Fa-f][0-9A-Fa-f]_[0-9A-Fa-f][0-9A-Fa-f]_[0-9A-Fa-f][0-9A-Fa-f]_[0-9A-Fa-f][0-9A-Fa-f]\).*/\1/p' | \
        tr '_a-f' ':A-F' | LC_ALL=C sort -u
}

# Resolve a paired phone's Bluetooth friendly name via vbtd's CommonAPI getAliasAttribute (#121).
lookup_bt_alias_vbtd() {
    _qmac=$(printf '%s' "${1:-}" | tr 'a-f:' 'A-F_')
    case "$_qmac" in
        [0-9A-F][0-9A-F]_[0-9A-F][0-9A-F]_[0-9A-F][0-9A-F]_[0-9A-F][0-9A-F]_[0-9A-F][0-9A-F]_[0-9A-F][0-9A-F]) ;;
        *) return 0 ;;
    esac
    command -v "$DBUS_SEND" >/dev/null 2>&1 || return 0
    session_bus || return 0
    _names=$("$DBUS_SEND" --session --print-reply --reply-timeout=1200 \
        --dest=org.freedesktop.DBus /org/freedesktop/DBus \
        org.freedesktop.DBus.ListNames 2>/dev/null) || return 0
    _dest=$(printf '%s\n' "$_names" | sed -n 's/.*string "\([^"]*\)".*/\1/p' | \
        while read -r _cand; do
            _cu=$(printf '%s' "$_cand" | tr 'a-z' 'A-Z')
            case "$_cu" in
                (*"DEV_${_qmac}"*) printf '%s\n' "$_cand"; break ;;
            esac
        done)
    [ -n "$_dest" ] || return 0
    _path="/dev_${_qmac}"
    case "$_dest" in
        (*dev_[0-9A-Fa-f][0-9A-Fa-f]_[0-9A-Fa-f][0-9A-Fa-f]_[0-9A-Fa-f][0-9A-Fa-f]_[0-9A-Fa-f][0-9A-Fa-f]_[0-9A-Fa-f][0-9A-Fa-f]_[0-9A-Fa-f][0-9A-Fa-f]*)
            _sfx=${_dest#*dev_}
            _path="/dev_$(printf '%s' "$_sfx" | cut -c1-17)"
            ;;
    esac
    _ans=$("$DBUS_SEND" --session --print-reply --reply-timeout=1000 \
        --dest="$_dest" "$_path" \
        org.bluez.Device.Device.v2_0.getAliasAttribute 2>/dev/null) || return 0
    printf '%s\n' "$_ans" | sed -n 's/^[[:space:]]*string "\(.*\)"[[:space:]]*$/\1/p' | \
        head -n 1 | tr '\t\r\n' '   ' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'
}

save_last_switch_mac() {
    [ -n "${1:-}" ] || return 0
    printf '%s\n' "$1" > "$LAST_SWITCH_MAC_FILE.tmp" 2>/dev/null && \
        mv -f "$LAST_SWITCH_MAC_FILE.tmp" "$LAST_SWITCH_MAC_FILE" 2>/dev/null || true
}

# Cycle to the next paired phone via iap2bt 127.0.0.1:7099/switch-next (with vbtd + /switch?addr= fallback).
switch_next_phone() {
    _which=$1
    (
        http_fetch "$IAP2_SWITCH_URL/switch-next"
        _line=$(printf '%s\n' "$_http_body" | head -n 1 | tr -d '\r')
        _tab=$(printf '\t')

        if [ "$_http_rc" = "0" ]; then
            case "$_line" in
                OK|"OK$_tab"*)
                    _rest=${_line#OK}
                    _rest=${_rest#"$_tab"}
                    _mac=${_rest%%"$_tab"*}
                    _name=""
                    case "$_rest" in
                        *"$_tab"*) _name=${_rest#*"$_tab"} ;;
                    esac
                    save_last_switch_mac "$_mac"
                    [ -d "$IAP2_RUN" ] && write_requi ""
                    if [ -z "$_name" ] || [ "$_name" = "$_mac" ]; then
                        _alias=$(lookup_bt_alias_vbtd "$_mac")
                        [ -n "$_alias" ] && _name="$_alias"
                    fi
                    _lbl="${_name:-$_mac}"
                    [ -n "$_lbl" ] || _lbl="phone"
                    log_sk "$_which pressed -> switch-next OK mac=$_mac name=$_name"
                    notify_switch_phone "$(msg switch_phone_to "$_lbl")"
                    exit 0
                    ;;
                ONLY_ONE|"ONLY_ONE$_tab"*)
                    log_sk "$_which pressed -> switch-next ONLY_ONE ($_line)"
                    notify_switch_phone "$(msg switch_phone_only_one)"
                    exit 0
                    ;;
                NO_PHONE*)
                    log_sk "$_which pressed -> switch-next NO_PHONE"
                    notify_switch_phone "$(msg switch_phone_none)"
                    exit 0
                    ;;
                BUSY*)
                    log_sk "$_which pressed -> switch-next BUSY"
                    notify_switch_phone "$(msg switch_phone_busy)"
                    exit 0
                    ;;
                NO|'')
                    _http_rc=404
                    ;;
            esac
        fi

        if [ "$_http_rc" = "404" ]; then
            _macs=$(list_paired_macs_vbtd)
            _first=""
            _next=""
            _count=0
            _last=""
            if [ -r "$LAST_SWITCH_MAC_FILE" ]; then
                _last=$(head -n 1 "$LAST_SWITCH_MAC_FILE" 2>/dev/null | tr -d '\r\n ' | tr 'a-f' 'A-F')
            fi
            _found_last=0
            for _m in $_macs; do
                [ -n "$_m" ] || continue
                _count=$((_count + 1))
                [ -n "$_first" ] || _first="$_m"
                if [ "$_found_last" = "1" ] && [ -z "$_next" ]; then
                    _next="$_m"
                fi
                if [ "$_m" = "$_last" ]; then
                    _found_last=1
                fi
            done
            if [ "$_count" -eq 0 ]; then
                log_sk "$_which pressed -> switch-next fallback: no paired phones"
                notify_switch_phone "$(msg switch_phone_none)"
                exit 0
            fi
            if [ "$_count" -eq 1 ] && [ "$_first" = "$_last" ]; then
                log_sk "$_which pressed -> switch-next fallback: only one phone ($_first)"
                notify_switch_phone "$(msg switch_phone_only_one)"
                exit 0
            fi
            [ -n "$_next" ] || _next="$_first"
            _enc=$(printf '%s' "$_next" | sed 's/:/%3A/g')
            http_fetch "$IAP2_SWITCH_URL/switch?addr=$_enc"
            _fb_line=$(printf '%s\n' "$_http_body" | head -n 1 | tr -d '\r')
            case "$_http_rc:$_fb_line" in
                0:OK*)
                    save_last_switch_mac "$_next"
                    [ -d "$IAP2_RUN" ] && write_requi ""
                    _fb_lbl=$(lookup_bt_alias_vbtd "$_next")
                    [ -n "$_fb_lbl" ] || _fb_lbl="$_next"
                    log_sk "$_which pressed -> switch-next fallback /switch?addr=$_next ok (name=$_fb_lbl)"
                    notify_switch_phone "$(msg switch_phone_to "$_fb_lbl")"
                    ;;
                *)
                    log_sk "$_which pressed -> switch-next fallback /switch?addr=$_next failed"
                    notify_switch_phone "$(msg switch_phone_offline)"
                    ;;
            esac
            exit 0
        fi

        log_sk "$_which pressed -> switch-next bridge offline (rc=$_http_rc)"
        notify_switch_phone "$(msg switch_phone_offline)"
    ) </dev/null >/dev/null 2>&1 &
}

# Switch to native Climate screen (APP_CLIMATE = 13 / 0x0d, reason = 801 / 0x321), or toggle back when already open.
open_or_toggle_climate() {
    _which=$1
    command -v "$DBUS_SEND" >/dev/null 2>&1 || return 0
    session_bus || return 0
    if [ -f "$TFLAG" ]; then
        _fr=$("$DBUS_SEND" --session --print-reply --reply-timeout=1000 --dest=com.lge.hyundai.avn.appmanager /Information \
            com.lge.avn.appmanager.info.ask_drawing_application int32:1 2>/dev/null | tail -n 1)
        front_before_press
        case "$_fr" in
            *"int32 $CLIMATE_APP_ID")
                _ret=11
                if [ -s "$FRONT" ]; then
                    read -r _fn _fo _fa < "$FRONT" 2>/dev/null || true
                    if [ "${_fn:-}" = "$CLIMATE_APP_ID" ] && { [ "${_fo:-}" = "110" ] || [ "${_fo:-}" = "111" ]; }; then
                        _ret="$_fo"
                    fi
                fi
                log_sk "$_which pressed, Climate ($CLIMATE_APP_ID) is open -> back to app $_ret"
                "$DBUS_SEND" --session --print-reply --reply-timeout=2500 --dest=com.lge.hyundai.avn.appmanager /transition \
                    com.lge.avn.appmanager.screentransition.request int32:304 int32:"$_ret" int32:30 int32:1 int32:0 >/dev/null 2>&1 || true
                return 0
                ;;
        esac
    fi
    log_sk "$_which pressed -> open Climate screen ($CLIMATE_APP_ID reason=$CLIMATE_REASON)"
    "$DBUS_SEND" --session --print-reply --reply-timeout=2500 --dest=com.lge.hyundai.avn.appmanager /transition \
        com.lge.avn.appmanager.screentransition.request int32:304 int32:"$CLIMATE_APP_ID" int32:"$CLIMATE_REASON" int32:1 int32:0 >/dev/null 2>&1 || true
}

# IONIQ Control is a page of the Home screen, and Home looks at the press counter only while it is in front. With
# the car's own Star action it got there by itself; a key that libhudshim.so took away has no action of its own.
# Returns 1 when the press must not count: a camera is in front, and Control would open later out of nowhere.
home_for_control() {
    [ "${_taken:-0}" = 1 ] && command -v "$DBUS_SEND" >/dev/null 2>&1 && session_bus || return 0
    _fr=$("$DBUS_SEND" --session --print-reply --reply-timeout=1000 --dest=com.lge.hyundai.avn.appmanager /Information \
        com.lge.avn.appmanager.info.ask_drawing_application int32:1 2>/dev/null | tail -n 1)
    case "$_fr" in
        *"int32 12"|*"int32 25") return 1 ;;
        *"int32 11"|*"int32 10") return 0 ;;    # Home, or the start screen before it
        *"int32 "*) ;;
        *) return 0 ;;
    esac
    "$DBUS_SEND" --session --print-reply --reply-timeout=2500 --dest=com.lge.hyundai.avn.appmanager /transition \
        com.lge.avn.appmanager.screentransition.request int32:304 int32:11 int32:30 int32:1 int32:0 >/dev/null 2>&1 || true
}

dispatch_action() {
    _which=$1
    _act=$2
    case "$_act" in
        control)
            if home_for_control; then
                bump_control_counter "$_which"
            else
                log_sk "$_which pressed, a camera is in front -> nothing"
            fi
            ;;
        carplay)
            if back_home; then
                log_sk "$_which pressed, app${_fr##*int32} is open -> back to Home"
                return 0
            fi
            _ctl=$(helper_bin ioniqapp-ctl.sh)
            log_sk "$_which pressed -> switch to CarPlay / Android Auto"
            if [ -x "$_ctl" ] || [ -f "$_ctl" ]; then
                /bin/sh "$_ctl" carplay_front </dev/null >/dev/null 2>&1 &
            fi
            ;;
        carplay_home)
            open_carplay_subpage "$_which" "" "open CarPlay Home / App Grid"
            ;;
        carplay_maps)
            open_carplay_subpage "$_which" "maps:" "open CarPlay Maps"
            ;;
        carplay_music)
            open_carplay_subpage "$_which" "music:" "open Apple Music"
            ;;
        carplay_nowplaying)
            open_carplay_subpage "$_which" "nowplaying:" "open CarPlay Now Playing"
            ;;
        carplay_next)
            switch_next_phone "$_which"
            ;;
        climate)
            open_or_toggle_climate "$_which"
            ;;
        precond)
            _pc=$(helper_bin ioniq-precond.sh)
            log_sk "$_which pressed -> toggle pre-conditioning"
            if [ -x "$_pc" ] || [ -f "$_pc" ]; then
                /bin/sh "$_pc" toggle star </dev/null >/dev/null 2>&1 &
            fi
            ;;
        sli)
            _sli=$(helper_bin ioniq-sli.sh)
            _pop=$(helper_bin ioniq-popup.sh)
            log_sk "$_which pressed -> trigger SLI / ISLA mute"
            (
                _r=""
                if [ -x "$_sli" ] || [ -f "$_sli" ]; then
                    _r=$(/bin/sh "$_sli" trigger 2>/dev/null) || true
                fi
                case "$_r" in
                    ok*) _t=$(msg sli_sent) ;;
                    off) _t=$(msg sli_trigger_off) ;;
                    *)   _t=$(msg trigger_not_sent) ;;
                esac
                if [ -x "$_pop" ] || [ -f "$_pop" ]; then
                    /bin/sh "$_pop" "$(msg sli_popup_title)" "$_t" 3500 >/dev/null 2>&1 || true
                fi
                if [ -p /run/iap2bt/vs.notice ]; then
                    ( exec 3<>/run/iap2bt/vs.notice && printf 'speedometer|%s|%s\n' "$(msg sli_popup_title)" "$_t" >&3 ) 2>/dev/null || true
                fi
            ) </dev/null >/dev/null 2>&1 &
            ;;
        script)
            run_star_script "$_which"
            ;;
    esac
}

handle_press() {
    _src=${1:-panel}
    case "$_src" in
        wheel) dispatch_action "wheel" "$(get_wheel_mode)" ;;
        map)   dispatch_action "map"   "$(get_map_mode)" ;;
        nav)   dispatch_action "nav"   "$(get_nav_mode)" ;;
        media) dispatch_action "media" "$(get_media_mode)" ;;
        mode)  dispatch_action "mode"  "$(get_modekey_mode)" ;;
        *)     dispatch_action "panel" "$(get_mode)" ;;
    esac
}

start_watcher() {
    is_running && return 0
    if command -v setsid >/dev/null 2>&1; then
        setsid /bin/sh "$0" watch </dev/null >/dev/null 2>&1 &
    else
        nohup /bin/sh "$0" watch </dev/null >/dev/null 2>&1 &
    fi
}

stop_watcher() {
    if [ -f "$PGF" ]; then
        _p=$(cat "$PGF" 2>/dev/null || echo "")
        [ -n "$_p" ] && is_running && { kill -TERM "-$_p" 2>/dev/null || kill "$_p" 2>/dev/null || true; }
        rm -f "$PGF" 2>/dev/null || true
    fi
}

apply_mode_file() {
    _target_file=$1
    _label=$2
    _val=$3
    if ! valid_mode "$_val"; then
        echo "invalid" >&2
        exit 2
    fi
    rm -f "$_target_file.ev" 2>/dev/null || true
    if [ "$_val" = "off" ]; then
        rm -f "$_target_file" 2>/dev/null || true
    else
        mkdir -p "$BASE" 2>/dev/null || true
        printf '%s\n' "$_val" > "$_target_file.tmp"
        chmod 644 "$_target_file.tmp" 2>/dev/null || true
        chsmack -a '_' "$_target_file.tmp" 2>/dev/null || true
        mv -f "$_target_file.tmp" "$_target_file"
        [ -s "$CNT" ] || { printf '0 0\n' > "$CNT" 2>/dev/null || true; chmod 644 "$CNT" 2>/dev/null || true; chsmack -a '_' "$CNT" 2>/dev/null || true; }
    fi
    sync 2>/dev/null || true
    if any_armed; then
        start_watcher
    else
        stop_watcher
    fi
    log_sk "$_label mode set to: $_val (panel=$(get_mode) wheel=$(get_wheel_mode) map=$(get_map_mode) nav=$(get_nav_mode) media=$(get_media_mode) mode=$(get_modekey_mode))"
    echo "$_val"
}

case "${1:-state}" in
    open_control)
        _taken=1
        if home_for_control; then
            bump_control_counter "${2:-carplay}"
        fi
        ;;
    control|carplay|carplay_home|carplay_maps|carplay_music|carplay_nowplaying|carplay_next|climate|precond|sli|script|off)
        apply_mode_file "$FLAG" "panel" "$1"
        ;;
    wheel)
        apply_mode_file "$WFLAG" "wheel" "${2:-off}"
        ;;
    map)
        apply_mode_file "$MFLAG" "map" "${2:-off}"
        ;;
    nav)
        apply_mode_file "$NFLAG" "nav" "${2:-off}"
        ;;
    media)
        apply_mode_file "$EFLAG" "media" "${2:-off}"
        ;;
    mode)
        apply_mode_file "$KFLAG" "mode" "${2:-off}"
        ;;
    swrc_swap)
        case "${2:-state}" in
            on)
                mkdir -p "$BASE" 2>/dev/null || true
                printf '1\n' > "$SWAPFLAG.tmp"
                chmod 644 "$SWAPFLAG.tmp" 2>/dev/null || true
                chsmack -a '_' "$SWAPFLAG.tmp" 2>/dev/null || true
                mv -f "$SWAPFLAG.tmp" "$SWAPFLAG"
                sync 2>/dev/null || true
                log_sk "swrc_swap set to: on"
                echo "on"
                ;;
            off)
                rm -f "$SWAPFLAG" 2>/dev/null || true
                sync 2>/dev/null || true
                log_sk "swrc_swap set to: off"
                echo "off"
                ;;
            state)
                [ -f "$SWAPFLAG" ] && echo "on" || echo "off"
                ;;
            *) echo "invalid" >&2; exit 2 ;;
        esac
        ;;
    tunekey)
        case "${2:-state}" in
            up_next|up_prev)
                mkdir -p "$BASE" 2>/dev/null || true
                printf '%s\n' "$2" > "$TUNEFLAG.tmp"
                chmod 644 "$TUNEFLAG.tmp" 2>/dev/null || true
                chsmack -a '_' "$TUNEFLAG.tmp" 2>/dev/null || true
                mv -f "$TUNEFLAG.tmp" "$TUNEFLAG"
                _ad=$(dirname "$ADDIO_TUNEFLAG")
                if [ -d "$_ad" ]; then
                    if printf '%s\n' "$2" > "$ADDIO_TUNEFLAG.tmp" 2>/dev/null; then
                        chmod 644 "$ADDIO_TUNEFLAG.tmp" 2>/dev/null || true
                        chsmack -a '*' "$ADDIO_TUNEFLAG.tmp" 2>/dev/null || true
                        mv -f "$ADDIO_TUNEFLAG.tmp" "$ADDIO_TUNEFLAG" 2>/dev/null || true
                    fi
                fi
                sync 2>/dev/null || true
                log_sk "tunekey set to: $2"
                echo "$2"
                ;;
            off)
                rm -f "$TUNEFLAG" "$ADDIO_TUNEFLAG" 2>/dev/null || true
                sync 2>/dev/null || true
                log_sk "tunekey set to: off"
                echo "off"
                ;;
            state)
                _tk=""
                if [ -f "$TUNEFLAG" ]; then
                    _tk=$(tr -d ' \t\r\n' < "$TUNEFLAG" 2>/dev/null)
                elif [ -f "$ADDIO_TUNEFLAG" ]; then
                    _tk=$(tr -d ' \t\r\n' < "$ADDIO_TUNEFLAG" 2>/dev/null)
                fi
                case "$_tk" in
                    up_next|1|on) echo "up_next" ;;
                    up_prev|2)    echo "up_prev" ;;
                    *)            echo "off" ;;
                esac
                ;;
            *) echo "invalid" >&2; exit 2 ;;
        esac
        ;;
    toggle)
        case "${2:-}" in
            on) : > "$TFLAG"; chmod 644 "$TFLAG" 2>/dev/null || true; chsmack -a '_' "$TFLAG" 2>/dev/null || true ;;
            off) rm -f "$TFLAG" ;;
            *) echo "invalid" >&2; exit 2 ;;
        esac
        sync 2>/dev/null || true
        is_running && { stop_watcher; start_watcher; }   # it follows the app in front only with the toggle on
        log_sk "toggle set to: $2"
        echo "$2"
        ;;
    state)
        get_mode
        ;;
    wheel_state)
        get_wheel_mode
        ;;
    map_state)
        get_map_mode
        ;;
    nav_state)
        get_nav_mode
        ;;
    media_state)
        get_media_mode
        ;;
    mode_state)
        get_modekey_mode
        ;;
    watcher_state)
        is_running && echo "running" || echo "stopped"
        ;;
    simulate)
        handle_press "${2:-panel}"
        echo "simulated"
        ;;
    ensure)     # from ioniqapp-boot.sh: only when it should run and does not
        any_armed && ! is_running && { log_sk "the button watcher is gone - starting it again"; start_watcher; }
        exit 0
        ;;
    restart)
        stop_watcher
        park_precond
        any_armed && start_watcher
        ;;
    watch)
        is_running && exit 0
        echo $$ > "$PGF"
        chsmack -a '_' "$PGF" 2>/dev/null || true
        [ -s "$CNT" ] || { printf '0 0\n' > "$CNT" 2>/dev/null || true; chmod 644 "$CNT" 2>/dev/null || true; chsmack -a '_' "$CNT" 2>/dev/null || true; }
        log_sk "==== hardware-button watcher started (panel=$(get_mode) wheel=$(get_wheel_mode) map=$(get_map_mode) nav=$(get_nav_mode) media=$(get_media_mode) mode=$(get_modekey_mode)) ===="
        trap 'rm -f "$PGF"; trap "" TERM; kill -TERM "-$$" 2>/dev/null || true; exit 0' TERM INT
        # Always open /run/iap2bt/hwkey.fifo (written by libhudshim.so for suppressed panel/wheel ★, MAP, NAV, MEDIA & MODE)
        mkdir -p "$IAP2_RUN" 2>/dev/null || true
        chmod 777 "$IAP2_RUN" 2>/dev/null || true
        chsmack -a '*' "$IAP2_RUN" 2>/dev/null || true
        if [ ! -p "$HWKEY_FIFO" ]; then
            rm -f "$HWKEY_FIFO" 2>/dev/null || true
            mkfifo -m 666 "$HWKEY_FIFO" 2>/dev/null || true
            chsmack -a '*' "$HWKEY_FIFO" 2>/dev/null || true
        fi
        if [ -p "$HWKEY_FIFO" ]; then
            (
                exec 3<>"$HWKEY_FIFO"
                _taken=1        # the car does not know about these presses
                while IFS= read -r _hk <&3; do
                    case "$_hk" in
                        panel) handle_press panel ;;
                        wheel) handle_press wheel ;;
                        map)   handle_press map ;;
                        nav)   handle_press nav ;;
                        media) handle_press media ;;
                        mode)  handle_press mode ;;
                    esac
                done
            ) </dev/null &
        fi
        rm -f "$FRONT" 2>/dev/null || true
        if [ -f "$TFLAG" ] && command -v dbus-monitor >/dev/null 2>&1; then
            (
                until session_bus; do sleep 5; done
                dbus-monitor --session \
                    "type='signal',interface='com.lge.avn.appmanager.info',member='front_drawing_application'" 2>/dev/null | track_front
            ) </dev/null &
        fi
        if ! command -v dbus-monitor >/dev/null 2>&1; then
            log_sk "dbus-monitor unavailable - watching hwkey.fifo only"
            while any_armed; do sleep 10; done
            rm -f "$PGF" 2>/dev/null || true
            trap '' TERM; kill -TERM "-$$" 2>/dev/null || true
            exit 0
        fi
        # When dbus-monitor ends, only the car's own events are missing for a moment. The reader above goes on:
        # without it the keys that addioCable keeps from the car would do nothing until the next start.
        _again=5
        while any_armed; do
        dbus-monitor --system \
            "type='signal',interface='com.lge.car.micom.can',member='NotifyKeyFrontPannelEvent'" \
            "type='signal',interface='com.lge.car.micom.can',member='NotifyKeySWRCEvent'" 2>>"$LOG" |
        {
            _ev="panel"
            while read -r a b c; do
                case "$a $b $c" in
                    *member=NotifyKeyFrontPannelEvent*) _ev="panel"; continue ;;
                    *member=NotifyKeySWRCEvent*)        _ev="wheel"; continue ;;
                esac
                if [ "$_ev" = "panel" ] && [ "$a" = "17" ] && [ "$b" = "01" ]; then
                    handle_press panel
                elif [ "$_ev" = "wheel" ] && [ "$a" = "02" ] && [ "$b" = "01" ]; then
                    handle_press wheel
                fi
            done
        }
        log_sk "dbus-monitor exited - again in $_again s"
        sleep "$_again"
        [ "$_again" -ge 60 ] || _again=$((_again * 2))
        done
        rm -f "$PGF" 2>/dev/null || true
        log_sk "watcher ended (no button is set)"
        trap '' TERM; kill -TERM "-$$" 2>/dev/null || true   # child dbus-monitor + hwkey.fifo reader
        ;;
    *)
        echo "Usage: $0 {control|carplay|carplay_home|carplay_maps|carplay_music|carplay_nowplaying|carplay_next|climate|precond|sli|script|off|wheel <mode>|map <mode>|nav <mode>|media <mode>|mode <mode>|toggle {on,off}|swrc_swap {on,off,state}|tunekey {off,up_next,up_prev,state}|state|wheel_state|map_state|nav_state|media_state|mode_state|watcher_state|watch|restart|simulate [panel|wheel|map|nav|media|mode]}" >&2
        exit 2
        ;;
esac
