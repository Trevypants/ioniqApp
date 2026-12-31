#!/bin/sh
# tests/evpanel.sh - Regression tests for Split-Screen EV Panel (#55 fast visible updates,
# #56 preserving graph history across >40 s off-screen keeper restarts, and clean stop reset).
set -eu

REPO=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TMP=$(mktemp -d)
BOX_PID=""

cleanup() {
    if [ -n "$BOX_PID" ]; then
        kill "$BOX_PID" 2>/dev/null || true
    fi
    if [ -f "$TMP/evstats/pid" ]; then
        _kp=$(cat "$TMP/evstats/pid" 2>/dev/null || true)
        [ -n "$_kp" ] && { kill -TERM "-$_kp" 2>/dev/null || kill "$_kp" 2>/dev/null || true; }
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

export IONIQAPP_BASE="$TMP/base"
export IONIQAPP_DLTDIR="$TMP/dlt"
export IONIQ_EVSTATS_TMP="$TMP/evstats"
export IONIQ_PANELBOX="$TMP/box"
export IONIQAPP_BRIDGE_RUN="$TMP/bridge"
mkdir -p "$IONIQAPP_BASE" "$IONIQAPP_DLTDIR" "$IONIQ_EVSTATS_TMP" "$IONIQ_PANELBOX" "$IONIQAPP_BRIDGE_RUN"

# Minimal synthetic DLT trace producing soc=, kw=, ph=, kh= through the real digest pipeline
NOW_STAMP=$(date +%Y%m%d_%H%M%S)
cat > "$IONIQAPP_DLTDIR/dlt_offlinetrace.${NOW_STAMP}.dlt" <<'EOF'
debugCANFrame CAN ID: 0x2fc, Data: 00 00 18 00 00 00 00 a0
debugCANFrame CAN ID: 0x25c, Data: 00 00 00 00 e8 03 00 00
debugCANFrame CAN ID: 0x227, Data: 00 0a 00 00 00 00 00 00
debugCANFrame CAN ID: 0x253, Data: 00 00 00 00 00 0f 00 00
debugCANFrame CAN ID: 0x25c, Data: 00 00 00 00 b6 03 00 00
debugCANFrame CAN ID: 0x227, Data: 00 14 00 00 00 00 00 00
debugCANFrame CAN ID: 0x253, Data: 00 00 00 00 00 12 00 00
EOF

EV="$REPO/backend/ioniq-evpanel.sh"

# 1. Verify `once` produces real telemetry + power history (ph=)
ONCE_OUT=$(sh "$EV" once)
case "$ONCE_OUT" in
    *"soc=80"*) ;;
    *) fail "once did not decode soc=80: $ONCE_OUT" ;;
esac
case "$ONCE_OUT" in
    *"ph="*) ;;
    *) fail "once did not emit ph= graph series: $ONCE_OUT" ;;
esac

# While charging the last bar is the measured power into the battery, not the average of the energy counter
CHG_DLT="$TMP/dlt-chg"; mkdir -p "$CHG_DLT" "$TMP/evstats-chg"
printf 'debugCANFrame CAN ID: 0x5ae, Data: 00 20 00 00 00 00 00 00\ndebugCANFrame CAN ID: 0x2fc, Data: 00 00 10 00 00 00 00 8c\n' \
    > "$CHG_DLT/dlt_offlinetrace.${NOW_STAMP}.dlt"
last_bar() {
    printf '%s\nckw=69 ev=755.0 ea=91.0 pnet=64.2\n' "$1" > "$TMP/evstats-chg/evchg.cache"
    IONIQAPP_DLTDIR="$CHG_DLT" IONIQ_EVSTATS_TMP="$TMP/evstats-chg" sh "$EV" once | sed -n 's/.* ph=\([^ ]*\).*/\1/p' | sed 's/.*,//'
}
[ "$(last_bar "$(date +%s)")" = "-64.2" ] || fail "charging bar is not the power into the battery: $(last_bar "$(date +%s)")"
rm -rf "$TMP/evstats-chg"; mkdir -p "$TMP/evstats-chg"
[ "$(last_bar "$(($(date +%s) - 60))")" = "-" ] || fail "an old measured power was used for the bar"

