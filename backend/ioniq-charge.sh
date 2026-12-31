#!/bin/sh
# ioniq-charge.sh - Experimental local Start / Stop EV charging via Micom CAN TX.
# Disassembly-verified on Gen5W_L 260820 (TmsRemoteApp + AppHomeScreen):
#   3GEN / E-GMP (IONIQ 5, IONIQ 6, EV6, etc.):
#     - M-CAN 0x04F1 (live-car verified on IONIQ 6 260820):
#         Start: ff c7 ff ff e3 ff ff ff   |   Stop: ff d7 ff ff e3 ff ff ff
#     - C-CAN 0x039B (TmsRemoteApp 0x14b650):
#         Start: 00 00 00 40 f1 00 00 00 -> release 00 00 00 00 00 00 00 00
#         Stop:  00 00 00 00 00 40 00 00 -> release 00 00 00 00 00 00 00 00
#     - M-CAN 0x0014 (AppHomeScreen PHEVHandle::send_HU_ChargingStopSet, stop only):
#         Stop:  fd ff ff ff ff ff ff ff -> release fc ff ff ff ff ff ff ff
#   2GEN / 2D (Kona EV, Niro EV, IONIQ Electric, Inster):
#     - M-CAN 0x0174 IG3 wakeup (TmsRemoteApp 0x163c41):
#         On:    00 04 00 00 00 00 00 00   |   Off:  ff 00 ff ff ff ff ff ff
#     - C-CAN 0x0587 (TmsRemoteApp 0x14b060):
#         Start: 00 00 80 f1 00 00 00 00 -> release 00 00 00 00 00 00 00 00
#         Stop:  00 00 00 00 10 00 00 00 -> release 00 00 00 00 00 00 00 00
# Usage: ioniq-charge.sh {start|stop}
set -u

PATH=/usr/sbin:/sbin:/usr/bin:/bin:$PATH
export PATH

BASE=${IONIQAPP_BASE:-/rw_data/ioniqapp}
BIN="$BASE/bin"
LOGDIR="$BASE/logs"
mkdir -p "$LOGDIR" 2>/dev/null || LOGDIR=/tmp

TTY=${IONIQAPP_TTY:-/dev/ttyS1}
TTY_FILE=${IONIQAPP_TTY_FILE:-}
LOG="$LOGDIR/charge.log"
SETTINGS_FILE="$BASE/settings.conf"
. "${0%/*}/ioniq-lang.sh"
. "${0%/*}/ioniq-vehicle.sh"

# Micom UART wire frames: AA 04 00 0B <id_hi> <id_lo> 08 <d0..d7> <xor(bytes[0..14])>
F3_4F1_START='\252\004\000\013\004\361\010\377\307\377\377\343\377\377\377\174'
F3_4F1_STOP='\252\004\000\013\004\361\010\377\327\377\377\343\377\377\377\154'
F3_39B_START='\252\004\000\013\003\233\010\000\000\000\100\361\000\000\000\204'
F3_39B_STOP='\252\004\000\013\003\233\010\000\000\000\000\000\100\000\000\165'
F3_39B_REL='\252\004\000\013\003\233\010\000\000\000\000\000\000\000\000\065'
F3_014_STOP='\252\004\000\013\000\024\010\375\377\377\377\377\377\377\377\273'
F3_014_REL='\252\004\000\013\000\024\010\374\377\377\377\377\377\377\377\272'

F2_174_ON='\252\004\000\013\001\164\010\000\004\000\000\000\000\000\000\334'
F2_174_OFF='\252\004\000\013\001\164\010\377\000\377\377\377\377\377\377\047'
F2_587_START='\252\004\000\013\005\207\010\000\000\200\361\000\000\000\000\136'
F2_587_STOP='\252\004\000\013\005\207\010\000\000\000\000\020\000\000\000\077'
F2_587_REL='\252\004\000\013\005\207\010\000\000\000\000\000\000\000\000\057'

log_chg() {
    printf '[%s] %s\n' "$(date '+%H:%M:%S' 2>/dev/null || echo 00:00:00)" "$*" >> "$LOG" 2>/dev/null || true
    chsmack -a '_' "$LOG" 2>/dev/null || true
}

mark_can() {
    [ -x "$BIN/ioniq-canlog.sh" ] && /bin/sh "$BIN/ioniq-canlog.sh" mark "$*" >/dev/null 2>&1 || true
}

is_positive_ev() {
    detect_vehicle
    case "$VEHICLE_SETTING:$VEHICLE_TYPE" in
        ev:*|auto:ev) return 0 ;;
        *) return 1 ;;
    esac
}

