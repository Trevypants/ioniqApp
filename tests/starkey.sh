#!/bin/sh
# tests/starkey.sh - the Star button as a toggle (#57): a second press goes from CarPlay / Android Auto back
# to Home; action modes, other screens and the default setting are unchanged.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
HTTP_PID=""
trap 'kill "${HTTP_PID:-}" 2>/dev/null || true; rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; [ -f "$TMP/calls" ] && cat "$TMP/calls" >&2; [ -f "$TMP/popups" ] && cat "$TMP/popups" >&2; exit 1; }

BASE="$TMP/base"; mkdir -p "$BASE/bin" "$TMP/run" "$TMP/iap2"
for f in ioniq-starkey.sh ioniq-lang.sh ioniq-vehicle.sh lang_en.txt; do cp "$ROOT/backend/$f" "$BASE/bin/"; done
cat > "$BASE/bin/ioniq-popup.sh" <<EOF2
#!/bin/sh
printf '%s|%s\n' "\$1" "\$2" >> "$TMP/popups"
EOF2
cat > "$BASE/bin/ioniqapp-ctl.sh" <<EOF2
#!/bin/sh
echo "ctl \$1" >> "$TMP/calls"
EOF2
cat > "$BASE/bin/ioniq-sli.sh" <<EOF2
#!/bin/sh
echo "sli \$1" >> "$TMP/calls"
EOF2
cat > "$TMP/dbus-send" <<EOF2
#!/bin/sh
case "\$*" in
    *info.ask_drawing_application\ int32:1) [ -s "$TMP/front" ] || exit 1; printf 'method return time=1.0\n   int32 %s\n' "\$(cat "$TMP/front")" ;;
    *org.freedesktop.DBus.ListNames*)
        [ -s "$TMP/vbtd_names" ] && cat "$TMP/vbtd_names"
        ;;
    *org.bluez.Device.Device.v2_0.getAliasAttribute*)
        [ -s "$TMP/vbtd_alias" ] || exit 1
        printf 'method return time=1.0\n   string "%s"\n' "\$(cat '$TMP/vbtd_alias')"
        ;;
    *) echo "\$*" | sed 's/.*screentransition/screentransition/' >> "$TMP/calls" ;;
esac
EOF2
chmod +x "$BASE/bin/"* "$TMP/dbus-send"
export IONIQAPP_BASE="$BASE" IONIQAPP_RUNDIR="$TMP/run" IONIQAPP_IAP2_RUN="$TMP/iap2" IONIQ_DBUS_SEND="$TMP/dbus-send" DBUS_SESSION_BUS_ADDRESS=unix:x
sk() { /bin/sh "$BASE/bin/ioniq-starkey.sh" "$@" > /dev/null; }
HOME_REQ='screentransition.request int32:304 int32:11 int32:30 int32:1 int32:0'
CLIM_REQ='screentransition.request int32:304 int32:13 int32:801 int32:1 int32:0'
CP_REQ='screentransition.request int32:304 int32:110 int32:30 int32:1 int32:0'
press() {  # button, front app, expected call
    printf '%s' "$2" > "$TMP/front"; : > "$TMP/calls"; sk simulate "$1"
    n=0; while [ ! -s "$TMP/calls" ] && [ "$n" -lt 30 ]; do sleep 0.1 2>/dev/null || sleep 1; n=$((n + 1)); done
    [ "$(cat "$TMP/calls")" = "$3" ] || fail "$1 button on app '$2': expected '$3'"
}

echo carplay > "$BASE/starkey_mode"; echo sli > "$BASE/wheelkey_mode"
press panel 110 'ctl carplay_front'			# the default: no toggle
sk toggle on
press panel 11 'ctl carplay_front'
press panel 110 "$HOME_REQ"
press panel 111 "$HOME_REQ"
press panel 32 'ctl carplay_front'			# the car's navigation
press panel '' 'ctl carplay_front'			# no answer from ApplicationManager
press wheel 110 'sli trigger'				# an action stays an action
echo carplay > "$BASE/wheelkey_mode"; press wheel 110 "$HOME_REQ"

# The car's own action for the button is quicker than ours: the screen from before the press counts.
export IONIQ_UPTIME_FILE="$TMP/uptime"; echo '100.08 1.00' > "$TMP/uptime"
front() { echo "$*" > "$TMP/run/starkey.front"; }
# Stock ★ ("Home") already switched 110 -> 11 (<1 s ago): treat as toggled back to Home WITHOUT sending
# a second Home D-Bus transition (prevents Page 1 App Grid -> Page 0 Widgets double-Home bounce) and
# WITHOUT re-opening CarPlay!
front 11 110 9970
printf '11' > "$TMP/front"; : > "$TMP/calls"
sk simulate panel
[ ! -s "$TMP/calls" ] || fail "already at Home (11<-110) must not send duplicate Home or reopen CarPlay: $(cat "$TMP/calls")"
front 110 11 9970; press panel 110 'ctl carplay_front'		# the car just opened CarPlay from Home
front 110 11 9900; press panel 110 "$HOME_REQ"			# CarPlay is open for more than a second
front 110 0 9970; press panel 110 "$HOME_REQ"			# the first screen that was seen
for bad in '' '110' '110 x 9970' '110 11 ' '110 11 10999'; do front "$bad"; press panel 110 "$HOME_REQ"; done
rm -f "$TMP/run/starkey.front"

