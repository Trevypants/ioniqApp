#!/bin/sh
# tests/autoproj.sh - Regression tests for ioniq-autoproj.sh (#76).
# Enforces exact OEM ApplicationManager QtDBus method signatures (verified against
# /app/bin/ApplicationManager com.lge.avn.appmanager.info XML introspection):
#   - ask_drawing_application(in int32 plane) -> out int32 appid
#   - ask_appmanager_application(in int32 plane) -> out int32 appid
#   - ask_ign_status() -> out int32 status
#   - ask_carplay_play_enable_status() -> out int32 status
#   - ask_android_auto_play_enable_status() -> out int32 status
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SCRIPT="$ROOT/backend/ioniq-autoproj.sh"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

MOCKBIN="$TMP/bin"
mkdir -p "$MOCKBIN"

cat > "$MOCKBIN/dbus-send" <<'EOF'
#!/bin/sh
set -u
STATE_DIR="${MOCK_DBUS_DIR:?}"
CALLS="$STATE_DIR/calls.log"
printf '%s\n' "$*" >> "$CALLS"

member=""
args=""
for tok in "$@"; do
    case "$tok" in
        com.lge.avn.appmanager.info.*|com.lge.avn.appmanager.screentransition.*)
            member="$tok"
            ;;
        int32:*|string:*|boolean:*)
            if [ -z "$args" ]; then args="$tok"; else args="$args $tok"; fi
            ;;
    esac
done

read_val() {
    if [ -f "$STATE_DIR/$1" ]; then
        cat "$STATE_DIR/$1"
    else
        echo "$2"
    fi
}

case "$member" in
    com.lge.avn.appmanager.info.ask_drawing_application)
        # Real QtDBus rejects 0-arg calls with UnknownMethod!
        if [ "$args" != "int32:1" ]; then
            echo "Error org.freedesktop.DBus.Error.UnknownMethod: No such method 'ask_drawing_application' in interface 'com.lge.avn.appmanager.info'" >&2
            exit 1
        fi
        if [ -f "$STATE_DIR/draw_seq" ]; then
            first=$(head -n 1 "$STATE_DIR/draw_seq" 2>/dev/null || true)
            tail -n +2 "$STATE_DIR/draw_seq" > "$STATE_DIR/draw_seq.tmp.$$" 2>/dev/null || true
            if [ -s "$STATE_DIR/draw_seq.tmp.$$" ]; then
                mv -f "$STATE_DIR/draw_seq.tmp.$$" "$STATE_DIR/draw_seq" 2>/dev/null || true
            else
                rm -f "$STATE_DIR/draw_seq" "$STATE_DIR/draw_seq.tmp.$$"
                [ -n "$first" ] && printf '%s\n' "$first" > "$STATE_DIR/draw"
            fi
            val="${first:-$(read_val draw 11)}"
        else
            val=$(read_val draw 11)
        fi
        if [ "$val" = "ERR" ]; then
            exit 1
        fi
        printf 'method return time=1.0 sender=:1.1 -> destination=:1.99 serial=2 reply_serial=1\n   int32 %s\n' "$val"
        exit 0
        ;;
    com.lge.avn.appmanager.info.ask_appmanager_application)
        if [ "$args" != "int32:1" ]; then
            echo "Error org.freedesktop.DBus.Error.UnknownMethod: No such method 'ask_appmanager_application'" >&2
            exit 1
        fi
        val=$(read_val appmgr_app 11)
        [ "$val" != "ERR" ] || exit 1
        printf 'method return time=1.0 sender=:1.1 -> destination=:1.99 serial=2 reply_serial=1\n   int32 %s\n' "$val"
        exit 0
        ;;
    com.lge.avn.appmanager.info.ask_ign_status)
        [ -z "$args" ] || exit 1
        val=$(read_val ign 1)
        printf 'method return time=1.0 sender=:1.1 -> destination=:1.99 serial=2 reply_serial=1\n   int32 %s\n' "$val"
        exit 0
        ;;
    com.lge.avn.appmanager.info.ask_carplay_play_enable_status)
        [ -z "$args" ] || exit 1
        if [ -f "$STATE_DIR/iap2_state_seq" ] && [ -n "${MOCK_IAP2_STATE:-}" ]; then
            st_first=$(head -n 1 "$STATE_DIR/iap2_state_seq")
            tail -n +2 "$STATE_DIR/iap2_state_seq" > "$STATE_DIR/iap2_state_seq.tmp" || true
            if [ -s "$STATE_DIR/iap2_state_seq.tmp" ]; then
                mv "$STATE_DIR/iap2_state_seq.tmp" "$STATE_DIR/iap2_state_seq"
            else
                rm -f "$STATE_DIR/iap2_state_seq" "$STATE_DIR/iap2_state_seq.tmp"
            fi
            if [ -f "$STATE_DIR/iap2_append_mode" ]; then
                printf '%s\n' "$st_first" >> "$MOCK_IAP2_STATE"
            else
                printf '%s\n' "$st_first" > "$MOCK_IAP2_STATE"
            fi
        fi
        if [ -f "$STATE_DIR/cp_en_seq" ]; then
            ce_first=$(head -n 1 "$STATE_DIR/cp_en_seq")
            tail -n +2 "$STATE_DIR/cp_en_seq" > "$STATE_DIR/cp_en_seq.tmp" || true
            if [ -s "$STATE_DIR/cp_en_seq.tmp" ]; then
                mv "$STATE_DIR/cp_en_seq.tmp" "$STATE_DIR/cp_en_seq"
            else
                rm -f "$STATE_DIR/cp_en_seq" "$STATE_DIR/cp_en_seq.tmp"
                printf '%s\n' "$ce_first" > "$STATE_DIR/cp_en"
            fi
            val="$ce_first"
        else
            val=$(read_val cp_en 0)
        fi
        printf 'method return time=1.0 sender=:1.1 -> destination=:1.99 serial=2 reply_serial=1\n   int32 %s\n' "$val"
        exit 0
        ;;
    com.lge.avn.appmanager.info.ask_android_auto_play_enable_status)
        [ -z "$args" ] || exit 1
        val=$(read_val aa_en 0)
        printf 'method return time=1.0 sender=:1.1 -> destination=:1.99 serial=2 reply_serial=1\n   int32 %s\n' "$val"
        exit 0
        ;;
    com.lge.avn.appmanager.screentransition.request)
        printf '%s\n' "$args" >> "$STATE_DIR/transitions.log"
        if [ ! -f "$STATE_DIR/no_auto_draw_update" ]; then
            case "$args" in
                *"int32:110 "*)
                    [ "$(read_val draw 11)" != "ERR" ] && printf '110\n' > "$STATE_DIR/draw"
                    printf '110\n' > "$STATE_DIR/appmgr_app"
                    ;;
                *"int32:111 "*)
                    [ "$(read_val draw 11)" != "ERR" ] && printf '111\n' > "$STATE_DIR/draw"
                    printf '111\n' > "$STATE_DIR/appmgr_app"
                    ;;
            esac
        fi
        printf 'method return time=1.0 sender=:1.1 -> destination=:1.99 serial=2 reply_serial=1\n   int32 1\n'
        exit 0
        ;;
