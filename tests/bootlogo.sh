#!/bin/sh
# tests/bootlogo.sh - Verify dynamic per-vehicle /app/bin/*.mp4 boot target resolution
# (Hyundai EV, Kia EV6 #146, Kia non-EV, Genesis, self-preset, stale mount cleanup, USB .mp4).
set -eu
cd "$(dirname "$0")/.."

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
assert_eq() {
    if [ "$1" != "$2" ]; then
        fail "$3: got '$1', expected '$2'"
    fi
}

APP_BIN="$TMP/app/bin"
mkdir -p "$APP_BIN" "$TMP/bin"

# Create distinct valid-header MP4 stubs matching the OEM /app/bin/*.mp4 set
mkmp4() {
    _p=$1; _tag=$2; _pad=$3
    printf '\000\000\000\030ftypmp42\000\000\000\000%s' "$_tag" > "$_p"
    dd if=/dev/zero bs=1 count="$_pad" >> "$_p" 2>/dev/null
}

mkmp4 "$APP_BIN/hyundaiENew.mp4" "HYUNDAI_E_NEW" 1100
mkmp4 "$APP_BIN/hyundaiE.mp4"    "HYUNDAI_E_OLD" 1120
mkmp4 "$APP_BIN/hyundaiN.mp4"    "HYUNDAI_N_CAR" 1140
mkmp4 "$APP_BIN/hyundaiNew.mp4"  "HYUNDAI_NEW__" 1160
mkmp4 "$APP_BIN/hyundai.mp4"     "HYUNDAI_STD__" 1180
mkmp4 "$APP_BIN/hyundai8.mp4"    "HYUNDAI_8INCH" 1200
mkmp4 "$APP_BIN/kiaE.mp4"        "KIA_EV6_STOCK" 1220
mkmp4 "$APP_BIN/kiaN.mp4"        "KIA_NEW_STOCK" 1240
mkmp4 "$APP_BIN/kia.mp4"         "KIA_STD_STOCK" 1260
mkmp4 "$APP_BIN/kia8.mp4"        "KIA_8INCH____" 1280
mkmp4 "$APP_BIN/genesis.mp4"     "GENESIS_STOCK" 1300
mkmp4 "$APP_BIN/genesisN.mp4"    "GENESIS_NEW__" 1320

# Fake mount/umount recording calls and updating $IONIQ_MOUNTS_FILE (zero awk -v)
cat > "$TMP/bin/fake-mount" <<'EOF'
#!/bin/sh
printf 'mount %s\n' "$*" >> "$MOUNT_LOG"
if [ "${1:-}" = "--bind" ] && [ -n "${2:-}" ] && [ -n "${3:-}" ]; then
    printf '%s %s ext4 ro,bind 0 0\n' "$2" "$3" >> "$IONIQ_MOUNTS_FILE"
fi
exit 0
EOF
cat > "$TMP/bin/fake-umount" <<'EOF'
#!/bin/sh
printf 'umount %s\n' "$*" >> "$MOUNT_LOG"
tgt=$1
[ "$tgt" = "-l" ] && tgt=$2
if [ -r "$IONIQ_MOUNTS_FILE" ]; then
    TGT="$tgt" awk '$2 != ENVIRON["TGT"]' "$IONIQ_MOUNTS_FILE" > "$IONIQ_MOUNTS_FILE.tmp"
    mv -f "$IONIQ_MOUNTS_FILE.tmp" "$IONIQ_MOUNTS_FILE"
fi
exit 0
EOF
chmod +x "$TMP/bin/fake-mount" "$TMP/bin/fake-umount"

new_env() {
    _name=$1
    E="$TMP/case-$_name"
    mkdir -p "$E/base/logs" "$E/run" "$E/tmp"
    : > "$E/mounts"
    : > "$E/mount.log"
    export IONIQAPP_BASE="$E/base"
    export IONIQAPP_RUNDIR="$E/run"
    export IONIQ_APP_BIN="$APP_BIN"
    export IONIQ_TMP_ANI="$E/tmp/ani.mp4"
    export IONIQ_ALT_TMPFS_MP4="$E/tmp/alt-boot.mp4"
    export IONIQ_MOUNTS_FILE="$E/mounts"
    export IONIQ_MOUNT_BIN="$TMP/bin/fake-mount"
    export IONIQ_UMOUNT_BIN="$TMP/bin/fake-umount"
    export MOUNT_LOG="$E/mount.log"
    export IONIQ_VERSION_FILE="$E/version.txt"
    export IONIQ_VBT_CONF="$E/vbt.conf"
    export IONIQ_VBT_JSON="$E/vbt.json"
    unset IONIQ_BOOT_TARGET IONIQ_HOMESCREEN_CMDLINE IONIQAPP_MOCK
}