# 2. Issue #55: `box` writes initial line with slow mode (no $FAST), then visible poll (`see.png`)
#    writes in fast mode ($FAST created) so keeper switches to the 3 s update cadence.
sh "$EV" box >/dev/null 2>&1 &
BOX_PID=$!

_w=0
while [ ! -s "$IONIQ_PANELBOX/line" ] && [ "$_w" -lt 40 ]; do
    sleep 0.1 2>/dev/null || sleep 1
    _w=$((_w + 1))
done
[ -s "$IONIQ_PANELBOX/line" ] || fail "box did not write initial line"
[ ! -f "$IONIQ_EVSTATS_TMP/fast" ] || fail "initial hidden box line should stay slow (must not create \$FAST)"

# Simulate widget becoming visible (IoniqSplitPanel.qml writing see.png)
printf 'PNG' > "$IONIQ_PANELBOX/see.png"
_w=0
while [ ! -f "$IONIQ_EVSTATS_TMP/fast" ] && [ "$_w" -lt 40 ]; do
    sleep 0.1 2>/dev/null || sleep 1
    _w=$((_w + 1))
done
[ -f "$IONIQ_EVSTATS_TMP/fast" ] || fail "visible see.png poll did not create \$FAST for 3 s keeper cadence (#55)"

# Stop box and reset so step 3 starts keeper in fast mode cleanly (no 10 s slow sleep)
kill "$BOX_PID" 2>/dev/null || true
wait "$BOX_PID" 2>/dev/null || true
BOX_PID=""
sh "$EV" stop
[ ! -e "$IONIQ_EVSTATS_TMP/state" ] || fail "stop did not clear state"
[ ! -e "$IONIQ_EVSTATS_TMP/line" ] || fail "stop did not clear line"

# 3. Issue #56: start keeper via fast `get`, let it settle to scan=0 with ph=,
#    simulate keeper exiting after >40 s off-screen, then verify returning (`get`)
#    preserves $OUT (ph= intact, NO scan=1 wipe) while respawning keeper.
COLD_LINE=$(sh "$EV" get)
case "$COLD_LINE" in
    *"scan=1"*|*"ph="*) ;;
    *) fail "unexpected cold start output: $COLD_LINE" ;;
esac

_w=0
while [ "$_w" -lt 100 ]; do
    if [ -s "$IONIQ_EVSTATS_TMP/state" ] && [ -s "$IONIQ_EVSTATS_TMP/line" ] && grep -q 'scan=0' "$IONIQ_EVSTATS_TMP/line" && grep -q 'ph=' "$IONIQ_EVSTATS_TMP/line"; then
        break
    fi
    sleep 0.1 2>/dev/null || sleep 1
    _w=$((_w + 1))
done
[ -s "$IONIQ_EVSTATS_TMP/state" ] || fail "keeper did not write state file"
[ -s "$IONIQ_EVSTATS_TMP/line" ] || fail "keeper did not write line file"
grep -q 'scan=0' "$IONIQ_EVSTATS_TMP/line" || fail "keeper did not settle to scan=0"
grep -q 'ph=' "$IONIQ_EVSTATS_TMP/line" || fail "keeper line missing ph= before idle exit"

OLD_PID=$(cat "$IONIQ_EVSTATS_TMP/pid" 2>/dev/null || true)
if [ -n "$OLD_PID" ]; then
    kill "$OLD_PID" 2>/dev/null || true
    sleep 0.2 2>/dev/null || sleep 1
fi
rm -f "$IONIQ_EVSTATS_TMP/pid"

RETURN_LINE=$(sh "$EV" get)
case "$RETURN_LINE" in
    *"scan=1"*) fail "returning after keeper exit emitted scan=1 wipe (#56): $RETURN_LINE" ;;
esac
case "$RETURN_LINE" in
    *"ph="*) ;;
    *) fail "returning after keeper exit lost ph= graph data (#56): $RETURN_LINE" ;;