esac
exit 1
EOF
chmod +x "$MOCKBIN/dbus-send"

run_case() {
    CASE_DIR="$TMP/$1"
    mkdir -p "$CASE_DIR/base" "$CASE_DIR/run" "$CASE_DIR/dbus"
    printf '1\n' > "$CASE_DIR/base/auto_projection"
}

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

# ---- Case 1: APP_STANDBY (10) -> APP_HOME (11), waits past mid-SETUP, opens CarPlay (110, reason 41) ----
run_case case1
printf '10\n10\n11\n11\n11\n' > "$CASE_DIR/dbus/draw_seq"
printf '1\n' > "$CASE_DIR/dbus/cp_en"
printf 'carplay_start_sent\nsetup_teardown\ntunnel_start\n' > "$CASE_DIR/dbus/iap2_state_seq"
printf 'carplay_start_sent\n' > "$CASE_DIR/iap2.state"

PATH="$MOCKBIN:$PATH" \
DBUS_SESSION_BUS_ADDRESS="unix:abstract=/tmp/dbus-mock" \
MOCK_DBUS_DIR="$CASE_DIR/dbus" \
MOCK_IAP2_STATE="$CASE_DIR/iap2.state" \
IONIQAPP_BASE="$CASE_DIR/base" \
IONIQAPP_RUNDIR="$CASE_DIR/run" \
IONIQAPP_IAP2_STATE="$CASE_DIR/iap2.state" \
IONIQAPP_AA_ACTIVE="$CASE_DIR/aa.active" \
IONIQAPP_TCP_PROC="$CASE_DIR/tcp" \
IONIQ_AUTOPROJ_POLL_SLEEP=0.01 \
IONIQ_AUTOPROJ_SETTLE_SLEEP=0.01 \
IONIQ_AUTOPROJ_STABILIZE_STEPS=2 \
IONIQ_AUTOPROJ_MAX_STEPS=12 \
sh "$SCRIPT" trip_once boot

