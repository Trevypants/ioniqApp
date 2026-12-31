#!/bin/sh
# ioniq-bootlogo.sh - Safe, reversible boot animation/logo switcher for Hyundai/Kia/Genesis Gen5W_L.
# Adapted from LocalPaperAI/gen5w-n-studio (zero rootfs '/' writes, volatile ro bind-mount).
# Presets: stock, hyundaiENew, hyundaiN, hyundaiE, hyundaiNew, hyundai, genesis, genesisN, kiaN, kiaE, kia, usb
#
# Resolves the vehicle's active /app/bin/*.mp4 boot video target dynamically (matching
# ApplicationManager::copyAniFile(): /tmp/ani.mp4 -> cached target -> live cmdline -> vehicle metadata,
# fallback /app/bin/hyundaiENew.mp4).
# For USB custom .mp4: copies to /rw_data/ioniqapp/custom_boot.mp4 (persistent) and stages onto
# tmpfs (/run/ioniqapp/custom_boot.mp4, fallback /tmp/ioniqapp-boot.mp4) before bind-mounting onto
# the active target so systemd's dm-crypt auto-unmount bug on /rw_data never tears it down.
# Usage: ioniq-bootlogo.sh {apply <preset>|restore|state|mounted|target|unmount|cached_size|usb_find|boot_apply}
set -u

PATH=/usr/sbin:/sbin:/usr/bin:/bin:$PATH
export PATH

BASE=${IONIQAPP_BASE:-/rw_data/ioniqapp}
RUNDIR=${IONIQAPP_RUNDIR:-/run/ioniqapp}
LOGDIR="$BASE/logs"
APP_BIN=${IONIQ_APP_BIN:-/app/bin}
TMP_ANI=${IONIQ_TMP_ANI:-/tmp/ani.mp4}
MOUNTS_FILE=${IONIQ_MOUNTS_FILE:-/proc/mounts}
MOUNT_BIN=${IONIQ_MOUNT_BIN:-mount}
UMOUNT_BIN=${IONIQ_UMOUNT_BIN:-umount}
STATE_FILE="$BASE/boot_logo"
TARGET_CACHE="$BASE/boot_logo_target"
CUSTOM_CACHE="$BASE/custom_boot.mp4"
TMPFS_MP4="$RUNDIR/custom_boot.mp4"
ALT_TMPFS_MP4=${IONIQ_ALT_TMPFS_MP4:-/tmp/ioniqapp-boot.mp4}
MAX_USB_BYTES=52428800

mkdir -p "$BASE" "$LOGDIR" "$RUNDIR" 2>/dev/null || true
LOG="$LOGDIR/bootlogo.log"

log_bl() {
    printf '[%s] %s\n' "$(date '+%H:%M:%S' 2>/dev/null || echo 00:00:00)" "$*" >> "$LOG" 2>/dev/null || true
    chsmack -a '_' "$LOG" 2>/dev/null || true
}

label_floor() {
    command -v chsmack >/dev/null 2>&1 || return 0
    for _p in "$@"; do
        [ -e "$_p" ] && chsmack -a '_' "$_p" 2>/dev/null || true
    done
}

is_mounted() {
    grep -qF " $1 " "$MOUNTS_FILE" 2>/dev/null
}

mounted_mp4_targets() {
    [ -r "$MOUNTS_FILE" ] || return 0
    APP_BIN="$APP_BIN" awk 'index($2, ENVIRON["APP_BIN"] "/") == 1 && substr($2, length($2) - 3) == ".mp4" { print $2 }' "$MOUNTS_FILE" 2>/dev/null
}

any_mp4_mounted() {
    _mm=$(mounted_mp4_targets)
    [ -n "$_mm" ]
}

unmount_all() {
    _t=$1
    _i=0
    while [ "$_i" -lt 8 ] && is_mounted "$_t"; do
        "$UMOUNT_BIN" "$_t" 2>/dev/null || "$UMOUNT_BIN" -l "$_t" 2>/dev/null || break
        _i=$((_i + 1))
    done
}

unmount_all_mp4() {
    _m_list=$(mounted_mp4_targets)
    for _mt in $_m_list; do
        unmount_all "$_mt"
    done
    [ -n "${BOOT_TARGET:-}" ] && unmount_all "$BOOT_TARGET"
}

