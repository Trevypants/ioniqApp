#!/bin/sh
# tests/vehicle-matrix.sh - 10-Vehicle Gen5W_L Hardware Ground-Truth CI Regression Matrix.
# Verifies brand, model, EV/non-EV, is_inster (#118 SWN05LGH trap), boot logo target (#146),
# Wi-Fi-less EV6 adapter detection (#160 / PCB 12), and Genesis Copper end-to-end persistence
# across all 10 canonical vehicles (POSIX / BusyBox 1.23.2 sh compatible, zero awk -v).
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
mkdir -p "$APP_BIN"
for f in hyundaiENew hyundaiE hyundaiN hyundaiNew hyundai hyundai8 kiaE kiaN kia kia8 genesis genesisN; do
    printf '\000\000\000\030ftypmp42\000\000\000\000%s' "$f" > "$APP_BIN/$f.mp4"
    dd if=/dev/zero bs=1 count=1100 >> "$APP_BIN/$f.mp4" 2>/dev/null
done

# Helper to test one canonical vehicle profile in an isolated temp root
run_profile() {
    _id=$1
    _ver=$2
    _vbt_name=$3
    _cmd=$4
    _vv=$5
    _et=$6
    _gui=$7
    _exp_brand=$8
    _exp_inster=$9
    shift 9
    _exp_ev=$1
    _exp_mp4=$2
    _exp_model=${3:-""}

    E="$TMP/veh-$_id"
    mkdir -p "$E/base/logs" "$E/run" "$E/tmp"
    : > "$E/mounts"
    printf '%s\n' "$_ver" > "$E/version.txt"
    # Always include shared LG module part number "SWN05LGH" to lock out #118 forever!
    printf '{\n  "Model Code": "SWN05LGH",\n  "Default Device Name": "%s"\n}\n' "$_vbt_name" > "$E/vbt.json"
    [ -n "$_vv" ] && printf '%s\n' "$_vv" > "$E/base/vehicle_vv"
    [ -n "$_et" ] && printf '%s\n' "$_et" > "$E/base/vehicle_et"
    [ -n "$_gui" ] && printf '%s\n' "$_gui" > "$E/base/vehicle_gui"
    printf 'LANG_MODE=en\nLANG=en\nBRAND=auto\n' > "$E/base/settings.conf"

    # 1. Brand & model detection via backend/ioniq-lang.sh
    _got_brand=$(
        SETTINGS_FILE="$E/base/settings.conf" \
        LANG_DIR="$PWD/backend" \
        IONIQ_VERSION_FILE="$E/version.txt" \
        IONIQ_VBT_CONF="$E/vbt.conf" \
        IONIQ_VBT_JSON="$E/vbt.json" \
        IONIQ_APP_SHARE_DIR="$E/no_share" \
        IONIQ_HOMESCREEN_CMDLINE="$_cmd" \
        sh -c '. backend/ioniq-lang.sh; detect_brand'
    )
    assert_eq "$_got_brand" "$_exp_brand" "[$_id] detect_brand"

    if [ -n "$_exp_model" ]; then
        _got_model=$(
            SETTINGS_FILE="$E/base/settings.conf" \
            LANG_DIR="$PWD/backend" \
            IONIQ_VERSION_FILE="$E/version.txt" \
            IONIQ_VBT_CONF="$E/vbt.conf" \
            IONIQ_VBT_JSON="$E/vbt.json" \
            IONIQ_HOMESCREEN_CMDLINE="$_cmd" \
            sh -c '. backend/ioniq-lang.sh; detect_model'
        )
        assert_eq "$_got_model" "$_exp_model" "[$_id] detect_model"
    fi

    # 2. is_inster & has_ev_features via backend/ioniq-vehicle.sh
    _got_inster=$(
        BASE="$E/base" \
        SETTINGS_FILE="$E/base/settings.conf" \
        IONIQ_VBT_JSON="$E/vbt.json" \
        IONIQAPP_ETC_VER="$E/version.txt" \
        sh -c '. backend/ioniq-vehicle.sh; is_inster && echo 1 || echo 0'
    )
    assert_eq "$_got_inster" "$_exp_inster" "[$_id] is_inster (with SWN05LGH present)"

    _got_ev=$(
        BASE="$E/base" \
        SETTINGS_FILE="$E/base/settings.conf" \
        sh -c '. backend/ioniq-vehicle.sh; has_ev_features && echo 1 || echo 0'
    )
    assert_eq "$_got_ev" "$_exp_ev" "[$_id] has_ev_features"

    # 3. Active boot video target via backend/ioniq-bootlogo.sh (live cmdline)
    _got_mp4=$(
        IONIQAPP_BASE="$E/base" \
        IONIQAPP_RUNDIR="$E/run" \
        IONIQ_APP_BIN="$APP_BIN" \
        IONIQ_TMP_ANI="$E/tmp/ani.mp4" \
        IONIQ_MOUNTS_FILE="$E/mounts" \
        IONIQ_VERSION_FILE="$E/version.txt" \
        IONIQ_VBT_CONF="$E/vbt.conf" \
        IONIQ_VBT_JSON="$E/vbt.json" \
        IONIQ_HOMESCREEN_CMDLINE="$_cmd" \
        sh backend/ioniq-bootlogo.sh target
    )
    assert_eq "$_got_mp4" "$_exp_mp4" "[$_id] bootlogo target"
}