[ -f "$CASE_DIR/dbus/transitions.log" ] || fail "case1: expected CarPlay transition request"
[ "$(wc -l < "$CASE_DIR/dbus/transitions.log" | tr -d ' ')" = "1" ] || fail "case1: expected exactly 1 transition"
grep -q '^int32:304 int32:110 int32:41 int32:1 int32:0$' "$CASE_DIR/dbus/transitions.log" || fail "case1: unexpected CarPlay transition args"
[ "$(cat "$CASE_DIR/iap2.state")" = "tunnel_start" ] || fail "case1: switched before tunnel_start!"
grep -q 'auto-opened Apple CarPlay (app 110, reason 41' "$CASE_DIR/base/logs/autoproj.log" || fail "case1: missing autoproj.log entry"

# ---- Case 2: Fallback to ask_appmanager_application int32:1 when ask_drawing_application fails ----
run_case case2
printf 'ERR\n' > "$CASE_DIR/dbus/draw"
printf '11\n' > "$CASE_DIR/dbus/appmgr_app"
printf '1\n' > "$CASE_DIR/dbus/cp_en"
printf 'waiting_for_phone\n' > "$CASE_DIR/iap2.state"

PATH="$MOCKBIN:$PATH" \
DBUS_SESSION_BUS_ADDRESS="unix:abstract=/tmp/dbus-mock" \
MOCK_DBUS_DIR="$CASE_DIR/dbus" \
IONIQAPP_BASE="$CASE_DIR/base" \
IONIQAPP_RUNDIR="$CASE_DIR/run" \
IONIQAPP_IAP2_STATE="$CASE_DIR/iap2.state" \
IONIQAPP_AA_ACTIVE="$CASE_DIR/aa.active" \
IONIQAPP_TCP_PROC="$CASE_DIR/tcp" \
IONIQ_AUTOPROJ_POLL_SLEEP=0.01 \
IONIQ_AUTOPROJ_SETTLE_SLEEP=0.01 \
IONIQ_AUTOPROJ_MAX_STEPS=6 \
sh "$SCRIPT" trip_once boot

[ -f "$CASE_DIR/dbus/transitions.log" ] || fail "case2: fallback ask_appmanager_application int32:1 did not trigger CarPlay switch"

# ---- Case 3: Safety invariant - driver already navigated away from APP_HOME (e.g. Radio/Setup 20) ----
run_case case3
printf '11\n20\n' > "$CASE_DIR/dbus/draw_seq"
printf '0\n' > "$CASE_DIR/dbus/cp_en"

PATH="$MOCKBIN:$PATH" \
DBUS_SESSION_BUS_ADDRESS="unix:abstract=/tmp/dbus-mock" \
MOCK_DBUS_DIR="$CASE_DIR/dbus" \
IONIQAPP_BASE="$CASE_DIR/base" \
IONIQAPP_RUNDIR="$CASE_DIR/run" \
IONIQAPP_IAP2_STATE="$CASE_DIR/iap2.state" \
IONIQAPP_AA_ACTIVE="$CASE_DIR/aa.active" \
IONIQAPP_TCP_PROC="$CASE_DIR/tcp" \
IONIQ_AUTOPROJ_POLL_SLEEP=0.01 \
IONIQ_AUTOPROJ_SETTLE_SLEEP=0.01 \
IONIQ_AUTOPROJ_MAX_STEPS=8 \
sh "$SCRIPT" trip_once boot

[ ! -f "$CASE_DIR/dbus/transitions.log" ] || fail "case3: must stand down when driver left APP_HOME"
grep -q 'standing down for this trip' "$CASE_DIR/base/logs/autoproj.log" || fail "case3: expected stand-down log"

# ---- Case 4: Wireless Android Auto requires established :14A8 (5288) TCP socket ----
run_case case4
printf '11\n' > "$CASE_DIR/dbus/draw"
printf '1\n' > "$CASE_DIR/dbus/aa_en"
printf '1\n' > "$CASE_DIR/aa.active"
printf '  sl  local_address rem_address   st tx_queue rx_queue\n' > "$CASE_DIR/tcp"