# The watcher itself: the session bus tells the app in front, the system bus the button.
command -v setsid >/dev/null 2>&1 && [ -d /proc/self ] && real=1 || real=0
cat > "$TMP/session.txt" <<'EOF2'
signal sender=org.freedesktop.DBus -> dest=:1.134 serial=2 path=/org/freedesktop/DBus; interface=org.freedesktop.DBus; member=NameAcquired
   string ":1.134"
signal sender=:1.5 -> dest=(null destination) serial=90 path=/Information; interface=com.lge.avn.appmanager.info; member=front_drawing_application
   int32 11
   int32 1
signal sender=:1.5 -> dest=(null destination) serial=91 path=/Information; interface=com.lge.avn.appmanager.info; member=front_drawing_application
   int32 110
   int32 1
signal sender=:1.5 -> dest=(null destination) serial=92 path=/Information; interface=com.lge.avn.appmanager.info; member=front_drawing_application
   int32 110
EOF2
sed '/^case "${1:-state}" in/,$d' "$BASE/bin/ioniq-starkey.sh" > "$BASE/bin/fns.sh"
/bin/sh -c '. "$0"; track_front' "$BASE/bin/fns.sh" < "$TMP/session.txt"
[ "$(cat "$TMP/run/starkey.front")" = "110 11 10008" ] || fail "front app: $(cat "$TMP/run/starkey.front")"
rm -f "$TMP/run/starkey.front"
if [ "$real" = 1 ]; then
    cat > "$TMP/dbus-monitor" <<EOF2
#!/bin/sh
case "\$1" in
    --session) cat "$TMP/session.txt"; : > "$TMP/told"; exec sleep 60 ;;
    --system) while [ ! -e "$TMP/press" ]; do sleep 1; done
        printf 'signal x member=NotifyKeyFrontPannelEvent\n   array of bytes [\n      17 01\n   ]\n'; exec sleep 60 ;;
esac
EOF2
    chmod +x "$TMP/dbus-monitor"; printf 110 > "$TMP/front"; : > "$TMP/calls"
    # the script puts the system folders first in PATH
    sed -i.bak "s#^PATH=/usr/sbin#PATH=$TMP:/usr/sbin#" "$BASE/bin/ioniq-starkey.sh"
    wait_for() { n=0; while [ ! -s "$1" ] && [ ! -e "$2" ] && [ $n -lt 15 ]; do sleep 1; n=$((n + 1)); done; }
    sk restart; wait_for "$TMP/told" "$TMP/told"; sleep 1
    [ "$(cut -d' ' -f1,2 "$TMP/run/starkey.front")" = "110 11" ] || fail "the watcher does not follow the app in front"
    : > "$TMP/press"; wait_for "$TMP/calls" "$TMP/none"
    [ "$(cat "$TMP/calls")" = 'ctl carplay_front' ] || fail "press after the car opened CarPlay itself"
    pg=$(cat "$TMP/run/starkey.pgid"); sk off; sk wheel off; sk map off; sk nav off; sk media off; sk mode off; sleep 1
    if kill -0 "-$pg" 2>/dev/null; then fail "the watcher left processes behind"; fi
    echo carplay > "$BASE/starkey_mode"
fi
sk toggle off
press panel 110 'ctl carplay_front'
if sk toggle maybe 2>/dev/null; then fail "bad value accepted"; fi

# ---- #81: mapkey_mode, navkey_mode, mediakey_mode, modekey_mode, carplay_home/maps/music/nowplaying, climate (13/801) & hwkey.fifo ----
rm -f "$TMP/run/starkey.front"
echo carplay_maps > "$BASE/mapkey_mode"
echo carplay_home > "$BASE/navkey_mode"
echo carplay_music > "$BASE/mediakey_mode"
echo carplay_nowplaying > "$BASE/modekey_mode"
[ "$(/bin/sh "$BASE/bin/ioniq-starkey.sh" map_state)" = "carplay_maps" ] || fail "map_state"
[ "$(/bin/sh "$BASE/bin/ioniq-starkey.sh" nav_state)" = "carplay_home" ] || fail "nav_state"
[ "$(/bin/sh "$BASE/bin/ioniq-starkey.sh" media_state)" = "carplay_music" ] || fail "media_state"
[ "$(/bin/sh "$BASE/bin/ioniq-starkey.sh" mode_state)" = "carplay_nowplaying" ] || fail "mode_state"

# From Home (11): writes cpaac.requi AND calls carplay_front
rm -f "$TMP/iap2/cpaac.requi"
press map 11 'ctl carplay_front'
[ "$(cat "$TMP/iap2/cpaac.requi")" = "maps:" ] || fail "cpaac.requi maps:"

rm -f "$TMP/iap2/cpaac.requi"
press nav 11 'ctl carplay_front'
[ -f "$TMP/iap2/cpaac.requi" ] && [ "$(cat "$TMP/iap2/cpaac.requi")" = "" ] || fail "cpaac.requi empty (CarPlay Home)"