valid_target_name() {
    case "$1" in
        ''|*/*|*..*) return 1 ;;
        *.mp4)
            case "$1" in
                *[!A-Za-z0-9_.-]*) return 1 ;;
                *) return 0 ;;
            esac
            ;;
        *) return 1 ;;
    esac
}

save_cached_target() {
    _bn=${1##*/}
    valid_target_name "$_bn" || return 1
    _cur=""
    [ -r "$TARGET_CACHE" ] && _cur=$(sed -n '1p' "$TARGET_CACHE" 2>/dev/null | tr -d '\r\n ')
    [ "$_cur" = "$_bn" ] && return 0
    printf '%s\n' "$_bn" > "$TARGET_CACHE" 2>/dev/null || return 0
    chmod 644 "$TARGET_CACHE" 2>/dev/null || true
    label_floor "$TARGET_CACHE"
}

read_cached_target() {
    [ -r "$TARGET_CACHE" ] || return 1
    _bn=$(sed -n '1p' "$TARGET_CACHE" 2>/dev/null | tr -d '\r\n ')
    valid_target_name "$_bn" || return 1
    [ -f "$APP_BIN/$_bn" ] || return 1
    printf '%s\n' "$APP_BIN/$_bn"
    return 0
}

# Match /tmp/ani.mp4 (symlink or byte-for-byte copy created by ApplicationManager::copyAniFile())
# against stock /app/bin/*.mp4 files. Caller must ensure no /app/bin/*.mp4 bind-mount is active.
detect_target_from_ani() {
    if [ -L "$TMP_ANI" ]; then
        _lk=$(readlink "$TMP_ANI" 2>/dev/null || echo "")
        case "$_lk" in
            "$APP_BIN"/*.mp4)
                _bn=${_lk##*/}
                if valid_target_name "$_bn" && [ -f "$APP_BIN/$_bn" ]; then
                    printf '%s\n' "$APP_BIN/$_bn"
                    return 0
                fi
                ;;
        esac
        return 1
    fi
    [ -f "$TMP_ANI" ] && [ -r "$TMP_ANI" ] || return 1
    _asz=$(wc -c < "$TMP_ANI" 2>/dev/null | tr -d ' ')
    case "$_asz" in ''|0|*[!0-9]*) return 1 ;; esac
    for _cand in "$APP_BIN"/*.mp4; do
        [ -f "$_cand" ] && [ -r "$_cand" ] || continue
        _csz=$(wc -c < "$_cand" 2>/dev/null | tr -d ' ')
        [ "$_csz" = "$_asz" ] || continue
        if cmp -s "$TMP_ANI" "$_cand" 2>/dev/null; then
            printf '%s\n' "$_cand"
            return 0
        fi
    done
    return 1
}

# Exact OEM selection formula from ApplicationManager::copyAniFile():
#   -by:1 (Kia):        -gui:3 -> kiaE, else -ke:new -> kiaN, else kia (+ "8" when -dt:1)
#   -by:0/2 (HMC/Gen):  -gui:2 -> genesis[N], -gui:3 -> hyundaiE[New], else hyundai[New] (+ "8" when -dt:1)
detect_target_from_cmdline() {
    _cmd=${IONIQ_HOMESCREEN_CMDLINE:-}
    if [ -z "$_cmd" ]; then
        for _p in $(pidof ApplicationManager 2>/dev/null) $(pidof AppHomeScreen 2>/dev/null); do
            [ -r "/proc/$_p/cmdline" ] || continue
            _cmd=$(tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null || true)
            case " $_cmd " in
                *" -by:"*|*" -gui:"*) break ;;
            esac
            _cmd=""
        done
    fi
    [ -n "$_cmd" ] || return 1
    _by=""; _gui=""; _ke=""; _dt=""
    for _tok in $_cmd; do
        case "$_tok" in
            -by:*)  _by=${_tok#-by:} ;;
            -gui:*) _gui=${_tok#-gui:} ;;
            -ke:*)  _ke=${_tok#-ke:} ;;
            -dt:*)  _dt=${_tok#-dt:} ;;
        esac
    done
    [ -n "$_by" ] || [ -n "$_gui" ] || return 1
    _name=""
    if [ "$_by" = "1" ]; then
        if [ "$_gui" = "3" ]; then
            _name="kiaE"
        elif [ "$_ke" = "new" ]; then
            _name="kiaN"
        else
            _name="kia"
        fi
    else
        if [ "$_gui" = "2" ]; then
            [ "$_ke" = "new" ] && _name="genesisN" || _name="genesis"
        elif [ "$_gui" = "3" ]; then
            [ "$_ke" = "new" ] && _name="hyundaiENew" || _name="hyundaiE"
        else
            [ "$_ke" = "new" ] && _name="hyundaiNew" || _name="hyundai"
        fi
    fi
    if [ "$_dt" = "1" ] && [ -f "$APP_BIN/${_name}8.mp4" ]; then
        _name="${_name}8"
    fi
    [ -f "$APP_BIN/${_name}.mp4" ] || return 1
    printf '%s\n' "$APP_BIN/${_name}.mp4"
    return 0
}

# Cold-boot fallback before ApplicationManager has ever run and before boot_logo_target is cached.
# Uses cached vehicle_gui / vehicle_et plus read-only /etc/version.txt and VBT Bluetooth name.
detect_target_from_vehicle_meta() {
    _gui=$(sed -n 's/^\([0-9][0-9]*\)$/\1/p' "$BASE/vehicle_gui" 2>/dev/null | sed -n '1p')
    _et=$(sed -n 's/^\([0-9][0-9]*\)$/\1/p' "$BASE/vehicle_et" 2>/dev/null | sed -n '1p')
    _brand=""
    _ver=""
    for _vf in ${IONIQ_VERSION_FILE:-/etc/version.txt /app/share/version/*}; do
        [ -f "$_vf" ] || continue
        _ver=$(sed -n '1p' "$_vf" 2>/dev/null | tr -d '\r\n' | tr '[:lower:]' '[:upper:]')
        case "$_ver" in
            JW*|JX*|JK*|RG3*|IK*)
                _brand="genesis"; break ;;
            CV_E*|CV.*|CV*|SG2*|MV*|NQ5*|DL3*|DE*|QL*|CD*|MQ4*|SK3*|KA4*|JA*|YB*|SP2*|CK*|SV*|SW*)
                _brand="kia"; break ;;
            CE*|NE*|AX*|OS*|SX2*|NX4*|TM*|MX5*|CN7*|PD*|BC3*|AC3*|DN8*|US4*|AE*)
                _brand="hyundai"; break ;;
        esac
    done
    if [ -z "$_brand" ]; then
        for _cf in "${IONIQ_VBT_CONF:-/Data/bluetooth/vbt.conf}" "${IONIQ_VBT_JSON:-/app/data/vbt/VBTConfig.json}"; do
            [ -f "$_cf" ] || continue
            _vbt=$(tr -d '\r' < "$_cf" 2>/dev/null | tr '\n' ' ' | sed -n 's/.*"Default Device Name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
            if [ -z "$_vbt" ]; then
                _vbt=$(sed -n 's/^[[:space:]]*Default Device Name[[:space:]]*=[[:space:]]*//p' "$_cf" 2>/dev/null | tr -d '\r"' | sed -n '1p')
            fi
            _vbt_lc=$(printf '%s' "$_vbt" | tr '[:upper:]' '[:lower:]' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
            case "$_vbt_lc" in ''|soul) continue ;; esac
            case "$_vbt_lc" in
                *genesis*|*gv60*|*gv70*|*gv80*|*g70*|*g80*|*g90*) _brand="genesis"; break ;;
                *kia*|*ev6*|*ev9*|*ev3*|*ev4*|*ev5*|*niro*|*sportage*|*xceed*|*proceed*|*ceed*|*sorento*|*soul*|*seltos*|*stinger*|*carnival*|*picanto*|*stonic*|*rio*|*k5*|*k8*|*optima*|*forte*|*telluride*)
                    _brand="kia"; break ;;
                *hyundai*|*ioniq*|*inster*|*kona*|*tucson*|*santa*|*elantra*|*avante*|*sonata*|*i10*|*i20*|*i30*|*bayon*|*staria*|*palisade*|*venue*|*nexo*|*veloster*|*casper*)
                    _brand="hyundai"; break ;;
            esac
        done
    fi
    if [ "$_gui" = "2" ]; then
        _brand="genesis"
    fi
    [ -n "$_brand" ] || return 1

    _is_ev=0
    if [ "$_gui" = "3" ] || [ "$_et" = "8" ]; then
        _is_ev=1
    else
        case "$_ver" in
            CV_E*|CV.*|CV*|SG2_E*|MV*|CE*|NE*|AX*|OS_E*|AE_E*|DE_E*) _is_ev=1 ;;
        esac
    fi

    _cand=""
    case "$_brand:$_is_ev" in
        genesis:*) _cand="genesis" ;;
        kia:1)     _cand="kiaE" ;;
        kia:0)     _cand="kia" ;;
        hyundai:1) _cand="hyundaiENew" ;;
        hyundai:0)
            [ -f "$APP_BIN/hyundaiNew.mp4" ] && _cand="hyundaiNew" || _cand="hyundai"
            ;;
    esac
    [ -n "$_cand" ] && [ -f "$APP_BIN/${_cand}.mp4" ] || return 1
    printf '%s\n' "$APP_BIN/${_cand}.mp4"
    return 0
}

