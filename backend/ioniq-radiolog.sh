#!/bin/sh
# ioniq-radiolog.sh - records how the car's own radio works, for the radio in CarPlay (addioCable#147).
# Cars differ in their radio messages, so a recording from another car helps to support it.
#
# Listens on both D-Bus buses: the tuner of micommanager, what the radio app (AppEURadio) and the audio and app
# managers call, and the list of what these offer. Nothing is sent to the radio. Result: logs/can/radio-<ts>.txt, so
# the export to USB filters and copies it like a CAN capture. The CAN logger runs with it (the raw MCU messages with
# exact times); it is stopped again if it was off before. Ends by itself after 10 minutes or 8 MB.
# The file holds the stations received, that is, roughly where the car was.
# "describe" prints only what these programs offer and where the station logos are (the report takes it along).
# Usage: ioniq-radiolog.sh {on|off|state|describe}
set -u

PATH=/usr/sbin:/sbin:/usr/bin:/bin:$PATH
export PATH
BASE=${IONIQAPP_BASE:-/rw_data/ioniqapp}
CANDIR="$BASE/logs/can"
RUNDIR=${IONIQAPP_RUNDIR:-/run/ioniqapp}
PROC=${IONIQAPP_PROC:-/proc}
SECS=${IONIQAPP_RADIOLOG_SECS:-600}
CAP_BYTES=8388608
PIDF="$RUNDIR/radiolog.pid"
CUR="$RUNDIR/radiolog.cur"
STOP="$RUNDIR/radiolog.stop"
MONS="$RUNDIR/radiolog.mon"
DESC="$RUNDIR/radiolog.desc"
OWNCAN="$RUNDIR/radiolog.can"
CANLOG="${0%/*}/ioniq-canlog.sh"
mkdir -p "$CANDIR" "$RUNDIR" 2>/dev/null || true

is_running() {
    [ -f "$PIDF" ] || return 1
    _p=$(cat "$PIDF" 2>/dev/null || echo "")
    [ -n "$_p" ] && kill -0 "$_p" 2>/dev/null && grep -q 'ioniq-radiolog' "$PROC/$_p/cmdline" 2>/dev/null
}

session_bus() {
    [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ] && return 0
    [ -f /tmp/session_appmgr.env ] && . /tmp/session_appmgr.env 2>/dev/null
    [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ] || return 1
    export DBUS_SESSION_BUS_ADDRESS
}

bus() { dbus-send "$1" --print-reply --reply-timeout=2000 --dest="$2" "$3" "$4" ${5:+"$5"} 2>/dev/null; }

# The bus names of the radio app, whatever they are called
radio_names() {
    for _n in $(bus "$1" org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus.ListNames | sed -n 's/.*string "\(.*\)".*/\1/p'); do
        _np=$(bus "$1" org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus.GetConnectionUnixProcessID "string:$_n" | sed -n 's/.*uint32 //p')
        [ -n "$_np" ] || continue
        case "$(cat "$PROC/$_np/comm" 2>/dev/null)" in *Radio*|*DAB*|*Tuner*) echo "$_n" ;; esac
    done
}

# <bus> <name> <path>: the methods and signals there, up to four levels deep
tree() {
    _x=$(bus "$1" "$2" "$3" org.freedesktop.DBus.Introspectable.Introspect) || return 0
    echo "--- $2 $3"
    echo "$_x" | grep -E '<(interface|method|signal|arg|property) '
    case "$3" in */*/*/*/*) return 0 ;; esac
    for _c in $(echo "$_x" | sed -n 's/.*<node name="\([^"/][^"]*\)".*/\1/p'); do
        ( tree "$1" "$2" "${3%/}/$_c" )
    done
}

# What the radio, the audio and the app manager offer
interfaces() {
    for _b in "$@"; do
        for _r in $(radio_names "$_b"); do
            echo "=== radio app on ${_b#--}: $_r"
            case "$_r" in :*) ;; *) tree "$_b" "$_r" / ;; esac    # a number is a second name of the same program
        done
        tree "$_b" org.genivi.audiomanager /
        tree "$_b" com.lge.hyundai.avn.appmanager /
        tree "$_b" com.lge.car.micom /Radio
    done
}

