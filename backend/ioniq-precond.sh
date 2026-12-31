#!/bin/sh
# ioniq-precond.sh - On-demand manual battery pre-conditioning for Gen5W_L (E-GMP & Hyundai Inster).
# Emulates stock navigation-to-charger CAN frames via micom UART (/dev/ttyS1):
#   - E-GMP (IONIQ 5/6, EV6, etc.): 0x4ED (9 km, 18 min), 10ms, 0x0C7=(2,3), 130ms, 0x0C7=(7,7), refresh 0x4ED every 2s.
#   - Hyundai Inster (car_type=85 / AX_E): 0x558 active (ff 00 00 00 00 00 60 60), 10ms,
#     0x227 active (ff 00 00 02 60 00 00 00), refresh 0x558 every 5s; stop sends 0x558 idle + 0x227 zero.
# Auto-cancels after configured manual limit (30 / 45 / 60 min; maps sessions stay at 30 min).
# Usage: ioniq-precond.sh {start [maps|ui|bar|star]|stop|toggle [bar|star|ui|maps]|state|elapsed|session}
set -u

PATH=/usr/sbin:/sbin:/usr/bin:/bin:$PATH
export PATH

BASE=${IONIQAPP_BASE:-/rw_data/ioniqapp}
BIN="$BASE/bin"
LOGDIR="$BASE/logs"
RUNDIR=${IONIQAPP_RUNDIR:-/run/ioniqapp}
mkdir -p "$LOGDIR" "$RUNDIR" 2>/dev/null || { LOGDIR=/tmp; RUNDIR=/tmp; }

TTY=${IONIQAPP_TTY:-/dev/ttyS1}
TTY_FILE=${IONIQAPP_TTY_FILE:-}
LOG="$LOGDIR/precond.log"
PIDF="$RUNDIR/precond.pid"
TSF="$RUNDIR/precond.ts"
MAXSF="$RUNDIR/precond.max_s"
MAX_MIN_FILE="$BASE/precond_max_min"
PRECOND_OWN="${IONIQAPP_PRECOND_OWN:-/run/om_precond_own}"
SETTINGS_FILE="$BASE/settings.conf"
. "${0%/*}/ioniq-lang.sh"
. "${0%/*}/ioniq-vehicle.sh"

read_precond_max_min() {
    if [ -r "$MAX_MIN_FILE" ]; then
        _mm=$(tr -d '\r\n ' < "$MAX_MIN_FILE" 2>/dev/null || echo "")
        case "$_mm" in
            30|45|60) echo "$_mm"; return ;;
        esac
    fi
    echo 30
}

session_max_min() {
    case "${PRECOND_SOURCE:-manual}" in
        maps) echo 30 ;;
        *)    read_precond_max_min ;;
    esac
}

# Micommanager UART wire frames: AA 04 00 0B <id_hi> <id_lo> 08 <d0..d7> <xor(bytes[0..14])> (pure POSIX octal)
# E-GMP (IONIQ 5/6, EV6): 0x04ED + 0x00C7
META_ON='\252\004\000\013\004\355\010\377\000\000\000\000\011\220\000\042'
META_OFF='\252\004\000\013\004\355\010\377\000\000\000\000\377\377\037\244'
EVT_START='\252\004\000\013\000\307\010\377\000\000\100\003\000\000\000\326'
EVT_INVALID='\252\004\000\013\000\307\010\377\000\000\340\007\000\000\000\162'
EVT_CANCEL='\252\004\000\013\000\307\010\377\000\000\000\000\000\000\000\225'

# Hyundai Inster (car_type=85 / AX_E, verified from real 260128 stock AppNavi trace): 0x0558 + 0x0227
INSTER_META_ON='\252\004\000\013\005\130\010\377\000\000\000\000\000\140\140\017'
INSTER_META_OFF='\252\004\000\013\005\130\010\377\000\000\000\000\377\377\370\367'
INSTER_EVT_ON='\252\004\000\013\002\047\010\377\000\000\002\140\000\000\000\025'
INSTER_EVT_OFF='\252\004\000\013\002\047\010\377\000\000\000\000\000\000\000\167'

precond_proto() {
    if is_inster; then
        echo "inster"
    else
        echo "egmp"
    fi
}

log_pc() {
    printf '[%s] %s\n' "$(date '+%H:%M:%S' 2>/dev/null || echo 00:00:00)" "$*" >> "$LOG" 2>/dev/null || true
    chsmack -a '_' "$LOG" 2>/dev/null || true
}

