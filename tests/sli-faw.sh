#!/bin/sh
# tests/sli-faw.sh - Regression tests for Issue #96 (Auto-Disable Forward Attention Warning on Ignition)
# and shared Q_Appsetting_TopBar_New.qml overlay lifecycle with SLI.
set -eu

REPO=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TMP=$(mktemp -d)

cleanup() {
    if [ -f "$TMP/run/sli.pgid" ]; then
        _p=$(cat "$TMP/run/sli.pgid" 2>/dev/null || true)
        [ -n "$_p" ] && { kill -TERM "-$_p" 2>/dev/null || kill "$_p" 2>/dev/null || true; }
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

export IONIQAPP_BASE="$TMP/base"
export IONIQAPP_RUNDIR="$TMP/run"
export IONIQAPP_APPSETUP_SHARE="$TMP/appsetup"
export IONIQAPP_VER_DIR="$TMP/ver"
export IONIQAPP_ETC_VER="$TMP/etc-version.txt"
export IONIQAPP_MOUNTS_FILE="$TMP/mounts"
export IONIQAPP_MOCK=1
export IONIQAPP_ALLOW_MOCK_MOUNT=1
mkdir -p "$IONIQAPP_BASE" "$IONIQAPP_RUNDIR" "$IONIQAPP_VER_DIR" \
         "$IONIQAPP_APPSETUP_SHARE/qml_eco3.0/components/mainComponents"
: > "$IONIQAPP_MOUNTS_FILE"

TB="$IONIQAPP_APPSETUP_SHARE/qml_eco3.0/components/mainComponents/Q_Appsetting_TopBar_New.qml"
cat > "$TB" <<'EOF'
import QtQuick 2.0
import AppSetting_Enum 1.0
Item {
    id: rootTopBar
    width: 1920; height: 90
}
EOF
cp "$TB" "$TMP/TopBar.orig"

cat > "$TMP/mock-mount" <<EOF
#!/bin/sh
# mock mount --bind <src> <dst>
src="\$2"; dst="\$3"
cp -f "\$src" "\$dst"
grep -qxF "\$dst" "$IONIQAPP_MOUNTS_FILE" 2>/dev/null || echo "\$dst" >> "$IONIQAPP_MOUNTS_FILE"
EOF
cat > "$TMP/mock-umount" <<EOF
#!/bin/sh
# mock umount [-l] <dst>
[ "\$1" = "-l" ] && shift
dst="\$1"
cp -f "$TMP/TopBar.orig" "\$dst"
grep -vxF "\$dst" "$IONIQAPP_MOUNTS_FILE" > "$IONIQAPP_MOUNTS_FILE.n" 2>/dev/null || : > "$IONIQAPP_MOUNTS_FILE.n"
mv -f "$IONIQAPP_MOUNTS_FILE.n" "$IONIQAPP_MOUNTS_FILE"
EOF
chmod 755 "$TMP/mock-mount" "$TMP/mock-umount"
export IONIQAPP_MOUNT_CMD="$TMP/mock-mount"
export IONIQAPP_UMOUNT_CMD="$TMP/mock-umount"

SLI="$REPO/backend/ioniq-sli.sh"

# 1. Enable FAW alone -> mounts shared TopBar overlay with ioniqFawBridge, starts watcher, writes faw_off:true
OUT=$(sh "$SLI" faw_on)
[ "$OUT" = "on" ] || fail "faw_on returned $OUT"
grep -q 'ioniqFawBridge' "$TB" || fail "faw_on did not mount ioniqFawBridge into TopBar"
grep -q 'Q_Appsetting_TopBar_New.qml' "$IONIQAPP_MOUNTS_FILE" || fail "TopBar not recorded as mounted"
grep -q '"target":"disabled"' "$IONIQAPP_RUNDIR/sli.json" || fail "sli.json target should stay disabled"
grep -q '"faw_off":true' "$IONIQAPP_RUNDIR/sli.json" || fail "sli.json faw_off should be true"
[ "$(sh "$SLI" watcher_state)" = "running" ] || fail "watcher not running after faw_on"

# 2. Enable SLI oem alongside FAW -> keeps overlay mounted and sets both active
OUT=$(sh "$SLI" oem)
[ "$OUT" = "oem" ] || fail "oem returned $OUT"
grep -q '"target":"auto"' "$IONIQAPP_RUNDIR/sli.json" || fail "sli.json target should be auto"
grep -q '"faw_off":true' "$IONIQAPP_RUNDIR/sli.json" || fail "sli.json faw_off lost after sli oem"

# 3. Disable SLI while FAW stays ON -> MUST keep TopBar mounted & watcher running
OUT=$(sh "$SLI" off)
[ "$OUT" = "off" ] || fail "sli off returned $OUT"
grep -q 'ioniqFawBridge' "$TB" || fail "sli off unmounted TopBar while FAW is still enabled"
[ "$(sh "$SLI" watcher_state)" = "running" ] || fail "sli off stopped watcher while FAW is still enabled"
grep -q '"target":"disabled"' "$IONIQAPP_RUNDIR/sli.json" || fail "sli.json target should be disabled"
grep -q '"faw_off":true' "$IONIQAPP_RUNDIR/sli.json" || fail "sli.json faw_off should stay true"

# 4. Disable FAW while SLI is OFF -> unmounts TopBar and stops watcher cleanly
WATCHER=$(cat "$IONIQAPP_RUNDIR/sli.pgid")
OUT=$(sh "$SLI" faw_off)
[ "$OUT" = "off" ] || fail "faw_off returned $OUT"
! grep -q 'ioniqFawBridge' "$TB" || fail "faw_off left TopBar mounted when both SLI & FAW are off"
[ "$(sh "$SLI" watcher_state)" = "stopped" ] || fail "watcher still running when both SLI & FAW are off"
n=0
while kill -0 "$WATCHER" 2>/dev/null; do
    n=$((n + 1)); [ "$n" -le 30 ] || { kill -9 "$WATCHER"; fail "the stopped watcher is still alive (its TERM trap runs itself again)"; }
    sleep 0.1 2>/dev/null || sleep 1
done
grep -q '"faw_off":false' "$IONIQAPP_RUNDIR/sli.json" || fail "sli.json faw_off should be false"

# 5. Pre-reboot CAN fallback verification (mock busctl, TopBar NOT live)
BUS_LOG="$TMP/busctl.log"
cat > "$TMP/mock-busctl" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$BUS_LOG"
EOF
chmod 755 "$TMP/mock-busctl"
export IONIQAPP_BUSCTL_BIN="$TMP/mock-busctl"

# 5a. Hyundai Inster (AX_E, 2D/3DLow) -> 0x00DB d3=0x40 (64) + zero release
: > "$BUS_LOG"
printf 'AX_E.EUR.S5W_L.001.001.260820\n' > "$IONIQAPP_ETC_VER"
RES=$(IONIQAPP_ALLOW_MOCK_CAN=1 sh "$SLI" faw_trigger --force)
[ "$RES" = "ok:can_00db" ] || fail "Inster FAW fallback expected ok:can_00db, got $RES"
grep -q 'SetUSMInitialRequest' "$BUS_LOG" || fail "missing SetUSMInitialRequest"
grep -q 'SetCANMicomRecv ay 11 0 219 8 0 0 0 64 0 0 0 0' "$BUS_LOG" || fail "missing 0x00DB OFF pulse: $(cat "$BUS_LOG")"
grep -q 'SetCANMicomRecv ay 11 0 219 8 0 0 0 0 0 0 0 0' "$BUS_LOG" || fail "missing 0x00DB zero-release pulse: $(cat "$BUS_LOG")"

# 5b. Hyundai IONIQ 6 (CE_E, 3DHigh/H3rd) -> 0x04C2 d3=0x01 + zero release
: > "$BUS_LOG"
printf 'CE_E.EUR.S5W_L.001.001.260820\n' > "$IONIQAPP_ETC_VER"
RES=$(IONIQAPP_ALLOW_MOCK_CAN=1 sh "$SLI" faw_trigger --force)
[ "$RES" = "ok:can_04c2" ] || fail "IONIQ 6 FAW fallback expected ok:can_04c2, got $RES"
grep -q 'SetCANMicomRecv ay 11 4 194 8 0 0 0 1 0 0 0 0' "$BUS_LOG" || fail "missing 0x04C2 OFF pulse: $(cat "$BUS_LOG")"
grep -q 'SetCANMicomRecv ay 11 4 194 8 0 0 0 0 0 0 0 0' "$BUS_LOG" || fail "missing 0x04C2 zero-release pulse: $(cat "$BUS_LOG")"

# 5c. TopBar LIVE + known Inster (AX_E) MUST STILL transmit direct 0x00DB OFF CAN pulse (#96)
: > "$BUS_LOG"
printf 'AX_E.EUR.S5W_L.001.001.260820\n' > "$IONIQAPP_ETC_VER"
printf '1\n' > "$IONIQAPP_RUNDIR/sli.topbar_live"
echo "$TB" >> "$IONIQAPP_MOUNTS_FILE"
RES=$(IONIQAPP_ALLOW_MOCK_CAN=1 sh "$SLI" faw_trigger --force)
[ "$RES" = "ok:can_00db" ] || fail "topbar_live Inster expected ok:can_00db, got $RES"
grep -q 'SetCANMicomRecv ay 11 0 219 8 0 0 0 64 0 0 0 0' "$BUS_LOG" || fail "topbar_live skipped 0x00DB OFF pulse: $(cat "$BUS_LOG")"
grep -q 'SetCANMicomRecv ay 11 0 219 8 0 0 0 0 0 0 0 0' "$BUS_LOG" || fail "topbar_live skipped 0x00DB zero-release pulse: $(cat "$BUS_LOG")"

# 5d. Unknown model + TopBar LIVE -> zero SetCANMicomRecv frames, returns ok:oem_bridge
: > "$BUS_LOG"
printf 'ZZ_E.EUR.S5W_L.001.001.260820\n' > "$IONIQAPP_ETC_VER"
RES=$(IONIQAPP_ALLOW_MOCK_CAN=1 sh "$SLI" faw_trigger --force)
[ "$RES" = "ok:oem_bridge" ] || fail "unknown model with topbar_live expected ok:oem_bridge, got $RES"
! grep -q 'SetCANMicomRecv' "$BUS_LOG" || fail "unknown model must not transmit raw CAN: $(cat "$BUS_LOG")"

# 5e. Unknown model + TopBar NOT live -> zero SetCANMicomRecv frames, returns ok:needs_reboot
rm -f "$IONIQAPP_RUNDIR/sli.topbar_live"
: > "$IONIQAPP_MOUNTS_FILE"
: > "$BUS_LOG"
RES=$(IONIQAPP_ALLOW_MOCK_CAN=1 sh "$SLI" faw_trigger --force)
[ "$RES" = "ok:needs_reboot" ] || fail "unknown model expected ok:needs_reboot, got $RES"
! grep -q 'SetCANMicomRecv' "$BUS_LOG" || fail "unknown model must not transmit raw CAN: $(cat "$BUS_LOG")"

# 5f. the car refuses the frames -> not "ok", and not remembered as sent
printf 'AX_E.EUR.S5W_L.001.001.260820\n' > "$IONIQAPP_ETC_VER"
printf '#!/bin/sh\nexit 1\n' > "$TMP/mock-busctl"
cp "$TMP/mock-busctl" "$IONIQAPP_RUNDIR/AppHomeScreen"; rm -f "$IONIQAPP_RUNDIR/faw.last"
RES=$(IONIQAPP_ALLOW_MOCK_CAN=1 sh "$SLI" faw_trigger --force || true)
[ "$RES" = "err:not_sent" ] || fail "refused FAW frames expected err:not_sent, got $RES"
[ ! -e "$IONIQAPP_RUNDIR/faw.last" ] || fail "refused FAW frames remembered as sent"

# 6. ioniqapp-ctl.sh faw_set / faw_trigger / status JSON
CTL="$REPO/backend/ioniqapp-ctl.sh"
R1=$(IONIQAPP_BASE="$IONIQAPP_BASE" IONIQAPP_RUNDIR="$IONIQAPP_RUNDIR" IONIQAPP_MOCK=1 IQ_EXTRA=on sh "$CTL" faw_set)
case "$R1" in
    *'"ok":true,"enabled":true'*) ;;
    *) fail "ctl faw_set on failed: $R1" ;;
