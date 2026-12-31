#!/bin/sh
# tests/no-wifi-adapter.sh - Regression test for addioCable#160:
# On no-built-in-Wi-Fi units (e.g. EV6 with usb-wifi and no USB Wi-Fi adapter plugged in yet),
# addioCable intentionally keeps AppProjection stock (shim=false) until a USB adapter is inserted.
# /api/status must report waiting_adapter=true and reboot_pending=false (no futile "Reboot (required)"),
# while units WITH wlan0 present + autostart=true + shim=false still report reboot_pending=true.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

BASE="$TMP/base"
RUN="$TMP/run"
IAP2="$TMP/iap2"
OM="$TMP/om"
SYSNET="$TMP/sysnet"
mkdir -p "$BASE/bin" "$RUN" "$IAP2" "$OM/iap2" "$SYSNET"
cp "$ROOT"/backend/*.sh "$ROOT"/backend/lang_*.txt "$BASE/bin/"
printf '#!/bin/sh\nexit 0\n' > "$OM/iap2/iap2_bridge.sh"
chmod +x "$OM/iap2/iap2_bridge.sh"
: > "$OM/iap2/autostart"

# Source the real ioniqapp-ctl.sh up to the ACTION dispatch, then stub only host hardware probes
sed '/^# Off switches that only remove a file/,$d' "$BASE/bin/ioniqapp-ctl.sh" > "$BASE/bin/ctl-lib.sh"
cat > "$BASE/bin/harness.sh" <<EOF2
#!/bin/sh
export IONIQAPP_BASE="$BASE" IONIQAPP_RUNDIR="$RUN" IONIQAPP_IAP2_RUN="$IAP2" \
    IONIQAPP_OM_DIR="$OM" IONIQAPP_OM_IAP2_DIR="$OM/iap2" IONIQ_SYS_CLASS_NET="$SYSNET"
set -- status
. "$BASE/bin/ctl-lib.sh"
load_proc_mounts() { PROC_MOUNTS=""; PROC_MOUNTS_LOADED=1; }
has_internal_brcm_wifi() { [ "\${TEST_HAS_BRCM:-0}" = "1" ]; }
shim_is_loaded() { [ "\${TEST_SHIM:-0}" = "1" ]; }
hudshim_is_loaded() { return 1; }
ssh_is_running() { return 1; }
has_dropbear() { return 1; }
confirm_skip_enabled() { return 1; }
confirm_is_bound() { return 1; }
resolve_carplay_ssid_into() { eval "\$1=EV6-CarPlay"; }
ap_is_actually_running() { return 1; }
pidfile_running() { return 1; }
pidof() { return 1; }
ip() { return 1; }
iw() { return 1; }
wl() { return 1; }
wpa_cli() { return 1; }
cmd_status
EOF2

run_st() {
    TEST_HAS_BRCM=$1 TEST_SHIM=$2 /bin/sh "$BASE/bin/harness.sh"
}

# 1. EV6 without built-in Wi-Fi, usb-wifi installed, NO wlan0, autostart=true, shim=false
#    -> waiting_adapter=true, reboot_pending=false!
mkdir -p "$OM/iap2/usb-wifi"
st=$(run_st 0 0)
case "$st" in *'"reboot_pending":false,"waiting_adapter":true,'*) ;; *) fail "case 1 (no wlan0 + usb-wifi): $st" ;; esac

# 2. Same EV6 without usb-wifi dir yet (no built-in Wi-Fi, no wlan0)
#    -> waiting_adapter=true, reboot_pending=false!
rmdir "$OM/iap2/usb-wifi"
st=$(run_st 0 0)
case "$st" in *'"reboot_pending":false,"waiting_adapter":true,'*) ;; *) fail "case 2 (no built-in wifi, no wlan0): $st" ;; esac

# 3. Car WITH wlan0 present + autostart=true + shim=false
#    -> waiting_adapter=false, reboot_pending=true (unchanged)!
mkdir -p "$SYSNET/wlan0"
st=$(run_st 0 0)
case "$st" in *'"reboot_pending":true,"waiting_adapter":false,'*) ;; *) fail "case 3 (wlan0 present, shim missing): $st" ;; esac

# 4. Car WITH wlan0 present + autostart=true + shim=true
#    -> waiting_adapter=false, reboot_pending=false!
st=$(run_st 0 1)
case "$st" in *'"reboot_pending":false,"waiting_adapter":false,'*) ;; *) fail "case 4 (wlan0 present, shim loaded): $st" ;; esac

# 5. Built-in Broadcom Wi-Fi unit before bcmdhd loads wlan0 (has_brcm=1, no usb-wifi, no wlan0, shim=false)
#    -> waiting_adapter=false, reboot_pending=true!
rmdir "$SYSNET/wlan0"
st=$(run_st 1 0)
case "$st" in *'"reboot_pending":true,"waiting_adapter":false,'*) ;; *) fail "case 5 (built-in brcm, shim missing): $st" ;; esac

echo "no-wifi-adapter.sh: ALL PASS"