PATH="$MOCKBIN:$PATH" \
DBUS_SESSION_BUS_ADDRESS="unix:abstract=/tmp/dbus-mock" \
MOCK_DBUS_DIR="$CASE_DIR/dbus" \
IONIQAPP_BASE="$CASE_DIR/base" \
IONIQAPP_RUNDIR="$CASE_DIR/run" \
IONIQAPP_IAP2_STATE="$CASE_DIR/iap2.state" \
IONIQAPP_AA_ACTIVE="$CASE_DIR/aa.active" \
IONIQAPP_TCP_PROC="$CASE_DIR/tcp" \
IONIQ_AUTOPROJ_POLL_SLEEP=0.01 \
IONIQ_AUTOPROJ_SETTLE_SLEEP=0.01 \
IONIQ_AUTOPROJ_MAX_STEPS=3 \
sh "$SCRIPT" trip_once boot

[ ! -f "$CASE_DIR/dbus/transitions.log" ] || fail "case4: zombie aa.active without :14A8 TCP must not switch"

printf '   0: 01002A0A:14A8 14002A0A:C350 01 00000000:00000000 00:00000000 00000000     0        0 12345 1\n' >> "$CASE_DIR/tcp"

PATH="$MOCKBIN:$PATH" \
DBUS_SESSION_BUS_ADDRESS="unix:abstract=/tmp/dbus-mock" \
MOCK_DBUS_DIR="$CASE_DIR/dbus" \
IONIQAPP_BASE="$CASE_DIR/base" \
IONIQAPP_RUNDIR="$CASE_DIR/run" \
IONIQAPP_IAP2_STATE="$CASE_DIR/iap2.state" \
IONIQAPP_AA_ACTIVE="$CASE_DIR/aa.active" \
IONIQAPP_TCP_PROC="$CASE_DIR/tcp" \
IONIQ_AUTOPROJ_POLL_SLEEP=0.01 \
IONIQ_AUTOPROJ_SETTLE_SLEEP=0.01 \
IONIQ_AUTOPROJ_MAX_STEPS=4 \
sh "$SCRIPT" trip_once boot

[ -f "$CASE_DIR/dbus/transitions.log" ] || fail "case4b: live Wireless AA (:14A8 ESTABLISHED) did not switch"
grep -q '^int32:304 int32:111 int32:42 int32:1 int32:0$' "$CASE_DIR/dbus/transitions.log" || fail "case4b: unexpected AA transition args"

# ---- Case 5: Real multi-line timestamped /run/iap2bt/state + cold-boot Session #1 teardown & Session #2 re-open (#76 @laserranger3000) ----
run_case case5
: > "$CASE_DIR/dbus/iap2_append_mode"
cat > "$CASE_DIR/iap2.state" <<'EOF'
0.0 start
0.1 mfi_ok
0.4 listen_ok CarPlay
1.8 waiting_for_phone
34.2 session_start
EOF
cat > "$CASE_DIR/dbus/iap2_state_seq" <<'EOF'
40.3 carplay_start_sent
45.4 tunnel_carplay_start_sent
45.4 tunnel_carplay_start_sent
48.3 tunnel_session_closed
51.3 session_resync
52.4 carplay_start_sent
57.2 tunnel_carplay_start_sent
57.2 tunnel_carplay_start_sent
57.2 tunnel_carplay_start_sent
57.2 tunnel_carplay_start_sent
EOF
# Poll 1: 11 (40.3 carplay_start_sent -> wait)
# Poll 2: 11 (45.4 tunnel_carplay_start_sent -> settle -> check cp_ready -> draw2=11 -> open #1!)
# Stab 1: 110 (48.3 tunnel_session_closed -> still 110 momentarily? next poll drops to 11!)
cat > "$CASE_DIR/dbus/draw_seq" <<'EOF'
11
11
11
11
11
11
11
EOF
printf '1\n' > "$CASE_DIR/dbus/cp_en"

