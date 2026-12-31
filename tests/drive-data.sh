#!/bin/sh
# Drive data (beta): (1) the decoder and the measurements, and that a wrong scale is noticed; (2) the switch: off by
# default, nothing runs and no file is left when it is off; (3) the file for addioCable; (4) fuel only on petrol cars;
# (5) the live answer of the daemon. Made-up frames, no car.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
command -v cc >/dev/null 2>&1 || { echo "drive-data.sh: skipped (no cc)"; exit 0; }
TMP=$(mktemp -d)
BASE="$TMP/base"; RUN="$TMP/run"
dd() { /bin/sh "$BASE/bin/ioniq-drivedata.sh" "$@" </dev/null; }
trap 'chmod 755 "$BASE" 2>/dev/null || true; dd stop 2>/dev/null || true; rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; cat "$RUN/drive-data" >&2 2>/dev/null || true; exit 1; }
eq() { [ "$1" = "$2" ] || fail "$3: expected '$2', got '$1'"; }
has() { case "$1" in *"$2"*) ;; *) fail "$3: $1" ;; esac; }
mkdir -p "$BASE/bin" "$RUN"

# 1. Decoder
cc -O1 "$ROOT/backend/ioniq-carinfo.c" -o "$BASE/bin/ioniq-carinfo" -lm
"$BASE/bin/ioniq-carinfo" --selftest >/dev/null || fail "self-test"
mkdir "$TMP/bad"; cp "$ROOT/backend/ioniq-carinfo.c" "$TMP/bad/"
for m in 's/lon \* 0\.01 /lon * 0.02 /' 's/lat \* 0\.01 /lat * 0.1 /' 's/yaw \* 0\.01 /yaw * 0.02 /' 's/\* 0\.03125/* 0.0625/' 's/raw \* 0\.0128/raw * 0.128/'; do
    sed "$m" "$ROOT/backend/ioniq-drivedata.h" > "$TMP/bad/ioniq-drivedata.h"
    ! cmp -s "$TMP/bad/ioniq-drivedata.h" "$ROOT/backend/ioniq-drivedata.h" || fail "nothing to change: $m"
    cc -O0 -w "$TMP/bad/ioniq-carinfo.c" -o "$TMP/bad/x" -lm
    if TMPDIR=$TMP "$TMP/bad/x" --selftest >/dev/null 2>&1; then fail "the self-test does not see $m"; fi
done

# 2. The switch
for f in ioniq-drivedata.sh ioniqapp-ctl.sh ioniq-lang.sh ioniq-vehicle.sh; do cp "$ROOT/backend/$f" "$BASE/bin/"; done
cp "$ROOT/backend/"lang_*.txt "$BASE/bin/"
unset IONIQAPP_MOCK
export IONIQAPP_BASE="$BASE" IONIQAPP_RUNDIR="$RUN" IONIQ_CARINFO_REPLAY="$TMP/frames"
api() { IQ_ACTION=$1 IQ_EXTRA=${2:-} /bin/sh "$BASE/bin/ioniqapp-ctl.sh" </dev/null 2>/dev/null; }
car() { printf 'LANG=en\nLANG_MODE=en\nVEHICLE=%s\n' "$1" > "$BASE/settings.conf"; echo "$2" > "$BASE/vehicle_et"; }
val() { sed -n "s/^$1=//p" "$RUN/drive-data" 2>/dev/null; }
wait_for() { i=0; while [ -z "$(val "$1")" ] && [ $i -lt 80 ]; do sleep 0.1; i=$((i + 1)); done; [ -n "$(val "$1")" ] || fail "$2: no $1"; }
state() { api status | sed -n 's/.*"drivedata":\({[^}]*}\).*/\1/p'; }
# 72 km/h, engine at 1104 rpm, fuel 100 raw = 4.6 l/h, sensor at 0.39 and 0.20 m/s2 beside zero
cat > "$TMP/frames" <<'E'
can1 316 05 16 40 11 16 14 48 7f
can1 386 00 09 00 49 00 89 00 c9
can1 220 13 c4 84 00 00 ff 0f 00
can1 2B0 00 00 00 07 00
can1 200 64 00 00 00 00 00
E
car other 0
dd start; eq "$(dd state)" stopped "off by default"; [ ! -e "$RUN/drive-data" ] || fail "a file while it is off"
eq "$(state)" '{"on":false,"running":false,"fuel":true,"price":""}' "status, off"
for bad in "" 1 ON 'on;id'; do has "$(api drivedata_set "$bad")" '"error":"invalid_mode"' "switch '$bad'"; done
for bad in "" 6.49 6.4:PLN 6,49:PLN 1234.00:PLN 6.49:pln '6.49:PLN;id' -1.00:EUR; do has "$(api drivedata_price "$bad")" '"error":"invalid_price"' "price '$bad'"; done
has "$(api drivedata_price 6.49:PLN)" '"ok":true,"price":"6.49:PLN"' "price"
has "$(api drivedata_set on)" '"ok":true,"drivedata":"on"' "on"
eq "$(dd state)" running "on"; p=$(cat "$RUN/drivedata.pid")
eq "$(state)" '{"on":true,"running":true,"fuel":true,"price":"6.49:PLN"}' "status, on"
grep -q '^VEHICLE=other$' "$BASE/settings.conf" || fail "the switch lost VEHICLE"
dd start; eq "$(cat "$RUN/drivedata.pid")" "$p" "a second start"