touch_own() {
    : > "$PRECOND_OWN" 2>/dev/null || true
    chmod 644 "$PRECOND_OWN" 2>/dev/null || true
    chsmack -a '*' "$PRECOND_OWN" 2>/dev/null || true
}

# Require positive EV identification (VEHICLE_TYPE="ev" or explicit VEHICLE_SETTING="ev"),
# never transmitting 0x4ED/0x0C7 on unknown (auto:unknown) or non-EV vehicles.
is_positive_ev() {
    detect_vehicle
    case "$VEHICLE_SETTING:$VEHICLE_TYPE" in
        ev:*|auto:ev) return 0 ;;
        *) return 1 ;;
    esac
}

mark_can() {
    [ -x "$BIN/ioniq-canlog.sh" ] && /bin/sh "$BIN/ioniq-canlog.sh" mark "$*" >/dev/null 2>&1 || true
}

popup() {
    [ -x "$BIN/ioniq-popup.sh" ] && /bin/sh "$BIN/ioniq-popup.sh" "$1" "$2" "${3:-7000}" >/dev/null 2>&1 || true
}

carplay_notice() {
    [ -p /run/iap2bt/vs.notice ] || return 0
    ( exec 3<>/run/iap2bt/vs.notice && printf '%s\n' "$1" >&3 ) 2>/dev/null || true
}

send_frame() {
    if [ -n "$TTY_FILE" ]; then
        printf "$1" >> "$TTY_FILE" 2>/dev/null || { log_pc "ERROR: write to $TTY_FILE failed"; return 1; }
        return 0
    fi
    if [ "${IONIQAPP_MOCK:-0}" = "1" ] || [ ! -c "$TTY" ]; then
        return 0
    fi
    printf "$1" > "$TTY" 2>/dev/null || { log_pc "ERROR: write to $TTY failed"; return 1; }
}

is_running() {
    [ -f "$PIDF" ] || return 1
    _p=$(cat "$PIDF" 2>/dev/null || echo "")
    case "$_p" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$_p" 2>/dev/null || return 1
    [ ! -r "/proc/$_p/cmdline" ] || tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null | grep -q 'ioniq-precond'
}

active_max_s() {
    if [ -r "$MAXSF" ]; then
        _ms=$(tr -d '\r\n ' < "$MAXSF" 2>/dev/null || echo "")
        case "$_ms" in
            1800|2700|3600) echo "$_ms"; return ;;
        esac
    fi
    echo $(( $(read_precond_max_min) * 60 ))
}

elapsed_sec() {
    is_running || { echo 0; return; }
    _t0=$(cat "$TSF" 2>/dev/null || echo 0)
    case "$_t0" in ''|*[!0-9]*) echo 0; return ;; esac
    _now=$(date +%s 2>/dev/null || echo 0)
    _d=$((_now - _t0))
    _lim=$(active_max_s)
    [ "$_d" -lt 0 ] && _d=0
    [ "$_d" -gt "$_lim" ] && _d=$_lim
    echo "$_d"
}

send_cancel() {
    if [ "$(precond_proto)" = "inster" ]; then
        send_frame "$INSTER_META_OFF" || true
        sleep "${IONIQAPP_PRECOND_STOP_DELAY:-0.35}" 2>/dev/null || sleep 1
        send_frame "$INSTER_EVT_OFF" || true
        mark_can "precond STOP (Inster): TX 0x558 idle, 0x227 zero"
    else
        send_frame "$META_OFF" || true
        send_frame "$EVT_CANCEL" || true
        sleep "${IONIQAPP_PRECOND_STOP_DELAY:-0.13}" 2>/dev/null || sleep 1
        send_frame "$EVT_INVALID" || true
        mark_can "precond STOP: TX 0x4ED invalid, 0x0C7 (0,0) then (7,7)"
    fi
}

on_term() {
    trap '' TERM INT
    rm -f "$PRECOND_OWN" "$PIDF" "$TSF" "$MAXSF" 2>/dev/null || true
    send_cancel
    log_pc "STOP sent (signal)"
    exit 0
}