bl() { /bin/sh backend/ioniq-bootlogo.sh "$@"; }

# ---- Case 1: Kia EV6 (#146) via /tmp/ani.mp4 copy ----
new_env kia_ev6_ani
cp "$APP_BIN/kiaE.mp4" "$IONIQ_TMP_ANI"
assert_eq "$(bl target)" "kiaE.mp4" "Kia EV6 target from /tmp/ani.mp4 copy"
assert_eq "$(cat "$IONIQAPP_BASE/boot_logo_target")" "kiaE.mp4" "Kia EV6 target cached"

assert_eq "$(bl apply hyundaiN)" "ok:hyundaiN" "Kia EV6 apply hyundaiN"
grep -qF "mount --bind $APP_BIN/hyundaiN.mp4 $APP_BIN/kiaE.mp4" "$MOUNT_LOG" || fail "Kia EV6 did not bind-mount onto kiaE.mp4"
cmp -s "$APP_BIN/hyundaiN.mp4" "$IONIQ_TMP_ANI" || fail "Kia EV6 /tmp/ani.mp4 not updated"
assert_eq "$(bl mounted)" "1" "Kia EV6 mounted=1"

# Self-preset kiaE on Kia EV6 must restore cleanly without self-bind-mounting
: > "$MOUNT_LOG"
assert_eq "$(bl apply kiaE)" "ok:stock" "Kia EV6 self-preset kiaE restores stock"
grep -qF "umount $APP_BIN/kiaE.mp4" "$MOUNT_LOG" || fail "Kia EV6 self-preset did not unmount kiaE.mp4"
if grep -qF "mount --bind" "$MOUNT_LOG"; then
    fail "Kia EV6 self-preset kiaE must not self-bind-mount"
fi
cmp -s "$APP_BIN/kiaE.mp4" "$IONIQ_TMP_ANI" || fail "Kia EV6 restore did not restore stock /tmp/ani.mp4"
assert_eq "$(bl state)" "stock" "Kia EV6 state=stock after self-preset"
assert_eq "$(bl mounted)" "0" "Kia EV6 mounted=0 after self-preset"

# Applying hyundaiENew on Kia EV6 must bind-mount hyundaiENew.mp4 -> kiaE.mp4 (not treated as stock!)
: > "$MOUNT_LOG"
assert_eq "$(bl apply hyundaiENew)" "ok:hyundaiENew" "Kia EV6 apply hyundaiENew"
grep -qF "mount --bind $APP_BIN/hyundaiENew.mp4 $APP_BIN/kiaE.mp4" "$MOUNT_LOG" || fail "Kia EV6 hyundaiENew not bind-mounted onto kiaE.mp4"
assert_eq "$(bl state)" "hyundaiENew" "Kia EV6 state=hyundaiENew"

# Cold-boot boot_apply before ApplicationManager runs (no /tmp/ani.mp4, no cmdline, uses cached target)
rm -f "$IONIQ_TMP_ANI"
: > "$IONIQ_MOUNTS_FILE"
: > "$MOUNT_LOG"
assert_eq "$(bl boot_apply)" "ok:hyundaiENew" "Kia EV6 cold boot_apply"
grep -qF "mount --bind $APP_BIN/hyundaiENew.mp4 $APP_BIN/kiaE.mp4" "$MOUNT_LOG" || fail "Kia EV6 boot_apply did not bind-mount onto kiaE.mp4"

# ---- Case 2: Kia EV6 via symlink /tmp/ani.mp4 ----
new_env kia_ev6_symlink
ln -s "$APP_BIN/kiaE.mp4" "$IONIQ_TMP_ANI"
assert_eq "$(bl target)" "kiaE.mp4" "Kia EV6 target from /tmp/ani.mp4 symlink"
assert_eq "$(bl apply genesisN)" "ok:genesisN" "Kia EV6 symlink apply genesisN"
[ -L "$IONIQ_TMP_ANI" ] || fail "symlink /tmp/ani.mp4 should remain a symlink"
assert_eq "$(readlink "$IONIQ_TMP_ANI")" "$APP_BIN/kiaE.mp4" "symlink /tmp/ani.mp4 points to kiaE.mp4"

