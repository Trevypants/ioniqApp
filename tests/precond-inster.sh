#!/bin/sh
# tests/precond-inster.sh - Verify Hyundai Inster (car_type=85 / AX_E)
# vs E-GMP battery preconditioning UART wire frames and strict safety gating (#17).
set -eu

REPO=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
PC="$REPO/backend/ioniq-precond.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

hex_dump() {
    od -An -tx1 -v "$1" | tr -s ' \n' ' ' | sed 's/^ //; s/ $//'
}

# Expected 16-byte UART frames: AA 04 00 0B <id_hi> <id_lo> 08 <d0..d7> <xor(bytes[0..14])>
EGMP_ON="aa 04 00 0b 04 ed 08 ff 00 00 00 00 09 90 00 22"
EGMP_EVT_START="aa 04 00 0b 00 c7 08 ff 00 00 40 03 00 00 00 d6"
EGMP_EVT_INVAL="aa 04 00 0b 00 c7 08 ff 00 00 e0 07 00 00 00 72"
EGMP_OFF="aa 04 00 0b 04 ed 08 ff 00 00 00 00 ff ff 1f a4"
EGMP_EVT_CANCEL="aa 04 00 0b 00 c7 08 ff 00 00 00 00 00 00 00 95"

INSTER_558_ON="aa 04 00 0b 05 58 08 ff 00 00 00 00 00 60 60 0f"
INSTER_227_ON="aa 04 00 0b 02 27 08 ff 00 00 02 60 00 00 00 15"
INSTER_558_OFF="aa 04 00 0b 05 58 08 ff 00 00 00 00 ff ff f8 f7"
INSTER_227_OFF="aa 04 00 0b 02 27 08 ff 00 00 00 00 00 00 00 77"

# 1. E-GMP car (vv=38 IONIQ 5 & vv=62 IONIQ 6, WITH shared "Model Code": "SWN05LGH" in VBTConfig.json, #118)
# MUST transmit 0x4ED + 0x0C7 and NEVER 0x558 / 0x227, both with vehicle_vv cached and without vehicle_vv!
mkdir -p "$TMP/egmp/base" "$TMP/egmp/run"
printf '8\n' > "$TMP/egmp/base/vehicle_et"
printf '38\n' > "$TMP/egmp/base/vehicle_vv"
printf '5W.XXX.S5W_L.001.001.260128\n' > "$TMP/egmp/ver.txt"
printf '{"Model Code" : "SWN05LGH", "Default Device Name" : "Ioniq 5"}\n' > "$TMP/egmp/vbt.json"
: > "$TMP/egmp/tty.bin"

IONIQAPP_BASE="$TMP/egmp/base" IONIQAPP_RUNDIR="$TMP/egmp/run" \
    IONIQAPP_PRECOND_OWN="$TMP/egmp/own" IONIQAPP_TTY_FILE="$TMP/egmp/tty.bin" \
    IONIQ_VBT_JSON="$TMP/egmp/vbt.json" IONIQAPP_ETC_VER="$TMP/egmp/ver.txt" \
    IONIQAPP_PRECOND_TICKS=1 IONIQAPP_PRECOND_SLEEP=0 IONIQAPP_PRECOND_STOP_DELAY=0 \
    sh "$PC" session

GOT_EGMP=$(hex_dump "$TMP/egmp/tty.bin")
WANT_EGMP="$EGMP_ON $EGMP_EVT_START $EGMP_EVT_INVAL $EGMP_ON $EGMP_OFF $EGMP_EVT_CANCEL $EGMP_EVT_INVAL"
[ "$GOT_EGMP" = "$WANT_EGMP" ] || fail "E-GMP (vv=38 SWN05LGH) frames mismatch:\ngot : $GOT_EGMP\nwant: $WANT_EGMP"

# 1b. E-GMP car WITHOUT cached vehicle_vv (e.g. headless before HMI cache) and shared "Model Code": "SWN05LGH"
rm -f "$TMP/egmp/base/vehicle_vv"
: > "$TMP/egmp/tty.bin"
IONIQAPP_BASE="$TMP/egmp/base" IONIQAPP_RUNDIR="$TMP/egmp/run" \
    IONIQAPP_PRECOND_OWN="$TMP/egmp/own" IONIQAPP_TTY_FILE="$TMP/egmp/tty.bin" \
    IONIQ_VBT_JSON="$TMP/egmp/vbt.json" IONIQAPP_ETC_VER="$TMP/egmp/ver.txt" \
    IONIQAPP_PRECOND_TICKS=1 IONIQAPP_PRECOND_SLEEP=0 IONIQAPP_PRECOND_STOP_DELAY=0 \
    sh "$PC" session