resolve_boot_target() {
    if [ -n "${IONIQ_BOOT_TARGET:-}" ]; then
        BOOT_TARGET="$IONIQ_BOOT_TARGET"
        STOCK_PRESET=${BOOT_TARGET##*/}
        STOCK_PRESET=${STOCK_PRESET%.mp4}
        return 0
    fi
    _t=""
    if ! any_mp4_mounted; then
        _t=$(detect_target_from_ani 2>/dev/null || echo "")
        if [ -n "$_t" ]; then
            save_cached_target "$_t"
            BOOT_TARGET="$_t"
            STOCK_PRESET=${BOOT_TARGET##*/}
            STOCK_PRESET=${STOCK_PRESET%.mp4}
            return 0
        fi
    fi
    _t=$(read_cached_target 2>/dev/null || echo "")
    if [ -n "$_t" ]; then
        BOOT_TARGET="$_t"
        STOCK_PRESET=${BOOT_TARGET##*/}
        STOCK_PRESET=${STOCK_PRESET%.mp4}
        return 0
    fi
    _t=$(detect_target_from_cmdline 2>/dev/null || echo "")
    if [ -n "$_t" ]; then
        save_cached_target "$_t"
        BOOT_TARGET="$_t"
        STOCK_PRESET=${BOOT_TARGET##*/}
        STOCK_PRESET=${STOCK_PRESET%.mp4}
        return 0
    fi
    _t=$(detect_target_from_vehicle_meta 2>/dev/null || echo "")
    if [ -n "$_t" ]; then
        BOOT_TARGET="$_t"
        STOCK_PRESET=${BOOT_TARGET##*/}
        STOCK_PRESET=${STOCK_PRESET%.mp4}
        return 0
    fi
    BOOT_TARGET="$APP_BIN/hyundaiENew.mp4"
    STOCK_PRESET="hyundaiENew"
    return 0
}

resolve_boot_target

valid_preset() {
    case "$1" in
        stock|hyundaiENew|hyundaiN|hyundaiE|hyundaiNew|hyundai|genesis|genesisN|kiaN|kiaE|kia|usb) return 0 ;;
        *) return 1 ;;
    esac
}

is_stock_preset() {
    [ "$1" = "stock" ] || [ "$1" = "$STOCK_PRESET" ]
}

get_state() {
    if [ -f "$STATE_FILE" ]; then
        _v=$(cat "$STATE_FILE" 2>/dev/null | tr -d '\r\n')
        if valid_preset "$_v"; then
            is_stock_preset "$_v" && echo "stock" || echo "$_v"
            return
        fi
    fi
    echo "stock"
}

save_state() {
    _s=$1
    is_stock_preset "$_s" && _s="stock"
    printf '%s\n' "$_s" > "$STATE_FILE"
    chmod 644 "$STATE_FILE" 2>/dev/null || true
    label_floor "$STATE_FILE"
    sync 2>/dev/null || true
}

is_valid_mp4() {
    _f=$1
    [ -f "$_f" ] && [ -r "$_f" ] || return 1
    _sz=$(wc -c < "$_f" 2>/dev/null | tr -d ' ' || echo 0)
    case "$_sz" in ''|*[!0-9]*) return 1 ;; esac
    [ "$_sz" -ge 1024 ] && [ "$_sz" -le "$MAX_USB_BYTES" ] || return 1
    # Check ISO BMFF 'ftyp' marker in bytes 4..7 (standard MP4 header)
    _magic=$(dd if="$_f" bs=1 skip=4 count=4 2>/dev/null | tr -cd 'A-Za-z')
    [ "$_magic" = "ftyp" ]
}

find_usb_mp4() {
    _mounts=$(awk '$2 ~ "^/media/usb" || $2 ~ "^/run/media" || $2 ~ "^/mnt/usb" {print $2}' "$MOUNTS_FILE" 2>/dev/null)
    if [ -z "$_mounts" ] && [ "${IONIQAPP_MOCK:-0}" = "1" ]; then
        mkdir -p /tmp/mock-usb 2>/dev/null || true
        if [ ! -f /tmp/mock-usb/custom_intro.mp4 ]; then
            # Minimal valid-header 2 KB dummy MP4 for VM mock testing
            printf '\000\000\000\030ftypmp42\000\000\000\000mp42isom' > /tmp/mock-usb/custom_intro.mp4
            dd if=/dev/zero bs=1024 count=2 >> /tmp/mock-usb/custom_intro.mp4 2>/dev/null || true
        fi
        _mounts="/tmp/mock-usb"
    fi
    for _m in $_mounts; do
        [ -d "$_m" ] || continue
        for _f in "$_m"/*.mp4 "$_m"/*.MP4 "$_m"/*/*.mp4 "$_m"/*/*.MP4; do
            [ -f "$_f" ] || continue
            _bn=${_f##*/}
            case "$_bn" in ._*) continue ;; esac
            if is_valid_mp4 "$_f"; then
                printf '%s\n' "$_f"
                return 0
            fi
        done
    done
    return 1
}