esac
ST=$(IONIQAPP_BASE="$IONIQAPP_BASE" IONIQAPP_RUNDIR="$IONIQAPP_RUNDIR" IONIQAPP_MOCK=1 sh "$CTL" status)
case "$ST" in
    *'"faw":{"enabled":true,"last_event":"'*) ;;
    *) fail "status JSON missing faw enabled: $ST" ;;
esac
R2=$(IONIQAPP_BASE="$IONIQAPP_BASE" IONIQAPP_RUNDIR="$IONIQAPP_RUNDIR" IONIQAPP_MOCK=1 sh "$CTL" faw_trigger)
case "$R2" in
    *'"ok":true,"result":"ok:mock"'*) ;;
    *) fail "ctl faw_trigger failed: $R2" ;;
esac
R3=$(IONIQAPP_BASE="$IONIQAPP_BASE" IONIQAPP_RUNDIR="$IONIQAPP_RUNDIR" IONIQAPP_MOCK=1 IQ_EXTRA=off sh "$CTL" faw_set)
case "$R3" in
    *'"ok":true,"enabled":false'*) ;;
    *) fail "ctl faw_set off failed: $R3" ;;
esac

# 7. HUD Auto-Brightness (#104): TopBar lifecycle, CAN fallback (0x0067 / 0x04AA / Inster no_hud), ctl API
cat > "$TMP/mock-busctl" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$BUS_LOG"
EOF
chmod 755 "$TMP/mock-busctl"
cp "$TMP/mock-busctl" "$IONIQAPP_RUNDIR/AppHomeScreen"

