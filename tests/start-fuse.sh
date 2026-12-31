#!/bin/sh
# tests/start-fuse.sh - addioCable gave up starting with the car after failed starts: the status says so, with the same
# limits as iap2_bridge.sh (2 failed, 4 cut short), and switching it on gives it new tries.
set -eu
cd "$(dirname "$0")/.."
SRC=${1:-backend/ioniqapp-ctl.sh}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*"; exit 1; }
for f in gone keep save_failed reset_trial_if_untripped start_is_stopped strip_ws_var read_token cmd_carplay_autostart_on; do
    FN="$f" awk 'index($0, ENVIRON["FN"] "() {") == 1 {f=1} f {print} f && /^\}/ {exit}' "$SRC"
done | sed "s#/rw_data/om#$tmp/om#g" > "$tmp/fn.sh"
grep "^_IQ_[A-Z]*=" "$SRC" >> "$tmp/fn.sh"
BASE=$tmp; IAP2_RUN=$tmp; D=$tmp/om/iap2; mkdir -p "$D"; : > "$D/iap2_bridge.sh"; chmod +x "$D/iap2_bridge.sh"
starting=1; bridge_starting() { return $starting; }
ensure_carplay_service_enabled() { :; }; msg() { echo "$1"; }; log() { :; }; chsmack() { :; }; sync() { :; }
. "$tmp/fn.sh"
state() { # <starts> <failed?>  -> stopped or runs
    echo "$1" > "$D/boot.trial"; rm -f "$D/boot.trial.failed"; [ -z "${2:-}" ] || : > "$D/boot.trial.failed"
    if start_is_stopped; then echo stopped; else echo runs; fi
}
: > "$D/autostart"
[ "$(state 0) $(state 1) $(state 3) $(state 4)" = "runs runs runs stopped" ] || fail "starts that were cut short"
[ "$(state 1 f) $(state 2 f)" = "runs stopped" ] || fail "starts that failed"
starting=0; [ "$(state 4)" = runs ] || fail "it is starting right now"; starting=1
rm "$D/autostart"; [ "$(state 4)" = runs ] || fail "switched off by the driver"
for n in 2 3 4 9; do
    : > "$D/autostart"; state $n f > /dev/null; echo $n > "$D/hudshim.trial"
    cmd_carplay_autostart_on > /dev/null
    [ "$(cat "$D/boot.trial") $(cat "$D/hudshim.trial")" = "0 0" ] || fail "switched on after $n starts: $(cat "$D/boot.trial")"
    ! start_is_stopped || fail "still stopped after $n"
done
# an update gives a bridge that still starts all its tries back, and leaves a stopped one stopped
left() { state "$1" "${2:-}" > /dev/null; reset_trial_if_untripped "$D/boot.trial"; cat "$D/boot.trial"; }
[ "$(left 1) $(left 3) $(left 4)" = "0 0 4" ] || fail "starts cut short, after an update: $(left 1) $(left 3) $(left 4)"
[ "$(left 1 f) $(left 2 f)" = "0 2" ] || fail "failed starts, after an update: $(left 1 f) $(left 2 f)"
echo "start fuse: ok"