refresh_tmp_ani() {
    _src=$1
    if [ -L "$TMP_ANI" ]; then
        rm -f "$TMP_ANI" 2>/dev/null || true
        ln -s "$BOOT_TARGET" "$TMP_ANI" 2>/dev/null || true
        return 0
    fi
    [ -e "$TMP_ANI" ] || return 0
    unmount_all "$TMP_ANI"
    rm -f "$TMP_ANI" 2>/dev/null || true
    if [ -r "$_src" ]; then
        cp -f "$_src" "$TMP_ANI" 2>/dev/null || true
        chmod 644 "$TMP_ANI" 2>/dev/null || true
        label_floor "$TMP_ANI"
    fi
}

stage_custom_to_tmpfs() {
    _src=$1
    # Check free KB on /run (tmpfs) vs file size; fallback to /tmp if /run is tight
    _fkb=$(($(wc -c < "$_src" 2>/dev/null | tr -d ' ' || echo 0) / 1024 + 2048))
    _rfree=$(df -k "$RUNDIR" 2>/dev/null | awk 'NR==2{print $4}')
    case "$_rfree" in ''|*[!0-9]*) _rfree=0 ;; esac
    if [ "$_rfree" -gt "$_fkb" ]; then
        _dst="$TMPFS_MP4"
    else
        _dst="$ALT_TMPFS_MP4"
    fi
    cp -f "$_src" "$_dst.new" 2>/dev/null || return 1
    chmod 644 "$_dst.new" 2>/dev/null || true
    mv -f "$_dst.new" "$_dst" 2>/dev/null || return 1
    label_floor "$(dirname "$_dst")" "$_dst"
    printf '%s' "$_dst"
}

