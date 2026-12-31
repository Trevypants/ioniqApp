#!/bin/sh
# tests/aa-dhu.sh - official parked apps in Android Auto (addioCable #199): off by default, the files addioCable reads,
# the same setting as aa-dhu-on / aa-dhu-off on the stick, a reconnect only after a change, bad values.
# Storage that cannot be written: tests/save-errors.sh.
set -eu
cd "$(dirname "$0")/.."
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$TMP/base/bin" "$TMP/base/logs" "$TMP/run" "$TMP/iap2" "$TMP/om/iap2" "$TMP/fake"
cp backend/*.sh backend/lang_*.txt "$TMP/base/bin/"
for c in chsmack sync; do printf '#!/bin/sh\nexit 0\n' > "$TMP/fake/$c"; chmod +x "$TMP/fake/$c"; done
PATH="$TMP/fake:$PATH"; export PATH
unset IONIQAPP_MOCK
F=$TMP/om/iap2/aa_dhu; L=$TMP/iap2/aa.dhu; C=$TMP/iap2/aa.reconn
ctl() {
    IONIQAPP_BASE="$TMP/base" IONIQAPP_RUNDIR="$TMP/run" IONIQAPP_IAP2_RUN="$TMP/iap2" IONIQAPP_OM_DIR="$TMP/om" \
        IONIQAPP_OM_IAP2_DIR="$TMP/om/iap2" IQ_EXTRA="${2:-}" sh "$TMP/base/bin/ioniqapp-ctl.sh" "$1"
}
status() { case "$(ctl status)" in *"\"aa_dhu\":$1,"*) ;; *) fail "status is not $1: $2" ;; esac; }
on() { case "$(ctl aa_dhu on)" in '{"ok":true,"aa_dhu":true,"message":"'*'Android Auto'*) ;; *) fail "on" ;; esac; }
off() { case "$(ctl aa_dhu off)" in '{"ok":true,"aa_dhu":false,"message":"'*'Android Auto'*) ;; *) fail "off" ;; esac; }

status false "default"
[ ! -e "$F" ] && [ ! -e "$L" ] && [ ! -e "$C" ] || fail "asking for the status writes a file"

on
[ -f "$F" ] && [ -f "$L" ] || fail "on: a file is missing"
[ -f "$C" ] || fail "on: no reconnect"
status true "on"
rm -f "$C"; on
[ ! -e "$C" ] || fail "on again: reconnects for nothing"

for x in '' ON 1 'on;off'; do
    case "$(ctl aa_dhu "$x")" in *'"error":"invalid_mode"'*) ;; *) fail "'$x' accepted" ;; esac
done
[ ! -e "$C" ] || fail "a bad value reconnects"
status true "after bad values"

off
[ ! -e "$F" ] && [ ! -e "$L" ] || fail "off: a file is still there"
[ -f "$C" ] || fail "off: no reconnect"
status false "off"
rm -f "$C"; off
[ ! -e "$C" ] || fail "off again: reconnects for nothing"

# set with the stick (empty files), then switched off here; either file alone counts, as in addioCable
: > "$F"; : > "$L"; status true "set with the stick"; off; status false "stick setting switched off"
: > "$F"; status true "only the saved file"; off
: > "$L"; status true "only the live file"; off
[ ! -e "$F" ] && [ ! -e "$L" ] || fail "a file of the stick is still there"

# addioCable not running: saved for the next start, nothing to reconnect
rm -rf "$TMP/iap2"; on
[ -f "$F" ] && [ ! -e "$TMP/iap2" ] || fail "addioCable not running"
off; mkdir "$TMP/iap2"

grep -q '"/api/carplay/aa-dhu"' backend/ioniqappd.c && grep -q '"/api/carplay/aa-dhu"' ui/IoniqControlApp.qml || fail "page and server use another address"

IONIQAPP_MOCK=1; export IONIQAPP_MOCK
ctl aa_dhu on >/dev/null; status true "mock"
[ ! -e "$F" ] || fail "the mock writes the real file"
echo "aa-dhu: ok"