# Where the radio app has its station logos: open files, folders by name, paths in the program
logos() {
    echo "=== files of the radio app"
    for _p in "$PROC"/[0-9]*; do
        [ "$(cat "$_p/comm" 2>/dev/null)" = AppEURadio ] || continue
        ls -l "$_p/fd" 2>/dev/null | sed -n 's/.* -> \(\/.*\)/\1/p' | grep -v '^/dev\|^/proc' | sort -u
    done
    echo "=== folders with logos"
    find /app/share /app/data /rw_data /data /usr/share /navi /media/datastore -type d \( -iname '*logo*' -o -iname '*station*' -o -iname '*radio*' \) 2>/dev/null | head -n 60 |
        while read -r _d; do
            echo "--- $_d: $(ls "$_d" 2>/dev/null | wc -l)"
            ls "$_d" 2>/dev/null | head -n 15
        done
    echo "=== saved logos and the logo database"
    ls -l "${IONIQAPP_LOGOS:-/rw_data/app_data/common/coverart/radio}" 2>/dev/null
    for _d in "${IONIQAPP_LOGODB:-/app/share/AppEURadio/StationLogo}"/*; do
        [ -f "$_d" ] || continue
        ls -l "$_d"
        # its format and tables, not the pictures
        head -c 64 "$_d" | tr -c ' -~' '.'; echo
        head -c 262144 "$_d" | tr -c ' -~' '\n' | grep -i 'create  *\(table\|index\|view\)' | cut -c1-600 | head -n 40
    done
    echo "=== paths in the radio app"
    # tr and not strings or grep -a: the car may have neither
    tr -c 'A-Za-z0-9_./%:-' '\n' < /app/bin/AppEURadio 2>/dev/null | grep -i 'logo' | sort -u | head -n 120
}

# One bus: its name in front of each message. A message is written at once, so that the other bus cannot cut it.
# The tuner repeats its station list every 3 s (100 messages): after the first ones, one round of ten is enough.
messages() {
    RL_BUS=$1 awk '
    function out() { if (msg != "" && !drop) { printf "%s", msg; fflush() } msg = "" }
    /^[a-z]/ {
        out(); drop = 0
        if ($1 == "signal" && match($0, /member=[A-Za-z]*List[A-Za-z]*/)) {
            m = substr($0, RSTART, RLENGTH); n[m]++
            drop = (n[m] > 400 && int(n[m] / 100) % 10 != 0)
        }
        $0 = ENVIRON["RL_BUS"] " " $0
    }
    { msg = msg $0 "\n" }
    END { out() }'
}

capture() {
    set -- "path='/Radio'" "interface='com.lge.car.micom.radio'" "interface='com.lge.car.micom.tmc'" "interface='com.lge.car.micom.audio'" \
        "interface='org.genivi.audiomanager.commandinterface'" "interface='org.genivi.audiomanager.routinginterface'" \
        "interface='com.lge.avn.appmanager.audiotransition'" "interface='com.lge.avn.appmanager.appbase'" \
        "interface='com.lge.avn.appmanager.screentransition'" "interface='com.lge.avn.appmanager.info'"
    _buses="--system"
    session_bus && _buses="--system --session"
    for _b in $_buses; do
        for _r in $(radio_names "$_b"); do
            set -- "$@" "sender='$_r'" "destination='$_r'"
        done
    done
    : > "$MONS"
    for _b in $_buses; do
        sh -c 'echo $$ >> "$1"; shift; exec dbus-monitor "$@"' - "$MONS" "$_b" "$@" 2>&1 | messages "${_b#--}" &
    done
    # what they offer: read while the recording runs already, so that no tap is missed
    interfaces $_buses > "$DESC"
    _i=0
    while [ "$_i" -lt "$SECS" ] && [ ! -e "$STOP" ]; do
        sleep 1
        _i=$((_i + 1))
    done
    # the monitors end first, then everything behind them writes what it still has
    for _m in $(cat "$MONS" 2>/dev/null); do kill "$_m" 2>/dev/null; done
    wait
    cat "$DESC"
}