OUT=$(sh "$SLI" hud_config cluster 2 18 5)
[ "$OUT" = "cluster" ] || fail "hud_config cluster returned $OUT"
grep -q 'id: ioniqHudBridge' "$TB" || fail "hud_config did not mount ioniqHudBridge into TopBar"
grep -q '"hud_mode":"cluster","hud_offset":2,"hud_day":18,"hud_night":5' "$IONIQAPP_RUNDIR/sli.json" || fail "sli.json missing hud fields: $(cat "$IONIQAPP_RUNDIR/sli.json")"
[ "$(sh "$SLI" watcher_state)" = "running" ] || fail "watcher not running after hud_config cluster"

# 7a. Upgrade refresh check: TopBar with old FAW bridge lacking ioniqHudBridge must be refreshed
cat > "$TB" <<'EOF'
import QtQuick 2.0
import AppSetting_Enum 1.0
Item {
    id: rootTopBar
    /* === GEN5W_IONIQ_SLI_BRIDGE_START === */
    Item { id: ioniqFawBridge }
    /* === GEN5W_IONIQ_SLI_BRIDGE_END === */
}
EOF
sh "$SLI" hud_apply >/dev/null
grep -q 'id: ioniqHudBridge' "$TB" || fail "hud_apply did not refresh legacy TopBar bind-mount"

