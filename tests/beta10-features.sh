#!/bin/sh
# tests/beta10-features.sh - Unit tests for v2.9.0-beta10 features:
#   2B (#167): Ignition Auto-Heat Auto-Off Timer (off_min) + C selftest
#   2C (#168): Custom EV Routing battery capacity (20.0..200.0 + 38.3 preset + non-clobber)
#   2D (#175): Mute seat-memory driving popup (mute_ims_osd API/status, zero AppOSDManager kill)
#   2E (addioCable#217): Kia EV6 Home silhouette (ev6_home API/status + 840x420 PNG check)
#   2F (#171): Experimental local Start/Stop Charge (3D & 2D UART payloads + EV-only guard)
#   #176: CarPlay Ultra "Open IONIQ Tools" (ioniq-starkey.sh open_control + /api/starkey/poll cnt>0)
set -eu

REPO=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# 1. 2B: ioniq-autoheat.c selftest (includes AutoOffTracker) & ioniq-autoheat.sh off_min
cc -O2 -Wall -Wextra "$REPO/backend/ioniq-autoheat.c" -o "$TMP/ioniq-autoheat"
"$TMP/ioniq-autoheat" --selftest >/dev/null || fail "ioniq-autoheat --selftest failed"

BASE="$TMP/base"; RUN="$TMP/run"; OM="$TMP/om"; IAP2="$OM/iap2"
mkdir -p "$BASE/bin" "$RUN" "$IAP2" "$TMP/iap2run"
for f in ioniqapp-ctl.sh ioniq-lang.sh ioniq-vehicle.sh ioniq-autoheat.sh ioniq-charge.sh ioniq-starkey.sh lang_en.txt; do
    cp "$REPO/backend/$f" "$BASE/bin/"
done
chmod +x "$BASE/bin/"*.sh
printf '8\n' > "$BASE/vehicle_et"

export IONIQAPP_BASE="$BASE" IONIQAPP_RUNDIR="$RUN" IONIQAPP_OM_DIR="$OM" IONIQAPP_OM_IAP2_DIR="$IAP2" IONIQAPP_IAP2_RUN="$TMP/iap2run"

out=$(/bin/sh "$BASE/bin/ioniq-autoheat.sh" set "drv=auto,off_min=15")
printf '%s' "$out" | grep -q '"off_min":15' || fail "autoheat.sh off_min=15 missing: $out"
grep -q '^off_min=15$' "$BASE/autoheat.conf" || fail "off_min=15 not written to autoheat.conf"
if /bin/sh "$BASE/bin/ioniq-autoheat.sh" set "off_min=99" >/dev/null 2>&1; then
    fail "invalid off_min=99 should be rejected"
fi
grep -q '^off_min=15$' "$BASE/autoheat.conf" || fail "invalid off_min=99 clobbered 15"
st=$(IONIQAPP_MOCK=1 /bin/sh "$BASE/bin/ioniqapp-ctl.sh" status)
printf '%s' "$st" | grep -q '"off_min":15' || fail "status missing autoheat.off_min=15"

# 2. 2C: Custom EV battery capacity (38.3, 61.5, comma 73,5, bounds 19.9/200.1, non-clobber on plug change)
res=$(IQ_EXTRA="pack:38.3" /bin/sh "$BASE/bin/ioniqapp-ctl.sh" carplay_ev)
printf '%s' "$res" | grep -q '"ev_pack":"38.3"' || fail "38.3 preset failed: $res"
grep -q '^ev_battery_kwh=38.3$' "$IAP2/extra.conf" || fail "extra.conf missing 38.3"

res=$(IQ_EXTRA="pack:61.5" /bin/sh "$BASE/bin/ioniqapp-ctl.sh" carplay_ev)
printf '%s' "$res" | grep -q '"ev_pack":"61.5"' || fail "custom 61.5 failed: $res"
grep -q '^ev_battery_kwh=61.5$' "$IAP2/extra.conf" || fail "extra.conf missing 61.5"