PATH="$MOCKBIN:$PATH" \
DBUS_SESSION_BUS_ADDRESS="unix:abstract=/tmp/dbus-mock" \
MOCK_DBUS_DIR="$CASE_DIR/dbus" \
MOCK_IAP2_STATE="$CASE_DIR/iap2.state" \
IONIQAPP_BASE="$CASE_DIR/base" \
IONIQAPP_RUNDIR="$CASE_DIR/run" \
IONIQAPP_IAP2_STATE="$CASE_DIR/iap2.state" \
IONIQAPP_AA_ACTIVE="$CASE_DIR/aa.active" \
IONIQAPP_TCP_PROC="$CASE_DIR/tcp" \
IONIQ_AUTOPROJ_POLL_SLEEP=0.01 \
IONIQ_AUTOPROJ_SETTLE_SLEEP=0.01 \
IONIQ_AUTOPROJ_STABILIZE_STEPS=3 \
IONIQ_AUTOPROJ_MAX_STEPS=25 \
sh "$SCRIPT" trip_once boot

[ -f "$CASE_DIR/dbus/transitions.log" ] || fail "case5: expected CarPlay transitions"
[ "$(wc -l < "$CASE_DIR/dbus/transitions.log" | tr -d ' ')" = "2" ] || fail "case5: expected 2 CarPlay transitions (Session #1 + Session #2 after cold-boot teardown), got $(wc -l < "$CASE_DIR/dbus/transitions.log")"
grep -q 'session reset during cold-boot stabilization -> waiting to re-open on Home' "$CASE_DIR/base/logs/autoproj.log" || fail "case5: missing cold-boot stabilization re-open log"
[ "$(cat "$CASE_DIR/dbus/draw")" = "110" ] || fail "case5: final screen should be CarPlay (110)"

# ---- Case 6: Driver manually returns to Home (110 -> 11) while CarPlay tunnel stays healthy -> stands down (no 2nd force-open!) ----
run_case case6
cat > "$CASE_DIR/iap2.state" <<'EOF'
0.0 start
57.2 tunnel_carplay_start_sent
EOF
printf '1\n' > "$CASE_DIR/dbus/cp_en"
# Poll 1: 11, Settle check: 11 -> open #1 -> Stab 1: 110 (_reached=1) -> Stab 2: 11 (driver tapped Home while tunnel still active!)
cat > "$CASE_DIR/dbus/draw_seq" <<'EOF'
11
11
110
11
EOF

PATH="$MOCKBIN:$PATH" \
DBUS_SESSION_BUS_ADDRESS="unix:abstract=/tmp/dbus-mock" \
MOCK_DBUS_DIR="$CASE_DIR/dbus" \
IONIQAPP_BASE="$CASE_DIR/base" \
IONIQAPP_RUNDIR="$CASE_DIR/run" \
IONIQAPP_IAP2_STATE="$CASE_DIR/iap2.state" \
IONIQAPP_AA_ACTIVE="$CASE_DIR/aa.active" \
IONIQAPP_TCP_PROC="$CASE_DIR/tcp" \
IONIQ_AUTOPROJ_POLL_SLEEP=0.01 \
IONIQ_AUTOPROJ_SETTLE_SLEEP=0.01 \
IONIQ_AUTOPROJ_STABILIZE_STEPS=4 \
IONIQ_AUTOPROJ_MAX_STEPS=15 \
sh "$SCRIPT" trip_once boot

[ "$(wc -l < "$CASE_DIR/dbus/transitions.log" | tr -d ' ')" = "1" ] || fail "case6: must NOT re-open CarPlay when driver manually returned to Home!"
grep -q 'driver returned to Home while cp stayed active -> standing down' "$CASE_DIR/base/logs/autoproj.log" || fail "case6: missing manual Home stand-down log"