GOT_EGMP_NOVV=$(hex_dump "$TMP/egmp/tty.bin")
[ "$GOT_EGMP_NOVV" = "$WANT_EGMP" ] || fail "E-GMP (no vv, SWN05LGH + Ioniq 5) frames mismatch:\ngot : $GOT_EGMP_NOVV\nwant: $WANT_EGMP"
printf '62\n' > "$TMP/egmp/base/vehicle_vv"

# 2. Inster detected via car_type=85 (vehicle_vv=85), even with generic 5W.XXX version.txt
mkdir -p "$TMP/ins1/base" "$TMP/ins1/run"
printf '8\n' > "$TMP/ins1/base/vehicle_et"
printf '85\n' > "$TMP/ins1/base/vehicle_vv"
printf '5W.XXX.S5W_L.001.001.260128\n' > "$TMP/ins1/ver.txt"
printf '{"Default Device Name":"Hyundai"}\n' > "$TMP/ins1/vbt.json"
: > "$TMP/ins1/tty.bin"

IONIQAPP_BASE="$TMP/ins1/base" IONIQAPP_RUNDIR="$TMP/ins1/run" \
    IONIQAPP_PRECOND_OWN="$TMP/ins1/own" IONIQAPP_TTY_FILE="$TMP/ins1/tty.bin" \
    IONIQ_VBT_JSON="$TMP/ins1/vbt.json" IONIQAPP_ETC_VER="$TMP/ins1/ver.txt" \
    IONIQAPP_PRECOND_TICKS=2 IONIQAPP_PRECOND_SLEEP=0 IONIQAPP_PRECOND_STOP_DELAY=0 \
    sh "$PC" session

GOT_INS1=$(hex_dump "$TMP/ins1/tty.bin")
WANT_INS1="$INSTER_558_ON $INSTER_227_ON $INSTER_558_ON $INSTER_558_ON $INSTER_558_OFF $INSTER_227_OFF"
[ "$GOT_INS1" = "$WANT_INS1" ] || fail "Inster (vv=85) frames mismatch:\ngot : $GOT_INS1\nwant: $WANT_INS1"

# 3. Inster detected via VBTConfig.json Default Device Name "Inster" (without vehicle_vv cache)
mkdir -p "$TMP/ins2/base" "$TMP/ins2/run"
printf '8\n' > "$TMP/ins2/base/vehicle_et"
printf '5W.XXX.S5W_L.001.001.260128\n' > "$TMP/ins2/ver.txt"
printf '{"Model Code" : "SWN05LGH", "Default Device Name" : "Inster"}\n' > "$TMP/ins2/vbt.json"
: > "$TMP/ins2/tty.bin"

IONIQAPP_BASE="$TMP/ins2/base" IONIQAPP_RUNDIR="$TMP/ins2/run" \
    IONIQAPP_PRECOND_OWN="$TMP/ins2/own" IONIQAPP_TTY_FILE="$TMP/ins2/tty.bin" \
    IONIQ_VBT_JSON="$TMP/ins2/vbt.json" IONIQAPP_ETC_VER="$TMP/ins2/ver.txt" \
    IONIQAPP_PRECOND_TICKS=1 IONIQAPP_PRECOND_SLEEP=0 IONIQAPP_PRECOND_STOP_DELAY=0 \
    sh "$PC" session

GOT_INS2=$(hex_dump "$TMP/ins2/tty.bin")
WANT_INS2="$INSTER_558_ON $INSTER_227_ON $INSTER_558_ON $INSTER_558_OFF $INSTER_227_OFF"
[ "$GOT_INS2" = "$WANT_INS2" ] || fail "Inster (Default Device Name Inster) frames mismatch:\ngot : $GOT_INS2\nwant: $WANT_INS2"

# 4. Inster detected via /etc/version.txt AX_E.*
mkdir -p "$TMP/ins3/base" "$TMP/ins3/run"
printf '8\n' > "$TMP/ins3/base/vehicle_et"
printf 'AX_E.EUR.S5W_L.001.001.260820\n' > "$TMP/ins3/ver.txt"
: > "$TMP/ins3/tty.bin"

IONIQAPP_BASE="$TMP/ins3/base" IONIQAPP_RUNDIR="$TMP/ins3/run" \
    IONIQAPP_PRECOND_OWN="$TMP/ins3/own" IONIQAPP_TTY_FILE="$TMP/ins3/tty.bin" \
    IONIQ_VBT_JSON="$TMP/ins3/missing.json" IONIQAPP_ETC_VER="$TMP/ins3/ver.txt" \
    IONIQAPP_PRECOND_TICKS=1 IONIQAPP_PRECOND_SLEEP=0 IONIQAPP_PRECOND_STOP_DELAY=0 \
    sh "$PC" session

GOT_INS3=$(hex_dump "$TMP/ins3/tty.bin")
[ "$GOT_INS3" = "$WANT_INS2" ] || fail "Inster (AX_E) frames mismatch:\ngot : $GOT_INS3\nwant: $WANT_INS2"