# 7b. Day/Night pre-reboot CAN fallback (TopBar NOT live): IONIQ 5 (NE_E) -> 0x0067 level 5 (raw=4, b5=39)
sh "$SLI" hud_config daynight 0 18 5 >/dev/null
rm -f "$IONIQAPP_RUNDIR/sli.topbar_live"
export IONIQAPP_GUI_THEME_NIGHT_FILE="$TMP/GUI_THEME_NIGHT"
export IONIQAPP_GUI_THEME_DAY_FILE="$TMP/GUI_THEME_DAY"
: > "$IONIQAPP_GUI_THEME_NIGHT_FILE"
rm -f "$IONIQAPP_GUI_THEME_DAY_FILE"
: > "$BUS_LOG"
printf 'NE_E.EUR.S5W_L.001.001.260820\n' > "$IONIQAPP_ETC_VER"
RES=$(IONIQAPP_ALLOW_MOCK_CAN=1 sh "$SLI" hud_trigger)
[ "$RES" = "ok:can_0067_5" ] || fail "IONIQ 5 HUD night expected ok:can_0067_5, got $RES"
grep -q 'SetCANMicomRecv ay 11 0 103 8 0 3 0 0 124 39 192 0' "$BUS_LOG" || fail "missing 0x0067 active frame: $(cat "$BUS_LOG")"
grep -q 'SetCANMicomRecv ay 11 0 103 8 0 3 0 0 124 255 192 0' "$BUS_LOG" || fail "missing 0x0067 sentinel release frame: $(cat "$BUS_LOG")"
! grep -q 'SetCANMicomRecv ay 11 0 103 8 0 0 0 0 0 0 0 0' "$BUS_LOG" || fail "0x0067 must never emit all-zero release frame (#119): $(cat "$BUS_LOG")"

