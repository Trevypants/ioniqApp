#!/bin/sh
# tests/usb-markers.sh - "install.sh --collect" on a stick with an uninstall that was prepared and never used: the car
# looks for that first, so the driver who wants a bug report would lose both projects.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
command -v bash >/dev/null 2>&1 || { echo "usb-markers.sh: skipped (no bash)"; exit 0; }
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
awk '/^clear_ioniqapp_markers\(\) \{/ { f = 1 } f { print } f && /^\}/ { exit }' "${1:-$ROOT/install.sh}" > "$TMP/fn.sh"
[ -s "$TMP/fn.sh" ] || fail "clear_ioniqapp_markers not found"
V="$TMP/my stick"; mkdir -p "$V/uninstall-all.d"
for m in uninstall uninstall-all UNINSTALL-ALL.TXT Uninstall.txt uninstall-ioniqapp deploy-ioniqapp; do echo 1 > "$V/$m"; done
echo keep > "$V/uninstall.sh"
V="$V" bash -euc '. "$1"; clear_ioniqapp_markers' _ "$TMP/fn.sh" || fail "ends with an error"
[ "$(ls "$V" | tr '\n' ' ')" = "uninstall-all.d uninstall.sh " ] || fail "left on the stick: $(ls "$V" | tr '\n' ' ')"
echo "usb-markers.sh: ok"
