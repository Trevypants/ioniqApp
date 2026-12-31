#!/bin/sh
# A log export that is stopped or fails must not replace a good report or claim that logs are ready.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/usb" "$tmp/iq/logs" "$tmp/iq/bin" "$tmp/run" "$tmp/log" "$tmp/etc"
echo "keepalive 1 to port 5020: sent" > "$tmp/run/cpaac-ultra.log"

# dmesg is the last slow step; hold it there so the signal arrives in the middle of a collection.
cat > "$tmp/bin/dmesg" <<EOF
#!/bin/sh
if [ -f "$tmp/slow" ]; then : > "$tmp/in-dmesg"; sleep 2; fi
echo "fake dmesg"
EOF
chmod 755 "$tmp/bin/dmesg"
export COLLECT_RW_IQ="$tmp/iq" COLLECT_RUN_IQ="$tmp/iqrun" COLLECT_RW_OM="$tmp/om" COLLECT_RUN_OM="$tmp/run" \
    COLLECT_LOG_DATA="$tmp/log" COLLECT_ETC_DIR="$tmp/etc" COLLECT_APP_DIR="$tmp/app" COLLECT_TMP_DIR="$tmp" \
    COLLECT_NO_POPUP=1
# collect_logs.sh puts the system folders first in PATH, so the copy under test looks in ours before them.
sed "s#^PATH=/usr/sbin#PATH=$tmp/bin:/usr/sbin#" backend/collect_logs.sh > "$tmp/collect_logs.sh"
chmod 755 "$tmp/collect_logs.sh"
fail() { echo "FAIL: $*" >&2; exit 1; }
no_temp_files() { [ -z "$(find "$tmp/usb" -name '.ioniqApp-*')" ] || fail "temporary files left on the stick"; }

# the phone on the hotspot, and a report of addioCable from the moment of a dropout
cat > "$tmp/bin/wl" <<'EOF'
#!/bin/sh
case "$3" in
    assoclist) echo 'assoclist 02:00:00:00:00:0A' ;;
    rssi) [ "$4" = 02:00:00:00:00:0A ] && echo -61 ;;
    sta_info) printf 'STA 02:00:00:00:00:0A:\n\t aid:1\n\t idle 1 seconds\n\t tx failures: 12\n' ;;
esac
EOF
chmod 755 "$tmp/bin/wl"
mkdir -p "$tmp/om/iap2"; : > "$tmp/om/iap2/no_vht"
echo '[16:00:01 up 300] radio: phone at -72 dBm; idle 0 seconds;' > "$tmp/om/flight-recorder.log"

# 1. A normal run writes all three files.
echo v1.2.3-4-gabc1234 > "$tmp/iq/bin/version.txt"
sh "$tmp/collect_logs.sh" "$tmp/usb" > /dev/null 2>&1 || fail "normal run"
grep -q '=== IONIQ Tools (ioniqApp) Diagnostic Summary ===' "$tmp/usb/ioniqApp-bugreport.txt" || fail "no summary"
grep -qx 'Version: v1.2.3-4-gabc1234' "$tmp/usb/ioniqApp-bugreport.txt" || fail "no version in the report"
grep -qx 'Version:   v1.2.3-4-gabc1234' "$tmp/usb/IONIQAPP-LOGS-READY.txt" || fail "no version in the READY file"
grep -q 'keepalive 1 to port 5020' "$tmp/usb/ioniqApp-bugreport.txt" || fail "no cpaac-ultra.log"
for l in 'phone: -61 dBm' 'tx failures: 12' 'no_vht is set' 'radio: phone at -72 dBm'; do
    grep -q -- "$l" "$tmp/usb/ioniqApp-bugreport.txt" || fail "no '$l' in the report"
done
if grep -q '02:00:00:00:00:0A' "$tmp/usb/ioniqApp-bugreport.txt"; then fail "address of the phone in the report"; fi
tar -tzf "$tmp/usb/ioniqApp-logs.tar.gz" | grep -q '01-summary.txt' || fail "archive has no summary"
[ -s "$tmp/usb/IONIQAPP-LOGS-READY.txt" ] || fail "no READY file"
no_temp_files
# With addioCable's report still to come, the READY file must not say that the stick can go.
grep -q '^You can safely unplug' "$tmp/usb/IONIQAPP-LOGS-READY.txt" || fail "READY file without the last line"
COLLECT_MORE_FOLLOWS=1 sh "$tmp/collect_logs.sh" "$tmp/usb" > /dev/null 2>&1 || fail "first of two reports"
grep -q '^Do NOT unplug' "$tmp/usb/IONIQAPP-LOGS-READY.txt" || fail "READY file of the first of two reports"
if grep -q 'safely unplug' "$tmp/usb/IONIQAPP-LOGS-READY.txt"; then fail "unplug too early"; fi