rm -f "$TMP/iap2/cpaac.requi"
press media 11 'ctl carplay_front'
[ "$(cat "$TMP/iap2/cpaac.requi")" = "music:" ] || fail "cpaac.requi music:"

rm -f "$TMP/iap2/cpaac.requi"
press mode 11 'ctl carplay_front'
[ "$(cat "$TMP/iap2/cpaac.requi")" = "nowplaying:" ] || fail "cpaac.requi nowplaying:"

# Regression (#81): pressing MAP / NAV / MEDIA while CarPlay (110) is ALREADY front AND star_toggle is ON
# must NEVER bounce back to Hyundai Home (304 11) and must skip redundant carplay_front!
sk toggle on
printf '110' > "$TMP/front"; : > "$TMP/calls"; rm -f "$TMP/iap2/cpaac.requi"
sk simulate map
[ "$(cat "$TMP/iap2/cpaac.requi")" = "maps:" ] || fail "MAP inside CarPlay did not write maps:"
[ ! -s "$TMP/calls" ] || fail "MAP inside CarPlay unexpectedly fired: $(cat "$TMP/calls")"

printf '110' > "$TMP/front"; : > "$TMP/calls"; rm -f "$TMP/iap2/cpaac.requi"
sk simulate nav
[ -f "$TMP/iap2/cpaac.requi" ] && [ "$(cat "$TMP/iap2/cpaac.requi")" = "" ] || fail "NAV inside CarPlay did not write empty requi"
[ ! -s "$TMP/calls" ] || fail "NAV inside CarPlay unexpectedly fired: $(cat "$TMP/calls")"

printf '110' > "$TMP/front"; : > "$TMP/calls"; rm -f "$TMP/iap2/cpaac.requi"
sk simulate media
[ "$(cat "$TMP/iap2/cpaac.requi")" = "music:" ] || fail "MEDIA inside CarPlay did not write music:"
[ ! -s "$TMP/calls" ] || fail "MEDIA inside CarPlay unexpectedly fired: $(cat "$TMP/calls")"

# Climate screen (APP_CLIMATE = 13, reason = 801) + toggle back to previous CarPlay (110) or Home (11)
echo climate > "$BASE/modekey_mode"
press mode 11 "$CLIM_REQ"
echo '13 110 9970' > "$TMP/run/starkey.front"
echo '105.00 1.00' > "$TMP/uptime"
press mode 13 "$CP_REQ"
rm -f "$TMP/run/starkey.front"
press mode 13 "$HOME_REQ"
sk toggle off

# IONIQ Control from another screen: a key the car did not get has to go Home itself, or Control opens much later
sed '/^case "${1:-state}" in/,$d' "$BASE/bin/ioniq-starkey.sh" > "$BASE/bin/fns.sh"
echo control > "$BASE/starkey_mode"
control() {  # taken by the shim, front app, expected call, does the press count?
    printf '%s' "$2" > "$TMP/front"; : > "$TMP/calls"; echo '5 0' > "$TMP/run/starkey.n"
    /bin/sh -c '_taken=$1; . "$0"; handle_press panel' "$BASE/bin/fns.sh" "$1"
    [ "$(cat "$TMP/calls")" = "$3" ] || fail "control on app '$2' (taken=$1): expected '$3'"
    [ "$(cut -d' ' -f1 "$TMP/run/starkey.n")" = "$4" ] || fail "control on app '$2' (taken=$1): counter"
}
control 1 110 "$HOME_REQ" 6; control 1 1 "$HOME_REQ" 6		# CarPlay, radio
control 1 11 '' 6; control 1 10 '' 6; control 1 '' '' 6		# Home, start screen, no answer
control 1 25 '' 5; control 1 12 '' 5				# a camera
control 0 110 '' 6						# without the shim the car goes Home itself
grep -q 'panel pressed (#6)' "$BASE/logs/starkey.log" || fail "the log does not name the button"

# CarPlay came up with the first press; the second one half a second later goes back. Only without the shim can the
# change be the car's own answer to this very press.
echo carplay > "$BASE/starkey_mode"; sk toggle on; echo '100.08 1.00' > "$TMP/uptime"
quick() {
    front 110 11 9960; printf 110 > "$TMP/front"; : > "$TMP/calls"
    /bin/sh -c '_taken=$1; . "$0"; handle_press panel' "$BASE/bin/fns.sh" "$1" > /dev/null
    n=0; while [ ! -s "$TMP/calls" ] && [ "$n" -lt 30 ]; do sleep 0.1 2>/dev/null || sleep 1; n=$((n + 1)); done
    [ "$(cat "$TMP/calls")" = "$2" ] || fail "a quick second press (taken=$1): $(cat "$TMP/calls")"
}
quick 1 "$HOME_REQ"; quick 0 'ctl carplay_front'
rm -f "$TMP/run/starkey.front"; sk toggle off