# ---- 10 Canonical Gen5W_L Vehicle Profiles ----
# 1. Hyundai IONIQ 6 (CE_E)
run_profile 1_ioniq6  "CE_E.EUR.S5W_L.001.001.260820"   "IONIQ 6"   "/app/bin/AppHomeScreen -by:0 -gui:3 -vv:70 -dt:4 -et:8 -ke:new" 70 8 3 hyundai  0 1 hyundaiENew.mp4
# 2. Hyundai IONIQ 5 (NE_E)
run_profile 2_ioniq5  "NE_E.EUR.S5W_L.001.001.260128"   "IONIQ 5"   "/app/bin/AppHomeScreen -by:0 -gui:3 -dt:4 -et:8 -ke:new"        "" 8 3 hyundai  0 1 hyundaiENew.mp4
# 3. Kia EV6 w/ built-in Wi-Fi (CV_E)
run_profile 3_ev6     "CV_E.EUR.S5W_L.001.001.260820"   "EV6"       "/app/bin/AppHomeScreen -by:1 -gui:3 -vv:29 -pvv:0x1D -dt:4 -et:8" 29 8 3 kia_blue 0 1 kiaE.mp4
# 4. Kia EV6 Wi-Fi-less PCB 12 (CV_E, vbtd-63)
run_profile 4_ev6_nw  "CV_E.EUR.S5W_L.001.001.260128"   "EV6"       "/app/bin/AppHomeScreen -by:1 -gui:3 -vv:29 -pvv:0x1D -dt:4 -et:8" 29 8 3 kia_blue 0 1 kiaE.mp4
# 5. Hyundai Inster (AX_E)
run_profile 5_inster  "AX_E.EUR.S5W_L.001.001.260820"   "Inster"    "/app/bin/AppHomeScreen -by:0 -gui:3 -vv:85 -pvv:0x55 -dt:3 -et:8 -ke:new" 85 8 3 hyundai  1 1 hyundaiENew.mp4
# 6. Hyundai Kona Electric 2022-2023 (OS_E_PE)
run_profile 6_kona_ev "OS_E_PE.EUR.S5W_L.001.001.260820" "KONA EV"  "/app/bin/AppHomeScreen -by:0 -gui:3 -vv:36 -dt:3 -et:8 -ke:new" 36 8 3 hyundai  0 1 hyundaiENew.mp4
# 7. Hyundai Tucson 2023 (NX4 ICE/HEV, -dt:3 10.25" + new2.0)
run_profile 7_tucson  "NX4.EUR.S5W_L.001.001.260820"    "Tucson"    "/app/bin/AppHomeScreen -by:0 -gui:1 -vv:75 -pvv:0x22 -dt:3 -et:0 -ke:new" 75 0 1 hyundai  0 0 hyundaiNew.mp4 hyundai
# 8. Hyundai Elantra (CN7_PE)
run_profile 8_elantra "CN7_PE.AUS.S5W_L.001.001.260820" "Elantra"   "/app/bin/AppHomeScreen -by:0 -gui:1 -vv:74 -pvv:0x12 -dt:3 -et:0 -ke:new" 74 0 1 hyundai  0 0 hyundaiNew.mp4 elantra
# 9. Kia Sportage (NQ5 ICE/HEV, 260319/260820)
run_profile 9_sportage "NQ5.EUR.S5W_L.001.001.260319"   "Sportage"  "/app/bin/AppHomeScreen -by:1 -gui:1 -dt:4 -et:0 -ke:new"        "" 0 1 kia      0 0 kiaN.mp4
# 10. Genesis GV60 / GV70 / G80 (JW1 / JX1 / unified 5W.XXX)
run_profile 10_genesis_ev  "JW1.EUR.S5W_L.001.001.260820" "GV60"    "/app/bin/AppHomeScreen -by:2 -gui:2 -dt:4 -et:8 -ke:new"        "" 8 2 genesis  0 1 genesisN.mp4
run_profile 10_genesis_ice "JX1.EUR.S5W_L.001.001.260820" "Genesis" "/app/bin/AppHomeScreen -by:2 -gui:2 -dt:4 -et:0"                "" 0 2 genesis  0 0 genesis.mp4
run_profile 10_genesis_uni "5W.XXX.S5W_L.001.001.260820"  "Soul"    "/app/bin/AppHomeScreen -by:2 -gui:2 -dt:4 -et:8 -ke:new"        "" 8 2 genesis  0 1 genesisN.mp4
# 10d. Early-boot Genesis GV60 (JW1, VBT placeholder "Soul", NO vehicle_gui, empty cmdline)
run_profile 10_gv60_early  "JW1.EUR.S5W_L.001.001.260820" "Soul"    ""                                                               "" 8 "" genesis 0 1 genesis.mp4