# Changing plug must preserve custom 61.5 (not reset to auto!)
res=$(IQ_EXTRA="plug:ccs2" /bin/sh "$BASE/bin/ioniqapp-ctl.sh" carplay_ev)
printf '%s' "$res" | grep -q '"ev_pack":"61.5"' || fail "plug change clobbered custom 61.5: $res"
grep -q '^ev_battery_kwh=61.5$' "$IAP2/extra.conf" || fail "extra.conf lost 61.5 after plug change"
grep -q '^ev_plugs=Combo2:235000,Mennekes:10900$' "$IAP2/extra.conf" || fail "extra.conf plug wrong"

# 38.3 + ccs2 must use 50000 W DC limit
res=$(IQ_EXTRA="pack:38.3,plug:ccs2" /bin/sh "$BASE/bin/ioniqapp-ctl.sh" carplay_ev)
grep -q '^ev_plugs=Combo2:50000,Mennekes:10900$' "$IAP2/extra.conf" || fail "38.3 DC wattage not 50000"

# Decimal & integer normalization
res=$(IQ_EXTRA="pack:73.5" /bin/sh "$BASE/bin/ioniqapp-ctl.sh" carplay_ev)
printf '%s' "$res" | grep -q '"ev_pack":"73.5"' || fail "decimal 73.5 failed: $res"
res=$(IQ_EXTRA="pack:100" /bin/sh "$BASE/bin/ioniqapp-ctl.sh" carplay_ev)
printf '%s' "$res" | grep -q '"ev_pack":"100.0"' || fail "integer 100 failed: $res"

# Out of range / invalid rejected
for bad in 19.9 200.1 5 020 abc 64.55; do
    res=$(IQ_EXTRA="pack:$bad" /bin/sh "$BASE/bin/ioniqapp-ctl.sh" carplay_ev)
    printf '%s' "$res" | grep -q '"ok":false' || fail "invalid pack $bad accepted: $res"
done

# 3. 2D: mute_ims_osd API + status (and never calls pkill AppOSDManager)
echo "x /app/share/AppOSDManager/qml/mainOSD.qml x" > "$TMP/mounts"
res=$(IONIQAPP_MOUNTS_FILE="$TMP/mounts" IQ_EXTRA="on" /bin/sh "$BASE/bin/ioniqapp-ctl.sh" mute_ims_osd)
printf '%s' "$res" | grep -q 'popup muted' || fail "mute_ims_osd with the overlay: $res"
res=$(IONIQAPP_MOUNTS_FILE=/dev/null IQ_EXTRA="on" /bin/sh "$BASE/bin/ioniqapp-ctl.sh" mute_ims_osd)
printf '%s' "$res" | grep -q 'after the next start' || fail "mute_ims_osd without the overlay: $res"
printf '%s' "$res" | grep -q '"mute_ims_osd":true' || fail "mute_ims_osd on failed: $res"
[ "$(cat "$BASE/mute_ims_osd")" = "1" ] || fail "mute_ims_osd file not 1"
st=$(IONIQAPP_MOCK=1 /bin/sh "$BASE/bin/ioniqapp-ctl.sh" status)
printf '%s' "$st" | grep -q '"mute_ims_osd":true' || fail "status missing mute_ims_osd:true"
res=$(IQ_EXTRA="off" /bin/sh "$BASE/bin/ioniqapp-ctl.sh" mute_ims_osd)
printf '%s' "$res" | grep -q '"mute_ims_osd":false' || fail "mute_ims_osd off failed: $res"
[ ! -e "$BASE/mute_ims_osd" ] || fail "mute_ims_osd file not removed"
# the overlay is laid over only with the option on
line=$(grep -E '^ +[^#]*do_bind_osd( |$)' "$REPO/systemd/ioniqapp-boot.sh")
for on in 0 1; do
    [ $on = 0 ] || : > "$BASE/mute_ims_osd"
    got=$(do_bind_osd() { echo bound; }; eval "$line")
    [ "$got" = "$([ $on = 0 ] || echo bound)" ] || fail "overlay with the option $on: [$got]"
done
rm -f "$BASE/mute_ims_osd"
if grep -q 'pkill.*AppOSDManager' "$REPO/backend/ioniqapp-ctl.sh" "$REPO/systemd/ioniqapp-boot.sh"; then
    fail "forbidden pkill AppOSDManager found"