# Live hwkey.fifo dispatch test when setsid + /proc are available
if [ "$real" = 1 ]; then
    rm -f "$TMP/press"
    echo carplay > "$BASE/starkey_mode"
    echo sli > "$BASE/wheelkey_mode"
    echo carplay_maps > "$BASE/mapkey_mode"
    echo carplay_home > "$BASE/navkey_mode"
    echo carplay_music > "$BASE/mediakey_mode"
    echo climate > "$BASE/modekey_mode"
    sk restart
    n=0; while [ ! -p "$TMP/iap2/hwkey.fifo" ] && [ "$n" -lt 20 ]; do sleep 0.2 2>/dev/null || sleep 1; n=$((n + 1)); done
    [ -p "$TMP/iap2/hwkey.fifo" ] || fail "hwkey.fifo not created by watcher"
    printf '11' > "$TMP/front"

    : > "$TMP/calls"
    printf 'panel\n' > "$TMP/iap2/hwkey.fifo"
    n=0; while [ ! -s "$TMP/calls" ] && [ "$n" -lt 20 ]; do sleep 0.2 2>/dev/null || sleep 1; n=$((n + 1)); done
    [ "$(cat "$TMP/calls")" = "ctl carplay_front" ] || fail "hwkey.fifo panel dispatch: $(cat "$TMP/calls")"

    : > "$TMP/calls"
    printf 'wheel\n' > "$TMP/iap2/hwkey.fifo"
    n=0; while [ ! -s "$TMP/calls" ] && [ "$n" -lt 20 ]; do sleep 0.2 2>/dev/null || sleep 1; n=$((n + 1)); done
    [ "$(cat "$TMP/calls")" = "sli trigger" ] || fail "hwkey.fifo wheel dispatch: $(cat "$TMP/calls")"

    rm -f "$TMP/iap2/cpaac.requi"; : > "$TMP/calls"
    printf 'map\n' > "$TMP/iap2/hwkey.fifo"
    n=0; while [ ! -s "$TMP/calls" ] && [ "$n" -lt 20 ]; do sleep 0.2 2>/dev/null || sleep 1; n=$((n + 1)); done
    [ "$(cat "$TMP/calls")" = "ctl carplay_front" ] || fail "hwkey.fifo map dispatch: $(cat "$TMP/calls")"
    [ "$(cat "$TMP/iap2/cpaac.requi")" = "maps:" ] || fail "hwkey.fifo map requi"

    echo control > "$BASE/navkey_mode"; printf 110 > "$TMP/front"; : > "$TMP/calls"
    printf 'nav\n' > "$TMP/iap2/hwkey.fifo"
    n=0; while [ ! -s "$TMP/calls" ] && [ "$n" -lt 20 ]; do sleep 0.2 2>/dev/null || sleep 1; n=$((n + 1)); done
    [ "$(cat "$TMP/calls")" = "$HOME_REQ" ] || fail "hwkey.fifo control outside Home: $(cat "$TMP/calls")"
    echo carplay_home > "$BASE/navkey_mode"; printf 11 > "$TMP/front"

    rm -f "$TMP/iap2/cpaac.requi"; : > "$TMP/calls"
    printf 'nav\n' > "$TMP/iap2/hwkey.fifo"
    n=0; while [ ! -s "$TMP/calls" ] && [ "$n" -lt 20 ]; do sleep 0.2 2>/dev/null || sleep 1; n=$((n + 1)); done
    [ "$(cat "$TMP/calls")" = "ctl carplay_front" ] || fail "hwkey.fifo nav dispatch: $(cat "$TMP/calls")"
    [ -f "$TMP/iap2/cpaac.requi" ] && [ "$(cat "$TMP/iap2/cpaac.requi")" = "" ] || fail "hwkey.fifo nav requi"

    rm -f "$TMP/iap2/cpaac.requi"; : > "$TMP/calls"
    printf 'media\n' > "$TMP/iap2/hwkey.fifo"
    n=0; while [ ! -s "$TMP/calls" ] && [ "$n" -lt 20 ]; do sleep 0.2 2>/dev/null || sleep 1; n=$((n + 1)); done
    [ "$(cat "$TMP/calls")" = "ctl carplay_front" ] || fail "hwkey.fifo media dispatch: $(cat "$TMP/calls")"
    [ "$(cat "$TMP/iap2/cpaac.requi")" = "music:" ] || fail "hwkey.fifo media requi"

    : > "$TMP/calls"
    printf 'mode\n' > "$TMP/iap2/hwkey.fifo"
    n=0; while [ ! -s "$TMP/calls" ] && [ "$n" -lt 20 ]; do sleep 0.2 2>/dev/null || sleep 1; n=$((n + 1)); done
    [ "$(cat "$TMP/calls")" = "$CLIM_REQ" ] || fail "hwkey.fifo mode dispatch: $(cat "$TMP/calls")"
    pg=$(cat "$TMP/run/starkey.pgid"); sk off; sk wheel off; sk map off; sk nav off; sk media off; sk mode off; sleep 1
    if kill -0 "-$pg" 2>/dev/null; then fail "hwkey.fifo watcher left processes behind"; fi
fi