# ---- Case 3: Kia EV6 cold-boot upgrade fallback (no cache, no /tmp/ani.mp4, CV_E version + stale hyundaiENew mount) ----
new_env kia_ev6_cold_upgrade
printf 'CV_E.EUR.S5W_L.001.001.260128\n' > "$IONIQ_VERSION_FILE"
printf '3\n' > "$IONIQAPP_BASE/vehicle_gui"
printf '%s %s ext4 ro,bind 0 0\n' "$APP_BIN/hyundaiN.mp4" "$APP_BIN/hyundaiENew.mp4" > "$IONIQ_MOUNTS_FILE"
assert_eq "$(bl target)" "kiaE.mp4" "Kia EV6 cold fallback resolves kiaE.mp4"
assert_eq "$(bl apply kiaN)" "ok:kiaN" "Kia EV6 upgrade apply kiaN"
grep -qF "umount $APP_BIN/hyundaiENew.mp4" "$MOUNT_LOG" || fail "stale hyundaiENew.mp4 mount was not cleaned up"
grep -qF "mount --bind $APP_BIN/kiaN.mp4 $APP_BIN/kiaE.mp4" "$MOUNT_LOG" || fail "Kia EV6 cold upgrade did not bind-mount onto kiaE.mp4"

# ---- Case 4: Hyundai EV (IONIQ 5/6/Inster) via cmdline ----
new_env hyundai_ev
export IONIQ_HOMESCREEN_CMDLINE="/app/bin/ApplicationManager -by:0 -gui:3 -ke:new -dt:0"
assert_eq "$(bl target)" "hyundaiENew.mp4" "Hyundai EV target from cmdline"
assert_eq "$(bl apply kiaE)" "ok:kiaE" "Hyundai EV apply kiaE"
grep -qF "mount --bind $APP_BIN/kiaE.mp4 $APP_BIN/hyundaiENew.mp4" "$MOUNT_LOG" || fail "Hyundai EV did not bind-mount onto hyundaiENew.mp4"
: > "$MOUNT_LOG"
assert_eq "$(bl apply hyundaiENew)" "ok:stock" "Hyundai EV self-preset hyundaiENew restores stock"
if grep -qF "mount --bind" "$MOUNT_LOG"; then
    fail "Hyundai EV self-preset hyundaiENew must not self-bind-mount"
fi

# ---- Case 5: Kia non-EV (Sportage / Ceed / Niro new2.0 & 8-inch) ----
new_env kia_nonev
export IONIQ_HOMESCREEN_CMDLINE="/app/bin/ApplicationManager -by:1 -gui:1 -dt:0"
assert_eq "$(bl target)" "kia.mp4" "Kia non-EV classic target"
rm -f "$IONIQAPP_BASE/boot_logo_target"
export IONIQ_HOMESCREEN_CMDLINE="/app/bin/ApplicationManager -by:1 -gui:1 -ke:new -dt:0"
assert_eq "$(bl target)" "kiaN.mp4" "Kia non-EV new target"
rm -f "$IONIQAPP_BASE/boot_logo_target"
export IONIQ_HOMESCREEN_CMDLINE="/app/bin/ApplicationManager -by:1 -gui:1 -dt:1"
assert_eq "$(bl target)" "kia8.mp4" "Kia non-EV 8-inch target"
rm -f "$IONIQAPP_BASE/boot_logo_target"
unset IONIQ_HOMESCREEN_CMDLINE
printf 'NQ5.EUR.S5W_L.001.001.260820\n' > "$IONIQ_VERSION_FILE"
printf '1\n' > "$IONIQAPP_BASE/vehicle_gui"
assert_eq "$(bl target)" "kia.mp4" "Kia non-EV cold fallback target"

