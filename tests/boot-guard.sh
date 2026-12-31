#!/bin/sh
# What a power cut or a short drive must not do: (1) boot_attempts: short drives do not switch the Home
# tiles off for good, a Home screen that really crashes still ends in the stock UI; (2) patched QML is
# replaced as a whole or not at all; (3) settings.conf survives a write that fails.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'chmod -R u+w "$tmp"; rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
grab() { awk -v n="$2" 'index($0, n "() {") == 1 { on = 1 } on { print } on && /^}/ { exit }' "$1"; }
for f in replace_dir boot_guard_allows boot_guard_set boot_guard_settle; do grab systemd/ioniqapp-boot.sh $f; done > "$tmp/boot.sh"
grab backend/ioniq-lang.sh save_setting > "$tmp/ctl.sh"
[ "$(grep -c '() {' "$tmp/boot.sh")" = 4 ] && [ -s "$tmp/ctl.sh" ] || fail "functions not found"
LOG="$tmp/log"; : > "$LOG"
log() { echo "$*" >> "$LOG"; }
sync() { :; }
. "$tmp/boot.sh"

# 00. ioniqappd dies: started again, at most 5 times in a row at that pace; after a stop nothing comes back
(
    for f in start_backend keep_running stop_keeper; do grab systemd/ioniqapp-boot.sh $f; done > "$tmp/keep.sh"
    . "$tmp/keep.sh"
    BASE=$tmp; PIDFILE=$tmp/d.pid; KEEPF=$tmp/keep.pid; KEEP_WAIT=0; KEEP_SLOW=slow; mkdir -p "$tmp/bin"
    for f in ioniq-starkey.sh ioniq-autoproj.sh; do printf '#!/bin/sh\necho "$0 $1" >> "%s/ensured"\n' "$tmp" > "$tmp/bin/$f"; chmod +x "$tmp/bin/$f"; done
    start_backend() { echo x >> "$tmp/starts"; }                      # it dies at once, every time
    sleep() { [ "$1" != slow ] || rm -f "$KEEPF"; }                   # the slow pace: the test ends here
    echo $$ > "$KEEPF"; keep_running
    [ "$(wc -l < "$tmp/starts" | tr -d ' ')" = 5 ] || fail "restarts in a row: $(wc -l < "$tmp/starts")"
    [ "$(grep -c 'ensure$' "$tmp/ensured")" = 10 ] || fail "the watchers are not looked after"
    echo $$ > "$PIDFILE"; echo $$ > "$KEEPF"; : > "$tmp/starts"; n=0
    sleep() { n=$((n + 1)); [ $n -lt 40 ] || rm -f "$KEEPF"; }
    keep_running; [ ! -s "$tmp/starts" ] || fail "restarted while it runs"
    echo $$ > "$KEEPF"; stop_keeper; [ ! -e "$KEEPF" ] || fail "the keeper goes on after a stop"
)
: > "$LOG"