# dbus-monitor ends: the keys from addioCable still work, and it is started again
if [ "$real" = 1 ]; then
    printf '#!/bin/sh\necho x >> "%s/monitors"\nexit 1\n' "$TMP" > "$TMP/dbus-monitor"; rm -f "$TMP/monitors"
    echo carplay > "$BASE/starkey_mode"; printf 11 > "$TMP/front"; : > "$TMP/calls"
    sk restart; sleep 2
    printf 'panel\n' 1<>"$TMP/iap2/hwkey.fifo"
    n=0; while [ ! -s "$TMP/calls" ] && [ "$n" -lt 10 ]; do sleep 1; n=$((n + 1)); done
    [ "$(cat "$TMP/calls")" = "ctl carplay_front" ] || fail "no key works after dbus-monitor has ended"
    n=0; while [ "$(grep -c x "$TMP/monitors")" -lt 2 ] && [ "$n" -lt 10 ]; do sleep 1; n=$((n + 1)); done
    [ "$(grep -c x "$TMP/monitors")" -ge 2 ] || fail "dbus-monitor is not started again"
    pg=$(cat "$TMP/run/starkey.pgid"); sk off; sleep 1
    if kill -0 "-$pg" 2>/dev/null; then fail "watcher left processes behind (dbus-monitor ended)"; fi
fi

# A key for preconditioning in a car that is not electric: addioCable reads the same files, so none may be left
k() { cat "$BASE/$1" 2>/dev/null || echo -; }
echo precond > "$BASE/mapkey_mode"; echo carplay > "$BASE/navkey_mode"; rm -f "$BASE/starkey_mode" "$BASE/wheelkey_mode"
sk restart; [ "$(k mapkey_mode)" = precond ] || fail "an unknown car counts as electric"
echo VEHICLE=other > "$BASE/settings.conf"
sk restart; [ "$(k mapkey_mode)" = - ] && [ "$(k navkey_mode)" = carplay ] || fail "MAP stays taken from a car that is not electric"
sk restart; echo VEHICLE=ev > "$BASE/settings.conf"
sk restart; [ "$(k mapkey_mode)" = precond ] && [ ! -e "$BASE/mapkey_mode.ev" ] || fail "MAP does not come back for an electric car"
echo VEHICLE=other > "$BASE/settings.conf"; sk restart; sk map climate; echo VEHICLE=ev > "$BASE/settings.conf"
sk restart; [ "$(k mapkey_mode)" = climate ] || fail "the old setting came back over a newer one"
sk map off; sk nav off; rm -f "$BASE/settings.conf"

# ---- #80: swrc_swap flag ----
[ "$(/bin/sh "$BASE/bin/ioniq-starkey.sh" swrc_swap state)" = "off" ] || fail "swrc_swap initial state"
sk swrc_swap on
[ -f "$BASE/swrc_swap" ] || fail "swrc_swap file not created"
[ "$(/bin/sh "$BASE/bin/ioniq-starkey.sh" swrc_swap state)" = "on" ] || fail "swrc_swap on state"
sk swrc_swap off
[ ! -e "$BASE/swrc_swap" ] || fail "swrc_swap file not removed"
if sk swrc_swap bogus 2>/dev/null; then fail "bad swrc_swap accepted"; fi

# ---- #128: Console TUNE switch mode ----
ADDIO_TUNE="$TMP/addio_tunekey_mode"
export IONIQAPP_ADDIO_TUNEKEY_MODE="$ADDIO_TUNE"
[ "$(/bin/sh "$BASE/bin/ioniq-starkey.sh" tunekey state)" = "off" ] || fail "tunekey initial state"
sk tunekey up_next
[ "$(cat "$BASE/tunekey_mode")" = "up_next" ] || fail "tunekey up_next file"
[ "$(cat "$ADDIO_TUNE")" = "up_next" ] || fail "tunekey up_next mirror file"
[ "$(/bin/sh "$BASE/bin/ioniq-starkey.sh" tunekey state)" = "up_next" ] || fail "tunekey up_next state"
sk tunekey up_prev
[ "$(cat "$BASE/tunekey_mode")" = "up_prev" ] || fail "tunekey up_prev file"
[ "$(cat "$ADDIO_TUNE")" = "up_prev" ] || fail "tunekey up_prev mirror file"
[ "$(/bin/sh "$BASE/bin/ioniq-starkey.sh" tunekey state)" = "up_prev" ] || fail "tunekey up_prev state"
sk tunekey off
[ ! -e "$BASE/tunekey_mode" ] && [ ! -e "$ADDIO_TUNE" ] || fail "tunekey files not removed on off"
printf 'up_prev\n' > "$ADDIO_TUNE"
[ "$(/bin/sh "$BASE/bin/ioniq-starkey.sh" tunekey state)" = "up_prev" ] || fail "tunekey USB mirror fallback"
sk tunekey off
if sk tunekey bogus 2>/dev/null; then fail "bad tunekey accepted"; fi
unset IONIQAPP_ADDIO_TUNEKEY_MODE