esac
[ -s "$IONIQ_EVSTATS_TMP/pid" ] || fail "get did not respawn keeper after idle exit"

# 4. Clean stop so background keeper exits before next sub-tests
sh "$EV" stop
[ ! -e "$IONIQ_EVSTATS_TMP/state" ] || fail "stop did not clear state"
[ ! -e "$IONIQ_EVSTATS_TMP/line" ] || fail "stop did not clear line"

# 5. Issue #60: dbus-send mock verifies requestSetPowerConsumpTimer boolean:true on visible,
#    periodic refresh while visible, and boolean:false after idle hide.
DBUS_LOG="$TMP/dbus.log"
cat > "$TMP/mock-dbus-send" <<EOF
#!/bin/sh
printf '%s | %s\n' "\${DBUS_SESSION_BUS_ADDRESS:-}" "\$*" >> "$DBUS_LOG"
EOF
chmod 755 "$TMP/mock-dbus-send"
printf 'export DBUS_SESSION_BUS_ADDRESS="unix:path=/tmp/test-appmgr-bus"\n' > "$TMP/session.env"

IONIQAPP_DBUS_SEND="$TMP/mock-dbus-send" \
IONIQAPP_DBUS_ENV="$TMP/session.env" \
IONIQ_EVPANEL_REFRESH_POLLS=2 \
IONIQ_EVPANEL_IDLE_TICKS=2 \
sh "$EV" box >/dev/null 2>&1 &
BOX_PID=$!

_w=0
while [ ! -s "$IONIQ_PANELBOX/line" ] && [ "$_w" -lt 40 ]; do
    sleep 0.1 2>/dev/null || sleep 1
    _w=$((_w + 1))
done
[ -s "$IONIQ_PANELBOX/line" ] || fail "mock dbus box did not start"

# Trigger 3 visible polls (poll 1 -> initial true, poll 2 -> _polls=1, poll 3 -> _polls=2 -> refresh true)
for _p in 1 2 3; do
    printf 'PNG' > "$IONIQ_PANELBOX/see.png"
    _w=0
    while [ -e "$IONIQ_PANELBOX/see.png" ] && [ "$_w" -lt 40 ]; do
        sleep 0.1 2>/dev/null || sleep 1
        _w=$((_w + 1))
    done
done
# Wait for idle hide (2 ticks -> boolean:false)
_w=0
while [ "$_w" -lt 60 ]; do
    if grep -q 'boolean:false' "$DBUS_LOG" 2>/dev/null; then
        break
    fi
    sleep 0.1 2>/dev/null || sleep 1
    _w=$((_w + 1))
done

kill "$BOX_PID" 2>/dev/null || true
wait "$BOX_PID" 2>/dev/null || true
BOX_PID=""
sh "$EV" stop

TRUE_CNT=$(grep -c 'unix:path=/tmp/test-appmgr-bus | --session --type=signal /PhevInterface com\.lge\.hkmc\.avn\.appfunc\.appphev\.phevinterface\.requestSetPowerConsumpTimer boolean:true' "$DBUS_LOG" 2>/dev/null || echo 0)
FALSE_CNT=$(grep -c 'unix:path=/tmp/test-appmgr-bus | --session --type=signal /PhevInterface com\.lge\.hkmc\.avn\.appfunc\.appphev\.phevinterface\.requestSetPowerConsumpTimer boolean:false' "$DBUS_LOG" 2>/dev/null || echo 0)
[ "$TRUE_CNT" -ge 2 ] || fail "expected >=2 boolean:true signals (initial + refresh), got $TRUE_CNT ($(cat "$DBUS_LOG" 2>/dev/null || true))"
[ "$FALSE_CNT" -ge 1 ] || fail "expected >=1 boolean:false signal on idle hide, got $FALSE_CNT ($(cat "$DBUS_LOG" 2>/dev/null || true))"

