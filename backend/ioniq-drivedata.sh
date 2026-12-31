#!/bin/sh
# ioniq-drivedata.sh - Starts and stops "ioniq-carinfo drive", the CAN reader behind "Drive data (beta)", on every
# kind of car. It runs only while DRIVE_DATA=on is in settings.conf; its values are in $RUNDIR/drive-data.
# The side panel of petrol cars has its own process (ioniq-carinfo.sh); the two do not touch each other.
#
# Usage: ioniq-drivedata.sh {start|stop|restart|state}
#   start   starts the reader when it is switched on, stops it when it is not
set -u

PATH=/usr/sbin:/sbin:/usr/bin:/bin:$PATH
export PATH

BASE=${IONIQAPP_BASE:-/rw_data/ioniqapp}
RUNDIR=${IONIQAPP_RUNDIR:-/run/ioniqapp}
mkdir -p "$RUNDIR" 2>/dev/null || true
PIDF="$RUNDIR/drivedata.pid"
SETTINGS_FILE="$BASE/settings.conf"
BIN="$BASE/bin/ioniq-carinfo"
. "${0%/*}/ioniq-vehicle.sh"

is_reader() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$1" 2>/dev/null || return 1
    [ -r "/proc/$1/cmdline" ] || return 0
    tr '\0' ' ' 2>/dev/null < "/proc/$1/cmdline" | grep -q 'ioniq-carinfo drive '
}

# Every running reader, also one whose pid file is gone
readers() {
    _seen=" "
    for _p in $(cat "$PIDF" 2>/dev/null) $([ -d /proc/self ] && pidof ioniq-carinfo 2>/dev/null); do
        case "$_seen" in *" $_p "*) continue ;; esac
        is_reader "$_p" && { echo "$_p"; _seen="$_seen$_p "; }
    done
}

do_stop() {
    _pids=$(readers)
    _i=0
    while [ -n "$_pids" ] && [ "$_i" -lt 30 ]; do
        # shellcheck disable=SC2086
        [ "$_i" != 0 ] || kill -TERM $_pids 2>/dev/null || true
        sleep 0.1 2>/dev/null || sleep 1
        _pids=$(readers)
        _i=$((_i + 1))
    done
    # shellcheck disable=SC2086
    [ -z "$_pids" ] || kill -9 $_pids 2>/dev/null || true
    rm -f "$PIDF" "$RUNDIR/drive-data" "$RUNDIR/drive-data.n" 2>/dev/null
    return 0
}

do_start() {
    if [ "$(sed -n 's/^DRIVE_DATA=//p' "$SETTINGS_FILE" 2>/dev/null | tr -d '\r ' | sed -n '1p')" != on ]; then
        do_stop
        return 0
    fi
    [ -x "$BIN" ] && [ -z "$(readers)" ] || return 0
    # Only where the car itself says petrol or diesel: on an electric car 0x200 is another frame, and nobody has
    # looked at a hybrid yet
    detect_vehicle
    _what=nofuel
    [ "$VEHICLE_EV:$VEHICLE_TYPE" = false:combustion ] && _what=fuel
    export IONIQAPP_BASE="$BASE" IONIQAPP_RUNDIR="$RUNDIR"
    if command -v setsid >/dev/null 2>&1; then
        setsid "$BIN" drive "$_what" </dev/null >/dev/null 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
    else
        nohup "$BIN" drive "$_what" </dev/null >/dev/null 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
    fi
    _p=$!
    echo "$_p" > "$PIDF" 2>/dev/null || true
    # Until setsid has become the reader, a second start or "state" would not recognise it
    _i=0
    while ! is_reader "$_p" && kill -0 "$_p" 2>/dev/null && [ "$_i" -lt 10 ]; do
        sleep 0.1 2>/dev/null || sleep 1
        _i=$((_i + 1))
    done
    return 0
}

case "${1:-state}" in
    start)   do_start ;;
    stop)    do_stop ;;
    restart) do_stop; do_start ;;
    state)   [ -n "$(readers)" ] && echo "running" || echo "stopped" ;;
    *)       echo "Usage: $0 {start|stop|restart|state}" >&2; exit 2 ;;
esac