# ---- #121: carplay_next (Switch Phone) across all 6 buttons + fallback + offline ----
sk carplay_next
[ "$(/bin/sh "$BASE/bin/ioniq-starkey.sh" state)" = "carplay_next" ] || fail "panel carplay_next state"
sk wheel carplay_next
[ "$(/bin/sh "$BASE/bin/ioniq-starkey.sh" wheel_state)" = "carplay_next" ] || fail "wheel carplay_next state"
sk map carplay_next
[ "$(/bin/sh "$BASE/bin/ioniq-starkey.sh" map_state)" = "carplay_next" ] || fail "map carplay_next state"
sk nav carplay_next
[ "$(/bin/sh "$BASE/bin/ioniq-starkey.sh" nav_state)" = "carplay_next" ] || fail "nav carplay_next state"
sk media carplay_next
[ "$(/bin/sh "$BASE/bin/ioniq-starkey.sh" media_state)" = "carplay_next" ] || fail "media carplay_next state"
sk mode carplay_next
[ "$(/bin/sh "$BASE/bin/ioniq-starkey.sh" mode_state)" = "carplay_next" ] || fail "mode carplay_next state"

cat > "$TMP/mock_iap2.py" <<'PY'
import http.server, os, sys

tmp = sys.argv[1]
mode_file = os.path.join(tmp, "http_mode")
req_file = os.path.join(tmp, "http_reqs")
port_file = os.path.join(tmp, "http_port")

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass
    def do_GET(self):
        with open(req_file, "a") as f:
            f.write(self.path + "\n")
        mode = open(mode_file).read().strip() if os.path.exists(mode_file) else "ok"
        if self.path == "/switch-next":
            if mode == "ok":
                body = "OK\tAA:BB:CC:DD:EE:02\tJane's iPhone\n"
                code = 200
            elif mode == "ok_mac_only":
                body = "OK\tAA:BB:CC:DD:EE:02\tAA:BB:CC:DD:EE:02\n"
                code = 200
            elif mode == "only_one":
                body = "ONLY_ONE\tAA:BB:CC:DD:EE:01\tAlex's iPhone\n"
                code = 200
            elif mode == "no_phone":
                body = "NO_PHONE\n"
                code = 200
            elif mode == "busy":
                body = "BUSY\n"
                code = 200
            elif mode == "404":
                body = "Not Found\n"
                code = 404
            elif mode == "legacy_no":
                body = "NO"
                code = 200
            else:
                body = "NO"
                code = 200
        elif self.path.startswith("/switch?addr="):
            body = "OK"
            code = 200
        else:
            body = "NO"
            code = 404
        data = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

srv = http.server.HTTPServer(("127.0.0.1", 0), Handler)
with open(port_file + ".tmp", "w") as f:
    f.write(str(srv.server_address[1]))
os.replace(port_file + ".tmp", port_file)
srv.serve_forever()
PY
python3 "$TMP/mock_iap2.py" "$TMP" </dev/null >/dev/null 2>&1 &
HTTP_PID=$!
n=0; while [ ! -s "$TMP/http_port" ] && [ "$n" -lt 30 ]; do sleep 0.1 2>/dev/null || sleep 1; n=$((n + 1)); done
[ -s "$TMP/http_port" ] || fail "mock iap2bt HTTP server failed to start"
HTTP_PORT=$(cat "$TMP/http_port")
export IONIQ_IAP2_URL="http://127.0.0.1:$HTTP_PORT"
export IONIQ_LAST_SWITCH_MAC="$TMP/last_switch_mac"
wait_popup() {
    n=0; while [ ! -s "$TMP/popups" ] && [ "$n" -lt 40 ]; do sleep 0.1 2>/dev/null || sleep 1; n=$((n + 1)); done
    [ -s "$TMP/popups" ] || fail "no popup emitted for $1"
}

# 1. OK response
echo ok > "$TMP/http_mode"; : > "$TMP/popups"; : > "$TMP/http_reqs"; rm -f "$TMP/iap2/cpaac.requi" "$IONIQ_LAST_SWITCH_MAC"
sk simulate panel
wait_popup "carplay_next OK"
[ "$(cat "$TMP/popups")" = "Switch Phone|Switching to Jane's iPhone..." ] || fail "OK popup: $(cat "$TMP/popups")"
[ -f "$TMP/iap2/cpaac.requi" ] || fail "OK must write cpaac.requi"
[ "$(cat "$IONIQ_LAST_SWITCH_MAC")" = "AA:BB:CC:DD:EE:02" ] || fail "OK last_mac: $(cat "$IONIQ_LAST_SWITCH_MAC")"
grep -qx '/switch-next' "$TMP/http_reqs" || fail "OK did not request /switch-next"

# 2. ONLY_ONE response
echo only_one > "$TMP/http_mode"; : > "$TMP/popups"; rm -f "$TMP/iap2/cpaac.requi"
sk simulate wheel
wait_popup "carplay_next ONLY_ONE"
[ "$(cat "$TMP/popups")" = "Switch Phone|Only one phone paired." ] || fail "ONLY_ONE popup: $(cat "$TMP/popups")"
[ ! -e "$TMP/iap2/cpaac.requi" ] || fail "ONLY_ONE must not write cpaac.requi"

