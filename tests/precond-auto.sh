#!/bin/sh
# tests/precond-auto.sh - Auto Preconditioning (Google Maps / Apple Maps) toggle,
# /rw_data/om/aa-precond contract, USB pre-existing marker readback, non-EV rejection,
# and boot-time mirror sync.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

BASE="$TMP/base"
RUN="$TMP/run"
IAP2="$TMP/iap2"
OM="$TMP/om"
mkdir -p "$BASE/bin" "$RUN" "$IAP2" "$OM/iap2"
cp "$ROOT"/backend/*.sh "$ROOT"/backend/lang_*.txt "$BASE/bin/"

export IONIQAPP_BASE="$BASE" IONIQAPP_RUNDIR="$RUN" IONIQAPP_IAP2_RUN="$IAP2" \
    IONIQAPP_OM_DIR="$OM" IONIQAPP_OM_IAP2_DIR="$OM/iap2" IONIQAPP_MOCK=1

ctl() {
    IQ_ACTION=$1 IQ_EXTRA=${2:-} /bin/sh "$BASE/bin/ioniqapp-ctl.sh" </dev/null
}

# 1. Default state (EV vehicle): auto=false, min_soc=20, no files
printf 'VEHICLE=ev\n' > "$BASE/settings.conf"
st=$(ctl status)
case "$st" in *'"precond":{"running":false,"auto":false,"min_soc":20,'*) ;; *) fail "initial status: $st" ;; esac
[ ! -e "$BASE/auto_precond" ] && [ ! -e "$OM/aa-precond" ] || fail "initial files present"

# 2. Pre-existing USB markers /rw_data/om/aa-precond + aa-precond-min-soc -> status reads both back
: > "$OM/aa-precond"
printf '17\n' > "$OM/aa-precond-min-soc"
st=$(ctl status)
case "$st" in *'"precond":{"running":false,"auto":true,"min_soc":17,'*) ;; *) fail "USB marker status: $st" ;; esac
rm -f "$OM/aa-precond-min-soc"

# 3. Toggle OFF clears BOTH /rw_data/om/aa-precond and $BASE/auto_precond
r=$(ctl precond_auto off)
case "$r" in *'"ok":true,"auto":false'*) ;; *) fail "precond_auto off: $r" ;; esac
[ ! -e "$OM/aa-precond" ] && [ ! -e "$BASE/auto_precond" ] || fail "files not removed on off"
st=$(ctl status)
case "$st" in *'"precond":{"running":false,"auto":false,'*) ;; *) fail "status after off: $st" ;; esac

# 4. Toggle ON creates BOTH $BASE/auto_precond=1 and /rw_data/om/aa-precond
r=$(ctl precond_auto on)
case "$r" in *'"ok":true,"auto":true'*) ;; *) fail "precond_auto on: $r" ;; esac
[ "$(cat "$BASE/auto_precond")" = "1" ] || fail "BASE/auto_precond != 1"
[ -f "$OM/aa-precond" ] || fail "OM/aa-precond missing"
st=$(ctl status)
case "$st" in *'"precond":{"running":false,"auto":true,'*) ;; *) fail "status after on: $st" ;; esac

# 5. Boot-time sync restores /rw_data/om/aa-precond if wiped (e.g., bridge reinstall)
rm -f "$OM/aa-precond"
awk '/^    sync_nav_flags\(\) \{/ { f = 1 } f { print } f && /^    \}$/ { exit }' "$ROOT/systemd/ioniqapp-boot.sh" > "$TMP/boot_sync.sh"
(
    BASE="$BASE"
    SETTINGS_FILE="$BASE/settings.conf"
    IONIQAPP_IAP2_RUN="$IAP2"
    IONIQAPP_OM_DIR="$OM"
    export BASE SETTINGS_FILE IONIQAPP_IAP2_RUN IONIQAPP_OM_DIR
    . "$BASE/bin/ioniq-vehicle.sh"
    . "$TMP/boot_sync.sh"
    sync_nav_flags
)
[ -f "$OM/aa-precond" ] || fail "boot sync did not restore OM/aa-precond"

# 6. Numeric 0 / 1 values accepted; bogus value rejected
r=$(ctl precond_auto 0)
case "$r" in *'"ok":true,"auto":false'*) ;; *) fail "precond_auto 0: $r" ;; esac
r=$(ctl precond_auto 1)
case "$r" in *'"ok":true,"auto":true'*) ;; *) fail "precond_auto 1: $r" ;; esac
r=$(ctl precond_auto bogus)
case "$r" in *'"ok":false'*) ;; *) fail "bad precond_auto accepted: $r" ;; esac

# 7. Min SoC presets (17 / 25), mirroring, boot sync, and invalid value rejection (5, 60, 017, abc)
r=$(ctl precond_min_soc 17)
case "$r" in *'"ok":true,"min_soc":17,'*) ;; *) fail "precond_min_soc 17: $r" ;; esac
[ "$(cat "$BASE/auto_precond_min_soc")" = "17" ] || fail "BASE/auto_precond_min_soc != 17"
[ "$(cat "$OM/aa-precond-min-soc")" = "17" ] || fail "OM/aa-precond-min-soc != 17"
st=$(ctl status)
case "$st" in *'"precond":{"running":false,"auto":true,"min_soc":17,'*) ;; *) fail "status after min_soc 17: $st" ;; esac

r=$(ctl precond_min_soc 25)
case "$r" in *'"ok":true,"min_soc":25,'*) ;; *) fail "precond_min_soc 25: $r" ;; esac
[ "$(cat "$BASE/auto_precond_min_soc")" = "25" ] && [ "$(cat "$OM/aa-precond-min-soc")" = "25" ] || fail "min_soc 25 files mismatch"

for bad in 5 60 017 abc ''; do
    r=$(ctl precond_min_soc "$bad")
    case "$r" in *'"ok":false,"error":"invalid_soc"'*) ;; *) fail "bad min_soc '$bad' accepted: $r" ;; esac
done
[ "$(cat "$BASE/auto_precond_min_soc")" = "25" ] || fail "bad min_soc overwrote saved value"

# Boot-time sync restores /rw_data/om/aa-precond-min-soc if wiped
rm -f "$OM/aa-precond-min-soc"
(
    BASE="$BASE"
    SETTINGS_FILE="$BASE/settings.conf"
    IONIQAPP_IAP2_RUN="$IAP2"
    IONIQAPP_OM_DIR="$OM"
    export BASE SETTINGS_FILE IONIQAPP_IAP2_RUN IONIQAPP_OM_DIR
    . "$BASE/bin/ioniq-vehicle.sh"
    . "$TMP/boot_sync.sh"
    sync_nav_flags
)
[ "$(cat "$OM/aa-precond-min-soc" 2>/dev/null || true)" = "25" ] || fail "boot sync did not restore OM/aa-precond-min-soc"

# 8. Non-EV vehicle: status reports auto=false, toggles are rejected by require_ev,
# and boot sync does not recreate /rw_data/om/aa-precond or aa-precond-min-soc
printf 'VEHICLE=other\n' > "$BASE/settings.conf"
st=$(ctl status)
case "$st" in *'"precond":{"running":false,"auto":false,'*) ;; *) fail "non-EV status: $st" ;; esac
r=$(ctl precond_auto on)
case "$r" in *'"ok":false'*) ;; *) fail "non-EV toggle accepted: $r" ;; esac
r=$(ctl precond_min_soc 17)
case "$r" in *'"ok":false'*) ;; *) fail "non-EV min_soc accepted: $r" ;; esac
r=$(ctl precond_max_min 45)
case "$r" in *'"ok":false'*) ;; *) fail "non-EV max_min accepted: $r" ;; esac
rm -f "$OM/aa-precond" "$OM/aa-precond-min-soc"
(
    BASE="$BASE"
    SETTINGS_FILE="$BASE/settings.conf"
    IONIQAPP_IAP2_RUN="$IAP2"
    IONIQAPP_OM_DIR="$OM"
    export BASE SETTINGS_FILE IONIQAPP_IAP2_RUN IONIQAPP_OM_DIR
    . "$BASE/bin/ioniq-vehicle.sh"
    . "$TMP/boot_sync.sh"
    sync_nav_flags
)
[ ! -e "$OM/aa-precond" ] && [ ! -e "$OM/aa-precond-min-soc" ] || fail "non-EV boot sync created OM/aa-precond*"

# 9. Manual preconditioning max duration (#109): 30 / 45 / 60 min + invalid rejection
printf 'VEHICLE=ev\n' > "$BASE/settings.conf"
st=$(ctl status)
case "$st" in *'"max_min":30,"elapsed_s":0,"max_s":1800}'*) ;; *) fail "default max_min status: $st" ;; esac
r=$(ctl precond_max_min 45)
case "$r" in *'"ok":true,"max_min":45,"max_s":2700,'*) ;; *) fail "precond_max_min 45: $r" ;; esac
[ "$(cat "$BASE/precond_max_min")" = "45" ] || fail "BASE/precond_max_min != 45"
st=$(ctl status)
case "$st" in *'"max_min":45,"elapsed_s":0,"max_s":2700}'*) ;; *) fail "status after max_min 45: $st" ;; esac
r=$(ctl precond_max_min 60)
case "$r" in *'"ok":true,"max_min":60,"max_s":3600,'*) ;; *) fail "precond_max_min 60: $r" ;; esac
for bad in 15 20 90 abc ''; do
    r=$(ctl precond_max_min "$bad")
    case "$r" in *'"ok":false,"error":"invalid_max_min"'*) ;; *) fail "bad max_min '$bad' accepted: $r" ;; esac
done
[ "$(cat "$BASE/precond_max_min")" = "60" ] || fail "bad max_min overwrote saved value"
r=$(ctl precond_max_min 30)
case "$r" in *'"ok":true,"max_min":30,"max_s":1800,'*) ;; *) fail "precond_max_min 30: $r" ;; esac

echo "precond-auto.sh: ALL PASS"