# 7c. Day/Night pre-reboot CAN fallback (TopBar NOT live): IONIQ 6 / EV6 (CE_E / CV_E) -> 0x04AA level 18 (raw=17, b5=241)
rm -f "$IONIQAPP_GUI_THEME_NIGHT_FILE"
: > "$IONIQAPP_GUI_THEME_DAY_FILE"
: > "$BUS_LOG"
printf 'CE_E.EUR.S5W_L.001.001.260820\n' > "$IONIQAPP_ETC_VER"
RES=$(IONIQAPP_ALLOW_MOCK_CAN=1 sh "$SLI" hud_trigger)
[ "$RES" = "ok:can_04aa_18" ] || fail "IONIQ 6 HUD day expected ok:can_04aa_18, got $RES"
grep -q 'SetCANMicomRecv ay 11 4 170 8 0 192 0 0 62 241 3 0' "$BUS_LOG" || fail "missing 0x04AA active frame: $(cat "$BUS_LOG")"
grep -q 'SetCANMicomRecv ay 11 4 170 8 0 192 0 0 62 255 3 0' "$BUS_LOG" || fail "missing 0x04AA sentinel release frame: $(cat "$BUS_LOG")"
! grep -q 'SetCANMicomRecv ay 11 4 170 8 0 0 0 0 0 0 0 0' "$BUS_LOG" || fail "0x04AA must never emit all-zero release frame (#119): $(cat "$BUS_LOG")"

# 7c2. When TopBar bridge IS live, daynight delegates to native AppSetup QML bridge (zero raw CAN TX)
printf '1\n' > "$IONIQAPP_RUNDIR/sli.topbar_live"
grep -qxF "$TB" "$IONIQAPP_MOUNTS_FILE" 2>/dev/null || echo "$TB" >> "$IONIQAPP_MOUNTS_FILE"
: > "$BUS_LOG"
RES=$(IONIQAPP_ALLOW_MOCK_CAN=1 sh "$SLI" hud_trigger)
[ "$RES" = "ok:oem_bridge" ] || fail "HUD trigger with live TopBar expected ok:oem_bridge, got $RES"
grep -q 'SetUSMInitialRequest' "$BUS_LOG" || fail "live TopBar HUD trigger did not prime USM sync"
! grep -q 'SetCANMicomRecv' "$BUS_LOG" || fail "live TopBar HUD trigger must not duplicate raw CAN TX: $(cat "$BUS_LOG")"
rm -f "$IONIQAPP_RUNDIR/sli.topbar_live"

# 7d. Inster (AX_E) has no HUD -> skipped with zero SetCANMicomRecv
: > "$BUS_LOG"
printf 'AX_E.EUR.S5W_L.001.001.260820\n' > "$IONIQAPP_ETC_VER"
RES=$(IONIQAPP_ALLOW_MOCK_CAN=1 sh "$SLI" hud_trigger)
[ "$RES" = "ok:no_hud" ] || fail "Inster HUD expected ok:no_hud, got $RES"
! grep -q 'SetCANMicomRecv' "$BUS_LOG" || fail "Inster must not send HUD CAN frames: $(cat "$BUS_LOG")"

# 7e. ioniqapp-ctl.sh hud_set + status + off unmounts TopBar
RH1=$(IONIQAPP_BASE="$IONIQAPP_BASE" IONIQAPP_RUNDIR="$IONIQAPP_RUNDIR" IONIQAPP_MOCK=1 IQ_EXTRA="mode:cluster,offset:-2,day:17,night:4" sh "$CTL" hud_set)
case "$RH1" in
    *'"ok":true,"mode":"cluster","offset":-2,"day":17,"night":4'*) ;;
    *) fail "ctl hud_set cluster failed: $RH1" ;;
