#!/bin/sh
# tests/save-errors.sh - a setting that could not be saved is not "ok", and a helper that says why it failed is heard.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'chmod 755 "$tmp/base" "$tmp/om/iap2" 2>/dev/null; rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*"; exit 1; }
CTL=${1:-backend/ioniqapp-ctl.sh}
mkdir -p "$tmp/base/bin" "$tmp/base/logs" "$tmp/run" "$tmp/om/iap2" "$tmp/bin"
cp backend/*.sh backend/lang_*.txt "$tmp/base/bin/"; sed "s|/rw_data/om|$tmp/om|g" "$CTL" > "$tmp/base/bin/ioniqapp-ctl.sh"
for c in systemctl mount umount setsid nohup chsmack; do printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/$c"; chmod +x "$tmp/bin/$c"; done
PATH=$tmp/bin:$PATH; export PATH
unset IONIQAPP_MOCK
export IONIQAPP_BASE="$tmp/base" IONIQAPP_RUNDIR="$tmp/run" IONIQAPP_IAP2_RUN="$tmp/run" IONIQAPP_OM_DIR="$tmp/om" IONIQAPP_OM_IAP2_DIR="$tmp/om/iap2"
printf 'VEHICLE=ev\nLANG_MODE=pl\nLANG=pl\n' > "$tmp/base/settings.conf"
ctl() { IQ_ACTION=$1 IQ_EXTRA=${2:-} /bin/sh "$tmp/base/bin/ioniqapp-ctl.sh" < /dev/null 2>/dev/null; }

# the reason of the helper reaches the driver
for c in 'bootlogo_set err:no_usb_mp4 no_usb_mp4' 'bootlogo_set err:missing_preset missing_preset' 'bootlogo_set err:mount_failed apply_failed' \
	'canlog_start err:no_dlt_convert no_dlt' 'canlog_start err:no_dlt_files no_dlt'; do
    set -- $c
    for h in bootlogo canlog; do printf '#!/bin/sh\necho %s\nexit 1\n' "$2" > "$tmp/base/bin/ioniq-$h.sh"; done
    r=$(ctl "$1" kia1)
    case "$r" in *"\"error\":\"$3\""*) ;; *) fail "$1, $2: $r" ;; esac
done
for h in bootlogo canlog; do printf '#!/bin/sh\nexit 1\n' > "$tmp/base/bin/ioniq-$h.sh"; done
case "$(ctl bootlogo_set kia1)" in *'"error":"apply_failed"'*) ;; *) fail "a helper that says nothing" ;; esac
cp backend/ioniq-bootlogo.sh backend/ioniq-canlog.sh "$tmp/base/bin/"

# "sent" and "blocked" only when it was
for c in 'sli_trigger ok:oem true sli_sent' 'sli_trigger off false sli_trigger_off' 'sli_trigger err:not_sent false trigger_not_sent' \
	'sli_trigger - false trigger_not_sent' 'faw_trigger ok:can_00db true faw_sent' 'faw_trigger ok:needs_reboot true trigger_needs_reboot' \
	'faw_trigger err:not_sent false trigger_not_sent' 'ota_enable blocked true ota_blocked' 'ota_enable armed true ota_armed'; do
    set -- $c
    for h in sli ota; do printf '#!/bin/sh\n[ %s = - ] && exit 1\necho %s\n' "$2" "$2" > "$tmp/base/bin/ioniq-$h.sh"; done
    r=$(ctl "$1"); t=$(sed -n "s/^$4=//p" backend/lang_pl.txt | sed 's/@CONNECT@.*//')
    case "$r" in "{\"ok\":$3,"*"\"message\":\"$t"*) ;; *) fail "$1, $2: $r" ;; esac
done
cp backend/ioniq-sli.sh backend/ioniq-ota.sh "$tmp/base/bin/"

# storage: normal, then not writable, then normal again

set_all='starkey_mode=control swrc_swap=on tunekey_mode=up_next dual_nav=on tbt_source=onboard aa_dpi=200 autoproj_enable= confirm_enable= precond_auto=on ota_enable= lka_set=warn'
for a in $set_all; do
    case "$(ctl "${a%%=*}" "${a#*=}")" in *'"ok":true'*) ;; *) fail "$a on a normal storage" ;; esac
done
if [ "$(id -u)" != 0 ]; then      # root writes everywhere
    chmod 555 "$tmp/base"
    for a in $set_all; do
        r=$(ctl "${a%%=*}" "${a#*=}")
        case "$r" in *'"error":"save_failed","message":"N'*) ;; *) fail "$a, not writable: $r" ;; esac
    done
    chmod 755 "$tmp/base"