run_session() {
    if ! is_positive_ev; then
        refuse_non_ev >/dev/null
        rm -f "$PRECOND_OWN" "$PIDF" "$TSF" "$MAXSF" 2>/dev/null || true
        exit 0
    fi
    trap 'on_term' TERM INT
    _max_min=$(session_max_min)
    _max_s=$((_max_min * 60))
    printf '%s\n' "$_max_s" > "$MAXSF" 2>/dev/null || true
    chmod 644 "$MAXSF" 2>/dev/null || true
    chsmack -a '_' "$MAXSF" 2>/dev/null || true
    touch_own
    _proto=$(precond_proto)
    _rearmed=0
    if [ "$_proto" = "inster" ]; then
        send_frame "$INSTER_META_ON" || { rm -f "$PRECOND_OWN" "$PIDF" "$TSF" "$MAXSF" 2>/dev/null || true; exit 1; }
        sleep 0.01 2>/dev/null || true
        send_frame "$INSTER_EVT_ON" || true
        if [ -z "$TTY_FILE" ] && { [ "${IONIQAPP_MOCK:-0}" = "1" ] || [ ! -c "$TTY" ]; }; then
            log_pc "START (Inster simulated: no $TTY or mock mode) - refreshing 0x558 every 5s up to ${_max_min} min"
        else
            log_pc "START sent to ${TTY_FILE:-$TTY} (Inster car_type=85: 0x558 active + 0x227 active); refreshing 0x558 every 5s up to ${_max_min} min"
        fi
        mark_can "precond START (Inster): TX 0x558 active, 0x227 active"
        _ticks=${IONIQAPP_PRECOND_TICKS:-$((_max_s / 5))}
        _step=${IONIQAPP_PRECOND_SLEEP:-5}
        _rearm_tick=${IONIQAPP_PRECOND_REARM_TICK:-360}
        i=0
        while [ "$i" -lt "$_ticks" ]; do
            sleep "$_step"
            i=$((i + 1))
            touch_own
            if [ "$_max_s" -gt 1800 ] && [ "$_rearmed" = "0" ] && [ "$i" -eq "$_rearm_tick" ] && [ "$i" -lt "$_ticks" ]; then
                _rearmed=1
                log_pc "30 min cycle boundary - re-arming preconditioning up to ${_max_min} min"
                send_frame "$INSTER_META_ON" || true
                sleep 0.01 2>/dev/null || true
                send_frame "$INSTER_EVT_ON" || true
                mark_can "precond REARM (30m Inster): TX 0x558 active, 0x227 active"
            else
                send_frame "$INSTER_META_ON" || true
            fi
        done
    else
        send_frame "$META_ON" || { rm -f "$PRECOND_OWN" "$PIDF" "$TSF" "$MAXSF" 2>/dev/null || true; exit 1; }
        sleep 0.01 2>/dev/null || true
        send_frame "$EVT_START" || true
        sleep "${IONIQAPP_PRECOND_STOP_DELAY:-0.13}" 2>/dev/null || sleep 1
        send_frame "$EVT_INVALID" || true
        if [ -z "$TTY_FILE" ] && { [ "${IONIQAPP_MOCK:-0}" = "1" ] || [ ! -c "$TTY" ]; }; then
            log_pc "START (simulated: no $TTY or mock mode) - refreshing every 2s up to ${_max_min} min"
        else
            log_pc "START sent to ${TTY_FILE:-$TTY} (0x4ED 9km/18min, 0x0C7 (2,3)->(7,7)); refreshing 0x4ED every 2s up to ${_max_min} min"
        fi
        mark_can "precond START: TX 0x4ED 9km/18min, 0x0C7 (2,3) then (7,7)"
        _ticks=${IONIQAPP_PRECOND_TICKS:-$((_max_s / 2))}
        _step=${IONIQAPP_PRECOND_SLEEP:-2}
        _rearm_tick=${IONIQAPP_PRECOND_REARM_TICK:-900}
        i=0
        while [ "$i" -lt "$_ticks" ]; do
            sleep "$_step"
            i=$((i + 1))
            touch_own
            if [ "$_max_s" -gt 1800 ] && [ "$_rearmed" = "0" ] && [ "$i" -eq "$_rearm_tick" ] && [ "$i" -lt "$_ticks" ]; then
                _rearmed=1
                log_pc "30 min cycle boundary - re-arming preconditioning up to ${_max_min} min"
                send_frame "$META_ON" || true
                sleep 0.01 2>/dev/null || true
                send_frame "$EVT_START" || true
                sleep "${IONIQAPP_PRECOND_STOP_DELAY:-0.13}" 2>/dev/null || sleep 1
                send_frame "$EVT_INVALID" || true
                mark_can "precond REARM (30m): TX 0x4ED 9km/18min, 0x0C7 (2,3) then (7,7)"
            else
                send_frame "$META_ON" || true
            fi
        done
    fi
    log_pc "${_max_min} min limit reached - auto-cancelling"
    rm -f "$PRECOND_OWN" "$PIDF" "$TSF" "$MAXSF" 2>/dev/null || true
    send_cancel
}

