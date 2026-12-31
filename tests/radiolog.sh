#!/bin/sh
# tests/radiolog.sh - the radio recording: start, stop, end by itself, the CAN logger beside it, export name.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'touch "$tmp/run/radiolog.stop" 2>/dev/null; sleep 1; rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*"; exit 1; }
mkdir -p "$tmp/base/bin" "$tmp/base/logs" "$tmp/run" "$tmp/fake" "$tmp/proc/77"
cp backend/*.sh backend/lang_*.txt "$tmp/base/bin/"
echo AppEURadio > "$tmp/proc/77/comm"
cat > "$tmp/fake/dbus-monitor" <<'E'
#!/bin/sh
echo "$*" >> "$FAKE/monitors"
echo "method call sender=:1.7 -> dest=:1.4 path=/Radio; interface=com.lge.car.micom.radio; member=SetRadioBandFreqChange"
echo "   array of bytes [ 10 00 23 32 03 10 01 ]"
i=0; while [ $i -lt 2000 ]; do i=$((i + 1)); echo "signal sender=:1.4 path=/Radio; interface=com.lge.car.micom.radio; member=NotifyStationListUpdate"; echo "   list $i"; done
exec sleep 60
E
cat > "$tmp/fake/dbus-send" <<'E'
#!/bin/sh
case "$*" in
    *ListNames*) printf '   string "org.genivi.audiomanager"\n   string ":1.7"\n' ;;
    *ProcessID*:1.7*) echo "   uint32 77" ;;
    *Introspect*) printf '<node>\n <interface name="test.radio">\n  <method name="PlayDab">\n </interface>\n</node>\n' ;;
esac
E
cat > "$tmp/base/bin/ioniq-canlog.sh" <<'E'
#!/bin/sh
echo "$1" >> "$FAKE/can"
case "$1" in state) cat "$FAKE/canstate" ;; on) echo on > "$FAKE/canstate"; echo started:x ;; off) echo off > "$FAKE/canstate" ;; esac
E
chmod +x "$tmp"/fake/* "$tmp"/base/bin/*.sh
# the PATH of the script begins with the system's folders, where a real dbus-monitor may be
sed -i.bak 's|^PATH=/usr/sbin|PATH=$FAKE/fake:/usr/sbin|' "$tmp/base/bin/ioniq-radiolog.sh"
FAKE=$tmp; export FAKE
unset IONIQAPP_MOCK
export IONIQAPP_BASE="$tmp/base" IONIQAPP_RUNDIR="$tmp/run" IONIQAPP_PROC="$tmp/proc" DBUS_SESSION_BUS_ADDRESS=test
rl() { sh "$tmp/base/bin/ioniq-radiolog.sh" "$@"; }
known() { p=$(cat "$tmp/run/radiolog.pid"); mkdir -p "$tmp/proc/$p"; echo ioniq-radiolog > "$tmp/proc/$p/cmdline"; }

echo off > "$tmp/canstate"; [ "$(rl state)" = off ] || fail "state at first"
case "$(rl on)" in started:radio-*.txt) ;; *) fail "start" ;; esac
known; [ "$(rl state)" = on ] && [ "$(rl on)" = already_on ] || fail "is not running"
[ "$(cat "$tmp/canstate")" = on ] || fail "the CAN logger was not started"
sleep 3; [ "$(rl off)" = stopped ] && [ "$(rl state)" = off ] || fail "stop"
f=$(cat "$tmp/run/radiolog.cur"); case "$f" in "$tmp/base/logs/can/radio-"*) ;; *) fail "place: $f" ;; esac
for w in 'member=SetRadioBandFreqChange' '10 00 23 32 03 10 01' '=== radio app on system: :1.7' 'method name="PlayDab"' '# stopped '; do
    grep -q -- "$w" "$f" || fail "not in the recording: $w"
done
n=$(grep -c '^   list ' "$f"); [ "$n" -gt 900 ] && [ "$n" -lt 1100 ] || fail "station list: $n of 4000"
# no message is cut by the other bus
! grep -v '^#\|^===\|^---\|^ \|^system \|^session ' "$f" || fail "cut messages"
! grep -q '.=== \|. list .*[a-z]\|.signal .*signal ' "$f" || fail "two messages in one line"
grep -q "sender=':1.7'" "$tmp/monitors" && [ "$(wc -l < "$tmp/monitors")" -eq 2 ] || fail "monitors: $(cat "$tmp/monitors")"
[ "$(cat "$tmp/canstate")" = off ] || fail "the CAN logger goes on"
[ ! -e "$tmp/run/radiolog.pid" ] && [ ! -e "$tmp/run/radiolog.stop" ] || fail "left behind"

# a CAN logger that was on already stays on; the recording ends by itself
echo on > "$tmp/canstate"; sleep 1
# exported: ash 1.23.2 does not pass on a variable in front of a function
export IONIQAPP_RADIOLOG_SECS=2; rl on > /dev/null; unset IONIQAPP_RADIOLOG_SECS; known
n=0; while [ "$(rl state)" = on ] && [ "$n" -lt 30 ]; do sleep 1; n=$((n + 1)); done
[ "$(rl state)" = off ] && grep -q '^# stopped' "$(cat "$tmp/run/radiolog.cur")" || fail "does not end by itself"
[ "$(cat "$tmp/canstate")" = on ] || fail "stopped the driver's CAN logger"

# the automatic report: the whole newest recording, and the CAN capture is not mixed up with it
mkdir -p "$tmp/usb" "$tmp/x"; echo "10:00:00  RX   0x2FC  00" > "$tmp/base/logs/can/can-20260101-000000.txt"
f=$tmp/base/logs/can/radio-29990101-000000.txt
cp backend/collect_logs.sh "$tmp/base/bin/collect_logs.sh"
awk 'BEGIN { for (i = 0; i < 20000; i++) print "system    int32 " i }' > "$f"
COLLECT_NO_POPUP=1 COLLECT_RW_IQ="$tmp/base" COLLECT_TMP_DIR="$tmp" sh "$tmp/base/bin/collect_logs.sh" "$tmp/usb" > "$tmp/out" 2>&1 || fail "report: $(tail -3 "$tmp/out")"
tar xzf "$tmp/usb/ioniqApp-logs.tar.gz" -C "$tmp/x"
cmp -s "$f" "$tmp/x/logs/radio-recording.log" || fail "the recording is not whole in the report"
grep -q '0x2FC' "$tmp/x/logs/radio-can.log" || fail "no CAN capture beside the recording"
grep -q 'method name="PlayDab"' "$tmp/x/logs/radio-interfaces.log" && grep -q '=== paths in the radio app' "$tmp/x/logs/radio-interfaces.log" || fail "what the radio offers is missing"
touch -t 202001010000 "$tmp/base/logs/can"/radio-*.txt; rm -rf "$tmp/x"; mkdir "$tmp/x"
COLLECT_NO_POPUP=1 COLLECT_RW_IQ="$tmp/base" COLLECT_TMP_DIR="$tmp" sh "$tmp/base/bin/collect_logs.sh" "$tmp/usb" > "$tmp/out" 2>&1 || fail "second report"
tar xzf "$tmp/usb/ioniqApp-logs.tar.gz" -C "$tmp/x"
[ ! -e "$tmp/x/logs/radio-recording.log" ] || fail "an old recording goes into every report"
[ ! -e "$tmp/x/logs/radio-interfaces.log" ] || fail "the radio is described although nobody uses it"
grep -q '0x2FC' "$tmp/x/logs/latest-can-capture-tail.log" || fail "the CAN capture is missing in the report"
# with the radio in CarPlay on: the description also without a recording, with the tables of the logo database
mkdir -p "$tmp/om/iap2" "$tmp/logodb"; echo all > "$tmp/om/iap2/vs_radio"; rm -rf "$tmp/x"; mkdir "$tmp/x"
{ printf 'SQLite format 3\0\020\0'; head -c 3000 /dev/zero; printf 'CREATE TABLE logos (pi INTEGER, png BLOB)\001\002'; } > "$tmp/logodb/made-up.db"
IONIQAPP_LOGODB="$tmp/logodb" COLLECT_NO_POPUP=1 COLLECT_RW_OM="$tmp/om" COLLECT_RW_IQ="$tmp/base" COLLECT_TMP_DIR="$tmp" sh "$tmp/base/bin/collect_logs.sh" "$tmp/usb" > "$tmp/out" 2>&1 || fail "third report"
tar xzf "$tmp/usb/ioniqApp-logs.tar.gz" -C "$tmp/x"
[ ! -e "$tmp/x/logs/radio-recording.log" ] || fail "the old recording came back"
grep -q '^SQLite format 3' "$tmp/x/logs/radio-interfaces.log" && grep -q 'CREATE TABLE logos (pi INTEGER, png BLOB)' "$tmp/x/logs/radio-interfaces.log" || fail "the logo database is not described"
echo "radiolog: ok"