fi

# 4. 2E: ev6_home API + status + EV6 PNG dimensions (840x420)
res=$(IQ_EXTRA="on" /bin/sh "$BASE/bin/ioniqapp-ctl.sh" ev6_home)
printf '%s' "$res" | grep -q '"ev6_home":true' || fail "ev6_home on failed: $res"
st=$(IONIQAPP_MOCK=1 /bin/sh "$BASE/bin/ioniqapp-ctl.sh" status)
printf '%s' "$st" | grep -q '"ev6_home":true' || fail "status missing ev6_home:true"
res=$(IQ_EXTRA="off" /bin/sh "$BASE/bin/ioniqapp-ctl.sh" ev6_home)
printf '%s' "$res" | grep -q '"ev6_home":false' || fail "ev6_home off failed: $res"

python3 - "$REPO/ui/ev6_home_nor.png" "$REPO/ui/ev6_home_war.png" "$REPO/ui/ev6_home_cover.png" <<'PY'
import struct, sys
for p in sys.argv[1:]:
    d = open(p, "rb").read(24)
    assert d[:8] == b"\x89PNG\r\n\x1a\n", f"bad png sig {p}"
    w, h = struct.unpack(">II", d[16:24])
    assert (w, h) == (840, 420), f"bad dims {(w,h)} for {p}"
PY

# 5. 2F: Local Start/Stop Charge (3D & 2D exact 16-byte Micom UART frames + XOR checksums + EV-only guard)
check_uart_frames() {
    python3 - "$1" "$2" <<'PY'
import sys
raw = open(sys.argv[1], "rb").read()
expected = [bytes.fromhex(h) for h in sys.argv[2].split(",")]
assert len(raw) % 16 == 0 and len(raw) > 0, f"bad uart len {len(raw)}"
frames = [raw[i:i+16] for i in range(0, len(raw), 16)]
for fr in frames:
    x = 0
    for b in fr[:15]:
        x ^= b
    assert x == fr[15], f"bad xor checksum in {fr.hex()}: expected {x:02x}"
for exp in expected:
    assert exp in frames, f"missing frame {exp.hex()} in {[f.hex() for f in frames]}"
PY
}

# 3D Start: exact 0x04F1 Start (matches @dest4 live capture aa04000b04f108ffc7ffffe3ffffff7c) + 0x039B Start + Release
rm -f "$TMP/tty3d_start.bin"
res=$(IONIQAPP_TTY_FILE="$TMP/tty3d_start.bin" IONIQAPP_CHARGE_PROTO=3d IONIQAPP_CHARGE_DELAY=0 /bin/sh "$BASE/bin/ioniq-charge.sh" start)
printf '%s' "$res" | grep -q '"ok":true' || fail "charge 3d start failed: $res"
check_uart_frames "$TMP/tty3d_start.bin" \
    "aa04000b04f108ffc7ffffe3ffffff7c,aa04000b039b0800000040f100000084,aa04000b039b08000000000000000035"

# 3D Stop: exact 0x04F1 Stop + 0x039B Stop + Release + 0x0014 Stop + Release
rm -f "$TMP/tty3d_stop.bin"
res=$(IONIQAPP_TTY_FILE="$TMP/tty3d_stop.bin" IONIQAPP_CHARGE_PROTO=3d IONIQAPP_CHARGE_DELAY=0 /bin/sh "$BASE/bin/ioniq-charge.sh" stop)
printf '%s' "$res" | grep -q '"ok":true' || fail "charge 3d stop failed: $res"
check_uart_frames "$TMP/tty3d_stop.bin" \
    "aa04000b04f108ffd7ffffe3ffffff6c,aa04000b039b08000000000040000075,aa04000b001408fdffffffffffffffbb,aa04000b001408fcffffffffffffffba"

