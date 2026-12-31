#!/bin/sh
# tests/evpanel-nav.sh - Regression tests for Issue #59:
#   - /run/iap2bt/nav-eta freshness parsing (ns, nd, nchg, nkw, nts)
#   - preconditioning state & BMS floor (pcon, pcel, msoc)
#   - hd=0|1|2 persistence & invalid rejection
#   - pc_toggle.png file-dropbox -> ioniq-precond.sh toggle panel (ZERO HTTP)
#   - /api/evpanel/hero + /api/status evpanel.hero
set -eu

REPO=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TMP=$(mktemp -d)
BOX_PID=""
FAKE_PC_PID=""

cleanup() {
    [ -n "$BOX_PID" ] && kill "$BOX_PID" 2>/dev/null || true
    [ -n "$FAKE_PC_PID" ] && kill "$FAKE_PC_PID" 2>/dev/null || true
    if [ -f "$TMP/evstats/pid" ]; then
        _kp=$(cat "$TMP/evstats/pid" 2>/dev/null || true)
        [ -n "$_kp" ] && { kill -TERM "-$_kp" 2>/dev/null || kill "$_kp" 2>/dev/null || true; }
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

export IONIQAPP_BASE="$TMP/base"
export IONIQAPP_RUNDIR="$TMP/run"
export IONIQAPP_OM_DIR="$TMP/om"
export IONIQAPP_DLTDIR="$TMP/dlt"
export IONIQ_EVSTATS_TMP="$TMP/evstats"
export IONIQ_PANELBOX="$TMP/box"
export IONIQAPP_BRIDGE_RUN="$TMP/bridge"
export IONIQAPP_MOCK=1
mkdir -p "$IONIQAPP_BASE" "$IONIQAPP_RUNDIR" "$IONIQAPP_OM_DIR" "$IONIQAPP_DLTDIR" \
         "$IONIQ_EVSTATS_TMP" "$IONIQ_PANELBOX" "$IONIQAPP_BRIDGE_RUN"

EV="$REPO/backend/ioniq-evpanel.sh"
NOW=$(date +%s)

# 1. Fresh nav-eta -> ns, nd, nchg, nkw emitted; default pcon=0 pcel=0 msoc=20
printf 'ns=3600 nd=62400 nchg=1 nkw=350 nts=%s\n' "$NOW" > "$IONIQAPP_BRIDGE_RUN/nav-eta"
LINE=$(sh "$EV" get)
case "$LINE" in
    *" ns=3600 nd=62400 nchg=1 nkw=350 "*|*" ns=3599 nd=62400 nchg=1 nkw=350 "*|*" ns=3598 nd=62400 nchg=1 nkw=350 "*) ;;
    *) fail "fresh nav-eta not emitted: $LINE" ;;
esac
case "$LINE" in
    *" pcon=0 pcel=0 msoc=20"*) ;;
    *) fail "default precond fields missing: $LINE" ;;
esac

# 2. ABRP-style 60 s gap (<300 s) -> stays alive and counts ETA down by elapsed seconds
ABRP_TS=$((NOW - 60))
printf 'ns=1800 nd=30000 nchg=1 nkw=150 nts=%s\n' "$ABRP_TS" > "$IONIQAPP_BRIDGE_RUN/nav-eta"
LINE=$(sh "$EV" get)
case "$LINE" in
    *" ns=1740 nd=30000 nchg=1 nkw=150 "*) ;;
    *" ns=1739 nd=30000 nchg=1 nkw=150 "*) ;;
    *" ns=1738 nd=30000 nchg=1 nkw=150 "*) ;;
    *) fail "60 s ABRP nav-eta should count down instead of dropping: $LINE" ;;
esac

# 2b. Stale nav-eta (>300 s old) -> omitted completely
STALE=$((NOW - 360))
printf 'ns=1800 nd=30000 nchg=1 nkw=150 nts=%s\n' "$STALE" > "$IONIQAPP_BRIDGE_RUN/nav-eta"
LINE=$(sh "$EV" get)
case "$LINE" in
    *" ns="*|*" nd="*|*" nchg="*|*" nkw="*) fail "stale nav-eta (>300 s) must be ignored: $LINE" ;;
esac

# 2c. #62 DC fast-charging telemetry passthrough via $BR/ev-dc
printf 'ckw=49 ev=435.5 ea=113.5 emax=50.0 emv=485 cdrt=0 pv=719.3 pa=-65.0 pnet=46.8 qmin=66 tsoc_c=100 dc1=1\n' > "$IONIQAPP_BRIDGE_RUN/ev-dc"
LINE=$(sh "$EV" get)
case "$LINE" in
    *" ckw=49 "*" emax=50.0 emv=485 "*" pnet=46.8 "*" dc1=1"*) ;;
    *) fail "DC fast-charging fields missing from evpanel get: $LINE" ;;
esac
rm -f "$IONIQAPP_BRIDGE_RUN/ev-dc"

# 3. nts=0 test mode + leading-zero ns=0090 sanitized safely (no octal trap)
printf 'ns=0090 nd=01200 nchg=0 nkw=0 nts=0\n' > "$IONIQAPP_BRIDGE_RUN/nav-eta"
LINE=$(sh "$EV" get)
case "$LINE" in
    *" ns=90 nd=1200 nchg=0 nkw=0 "*) ;;
    *) fail "nts=0 / leading zero nav-eta failed: $LINE" ;;
esac
rm -f "$IONIQAPP_BRIDGE_RUN/nav-eta"