# ---- Case 6: Genesis (classic & new) ----
new_env genesis
export IONIQ_HOMESCREEN_CMDLINE="/app/bin/ApplicationManager -by:0 -gui:2 -dt:0"
assert_eq "$(bl target)" "genesis.mp4" "Genesis classic target"
rm -f "$IONIQAPP_BASE/boot_logo_target"
export IONIQ_HOMESCREEN_CMDLINE="/app/bin/ApplicationManager -by:0 -gui:2 -ke:new -dt:0"
assert_eq "$(bl target)" "genesisN.mp4" "Genesis new target"
rm -f "$IONIQAPP_BASE/boot_logo_target"
unset IONIQ_HOMESCREEN_CMDLINE
printf 'JX1.EUR.S5W_L.001.001.260820\n' > "$IONIQ_VERSION_FILE"
printf '2\n' > "$IONIQAPP_BASE/vehicle_gui"
assert_eq "$(bl target)" "genesis.mp4" "Genesis cold fallback target"

# ---- Case 7: Custom USB .mp4 on Kia EV6 ----
new_env kia_ev6_usb
cp "$APP_BIN/kiaE.mp4" "$IONIQ_TMP_ANI"
mkdir -p "$TMP/usb-drive"
mkmp4 "$TMP/usb-drive/my_ev6_intro.mp4" "CUSTOM_USB_MP4" 2048
printf '/dev/sda1 /media/usb0 vfat rw 0 0\n' > "$IONIQ_MOUNTS_FILE"
# Stage directly via pre-populated cache + mock usb mount check: test usb_find with real /media/usb path via IONIQ_MOUNTS_FILE
# Note: find_usb_mp4 only scans /media/usb*, /run/media*, /mnt/usb*; test cached custom_boot.mp4 staging directly
cp "$TMP/usb-drive/my_ev6_intro.mp4" "$IONIQAPP_BASE/custom_boot.mp4"
: > "$IONIQ_MOUNTS_FILE"
assert_eq "$(bl apply usb)" "ok:usb" "Kia EV6 apply usb custom .mp4"
grep -qF "mount --bind " "$MOUNT_LOG" || fail "USB custom .mp4 did not mount --bind"
grep -qF " $APP_BIN/kiaE.mp4" "$MOUNT_LOG" || fail "USB custom .mp4 did not target kiaE.mp4"
cmp -s "$TMP/usb-drive/my_ev6_intro.mp4" "$IONIQ_TMP_ANI" || fail "USB custom .mp4 did not update /tmp/ani.mp4"
assert_eq "$(bl restore)" "ok:stock" "Kia EV6 USB restore"
cmp -s "$APP_BIN/kiaE.mp4" "$IONIQ_TMP_ANI" || fail "Kia EV6 USB restore did not restore stock /tmp/ani.mp4"

# ---- Case 8: ioniqapp-ctl.sh reports target & mounted accurately for Kia EV6 ----
new_env ctl_status
mkdir -p "$E/base/bin" "$E/om/iap2"
cp backend/*.sh backend/lang_*.txt "$E/base/bin/"
printf 'kiaE.mp4\n' > "$E/base/boot_logo_target"
printf 'hyundaiN\n' > "$E/base/boot_logo"
printf '%s %s ext4 ro,bind 0 0\n' "$APP_BIN/hyundaiN.mp4" "$APP_BIN/kiaE.mp4" > "$E/mounts"
# Patch /proc/mounts read in a temp copy of ctl so load_proc_mounts reads $E/mounts
sed "s|/proc/mounts|$E/mounts|g" backend/ioniqapp-ctl.sh > "$E/base/bin/ioniqapp-ctl.sh"
out=$(IONIQAPP_OM_DIR="$E/om" IONIQAPP_OM_IAP2_DIR="$E/om/iap2" IQ_ACTION=status /bin/sh "$E/base/bin/ioniqapp-ctl.sh" < /dev/null 2>/dev/null)
case "$out" in
    *'"bootlogo":{"preset":"hyundaiN","mounted":true,'*'"target":"kiaE.mp4"'*) ;;
    *) fail "ctl status bootlogo mismatch for Kia EV6: $out" ;;
esac
printf 'kiaE\n' > "$E/base/boot_logo"
: > "$E/mounts"
out=$(IONIQAPP_OM_DIR="$E/om" IONIQAPP_OM_IAP2_DIR="$E/om/iap2" IQ_ACTION=status /bin/sh "$E/base/bin/ioniqapp-ctl.sh" < /dev/null 2>/dev/null)
case "$out" in
    *'"bootlogo":{"preset":"stock","mounted":false,'*'"target":"kiaE.mp4"'*) ;;
    *) fail "ctl status self-preset normalization failed: $out" ;;
esac

echo "tests/bootlogo.sh: PASS"
