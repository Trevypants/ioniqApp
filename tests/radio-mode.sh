#!/bin/sh
# tests/radio-mode.sh - CarPlay radio off / view / full: what is written for addioCable, and what the panel is told.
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
ctl() { IQ_ACTION=$1 IQ_EXTRA=${2:-} /bin/sh "$tmp/base/bin/ioniqapp-ctl.sh" < /dev/null 2>/dev/null; }
status() { case "$(ctl status)" in *"\"radio_mode\":\"$1\",\"radio_ready\":$2}"*) ;; *) fail "status is not $1 $2: $(ctl status | grep -o '"radio[^}]*')" ;; esac; }
printf '#!/bin/sh\necho "$1" >> "%s/calls"\n' "$tmp" > "$O/iap2_bridge.sh"; : > "$O/vs_listen"; : > "$tmp/calls"

# an addioCable without the radio: not offered, and refused
echo old > "$O/iap2vs"
status off false
case "$(ctl carplay_radio all)" in *'"ok":false'*outdated_addiocable*) ;; *) fail "old addioCable" ;; esac
[ ! -e "$O/vs_radio" ] || fail "written for an old addioCable"

rm -f "$tmp/run/cp_radio_ready.cache"
echo '/rw_data/om/iap2/vs_radio' > "$O/iap2vs"
for m in read all; do
    case "$(ctl carplay_radio $m)" in *"\"ok\":true,\"radio_mode\":\"$m\""*) ;; *) fail "$m: $(ctl carplay_radio $m)" ;; esac
    [ "$(cat "$O/vs_radio")" = $m ] || fail "file for $m"
    status $m true
done
: > "$O/vs_radio"; status all true   # the marker of the stick may be empty
case "$(ctl carplay_radio off)" in *'"radio_mode":"off"'*) ;; *) fail "off" ;; esac
[ ! -e "$O/vs_radio" ] || fail "off keeps the file"
status off true
[ "$(grep -c '^vs-start$' "$tmp/calls")" -ge 3 ] || fail "addioCable was not told"
case "$(ctl carplay_radio loud)" in *'"error":"invalid_radio"'*) ;; *) fail "invalid" ;; esac

# not saved is not ok
if [ "$(id -u)" != 0 ]; then
    chmod 555 "$O"
    case "$(ctl carplay_radio all)" in *'"ok":false'*) ;; *) fail "ok although nothing was saved" ;; esac
    case "$(ctl carplay_radio off)" in *'"ok":true,"radio_mode":"off"'*) ;; *) fail "off when it was off already" ;; esac
    chmod 755 "$O"
    # full control that cannot be switched off must not be shown as off, and nothing is restarted for it
    ctl carplay_radio all > /dev/null; : > "$tmp/calls"
    chmod 555 "$O"
    r=$(ctl carplay_radio off)
    case "$r" in *'"ok":false,"error":"save_failed","message":"N'*) ;; *) fail "off although the file is still there: $r" ;; esac
    status all true
    [ ! -s "$tmp/calls" ] || fail "restarted after a failed change"
    chmod 755 "$O"
    case "$(ctl carplay_radio off)" in *'"ok":true,"radio_mode":"off"'*) ;; *) fail "off, writable again" ;; esac
    [ ! -e "$O/vs_radio" ] || fail "off keeps the file, writable again"
    status off true
    [ "$(cat "$tmp/calls")" = vs-start ] || fail "addioCable was not told, writable again"
fi
echo "radio-mode: ok"