# 2D Start & Stop: 0x0174 wakeup + 0x0587 start/stop + release
rm -f "$TMP/tty2d_start.bin"
res=$(IONIQAPP_TTY_FILE="$TMP/tty2d_start.bin" IONIQAPP_CHARGE_PROTO=2d IONIQAPP_CHARGE_DELAY=0 /bin/sh "$BASE/bin/ioniq-charge.sh" start)
printf '%s' "$res" | grep -q '"ok":true' || fail "charge 2d start failed: $res"
check_uart_frames "$TMP/tty2d_start.bin" \
    "aa04000b0174080004000000000000dc,aa04000b058708000080f1000000005e,aa04000b05870800000000000000002f"

rm -f "$TMP/tty2d_stop.bin"
res=$(IONIQAPP_TTY_FILE="$TMP/tty2d_stop.bin" IONIQAPP_CHARGE_PROTO=2d IONIQAPP_CHARGE_DELAY=0 /bin/sh "$BASE/bin/ioniq-charge.sh" stop)
printf '%s' "$res" | grep -q '"ok":true' || fail "charge 2d stop failed: $res"
check_uart_frames "$TMP/tty2d_stop.bin" \
    "aa04000b0174080004000000000000dc,aa04000b05870800000000100000003f,aa04000b05870800000000000000002f"

# CLI ioniqapp-ctl.sh charge start/stop
rm -f "$TMP/tty_ctl.bin"
res=$(IONIQAPP_TTY_FILE="$TMP/tty_ctl.bin" IONIQAPP_CHARGE_PROTO=3d IONIQAPP_CHARGE_DELAY=0 /bin/sh "$BASE/bin/ioniqapp-ctl.sh" charge stop)
printf '%s' "$res" | grep -q '"ok":true' || fail "ctl charge stop failed: $res"
check_uart_frames "$TMP/tty_ctl.bin" "aa04000b04f108ffd7ffffe3ffffff6c"

# Non-EV refusal (ICE vehicle_et=0)
printf '0\n' > "$BASE/vehicle_et"
rm -f "$TMP/tty_ice.bin"
if IONIQAPP_TTY_FILE="$TMP/tty_ice.bin" IONIQAPP_CHARGE_DELAY=0 /bin/sh "$BASE/bin/ioniq-charge.sh" start >/dev/null 2>&1; then
    fail "ioniq-charge.sh must refuse non-EV vehicle"
fi
[ ! -s "$TMP/tty_ice.bin" ] || fail "non-EV charge sent UART frames!"
printf '8\n' > "$BASE/vehicle_et"

# 6. #176: ioniq-starkey.sh open_control switches to Home and bumps counter without touching starkey_mode
rm -f "$BASE/starkey_mode" "$RUN/starkey.n"
cat > "$TMP/dbus-home" <<EOF
#!/bin/sh
case "\$*" in
    *ask_drawing_application*)
        printf 'method return time=1.0\n   int32 %s\n' "\$(cat "$TMP/front_app")"
        exit 0
        ;;
esac
printf '%s\n' "\$*" >> "$TMP/home_dbus.log"
exit 0
EOF
chmod +x "$TMP/dbus-home"
printf '110\n' > "$TMP/front_app"
DBUS_SESSION_BUS_ADDRESS=unix:x IONIQ_DBUS_SEND="$TMP/dbus-home" /bin/sh "$BASE/bin/ioniq-starkey.sh" open_control carplay
[ ! -e "$BASE/starkey_mode" ] || fail "open_control must NOT create starkey_mode"
[ -s "$RUN/starkey.n" ] || fail "open_control did not bump starkey.n"
grep -q '^1 ' "$RUN/starkey.n" || fail "unexpected starkey.n content: $(cat "$RUN/starkey.n")"
grep -q 'screentransition.request int32:304 int32:11' "$TMP/home_dbus.log" || fail "open_control did not request Home"
# Camera active (12) must not bump counter
printf '12\n' > "$TMP/front_app"
DBUS_SESSION_BUS_ADDRESS=unix:x IONIQ_DBUS_SEND="$TMP/dbus-home" /bin/sh "$BASE/bin/ioniq-starkey.sh" open_control carplay
grep -q '^1 ' "$RUN/starkey.n" || fail "open_control bumped starkey.n while camera was active"

echo "beta10-features.sh: ALL PASS"