fi
# Off, and the other choices that remove or replace a file. Each line: the file, what makes it, the action, the reply when it worked.
B=$tmp/base; O=$tmp/om/iap2; echo x > "$O/vspi.bplist"; echo cpaac.scale > "$O/iap2_bridge.sh"; chmod +x "$O/iap2_bridge.sh"
sw() { grep -v '^#' <<'EOF'
fast_boot fastboot_disable
skip_confirm confirm_disable
auto_projection autoproj_disable
ota_block ota_disable
starkey_mode starkey_mode off
wheelkey_mode wheelkey_mode off
mapkey_mode mapkey_mode off
navkey_mode navkey_mode off
mediakey_mode mediakey_mode off
modekey_mode modekey_mode off
star_toggle starkey_toggle off
swrc_swap swrc_swap off
tunekey_mode tunekey_mode off
dual_nav dual_nav off
tbt_onboard tbt_source phone
aa_dpi aa_dpi 0
auto_precond precond_auto off
sli_mode sli_mode off
faw_off faw_set off
lka_mode lka_set off
no_statusbar statusbar_enable
no_evpanel evpanel_enable
ssh_enabled ssh_disable
fuelpanel_slot fuelpanel_slot off
drives.csv drives_clear
iap2/vs_listen carplay_ultra off
iap2/vs_cmd carplay_ultra read
iap2/vs_classic carplay_ultra_style apps
iap2/vs_apps carplay_ultra_style classic
iap2/dock.conf carplay_dock auto
iap2/corners.conf carplay_corners rounded
iap2/autostart carplay_autostart_off
iap2/nohudshim carplay_hudshim_on
iap2/no_aa_ev carplay_ev pack=auto
iap2/no_vht carplay_hotspot auto
iap2/band_24 carplay_hotspot 20
iap2/vht80 carplay_hotspot 20
iap2/no_vht carplay_hotspot 40
iap2/boot-ap.conf carplay_hotspot 24
iap2/mute_pause mute_pause off
iap2/multitouch multitouch off
iap2/aa_dhu aa_dhu off
iap2/scale.conf carplay_scale classic=default
EOF
}
sw > "$tmp/sw"
while read -r f a x; do
    case "$f" in iap2/*) f=$O/${f#iap2/} ;; *) f=$B/$f ;; esac
    # something that rm -f cannot remove; the folder itself can be written, so only the handler can notice
    rm -f "$f"; mkdir "$f"; : > "$f/x"; echo all > "$tmp/run/vs-cmd"
    r=$(ctl "$a" "$x")
    case "$r" in *'"ok":true'*) fail "$a $x: ok, but $f is still there" ;; *'"error":"save_failed","message":"N'*) ;; *) fail "$a $x, not removed: $r" ;; esac
    case "$a $x" in 'carplay_ultra off'|'carplay_ultra read') [ ! -e "$tmp/run/vs-cmd" ] || fail "$a $x: commands still go to the car" ;; esac
    rm -r "$f"
    echo 1 > "$f"
    for n in 'there' 'not there'; do
        r=$(ctl "$a" "$x")
        case "$r" in *'"ok":true'*) ;; *) fail "$a $x, file $n: $r" ;; esac
        [ ! -e "$f" ] || fail "$a $x keeps $f"
    done
done < "$tmp/sw"
# these write a file next to the ones of the base folder
printf '# mine\nfoo=1\n' > "$O/extra.conf"
if [ "$(id -u)" != 0 ]; then
    : > "$O/vs_classic"; rm -f "$O/vs_apps" "$tmp/run/hudshim.off"
    chmod 555 "$O"
    for a in carplay_mode=aa carplay_ultra=all carplay_ultra_style=apps carplay_dock=side carplay_dock=bottom carplay_corners=square mute_pause=on aa_dhu=on \
        carplay_autostart_on= carplay_hudshim_off= carplay_ev=plug=ccs1 carplay_ev=pack=off carplay_scale=ultra=large; do
        r=$(ctl "${a%%=*}" "${a#*=}")
        case "$r" in *'"error":"save_failed","message":"N'*) ;; *) fail "$a, not writable: $r" ;; esac
    done
    chmod 755 "$O"
    [ -e "$O/vs_classic" ] && [ ! -e "$O/vs_apps" ] || fail "the style of before is lost"
    [ -e "$tmp/run/hudshim.off" ] || fail "the key filter does not stop at once"
fi
grep -q '^foo=1$' "$O/extra.conf" || fail "the driver's extra.conf is damaged"
for a in carplay_mode=aa carplay_ultra=all carplay_ultra_style=apps carplay_dock=side carplay_corners=square carplay_autostart_on= carplay_hudshim_off= carplay_ev=pack=off; do
    r=$(ctl "${a%%=*}" "${a#*=}")
    case "$r" in *'"ok":true'*) ;; *) fail "$a, writable again: $r" ;; esac
done
[ "$(cat "$O/vs_cmd" "$O/dock.conf" "$O/corners.conf" "$O/autostart" "$O/nohudshim" | tr '\n' ' ')" = 'all stock masks=1 viewarea=1 1 1 ' ] || fail "what was saved"
[ -f "$O/vs_apps" ] && [ ! -e "$O/vs_classic" ] && [ -f "$O/vs_listen" ] && [ -f "$O/no_aa_ev" ] && grep -q '^foo=1$' "$O/extra.conf" && grep -q '^ev=0$' "$O/extra.conf" || fail "what was saved, 2"
[ -z "$(find "$O" "$B" -name '*.tmp.*')" ] || fail "temporary files left behind"

# a network that could not be removed is still there after the next start
wifi() { IQ_ACTION=wifi_forget IQ_SSID=home /bin/sh "$tmp/base/bin/ioniqapp-ctl.sh" < /dev/null 2>/dev/null; }
printf 'home\tsecret\tWPA2\nwork\tx\tWPA2\n' > "$B/saved.keep"; S=$(sed -n 's/^SAVED_FILE="\$BASE\/\([^"]*\)".*/\1/p' "$CTL"); [ -n "$S" ] || fail "SAVED_FILE"
mv "$B/saved.keep" "$B/$S"
if [ "$(id -u)" != 0 ]; then
    chmod 555 "$B"
    case "$(wifi)" in *'"error":"save_failed"'*) ;; *) fail "forget, not writable: $(wifi)" ;; esac
    # the page keeps the language, car and brand of the next start
    for a in set_lang= set_brand=kia set_vehicle=other; do
        r=$(IQ_LANG=en ctl "${a%%=*}" "${a#*=}")
        case "$r" in *'"error":"save_failed"'*) ;; *) fail "$a, not writable: $r" ;; esac
    done
    chmod 755 "$B"; grep -q '^home' "$B/$S" || fail "the network is gone after all"