# 3. NO_PHONE response
echo no_phone > "$TMP/http_mode"; : > "$TMP/popups"; rm -f "$TMP/iap2/cpaac.requi"
sk simulate map
wait_popup "carplay_next NO_PHONE"
[ "$(cat "$TMP/popups")" = "Switch Phone|No paired phones found." ] || fail "NO_PHONE popup: $(cat "$TMP/popups")"
[ ! -e "$TMP/iap2/cpaac.requi" ] || fail "NO_PHONE must not write cpaac.requi"

# 4. BUSY response
echo busy > "$TMP/http_mode"; : > "$TMP/popups"
sk simulate nav
wait_popup "carplay_next BUSY"
[ "$(cat "$TMP/popups")" = "Switch Phone|Phone switch already in progress." ] || fail "BUSY popup: $(cat "$TMP/popups")"

# 5. HTTP 404 fallback via vbtd ListNames + /switch?addr=
cat > "$TMP/vbtd_names" <<'EOF2'
method return time=1.0
   array [
      string "org.freedesktop.DBus"
      string "local.com.lge.vbtd.dev_aa_bb_cc_dd_ee_02"
      string "local.com.lge.vbtd.dev_aa_bb_cc_dd_ee_01"
   ]
EOF2
echo 'AA:BB:CC:DD:EE:01' > "$IONIQ_LAST_SWITCH_MAC"
echo 404 > "$TMP/http_mode"; : > "$TMP/popups"; : > "$TMP/http_reqs"; rm -f "$TMP/iap2/cpaac.requi"
sk simulate media
wait_popup "carplay_next 404 fallback"
[ "$(cat "$TMP/popups")" = "Switch Phone|Switching to AA:BB:CC:DD:EE:02..." ] || fail "404 fallback popup: $(cat "$TMP/popups")"
[ -f "$TMP/iap2/cpaac.requi" ] || fail "404 fallback must write cpaac.requi"
[ "$(cat "$IONIQ_LAST_SWITCH_MAC")" = "AA:BB:CC:DD:EE:02" ] || fail "404 fallback last_mac"
grep -qx '/switch?addr=AA%3ABB%3ACC%3ADD%3AEE%3A02' "$TMP/http_reqs" || fail "404 fallback reqs: $(cat "$TMP/http_reqs")"

# 6. Legacy HTTP 200 "NO" fallback (iap2bt < v1.2.99) wraps around 02 -> 01
echo legacy_no > "$TMP/http_mode"; : > "$TMP/popups"; : > "$TMP/http_reqs"; rm -f "$TMP/iap2/cpaac.requi"
sk simulate mode
wait_popup "carplay_next legacy NO fallback"
[ "$(cat "$TMP/popups")" = "Switch Phone|Switching to AA:BB:CC:DD:EE:01..." ] || fail "legacy NO fallback popup: $(cat "$TMP/popups")"
[ -f "$TMP/iap2/cpaac.requi" ] || fail "legacy NO fallback must write cpaac.requi"
[ "$(cat "$IONIQ_LAST_SWITCH_MAC")" = "AA:BB:CC:DD:EE:01" ] || fail "legacy NO fallback last_mac"
grep -qx '/switch?addr=AA%3ABB%3ACC%3ADD%3AEE%3A01' "$TMP/http_reqs" || fail "legacy NO fallback reqs: $(cat "$TMP/http_reqs")"

# 6b. Friendly Bluetooth Alias lookup via vbtd getAliasAttribute when /switch-next echoes raw MAC or 404 (#121)
printf "Jargen's iPhone" > "$TMP/vbtd_alias"
echo ok_mac_only > "$TMP/http_mode"; : > "$TMP/popups"
sk simulate panel
wait_popup "carplay_next OK raw MAC -> getAliasAttribute"
[ "$(cat "$TMP/popups")" = "Switch Phone|Switching to Jargen's iPhone..." ] || fail "alias OK popup: $(cat "$TMP/popups")"
echo 404 > "$TMP/http_mode"; : > "$TMP/popups"
sk simulate media
wait_popup "carplay_next 404 -> getAliasAttribute"
[ "$(cat "$TMP/popups")" = "Switch Phone|Switching to Jargen's iPhone..." ] || fail "alias 404 popup: $(cat "$TMP/popups")"
rm -f "$TMP/vbtd_alias"

