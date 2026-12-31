#!/bin/sh
# "Delete all" on the Logs page: every log of IONIQ Tools and addioCable goes, everything else stays.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TMP=$(mktemp -d); W=""
trap '[ -z "$W" ] || kill $W 2>/dev/null || true; rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
has() { case "$1" in *"$2"*) ;; *) fail "$3: $1" ;; esac; }
B="$TMP/base"; OM="$TMP/om"; R="$TMP/run"
mkdir -p "$B/bin" "$B/logs/can" "$R" "$TMP/tmp" "$OM/iap2" "$OM/audio"
cp "$ROOT/backend/"*.sh "$ROOT/backend/"lang_*.txt "$B/bin/"
for f in ioniqapp-ctl.sh ioniq-canlog.sh; do
    sed "s#/rw_data/om#$OM#g; s#/tmp/ioniqapp#$TMP/tmp/ioniqapp#g; s#/tmp/\*\.log)#$TMP/tmp/*.log)#; s#^RUNDIR=/run/ioniqapp#RUNDIR=$R#" "$ROOT/backend/$f" > "$B/bin/$f"
done
printf 'LANG=en\nLANG_MODE=en\nVEHICLE=other\n' > "$B/settings.conf"
export IONIQAPP_BASE="$B" IONIQAPP_RUNDIR="$R" IONIQAPP_MOCK=1 IONIQ_USB_EXPORT_LOCK="$TMP/lock"
clear() { IQ_ACTION=logs_clear /bin/sh "$B/bin/ioniqapp-ctl.sh" < /dev/null; }

GO="$B/logs/sli.log $B/logs/usb-run.log $B/logs/sli.log.tmp $B/logs/can/can-20261225-124152.txt $B/logs/can/can-20261225-124152-can1.txt
$B/logs/can/radio-20261228-100000.txt $B/logs/can/radio-interfaces.cache $OM/iap2bt.log $OM/iap2-bridge-boot.log $OM/flight-recorder.log $OM/mode-changes.log $OM/iap2-on.out
$OM/iap2-udp.pcap $OM/audio/cpaac-1.wav $OM/history/prev-1/iap2bt.log $OM/history/prev-1/last-session/cpaac.log $OM/history/prev-2/iap2-ap.log
$OM/flight-last-session/saved_at.txt"
STAY="$B/drives.csv $B/settings.conf $B/logs/autoheat.last $OM/iap2/mode.conf $OM/iap2/ap.psk $OM/ev-soc $OM/aa-precond $OM/audio/other.bin"
fill() { mkdir -p "$OM/history/prev-1/last-session" "$OM/history/prev-2" "$OM/flight-last-session"; for f in $GO $STAY; do [ -s "$f" ] || echo data > "$f"; done; echo x > "$TMP/tmp/ioniqapp.log"; }

# 1. All of ours, nothing else
fill
r=$(clear); has "$r" '"ok":true,"count":19,"kb":19,"message":"Deleted 19 logs (about 1 MB)."' "answer"
for f in $GO; do [ ! -e "$f" ] || fail "still there: $f"; done
for f in $STAY; do [ -s "$f" ] || fail "gone: $f"; done
[ ! -e "$OM/history/prev-1" ] && [ ! -e "$OM/flight-last-session" ] || fail "empty folders left"
[ -d "$B/logs/can" ] || fail "the folder for recordings is gone"
[ "$(wc -l < "$TMP/tmp/ioniqapp.log")" -eq 1 ] || fail "ioniqapp.log not emptied"
has "$(clear)" '"ok":true' "nothing to delete"

# 2. A CAN recording that is running stays, older ones go
fill
cur="$B/logs/can/can-20261229-120000.txt"; echo a > "$cur"; echo a > "${cur%.txt}-can1.txt"
( exec sh -c 'while :; do sleep 1; done' ioniq-canlog ) & W=$!
echo "$W" > "$R/canlog.pid"; echo "$cur" > "$R/canlog.cur"
if [ -r "/proc/$W/cmdline" ]; then
    has "$(clear)" 'The recording that is running was kept.' "running recording"
    [ -s "$cur" ] && [ -s "${cur%.txt}-can1.txt" ] || fail "the running recording was deleted"
    [ ! -e "$B/logs/can/can-20261225-124152.txt" ] || fail "an old recording was kept"

    # 3. A log that a program has open is emptied, and what the program writes next is in it
    echo old > "$OM/iap2bt.log"
    ( exec sh -c 'while [ ! -e "$1" ]; do sleep 1; done; echo new; sleep 30' _ "$TMP/go" >> "$OM/iap2bt.log" ) & W="$W $!"
    sleep 1; clear > /dev/null
    [ -e "$OM/iap2bt.log" ] && [ ! -s "$OM/iap2bt.log" ] || fail "an open log was not emptied"
    : > "$TMP/go"; sleep 2
    [ "$(cat "$OM/iap2bt.log")" = new ] || fail "the program writes into a deleted file"
fi
kill $W 2>/dev/null || true; wait 2>/dev/null || true; W=""; rm -f "$R"/canlog.*

# 4. Not while logs are exported; a lock that was left behind does not count
fill; mkdir "$TMP/lock"; echo $$ > "$TMP/lock/pid"
has "$(clear)" '"error":"busy"' "export is running"
[ -s "$B/logs/sli.log" ] || fail "deleted during an export"
( : ) & old=$!; wait "$old"; echo "$old" > "$TMP/lock/pid"
has "$(clear)" '"ok":true' "old lock"
[ ! -e "$B/logs/sli.log" ] || fail "not deleted after an old lock"
echo "logs-clear: ok"