# 4. msoc preference: $BASE/auto_precond_min_soc -> $OM_DIR/aa-precond-min-soc -> 20
printf '17\n' > "$IONIQAPP_OM_DIR/aa-precond-min-soc"
LINE=$(sh "$EV" get)
case "$LINE" in
    *" msoc=17"*) ;;
    *) fail "OM_DIR aa-precond-min-soc fallback failed: $LINE" ;;
esac
printf '15\n' > "$IONIQAPP_BASE/auto_precond_min_soc"
LINE=$(sh "$EV" get)
case "$LINE" in
    *" msoc=15"*) ;;
    *) fail "BASE auto_precond_min_soc override failed: $LINE" ;;
esac
printf '99\n' > "$IONIQAPP_BASE/auto_precond_min_soc"
rm -f "$IONIQAPP_OM_DIR/aa-precond-min-soc"
LINE=$(sh "$EV" get)
case "$LINE" in
    *" msoc=20"*) ;;
    *) fail "invalid msoc=99 must fall back to 20: $LINE" ;;
esac
rm -f "$IONIQAPP_BASE/auto_precond_min_soc"

# 5. Active preconditioning pid + elapsed seconds
cat > "$TMP/fake-ioniq-precond.sh" <<'EOF'
#!/bin/sh
sleep 30
EOF
chmod 755 "$TMP/fake-ioniq-precond.sh"
sh "$TMP/fake-ioniq-precond.sh" &
FAKE_PC_PID=$!
printf '%s\n' "$FAKE_PC_PID" > "$IONIQAPP_RUNDIR/precond.pid"
printf '%s\n' "$((NOW - 120))" > "$IONIQAPP_RUNDIR/precond.ts"
LINE=$(sh "$EV" get)
case "$LINE" in
    *" pcon=1 pcel=12"[0-9]" msoc=20"*) ;;
    *) fail "active precond pcon=1 pcel=~120 expected: $LINE" ;;
esac
kill "$FAKE_PC_PID" 2>/dev/null || true
wait "$FAKE_PC_PID" 2>/dev/null || true
FAKE_PC_PID=""
rm -f "$IONIQAPP_RUNDIR/precond.pid" "$IONIQAPP_RUNDIR/precond.ts"

# 6. cmd_set hd:0|1|2 accepted; hd:3 rejected
for v in 0 1 2; do
    OUT=$(sh "$EV" set "hd:$v")
    case "$OUT" in
        *"hd=$v"*) ;;
        *) fail "cmd_set hd:$v did not persist: $OUT" ;;
    esac
done
if sh "$EV" set "hd:3" >/dev/null 2>&1; then
    fail "cmd_set hd:3 should have been rejected"
fi

# 7. pc_toggle.png file-dropbox invokes ioniq-precond.sh toggle panel
PC_LOG="$TMP/pc-toggle.log"
cat > "$TMP/mock-precond.sh" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$PC_LOG"
EOF
chmod 755 "$TMP/mock-precond.sh"

IONIQAPP_PRECOND_SH="$TMP/mock-precond.sh" sh "$EV" box >/dev/null 2>&1 &
BOX_PID=$!
_w=0
while [ ! -s "$IONIQ_PANELBOX/line" ] && [ "$_w" -lt 40 ]; do
    sleep 0.1 2>/dev/null || sleep 1
    _w=$((_w + 1))
done
[ -s "$IONIQ_PANELBOX/line" ] || fail "evpanel box did not start"

printf 'PNG' > "$IONIQ_PANELBOX/pc_toggle.png"
_w=0
while [ ! -s "$PC_LOG" ] && [ "$_w" -lt 40 ]; do
    sleep 0.1 2>/dev/null || sleep 1
    _w=$((_w + 1))
done
kill "$BOX_PID" 2>/dev/null || true
wait "$BOX_PID" 2>/dev/null || true
BOX_PID=""
[ -s "$PC_LOG" ] || fail "pc_toggle.png did not invoke precond helper"
GOT_PC=$(cat "$PC_LOG")
[ "$GOT_PC" = "toggle panel" ] || fail "expected 'toggle panel', got '$GOT_PC'"

# 8. ioniqapp-ctl.sh evpanel_hero + /api/status evpanel.hero
CTL="$REPO/backend/ioniqapp-ctl.sh"
printf 'ev\n' > "$IONIQAPP_BASE/vehicle"
RES=$(IONIQAPP_BASE="$IONIQAPP_BASE" IONIQAPP_MOCK=1 IQ_EXTRA=2 sh "$CTL" evpanel_hero)
case "$RES" in
    *'"ok":true,"hero":2'*) ;;
    *) fail "evpanel_hero=2 failed: $RES" ;;
esac
ST=$(IONIQAPP_BASE="$IONIQAPP_BASE" IONIQAPP_MOCK=1 sh "$CTL" status)
case "$ST" in
    *'"evpanel":{"enabled":true,"bound":true,"slot":"electricity","hero":2}'*) ;;
    *) fail "status JSON missing evpanel.hero=2: $ST" ;;
esac
BAD=$(IONIQAPP_BASE="$IONIQAPP_BASE" IONIQAPP_MOCK=1 IQ_EXTRA=5 sh "$CTL" evpanel_hero)
case "$BAD" in
    *'"ok":false,"error":"invalid_hero"'*) ;;
    *) fail "invalid hero=5 should fail: $BAD" ;;
esac

echo "evpanel-nav.sh: ALL PASS"