# 7. Native ioniqappd --http-get client (ERIS / clean-USB installs with no wget, curl, or sinon-busybox, #121)
CC_BIN=$(command -v cc 2>/dev/null || command -v gcc 2>/dev/null || echo "")
if [ -n "$CC_BIN" ]; then
    "$CC_BIN" -O2 -Wall -Wextra "$ROOT/backend/ioniqappd.c" -o "$TMP/host_ioniqappd" || fail "compile host ioniqappd"

    # Direct --http-get checks: 200 -> rc 0 + body, 404 -> rc 44, non-loopback -> rc 1
    echo ok > "$TMP/http_mode"
    BODY=$("$TMP/host_ioniqappd" --http-get "http://127.0.0.1:$HTTP_PORT/switch-next") || fail "ioniqappd --http-get 200 failed"
    [ "$BODY" = "$(printf "OK\tAA:BB:CC:DD:EE:02\tJane's iPhone")" ] || fail "ioniqappd --http-get body: $BODY"

    echo 404 > "$TMP/http_mode"
    RC404=0
    "$TMP/host_ioniqappd" --http-get "http://127.0.0.1:$HTTP_PORT/switch-next" >/dev/null || RC404=$?
    [ "$RC404" = "44" ] || fail "ioniqappd --http-get 404 expected rc 44, got $RC404"

    RCEXT=0
    "$TMP/host_ioniqappd" --http-get "http://1.2.3.4:80/" >/dev/null 2>&1 || RCEXT=$?
    [ "$RCEXT" = "1" ] || fail "ioniqappd --http-get non-loopback expected rc 1, got $RCEXT"

    # Wrap host_ioniqappd so we prove ioniq-starkey.sh routes through --http-get (and not host wget/curl)
    cat > "$TMP/wrap_ioniqappd" <<EOF2
#!/bin/sh
echo "APPD \$*" >> "$TMP/appd_calls"
exec "$TMP/host_ioniqappd" "\$@"
EOF2
    chmod 755 "$TMP/wrap_ioniqappd"

    echo ok > "$TMP/http_mode"; : > "$TMP/popups"; : > "$TMP/appd_calls"; rm -f "$TMP/iap2/cpaac.requi"
    ( export IONIQ_WGET="" IONIQ_HTTP_BIN="$TMP/wrap_ioniqappd"; sk simulate panel )
    wait_popup "carplay_next ioniqappd OK"
    [ "$(cat "$TMP/popups")" = "Switch Phone|Switching to Jane's iPhone..." ] || fail "ioniqappd OK popup: $(cat "$TMP/popups")"
    grep -q "^APPD --http-get http://127.0.0.1:$HTTP_PORT/switch-next$" "$TMP/appd_calls" || fail "ioniqappd was not called for OK"

    echo 'AA:BB:CC:DD:EE:01' > "$IONIQ_LAST_SWITCH_MAC"
    echo 404 > "$TMP/http_mode"; : > "$TMP/popups"; : > "$TMP/appd_calls"; rm -f "$TMP/iap2/cpaac.requi"
    ( export IONIQ_WGET="" IONIQ_HTTP_BIN="$TMP/wrap_ioniqappd"; sk simulate media )
    wait_popup "carplay_next ioniqappd 404 fallback"
    [ "$(cat "$TMP/popups")" = "Switch Phone|Switching to AA:BB:CC:DD:EE:02..." ] || fail "ioniqappd 404 popup: $(cat "$TMP/popups")"
    grep -q "^APPD --http-get http://127.0.0.1:$HTTP_PORT/switch?addr=AA%3ABB%3ACC%3ADD%3AEE%3A02$" "$TMP/appd_calls" || fail "ioniqappd was not called for 404 fallback"

    # Also verify ioniqapp-ctl.sh loopback_http_get works through ioniqappd --http-get
    echo ok > "$TMP/http_mode"; : > "$TMP/appd_calls"
    sed '/^case "\$ACTION" in$/,$d' "$ROOT/backend/ioniqapp-ctl.sh" > "$BASE/bin/ctl_funcs.sh"
    CTL_BODY=$(IONIQAPP_BASE="$BASE" IONIQAPP_RUNDIR="$TMP/run" IONIQ_HTTP_BIN="$TMP/wrap_ioniqappd" \
        sh -c '. "$0"; loopback_http_get "http://127.0.0.1:'"$HTTP_PORT"'/switch-next" 3' "$BASE/bin/ctl_funcs.sh") || fail "ctl loopback_http_get failed"
    [ "$CTL_BODY" = "$(printf "OK\tAA:BB:CC:DD:EE:02\tJane's iPhone")" ] || fail "ctl loopback_http_get body: $CTL_BODY"
    grep -q "^APPD --http-get http://127.0.0.1:$HTTP_PORT/switch-next$" "$TMP/appd_calls" || fail "ctl did not use ioniqappd --http-get"
fi

# 8. Bridge offline (mock server stopped)
kill "$HTTP_PID" 2>/dev/null || true
wait "$HTTP_PID" 2>/dev/null || true
HTTP_PID=""
if [ -x "$TMP/host_ioniqappd" ]; then
    RCOFF=0
    "$TMP/host_ioniqappd" --http-get "http://127.0.0.1:$HTTP_PORT/switch-next" >/dev/null || RCOFF=$?
    [ "$RCOFF" = "1" ] || fail "ioniqappd --http-get closed port expected rc 1, got $RCOFF"
fi
: > "$TMP/popups"; rm -f "$TMP/iap2/cpaac.requi"
sk simulate panel
wait_popup "carplay_next offline"
[ "$(cat "$TMP/popups")" = "Switch Phone|Wireless bridge is not running." ] || fail "offline popup: $(cat "$TMP/popups")"
[ ! -e "$TMP/iap2/cpaac.requi" ] || fail "offline must not write cpaac.requi"

sk off; sk wheel off; sk map off; sk nav off; sk media off; sk mode off

echo "starkey.sh: ALL PASS"