charge_proto() {
    case "${IONIQAPP_CHARGE_PROTO:-}" in
        2d|3d) echo "$IONIQAPP_CHARGE_PROTO"; return ;;
    esac
    if is_inster; then
        echo "2d"
        return
    fi
    _ver=$(cat "${IONIQAPP_SW_VER_FILE:-/etc/version.txt}" /app/etc/version.txt 2>/dev/null | head -n 1 || echo "")
    case "$_ver" in
        OS_E*|DE_E*|AE_E*|AX_E*|SK3_E*)
            echo "2d"
            return
            ;;
    esac
    echo "3d"
}

send_frame() {
    if [ -n "$TTY_FILE" ]; then
        printf "$1" >> "$TTY_FILE" 2>/dev/null || { log_chg "ERROR: write to $TTY_FILE failed"; return 1; }
        return 0
    fi
    if [ "${IONIQAPP_MOCK:-0}" = "1" ] || [ ! -c "$TTY" ]; then
        return 0
    fi
    printf "$1" > "$TTY" 2>/dev/null || { log_chg "ERROR: write to $TTY failed"; return 1; }
}

pause_step() {
    sleep "${IONIQAPP_CHARGE_DELAY:-$1}" 2>/dev/null || sleep 1
}

do_start() {
    if ! is_positive_ev; then
        printf '{"ok":false,"error":"ev_only","message":"%s"}\n' "$(msg charge_ev_only)"
        return 1
    fi
    _proto=$(charge_proto)
    if [ "$_proto" = "2d" ]; then
        send_frame "$F2_174_ON" || { printf '{"ok":false,"error":"tx_failed","message":"%s"}\n' "$(msg charge_tx_failed)"; return 1; }
        pause_step 0.12
        send_frame "$F2_587_START" || { send_frame "$F2_174_OFF" || true; printf '{"ok":false,"error":"tx_failed","message":"%s"}\n' "$(msg charge_tx_failed)"; return 1; }
        pause_step 0.25
        send_frame "$F2_587_REL" || true
        send_frame "$F2_174_OFF" || true
        mark_can "charge START (2D): TX 0x0174 ON, 0x0587 start/rel, 0x0174 OFF"
    else
        send_frame "$F3_4F1_START" || { printf '{"ok":false,"error":"tx_failed","message":"%s"}\n' "$(msg charge_tx_failed)"; return 1; }
        pause_step 0.12
        send_frame "$F3_39B_START" || { printf '{"ok":false,"error":"tx_failed","message":"%s"}\n' "$(msg charge_tx_failed)"; return 1; }
        pause_step 0.25
        send_frame "$F3_39B_REL" || true
        mark_can "charge START (3D): TX 0x04F1 start, 0x039B start/rel"
    fi
    log_chg "START sent (proto=$_proto)"
    printf '{"ok":true,"action":"start","proto":"%s","message":"%s"}\n' "$_proto" "$(msg charge_start_sent)"
    return 0
}

do_stop() {
    if ! is_positive_ev; then
        printf '{"ok":false,"error":"ev_only","message":"%s"}\n' "$(msg charge_ev_only)"
        return 1
    fi
    _proto=$(charge_proto)
    if [ "$_proto" = "2d" ]; then
        send_frame "$F2_174_ON" || { printf '{"ok":false,"error":"tx_failed","message":"%s"}\n' "$(msg charge_tx_failed)"; return 1; }
        pause_step 0.12
        send_frame "$F2_587_STOP" || { send_frame "$F2_174_OFF" || true; printf '{"ok":false,"error":"tx_failed","message":"%s"}\n' "$(msg charge_tx_failed)"; return 1; }
        pause_step 0.25
        send_frame "$F2_587_REL" || true
        send_frame "$F2_174_OFF" || true
        mark_can "charge STOP (2D): TX 0x0174 ON, 0x0587 stop/rel, 0x0174 OFF"
    else
        send_frame "$F3_4F1_STOP" || { printf '{"ok":false,"error":"tx_failed","message":"%s"}\n' "$(msg charge_tx_failed)"; return 1; }
        pause_step 0.12
        send_frame "$F3_39B_STOP" || { printf '{"ok":false,"error":"tx_failed","message":"%s"}\n' "$(msg charge_tx_failed)"; return 1; }
        pause_step 0.12
        send_frame "$F3_014_STOP" || true
        pause_step 0.25
        send_frame "$F3_39B_REL" || true
        send_frame "$F3_014_REL" || true
        mark_can "charge STOP (3D): TX 0x04F1 stop, 0x039B stop/rel, 0x0014 stop/rel"
    fi
    log_chg "STOP sent (proto=$_proto)"
    printf '{"ok":true,"action":"stop","proto":"%s","message":"%s"}\n' "$_proto" "$(msg charge_stop_sent)"
    return 0
}

case "${1:-}" in
    start) do_start ;;
    stop)  do_stop ;;
    *)
        echo "Usage: $0 {start|stop}" >&2
        exit 2
        ;;
esac