esac
STH=$(IONIQAPP_BASE="$IONIQAPP_BASE" IONIQAPP_RUNDIR="$IONIQAPP_RUNDIR" IONIQAPP_MOCK=1 sh "$CTL" status)
case "$STH" in
    *'"hud":{"mode":"cluster","offset":-2,"day":17,"night":4,"last_event":"'*) ;;
    *) fail "status JSON missing hud block: $STH" ;;
esac
RHBAD=$(IONIQAPP_BASE="$IONIQAPP_BASE" IONIQAPP_RUNDIR="$IONIQAPP_RUNDIR" IONIQAPP_MOCK=1 IQ_EXTRA="day:99" sh "$CTL" hud_set)
case "$RHBAD" in
    *'"ok":false,"error":"invalid_hud"'*) ;;
    *) fail "invalid hud day should be rejected: $RHBAD" ;;
esac
RH2=$(IONIQAPP_BASE="$IONIQAPP_BASE" IONIQAPP_RUNDIR="$IONIQAPP_RUNDIR" IONIQAPP_MOCK=1 IQ_EXTRA="mode:off" sh "$CTL" hud_set)
case "$RH2" in
    *'"ok":true,"mode":"off"'*) ;;
    *) fail "ctl hud_set off failed: $RH2" ;;
esac
! grep -q 'id: ioniqHudBridge' "$TB" || fail "hud_set off left TopBar mounted when SLI/FAW/HUD all off"
[ "$(sh "$SLI" watcher_state)" = "stopped" ] || fail "watcher still running when SLI/FAW/HUD all off"

# 8. sli.boot reboot_pending flag when OEM or CAN is enabled before TopBar is live
rm -f "$IONIQAPP_RUNDIR/sli.topbar_live" "$IONIQAPP_RUNDIR/sli.boot"
: > "$IONIQAPP_MOUNTS_FILE"
# Simulate AppSetup already running by skipping mock mount -> sli_topbar_is_live stays false
IONIQAPP_ALLOW_MOCK_MOUNT=0 sh "$SLI" oem >/dev/null
[ -f "$IONIQAPP_RUNDIR/sli.boot" ] || fail "oem without live TopBar did not create sli.boot"
STRB=$(IONIQAPP_BASE="$IONIQAPP_BASE" IONIQAPP_RUNDIR="$IONIQAPP_RUNDIR" IONIQAPP_MOCK=1 sh "$CTL" status)
case "$STRB" in
    *'"reboot_pending":true'*) ;;
    *) fail "status JSON missing reboot_pending:true with sli.boot: $STRB" ;;
esac
sh "$SLI" mute2s >/dev/null
[ ! -e "$IONIQAPP_RUNDIR/sli.boot" ] || fail "mute2s did not clear sli.boot"
IONIQAPP_ALLOW_MOCK_MOUNT=0 sh "$SLI" can4ae >/dev/null
[ -f "$IONIQAPP_RUNDIR/sli.boot" ] || fail "can4ae without live TopBar did not create sli.boot"
sh "$SLI" off >/dev/null
[ ! -e "$IONIQAPP_RUNDIR/sli.boot" ] || fail "off did not clear sli.boot"
STRB2=$(IONIQAPP_BASE="$IONIQAPP_BASE" IONIQAPP_RUNDIR="$IONIQAPP_RUNDIR" IONIQAPP_MOCK=1 sh "$CTL" status)
case "$STRB2" in
    *'"reboot_pending":false'*) ;;
    *) fail "status JSON expected reboot_pending:false after off: $STRB2" ;;
esac