# ---- Cases 7-12: a CarPlay button pressed before the phone is connected opens the projection once it is ----
wait_case() {  # name, screens as printf text; the auto-open setting is off
    run_case "$1"; rm -f "$CASE_DIR/base/auto_projection"
    # shellcheck disable=SC2059
    printf "$2" > "$CASE_DIR/dbus/draw_seq"
    PATH="$MOCKBIN:$PATH" DBUS_SESSION_BUS_ADDRESS="unix:abstract=/tmp/dbus-mock" MOCK_DBUS_DIR="$CASE_DIR/dbus" \
        MOCK_IAP2_STATE="$CASE_DIR/iap2.state" IONIQAPP_IAP2_STATE="$CASE_DIR/iap2.state" \
        IONIQAPP_BASE="$CASE_DIR/base" IONIQAPP_RUNDIR="$CASE_DIR/run" IONIQAPP_AA_ACTIVE="$CASE_DIR/aa.active" IONIQAPP_TCP_PROC="$CASE_DIR/tcp" \
        IONIQ_AUTOPROJ_POLL_SLEEP=0.01 IONIQ_AUTOPROJ_SETTLE_SLEEP=0.01 IONIQ_AUTOPROJ_WAIT_STEPS="${WAIT_N:-8}" \
        IONIQAPP_APPMGR_LOG="$CASE_DIR/am.log" sh "$SCRIPT" open_when_ready "${3:-}"
    WAIT_LOG="$CASE_DIR/base/logs/autoproj.log"
    [ ! -e "$CASE_DIR/run/autoproj.wait" ] || fail "$1: the wait file is left behind"
}
opened() { [ "$(cat "$CASE_DIR/dbus/transitions.log" 2>/dev/null || true)" = "$2" ] || fail "$1: expected '$2', got '$(cat "$CASE_DIR/dbus/transitions.log" 2>/dev/null)'"; }
connects() {  # name: the phone connects at the 3rd check
    mkdir -p "$TMP/$1/dbus"; printf '0\n0\n1\n' > "$TMP/$1/dbus/cp_en_seq"; printf '44.6 tunnel_start\n' > "$TMP/$1/iap2.state"
}
connects case7; wait_case case7 '32\n'
opened case7 'int32:304 int32:110 int32:41 int32:1 int32:0'
connects case8; wait_case case8 '32\n32\n32\n1\n'		# the driver opened another screen
opened case8 ''; grep -q 'went from app 32 to 1 -> not opened' "$WAIT_LOG" || fail "case8: log"
connects case9; wait_case case9 '32\n11\n'			# the car's own Star function went to Home
opened case9 'int32:304 int32:110 int32:41 int32:1 int32:0'
connects case12; wait_case case12 '32\n250\n250\n32\n'	# a short pop-up is not another screen
opened case12 'int32:304 int32:110 int32:41 int32:1 int32:0'
wait_case case10 '11\n'					# no phone comes
opened case10 ''; grep -q 'nothing connected in time' "$WAIT_LOG" || fail "case10: log"
connects case11; wait_case case11 '11\n110\n'		# it opened by itself
opened case11 ''; grep -q 'already open (app 110)' "$WAIT_LOG" || fail "case11: log"

# ---- Cases 13-16: a tap on a tile, with ApplicationManager's own log beside it ----
am() { mkdir -p "$TMP/$1"; printf 'LWP[1]: requestShow AppId[X][%s] reason[41] display[1] | (2026-12-27)%s.062 \n' "$2" "$3" >> "$TMP/$1/am.log"; }
back() { printf 'LWP[1]: X ResponseHandler::rollbackTransition [1][11][110] X | (2026-12-27)%s.062 \n' "$2" >> "$TMP/$1/am.log"; }
now=$(date '+%H:%M:%S')
connects case13; am case13 110 "$now"; wait_case case13 '11\n' 110	# the car waits for the picture already
opened case13 ''; grep -q 'nothing connected in time' "$WAIT_LOG" || fail "case13: log"
connects case14; am case14 110 "$now"; back case14 "$now"; wait_case case14 '11\n' 110	# it gave up
opened case14 'int32:304 int32:110 int32:41 int32:1 int32:0'
old=$(date -v-1M '+%H:%M:%S' 2>/dev/null || date -d '-1 minute' '+%H:%M:%S' 2>/dev/null || date -d "@$(($(date +%s) - 60))" '+%H:%M:%S')
connects case15; am case15 110 "$old"; wait_case case15 '11\n' 110	# an old request without an end
opened case15 'int32:304 int32:110 int32:41 int32:1 int32:0'
connects case16; wait_case case16 '11\n' 111				# Android Auto wanted, CarPlay is there
opened case16 ''

# Case 17: the driver closes the page while it waits
mkdir -p "$TMP/case17/run" "$TMP/case17/base"
sleep 30 & waiter=$!
echo "$waiter" > "$TMP/case17/run/autoproj.wait"
cancel() { IONIQAPP_BASE="$TMP/case17/base" IONIQAPP_RUNDIR="$TMP/case17/run" sh "$SCRIPT" open_cancel; }
cancel
if [ -r /proc/self/cmdline ]; then kill -0 "$waiter" || fail "case17: stopped a process that is not ours"; fi
kill "$waiter" 2>/dev/null || true
echo junk > "$TMP/case17/run/autoproj.wait"; cancel; rm -f "$TMP/case17/run/autoproj.wait"; cancel
[ -e "$TMP/case17/run/autoproj.cancel" ] || fail "case17: no mark for one that is only starting"

