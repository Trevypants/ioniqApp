#!/bin/sh
# tests/reboot.sh - verify native Micom SetHWPeripheralReset ordering, eMMC sync,
# non-blocking JSON response, and systemctl fallback (#166).
set -eu
cd "$(dirname "$0")/.."
SRC=${1:-backend/ioniqapp-ctl.sh}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# Extract cmd_system_reboot verbatim from backend/ioniqapp-ctl.sh (uses ENVIRON for BusyBox 1.23.2)
FN=cmd_system_reboot awk 'index($0, ENVIRON["FN"] "() {") == 1 {f=1} f {print; if ($0 == "}") exit}' "$SRC" > "$TMP/fn.sh"
grep -q '^cmd_system_reboot() {' "$TMP/fn.sh" || fail "cmd_system_reboot not found"

mkdir -p "$TMP/fake"
cat > "$TMP/fake/setsid" <<'EOF'
#!/bin/sh
exec "$@"
EOF
cat > "$TMP/fake/sync" <<'EOF'
#!/bin/sh
echo "sync" >> "$LOG_CALLS"
EOF
cat > "$TMP/fake/sleep" <<'EOF'
#!/bin/sh
echo "sleep $*" >> "$LOG_CALLS"
if [ -n "${SLOW_SLEEP:-}" ] && [ "$1" = "1" ]; then
    /bin/sleep "$SLOW_SLEEP"
fi
EOF
cat > "$TMP/fake/dbus-send" <<'EOF'
#!/bin/sh
echo "dbus-send $*" >> "$LOG_CALLS"
exit "${DBUS_RC:-0}"
EOF
cat > "$TMP/fake/systemctl" <<'EOF'
#!/bin/sh
echo "systemctl $*" >> "$LOG_CALLS"
case "$*" in
    *--force*) : > "$DONE_FILE" ;;
esac
exit 0
EOF
chmod +x "$TMP/fake/setsid" "$TMP/fake/sync" "$TMP/fake/sleep" "$TMP/fake/dbus-send" "$TMP/fake/systemctl"

wait_done() {
    _w=0
    while [ ! -f "$1" ] && [ "$_w" -lt 40 ]; do
        /bin/sleep 0.1 2>/dev/null || /bin/sleep 1
        _w=$((_w + 1))
    done
    [ -f "$1" ] || fail "background reboot sequence did not finish ($1)"
}

# 1. Non-blocking stdout + Micom D-Bus reply OK (rc=0) -> waits 3s, then falls back to systemctl if still alive
LOG_CALLS="$TMP/calls1.log"; DONE_FILE="$TMP/done1"; export LOG_CALLS DONE_FILE
DBUS_RC=0; SLOW_SLEEP=0.4; export DBUS_RC SLOW_SLEEP
t0=$(date +%s)
out=$(
    PATH="$TMP/fake:$PATH"; export PATH
    log() { :; }
    msg() { echo "$1"; }
    . "$TMP/fn.sh"
    cmd_system_reboot
)
t1=$(date +%s)
case "$out" in
    '{"ok":true,"message":"reboot_starting"}') ;;
    *) fail "unexpected JSON output: $out" ;;
esac
[ $((t1 - t0)) -lt 2 ] || fail "cmd_system_reboot blocked stdout ($((t1 - t0))s)"
wait_done "$DONE_FILE"

EXPECTED1='sleep 1
sync
sync
dbus-send --system --print-reply --reply-timeout=3000 --dest=com.lge.car.micom /Ihu com.lge.car.micom.ihu.SetHWPeripheralReset array:byte:0,0
sleep 3
sync
systemctl --no-block reboot
sleep 3
sync
systemctl --force reboot'
ACTUAL1=$(cat "$LOG_CALLS")
[ "$ACTUAL1" = "$EXPECTED1" ] || fail "case 1 order mismatch:\n--- expected ---\n$EXPECTED1\n--- actual ---\n$ACTUAL1"

# 2. Micom D-Bus failure (rc=1, e.g. VM/no Micom) -> skips 3s Micom wait and goes straight to systemctl fallback
LOG_CALLS="$TMP/calls2.log"; DONE_FILE="$TMP/done2"; export LOG_CALLS DONE_FILE
DBUS_RC=1; SLOW_SLEEP=""; export DBUS_RC SLOW_SLEEP
out2=$(
    PATH="$TMP/fake:$PATH"; export PATH
    log() { :; }
    msg() { echo "$1"; }
    . "$TMP/fn.sh"
    cmd_system_reboot
)
case "$out2" in
    '{"ok":true,"message":"reboot_starting"}') ;;
    *) fail "unexpected JSON output (case 2): $out2" ;;
esac
wait_done "$DONE_FILE"

EXPECTED2='sleep 1
sync
sync
dbus-send --system --print-reply --reply-timeout=3000 --dest=com.lge.car.micom /Ihu com.lge.car.micom.ihu.SetHWPeripheralReset array:byte:0,0
sync
systemctl --no-block reboot
sleep 3
sync
systemctl --force reboot'
ACTUAL2=$(cat "$LOG_CALLS")
[ "$ACTUAL2" = "$EXPECTED2" ] || fail "case 2 order mismatch:\n--- expected ---\n$EXPECTED2\n--- actual ---\n$ACTUAL2"

# 3. Verify deploy/payload.sh reboot_hu also flushes with sync before SetHWPeripheralReset and keeps systemctl fallback
awk '/^reboot_hu\(\) \{/,/^\}/' deploy/payload.sh > "$TMP/payload_rb.sh"
grep -q 'com\.lge\.car\.micom\.ihu\.SetHWPeripheralReset' "$TMP/payload_rb.sh" || fail "deploy/payload.sh missing SetHWPeripheralReset"
grep -q 'array:byte:0,0' "$TMP/payload_rb.sh" || fail "deploy/payload.sh missing array:byte:0,0"
grep -q 'systemctl --no-block reboot' "$TMP/payload_rb.sh" || fail "deploy/payload.sh missing systemctl fallback"
awk '
    /sync/ && !d { s = NR }
    /SetHWPeripheralReset/ && !d { d = NR }
    /systemctl --no-block reboot/ && !r { r = NR }
    END { exit !(s > 0 && d > s && r > d) }
' "$TMP/payload_rb.sh" || fail "deploy/payload.sh ordering invalid (expected sync -> SetHWPeripheralReset -> systemctl)"

echo "reboot: ok"
