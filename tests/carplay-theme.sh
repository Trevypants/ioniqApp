#!/bin/sh
# Test Day / Night Mode (carplay_theme) persistence, live staging, status reporting,
# and read-only storage save_failed handling under POSIX sh and BusyBox 1.23.2.
set -eu

cd "$(dirname "$0")/.."
TMP=$(mktemp -d)
trap 'chmod 755 "$TMP/om/iap2" "$TMP/base" 2>/dev/null || true; rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$TMP/base/bin" "$TMP/base/logs" "$TMP/run" "$TMP/om/iap2" "$TMP/fake"
cp backend/*.sh backend/lang_*.txt "$TMP/base/bin/"
sed "s|/rw_data/om|$TMP/om|g" backend/ioniqapp-ctl.sh > "$TMP/base/bin/ioniqapp-ctl.sh"
chmod +x "$TMP/base/bin/ioniqapp-ctl.sh"
: > "$TMP/om/iap2/iap2_bridge.sh"
chmod +x "$TMP/om/iap2/iap2_bridge.sh"
for c in chsmack sync; do
    printf '#!/bin/sh\nexit 0\n' > "$TMP/fake/$c"
    chmod +x "$TMP/fake/$c"
done
PATH="$TMP/fake:$PATH"; export PATH
unset IONIQAPP_MOCK

ctl() {
    IONIQAPP_BASE="$TMP/base" \
    IONIQAPP_IAP2_RUN="$TMP/run" \
    IONIQAPP_OM_DIR="$TMP/om" \
    IQ_EXTRA="${2:-}" \
    sh "$TMP/base/bin/ioniqapp-ctl.sh" "$1"
}

check_status_theme() {
    _s=$(ctl status)
    case "$_s" in
        *"\"theme_mode\":\"$1\""*) ;;
        *) fail "status expected theme_mode=$1, got: $_s" ;;
    esac
}

# 1. Default without theme.conf is vehicle.
check_status_theme vehicle

# 2. Invalid mode rejected cleanly.
r=$(ctl carplay_theme "neon")
case "$r" in
    *'"ok":false,"error":"invalid_theme"'*) ;;
    *) fail "invalid mode not rejected: $r" ;;
esac

# 3. Setting sensor, either, dark, light writes theme.conf + live cpaac.theme and updates status.
for m in sensor either dark light; do
    r=$(ctl carplay_theme "$m")
    case "$r" in
        *"\"ok\":true,\"theme_mode\":\"$m\""*) ;;
        *) fail "set $m failed: $r" ;;
    esac
    [ "$(cat "$TMP/om/iap2/theme.conf")" = "theme=$m" ] || fail "theme.conf mismatch for $m"
    [ "$(cat "$TMP/run/cpaac.theme")" = "theme=$m" ] || fail "cpaac.theme mismatch for $m"
    check_status_theme "$m"
done

# 4. Setting vehicle removes both theme.conf and live cpaac.theme.
r=$(ctl carplay_theme vehicle)
case "$r" in
    *'"ok":true,"theme_mode":"vehicle"'*) ;;
    *) fail "set vehicle failed: $r" ;;
esac
[ ! -e "$TMP/om/iap2/theme.conf" ] || fail "theme.conf still exists after vehicle"
[ ! -e "$TMP/run/cpaac.theme" ] || fail "cpaac.theme still exists after vehicle"
check_status_theme vehicle

# 5. Read-only /rw_data/om/iap2 reports save_failed for both writes and removals.
if [ "$(id -u)" != 0 ]; then
    ctl carplay_theme either >/dev/null
    chmod 555 "$TMP/om/iap2"
    r=$(ctl carplay_theme dark)
    case "$r" in
        *'"ok":false,"error":"save_failed"'*) ;;
        *) fail "RO write did not return save_failed: $r" ;;
    esac
    r=$(ctl carplay_theme vehicle)
    case "$r" in
        *'"ok":false,"error":"save_failed"'*) ;;
        *) fail "RO vehicle removal did not return save_failed: $r" ;;
    esac
    check_status_theme either
    chmod 755 "$TMP/om/iap2"
fi

# 6. Mock mode round-trip.
r=$(IONIQAPP_MOCK=1 ctl carplay_theme either)
case "$r" in
    *'"ok":true,"theme_mode":"either"'*) ;;
    *) fail "mock set either failed: $r" ;;
esac
ms=$(IONIQAPP_MOCK=1 ctl status)
case "$ms" in
    *'"theme_mode":"either"'*) ;;
    *) fail "mock status missing theme_mode=either" ;;
esac

echo "carplay-theme: ok"