# ---- Cases 18-22: what the driver does between the press and the connection ----
connects case18; wait_case case18 '1\n' 110			# already in the radio when we get to look
opened case18 ''; grep -q 'went from app 11 to 1 -> not opened' "$WAIT_LOG" || fail "case18: log"
connects case19; mkdir -p "$TMP/case19/run"; : > "$TMP/case19/run/autoproj.cancel"; wait_case case19 '11\n' 110	# closed while we started
opened case19 ''
connects case20; wait_case case20 '11\n25\n25\n25\n25\n25\n11\n' 110	# reversing out of the garage meanwhile
opened case20 'int32:304 int32:110 int32:41 int32:1 int32:0'
connects case21; printf '44.6 tunnel_start\n90.1 tunnel_end\n90.1 tunnel_session_closed\n90.9 receiver_info_ok\n' > "$TMP/case21/iap2.state"
wait_case case21 '11\n' 110					# broken off, and the phone is not back
opened case21 ''
# the star is pressed on a screen that goes away by itself: on the start screen, with the reversing camera on, and
# before ApplicationManager answers
n=23
for first in 10 25 12 ERR; do
    connects case$n; [ "$first" != ERR ] || echo ERR > "$TMP/case$n/dbus/appmgr_app"
    wait_case case$n "$first\\n$first\\n$first\\n$first\\n$first\\n$first\\n11\\n"
    opened case$n 'int32:304 int32:110 int32:41 int32:1 int32:0'
    [ ! -e "$TMP/case$n/dbus/draw_seq" ] || fail "case$n: opened over screen $first"
    n=$((n + 1))
done
connects case27; wait_case case27 '25\n25\n11\n1\n'		# and then the driver goes to the radio
opened case27 ''
# a second press while the first one waits: the last one counts, and there is one opening
again() {  # name, screens, app of the first press, app of the second one
    WAIT_N=3000 wait_case "$1" "$2" "$3" 2>/dev/null & first=$!
    n=0; while [ ! -s "$TMP/$1/run/autoproj.wait" ] && [ $n -lt 50 ]; do sleep 0.1 2>/dev/null || sleep 1; n=$((n + 1)); done
    one=$(cat "$TMP/$1/run/autoproj.wait"); printf '1\n' > "$TMP/$1/dbus/cp_en.later"
    ( sleep 1; [ -f "$TMP/$1/dbus/cp_en.later" ] && mv -f "$TMP/$1/dbus/cp_en.later" "$TMP/$1/dbus/cp_en" ) & mover=$!
    WAIT_N=3000 wait_case "$1" "$2" "$4"
    wait "$first" 2>/dev/null || true
    wait "$mover" 2>/dev/null || true
    if kill -0 "$one" 2>/dev/null; then fail "$1: the first one still waits"; fi
}
mkdir -p "$TMP/case28"; printf '44.6 tunnel_start\n' > "$TMP/case28/iap2.state"
again case28 '11\n' 111 110			# Android Auto was the wrong tile
opened case28 'int32:304 int32:110 int32:41 int32:1 int32:0'
# the car gives up while we wait: then it is our turn
connects case22; am case22 110 "$now"
( sleep 1; back case22 "$now" ) & IONIQ_T=$!
WAIT_N=400 wait_case case22 '11\n' 110; wait "$IONIQ_T"
opened case22 'int32:304 int32:110 int32:41 int32:1 int32:0'

