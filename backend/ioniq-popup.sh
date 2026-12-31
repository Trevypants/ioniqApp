#!/bin/sh
# ioniq-popup.sh - Native Hyundai Gen5W system toast/pop-up via NotificationManager session D-Bus.
# Usage: ioniq-popup.sh "<title>" "<text>" [duration_ms]
# Uses NotifySystemPopupRequest (type 250) on com.lge.hkmc.avn.appfunc.NotificationManager.
set -u

PATH=/usr/sbin:/sbin:/usr/bin:/bin:$PATH
export PATH

# Source ioniq-lang.sh when installed alongside this script so the default pop-up
# title matches the active brand ("Kia Control" vs "IONIQ Control"). Standalone
# invocations (e.g. minimal uninstall sticks) fall back cleanly to "IONIQ Control".
BASE=${IONIQAPP_BASE:-/rw_data/ioniqapp}
SETTINGS_FILE="$BASE/settings.conf"
if [ -f "${0%/*}/ioniq-lang.sh" ]; then
    . "${0%/*}/ioniq-lang.sh"
fi
LOGDIR="$BASE/logs"
mkdir -p "$LOGDIR" 2>/dev/null || { LOGDIR=/tmp; }
LOG="$LOGDIR/popup.log"

DEFAULT_TITLE="IONIQ Control"
command -v brand_app_name >/dev/null 2>&1 && DEFAULT_TITLE=$(brand_app_name)
TITLE=$(printf '%s' "${1:-$DEFAULT_TITLE}" | cut -c1-100)
BODY=$(printf '%s' "${2:-}" | cut -c1-380)
MS=${3:-6000}
case "$MS" in ''|*[!0-9]*) MS=6000 ;; esac
WAIT=${IQ_POPUP_WAIT:-12}
case "$WAIT" in ''|*[!0-9]*) WAIT=12 ;; esac

log_p() {
    printf '[%s] %s\n' "$(date '+%H:%M:%S' 2>/dev/null || echo 00:00:00)" "$*" >> "$LOG" 2>/dev/null || true
    chsmack -a '_' "$LOG" 2>/dev/null || true
}

le32() {
    printf '%d,%d,%d,%d' "$(($1 & 255))" "$(($1 >> 8 & 255))" "$(($1 >> 16 & 255))" "$(($1 >> 24 & 255))"
}

str_bytes() {
    printf '%s' "$1" | od -An -v -tu1 2>/dev/null | tr -s ' \t\r\n' ',' | sed 's/^,//; s/,$//'
}

if [ -f /tmp/session_appmgr.env ]; then
    . /tmp/session_appmgr.env 2>/dev/null || true
fi
if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && [ -f /tmp/session_appmgr ]; then
    DBUS_SESSION_BUS_ADDRESS=$(cat /tmp/session_appmgr 2>/dev/null || echo "")
fi
export DBUS_SESSION_BUS_ADDRESS

tlen=$(printf '%s' "$TITLE" | wc -c | tr -d ' ')
blen=$(printf '%s' "$BODY" | wc -c | tr -d ' ')
# popupType=0 selects typeA.qml (1-button dialog); keyID=2001 supplies empty XML
# title/body overrides and keyNormalPriority=200000 (> 89999), enabling
# closePopupWhenPressOut so tapping outside also dismisses the popup.
# btnA=1 maps to STR_HOME_OK (localized "OK" in NotificationManager::getBtnString())
# and enables closePopupbyclick in typeA.qml instead of leaving the button blank.
payload="$(le32 1),$(le32 1),$(le32 0),$(le32 2001),$(le32 "$MS"),$(le32 "$tlen"),$(le32 "$blen"),$(le32 1),$(le32 0),$(le32 0)"
tb=$(str_bytes "$TITLE")
bb=$(str_bytes "$BODY")
[ -n "$tb" ] && payload="$payload,$tb"
[ -n "$bb" ] && payload="$payload,$bb"

if ! command -v dbus-send >/dev/null 2>&1 || [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
    log_p "MOCK/NO-DBUS: '$TITLE' / '$BODY' (${MS} ms)"
    exit 0
fi

i=0
last_err=""
while [ "$i" -lt "$WAIT" ]; do
    if r=$(dbus-send --session --print-reply --reply-timeout=3000 \
        --dest=com.lge.hkmc.avn.appfunc.NotificationManager \
        /com/lge/hkmc/avn/appfunc/notification \
        com.lge.hkmc.avn.appfunc.appInterface.NotifySystemPopupRequest \
        int32:250 "array:byte:$payload" 2>&1); then
        log_p "shown: '$TITLE' / '$BODY' (${MS} ms)"
        exit 0
    fi
    last_err=$(printf '%s\n' "$r" | tail -n 1)
    i=$((i + 1))
    [ "$i" -lt "$WAIT" ] && sleep 1
done

log_p "FAILED after $i tries: '$TITLE' / '$BODY': $last_err"
exit 1