# 3. The file
wait_for ax "petrol car"
eq "$(val ax) $(val ay) $(val lh) $(val l100) $(val brakes) $(val accels) $(val cur)" "0.0 0.0 4.6 6.4 0 0 PLN" "values"
[ -n "$(val trip_l)" ] && [ -n "$(val trip_cost)" ] && [ -n "$(val aymax)" ] || fail "keys"
[ -z "$(val t100)" ] || fail "a time without a run"
if grep -vE '^(up|ax|ay|axmax|axmin|aymax|t100|t80120|lh|l100|trip_l|trip_cost|brakes|accels)=-?[0-9]+(\.[0-9]+)?$|^cur=[A-Z]{3}$' "$RUN/drive-data"; then fail "a line of another kind"; fi
case "$(ls -l "$RUN/drive-data")" in -rw-r--r--*) ;; *) fail "mode" ;; esac
u=$(val up); sleep 3; v=$(val up); [ "$v" -gt "$u" ] || fail "up stands still"
if [ -r /proc/uptime ]; then
    now=$(sed 's/ .*//; s/\.//' /proc/uptime); [ $((now - v)) -ge -20 ] && [ $((now - v)) -lt 400 ] || fail "up=$v, but it is $now"
fi
: > "$TMP/frames"; sleep 4
[ -z "$(val ax)$(val lh)" ] || fail "old values as if they were new"
[ -n "$(val trip_l)" ] || fail "the litres are gone"

# 5. The daemon hands it on, and nothing that is not a number
{ printf '#include <stdio.h>\n#include <stdlib.h>\n#include <string.h>\n'
  awk '/^static void drive_data_json\(/ { on = 1 } on { print } on && /^}/ { exit }' "$ROOT/backend/ioniqappd.c"
  printf 'int main(void) { char b[1024]; drive_data_json(b, sizeof(b)); puts(b); return 0; }\n'; } > "$TMP/j.c"
cc -Wall -Wextra "$TMP/j.c" -o "$TMP/j"
json() { IONIQAPP_DRIVE_FILE="$TMP/file" "$TMP/j"; }
eq "$(json)" '{"ok":true,"age":-1.0,"data":{}}' "no file"
printf 'ax=-1.2\nt100=5.6\ncur=PLN\nx"y=1\nay=1;2\nlh=\nl100=1.2.3\ncur=";a\nbrakes=2\ntrip_l=0.4' > "$TMP/file"
eq "$(json)" '{"ok":true,"age":-1.0,"data":{"ax":-1.20,"t100":5.60,"cur":"PLN","brakes":2.00}}' "damaged file"
i=0; while [ $i -lt 200 ]; do i=$((i + 1)); echo "key$i=1"; done > "$TMP/file"
case "$(json)" in *'}}') ;; *) fail "long file" ;; esac
for r in live set price; do grep -q "\"/api/drive-data/$r\"" "$ROOT/backend/ioniqappd.c" || fail "no route $r"; done

# 2. Off again: the process and the file are gone
has "$(api drivedata_set off)" '"ok":true,"drivedata":"off"' "off"
eq "$(dd state)" stopped "off"; [ ! -e "$RUN/drive-data" ] || fail "the file stays"
if kill -0 "$p" 2>/dev/null; then fail "the reader still runs"; fi
if [ "$(id -u)" != 0 ]; then
    chmod 555 "$BASE"
    has "$(api drivedata_set on)" '"error":"save_failed"' "switch, storage not writable"
    has "$(api drivedata_price 7.00:EUR)" '"error":"save_failed"' "price, storage not writable"
    chmod 755 "$BASE"
    eq "$(dd state)" stopped "not saved, but it runs"
fi

# 4. Fuel: only where the car says petrol, not on an electric car, a hybrid, or one that has not said anything
for c in 'ev 8' 'auto 8' 'other 8' 'other 16' 'auto 24' 'auto x'; do
    printf 'can1 316 05 16 40 11 16 14 48 7f\ncan1 386 00 09 00 49 00 89 00 c9\ncan1 220 13 c4 84 00 00 ff 0f 00\ncan1 200 64 00 00 00 00 00\n' > "$TMP/frames"
    car "${c% *}" "${c#* }"; echo DRIVE_DATA=on >> "$BASE/settings.conf"; echo FUEL_PRICE=6.49:PLN >> "$BASE/settings.conf"
    dd restart; wait_for ax "car $c"
    [ -z "$(val lh)$(val l100)$(val trip_l)$(val trip_cost)$(val cur)" ] || fail "fuel on car $c"
    has "$(state)" '"on":true,"running":true,"fuel":false' "status of car $c"
done
# Killed: the next stop still clears the file
kill -9 "$(cat "$RUN/drivedata.pid")"; sleep 0.3; [ -e "$RUN/drive-data" ] || fail "test"
dd stop; [ ! -e "$RUN/drive-data" ] || fail "the file of a killed reader stays"

# Started and stopped with the rest
grep -q 'ioniq-drivedata.sh" stop' "$ROOT/systemd/ioniqapp-boot.sh" || fail "boot script: stop"     # its start: tests/boot-guard.sh
echo "drive-data: ok"