# 9. The same for the HUD (#104), and what the answers say, so that the page can ask for the restart
ctl() { IONIQAPP_ALLOW_MOCK_MOUNT=0 IQ_EXTRA="${2:-}" sh "$CTL" "$1"; }
asks() { case "$1" in *'"ok":true,'*'"reboot":true,'*) ;; *) fail "$2 does not ask for a restart: $1" ;; esac; }
quiet() { case "$1" in *'"reboot":true'*) fail "$2 asks for a restart: $1" ;; *'"ok":true,'*) ;; *) fail "$2: $1" ;; esac; }
pending() { case "$(ctl status)" in *"\"reboot_pending\":$1"*) ;; *) fail "$2: reboot_pending is not $1" ;; esac; }
rm -f "$IONIQAPP_RUNDIR/sli.topbar_live" "$IONIQAPP_RUNDIR/hud.boot"
printf 'CV_E.EUR.S5W_L.001.001.260820\n' > "$IONIQAPP_ETC_VER"
asks "$(ctl hud_set mode:cluster)" "HUD on"; pending true "HUD on"
asks "$(ctl hud_set mode:daynight)" "HUD, another mode before the restart"
quiet "$(ctl hud_set mode:off)" "HUD off"; pending false "HUD off"
# on since the last start, but the bridge did not load: a restart is no help, do not ask at every change
printf 'cluster\n' > "$IONIQAPP_BASE/hud_mode"
quiet "$(ctl hud_set offset:1)" "HUD offset, on before the start"; pending false "HUD offset"
ctl hud_set mode:off >/dev/null
printf 'AX_E.EUR.S5W_L.001.001.260820\n' > "$IONIQAPP_ETC_VER"
quiet "$(ctl hud_set mode:cluster)" "a car without a HUD"
ctl hud_set mode:off >/dev/null
printf 'CV_E.EUR.S5W_L.001.001.260820\n' > "$IONIQAPP_ETC_VER"
: > "$IONIQAPP_RUNDIR/sli.topbar_live"; printf '%s\n' "$TB" > "$IONIQAPP_MOUNTS_FILE"
quiet "$(ctl hud_set mode:cluster)" "HUD on, the bridge runs already"
ctl hud_set mode:off >/dev/null; : > "$IONIQAPP_MOUNTS_FILE"; rm -f "$IONIQAPP_RUNDIR/sli.topbar_live"
asks "$(ctl sli_mode oem)" "SLI oem"; quiet "$(ctl sli_mode mute2s)" "SLI mute2s"; asks "$(ctl sli_mode can4ae)" "SLI CAN"
quiet "$(ctl sli_mode off)" "SLI off"; pending false "SLI off"

# 10. Lane Safety (LKA) on Ignition (#116): TopBar lifecycle, v4 upgrade refresh, lka.boot, ctl API, zero raw CAN
OUT=$(sh "$SLI" lka_config warn)
[ "$OUT" = "warn" ] || fail "lka_config warn returned $OUT"
grep -q 'sli_bridge_v4' "$TB" || fail "lka_config did not mount sli_bridge_v4 into TopBar"
grep -q 'id: ioniqLkaBridge' "$TB" || fail "lka_config did not mount ioniqLkaBridge into TopBar"
grep -q '"lka_mode":"warn"' "$IONIQAPP_RUNDIR/sli.json" || fail "sli.json missing lka_mode warn: $(cat "$IONIQAPP_RUNDIR/sli.json")"
[ "$(sh "$SLI" watcher_state)" = "running" ] || fail "watcher not running after lka_config warn"

# 10a. Upgrade refresh check: TopBar with legacy sli_bridge_v3 lacking ioniqLkaBridge must be refreshed
cat > "$TB" <<'EOF'
import QtQuick 2.0
import AppSetting_Enum 1.0
Item {
    id: rootTopBar
    /* === GEN5W_IONIQ_SLI_BRIDGE_START === */
    /* sli_bridge_v3 */
    Item { id: ioniqFawBridge }
    Item { id: ioniqHudBridge }
    /* === GEN5W_IONIQ_SLI_BRIDGE_END === */
}
EOF
sh "$SLI" lka_config disable >/dev/null
grep -q 'id: ioniqLkaBridge' "$TB" || fail "lka_config did not refresh legacy sli_bridge_v3 TopBar bind-mount"
grep -q '"lka_mode":"disable"' "$IONIQAPP_RUNDIR/sli.json" || fail "sli.json missing lka_mode disable"

