#!/bin/sh
# tests/hotspot.sh - the car's hotspot (addioCable#34): automatic, 5 GHz with 20 or 40 MHz, or 2.4 GHz. The files are those of
# the USB markers of addioCable, so what a marker has set is shown too.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'chmod 755 "$tmp/om/iap2" 2>/dev/null; rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*"; exit 1; }
O=$tmp/om/iap2
mkdir -p "$tmp/base/bin" "$tmp/base/logs" "$tmp/run" "$O" "$tmp/bin"
cp backend/*.sh backend/lang_*.txt "$tmp/base/bin/"
for c in systemctl mount umount setsid nohup chsmack; do printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/$c"; chmod +x "$tmp/bin/$c"; done
PATH=$tmp/bin:$PATH; export PATH
unset IONIQAPP_MOCK
export IONIQAPP_BASE="$tmp/base" IONIQAPP_RUNDIR="$tmp/run" IONIQAPP_IAP2_RUN="$tmp/run" IONIQAPP_OM_DIR="$tmp/om" IONIQAPP_OM_IAP2_DIR="$O"
printf 'LANG_MODE=en\nLANG=en\n' > "$tmp/base/settings.conf"
ctl() { IQ_ACTION=$1 IQ_EXTRA=${2:-} /bin/sh "$tmp/base/bin/ioniqapp-ctl.sh" < /dev/null; }
status() {
    r=$(ctl status)
    case "$r" in *"\"hotspot_mode\":\"$1\""*) ;; *) fail "status is not $1: $(echo "$r" | grep -o '"hotspot[^,]*')" ;; esac
    case "$r" in *"\"reboot_pending\":$2"*) ;; *) fail "$1: restart hint is not $2" ;; esac
}
set_to() { case "$(ctl carplay_hotspot "$1")" in *"\"ok\":true,\"hotspot_mode\":\"$1\""*) ;; *) fail "$1: $(ctl carplay_hotspot "$1")" ;; esac; }
files() { (cd "$O"; for f in band_24 no_vht ht40 vht80 boot-ap.conf boot-ap.conf.fell24; do [ ! -e $f ] || printf '%s ' $f; done); }
saved() { printf 'network={\n    frequency=%s\n}\n' "$1" > "$O/boot-ap.conf"; }

case "$(ctl carplay_hotspot 20)" in *'"error":"not_installed"'*) ;; *) fail "without addioCable" ;; esac
[ -z "$(files)" ] || fail "written without addioCable"
: > "$O/iap2_bridge.sh"
status auto false
case "$(ctl carplay_hotspot 60)" in *'"error":"invalid_hotspot"'*) ;; *) fail "invalid" ;; esac

# set with a marker
for m in ht40:40 vht80:80 no_vht:20 band_24:24; do : > "$O/${m%:*}"; status "${m#*:}" false; rm "$O/${m%:*}"; done

saved 5745; set_to 20; [ "$(files)" = 'no_vht boot-ap.conf ' ] || fail "20: $(files)"; status 20 true
set_to 24; [ "$(files)" = 'band_24 no_vht ' ] || fail "24: $(files)"; status 24 true
# the 2.4 GHz hotspot saved in the meantime must not come back
saved 2437; : > "$O/boot-ap.conf.fell24"; set_to 20; [ "$(files)" = 'no_vht ' ] || fail "24 to 20: $(files)"
saved 2437; set_to auto; [ -z "$(files)" ] || fail "auto: $(files)"
status auto false   # as it was when the hotspot started
: > "$O/vht80"; set_to 20; [ "$(files)" = 'no_vht ' ] || fail "80 to 20: $(files)"
: > "$O/ht40"; set_to auto; [ -z "$(files)" ] || fail "40 to auto: $(files)"

# 40 MHz: the files that win over ht40 must go, and it must go for the others
saved 5745; set_to 20; set_to 40; [ "$(files)" = 'ht40 boot-ap.conf ' ] || fail "20 to 40: $(files)"; status 40 true
: > "$O/vht80"; set_to 40; [ "$(files)" = 'ht40 boot-ap.conf ' ] || fail "80 to 40: $(files)"
set_to 24; status 24 true; saved 2437; set_to 40; [ "$(files)" = 'ht40 ' ] || fail "24 to 40: $(files)"
set_to 20; [ "$(files)" = 'no_vht ' ] || fail "40 to 20: $(files)"
set_to 40; set_to auto; [ -z "$(files)" ] || fail "40 to auto, set here: $(files)"

# the answer says when a restart is needed, and that the way back needs none
rm -f "$tmp/run/hotspot.boot"
case "$(ctl carplay_hotspot 24)" in *'"reboot":true'*) ;; *) fail "24: no word about the restart" ;; esac
case "$(ctl carplay_hotspot auto)" in *'"reboot":true'*) fail "back to auto: asks for a restart" ;; esac

# after a start: what is set now is what runs
set_to 24; rm "$tmp/run/hotspot.boot"; status 24 false; set_to 24; status 24 false; set_to auto; status auto true

if [ "$(id -u)" != 0 ]; then
    for m in auto:20 20:auto 20:24 24:auto auto:40 20:40 24:40 40:20 40:auto; do
        set_to "${m%:*}"; b=$(files); chmod 555 "$O"
        case "$(ctl carplay_hotspot "${m#*:}")" in *'"error":"save_failed","message":"N'*) ;; *) fail "$m, not saved, but ok" ;; esac
        [ "$(files)" = "$b" ] || fail "$m: changed"
        case "$(ctl status)" in *"\"hotspot_mode\":\"${m%:*}\""*) ;; *) fail "$m, not saved: the status changed" ;; esac
        chmod 755 "$O"
    done
fi
[ -z "$(find "$O" -name '*.tmp.*')" ] || fail "temporary files left behind"
echo "hotspot: ok"