do_start() {
    _src=${1:-manual}
    if is_running; then
        echo "already_on"
        return 0
    fi
    : > "$LOG"
    chsmack -a '_' "$LOG" 2>/dev/null || true
    date +%s > "$TSF" 2>/dev/null || true
    chsmack -a '_' "$TSF" 2>/dev/null || true
    _init_mm=$(PRECOND_SOURCE="$_src" session_max_min)
    printf '%s\n' "$((_init_mm * 60))" > "$MAXSF" 2>/dev/null || true
    chmod 644 "$MAXSF" 2>/dev/null || true
    chsmack -a '_' "$MAXSF" 2>/dev/null || true
    if command -v setsid >/dev/null 2>&1; then
        PRECOND_SOURCE="$_src" setsid /bin/sh "$0" session </dev/null >/dev/null 2>&1 &
    else
        PRECOND_SOURCE="$_src" nohup /bin/sh "$0" session </dev/null >/dev/null 2>&1 &
    fi
    echo $! > "$PIDF"
    chsmack -a '_' "$PIDF" 2>/dev/null || true
    echo "started"
}

do_stop() {
    _was_running=0
    if is_running; then
        _was_running=1
        _p=$(cat "$PIDF" 2>/dev/null || echo "")
        if [ -n "$_p" ]; then
            kill -TERM "-$_p" 2>/dev/null || kill -TERM "$_p" 2>/dev/null || true
            _w=0
            while [ "$_w" -lt 10 ]; do
                kill -0 "$_p" 2>/dev/null || break
                sleep 0.1 2>/dev/null || sleep 1
                _w=$((_w + 1))
            done
        fi
    fi
    if [ -f "$PRECOND_OWN" ]; then
        rm -f "$PRECOND_OWN" "$PIDF" "$TSF" "$MAXSF" 2>/dev/null || true
        if is_positive_ev; then
            send_cancel
            log_pc "STOP sent (0x4ED invalid, 0x0C7 (0,0)->(7,7))"
        fi
    else
        rm -f "$PRECOND_OWN" "$PIDF" "$TSF" "$MAXSF" 2>/dev/null || true
        if [ "$_was_running" = "0" ]; then
            log_pc "STOP: not running (no CAN TX)"
        fi
    fi
    echo "stopped"
}

# These CAN frames are for positively identified electric cars only
refuse_non_ev() {
    log_pc "refused: vehicle not positively identified as EV (setting=${VEHICLE_SETTING:-?} type=${VEHICLE_TYPE:-?})"
    echo "unavailable"
}

case "${1:-state}" in
    start)
        if is_positive_ev; then do_start "${2:-manual}"; else refuse_non_ev; exit 0; fi
        ;;
    stop)
        do_stop
        ;;
    toggle)
        src=${2:-bar}
        if is_running; then
            do_stop >/dev/null
            log_pc "toggled OFF from $src"
            [ "$src" = "star" ] && sleep 1.5 2>/dev/null || true
            popup "$(msg precond_stopped_title)" "$(msg precond_stopped_body)" 5000
            carplay_notice "bolt.car|$(msg precond_stopped_title)|$(msg precond_stopped)"
            echo "stopped"
        elif ! is_positive_ev; then
            refuse_non_ev
            exit 0
        else
            do_start "$src" >/dev/null
            log_pc "toggled ON from $src"
            [ "$src" = "star" ] && sleep 1.5 2>/dev/null || true
            popup "$(msg precond_requested_title)" "$(msg precond_requested_body)" 8000
            carplay_notice "bolt.car|$(msg precond_requested_title)|$(msg precond_requested_eta)"
            echo "started"
        fi
        ;;
    session)
        run_session
        ;;
    state)
        is_running && echo "on" || echo "off"
        ;;
    elapsed)
        elapsed_sec
        ;;
    *)
        echo "Usage: $0 {start [maps|ui|bar|star]|stop|toggle [bar|star|ui|maps]|state|elapsed}" >&2
        exit 2
        ;;
esac