# 1b. Problems found, above the summary: nothing on a good car, and fixed texts for what went wrong.
cat > "$tmp/bin/pidof" <<EOF
#!/bin/sh
[ ! -e "$tmp/dead-\$1" ]
EOF
cat > "$tmp/bin/df" <<EOF
#!/bin/sh
printf 'Filesystem 1024-blocks Used Available Capacity Mounted\n/dev/x 100 50 50 %s /rw_data\n' "\$(cat "$tmp/full")"
EOF
chmod 755 "$tmp/bin/pidof" "$tmp/bin/df"; echo '50%' > "$tmp/full"; export COLLECT_MOUNTS="$tmp/mounts"
found() {	# the lines of the section
    sh "$tmp/collect_logs.sh" "$tmp/usb" > /dev/null 2>&1 || fail "run for the problems"
    sed -n '/^== Problems found ==$/,/^Only known/p' "$tmp/usb/ioniqApp-bugreport.txt" | sed '1d;$d'
}
[ "$(found)" = "- IONIQ Tools is not installed
- addioCable is not installed: without it there is no wireless CarPlay or Android Auto" ] || fail "nothing installed: $(found)"
mkdir -p "$tmp/iq/ui" "$tmp/om/iap2"; : > "$tmp/om/iap2/iap2bt"; : > "$tmp/iq/bin/ioniqappd"; : > "$tmp/iq/bin/ioniqtermd"
for f in IoniqControlApp.qml icon_ioniq_control.png icon_ioniq_terminal.png; do echo x > "$tmp/iq/ui/$f"; done
echo 'tmpfs /app/share/AppHomeScreen/qml_new2.0/HomeScreen/QHMI_HomeScreenMain_Advanced.qml tmpfs ro 0 0' > "$tmp/mounts"
echo '[00:00:06] bound [new2.0] QMenuPageNoDrag.qml (via /run tmpfs, ro)' > "$tmp/ioniqapp-boot.log"
[ "$(found)" = none ] || fail "a good car: $(found)"
[ "$(grep -n '^== Problems found' "$tmp/usb/ioniqApp-bugreport.txt" | cut -d: -f1)" -lt "$(grep -n 'Diagnostic Summary ===' "$tmp/usb/ioniqApp-bugreport.txt" | cut -d: -f1)" ] || fail "problems are not at the top"
: > "$tmp/mounts"; : > "$tmp/dead-ioniqappd"; rm "$tmp/iq/ui/icon_ioniq_control.png"; echo '99%' > "$tmp/full"
cat > "$tmp/ioniqapp-boot.log" <<'EOF'
[00:00:06 up 6.10] REFUSED [new2.0] Statusbar_main.qml: stock sha 0123 != expected 4567
[00:00:06 up 6.10] REFUSED [new2.0] Statusbar_main.qml: stock sha 0123 != expected 4567
[00:00:06] WARN [genesis]: on-car QML patch failed (incompatible firmware anchors) - keeping stock UI for genesis
[00:00:06] ERROR [eco3.0] $(x)Q.qml: mount --bind from /run/ioniqapp/qml/eco3.0 failed
[00:00:06] SELF-HEAL: boot_attempts=2 (>= 2) - skipping QML bind-mounts (stock UI preserved)
EOF
printf '[1970-01-01 00:00:09] DONE: x\n[1970-01-01 00:00:09] ERROR: ioniqapp/SHA256SUMS check FAILED (x) - unit untouched\n' > "$tmp/usb/IONIQAPP-INSTALL.log"
[ "$(found)" = "- the tiles are not on the Home screen: no patched Home file is in place
- ioniqappd is not running
- a file is missing: ui/icon_ioniq_control.png (install again)
- Statusbar_main.qml (theme new2.0) stayed stock: the file of the car is not the one that was patched
- theme genesis stayed stock: its files do not match any that the patch knows
- xQ.qml (theme eco3.0) stayed stock: it could not be put in place
- the Home screen did not stay up in the last boots, or they were very short: this boot has the stock Home screen
- the last install from this stick was refused, see IONIQAPP-INSTALL.log
- the storage of the app is 99% full" ] || fail "problems: $(found)"
echo '[1970-01-01 00:00:09] DONE: x' >> "$tmp/usb/IONIQAPP-INSTALL.log"; if found | grep -q refused; then fail "an old refused install"; fi
rm -f "$tmp/usb/IONIQAPP-INSTALL.log" "$tmp/ioniqapp-boot.log" "$tmp/bin/pidof" "$tmp/bin/df"; rm -rf "$tmp/om" "$tmp/iq/ui"

# 2. SIGTERM (ioniqappd's timeout) ends the run and leaves the earlier report alone.
rm -f "$tmp/usb/IONIQAPP-LOGS-READY.txt"
cp "$tmp/usb/ioniqApp-bugreport.txt" "$tmp/good.txt"
cp "$tmp/usb/ioniqApp-logs.tar.gz" "$tmp/good.tar.gz"
: > "$tmp/slow"
sh "$tmp/collect_logs.sh" "$tmp/usb" > /dev/null 2>&1 &
pid=$!
i=0
while [ ! -f "$tmp/in-dmesg" ]; do
    i=$((i + 1)); [ "$i" -le 60 ] || fail "collector never reached dmesg"
    sleep 1
done
kill -TERM "$pid"
rc=0; wait "$pid" || rc=$?
rm -f "$tmp/slow"
[ "$rc" -eq 143 ] || fail "stopped run returned $rc, not 143"
cmp -s "$tmp/good.txt" "$tmp/usb/ioniqApp-bugreport.txt" || fail "stopped run replaced the good report"
cmp -s "$tmp/good.tar.gz" "$tmp/usb/ioniqApp-logs.tar.gz" || fail "stopped run replaced the good archive"
[ ! -e "$tmp/usb/IONIQAPP-LOGS-READY.txt" ] || fail "stopped run said the logs are ready"
no_temp_files

# 3. Files are filtered in the background: the report must hold the same as one after another, and of
#    two sources with one name (/tmp and the logs folder) the later one wins even when it is done first.
i=0
while [ "$i" -lt 3000 ]; do i=$((i + 1)); echo "[ $i.000] iAP2 <- 0x5200 (24 bytes)"; done > "$tmp/ioniqapp.log"
echo "later copy, mac=280feb123456" > "$tmp/iq/logs/ioniqapp.log"
mkdir -p "$tmp/om"
{ cat "$tmp/ioniqapp.log"; echo "[ 1.000] tunnel iAP2 <- 0x5201 (7 bytes)"; echo "[ 1.000] iAP2 <- 0x5200 (24 bytes) psk=MadeUp-Pass42"; } > "$tmp/om/iap2bt.log"
for jobs in 1 3; do
    COLLECT_JOBS=$jobs sh "$tmp/collect_logs.sh" "$tmp/usb" > /dev/null 2>&1 || fail "run with $jobs jobs"
    mkdir -p "$tmp/out$jobs"
    tar -xzf "$tmp/usb/ioniqApp-logs.tar.gz" -C "$tmp/out$jobs"
done
diff -r "$tmp/out1/logs" "$tmp/out3/logs" > /dev/null || fail "background filtering changed the logs"
[ "$(cat "$tmp/out3/logs/ioniqapp.log")" = "later copy, mac=280febxxxx56" ] || fail "wrong ioniqapp.log kept"
[ "$(sed '$d' "$tmp/om/iap2bt.log")" = "$(sed '$d' "$tmp/out3/logs/iap2bt.log" | tail -n 3001)" ] || fail "plain iAP2 lines changed"
grep -q 'psk=<PSK-REDACTED>' "$tmp/out3/logs/iap2bt.log" || fail "no redacted line"
if grep -rq 'MadeUp-Pass42' "$tmp/out1" "$tmp/out3"; then fail "password in the logs"; fi

# 4. The app's export passes a collector failure on instead of reporting success, fsyncs CAN
#    exports, serializes via IONIQ_USB_EXPORT_LOCK, and recovers from stale lock PIDs.
mkdir -p "$tmp/ctl"
cp backend/*.sh backend/lang_*.txt "$tmp/ctl/"
# Only the export function is under test: give it a stick, no CAN helper, and a collector that fails.
sed -n '/^cmd_logs_export() {/,/^}/p' backend/ioniqapp-ctl.sh > "$tmp/export.sh"
export IONIQ_USB_EXPORT_LOCK="$tmp/usb-export.lock"
export IONIQ_USB_EXPORT_LOCK_WAIT=10
for want in 1 0; do
    printf '#!/bin/sh\n[ %s = 0 ] && echo report > "$1/ioniqApp-bugreport.txt"\nexit %s\n' "$want" "$want" > "$tmp/ctl/collect_logs.sh"
    out=$(
        LOG_DIR="$tmp/iq/logs"; IQ_EXTRA=""
        find_writable_usb() { echo "$tmp/usb"; }
        helper_path() { case "$1" in (collect_logs.sh) echo "$tmp/ctl/$1" ;; (*) echo /nonexistent ;; esac; }
        msg() { echo "$1"; }
        log() { :; }
        . "$tmp/export.sh"
        cmd_logs_export
    )
    case "$want:$out" in
        1:*'"ok":false'*'"error":"export_failed"'*) ;;
        0:*'"ok":true'*) ;;
        *) fail "collector exit $want gave: $out" ;;
    esac
    [ ! -d "$IONIQ_USB_EXPORT_LOCK" ] || fail "export lock leaked after collector exit $want"
done

# 5. Stale lock recovery (dead PID) + live lock serialization + CAN capture --fsync verification.
mkdir -p "$IONIQ_USB_EXPORT_LOCK"
echo 999999 > "$IONIQ_USB_EXPORT_LOCK/pid"
mkdir -p "$tmp/iq/logs/can"
echo "can0 2FC [8] 00 00 18 00 00 00 00 A0" > "$tmp/iq/logs/can/sample.txt"
cat > "$tmp/ctl/ioniq-qmlpatch" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$tmp/fsync.calls"
EOF
chmod 755 "$tmp/ctl/ioniq-qmlpatch"
cat > "$tmp/ctl/collect_logs.sh" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "--redact-stdin" ]; then cat; exit 0; fi
echo report > "$1/ioniqApp-bugreport.txt"
exit 0
EOF
chmod 755 "$tmp/ctl/collect_logs.sh"
out=$(
    BIN_DIR="$tmp/ctl"; LOG_DIR="$tmp/iq/logs"; IQ_EXTRA=""
    find_writable_usb() { echo "$tmp/usb"; }
    helper_path() { case "$1" in (collect_logs.sh|ioniq-qmlpatch) echo "$tmp/ctl/$1" ;; (*) echo /nonexistent ;; esac; }
    msg() { echo "$1"; }
    log() { :; }
    . "$tmp/export.sh"
    cmd_logs_export
)
case "$out" in
    *'"ok":true'*) ;;
    *) fail "stale lock recovery failed: $out" ;;
esac
[ ! -d "$IONIQ_USB_EXPORT_LOCK" ] || fail "lock left behind after stale recovery"
grep -q -- '--fsync .*ioniq-can/sample.txt' "$tmp/fsync.calls" || fail "CAN capture export was not fsynced via ioniq-qmlpatch --fsync"

# A capture that is on the stick already is not written again, one that has grown or is missing there is
export_again() (
    BIN_DIR="$tmp/ctl"; LOG_DIR="$tmp/iq/logs"; IQ_EXTRA=""; BASE="$tmp/iq"
    find_writable_usb() { echo "$tmp/usb"; }
    helper_path() { case "$1" in (collect_logs.sh|ioniq-qmlpatch) echo "$tmp/ctl/$1" ;; (*) echo /nonexistent ;; esac; }
    msg() { echo "$1"; }
    log() { :; }
    . "$tmp/export.sh"
    cmd_logs_export > /dev/null
)
can="$tmp/usb/ioniq-can/sample.txt"
export_again; echo mark > "$can"; export_again
[ "$(cat "$can")" = mark ] || fail "a capture that is on the stick was written again"
echo '12:00:09  RX   0x2FC  01' >> "$tmp/iq/logs/can/sample.txt"; export_again
grep -q '^12:00:09' "$can" || fail "a capture that has grown was not written again"
rm -f "$can"; export_again; [ -s "$can" ] || fail "a missing capture was not written again"
echo v9.9.9 > "$tmp/iq/bin/version.txt"; echo mark > "$can"; export_again
[ "$(cat "$can")" != mark ] || fail "a capture filtered by another version was kept"

# Live holder blocks concurrent cmd_logs_export until released
mkdir -p "$IONIQ_USB_EXPORT_LOCK"
(
    sleep 2
    rm -rf "$IONIQ_USB_EXPORT_LOCK"
) &
holder=$!
printf '%s\n' "$holder" > "$IONIQ_USB_EXPORT_LOCK/pid"
t0=$(date +%s)
out=$(
    BIN_DIR="$tmp/ctl"; LOG_DIR="$tmp/iq/logs"; IQ_EXTRA=""
    find_writable_usb() { echo "$tmp/usb"; }
    helper_path() { case "$1" in (collect_logs.sh|ioniq-qmlpatch) echo "$tmp/ctl/$1" ;; (*) echo /nonexistent ;; esac; }
    msg() { echo "$1"; }
    log() { :; }
    . "$tmp/export.sh"
    cmd_logs_export
)
t1=$(date +%s)
wait "$holder" 2>/dev/null || true
case "$out" in
    *'"ok":true'*) ;;
    *) fail "serialized export failed: $out" ;;
esac
[ $((t1 - t0)) -ge 1 ] || fail "export did not wait for active lock holder (elapsed=$((t1 - t0))s)"
[ ! -d "$IONIQ_USB_EXPORT_LOCK" ] || fail "lock left behind after serialized export"

echo "logs-export: ok"