# 6. Issue #60: kwage= emitted + IONIQ 6 257-only (0x09425502) electronics Wh integration when
#    258 (0x09425503) is absent, vs exact 258 (no double-counting) when 258 IS present.
rm -rf "$IONIQAPP_DLTDIR"/* "$IONIQ_EVSTATS_TMP"/*
# 6a. 257-only (IONIQ 6 can0): two DLT files 60 s apart with elw=600 W (0x3c * 10) -> ~10 Wh integrated
cat > "$IONIQAPP_DLTDIR/dlt_offlinetrace.20261227_100000.dlt" <<'EOF'
debugCANFrame CAN ID: 0x9425003, Data: 00 00 00 ed 00 14 00 00
debugCANFrame CAN ID: 0x9425502, Data: 00 00 00 3c 00 00 00 00
debugCANFrame CAN ID: 0x9425502, Data: 00 00 00 3c 00 00 00 00
debugCANFrame CAN ID: 0x9425502, Data: 00 00 00 3c 00 00 00 00
debugCANFrame CAN ID: 0x9425502, Data: 00 00 00 3c 00 00 00 00
EOF
cat > "$IONIQAPP_DLTDIR/dlt_offlinetrace.20261227_100100.dlt" <<'EOF'
debugCANFrame CAN ID: 0x9425502, Data: 00 00 00 3c 00 00 00 00
EOF
OUT_257=$(sh "$EV" once)
case "$OUT_257" in
    *"kwage="*) ;;
    *) fail "once did not emit kwage= (#60): $OUT_257" ;;
esac
EL_257=$(printf '%s\n' "$OUT_257" | sed -n 's/.* el=\([0-9]*\).*/\1/p')
[ -n "$EL_257" ] && [ "$EL_257" -ge 5 ] && [ "$EL_257" -le 15 ] || fail "expected integrated el=5..15 Wh from 257-only trace, got '${EL_257:-empty}' ($OUT_257)"

# 6b. When 258 (0x09425503) IS present (e.g. b[1]=0x0a -> 100 Wh), 257 must NOT double-count
cat > "$IONIQAPP_DLTDIR/dlt_offlinetrace.20261227_100000.dlt" <<'EOF'
debugCANFrame CAN ID: 0x9425503, Data: 0a 00 00 00 00 00 00 00
debugCANFrame CAN ID: 0x9425502, Data: 00 00 00 3c 00 00 00 00
debugCANFrame CAN ID: 0x9425502, Data: 00 00 00 3c 00 00 00 00
EOF
cat > "$IONIQAPP_DLTDIR/dlt_offlinetrace.20261227_100100.dlt" <<'EOF'
debugCANFrame CAN ID: 0x9425502, Data: 00 00 00 3c 00 00 00 00
debugCANFrame CAN ID: 0x9425503, Data: 0a 00 00 00 00 00 00 00
EOF
OUT_258=$(sh "$EV" once)
EL_258=$(printf '%s\n' "$OUT_258" | sed -n 's/.* el=\([0-9]*\).*/\1/p')
[ "$EL_258" = "100" ] || fail "expected exact el=100 Wh with 258 present (no double-count), got '${EL_258:-empty}' ($OUT_258)"

sh "$EV" stop

