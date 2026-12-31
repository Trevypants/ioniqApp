#!/bin/sh
# tests/dual-nav.sh - Dual Navigation (#146) & Cluster/HUD Directions Source persistence,
# /run/iap2bt live mirroring, boot-time sync, and /api/status JSON output.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

BASE="$TMP/base"
RUN="$TMP/run"
IAP2="$TMP/iap2"
mkdir -p "$BASE/bin" "$RUN" "$IAP2"
cp "$ROOT"/backend/*.sh "$ROOT"/backend/lang_*.txt "$BASE/bin/"

export IONIQAPP_BASE="$BASE" IONIQAPP_RUNDIR="$RUN" IONIQAPP_IAP2_RUN="$IAP2" IONIQAPP_MOCK=1 IONIQAPP_ADDIO_DUAL_NAV="$TMP/addio_dual_nav" \
    IONIQAPP_ADDIO_SWRC_SWAP="$TMP/addio_swrc_swap" IONIQAPP_ADDIO_TBT_ONBOARD="$TMP/addio_tbt_onboard"

ctl() {
    IQ_ACTION=$1 IQ_EXTRA=${2:-} /bin/sh "$BASE/bin/ioniqapp-ctl.sh" </dev/null
}

# 1. Default state: both false, no mirror files
st=$(ctl status)
case "$st" in *'"dual_nav":false'*'"tbt_onboard":false'*) ;; *) fail "initial status: $st" ;; esac
[ ! -e "$BASE/dual_nav" ] || fail "initial dual_nav present"
[ ! -e "$BASE/tbt_onboard" ] || fail "initial tbt_onboard present"

# 2. Enable dual_nav -> persistent flag + live /run/iap2bt/cpaac.dual_nav + status=true
r=$(ctl dual_nav on)
case "$r" in *'"ok":true,"dual_nav":true'*) ;; *) fail "dual_nav on: $r" ;; esac
[ -f "$BASE/dual_nav" ] || fail "dual_nav flag missing"
[ -f "$IAP2/cpaac.dual_nav" ] || fail "cpaac.dual_nav mirror missing"

# 3. Switch TBT source to onboard -> persistent flag + live /run/iap2bt/tbt_onboard + status=true
r=$(ctl tbt_source onboard)
case "$r" in *'"ok":true,"tbt_onboard":true'*) ;; *) fail "tbt_source onboard: $r" ;; esac
[ -f "$BASE/tbt_onboard" ] || fail "tbt_onboard flag missing"
[ -f "$IAP2/tbt_onboard" ] || fail "tbt_onboard mirror missing"

st=$(ctl status)
case "$st" in *'"dual_nav":true'*'"tbt_onboard":true'*) ;; *) fail "enabled status: $st" ;; esac

# 4. Boot-time mirror sync from systemd/ioniqapp-boot.sh restores /run/iap2bt flags after reboot
rm -f "$IAP2/cpaac.dual_nav" "$IAP2/tbt_onboard"
awk '/^    sync_nav_flags\(\) \{/ { f = 1 } f { print } f && /^    \}$/ { exit }' "$ROOT/systemd/ioniqapp-boot.sh" > "$TMP/boot_sync.sh"
grep -q 'sync_nav_flags()' "$TMP/boot_sync.sh" || fail "could not extract sync_nav_flags from ioniqapp-boot.sh"
(
    BASE="$BASE"
    IONIQAPP_IAP2_RUN="$IAP2"
    export BASE IONIQAPP_IAP2_RUN
    . "$TMP/boot_sync.sh"
    sync_nav_flags
)
[ -f "$IAP2/cpaac.dual_nav" ] || fail "boot sync did not recreate cpaac.dual_nav"
[ -f "$IAP2/tbt_onboard" ] || fail "boot sync did not recreate tbt_onboard"

# 5. Disable both -> removes persistent flags + mirrors + status=false
r=$(ctl dual_nav off)
case "$r" in *'"ok":true,"dual_nav":false'*) ;; *) fail "dual_nav off: $r" ;; esac
r=$(ctl tbt_source phone)
case "$r" in *'"ok":true,"tbt_onboard":false'*) ;; *) fail "tbt_source phone: $r" ;; esac
[ ! -e "$BASE/dual_nav" ] && [ ! -e "$IAP2/cpaac.dual_nav" ] || fail "dual_nav not cleaned"
[ ! -e "$BASE/tbt_onboard" ] && [ ! -e "$IAP2/tbt_onboard" ] || fail "tbt_onboard not cleaned"
st=$(ctl status)
case "$st" in *'"dual_nav":false'*'"tbt_onboard":false'*) ;; *) fail "disabled status: $st" ;; esac

# 5b. addioCable's own switch (dual-nav-on on the stick) counts as well: shown, and switched off with ours
: > "$TMP/addio_dual_nav"
case "$(ctl status)" in *'"dual_nav":true'*) ;; *) fail "addioCable has it on, the page says off" ;; esac
r=$(ctl dual_nav off)
case "$r" in *'"ok":true,"dual_nav":false'*) ;; *) fail "dual_nav off with addioCable's flag: $r" ;; esac
[ ! -e "$TMP/addio_dual_nav" ] && [ ! -e "$IAP2/cpaac.dual_nav" ] || fail "addioCable still has it on"

# 5c. The same for swrc-swap-on and tbt-onboard on the stick, also after a restart of the car
: > "$TMP/addio_swrc_swap"; : > "$TMP/addio_tbt_onboard"
case "$(ctl status)" in *'"swrc_swap":true'*'"tbt_onboard":true'*) ;; *) fail "addioCable has them on, the page says off" ;; esac
( . "$TMP/boot_sync.sh"; sync_nav_flags )
[ -f "$IAP2/tbt_onboard" ] || fail "the start of the car takes addioCable's tbt_onboard away"
for a in 'swrc_swap off' 'tbt_source phone'; do
    r=$(ctl $a)
    case "$r" in *'"ok":true'*) ;; *) fail "$a with addioCable's flag: $r" ;; esac
done
[ ! -e "$TMP/addio_swrc_swap" ] && [ ! -e "$TMP/addio_tbt_onboard" ] && [ ! -e "$IAP2/tbt_onboard" ] || fail "addioCable still has them on"

# 6. Invalid args rejected cleanly
r=$(ctl dual_nav bogus)
case "$r" in *'"ok":false'*) ;; *) fail "bad dual_nav accepted: $r" ;; esac
r=$(ctl tbt_source bogus)
case "$r" in *'"ok":false'*) ;; *) fail "bad tbt_source accepted: $r" ;; esac

echo "dual-nav.sh: ALL PASS"