# ---- Cases 30-39: found by the audit of 2026-12-28 ----
trip() {  # name, screens
    run_case "$1"
    # shellcheck disable=SC2059
    printf "$2" > "$CASE_DIR/dbus/draw_seq"
    PATH="$MOCKBIN:$PATH" DBUS_SESSION_BUS_ADDRESS="unix:abstract=/tmp/dbus-mock" MOCK_DBUS_DIR="$CASE_DIR/dbus" \
        IONIQAPP_IAP2_STATE="$CASE_DIR/iap2.state" IONIQAPP_BASE="$CASE_DIR/base" IONIQAPP_RUNDIR="$CASE_DIR/run" \
        IONIQAPP_AA_ACTIVE="$CASE_DIR/aa.active" IONIQAPP_TCP_PROC="$CASE_DIR/tcp" IONIQ_AUTOPROJ_POLL_SLEEP="${POLL:-0.01}" \
        IONIQ_AUTOPROJ_SETTLE_SLEEP=0.01 IONIQ_AUTOPROJ_STABILIZE_STEPS="${STAB:-1}" IONIQ_AUTOPROJ_MAX_STEPS="${MAX:-14}" \
        sh "$SCRIPT" trip_once boot
}
CP_OPEN='int32:304 int32:110 int32:41 int32:1 int32:0'
# reversing out of the garage right after the start, before and after Home was seen
connects case30; trip case30 '11\n25\n25\n25\n25\n25\n25\n11\n'
opened case30 "$CP_OPEN"
connects case31; trip case31 '25\n12\n12\n25\n25\n25\n11\n'
opened case31 "$CP_OPEN"
# the driver closes the box while the trip waits; the mark of an earlier drive does not count
connects case32; printf '0\n' > "$TMP/case32/dbus/cp_en"; rm -f "$TMP/case32/dbus/cp_en_seq"
( sleep 1; : > "$TMP/case32/run/autoproj.cancel"; printf '1\n' > "$TMP/case32/dbus/cp_en" ) & closer=$!
POLL=0.1 MAX=60 trip case32 '11\n'; wait "$closer"
opened case32 ''; grep -q 'closed the page' "$CASE_DIR/base/logs/autoproj.log" || fail "case32: log"
connects case33; mkdir -p "$TMP/case33/run"; : > "$TMP/case33/run/autoproj.cancel"; trip case33 '11\n'
opened case33 "$CP_OPEN"
# what Bluetooth notes beside a running session does not end it
connects case34; printf '23.2 tunnel_start\n23.3 tap_event 5\n24.0 session_closed\n' > "$TMP/case34/iap2.state"
wait_case case34 '11\n' 110; opened case34 "$CP_OPEN"
connects case35; printf '23.2 tunnel_start\n60.0 tunnel_end\n60.2 tap_event 5\n' > "$TMP/case35/iap2.state"
wait_case case35 '11\n' 110; opened case35 ''
# a press for Maps: the wish is repeated when CarPlay opens late, and only then
export IONIQAPP_IAP2_RUN="$TMP/iap2run" IONIQ_CP_PAGE=maps:; mkdir -p "$IONIQAPP_IAP2_RUN"
mkdir -p "$TMP/case36/dbus"; printf '0\n0\n0\n0\n0\n1\n' > "$TMP/case36/dbus/cp_en_seq"; printf '44.6 tunnel_start\n' > "$TMP/case36/iap2.state"
WAIT_N=12 wait_case case36 '11\n'; opened case36 "$CP_OPEN"
[ "$(cat "$IONIQAPP_IAP2_RUN/cpaac.requi" 2>/dev/null)" = maps: ] || fail "case36: the page is lost"
rm -f "$IONIQAPP_IAP2_RUN/cpaac.requi"; mkdir -p "$TMP/case37/dbus"; printf '1\n' > "$TMP/case37/dbus/cp_en"; printf '44.6 tunnel_start\n' > "$TMP/case37/iap2.state"
wait_case case37 '11\n'; opened case37 "$CP_OPEN"
[ ! -e "$IONIQAPP_IAP2_RUN/cpaac.requi" ] || fail "case37: asked twice"
# a press for CarPlay's own Home asks for an empty page, which is a wish too
export IONIQ_CP_PAGE=
mkdir -p "$TMP/case36h/dbus"; printf '0\n0\n0\n0\n0\n1\n' > "$TMP/case36h/dbus/cp_en_seq"; printf '44.6 tunnel_start\n' > "$TMP/case36h/iap2.state"
WAIT_N=12 wait_case case36h '11\n'; opened case36h "$CP_OPEN"
[ -e "$IONIQAPP_IAP2_RUN/cpaac.requi" ] && [ -z "$(cat "$IONIQAPP_IAP2_RUN/cpaac.requi")" ] || fail "case36h: CarPlay Home is lost"
rm -f "$IONIQAPP_IAP2_RUN/cpaac.requi"
unset IONIQ_CP_PAGE
# reversing after the opening is not the driver leaving CarPlay
connects case38; : > "$TMP/case38/dbus/no_auto_draw_update"; STAB=6 trip case38 '11\n11\n11\n11\n11\n25\n25\n110\n'
opened case38 "$CP_OPEN"
! grep -q 'standing down\|another app' "$CASE_DIR/base/logs/autoproj.log" || fail "case38: $(cat "$CASE_DIR/base/logs/autoproj.log")"

echo "autoproj.sh tests: ALL PASSED"