do_restore() {
    if [ "${IONIQAPP_MOCK:-0}" != "1" ]; then
        unmount_all_mp4
        if is_mounted "$BOOT_TARGET" || any_mp4_mounted; then
            log_bl "ERROR: could not unmount $BOOT_TARGET - the custom animation stays"
            echo "err:unmount_failed"
            return 1
        fi
        refresh_tmp_ani "$BOOT_TARGET"
    fi
    save_state "stock"
    rm -f "$TMPFS_MP4" "$ALT_TMPFS_MP4" 2>/dev/null || true
    log_bl "restored stock boot animation ($BOOT_TARGET)"
    echo "ok:stock"
}

do_apply() {
    _preset=$1
    _is_boot=${2:-0}
    valid_preset "$_preset" || { echo "err:invalid_preset"; return 1; }
    if is_stock_preset "$_preset"; then
        do_restore
        return
    fi

    if [ "$_preset" = "usb" ]; then
        # At boot, use cached custom_boot.mp4 directly; interactively, import newer USB .mp4 if present
        if [ "$_is_boot" != "1" ]; then
            _usb_src=$(find_usb_mp4 2>/dev/null || echo "")
            if [ -n "$_usb_src" ]; then
                cp -f "$_usb_src" "$CUSTOM_CACHE.tmp" 2>/dev/null || { echo "err:copy_failed"; return 1; }
                chmod 644 "$CUSTOM_CACHE.tmp" 2>/dev/null || true
                label_floor "$CUSTOM_CACHE.tmp"
                mv -f "$CUSTOM_CACHE.tmp" "$CUSTOM_CACHE" 2>/dev/null || { echo "err:copy_failed"; return 1; }
                label_floor "$CUSTOM_CACHE"
                sync 2>/dev/null || true
                log_bl "imported USB custom boot video: $_usb_src -> $CUSTOM_CACHE"
            fi
        fi
        if ! is_valid_mp4 "$CUSTOM_CACHE"; then
            echo "err:no_usb_mp4"
            return 1
        fi
        if [ "${IONIQAPP_MOCK:-0}" = "1" ]; then
            save_state "usb"
            log_bl "MOCK applied preset=usb ($CUSTOM_CACHE -> $BOOT_TARGET)"
            echo "ok:usb"
            return 0
        fi
        _staged=$(stage_custom_to_tmpfs "$CUSTOM_CACHE" || echo "")
        if [ -z "$_staged" ] || [ ! -s "$_staged" ]; then
            echo "err:stage_failed"
            return 1
        fi
        SRC_MP4="$_staged"
    else
        SRC_MP4="$APP_BIN/${_preset}.mp4"
        if [ "${IONIQAPP_MOCK:-0}" = "1" ]; then
            save_state "$_preset"
            log_bl "MOCK applied preset=$_preset ($SRC_MP4 -> $BOOT_TARGET)"
            echo "ok:$_preset"
            return 0
        fi
        if [ ! -f "$SRC_MP4" ] || [ ! -s "$SRC_MP4" ]; then
            echo "err:missing_preset"
            return 1
        fi
    fi

    if [ ! -f "$BOOT_TARGET" ]; then
        echo "err:missing_target"
        return 1
    fi
    unmount_all_mp4
    if [ "$_preset" != "usb" ]; then
        rm -f "$TMPFS_MP4" "$ALT_TMPFS_MP4" 2>/dev/null || true
    fi
    if ! "$MOUNT_BIN" --bind "$SRC_MP4" "$BOOT_TARGET" 2>>"$LOG"; then
        log_bl "ERROR: mount --bind $SRC_MP4 -> $BOOT_TARGET failed - the stock animation plays"
        # the old one is unmounted already: the app must show what is there (at boot the choice stays, for the next)
        [ "$_is_boot" = "1" ] || save_state "stock"
        echo "err:mount_failed"
        return 1
    fi
    "$MOUNT_BIN" -o remount,ro,bind "$BOOT_TARGET" 2>/dev/null || true
    refresh_tmp_ani "$SRC_MP4"
    save_state "$_preset"
    log_bl "applied boot video preset=$_preset (src=$SRC_MP4 -> $BOOT_TARGET)"
    echo "ok:$_preset"
}