# 000. The launcher waits for the start: a script whose feature is off is not run, one with settings or with something
# left of an earlier start is, in the old order
(
    for f in restart_watcher start_watchers; do grab systemd/ioniqapp-boot.sh $f; done > "$tmp/watch.sh"
    [ "$(grep -c '() {' "$tmp/watch.sh")" = 2 ] || fail "start_watchers not found"
    . "$tmp/watch.sh"
    BASE=$tmp/w; IONIQAPP_RUNDIR=$tmp/w/run; SETTINGS_FILE=$BASE/settings.conf; ran=$tmp/ran
    IONIQ_EVSTATS_TMP=$tmp/w/evstats; IONIQ_PANELBOX=$tmp/w/box
    ALL="ota starkey rclimate sli autoheat autoproj evpanel carinfo drivedata"
    fresh() {
        rm -rf "$BASE"; mkdir -p "$BASE/bin" "$IONIQAPP_RUNDIR"; ev=1
        for n in $ALL; do printf '#!/bin/sh\necho "%s $1" >> "%s"\n' "$n" "$ran" > "$BASE/bin/ioniq-$n.sh"; chmod +x "$BASE/bin/ioniq-$n.sh"; done
    }
    has_ev_features() { return $ev; }
    look() { : > "$ran"; start_watchers || fail "start_watchers failed"; tr '\n' ' ' < "$ran" | sed 's/ restart//g; s/ $//'; }
    is() { got=$(look); [ "$got" = "$1" ] || fail "started with $2: [$got], not [$1]"; }
    fresh; is "" "nothing on, no settings.conf"
    printf 'BRAND=auto\nSERVICE_KM=off\nDRIVE_LOG=off\nDRIVE_DATA=off\n' > "$SETTINGS_FILE"; is "" "everything off"
    ev=0; is evpanel "an electric car"
    while read -r w f; do
        fresh; mkdir -p "$BASE/${f%/*}" 2>/dev/null || true; rm -f "$BASE/$f"; : > "$BASE/$f"; is "$w" "$f"
    done <<'E'
ota ./ota_block
starkey ./starkey_mode
starkey ./starkey_mode.ev
starkey ./wheelkey_mode
starkey ./mapkey_mode
starkey ./navkey_mode.ev
starkey ./mediakey_mode
starkey ./modekey_mode
rclimate ./rclimate.conf
rclimate ./rclimate_log
rclimate ./rclimate_seats
rclimate ./rclimate_extend
sli ./sli_mode
sli ./faw_off
sli ./lka_mode
sli ./hud_mode
sli run/sli.topbar_live
autoheat ./autoheat.conf
autoproj ./auto_projection
evpanel evstats/pid
evpanel box/line
carinfo ./fuelpanel_slot
carinfo run/carinfo.pid
drivedata run/drivedata.pid
E
    for w in ota starkey rclimate sli autoheat autoproj evpanel; do fresh; : > "$IONIQAPP_RUNDIR/$w.pgid"; is $w "$w.pgid"; done
    for l in "carinfo SERVICE_KM=500" "carinfo DRIVE_LOG=on" "drivedata DRIVE_DATA=on"; do
        fresh; printf 'BRAND=auto\n%s' "${l#* }" > "$SETTINGS_FILE"; is "${l%% *}" "${l#* }"
    done
    fresh; ev=0; for w in $ALL; do : > "$IONIQAPP_RUNDIR/$w.pgid"; : > "$IONIQAPP_RUNDIR/$w.pid"; done
    is "$ALL" "everything"
    # every settings file the scripts know is known here too
    for f in $(sed -n 's/^[A-Z_]*FLAG="$BASE\/\([a-z_]*\)".*/\1/p' backend/ioniq-ota.sh backend/ioniq-starkey.sh backend/ioniq-rclimate.sh backend/ioniq-autoproj.sh); do
        case $f in star_toggle|swrc_swap|tunekey_mode) continue ;; esac     # how a key works, arms nothing by itself
        grep -q "BASE[\"]*/$f" "$tmp/watch.sh" || fail "start_watchers does not know $f"
    done
)

# 0. a log line has the clock and the uptime, and a step its duration
for f in uptime_s log log_took; do grab systemd/ioniqapp-boot.sh $f; done > "$tmp/log.sh"
(
    . "$tmp/log.sh"; UPTIME_FILE="$tmp/uptime"; date() { echo 00:00:04; }
    echo '4.12 6.00' > "$UPTIME_FILE"; log "started ioniqappd pid=1 mock=[]"; uptime_s; t=$_up
    echo '8.40 9.00' > "$UPTIME_FILE"; log_took "$t" "start done"; log_took "" "never"
    rm "$UPTIME_FILE"; log "no uptime"; log_took "$t" "never"
)
[ "$(cat "$LOG")" = "[00:00:04 up 4.12] started ioniqappd pid=1 mock=[]
[00:00:04 up 8.40] start done after 4.3 s
[00:00:04] no uptime" ] || fail "log lines: $(cat "$LOG")"
: > "$LOG"

# 1. boots: ok = Home stays up, bad = it crashes with the tiles, cut = ignition off before 35 s
GUARD_WAIT=0; ATTEMPTS_FILE="$tmp/boot_attempts"; RETRIES_FILE="$tmp/boot_retries"
boot() {
    if boot_guard_allows; then ui=tiles; boot_guard_set "$ATTEMPTS_FILE" $((attempts + 1)); else ui=stock; fi
    case "$1$ui" in
        cut*|badtiles) ;;
        *) pidof() { :; }; boot_guard_settle $ui ;;
    esac
    seen="$seen $ui"
}
run() { rm -f "$ATTEMPTS_FILE" "$RETRIES_FILE"; seen=""; for b in "$@"; do boot "$b"; done; echo "${seen# }"; }
[ "$(run ok ok ok)" = "tiles tiles tiles" ] || fail "normal boots"
[ "$(run cut cut ok ok ok)" = "tiles tiles stock tiles tiles" ] || fail "two short drives: $(run cut cut ok ok ok)"
[ "$(run cut cut cut cut ok ok)" = "tiles tiles stock stock stock tiles" ] || fail "more short drives"
# a patched Home that crashes: at most 3 more tries, then stock until the next install
[ "$(run bad bad bad bad bad bad bad bad bad bad bad)" = "tiles tiles stock tiles stock tiles stock tiles stock stock stock" ] ||
    fail "crashing Home: $(run bad bad bad bad bad bad bad bad bad bad bad)"
