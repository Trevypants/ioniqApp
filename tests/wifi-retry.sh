#!/bin/sh
# The car joins a home network and fails. addioCable then brings its hotspot back (10-20 s). A second attempt in that
# time must stop this, or the hotspot takes the radio away from it, and must bring the hotspot back as well when it fails.
set -eu
cd "$(dirname "$0")/.."
SRC=${1:-backend/ioniqapp-ctl.sh}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*"; exit 1; }
for f in ap_is_actually_running ap_is_up_or_coming stop_carplay_ap_live cmd_wifi_connect; do
    FN="$f" awk 'f && /^[a-z_]+\(\) \{/ {exit} index($0, ENVIRON["FN"] "() {") == 1 {f=1} f {print}' "$SRC"
done | sed "s#/rw_data/om#$tmp/om#g; s#/tmp/wpa#$tmp/wpa#g; s#/var/run/#$tmp/#g" > "$tmp/fn.sh"
grep -q '^cmd_wifi_connect' "$tmp/fn.sh"
mkdir -p "$tmp/om/iap2" "$tmp/run"
printf '#!/bin/sh\n# ap-restore)\necho "$1" >> "%s/bridge"\n' "$tmp" > "$tmp/om/iap2/iap2_bridge.sh"; chmod +x "$tmp/om/iap2/iap2_bridge.sh"
IAP2_RUN=$tmp/run; WPA_CTRL=$tmp/ctrl; LOG_FILE=$tmp/log; LAN_DIR=$tmp; BASE=$tmp; IQ_SSID=Home; IQ_PSK=wrong-password
# what runs, one command line each; pgrep and pkill look here
pgrep() { grep -q -- "$2" "$tmp/procs"; }
pkill() {
    case "$1" in -f) ;; *) return 0 ;; esac
    grep -v -- "$2" "$tmp/procs" > "$tmp/procs.new" || true; mv "$tmp/procs.new" "$tmp/procs"
}
ap_wpa_pids() { grep -q hotspot "$tmp/procs" && echo 999999 || true; }
kill() { :; }; killall() { :; }; pidof() { return 1; }; systemctl() { :; }; ip() { :; }; sleep() { :; }; wpa_supplicant() { :; }; wpa_cli() { :; }
wpa_passphrase() { :; }; stop_udhcpc() { :; }; ensure_managed_mode() { :; }; ensure_firewall_wlan() { :; }; chsmack() { :; }; setsid() { "$@"; }
first_wl() { echo wlan0; }; ensure_wifi_driver() { echo wlan0; }; acquire_wifi_lock() { :; }; release_wifi_lock() { :; }
log() { echo "$*" >> "$LOG_FILE"; }; msg() { echo "$1"; }; jesc() { echo "$1"; }; wesc() { echo "$1"; }
. "$tmp/fn.sh"

attempt() { # attempt <what runs before> <expected call of the bridge>
    printf '%s\n' "$1" > "$tmp/procs"; : > "$tmp/bridge"
    (cmd_wifi_connect) > "$tmp/out" 2>/dev/null
    grep -q '"error":"assoc_failed"' "$tmp/out" || fail "after '$1': $(cat "$tmp/out")"
    ! grep -q 'iap2_bridge.sh' "$tmp/procs" || fail "'$1' still runs during the attempt"
    n=0; while [ "$(cat "$tmp/bridge")" != "$2" ] && [ $n -lt 20 ]; do command sleep 0.1; n=$((n + 1)); done
    [ "$(cat "$tmp/bridge")" = "$2" ] || fail "after '$1': bridge called with '$(cat "$tmp/bridge")', expected '$2'"
}
attempt 'wpa_supplicant hotspot' ap-restore
attempt '/bin/sh /rw_data/om/iap2/iap2_bridge.sh ap-restore' ap-restore
attempt '/bin/sh /rw_data/om/iap2/iap2_bridge.sh bootrun' ap-restore
attempt 'nothing of addioCable' ''          # wireless is paused: it stays so
echo "wifi retry: ok"
