#!/bin/sh
# payload.sh - Offline USB installer / live updater / log collector / uninstaller for IONIQ Tools.
# Coexists cleanly with addioCable (ioniq6-carplay): if no ioniqapp-only marker terminates early,
# hands over to payload.carplay.sh (and collects BOTH reports when generic collect/collect.txt is used!).
#
# Markers at USB stick root (also accepts .txt in any letter case, e.g. Windows "New -> Text Document"):
#   deploy-ioniqapp         patch QML on-car, install/update /rw_data/ioniqapp + service, reload Home live (NO reboot!)
#   deploy-ioniqapp-reboot  same as above, then cleanly reboot the head unit
#   collect-ioniqapp        1-step privacy-redacted diagnostic dump -> ioniqApp-bugreport.txt (NO reboot!)
#   diag-ioniqapp           alias for collect-ioniqapp (+ optional lan.sh recovery if present on stick)
#   uninstall-ioniqapp      stop service, remove unit & /rw_data/ioniqapp, reload Home live (NO reboot!)
set -u

PATH=/usr/sbin:/sbin:/usr/bin:/bin:$PATH
export PATH

usb_root=${1:-}
if [ -z "$usb_root" ] || [ ! -d "$usb_root" ]; then
    case "$0" in */*) usb_root=${0%/*} ;; *) usb_root=. ;; esac
fi
if [ ! -f "$usb_root/payload.sh" ]; then
    for d in /media/usb/*/* /media/usb/* /mnt/*; do
        [ -f "$d/payload.sh" ] && { usb_root=$d; break; }
    done
fi

# Stage static busybox if available on stick (exFAT has no execute bit)
if [ -f "$usb_root/sinon-busybox" ]; then BB="$usb_root/sinon-busybox"
elif [ -f "$usb_root/busybox" ]; then BB="$usb_root/busybox"
else BB=/bin/busybox; fi
if [ -f "$BB" ]; then
    cp "$BB" /tmp/.iqbb 2>/dev/null && chmod 755 /tmp/.iqbb && BB=/tmp/.iqbb
fi

LOG="$usb_root/IONIQAPP-INSTALL.log"
BASE=/rw_data/ioniqapp
MARKER_RO=0
usb_fsync() {
    "$BB" sync 2>/dev/null || sync 2>/dev/null || true
    for _p in "$@"; do
        [ -f "$_p" ] && dd if=/dev/null of="$_p" conv=notrunc,fsync >/dev/null 2>&1 || true
    done
    if [ -x /rw_data/ioniqapp/bin/ioniq-qmlpatch ]; then
        /rw_data/ioniqapp/bin/ioniq-qmlpatch --fsync "$@" 2>/dev/null || true
    fi
    "$BB" sync 2>/dev/null || sync 2>/dev/null || true
}
USB_EXPORT_LOCK=${IONIQ_USB_EXPORT_LOCK:-/tmp/ioniq-usb-export.lock}
USB_EXPORT_LOCK_HELD=0
usb_export_lock_release() {
    if [ "${USB_EXPORT_LOCK_HELD:-0}" = "1" ]; then
        _ulp=$(cat "$USB_EXPORT_LOCK/pid" 2>/dev/null || echo "")
        if [ -z "$_ulp" ] || [ "$_ulp" = "$$" ]; then
            rm -rf "$USB_EXPORT_LOCK" 2>/dev/null || true
        fi
        USB_EXPORT_LOCK_HELD=0
    fi
}
usb_export_lock_acquire() {
    _ulw=0
    _ulm=${IONIQ_USB_EXPORT_LOCK_WAIT:-90}
    while [ "$_ulw" -lt "$_ulm" ]; do
        if mkdir "$USB_EXPORT_LOCK" 2>/dev/null; then
            printf '%s\n' "$$" > "$USB_EXPORT_LOCK/pid" 2>/dev/null || true
            USB_EXPORT_LOCK_HELD=1
            trap 'usb_export_lock_release' EXIT INT TERM
            return 0
        fi
        _ulp=$(cat "$USB_EXPORT_LOCK/pid" 2>/dev/null || echo "")
        case "$_ulp" in
            ''|*[!0-9]*)
                if [ "$_ulw" -ge 2 ] && [ ! -s "$USB_EXPORT_LOCK/pid" ]; then
                    rm -rf "$USB_EXPORT_LOCK" 2>/dev/null || true
                    continue
                fi
                ;;
            *)
                if ! kill -0 "$_ulp" 2>/dev/null; then
                    rm -rf "$USB_EXPORT_LOCK" 2>/dev/null || true
                    continue
                fi
                ;;
        esac
        sleep 1
        _ulw=$((_ulw + 1))
    done
    return 1
}
log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo 0)" "$*" >> "$LOG"
    "$BB" sync 2>/dev/null || sync 2>/dev/null || true
}
reboot_hu() {
    if [ "${MARKER_RO:-0}" = "1" ]; then
        log "WARN: reboot skipped because USB marker could not be consumed (read-only stick; /run/ioniqapp_usb_done set)"
        return 0
    fi
    "$BB" sync 2>/dev/null || sync 2>/dev/null || true
    # Detach reboot into /tmp and exit payload.sh immediately so synchronous USB listeners
    # (SINON usbautomount / ERIS) release open handles on $usb_root and never deadlock
    # systemd's umount.target -> systemd-reboot.service on a black screen.
    cat > /tmp/.iq-reboot.sh <<'EOF'
#!/bin/sh
cd /tmp || exit 0
BB_BIN=${1:-/bin/busybox}
USB_MNT=${2:-}
sleep 1
"$BB_BIN" sync 2>/dev/null || sync 2>/dev/null || true
if [ -n "$USB_MNT" ]; then
    umount -l "$USB_MNT" 2>/dev/null || "$BB_BIN" umount -l "$USB_MNT" 2>/dev/null || true
fi
"$BB_BIN" sync 2>/dev/null || sync 2>/dev/null || true
if dbus-send --system --print-reply --reply-timeout=3000 \
    --dest=com.lge.car.micom \
    /Ihu \
    com.lge.car.micom.ihu.SetHWPeripheralReset \
    array:byte:0,0 >/dev/null 2>&1; then
    sleep 3
fi
/bin/systemctl --no-block reboot 2>/dev/null || systemctl --no-block reboot 2>/dev/null || true
sleep 3
"$BB_BIN" sync 2>/dev/null || sync 2>/dev/null || true
/bin/systemctl --force reboot 2>/dev/null || /sbin/reboot -f 2>/dev/null || "$BB_BIN" reboot -f 2>/dev/null || reboot -f 2>/dev/null
EOF
    chmod 755 /tmp/.iq-reboot.sh 2>/dev/null || true
    if command -v setsid >/dev/null 2>&1; then
        ( cd /tmp && setsid /bin/sh /tmp/.iq-reboot.sh "$BB" "$usb_root" </dev/null >/dev/null 2>&1 & )
    elif "$BB" setsid true >/dev/null 2>&1; then
        ( cd /tmp && "$BB" setsid /bin/sh /tmp/.iq-reboot.sh "$BB" "$usb_root" </dev/null >/dev/null 2>&1 & )
    else
        ( cd /tmp && nohup /bin/sh /tmp/.iq-reboot.sh "$BB" "$usb_root" </dev/null >/dev/null 2>&1 & )
    fi
    exit 0
}

# Case-insensitive marker helpers (supports Windows 'New -> Text Document' saving <marker>.txt)
# Is this file the marker (any case, also with ".txt")? basename and tr for every file and marker were some 3000 processes
# for a stick with nothing to do, 2 minutes in the car while CarPlay connects: only a name in capitals needs them.
is_marker() {    # <file> <marker>
    _im_b=${1##*/}
    case "$_im_b" in "$2"|"$2.txt") return 0 ;; esac
    [ ${#_im_b} -eq ${#2} ] || [ ${#_im_b} -eq $((${#2} + 4)) ] || return 1
    case "$_im_b" in *.[tT][xX][tT]) ;; *.*) return 1 ;; esac
    case "$_im_b" in *[ABCDEFGHIJKLMNOPQRSTUVWXYZ]*) ;; *) return 1 ;; esac
    _im_b=$(printf '%s' "$_im_b" | tr 'A-Z' 'a-z')
    [ "$_im_b" = "$2" ] || [ "$_im_b" = "$2.txt" ]
}
find_marker() {
    for _fm_f in "$usb_root"/*; do
        is_marker "$_fm_f" "$1" && [ -f "$_fm_f" ] || continue
        printf '%s\n' "$_fm_f"
        return 0
    done
    return 1
}
has_marker() { find_marker "$1" > /dev/null; }
consume_marker() {
    for _cm_f in "$usb_root"/*; do
        if is_marker "$_cm_f" "$1" && [ -f "$_cm_f" ]; then
            mv -f "$_cm_f" "$usb_root/$1.done" 2>/dev/null || rm -f "$_cm_f" 2>/dev/null || true
            if [ -f "$_cm_f" ]; then
                MARKER_RO=1
                log "WARN: failed to consume marker $_cm_f (read-only USB stick?) - writing /run/ioniqapp_usb_done and skipping reboot"
                : > /run/ioniqapp_usb_done 2>/dev/null || true
            fi
        fi
    done
}

notify_popup() {    # <title> <text> [ms]
    _t=$1; _b=$2
    if [ -x /rw_data/ioniqapp/bin/ioniq-popup.sh ]; then
        /bin/sh /rw_data/ioniqapp/bin/ioniq-popup.sh "$_t" "$_b" "${3:-9000}" >/dev/null 2>&1 || true
    elif [ -f "$usb_root/ioniqapp/bin/ioniq-popup.sh" ]; then
        /bin/sh "$usb_root/ioniqapp/bin/ioniq-popup.sh" "$_t" "$_b" "${3:-9000}" >/dev/null 2>&1 || true
    fi
}

chain_next() {
    [ "${IONIQAIO_NO_CHAIN:-0}" = "1" ] && return 0
    if [ -f "$usb_root/iap2/payload.sh" ]; then
        rm -f "$usb_root/payload.carplay.sh" 2>/dev/null || true
        IONIQAIO_FROM_IQ=1 /bin/sh "$usb_root/iap2/payload.sh" "$usb_root"
        return $?
    fi
    if [ -f "$usb_root/payload.carplay.sh" ]; then
        IONIQAIO_FROM_IQ=1 /bin/sh "$usb_root/payload.carplay.sh" "$usb_root"
        return $?
    fi
    if [ -f "$usb_root/payload.wifi.sh" ]; then
        /bin/sh "$usb_root/payload.wifi.sh" "$usb_root"
        return $?
    fi
    return 0
}

has_carplay_payload() {
    [ -f "$usb_root/payload.carplay.sh" ] || [ -f "$usb_root/iap2/payload.sh" ]
}

# A marker of addioCable, from the list in its own payload.sh on this stick
addio_setting() {
    for _as_p in "$usb_root/iap2/payload.sh" "$usb_root/payload.carplay.sh"; do
        [ -f "$_as_p" ] || continue
        for _as_m in $(sed -n 's/^MARKERS="\(.*\)"$/\1/p' "$_as_p"); do
            case "$_as_m" in collect|collect-keep|logs) continue ;; esac
            has_marker "$_as_m" && return 0
        done
        for _as_m in "$usb_root"/aa-dpi-[0-9]* "$usb_root"/aa-precond-soc-[0-9]*; do
            case "$_as_m" in *.done) ;; *) [ -f "$_as_m" ] && return 0 ;; esac
        done
        return 1
    done
    return 1
}

# ---- 1. UNINSTALL (top priority: live, instant rollback, zero reboot) ------------------------
if has_marker uninstall-ioniqapp || has_marker uninstall-all || has_marker uninstall; then
    COMBINED_UNINSTALL=0
    if { has_marker uninstall-all || has_marker uninstall; } && { [ "${IONIQAIO_NO_CHAIN:-0}" = "1" ] || has_carplay_payload; }; then
        COMBINED_UNINSTALL=1
    fi
    log "=== uninstall-ioniqapp start usb_root=$usb_root combined=$COMBINED_UNINSTALL ==="
    [ -x "$BASE/bin/ioniq-ota.sh" ] && /bin/sh "$BASE/bin/ioniq-ota.sh" off >/dev/null 2>&1 || true
    [ -x "$BASE/bin/ioniq-fastboot.sh" ] && /bin/sh "$BASE/bin/ioniq-fastboot.sh" release >/dev/null 2>&1 || true
    [ -x "$BASE/bin/ioniq-bootlogo.sh" ] && /bin/sh "$BASE/bin/ioniq-bootlogo.sh" restore >/dev/null 2>&1 || true
    [ -x "$BASE/bin/ioniq-avatar.sh" ] && /bin/sh "$BASE/bin/ioniq-avatar.sh" restore all >/dev/null 2>&1 || true
    for _dpf in "$BASE/ssh/db.pid" /rw_data/lan/db.pid; do
        if [ -f "$_dpf" ]; then
            _dp=$(cat "$_dpf" 2>/dev/null || echo "")
            [ -n "$_dp" ] && kill "$_dp" 2>/dev/null || true
            rm -f "$_dpf" 2>/dev/null || true
        fi
    done
    pkill -f 'dropbearmulti dropbear' 2>/dev/null || true
    pkill -x dropbear 2>/dev/null || true
    if command -v iptables >/dev/null 2>&1; then
        while iptables -D INPUT -p tcp --dport 2222 -j ACCEPT 2>/dev/null; do :; done
        while iptables -D OUTPUT -p tcp --sport 2222 -j ACCEPT 2>/dev/null; do :; done
    fi
    if command -v ip6tables >/dev/null 2>&1; then
        while ip6tables -D INPUT -p tcp --dport 2222 -j ACCEPT 2>/dev/null; do :; done
        while ip6tables -D OUTPUT -p tcp --sport 2222 -j ACCEPT 2>/dev/null; do :; done
    fi
    [ -x "$BASE/bin/ioniqapp-boot.sh" ] && /bin/sh "$BASE/bin/ioniqapp-boot.sh" stop 2>/dev/null || true
    for _hd in /app/share/AppHomeScreen/qml_eco3.0 /app/share/AppHomeScreen/qml_new2.0 /app/share/AppHomeScreen/qml_genesis; do
        [ -f "$BASE/ui/HomeTiles.sh" ] && [ -d "$_hd" ] && /bin/sh "$BASE/ui/HomeTiles.sh" stop "$_hd" 2>/dev/null || true
        for _rel in \
            component/QMenuItemNoDragComp.qml \
            component/QMenuItemAllowEmpty.qml \
            component/QMenuItemAllowEmptyComp.qml \
            component/QCustomizedMenuListAllowEmpty.qml \
            HomeScreen/Screen_HomeScreen_AllMenus_Rearrange_Adv.qml; do
            _hf="$_hd/$_rel"
            if [ -f "$_hf" ] && [ "$(head -n 1 "$_hf" 2>/dev/null || true)" = "// EcoHomeTiles v2 ioniqapp" ]; then
                while grep -qF " $_hf " /proc/mounts 2>/dev/null; do umount -l "$_hf" 2>/dev/null || break; done
            fi
        done
    done
    pkill -x ioniqappd 2>/dev/null || true
    pkill -x ioniqtermd 2>/dev/null || true
    pkill -x ioniq-carinfo 2>/dev/null || true
    for _m in \
        /app/share/AppHomeScreen/qml_eco3.0/HomeScreen/QHMI_HomeScreenMain_Advanced.qml \
        /app/share/AppHomeScreen/qml_eco3.0/component/QMenuPageNoDrag.qml \
        /app/share/AppHomeScreen/qml_eco3.0/component/QButtonBatteryHomeItemEco3.qml \
        /app/share/AppStandbyClock/qml_eco3.0/Screen_AppStandbyClock_Confirm_Profile.qml \
        /app/share/AppStandbyClock/qml_eco3.0/Screen_AppStandbyClock_Confirm.qml \
        /app/share/Statusbar/qml_eco3.0/main.qml \
        /app/share/AppOSDManager/qml_eco3.0/mainOSD.qml \
        /app/share/AppHomeScreen/qml_new2.0/HomeScreen/QHMI_HomeScreenMain_Advanced.qml \
        /app/share/AppHomeScreen/qml_new2.0/component/QMenuPageNoDrag.qml \
        /app/share/AppStandbyClock/new_qml/Screen_AppStandbyClock_Confirm_Profile.qml \
        /app/share/AppStandbyClock/new_qml/Screen_AppStandbyClock_Confirm.qml \
        /app/share/Statusbar/qml_new2.0/main.qml \
        /app/share/AppOSDManager/qml_new2.0/mainOSD.qml \
        /app/share/AppHomeScreen/qml_genesis/HomeScreen/QHMI_HomeScreenMain_Advanced.qml \
        /app/share/AppHomeScreen/qml_genesis/component/QMenuPageNoDrag.qml \
        /app/share/AppStandbyClock/qml_genesis/Screen_AppStandbyClock_Confirm_Profile.qml \
        /app/share/AppStandbyClock/qml_genesis/Screen_AppStandbyClock_Confirm.qml \
        /app/share/Statusbar/qml_genesis/main.qml \
        /app/share/AppOSDManager/qml_genesis/mainOSD.qml \
        /app/plugins/CompassWidget/qml/QHMI_CompassWidget_Main_AW.qml \
        /app/plugins/ClockWidget/qml/QHMI_ClockWidget_ScreenMain_AW.qml \
        /app/bin/hyundaiENew.mp4; do
        while grep -qF " $_m " /proc/mounts 2>/dev/null; do umount -l "$_m" 2>/dev/null || break; done
    done
    rm -rf /run/ioniqapp /tmp/ioniqapp-qml /tmp/ioniqapp-boot.mp4 /tmp/ioniq_panel 2>/dev/null || true
    if [ -f /etc/systemd/system/ioniqapp.service ] || [ -L /etc/systemd/system/multi-user.target.wants/ioniqapp.service ]; then
        mount -o remount,rw / 2>/dev/null || true
        rm -f /etc/systemd/system/multi-user.target.wants/ioniqapp.service /etc/systemd/system/ioniqapp.service
        systemctl daemon-reload 2>/dev/null || true
        "$BB" sync 2>/dev/null || sync 2>/dev/null || true
        mount -o remount,ro / 2>/dev/null || true
    fi
    # Resolve brand name BEFORE deleting /rw_data/ioniqapp
    _UNINST_TOOLS="IONIQ Tools"
    _UNINST_APP="IONIQ Control"
    if [ -f /rw_data/ioniqapp/bin/ioniq-lang.sh ]; then
        SETTINGS_FILE=/rw_data/ioniqapp/settings.conf
        LANG_DIR=/rw_data/ioniqapp/bin
        . /rw_data/ioniqapp/bin/ioniq-lang.sh
        _UNINST_TOOLS=$(brand_tools_name)
        _UNINST_APP=$(brand_app_name)
    fi
    if [ "$COMBINED_UNINSTALL" != "1" ]; then
        notify_popup "$_UNINST_TOOLS - Uninstalled" "$_UNINST_APP & Terminal removed cleanly (100% factory stock, no reboot needed)."
    fi
    rm -rf /rw_data/ioniqapp
    if [ "$COMBINED_UNINSTALL" != "1" ]; then
        pkill -x AppHomeScreen 2>/dev/null || true
    fi
    consume_marker deploy-ioniqapp
    consume_marker deploy-ioniqapp-reboot
    consume_marker collect-ioniqapp
    consume_marker collect-ioniqapp-keep
    consume_marker uninstall-ioniqapp
    if [ "$COMBINED_UNINSTALL" != "1" ]; then
        consume_marker uninstall-all
        consume_marker uninstall
    fi
    echo "IONIQ Tools (ioniqApp) uninstalled cleanly at $(date 2>/dev/null || echo 0)." > "$usb_root/IONIQAPP-UNINSTALLED.txt" 2>/dev/null || true
    log "uninstalled cleanly (combined=$COMBINED_UNINSTALL, IONIQAPP-UNINSTALLED.txt written)"
    chain_next
    exit $?
fi

# ---- 2. PRIVACY-REDACTED LOG & BUG-REPORT COLLECTOR (no reboot) ------------------------------
WANT_IQ_COLLECT=0
GENERIC_COLLECT=0
if ! has_marker deploy && ! has_marker deploy-all && ! has_marker deploy-ioniqapp && ! has_marker deploy-ioniqapp-reboot; then
    if has_marker collect-ioniqapp || has_marker diag-ioniqapp || has_marker collect-ioniqapp-keep; then
        WANT_IQ_COLLECT=1
    elif has_marker collect || has_marker logs || has_marker collect-keep; then
        WANT_IQ_COLLECT=1
        GENERIC_COLLECT=1
        if ! has_marker collect && ! has_marker logs; then
            _iq_ckf=$(find_marker collect-keep || true)
            _iq_ckv=""
            [ -n "$_iq_ckf" ] && _iq_ckv=$(tr -d '\r\n ' < "$_iq_ckf" 2>/dev/null || true)
            # Armed by an install, not by a person: not at a start of the car with the stick in it (see addioCable), and
            # not when the stick is there for a setting of addioCable, which must not wait for a report
            if [ "$_iq_ckv" = "auto" ] && addio_setting; then
                WANT_IQ_COLLECT=0
                GENERIC_COLLECT=0
            elif [ "$_iq_ckv" = "auto-post-deploy" ] || [ "$_iq_ckv" = "auto" ]; then
                _iq_up=$(awk '{print int($1)}' "${UPTIME_FILE:-/proc/uptime}" 2>/dev/null || echo 999)
                case "$_iq_up" in ''|*[!0-9]*) _iq_up=999 ;; esac
                if [ "$_iq_up" -lt 75 ]; then
                    WANT_IQ_COLLECT=0
                    GENERIC_COLLECT=0
                fi
            fi
        fi
    fi
fi

if [ "$WANT_IQ_COLLECT" = "1" ]; then
    usb_export_lock_acquire || log "WARN: USB export lock busy after timeout; continuing collect"
    COLLECTOR=""
    for _c in \
        "$usb_root/ioniqapp/bin/collect_logs.sh" \
        "$usb_root/scripts/collect_ioniqapp_logs.sh" \
        /rw_data/ioniqapp/bin/collect_logs.sh; do
        [ -f "$_c" ] && { COLLECTOR="$_c"; break; }
    done
    COLLECT_OK=0
    COMBINED_COLLECT=0
    if [ "$GENERIC_COLLECT" = "1" ] && { [ "${IONIQAIO_NO_CHAIN:-0}" = "1" ] || has_carplay_payload; }; then
        COMBINED_COLLECT=1
    fi
    if [ -n "$COLLECTOR" ]; then
        if [ "$COMBINED_COLLECT" = "1" ]; then
            COLLECT_NO_POPUP=1 COLLECT_MORE_FOLLOWS=1 /bin/sh "$COLLECTOR" "$usb_root" >> "$LOG" 2>&1 && COLLECT_OK=1
        else
            COLLECT_DEFER_POPUP=1 /bin/sh "$COLLECTOR" "$usb_root" >> "$LOG" 2>&1 && COLLECT_OK=1
        fi
        if [ "$COLLECT_OK" = "1" ]; then
            log "collect: generated privacy-redacted ioniqApp-bugreport.txt + ioniqApp-logs.tar.gz + IONIQAPP-LOGS-READY.txt (combined=$COMBINED_COLLECT)"
        else
            log "collect: FAILED - no new report was written (combined=$COMBINED_COLLECT)"
        fi
    else
        log "collect: collect_logs.sh not found on stick or unit"
    fi
    if has_marker diag-ioniqapp && [ -f "$usb_root/lan.sh" ]; then
        /bin/sh "$usb_root/lan.sh" "$usb_root" >> "$LOG" 2>&1 || true
    fi
    if ! has_marker collect-ioniqapp-keep; then
        consume_marker collect-ioniqapp
        consume_marker diag-ioniqapp
    fi
    # If generic collect/logs was used on a standalone IONIQ Tools stick (no chained CarPlay), consume it here;
    # if addioCable is also present, leave generic collect intact so addioCable collects its report too!
    if [ "$GENERIC_COLLECT" = "1" ] && [ "$COMBINED_COLLECT" != "1" ]; then
        if ! has_marker collect-keep; then
            consume_marker collect
            consume_marker logs
        fi
    fi
    usb_fsync "$usb_root/ioniqApp-bugreport.txt" "$usb_root/ioniqApp-logs.tar.gz" "$usb_root/IONIQAPP-LOGS-READY.txt" "$LOG" "$usb_root/collect-ioniqapp.done" "$usb_root/collect.done" "$usb_root"
    if [ "$COLLECT_OK" = "1" ] && [ "$COMBINED_COLLECT" != "1" ]; then
        /bin/sh "$COLLECTOR" --popup-only "$usb_root" >/dev/null 2>&1 || true
    fi
    # Release before chain_next so addioCable's payload.carplay.sh can acquire the same lock cleanly
    usb_export_lock_release
    if ! has_marker deploy-ioniqapp && ! has_marker deploy-ioniqapp-reboot && ! has_marker deploy-all; then
        chain_next
        exit $?
    fi
fi

# ---- 3. INSTALL / LIVE UPDATE (zero-proprietary-input on-car QML patch + SHA check) ----------
DO_DEPLOY=0
DO_REBOOT=0
MARKER=""
if has_marker deploy-ioniqapp-reboot; then
    DO_DEPLOY=1; DO_REBOOT=1; MARKER="deploy-ioniqapp-reboot"
elif has_marker deploy-ioniqapp; then
    DO_DEPLOY=1; DO_REBOOT=0; MARKER="deploy-ioniqapp"
elif has_marker deploy-all; then
    DO_DEPLOY=1; DO_REBOOT=0; MARKER="deploy-all"
fi

if [ "$DO_DEPLOY" = "1" ]; then
    log "=== $MARKER start usb_root=$usb_root ==="

    resolve_preinstall_tools_name() {
        _pt_name="IONIQ Tools"
        for _pt_ls in "$BASE/bin/ioniq-lang.sh" "$usb_root/ioniqapp/bin/ioniq-lang.sh"; do
            if [ -f "$_pt_ls" ]; then
                SETTINGS_FILE="$BASE/settings.conf"
                LANG_DIR="${_pt_ls%/*}"
                # shellcheck disable=SC1090
                . "$_pt_ls"
                if [ -f "$SETTINGS_FILE" ]; then
                    _pt_name=$(brand_tools_name)
                elif [ "$(detect_brand)" = "kia" ]; then
                    _pt_name="Kia Tools"
                fi
                break
            fi
        done
        printf '%s\n' "$_pt_name"
    }

    # What is being installed and what not to do meanwhile, on the screen from the first second: with
    # addioCable on the stick the whole install takes 2-4 minutes and ends with a restart.
    install_notice() {
        _in_what="$(resolve_preinstall_tools_name) $(tr -d '\r\n' < "$usb_root/ioniqapp/bin/version.txt" 2>/dev/null)"
        _in_what=${_in_what% }
        _in_end=live
        _in_plus=""
        [ "$DO_REBOOT" = "1" ] && _in_end=restart
        if { has_marker deploy || has_marker deploy-all; } && { [ "${IONIQAIO_NO_CHAIN:-0}" = "1" ] || has_carplay_payload; }; then
            _in_end=long
            _in_addio=$(sed -n 's/^ADDIO_VERSION=\([A-Za-z0-9._-]*\).*/\1/p' "$usb_root/iap2/iap2_bridge.sh" 2>/dev/null | head -n 1)
            _in_plus=" (+ addioCable${_in_addio:+ $_in_addio})"    # at the end: the title has room for one name
        fi
        _in_lang=en
        for _in_ls in "$BASE/bin/ioniq-lang.sh" "$usb_root/ioniqapp/bin/ioniq-lang.sh"; do
            [ -f "$_in_ls" ] || continue
            SETTINGS_FILE="$BASE/settings.conf"
            LANG_DIR="${_in_ls%/*}"
            # shellcheck disable=SC1090
            . "$_in_ls"
            if [ -f "$SETTINGS_FILE" ]; then _in_lang=$(get_lang); else _in_lang=$(detect_lang); fi
            break
        done
        # Texts here and not in lang_*.txt: the installed files are from the version before this one.
        case "$_in_lang" in
            de) _in_t="$_in_what wird installiert"
                _in_b="Bitte nichts berühren, den USB-Stick nicht abziehen und das Auto nicht ausschalten."
                _in_long="Es dauert 2-4 Minuten, danach startet der Bildschirm von selbst neu."
                _in_restart="Danach startet der Bildschirm von selbst neu."
                _in_live="Eine Meldung zeigt, wenn es fertig ist." ;;
            fr) _in_t="Installation : $_in_what"
                _in_b="Ne touchez à rien, ne retirez pas la clé USB et ne coupez pas la voiture."
                _in_long="Cela prend 2 à 4 minutes, puis l'écran redémarre tout seul."
                _in_restart="L'écran redémarre ensuite tout seul."
                _in_live="Un message s'affiche à la fin." ;;
            it) _in_t="Installazione: $_in_what"
                _in_b="Non toccare nulla, non rimuovere la chiavetta USB e non spegnere l'auto."
                _in_long="Ci vogliono 2-4 minuti, poi lo schermo si riavvia da solo."
                _in_restart="Poi lo schermo si riavvia da solo."
                _in_live="Un messaggio avvisa quando ha finito." ;;
            sv) _in_t="Installerar $_in_what"
                _in_b="Rör ingenting, ta inte ut USB-minnet och stäng inte av bilen."
                _in_long="Det tar 2-4 minuter, sedan startar skärmen om av sig själv."
                _in_restart="Sedan startar skärmen om av sig själv."
                _in_live="Ett meddelande visas när det är klart." ;;
            tr) _in_t="Yükleniyor: $_in_what"
                _in_b="Lütfen hiçbir şeye dokunmayın, USB belleği çıkarmayın ve aracı kapatmayın."
                _in_long="2-4 dakika sürer, sonra ekran kendiliğinden yeniden başlar."
                _in_restart="Sonra ekran kendiliğinden yeniden başlar."
                _in_live="Bitince bir mesaj görünür." ;;
            pl) _in_t="Trwa instalacja: $_in_what"
                _in_b="Niczego nie dotykaj, nie wyjmuj pendrive'a i nie wyłączaj auta."
                _in_long="Potrwa to 2-4 minuty, potem ekran sam uruchomi się ponownie."
                _in_restart="Potem ekran sam uruchomi się ponownie."
                _in_live="Po zakończeniu pojawi się komunikat." ;;
            sk) _in_t="Inštaluje sa: $_in_what"
                _in_b="Ničoho sa nedotýkajte, nevyťahujte USB kľúč a nevypínajte auto."
                _in_long="Potrvá to 2-4 minúty, potom sa obrazovka sama reštartuje."
                _in_restart="Potom sa obrazovka sama reštartuje."
                _in_live="Po dokončení sa zobrazí správa." ;;
            es) _in_t="Instalando $_in_what"
                _in_b="No toque nada, no retire la memoria USB ni apague el coche."
                _in_long="Tarda de 2 a 4 minutos y después la pantalla se reinicia sola."
                _in_restart="Después la pantalla se reinicia sola."
                _in_live="Un mensaje avisa cuando termina." ;;
            *)  _in_t="Installing $_in_what"
                _in_b="Please do not touch anything, unplug the USB stick or switch the car off."
                _in_long="It takes 2-4 minutes, then the screen restarts by itself."
                _in_restart="The screen then restarts by itself."
                _in_live="A message shows when it is done." ;;
        esac
        # Nothing may be written to the unit before the checks: a first install has no log folder yet
        [ -d "$BASE/logs" ] || { IONIQAPP_BASE=/tmp/.iq-popup; export IONIQAPP_BASE; }
        case "$_in_end" in
            long) notify_popup "$_in_t" "$_in_b $_in_long$_in_plus" 60000 ;;
            restart) notify_popup "$_in_t" "$_in_b $_in_restart" 15000 ;;
            *) notify_popup "$_in_t" "$_in_b $_in_live" 10000 ;;
        esac
    }
    ( install_notice ) < /dev/null > /dev/null 2>&1 &
    _notice_pid=$!

    deploy_fail() {
        _df_msg=$1
        log "$_df_msg"
        _df_tools=$(resolve_preinstall_tools_name)
        {
            echo "$_df_tools USB installation stopped safely (head unit untouched) at $(date 2>/dev/null || echo 0)."
            echo "Reason: $_df_msg"
            echo ""
            echo "How to fix:"
            echo "1. Re-extract the latest IONIQ-Tools-USB-Install.zip (or IONIQ-AIO-USB-Install.zip) onto a freshly formatted FAT32/exFAT USB stick."
            echo "2. Always click 'Safely Remove / Eject USB' on Windows or macOS before unplugging the stick so small checksum files are not left empty (0 bytes)."
            echo "3. See IONIQAPP-INSTALL.log on this stick for full details."
        } > "$usb_root/IONIQAPP-INSTALL-FAILED.txt" 2>/dev/null || true
        usb_fsync "$LOG" "$usb_root/IONIQAPP-INSTALL-FAILED.txt" "$usb_root"
        wait "$_notice_pid" 2>/dev/null || true    # not after this one
        notify_popup "$_df_tools - USB Copy Incomplete" "USB stick files failed verification (unit untouched). Re-extract ZIP and Safely Eject USB."
        exit 1
    }

    # Early platform gate: refuse before touching /rw_data if not a writable Linux Gen5W_L unit
    if [ ! -d "${IONIQ_TEST_APPSHARE:-/app/share/AppHomeScreen}" ] || [ ! -w "${IONIQ_TEST_RWDATA:-/rw_data}" ]; then
        deploy_fail "REFUSED: unsupported or read-only target (require /app/share/AppHomeScreen and writable /rw_data) - unit untouched"
    fi

    if [ ! -d "$usb_root/ioniqapp" ]; then
        deploy_fail "ERROR: missing ioniqapp/ directory on stick - unit untouched"
    fi

    # Fail-closed bundle integrity check (supports CRLF/UTF-8 BOM normalization + root SHA256SUMS fallback if ioniqapp/SHA256SUMS is 0-byte on FAT32)
    if [ ! -f "$usb_root/ioniqapp/SHA256SUMS" ] && [ ! -f "$usb_root/SHA256SUMS" ]; then
        deploy_fail "ERROR: missing ioniqapp/SHA256SUMS on stick (fail-closed) - unit untouched"
    fi
    SHA256_BIN=""
    if command -v sha256sum >/dev/null 2>&1; then
        SHA256_BIN="sha256sum"
    elif "$BB" sha256sum </dev/null >/dev/null 2>&1; then
        SHA256_BIN="$BB sha256sum"
    elif command -v shasum >/dev/null 2>&1; then
        SHA256_BIN="shasum -a 256"
    fi
    if [ -z "$SHA256_BIN" ]; then
        deploy_fail "FAIL: sha256sum missing - refusing unverified install"
    fi

    SUMS_TMP=/tmp/.iq-sums.$$
    rm -f "$SUMS_TMP" 2>/dev/null || true
    SUMS_SRC=""
    BOM=$(printf '\357\273\277')
    if [ -s "$usb_root/ioniqapp/SHA256SUMS" ]; then
        tr -d '\r' < "$usb_root/ioniqapp/SHA256SUMS" 2>/dev/null \
            | sed "1s/^$BOM//" \
            | grep -E '^[0-9A-Fa-f]{64} [ *][^[:space:]]' > "$SUMS_TMP" 2>/dev/null || true
        [ -s "$SUMS_TMP" ] && SUMS_SRC="ioniqapp/SHA256SUMS"
    fi
    if [ -z "$SUMS_SRC" ] && [ -s "$usb_root/SHA256SUMS" ]; then
        tr -d '\r' < "$usb_root/SHA256SUMS" 2>/dev/null \
            | sed "1s/^$BOM//" \
            | sed -n 's/^\([0-9A-Fa-f]\{64\}\) [ *]\.\{0,1\}\/*ioniqapp\//\1  /p' > "$SUMS_TMP" 2>/dev/null || true
        if [ -s "$SUMS_TMP" ]; then
            SUMS_SRC="root SHA256SUMS fallback"
            log "WARN: ioniqapp/SHA256SUMS empty or unreadable; falling back to root SHA256SUMS"
        fi
    fi
    if [ -z "$SUMS_SRC" ] || [ ! -s "$SUMS_TMP" ]; then
        if [ -f "$usb_root/ioniqapp/SHA256SUMS" ]; then
            _sz_iq=$(wc -c < "$usb_root/ioniqapp/SHA256SUMS" 2>/dev/null | tr -d ' ')
        else
            _sz_iq=missing
        fi
        if [ -f "$usb_root/SHA256SUMS" ]; then
            _sz_rt=$(wc -c < "$usb_root/SHA256SUMS" 2>/dev/null | tr -d ' ')
        else
            _sz_rt=missing
        fi
        rm -f "$SUMS_TMP" 2>/dev/null || true
        deploy_fail "ERROR: ioniqapp/SHA256SUMS has no valid SHA256 lines (ioniqapp/SHA256SUMS=${_sz_iq}B root/SHA256SUMS=${_sz_rt}B; incomplete USB copy or unsafe eject) - unit untouched"
    fi

    # Completeness gate: every required binary/script and every non-dotfile under bin/, ui/, systemd/, payload.sh must be covered by $SUMS_TMP
    SUMS_MISSING=$(
        cd "$usb_root/ioniqapp" && {
            for _req in bin/ioniqappd bin/ioniqtermd bin/ioniq-qmlpatch bin/ioniqapp-ctl.sh bin/ioniqapp-boot.sh ui/IoniqControlApp.qml; do
                printf '%s\n' "$_req"
            done
            for _f in payload.sh bin/* ui/* systemd/*; do
                [ -f "$_f" ] || continue
                case "${_f##*/}" in (.*) continue ;; esac
                printf '%s\n' "$_f"
            done
        } | awk '
            NR==FNR {
                p=$0
                sub(/^[0-9A-Fa-f]+ [ *]/, "", p)
                sub(/^\.\//, "", p)
                ok[p]=1
                next
            }
            {
                q=$0
                sub(/^\.\//, "", q)
                if (!(q in ok)) { print q; exit }
            }
        ' "$SUMS_TMP" -
    )
    if [ -n "$SUMS_MISSING" ]; then
        rm -f "$SUMS_TMP" 2>/dev/null || true
        deploy_fail "ERROR: incomplete or unverified bundle entry '$SUMS_MISSING' missing from $SUMS_SRC - unit untouched"
    fi
    if ! ( cd "$usb_root/ioniqapp" && $SHA256_BIN -c "$SUMS_TMP" >> "$LOG" 2>&1 ); then
        rm -f "$SUMS_TMP" 2>/dev/null || true
        deploy_fail "ERROR: ioniqapp/SHA256SUMS check FAILED ($SUMS_SRC) - unit untouched"
    fi
    rm -f "$SUMS_TMP" 2>/dev/null || true
    rm -f "$usb_root/IONIQAPP-INSTALL-FAILED.txt" 2>/dev/null || true
    log "ioniqapp/SHA256SUMS verified OK ($SUMS_SRC)"
    [ "${IONIQ_TEST_SUMS_ONLY:-0}" = "1" ] && exit 0

    if [ ! -f "$usb_root/ioniqapp/bin/ioniq-qmlpatch" ]; then
        deploy_fail "ERROR: missing ioniqapp/bin/ioniq-qmlpatch on stick - unit untouched"
    fi

    # Stage static ioniq-qmlpatch into /tmp (exFAT mounts have no execute permission)
    PATCHER=/tmp/.iq-qmlpatch.$$
    if ! cp -f "$usb_root/ioniqapp/bin/ioniq-qmlpatch" "$PATCHER" || ! chmod 755 "$PATCHER"; then
        rm -f "$PATCHER" 2>/dev/null || true
        log "ERROR: failed to stage ioniq-qmlpatch in /tmp - unit untouched"
        exit 1
    fi
    command -v chsmack >/dev/null 2>&1 && chsmack -a '_' "$PATCHER" 2>/dev/null || true

    if [ ! -f /app/share/AppHomeScreen/qml_eco3.0/HomeScreen/QHMI_HomeScreenMain_Advanced.qml ] && \
       [ ! -f /app/share/AppHomeScreen/qml_new2.0/HomeScreen/QHMI_HomeScreenMain_Advanced.qml ] && \
       [ ! -f /app/share/AppHomeScreen/qml_genesis/HomeScreen/QHMI_HomeScreenMain_Advanced.qml ]; then
        rm -f "$PATCHER" 2>/dev/null || true
        log "REFUSED: unsupported head unit (missing /app/share/AppHomeScreen/qml_{eco3.0,new2.0,genesis}) - unit untouched"
        exit 1
    fi

    WAS_INSTALLED=0
    [ -x /rw_data/ioniqapp/bin/ioniqapp-boot.sh ] && WAS_INSTALLED=1

    # Unmount any existing HomeTiles & QML overlays across all 3 themes so ioniq-qmlpatch inspects genuine stock QML on '/'
    for _hd in /app/share/AppHomeScreen/qml_eco3.0 /app/share/AppHomeScreen/qml_new2.0 /app/share/AppHomeScreen/qml_genesis; do
        [ -f /rw_data/ioniqapp/ui/HomeTiles.sh ] && [ -d "$_hd" ] && /bin/sh /rw_data/ioniqapp/ui/HomeTiles.sh stop "$_hd" 2>/dev/null || true
        for _rel in \
            component/QMenuItemNoDragComp.qml \
            component/QMenuItemAllowEmpty.qml \
            component/QMenuItemAllowEmptyComp.qml \
            component/QCustomizedMenuListAllowEmpty.qml \
            HomeScreen/Screen_HomeScreen_AllMenus_Rearrange_Adv.qml; do
            _hf="$_hd/$_rel"
            if [ -f "$_hf" ] && [ "$(head -n 1 "$_hf" 2>/dev/null || true)" = "// EcoHomeTiles v2 ioniqapp" ]; then
                while grep -qF " $_hf " /proc/mounts 2>/dev/null; do umount -l "$_hf" 2>/dev/null || break; done
            fi
        done
    done
    for _m in \
        /app/share/AppHomeScreen/qml_eco3.0/HomeScreen/QHMI_HomeScreenMain_Advanced.qml \
        /app/share/AppHomeScreen/qml_eco3.0/component/QMenuPageNoDrag.qml \
        /app/share/AppHomeScreen/qml_eco3.0/component/QButtonBatteryHomeItemEco3.qml \
        /app/share/AppStandbyClock/qml_eco3.0/Screen_AppStandbyClock_Confirm_Profile.qml \
        /app/share/AppStandbyClock/qml_eco3.0/Screen_AppStandbyClock_Confirm.qml \
        /app/share/Statusbar/qml_eco3.0/main.qml \
        /app/share/AppOSDManager/qml_eco3.0/mainOSD.qml \
        /app/share/AppHomeScreen/qml_new2.0/HomeScreen/QHMI_HomeScreenMain_Advanced.qml \
        /app/share/AppHomeScreen/qml_new2.0/component/QMenuPageNoDrag.qml \
        /app/share/AppStandbyClock/new_qml/Screen_AppStandbyClock_Confirm_Profile.qml \
        /app/share/AppStandbyClock/new_qml/Screen_AppStandbyClock_Confirm.qml \
        /app/share/Statusbar/qml_new2.0/main.qml \
        /app/share/AppOSDManager/qml_new2.0/mainOSD.qml \
        /app/share/AppHomeScreen/qml_genesis/HomeScreen/QHMI_HomeScreenMain_Advanced.qml \
        /app/share/AppHomeScreen/qml_genesis/component/QMenuPageNoDrag.qml \
        /app/share/AppStandbyClock/qml_genesis/Screen_AppStandbyClock_Confirm_Profile.qml \
        /app/share/AppStandbyClock/qml_genesis/Screen_AppStandbyClock_Confirm.qml \
        /app/share/Statusbar/qml_genesis/main.qml \
        /app/share/AppOSDManager/qml_genesis/mainOSD.qml; do
        while grep -qF " $_m " /proc/mounts 2>/dev/null; do umount -l "$_m" 2>/dev/null || break; done
    done

    QML_TMP=/tmp/.iq-patched-qml.$$
    rm -rf "$QML_TMP"
    mkdir -p "$QML_TMP"
    PATCHED_THEMES=0
    PATCH_FAILED=0

    for _t in eco3.0 new2.0 genesis; do
        case "$_t" in
            eco3.0)
                _hd=/app/share/AppHomeScreen/qml_eco3.0
                _sd=/app/share/AppStandbyClock/qml_eco3.0
                _bd=/app/share/Statusbar/qml_eco3.0
                _od=/app/share/AppOSDManager/qml_eco3.0
                ;;
            new2.0)
                _hd=/app/share/AppHomeScreen/qml_new2.0
                _sd=/app/share/AppStandbyClock/new_qml
                _bd=/app/share/Statusbar/qml_new2.0
                _od=/app/share/AppOSDManager/qml_new2.0
                ;;
            genesis)
                _hd=/app/share/AppHomeScreen/qml_genesis
                _sd=/app/share/AppStandbyClock/qml_genesis
                _bd=/app/share/Statusbar/qml_genesis
                _od=/app/share/AppOSDManager/qml_genesis
                ;;
        esac
        [ -f "$_hd/component/QMenuPageNoDrag.qml" ] && [ -f "$_hd/HomeScreen/QHMI_HomeScreenMain_Advanced.qml" ] || continue
        [ -d "$_sd" ] || _sd=""
        [ -d "$_bd" ] || _bd=""
        [ -d "$_od" ] || _od=""
        if "$PATCHER" "$_hd" "$QML_TMP/$_t" "$_sd" "$_bd" "" "" "$_od" >> "$LOG" 2>&1; then
            PATCHED_THEMES=$((PATCHED_THEMES + 1))
            log "patched theme $_t OK"
        else
            PATCH_FAILED=$((PATCH_FAILED + 1))
            log "WARN: theme $_t anchor check failed"
        fi
    done

    rm -f "$PATCHER" 2>/dev/null || true
    if [ "$PATCHED_THEMES" -eq 0 ]; then
        rm -rf "$QML_TMP" 2>/dev/null || true
        log "REFUSED: stock QML anchor verification failed on this firmware (0 themes matched) - unit untouched"
        [ "$WAS_INSTALLED" = "1" ] && /bin/sh /rw_data/ioniqapp/bin/ioniqapp-boot.sh start 2>/dev/null || true
        _uf_tools=$(resolve_preinstall_tools_name)
        notify_popup "$_uf_tools - Unsupported Firmware" "Stock QML anchors did not match. No changes were made (see IONIQAPP-INSTALL.log)."
        printf '1\n' > "$usb_root/collect-ioniqapp" 2>/dev/null || true
        if { has_marker deploy || has_marker deploy-all; } && { [ "${IONIQAIO_NO_CHAIN:-0}" = "1" ] || has_carplay_payload; }; then
            consume_marker deploy-ioniqapp
            printf '1\n' > "$usb_root/collect" 2>/dev/null || true
            log "handing over to addioCable deploy despite IONIQ Tools QML refusal (collect armed)"
            "$BB" sync 2>/dev/null || sync 2>/dev/null || true
            chain_next
            exit $?
        fi
        exit 1
    fi
    log "preflight & on-car QML anchor patch OK (themes=$PATCHED_THEMES failed=$PATCH_FAILED)"

    # Stop previous daemons cleanly (waits for exit + SIGKILL) before replacing files
    [ -x /rw_data/ioniqapp/bin/ioniqapp-boot.sh ] && /bin/sh /rw_data/ioniqapp/bin/ioniqapp-boot.sh stop 2>/dev/null || true

    mkdir -p /rw_data/ioniqapp/bin /rw_data/ioniqapp/ui /rw_data/ioniqapp/qml /rw_data/ioniqapp/home
    rm -rf /rw_data/ioniqapp/omp /rw_data/ioniqapp/bin/omp /rw_data/ioniqapp/qml.new 2>/dev/null || true

    # Atomic binary copy (avoids ETXTBSY even if an old binary inode is still mapped)
    COPY_OK=1
    for f in "$usb_root/ioniqapp/bin/"*; do
        [ -f "$f" ] || continue
        bn=${f##*/}
        case "$bn" in .*) continue ;; esac
        if ! cp -f "$f" "/rw_data/ioniqapp/bin/$bn.new" || ! chmod 755 "/rw_data/ioniqapp/bin/$bn.new" || ! mv -f "/rw_data/ioniqapp/bin/$bn.new" "/rw_data/ioniqapp/bin/$bn"; then
            log "ERROR: failed to install bin/$bn"
            COPY_OK=0
        fi
    done
    for f in "$usb_root/ioniqapp/ui/"*; do
        [ -f "$f" ] || continue
        bn=${f##*/}
        case "$bn" in .*) continue ;; esac
        if ! cp -f "$f" "/rw_data/ioniqapp/ui/$bn.new" || ! chmod 644 "/rw_data/ioniqapp/ui/$bn.new"; then
            rm -f "/rw_data/ioniqapp/ui/$bn.new" 2>/dev/null
            log "ERROR: failed to install ui/$bn"
            COPY_OK=0
            continue
        fi
        chsmack -a '_' "/rw_data/ioniqapp/ui/$bn.new" 2>/dev/null || true
        if ! mv -f "/rw_data/ioniqapp/ui/$bn.new" "/rw_data/ioniqapp/ui/$bn"; then
            rm -f "/rw_data/ioniqapp/ui/$bn.new" 2>/dev/null
            log "ERROR: failed to install ui/$bn"
            COPY_OK=0
        fi
    done
    # The patched Home screen: complete on the flash before it replaces the old one. A power cut must not leave
    # a half-copied QML file, which the next boot would show in place of the Home screen.
    if mkdir -p /rw_data/ioniqapp/qml.new && cp -rf "$QML_TMP/"* /rw_data/ioniqapp/qml.new/ && sync; then
        rm -rf /rw_data/ioniqapp/qml && mv /rw_data/ioniqapp/qml.new /rw_data/ioniqapp/qml || COPY_OK=0
    else
        rm -rf /rw_data/ioniqapp/qml.new 2>/dev/null
        COPY_OK=0
    fi
    # Add-ons on the stick (docs/ADDONS.md). One that is damaged or incomplete is left out; the rest still installs.
    for _a in "$usb_root/ioniqapp/addons/"*/; do
        [ -f "${_a}addon.conf" ] || continue
        _id=${_a%/}; _id=${_id##*/}; _new="/rw_data/ioniqapp/addons/.$_id.new"
        rm -rf "$_new"; mkdir -p "$_new"
        if ( cd "$_a" && $SHA256_BIN -c SHA256SUMS ) >> "$LOG" 2>&1 && cp -f "$_a"* "$_new/" && chmod 755 "$_new"/*; then
            rm -rf "/rw_data/ioniqapp/addons/$_id"
            mv "$_new" "/rw_data/ioniqapp/addons/$_id"
            log "add-on installed: $_id"
        else
            rm -rf "$_new"
            log "WARN: add-on $_id not installed (checksum or copy failed)"
        fi
    done
    rm -rf "$QML_TMP" 2>/dev/null || true
    if [ "$COPY_OK" != "1" ]; then
        log "ERROR: file copy failed - keeping marker intact"
        wait "${_notice_pid:-}" 2>/dev/null || true
        notify_popup "$(resolve_preinstall_tools_name) - Not Installed" "Copying the files failed (see IONIQAPP-INSTALL.log). Plug the USB stick in again to retry."
        [ "$WAS_INSTALLED" = "1" ] && /bin/sh /rw_data/ioniqapp/bin/ioniqapp-boot.sh start 2>/dev/null || true
        exit 1
    fi

    chmod 755 /rw_data/ioniqapp/bin/* /rw_data/ioniqapp/qml/* 2>/dev/null || true
    chmod 644 /rw_data/ioniqapp/ui/* /rw_data/ioniqapp/qml/*/* 2>/dev/null || true

    # Auto-detect Hyundai vs Kia and vehicle language ONCE on install, preserving VEHICLE=
    # and any existing manual BRAND=/LANG_MODE= overrides (writes only when changed).
    _INST_TOOLS="IONIQ Tools"
    _INST_APP="IONIQ Control"
    if [ -f /rw_data/ioniqapp/bin/ioniq-lang.sh ]; then
        SETTINGS_FILE=/rw_data/ioniqapp/settings.conf
        LANG_DIR=/rw_data/ioniqapp/bin
        . /rw_data/ioniqapp/bin/ioniq-lang.sh
        run_detect_and_sync
        _INST_TOOLS=$(brand_tools_name)
        _INST_APP=$(brand_app_name)
        log "brand detected=$(get_detected_brand) mode=$(get_brand_mode) active=$(get_brand) | lang detected=$(get_detected_lang) mode=$(get_lang_mode) active=$(get_lang)"
    fi

    printf '0\n' > /rw_data/ioniqapp/boot_attempts 2>/dev/null || true
    rm -f /rw_data/ioniqapp/boot_retries 2>/dev/null || true
    chmod 644 /rw_data/ioniqapp/boot_attempts 2>/dev/null || true
    if command -v chsmack >/dev/null 2>&1; then
        for _p in /rw_data/ioniqapp /rw_data/ioniqapp/bin /rw_data/ioniqapp/ui /rw_data/ioniqapp/qml /rw_data/ioniqapp/home /rw_data/ioniqapp/boot_attempts /rw_data/ioniqapp/brand /rw_data/ioniqapp/model /rw_data/ioniqapp/settings.conf /rw_data/ioniqapp/bin/* /rw_data/ioniqapp/ui/* /rw_data/ioniqapp/qml/* /rw_data/ioniqapp/qml/*/*; do
            [ -e "$_p" ] && chsmack -a '_' "$_p" 2>/dev/null || true
        done
    fi

    # Seed sinon-busybox (for udhcpc/wget) into /rw_data/ioniqapp/bin/busybox if present on stick
    if [ ! -x /rw_data/ioniqapp/bin/busybox ] && [ -f "$usb_root/sinon-busybox" ]; then
        cp -f "$usb_root/sinon-busybox" /rw_data/ioniqapp/bin/busybox.new 2>/dev/null && \
        chmod 755 /rw_data/ioniqapp/bin/busybox.new 2>/dev/null && \
        mv -f /rw_data/ioniqapp/bin/busybox.new /rw_data/ioniqapp/bin/busybox 2>/dev/null && \
        { command -v chsmack >/dev/null 2>&1 && chsmack -a '_' /rw_data/ioniqapp/bin/busybox 2>/dev/null || true; } && \
        log "seeded /rw_data/ioniqapp/bin/busybox from stick"
    fi

    # Seed dropbearmulti & authorized_keys into /rw_data/lan if present on stick and missing on unit
    mkdir -p /rw_data/lan 2>/dev/null || true
    if [ ! -x /rw_data/lan/dropbearmulti ] && [ -f "$usb_root/dropbearmulti" ]; then
        cp -f "$usb_root/dropbearmulti" /rw_data/lan/dropbearmulti 2>/dev/null && chmod 700 /rw_data/lan/dropbearmulti 2>/dev/null
        log "seeded /rw_data/lan/dropbearmulti from stick"
    fi
    if [ ! -s /rw_data/lan/authorized_keys ] && [ -s "$usb_root/authorized_keys" ]; then
        cp -f "$usb_root/authorized_keys" /rw_data/lan/authorized_keys 2>/dev/null && chmod 600 /rw_data/lan/authorized_keys 2>/dev/null
        log "seeded /rw_data/lan/authorized_keys from stick"
    fi

    # Install systemd boot unit only if missing or changed (remounts / back to ro right after!).
    # Retries up to 5 times in case / is transiently busy or ro during early-boot AIO USB inserts.
    install_systemd_service() {
        _svc_src=$1
        _svc_dir=${IONIQ_TEST_SVC_DIR:-/etc/systemd/system}
        _svc_dst="$_svc_dir/ioniqapp.service"
        _svc_wants="$_svc_dir/multi-user.target.wants"
        _svc_link="$_svc_wants/ioniqapp.service"
        _svc_sleep=${IONIQ_TEST_SVC_SLEEP:-1}

        if [ -f "$_svc_dst" ] && [ -L "$_svc_link" ] && cmp -s "$_svc_src" "$_svc_dst" 2>/dev/null; then
            log "ioniqapp.service already up to date"
            return 0
        fi

        _svc_ok=0
        _svc_try=0
        while [ "$_svc_try" -lt 5 ]; do
            _svc_try=$((_svc_try + 1))
            if [ -z "${IONIQ_TEST_SVC_DIR:-}" ]; then
                mount -o remount,rw / 2>/dev/null || "$BB" mount -o remount,rw / 2>/dev/null || true
            elif [ -n "${IONIQ_TEST_REMOUNT_CMD:-}" ]; then
                "$IONIQ_TEST_REMOUNT_CMD" rw "$_svc_try" || true
            fi
            _svc_tmp="$_svc_dst.new.$$"
            if mkdir -p "$_svc_wants" 2>/dev/null && \
               cp -f "$_svc_src" "$_svc_tmp" 2>/dev/null && \
               chmod 644 "$_svc_tmp" 2>/dev/null && \
               { ! command -v chsmack >/dev/null 2>&1 || chsmack -a '_' "$_svc_tmp" 2>/dev/null || true; } && \
               { usb_fsync "$_svc_tmp"; mv -f "$_svc_tmp" "$_svc_dst" 2>/dev/null; } && \
               ln -sf ../ioniqapp.service "$_svc_link" 2>/dev/null && \
               cmp -s "$_svc_src" "$_svc_dst" 2>/dev/null && \
               [ -L "$_svc_link" ]; then
                usb_fsync "$_svc_dst" "$_svc_dir" "$_svc_wants"
                _svc_ok=1
                break
            fi
            rm -f "$_svc_tmp" 2>/dev/null || true
            log "WARN: ioniqapp.service install attempt $_svc_try/5 failed - retrying"
            [ "$_svc_try" -lt 5 ] && [ "$_svc_sleep" != "0" ] && sleep "$_svc_sleep"
        done

        if [ "$_svc_ok" = "1" ]; then
            if [ -z "${IONIQ_TEST_SVC_DIR:-}" ]; then
                systemctl daemon-reload 2>/dev/null || true
            fi
            "$BB" sync 2>/dev/null || sync 2>/dev/null || true
            if [ -z "${IONIQ_TEST_SVC_DIR:-}" ]; then
                mount -o remount,ro / 2>/dev/null || "$BB" mount -o remount,ro / 2>/dev/null || true
            elif [ -n "${IONIQ_TEST_REMOUNT_CMD:-}" ]; then
                "$IONIQ_TEST_REMOUNT_CMD" ro "$_svc_try" || true
            fi
            log "installed/updated ioniqapp.service (attempt $_svc_try/5, verified)"
            return 0
        fi

        "$BB" sync 2>/dev/null || sync 2>/dev/null || true
        if [ -z "${IONIQ_TEST_SVC_DIR:-}" ]; then
            mount -o remount,ro / 2>/dev/null || "$BB" mount -o remount,ro / 2>/dev/null || true
        elif [ -n "${IONIQ_TEST_REMOUNT_CMD:-}" ]; then
            "$IONIQ_TEST_REMOUNT_CMD" ro "$_svc_try" || true
        fi
        log "ERROR: failed to persist ioniqapp.service after 5 attempts (rootfs rw remount or write failed)"
        return 1
    }
    SVC_INSTALLED=0
    if install_systemd_service "$usb_root/ioniqapp/systemd/ioniqapp.service"; then
        SVC_INSTALLED=1
    fi

    CARPLAY_DEPLOYING=0
    if { has_marker deploy || has_marker deploy-all; } && { [ "${IONIQAIO_NO_CHAIN:-0}" = "1" ] || has_carplay_payload; }; then
        CARPLAY_DEPLOYING=1
    fi

    if [ "$MARKER" != "deploy-all" ] || [ "$CARPLAY_DEPLOYING" = "0" ]; then
        consume_marker "$MARKER"
    else
        consume_marker deploy-ioniqapp
    fi

    if [ "$CARPLAY_DEPLOYING" = "1" ]; then
        # Hand over to addioCable deploy + reboot (addioCable arms unified `collect` after deploy completes).
        if [ "$SVC_INSTALLED" = "1" ]; then
            log "DONE: IONIQ Tools staged & ioniqapp.service enabled; handing over to addioCable deploy + reboot"
        else
            log "WARN: IONIQ Tools staged but ioniqapp.service persistence failed; handing over to addioCable deploy + reboot"
        fi
        "$BB" sync 2>/dev/null || sync 2>/dev/null || true
        if chain_next; then
            exit 0
        fi
        log "WARN: addioCable wireless deploy refused/failed - starting IONIQ Tools live instead"
        /bin/sh "$BASE/bin/ioniqapp-boot.sh" start >> "$LOG" 2>&1 || true
        pkill -x AppHomeScreen 2>/dev/null || true
        pkill -x Statusbar 2>/dev/null || true
        consume_marker deploy-all
        _skip_msg="IONIQ Tools installed and started live; wireless CarPlay/AA skipped because wireless preflight refused this unit (see INSTALL.log above)."
        log "$_skip_msg"
        printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo 0)" "$_skip_msg" >> "$usb_root/INSTALL.log" 2>/dev/null || true
        usb_fsync "$LOG" "$usb_root/INSTALL.log" "$usb_root/deploy-all.done" "$usb_root"
        wait "${_notice_pid:-}" 2>/dev/null || true
        notify_popup "$_INST_TOOLS - Installed" "$_INST_TOOLS started live; wireless CarPlay/AA skipped (preflight refused — see INSTALL.log)."
        exit 0
    fi

    # Auto-arm collect-ioniqapp-keep (non-empty file) so every subsequent USB insert collects diagnostic logs!
    rm -f "$usb_root/collect-ioniqapp" "$usb_root/collect-ioniqapp.txt" 2>/dev/null || true
    printf 'auto\n' > "$usb_root/collect-ioniqapp-keep" 2>/dev/null || true

    if [ "$DO_REBOOT" = "1" ] && [ "$SVC_INSTALLED" != "1" ]; then
        log "WARN: reboot skipped, IONIQ Tools would not start after it - starting it live instead"
    elif [ "$DO_REBOOT" = "1" ] && [ "${MARKER_RO:-0}" != "1" ]; then
        log "installed /rw_data/ioniqapp -> rebooting as requested (collect-ioniqapp armed for next insert)"
        reboot_hu
        exit 0
    elif [ "$DO_REBOOT" = "1" ]; then
        log "WARN: reboot skipped due to read-only USB marker - starting IONIQ Tools live instead"
    fi

    # Start daemon + bind-mount QML live and reload AppHomeScreen (~3s, zero reboot!)
    /bin/sh /rw_data/ioniqapp/bin/ioniqapp-boot.sh start
    sleep 1
    health=$("$BB" wget -qO- http://127.0.0.1:8787/health 2>/dev/null || echo "no-wget")
    log "daemon health: $health"
    pkill -x AppHomeScreen 2>/dev/null || true
    pkill -x Statusbar 2>/dev/null || true
    wait "${_notice_pid:-}" 2>/dev/null || true
    if [ "$SVC_INSTALLED" = "1" ]; then
        notify_popup "$_INST_TOOLS - Installed" "$_INST_APP & Terminal installed live! Unplug USB stick and swipe to last Home page."
        log "DONE: IONIQ Tools installed & Home Screen reloaded (no reboot needed; collect-ioniqapp armed)"
    else
        notify_popup "$_INST_TOOLS - Not Complete" "$_INST_TOOLS runs now, but will not start with the car. Please install it again."
        log "ERROR: IONIQ Tools runs now, but ioniqapp.service was not saved: it will not start with the car. Install it again."
    fi
    cat /tmp/ioniqapp-boot.log >> "$LOG" 2>/dev/null || true
    "$BB" sync 2>/dev/null || sync 2>/dev/null || true
    chain_next
    exit $?
fi

# ---- 4. Hand over to existing CarPlay / Wi-Fi payload if present -----------------------------
chain_next
exit $?