# 10b. Trigger uses TopBar bridge only (NEVER transmits raw SetCANMicomRecv frames)
: > "$BUS_LOG"
printf 'CE_E.EUR.S5W_L.001.001.260820\n' > "$IONIQAPP_ETC_VER"
printf '1\n' > "$IONIQAPP_RUNDIR/sli.topbar_live"
echo "$TB" >> "$IONIQAPP_MOUNTS_FILE"
RES=$(IONIQAPP_ALLOW_MOCK_CAN=1 sh "$SLI" lka_trigger)
[ "$RES" = "ok:oem_bridge" ] || fail "LKA trigger with live TopBar expected ok:oem_bridge, got $RES"
! grep -q 'SetCANMicomRecv' "$BUS_LOG" || fail "LKA trigger must not transmit raw CAN frames: $(cat "$BUS_LOG")"
rm -f "$IONIQAPP_RUNDIR/sli.topbar_live"; : > "$IONIQAPP_MOUNTS_FILE"
RES=$(IONIQAPP_ALLOW_MOCK_CAN=1 sh "$SLI" lka_trigger)
[ "$RES" = "ok:needs_reboot" ] || fail "LKA trigger without live TopBar expected ok:needs_reboot, got $RES"
! grep -q 'SetCANMicomRecv' "$BUS_LOG" || fail "LKA trigger without TopBar must not transmit raw CAN frames: $(cat "$BUS_LOG")"

# 10c. Off unmounts TopBar & stops watcher when SLI/FAW/HUD are all off
OUT=$(sh "$SLI" lka_config off)
[ "$OUT" = "off" ] || fail "lka_config off returned $OUT"
! grep -q 'id: ioniqLkaBridge' "$TB" || fail "lka_config off left TopBar mounted when all bridges off"
[ "$(sh "$SLI" watcher_state)" = "stopped" ] || fail "watcher still running when all bridges off"

# 10d. ioniqapp-ctl.sh lka_set / lka_trigger / status JSON + lka.boot reboot_pending & undo flow
rm -f "$IONIQAPP_RUNDIR/sli.topbar_live" "$IONIQAPP_RUNDIR/lka.boot"
: > "$IONIQAPP_MOUNTS_FILE"
asks "$(ctl lka_set warn)" "LKA warn"; pending true "LKA warn"
[ -f "$IONIQAPP_RUNDIR/lka.boot" ] || fail "lka_set warn without live TopBar did not create lka.boot"
STL=$(ctl status)
case "$STL" in
    *'"lka":{"mode":"warn","last_event":"'*) ;;
    *) fail "status JSON missing lka block: $STL" ;;
esac
asks "$(ctl lka_set disable)" "LKA disable before restart"
quiet "$(ctl lka_set off)" "LKA undo to off"; pending false "LKA undo to off"
[ ! -e "$IONIQAPP_RUNDIR/lka.boot" ] || fail "lka_set off did not clear lka.boot"
# Already enabled before start without live bridge -> changing mode does not nag for restart
printf 'warn\n' > "$IONIQAPP_BASE/lka_mode"
quiet "$(ctl lka_set disable)" "LKA change when already enabled before start"; pending false "LKA already enabled"
ctl lka_set off >/dev/null
# Live TopBar -> no restart needed
: > "$IONIQAPP_RUNDIR/sli.topbar_live"; printf '%s\n' "$TB" > "$IONIQAPP_MOUNTS_FILE"
quiet "$(ctl lka_set warn)" "LKA warn with live TopBar"
RLT=$(IONIQAPP_BASE="$IONIQAPP_BASE" IONIQAPP_RUNDIR="$IONIQAPP_RUNDIR" IONIQAPP_MOCK=1 sh "$CTL" lka_trigger)
case "$RLT" in
    *'"ok":true,"result":"ok:warn"'*) ;;
    *) fail "ctl lka_trigger failed: $RLT" ;;
esac
RLBAD=$(ctl lka_set bogus)
case "$RLBAD" in
    *'"ok":false,"error":"invalid_lka"'*) ;;
    *) fail "invalid lka mode should be rejected: $RLBAD" ;;
esac
ctl lka_set off >/dev/null
RLOFF=$(IONIQAPP_BASE="$IONIQAPP_BASE" IONIQAPP_RUNDIR="$IONIQAPP_RUNDIR" IONIQAPP_MOCK=1 sh "$CTL" lka_trigger)
case "$RLOFF" in
    *'"ok":false,"error":"off"'*) ;;
    *) fail "lka_trigger while off should return off error: $RLOFF" ;;
esac

sh "$SLI" stop >/dev/null 2>&1 || true
echo "sli-faw.sh: ALL PASS"