fi
case "$(wifi)" in *'"ok":true'*) ;; *) fail "forget: $(wifi)" ;; esac
[ "$(cut -f 1 "$B/$S")" = work ] || fail "forget: $(cat "$B/$S")"

# a start that was stopped after failed ones: a restart of the screen does not help, so the page must not ask for it
: > "$O/iap2bt"; mkdir -p "$O/usb-wifi"; echo 1 > "$O/autostart"
echo 4 > "$O/boot.trial"; rm -f "$tmp/run/"*.boot
case "$(ctl status)" in *'"start_stopped":true'*'"reboot_pending":false'*) ;; *) fail "stopped start: $(ctl status | grep -o '"start_stopped":[a-z]*\|"reboot_pending":[a-z]*' | tr '\n' ' ')" ;; esac
rm -f "$O/boot.trial"

# a full disk: the file can be made, but not written
awk '/^can_save\(\) \{/ {f=1} f {print} f && /^\}/ {exit}' "$CTL" > "$tmp/fn.sh"
(. "$tmp/fn.sh"; BASE=$tmp/base; can_save) || fail "can_save on a normal storage"
if [ -c /dev/full ]; then
    ln -s /dev/full "$tmp/base/.can_save.$$"
    if (. "$tmp/fn.sh"; BASE=$tmp/base; can_save); then fail "a full disk counts as saved"; fi
fi
case "$(ctl starkey_mode off)" in *'"ok":true'*) ;; *) fail "writable again" ;; esac
[ -z "$(find "$tmp/base" -name '.can_save*')" ] || fail "test files left behind"
echo "save errors: ok"