case "${1:-state}" in
    apply)
        do_apply "${2:-stock}" 0
        ;;
    boot_apply)
        _cur=$(get_state)
        if [ "$_cur" != "stock" ]; then
            do_apply "$_cur" 1
        else
            echo "ok:stock"
        fi
        ;;
    restore)
        do_restore
        ;;
    state)
        get_state
        ;;
    target)
        printf '%s\n' "${BOOT_TARGET##*/}"
        ;;
    unmount)
        unmount_all_mp4
        ;;
    mounted)
        if [ "${IONIQAPP_MOCK:-0}" = "1" ]; then
            [ "$(get_state)" != "stock" ] && echo "1" || echo "0"
        else
            (is_mounted "$BOOT_TARGET" || any_mp4_mounted) && echo "1" || echo "0"
        fi
        ;;
    cached_size)
        if [ -f "$CUSTOM_CACHE" ]; then
            wc -c < "$CUSTOM_CACHE" 2>/dev/null | tr -d ' ' || echo 0
        else
            echo 0
        fi
        ;;
    usb_find)
        find_usb_mp4 2>/dev/null || echo ""
        ;;
    *)
        echo "Usage: $0 {apply <preset>|boot_apply|restore|state|target|unmount|mounted|cached_size|usb_find}" >&2
        exit 2
        ;;
esac
