#!/bin/sh
# Test backend/ioniq-popup.sh D-Bus payload layout for Gen5W_L NotificationManager.
# Verifies popupType=0 (typeA.qml), keyID=2001 (closePopupWhenPressOut priority),
# btnA=1 (STR_HOME_OK localized "OK" button label), and exact UTF-8 title/body bytes.
set -eu

REPO=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/fake" "$TMP/bin" "$TMP/base/logs"

cat > "$TMP/fake/dbus-send" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" > "$FAKE_DBUS_OUT"
exit 0
EOF
chmod +x "$TMP/fake/dbus-send"

# Patch PATH so fake dbus-send always precedes /usr/bin/dbus-send on Ubuntu CI.
sed "s|^PATH=|PATH=$TMP/fake:|" "$REPO/backend/ioniq-popup.sh" > "$TMP/bin/ioniq-popup.sh"
chmod +x "$TMP/bin/ioniq-popup.sh"

# Case 1: Normal popup sends btnA=1 (STR_HOME_OK) with exact 40-byte LE header + UTF-8 strings.
OUT="$TMP/dbus-args.txt"
FAKE_DBUS_OUT="$OUT" \
IONIQAPP_BASE="$TMP/base" \
DBUS_SESSION_BUS_ADDRESS="unix:path=$TMP/fake-bus" \
sh "$TMP/bin/ioniq-popup.sh" "IONIQ Control" "Hello world" 7500

grep -qx -- "--dest=com.lge.hkmc.avn.appfunc.NotificationManager" "$OUT" || {
    echo "FAIL: missing NotificationManager dest" >&2; exit 1
}
grep -qx -- "com.lge.hkmc.avn.appfunc.appInterface.NotifySystemPopupRequest" "$OUT" || {
    echo "FAIL: missing NotifySystemPopupRequest method" >&2; exit 1
}
grep -qx -- "int32:250" "$OUT" || {
    echo "FAIL: missing int32:250 type" >&2; exit 1
}

payload_arg=$(grep '^array:byte:' "$OUT" || true)
[ -n "$payload_arg" ] || { echo "FAIL: missing array:byte payload" >&2; exit 1; }

# 7500 = 0x1d4c -> 76,29,0,0
# 2001 = 0x07d1 -> 209,7,0,0
# "IONIQ Control" (13 bytes): 73,79,78,73,81,32,67,111,110,116,114,111,108
# "Hello world"   (11 bytes): 72,101,108,108,111,32,119,111,114,108,100
expected_hdr="array:byte:1,0,0,0,1,0,0,0,0,0,0,0,209,7,0,0,76,29,0,0,13,0,0,0,11,0,0,0,1,0,0,0,0,0,0,0,0,0,0,0"
expected_full="$expected_hdr,73,79,78,73,81,32,67,111,110,116,114,111,108,72,101,108,108,111,32,119,111,114,108,100"

if [ "$payload_arg" != "$expected_full" ]; then
    echo "FAIL: unexpected popup payload" >&2
    echo "  got:  $payload_arg" >&2
    echo "  want: $expected_full" >&2
    exit 1
fi

# Case 2: No D-Bus session exits cleanly and logs MOCK/NO-DBUS.
rm -f "$OUT"
FAKE_DBUS_OUT="$OUT" \
IONIQAPP_BASE="$TMP/base" \
DBUS_SESSION_BUS_ADDRESS="" \
sh "$TMP/bin/ioniq-popup.sh" "IONIQ Control" "Offline test" 3000

[ ! -f "$OUT" ] || { echo "FAIL: dbus-send called without session bus" >&2; exit 1; }
grep -q "MOCK/NO-DBUS: 'IONIQ Control' / 'Offline test' (3000 ms)" "$TMP/base/logs/popup.log" || {
    echo "FAIL: missing MOCK/NO-DBUS log entry" >&2; exit 1
}

echo "popup.sh: ALL PASS"