# 7. Issue #132: 2D M-CAN (Kona Electric OS_E_PE / Inster) decoding & 3D E-GMP collision safety.
# 7a. 2D Kona EV trace: 0x55D (soc), 0x56A (range=350, more=14, elw=350, acnw2d=0, qmin=45),
#     0x56B (ptcw2d=940 W / 0.94 kW), 0x57D (kw=+42 kW), 0x57E (bheat2d=1500 W), 0x135 (bcomp2d=0),
#     0x5AE (st/chg=0), 0x1DF (ot=12), 0x19F (b12=84)
rm -rf "$IONIQAPP_DLTDIR"/* "$IONIQ_EVSTATS_TMP"/*
cat > "$IONIQAPP_DLTDIR/dlt_offlinetrace.${NOW_STAMP}.dlt" <<'EOF'
debugCANFrame CAN ID: 0x55d, Data: 00 00 00 00 00 00 96 00
debugCANFrame CAN ID: 0x56a, Data: 23 00 0e 00 2d 00 01 5e
debugCANFrame CAN ID: 0x56b, Data: 00 00 00 00 00 00 5e 00
debugCANFrame CAN ID: 0x57d, Data: 00 00 00 00 00 01 50 00
debugCANFrame CAN ID: 0x57e, Data: 00 00 00 00 00 00 96 00
debugCANFrame CAN ID: 0x5ae, Data: 00 00 00 00 00 00 00 00
debugCANFrame CAN ID: 0x1df, Data: 34 00 00 00 00 00 00 00
debugCANFrame CAN ID: 0x19f, Data: 00 54 00 00 00 00 00 00
EOF
OUT_2D=$(sh "$EV" once)
for _want in "soc=75" "range=350" "more=14" "elw=350" "clw=940" "kw=42" "bcw=1500" "ot=12" "b12=84" "chg=0" "dc=0"; do
    case " $OUT_2D " in
        *" $_want "*) ;;
        *) fail "2D Kona EV trace missing $_want: $OUT_2D" ;;
    esac
done

# 7a-2. A/C Comp (1200 W on 0x56A: raw=120 -> b[6]=0x03, b[7]=0xc1 keeps range=350) +
#       Battery Chiller (400 W on 0x135: b[2]=0x0a) -> clw = (1200 - 400) + 940 = 1740 W,
#       bcw = 1500 + 400 = 1900 W; 0x57D regen (-25 kW: 999 -> b[6]=0x1f, b[7]=0x38)
rm -rf "$IONIQ_EVSTATS_TMP"/*
cat >> "$IONIQAPP_DLTDIR/dlt_offlinetrace.${NOW_STAMP}.dlt" <<'EOF'
debugCANFrame CAN ID: 0x56a, Data: 23 00 0e 00 2d 03 c1 5e
debugCANFrame CAN ID: 0x135, Data: 00 0a 00 00 00 00 00 00
debugCANFrame CAN ID: 0x57d, Data: 00 00 00 00 00 1f 38 00
EOF
OUT_2D_CHILL=$(sh "$EV" once)
for _want in "range=350" "clw=1740" "bcw=1900" "kw=-25"; do
    case " $OUT_2D_CHILL " in
        *" $_want "*) ;;
        *) fail "2D Kona EV chiller/regen trace missing $_want: $OUT_2D_CHILL" ;;
    esac
done

# 0x169 (signalBat_SoC, d[3] = 0x58 -> 88%), 0x56A dc=1 + qmin=45, and 0x5AE (charging bit -> chg=1)
rm -rf "$IONIQ_EVSTATS_TMP"/*
cat >> "$IONIQAPP_DLTDIR/dlt_offlinetrace.${NOW_STAMP}.dlt" <<'EOF'
debugCANFrame CAN ID: 0x169, Data: 00 00 00 58 00 00 00 00
debugCANFrame CAN ID: 0x56a, Data: 23 00 0e 00 2d 40 01 5e
debugCANFrame CAN ID: 0x57d, Data: 00 00 00 00 00 00 00 00
debugCANFrame CAN ID: 0x5ae, Data: 00 20 00 00 00 00 00 00
EOF
OUT_2D_CHG=$(sh "$EV" once)
for _want in "b12=88" "chg=1" "dc=1" "left=45" "qmin=45"; do
    case " $OUT_2D_CHG " in
        *" $_want "*) ;;
        *) fail "2D Kona EV 0x169/0x56a/0x5ae update missing $_want: $OUT_2D_CHG" ;;
    esac
done

# 7b. 3D E-GMP precedence: once 3D frames (0x2FC, 0x226, 0x253, 0x092, 0x382, 0x257, 0x410, 0x2B7)
#     are seen, subsequent 2D-only IDs (0x1DF, 0x19F, 0x169, 0x56B, 0x57D, 0x57E, 0x135) and
#     0x56A elw/more/acnw2d MUST NOT overwrite 3D values.
rm -rf "$IONIQAPP_DLTDIR"/* "$IONIQ_EVSTATS_TMP"/*
cat > "$IONIQAPP_DLTDIR/dlt_offlinetrace.${NOW_STAMP}.dlt" <<'EOF'
debugCANFrame CAN ID: 0x2fc, Data: 00 00 16 00 00 00 00 a0
debugCANFrame CAN ID: 0x226, Data: 00 00 00 3c 00 00 00 00
debugCANFrame CAN ID: 0x253, Data: 00 00 00 00 00 19 00 00
debugCANFrame CAN ID: 0x92, Data: 00 00 00 00 20 02 00 00
debugCANFrame CAN ID: 0x382, Data: 00 00 00 00 00 00 00 05
debugCANFrame CAN ID: 0x257, Data: 00 84 00 1e 00 00 00 00
debugCANFrame CAN ID: 0x2b7, Data: 90 01 00 40 00 00 00 00
debugCANFrame CAN ID: 0x410, Data: 00 00 5b 00 00 00 00 00
debugCANFrame CAN ID: 0x1df, Data: 05 00 00 00 00 00 00 00
debugCANFrame CAN ID: 0x19f, Data: 00 0a 00 00 00 00 00 00
debugCANFrame CAN ID: 0x169, Data: 00 00 00 0b 00 00 00 00
debugCANFrame CAN ID: 0x56a, Data: 63 00 63 00 00 03 c0 00
debugCANFrame CAN ID: 0x56b, Data: 00 00 00 00 00 01 5e 00
debugCANFrame CAN ID: 0x57d, Data: 00 00 00 00 00 1f 38 00
debugCANFrame CAN ID: 0x57e, Data: 00 00 00 00 00 00 c8 00
debugCANFrame CAN ID: 0x135, Data: 00 32 00 00 00 00 00 00
EOF
OUT_3D=$(sh "$EV" once)
for _want in "soc=80" "ot=20" "kw=25" "clw=680" "bcw=200" "elw=300" "v12=13.2" "b12=91" "more=16"; do
    case " $OUT_3D " in
        *" $_want "*) ;;
        *) fail "3D E-GMP frame overwritten by 2D ID (expected $_want): $OUT_3D" ;;
    esac
done

sh "$EV" stop

# 8. Issue #62: DC charging false-trigger hardening in Park, real BMS target current (0x0C832003),
#    live EVSE max current (0x0CC33A01) and dynamic Alpitronic emax stepping (0x0CC33A03).
# 8a. Active DC charge -> stop (0x0C832501 drops before 0x09425A02 clears) -> Park (kw=0): chg=0 dc=0
rm -rf "$IONIQAPP_DLTDIR"/* "$IONIQ_EVSTATS_TMP"/*
cat > "$IONIQAPP_DLTDIR/dlt_offlinetrace.${NOW_STAMP}.dlt" <<'EOF'
debugCANFrame CAN ID: 0x0c030a01, Data: 79 9c 1e 08 54 00 04 15
debugCANFrame CAN ID: 0x0c832501, Data: 41 72 4d 10 01 00 00 00
debugCANFrame CAN ID: 0x09425a02, Data: 50 00 32 00 bf 36 14 00
debugCANFrame CAN ID: 0x0c030a04, Data: 00 00 18 06 21 00 40 00
debugCANFrame CAN ID: 0x0cc33a01, Data: e2 63 02 79 23 b3 0a 00
debugCANFrame CAN ID: 0x0cc33a02, Data: 84 1c 6d 03 30 01 00 06
debugCANFrame CAN ID: 0x0cc33a03, Data: 00 10 27 a8 61 01 26 6c
debugCANFrame CAN ID: 0x0cc33a03, Data: 00 10 27 20 4e 81 1f 6c
debugCANFrame CAN ID: 0x0cc33a03, Data: 00 10 27 98 3a 81 1f 6c
debugCANFrame CAN ID: 0x0c832003, Data: 40 20 6d 03 00 00 00 00
EOF
OUT_DC800=$(sh "$EV" once)
for _want in "chg=1" "dc=1" "plug=1" "evrdy=1" "ckw=64" "ev=730.0" "ea=87.7" "bmsa=87.7" "bmsv=825.6" "emaxa=273.9" "emax=150.0"; do
    case " $OUT_DC800 " in
        *" $_want "*) ;;
        *) fail "800V DC trace missing $_want: $OUT_DC800" ;;
    esac
done

# Now stop charging in real-car order (0x0C832501 drops to idle first, then 0x09425A02 clears, then 0x0C030A01 unplugs, Park kw=0)
cat >> "$IONIQAPP_DLTDIR/dlt_offlinetrace.${NOW_STAMP}.dlt" <<'EOF'
debugCANFrame CAN ID: 0x0c832501, Data: 5a 8e 65 10 10 01 00 00
debugCANFrame CAN ID: 0x09425a02, Data: 10 00 28 00 81 47 36 00
debugCANFrame CAN ID: 0x0c030a01, Data: 2e cd 26 10 14 00 04 04
debugCANFrame CAN ID: 0x09425a02, Data: 00 00 25 00 bb 4e 36 00
debugCANFrame CAN ID: 0x09425003, Data: 00 00 00 00 00 00 00 00
EOF
OUT_PARK=$(sh "$EV" once)
for _want in "chg=0" "dc=0" "plug=0" "evrdy=0"; do
    case " $OUT_PARK " in
        *" $_want "*) ;;
        *) fail "post-charge Park trace still stuck charging (expected $_want): $OUT_PARK" ;;
    esac
done

# 8b. Even without 0x0C030A01, if 0x0C832501 drops before 0x09425A02 clears, V["dc"] must NOT stay latched!
rm -rf "$IONIQAPP_DLTDIR"/* "$IONIQ_EVSTATS_TMP"/*
cat > "$IONIQAPP_DLTDIR/dlt_offlinetrace.${NOW_STAMP}.dlt" <<'EOF'
debugCANFrame CAN ID: 0x0c832501, Data: 41 72 4d 10 01 00 00 00
debugCANFrame CAN ID: 0x09425a02, Data: 50 00 32 00 bf 36 14 00
debugCANFrame CAN ID: 0x0c832501, Data: 5a 8e 65 10 10 01 00 00
debugCANFrame CAN ID: 0x09425a02, Data: 00 00 25 00 bb 4e 36 00
EOF
OUT_NOSTICKY=$(sh "$EV" once)
for _want in "chg=0" "dc=0"; do
    case " $OUT_NOSTICKY " in
        *" $_want "*) ;;
        *) fail "sticky V[dc] latch after 0x326->0x25c stop (expected $_want): $OUT_NOSTICKY" ;;
    esac
done

# 8c. 50 kW 400V charger-limited trace (bmsa=111.1A, ea=113.5A, emaxa=113.5A, ev=435.5V, emax=49.4 kW)
rm -rf "$IONIQAPP_DLTDIR"/* "$IONIQ_EVSTATS_TMP"/*
cat > "$IONIQAPP_DLTDIR/dlt_offlinetrace.${NOW_STAMP}.dlt" <<'EOF'
debugCANFrame CAN ID: 0x0c030a01, Data: 5e 1e 04 08 54 00 04 15
debugCANFrame CAN ID: 0x0c832501, Data: 41 72 4d 10 01 00 00 00
debugCANFrame CAN ID: 0x09425a02, Data: 50 00 42 00 75 3b 13 00
debugCANFrame CAN ID: 0x0c030a04, Data: 00 00 18 06 21 00 31 00
debugCANFrame CAN ID: 0x0cc33a01, Data: 00 00 00 88 13 6f 04 00
debugCANFrame CAN ID: 0x0cc33a02, Data: 03 11 6f 04 30 01 00 06
debugCANFrame CAN ID: 0x0cc33a03, Data: 00 10 27 4c 13 00 18 6c
debugCANFrame CAN ID: 0x0c832003, Data: 40 20 57 04 00 00 00 00
EOF
OUT_DC400=$(sh "$EV" once)
for _want in "chg=1" "dc=1" "ckw=49" "ev=435.5" "ea=113.5" "emaxa=113.5" "emax=49.4" "bmsa=111.1"; do
    case " $OUT_DC400 " in
        *" $_want "*) ;;
        *) fail "400V charger-limited trace missing $_want: $OUT_DC400" ;;
    esac
done

sh "$EV" stop

echo "evpanel.sh: ALL PASS"