finish() {
    if [ -e "$OWNCAN" ]; then
        rm -f "$OWNCAN"
        [ -f "$CANLOG" ] && /bin/sh "$CANLOG" off >/dev/null 2>&1
    fi
    rm -f "$PIDF" "$STOP" "$MONS" "$DESC"
    sync 2>/dev/null || true
}

run_keeper() {
    CAP=$(cat "$CUR" 2>/dev/null || echo "")
    [ -n "$CAP" ] || exit 1
    trap 'finish; exit 0' TERM INT
    capture | head -c "$CAP_BYTES" >> "$CAP"
    echo "# stopped $(date '+%Y-%m-%d %H:%M:%S')" >> "$CAP"
    finish
}

case "${1:-state}" in
    on)
        is_running && { echo "already_on"; exit 0; }
        if [ "${IONIQAPP_MOCK:-0}" != "1" ] && ! command -v dbus-monitor >/dev/null 2>&1; then
            echo "err:no_dbus_monitor"
            exit 1
        fi
        rm -f "$STOP" "$MONS" "$OWNCAN"
        CAP="$CANDIR/radio-$(date '+%Y%m%d-%H%M%S' 2>/dev/null || echo 0).txt"
        {
            echo "# started $(date '+%Y-%m-%d %H:%M:%S')"
            echo "# radio recording (D-Bus); the CAN capture of the same time has the raw MCU messages"
            sed -n '1s/^/# firmware /p' /etc/version.txt 2>/dev/null
            for _k in car_type lcd_type; do
                echo "# $_k $(cat "/sys/module/micom/parameters/$_k" 2>/dev/null)"
            done
        } > "$CAP" 2>/dev/null || { echo "err:cannot_write"; exit 1; }
        printf '%s\n' "$CAP" > "$CUR"
        chsmack -a '_' "$CAP" "$CUR" 2>/dev/null || true
        if [ -f "$CANLOG" ] && [ "$(/bin/sh "$CANLOG" state 2>/dev/null)" = "off" ]; then
            case "$(/bin/sh "$CANLOG" on 2>/dev/null)" in started:*) : > "$OWNCAN" ;; esac
        fi
        if command -v setsid >/dev/null 2>&1; then
            setsid /bin/sh "$0" keeper </dev/null >/dev/null 2>&1 &
        else
            nohup /bin/sh "$0" keeper </dev/null >/dev/null 2>&1 &
        fi
        echo $! > "$PIDF"
        echo "started:${CAP##*/}"
        ;;
    off)
        is_running || { rm -f "$PIDF"; echo "already_off"; exit 0; }
        : > "$STOP"
        _w=0
        while is_running && [ "$_w" -lt 10 ]; do
            sleep 1
            _w=$((_w + 1))
        done
        if is_running; then
            _kill_pid=$_p
            _pgid=""
            if [ -r "$PROC/$_kill_pid/stat" ]; then
                _pgid=$(sed 's/^.*) //' "$PROC/$_kill_pid/stat" 2>/dev/null | awk '{print $3}')
            else
                _pgid=$(ps -o pgid= -p "$_kill_pid" 2>/dev/null | tr -d ' \r\n' || echo "")
            fi
            if [ -n "$_pgid" ] && [ "$_pgid" = "$_kill_pid" ]; then
                kill -TERM "-$_kill_pid" 2>/dev/null || kill -TERM "$_kill_pid" 2>/dev/null || true
            else
                kill -TERM "$_kill_pid" 2>/dev/null || true
            fi
            finish
        fi
        echo "stopped"
        ;;
    keeper) run_keeper ;;
    describe)
        _buses="--system"
        session_bus && _buses="--system --session"
        interfaces $_buses
        logos
        ;;
    state)  is_running && echo "on" || echo "off" ;;
    *)
        echo "Usage: $0 {on|off|state|describe}" >&2
        exit 2
        ;;
esac