# 5. Manual max duration 45 min (#109): E-GMP re-arms once at 30 min boundary; Maps session stays at 30 min
printf '45\n' > "$TMP/egmp/base/precond_max_min"
: > "$TMP/egmp/tty.bin"
IONIQAPP_BASE="$TMP/egmp/base" IONIQAPP_RUNDIR="$TMP/egmp/run" \
    IONIQAPP_PRECOND_OWN="$TMP/egmp/own" IONIQAPP_TTY_FILE="$TMP/egmp/tty.bin" \
    IONIQ_VBT_JSON="$TMP/egmp/vbt.json" IONIQAPP_ETC_VER="$TMP/egmp/ver.txt" \
    IONIQAPP_PRECOND_TICKS=3 IONIQAPP_PRECOND_SLEEP=0 IONIQAPP_PRECOND_STOP_DELAY=0 \
    IONIQAPP_PRECOND_REARM_TICK=2 \
    sh "$PC" session
GOT_REARM=$(hex_dump "$TMP/egmp/tty.bin")
WANT_REARM="$EGMP_ON $EGMP_EVT_START $EGMP_EVT_INVAL $EGMP_ON $EGMP_ON $EGMP_EVT_START $EGMP_EVT_INVAL $EGMP_ON $EGMP_OFF $EGMP_EVT_CANCEL $EGMP_EVT_INVAL"
[ "$GOT_REARM" = "$WANT_REARM" ] || fail "E-GMP 45m re-arm frames mismatch:\ngot : $GOT_REARM\nwant: $WANT_REARM"
grep -q '30 min cycle boundary - re-arming preconditioning up to 45 min' "$TMP/egmp/base/logs/precond.log" || fail "missing 30m re-arm log"
grep -q '45 min limit reached - auto-cancelling' "$TMP/egmp/base/logs/precond.log" || fail "missing 45m limit log"

# 5b. Maps session ignores 45 min manual setting -> stays at 30 min (zero re-arm pulse!)
: > "$TMP/egmp/tty.bin"
PRECOND_SOURCE=maps IONIQAPP_BASE="$TMP/egmp/base" IONIQAPP_RUNDIR="$TMP/egmp/run" \
    IONIQAPP_PRECOND_OWN="$TMP/egmp/own" IONIQAPP_TTY_FILE="$TMP/egmp/tty.bin" \
    IONIQ_VBT_JSON="$TMP/egmp/vbt.json" IONIQAPP_ETC_VER="$TMP/egmp/ver.txt" \
    IONIQAPP_PRECOND_TICKS=3 IONIQAPP_PRECOND_SLEEP=0 IONIQAPP_PRECOND_STOP_DELAY=0 \
    IONIQAPP_PRECOND_REARM_TICK=2 \
    sh "$PC" session
GOT_MAPS=$(hex_dump "$TMP/egmp/tty.bin")
WANT_MAPS="$EGMP_ON $EGMP_EVT_START $EGMP_EVT_INVAL $EGMP_ON $EGMP_ON $EGMP_ON $EGMP_OFF $EGMP_EVT_CANCEL $EGMP_EVT_INVAL"
[ "$GOT_MAPS" = "$WANT_MAPS" ] || fail "Maps 30m session should not re-arm:\ngot : $GOT_MAPS\nwant: $WANT_MAPS"
grep -q '30 min limit reached - auto-cancelling' "$TMP/egmp/base/logs/precond.log" || fail "Maps session did not log 30 min limit"

# 5c. Inster 60 min manual session re-arms once at 30 min boundary
printf '60\n' > "$TMP/ins1/base/precond_max_min"
: > "$TMP/ins1/tty.bin"
IONIQAPP_BASE="$TMP/ins1/base" IONIQAPP_RUNDIR="$TMP/ins1/run" \
    IONIQAPP_PRECOND_OWN="$TMP/ins1/own" IONIQAPP_TTY_FILE="$TMP/ins1/tty.bin" \
    IONIQ_VBT_JSON="$TMP/ins1/vbt.json" IONIQAPP_ETC_VER="$TMP/ins1/ver.txt" \
    IONIQAPP_PRECOND_TICKS=3 IONIQAPP_PRECOND_SLEEP=0 IONIQAPP_PRECOND_STOP_DELAY=0 \
    IONIQAPP_PRECOND_REARM_TICK=2 \
    sh "$PC" session
GOT_INS_REARM=$(hex_dump "$TMP/ins1/tty.bin")
WANT_INS_REARM="$INSTER_558_ON $INSTER_227_ON $INSTER_558_ON $INSTER_558_ON $INSTER_227_ON $INSTER_558_ON $INSTER_558_OFF $INSTER_227_OFF"
[ "$GOT_INS_REARM" = "$WANT_INS_REARM" ] || fail "Inster 60m re-arm frames mismatch:\ngot : $GOT_INS_REARM\nwant: $WANT_INS_REARM"

echo "precond-inster.sh: ALL PASS"