# ---- Deep Check A: EV6 Wi-Fi-less PCB 12 (has_internal_brcm_wifi + cp_waiting_adapter for BOTH autostart=0 and 1) ----
E4="$TMP/ev6-nowifi"
mkdir -p "$E4/base/bin" "$E4/base/logs" "$E4/run" "$E4/om/iap2/usb-wifi" "$E4/sys/pci/devices/0000:00:1c.0" "$E4/sys/sdio/devices/mmc0:0001:1" "$E4/bin"
cp backend/*.sh backend/lang_*.txt "$E4/base/bin/"
# Non-Wi-Fi Broadcom PCI bridge (class 0x060400) + non-Broadcom SDIO (vendor 0x9999) MUST NOT trigger internal Wi-Fi
printf '0x14e4\n' > "$E4/sys/pci/devices/0000:00:1c.0/vendor"
printf '0x060400\n' > "$E4/sys/pci/devices/0000:00:1c.0/class"
printf '0x9999\n' > "$E4/sys/sdio/devices/mmc0:0001:1/vendor"
printf '#!/bin/sh\necho ok\n' > "$E4/om/iap2/iap2_bridge.sh"; chmod +x "$E4/om/iap2/iap2_bridge.sh"
printf 'CV_E.EUR.S5W_L.001.001.260128\n' > "$E4/version.txt"
printf 'kiaE.mp4\n' > "$E4/base/boot_logo_target"
printf 'LANG_MODE=en\nLANG=en\nBRAND=auto\nDETECTED_BRAND=kia_blue\n' > "$E4/base/settings.conf"
: > "$E4/mounts"
# Patch /proc/mounts and /sys/class/net in a temp ctl copy so no host wlan/en0 leaks in
sed -e "s|/proc/mounts|$E4/mounts|g" -e "s|/sys/class/net|$E4/no_net|g" -e "s|/rw_data/om|$E4/om|g" backend/ioniqapp-ctl.sh > "$E4/base/bin/ioniqapp-ctl.sh"
mkdir -p "$E4/no_net"

for _auto in 0 1; do
    if [ "$_auto" = "1" ]; then : > "$E4/om/iap2/autostart"; else rm -f "$E4/om/iap2/autostart"; fi
    out=$(
        IONIQAPP_BASE="$E4/base" IONIQAPP_RUNDIR="$E4/run" IONIQAPP_IAP2_RUN="$E4/run" \
        IONIQAPP_OM_DIR="$E4/om" IONIQAPP_OM_IAP2_DIR="$E4/om/iap2" \
        IONIQ_SYS_BUS="$E4/sys" IONIQ_SYS_CLASS_NET="$E4/no_net" IONIQ_APP_BIN="$APP_BIN" \
        IQ_ACTION=status sh "$E4/base/bin/ioniqapp-ctl.sh" < /dev/null 2>/dev/null
    )
    case "$out" in
        *'"target":"kiaE.mp4"'*'"reboot_pending":false,"waiting_adapter":true'*'"has_radio":false,"has_hw":false'*) ;;
        *) fail "EV6 Wi-Fi-less (autostart=$_auto) bad status JSON: $out" ;;
    esac
done

# Confirm real Broadcom PCIe Wi-Fi (0x14e4 + class 0x028000) and SDIO (0x02d0) DO return true
printf '0x028000\n' > "$E4/sys/pci/devices/0000:00:1c.0/class"
IONIQ_SYS_BUS="$E4/sys" sh -c '
    read_token() { read -r _rt < "$1" 2>/dev/null || _rt=""; eval "$2=\$_rt"; }
    '"$(sed -n '/^has_internal_brcm_wifi()/,/^}/p' backend/ioniqapp-ctl.sh)"'
    has_internal_brcm_wifi
' || fail "PCIe Broadcom 0x14e4/0x028000 not detected as internal Wi-Fi"

printf '0x060400\n' > "$E4/sys/pci/devices/0000:00:1c.0/class"
printf '0x02d0\n' > "$E4/sys/sdio/devices/mmc0:0001:1/vendor"
IONIQ_SYS_BUS="$E4/sys" sh -c '
    read_token() { read -r _rt < "$1" 2>/dev/null || _rt=""; eval "$2=\$_rt"; }
    '"$(sed -n '/^has_internal_brcm_wifi()/,/^}/p' backend/ioniqapp-ctl.sh)"'
    has_internal_brcm_wifi
' || fail "SDIO Broadcom 0x02d0 not detected as internal Wi-Fi"

# ---- Deep Check B: Genesis Copper brand end-to-end (detect -> settings -> status JSON -> brand_app_name) ----
EG="$TMP/genesis-e2e"
mkdir -p "$EG/base/bin" "$EG/base/logs" "$EG/run" "$EG/om/iap2" "$EG/no_net"
cp backend/*.sh backend/lang_*.txt "$EG/base/bin/"
printf 'JW1.EUR.S5W_L.001.001.260820\n' > "$EG/version.txt"
printf 'LANG_MODE=en\nLANG=en\nBRAND=auto\n' > "$EG/base/settings.conf"
: > "$EG/mounts"
SETTINGS_FILE="$EG/base/settings.conf" LANG_DIR="$PWD/backend" IONIQ_VERSION_FILE="$EG/version.txt" \
    IONIQ_VBT_CONF="$EG/vbt.conf" IONIQ_VBT_JSON="$EG/vbt.json" \
    IONIQ_HOMESCREEN_CMDLINE="/app/bin/AppHomeScreen -by:2 -gui:2 -dt:4 -et:8 -ke:new" \
    sh -c '. backend/ioniq-lang.sh; run_detect_and_sync; echo "$(get_brand)|$(brand_app_name)|$(brand_connect_name)"' > "$EG/brand.out"
assert_eq "$(cat "$EG/brand.out")" "genesis|Genesis Control|Genesis Connected Services" "Genesis run_detect_and_sync"
assert_eq "$(cat "$EG/base/brand")" "genesis" "Genesis cached /rw_data/ioniqapp/brand"

sed -e "s|/proc/mounts|$EG/mounts|g" -e "s|/sys/class/net|$EG/no_net|g" -e "s|/rw_data/om|$EG/om|g" backend/ioniqapp-ctl.sh > "$EG/base/bin/ioniqapp-ctl.sh"
out=$(
    IONIQAPP_BASE="$EG/base" IONIQAPP_RUNDIR="$EG/run" IONIQAPP_IAP2_RUN="$EG/run" \
    IONIQAPP_OM_DIR="$EG/om" IONIQAPP_OM_IAP2_DIR="$EG/om/iap2" \
    IONIQ_SYS_BUS="$E4/sys" IONIQ_SYS_CLASS_NET="$EG/no_net" IONIQ_APP_BIN="$APP_BIN" \
    IQ_ACTION=status sh "$EG/base/bin/ioniqapp-ctl.sh" < /dev/null 2>/dev/null
)
case "$out" in
    *'"detected_brand":"genesis","active_brand":"genesis"'*) ;;
    *) fail "Genesis status JSON dropped genesis brand: $out" ;;
esac

# ---- Deep Check C: 2D Kona Electric OS_E_PE EV panel power telemetry (0x56A/0x56B/0x57D/0x57E/0x135) ----
EK="$TMP/kona-evpanel"
mkdir -p "$EK/base" "$EK/dlt" "$EK/evstats" "$EK/box" "$EK/bridge"
_ts=$(date +%Y%m%d_%H%M%S)
cat > "$EK/dlt/dlt_offlinetrace.${_ts}.dlt" <<'EOF'
debugCANFrame CAN ID: 0x55d, Data: 00 00 00 00 00 00 9a 00
debugCANFrame CAN ID: 0x56a, Data: 18 00 08 00 00 00 01 40
debugCANFrame CAN ID: 0x56b, Data: 00 00 00 00 00 00 5e 00
debugCANFrame CAN ID: 0x57d, Data: 00 00 00 00 00 00 b8 00
debugCANFrame CAN ID: 0x57e, Data: 00 00 00 00 00 00 64 00
debugCANFrame CAN ID: 0x135, Data: 00 05 00 00 00 00 00 00
debugCANFrame CAN ID: 0x1df, Data: 30 00 00 00 00 00 00 00
debugCANFrame CAN ID: 0x19f, Data: 00 4d 00 00 00 00 00 00
EOF
_kona_out=$(
    IONIQAPP_BASE="$EK/base" IONIQAPP_DLTDIR="$EK/dlt" \
    IONIQ_EVSTATS_TMP="$EK/evstats" IONIQ_PANELBOX="$EK/box" \
    IONIQAPP_BRIDGE_RUN="$EK/bridge" sh backend/ioniq-evpanel.sh once
)
for _kw in "soc=77" "elw=240" "more=8" "range=320" "clw=940" "kw=23" "bcw=1200" "ot=8" "b12=77"; do
    case " $_kona_out " in
        *" $_kw "*) ;;
        *) fail "Kona Electric 2D EV panel missing $_kw: $_kona_out" ;;
    esac
done

# ---- Deep Check D: Structural anti-regression guards (HomeTiles Inster reload + QML genesis/Wi-Fi/toast) ----
grep -q 'onEcoTypeChanged' ui/HomeTiles.awk || fail "HomeTiles.awk missing onEcoTypeChanged (Inster cold-boot regression)"
grep -q 'onIsWideScrChanged' ui/HomeTiles.awk || fail "HomeTiles.awk missing onIsWideScrChanged"
grep -q 'wantRebuild' ui/HomeTiles.qml || fail "HomeTiles.qml missing queued rebuild guard"
grep -q 'chsmack -a "\*" /rw_data/eco-home-tiles' ui/HomeTiles.sh || fail "HomeTiles.sh missing Smack '*' on /rw_data/eco-home-tiles"
grep -q 'd\.settings\.detected_brand === "genesis"' ui/IoniqControlApp.qml || fail "IoniqControlApp.qml fetchStatus missing genesis"
grep -q 'b === "genesis"' ui/IoniqControlApp.qml || fail "IoniqControlApp.qml readBrandFallback missing genesis"
grep -q 'm.canType !== 0' ui/IoniqSplitPanel.qml || fail "IoniqSplitPanel.qml missing 2D E_CAN_2 consumptionPwr guard (#132)"

echo "tests/vehicle-matrix.sh: ALL 10 VEHICLES PASS"