# a good boot gives all tries back
run cut cut ok ok > /dev/null; rm -f "$tmp/x"; seen=""; boot cut; [ ! -e "$RETRIES_FILE" ] || fail "tries not given back"
echo junk > "$ATTEMPTS_FILE"; boot_guard_allows || fail "unreadable counter"

# 2. the QML directory
mkdir -p "$tmp/src" "$tmp/qml/eco3.0"; echo new > "$tmp/src/a.qml"; echo old > "$tmp/qml/eco3.0/a.qml"; echo gone > "$tmp/qml/eco3.0/b.qml"
replace_dir "$tmp/src" "$tmp/qml/eco3.0" || fail "replace_dir"
[ "$(cat "$tmp/qml/eco3.0/a.qml")" = new ] && [ ! -e "$tmp/qml/eco3.0/b.qml" ] && [ ! -e "$tmp/qml/eco3.0.new" ] || fail "directory not replaced"
cp() { command cp "$@"; return 1; }   # the flash is full
echo newer > "$tmp/src/a.qml"
if replace_dir "$tmp/src" "$tmp/qml/eco3.0"; then fail "a failed copy counts as done"; fi
unset -f cp
[ "$(cat "$tmp/qml/eco3.0/a.qml")" = new ] && [ ! -e "$tmp/qml/eco3.0.new" ] || fail "a failed copy touched the old files"

# 3. settings.conf
BASE="$tmp/base"; SETTINGS_FILE="$BASE/settings.conf"
. "$tmp/ctl.sh"
for kv in "LANG pl" "VEHICLE other" "LANG de"; do save_setting ${kv% *} ${kv#* } || fail "save_setting $kv"; done
[ "$(sort "$SETTINGS_FILE" | tr '\n' ' ')" = "LANG=de VEHICLE=other " ] || fail "settings: $(cat "$SETTINGS_FILE")"
mv() { return 1; }
if save_setting LANG fr; then fail "a failed save counts as done"; fi
unset -f mv
[ "$(sort "$SETTINGS_FILE" | tr '\n' ' ')" = "LANG=de VEHICLE=other " ] || fail "a failed save damaged the settings"
[ "$(ls "$BASE")" = settings.conf ] || fail "temporary file left"
grep -q 'could not save LANG' "$LOG" || fail "a failed save is not logged"

# 4. brand and language are detected beside the bind-mounts, and are there before the add-ons and watchers start
awk '/^    _detect_bg=""/ { on = 1 } on { print } on && /^    fi$/ { exit }' systemd/ioniqapp-boot.sh > "$tmp/detect.sh"
grep '_detect_bg" \] || wait' systemd/ioniqapp-boot.sh > "$tmp/wait.sh" || fail "no wait for the detection"
awk '/_detect_bg" \] \|\| wait/ { w = NR } /^    run_addons start/ { r = NR } /^    if ! boot_guard_allows/ { g = NR } END { exit !(g && w > g && r > w) }' systemd/ioniqapp-boot.sh || fail "the wait is not between the mounts and the watchers"
mkdir -p "$BASE/bin"
cat > "$BASE/bin/ioniq-lang.sh" <<EOF
run_detect_and_sync() { i=0; while [ ! -e "$tmp/mounted" ] && [ \$i -lt 5 ]; do sleep 1; i=\$((i + 1)); done; [ ! -e "$tmp/mounted" ] || echo together >> "$tmp/order"; sleep 1; }
get_brand() { echo hyundai; }; get_detected_brand() { echo hyundai; }; get_brand_mode() { echo auto; }
get_lang() { echo pl; }; get_detected_lang() { echo pl; }; get_lang_mode() { echo auto; }
EOF
log() { echo "$*" >> "$tmp/order"; }
: > "$tmp/order"; . "$tmp/detect.sh"; echo mounts >> "$tmp/order"; : > "$tmp/mounted"; . "$tmp/wait.sh"; echo watchers >> "$tmp/order"
[ "$(tr '\n' '|' < "$tmp/order")" = "mounts|together|boot detect: brand=hyundai (det=hyundai mode=auto) lang=pl (det=pl mode=auto)|watchers|" ] || fail "order: $(cat "$tmp/order")"
rm "$BASE/bin/ioniq-lang.sh"; . "$tmp/detect.sh"; . "$tmp/wait.sh"		# without the file nothing is waited for
echo "boot-guard: ok"
