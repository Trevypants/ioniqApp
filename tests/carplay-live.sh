#!/bin/sh
# Starting CarPlay without a restart: "started" only when the hotspot is there; a slow start and a failed one say so.
set -eu
cd "$(dirname "$0")/.."
SRC=${1:-backend/ioniqapp-ctl.sh}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*"; exit 1; }
awk '/^cmd_carplay_live_on\(\) \{/ {f=1} f {print} f && /^\}/ {exit}' "$SRC" | sed "s#/rw_data/om#$tmp/om#g; s#/var/run/#$tmp/#g" > "$tmp/fn.sh"
grep -q '^cmd_carplay_live_on' "$tmp/fn.sh"
mkdir -p "$tmp/om/iap2" "$tmp/run"; printf '#!/bin/sh\n' > "$tmp/om/iap2/iap2_bridge.sh"; chmod +x "$tmp/om/iap2/iap2_bridge.sh"
IAP2_RUN=$tmp/run; WPA_CTRL=$tmp/ctrl; LOG_FILE=$tmp/log
chsmack() { :; }; sleep() { echo x >> "$tmp/secs"; }; ip() { :; }; setsid() { :; }; log() { :; }; msg() { echo "$1"; }
reset_trial_if_untripped() { :; }; ensure_carplay_service_enabled() { :; }; stop_carplay_ap_live() { :; }; ensure_iap2_fifos() { :; }
first_wl() { echo wlan0; }; sta_wpa_pids() { :; }
ap_is_actually_running() { [ "$(wc -l < "$tmp/secs")" -ge "$AP_AFTER" ]; }
kill() { [ "$ALIVE" = 1 ]; }
shim_is_loaded() { [ "$SHIM" = 1 ]; }
. "$tmp/fn.sh"
t() { # t <seconds until the hotspot> <bridge runs> <shim> <expected>
    AP_AFTER=$1; ALIVE=$2; SHIM=$3; : > "$tmp/secs"; r=$(cmd_carplay_live_on)
    case "$r" in *"$4"*) ;; *) fail "hotspot after $1 s, bridge=$2 shim=$3: $r" ;; esac
}
t 5 1 1 '"ok":true,"reboot_required":false,"message":"cp_live_on"'
t 5 1 0 '"ok":true,"reboot_required":true,"message":"cp_live_on_reboot"'
t 60 1 1 '"ok":true,"starting":true,"message":"cp_live_starting"'
t 60 1 0 '"ok":true,"starting":true,"message":"cp_live_starting"'
t 60 0 1 '"ok":false,"error":"ap_start_failed"'
echo "carplay live: ok"
