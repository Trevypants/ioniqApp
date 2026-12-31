#!/bin/sh
# tests/aa-dpi.sh - Android Auto Display Scale / DPI (#148) persistence, fallback reads,
# /run/iap2bt/aa.dpi mirroring, aa.reconn live bounce, boot-time sync, and validation.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

BASE="$TMP/base"
RUN="$TMP/run"
IAP2="$TMP/iap2"
OM="$TMP/om_iap2"
mkdir -p "$BASE/bin" "$RUN" "$IAP2" "$OM"
cp "$ROOT"/backend/*.sh "$ROOT"/backend/lang_*.txt "$BASE/bin/"

export IONIQAPP_BASE="$BASE" IONIQAPP_RUNDIR="$RUN" IONIQAPP_IAP2_RUN="$IAP2" IONIQAPP_OM_IAP2_DIR="$OM" IONIQAPP_MOCK=1

ctl() {
    IQ_ACTION=$1 IQ_EXTRA=${2:-} /bin/sh "$BASE/bin/ioniqapp-ctl.sh" </dev/null
}

# 1. Default state: 0 (Stock)
st=$(ctl status)
case "$st" in *'"aa_dpi":0'*) ;; *) fail "initial status: $st" ;; esac
[ ! -e "$BASE/aa_dpi" ] || fail "initial aa_dpi present"
[ ! -e "$IAP2/aa.reconn" ] || fail "initial aa.reconn present"

# 2. Set preset 160 -> writes BASE/aa_dpi, OM/aa_dpi, IAP2/aa.dpi, touches aa.reconn
r=$(ctl aa_dpi 160)
case "$r" in *'"ok":true,"aa_dpi":160'*) ;; *) fail "aa_dpi 160: $r" ;; esac
[ "$(cat "$BASE/aa_dpi")" = "160" ] || fail "BASE/aa_dpi != 160"
[ "$(cat "$OM/aa_dpi")" = "160" ] || fail "OM/aa_dpi != 160"
[ "$(cat "$IAP2/aa.dpi")" = "160" ] || fail "IAP2/aa.dpi != 160"
[ -f "$IAP2/aa.reconn" ] || fail "aa.reconn not touched on 0->160"
st=$(ctl status)
case "$st" in *'"aa_dpi":160'*) ;; *) fail "status 160: $st" ;; esac

# 3. Re-setting same value (160 -> 160) must NOT touch aa.reconn
rm -f "$IAP2/aa.reconn"
r=$(ctl aa_dpi 160)
case "$r" in *'"ok":true,"aa_dpi":160'*) ;; *) fail "aa_dpi 160 repeat: $r" ;; esac
[ ! -e "$IAP2/aa.reconn" ] || fail "aa.reconn touched when DPI unchanged"

# 4. Change to 140 and 280 -> updates all mirrors and touches aa.reconn
r=$(ctl aa_dpi 140)
case "$r" in *'"ok":true,"aa_dpi":140'*) ;; *) fail "aa_dpi 140: $r" ;; esac
[ "$(cat "$BASE/aa_dpi")" = "140" ] && [ "$(cat "$IAP2/aa.dpi")" = "140" ] || fail "140 mirrors"
[ -f "$IAP2/aa.reconn" ] || fail "aa.reconn not touched on 160->140"

rm -f "$IAP2/aa.reconn"
r=$(ctl aa_dpi 280)
case "$r" in *'"ok":true,"aa_dpi":280'*) ;; *) fail "aa_dpi 280: $r" ;; esac
[ "$(cat "$BASE/aa_dpi")" = "280" ] && [ "$(cat "$OM/aa_dpi")" = "280" ] && [ "$(cat "$IAP2/aa.dpi")" = "280" ] || fail "280 mirrors"
[ -f "$IAP2/aa.reconn" ] || fail "aa.reconn not touched on 140->280"

# 5. Boot-time mirror sync restores /run/iap2bt/aa.dpi from BASE/aa_dpi
rm -f "$IAP2/aa.dpi"
awk '/^    sync_nav_flags\(\) \{/ { f = 1 } f { print } f && /^    \}$/ { exit }' "$ROOT/systemd/ioniqapp-boot.sh" > "$TMP/boot_sync.sh"
(
    BASE="$BASE"
    IONIQAPP_IAP2_RUN="$IAP2"
    export BASE IONIQAPP_IAP2_RUN
    . "$TMP/boot_sync.sh"
    sync_nav_flags
)
[ "$(cat "$IAP2/aa.dpi")" = "280" ] || fail "boot sync did not recreate aa.dpi"

# 6. Out-of-range / invalid values rejected cleanly without touching aa.reconn or active DPI
rm -f "$IAP2/aa.reconn"
for bad in 50 79 401 999 080 -160 abc ""; do
    r=$(ctl aa_dpi "$bad")
    case "$r" in *'"ok":false'*) ;; *) fail "bad aa_dpi '$bad' accepted: $r" ;; esac
done
[ ! -e "$IAP2/aa.reconn" ] || fail "aa.reconn touched on invalid DPI"
[ "$(cat "$BASE/aa_dpi")" = "280" ] || fail "BASE/aa_dpi changed on invalid DPI"

# 7. Reset to Stock (0) without display.conf -> cleans all files + touches aa.reconn
r=$(ctl aa_dpi 0)
case "$r" in *'"ok":true,"aa_dpi":0'*) ;; *) fail "aa_dpi 0: $r" ;; esac
[ ! -e "$BASE/aa_dpi" ] && [ ! -e "$OM/aa_dpi" ] && [ ! -e "$IAP2/aa.dpi" ] || fail "stock reset did not clean files"
[ -f "$IAP2/aa.reconn" ] || fail "aa.reconn not touched on 280->0"

# 8. Fallback read precedence when BASE/aa_dpi is absent:
#    display.conf -> OM/aa_dpi -> IAP2/aa.dpi
printf 'aa_dpi=150\n' > "$OM/display.conf"
st=$(ctl status)
case "$st" in *'"aa_dpi":150'*) ;; *) fail "fallback display.conf: $st" ;; esac

printf '175\n' > "$OM/aa_dpi"
st=$(ctl status)
case "$st" in *'"aa_dpi":175'*) ;; *) fail "fallback OM/aa_dpi: $st" ;; esac

printf '190\n' > "$IAP2/aa.dpi"
st=$(ctl status)
case "$st" in *'"aa_dpi":190'*) ;; *) fail "fallback IAP2/aa.dpi: $st" ;; esac

# 9. Reset to Stock ("stock") when display.conf has aa_dpi=150:
#    leaves display.conf intact, writes explicit 0 override to BASE/aa_dpi & IAP2/aa.dpi
rm -f "$IAP2/aa.reconn"
r=$(ctl aa_dpi stock)
case "$r" in *'"ok":true,"aa_dpi":0'*) ;; *) fail "aa_dpi stock w/ display.conf: $r" ;; esac
[ "$(cat "$BASE/aa_dpi")" = "0" ] || fail "explicit 0 override missing in BASE/aa_dpi"
[ "$(cat "$IAP2/aa.dpi")" = "0" ] || fail "explicit 0 override missing in IAP2/aa.dpi"
[ ! -e "$OM/aa_dpi" ] || fail "OM/aa_dpi not removed on stock reset"
grep -q '^aa_dpi=150$' "$OM/display.conf" || fail "display.conf modified unexpectedly"
[ -f "$IAP2/aa.reconn" ] || fail "aa.reconn not touched on 190->0"
st=$(ctl status)
case "$st" in *'"aa_dpi":0'*) ;; *) fail "status after stock override: $st" ;; esac

echo "aa-dpi.sh: ALL PASS"
