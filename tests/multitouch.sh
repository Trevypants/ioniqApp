#!/bin/sh
# tests/multitouch.sh - two-finger gestures in CarPlay (#131): off by default, the file addioCable reads, status, bad values.
# Storage that cannot be written: tests/save-errors.sh.
set -eu
cd "$(dirname "$0")/.."
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$TMP/base/bin" "$TMP/base/logs" "$TMP/run" "$TMP/om/iap2" "$TMP/fake"
cp backend/*.sh backend/lang_*.txt "$TMP/base/bin/"
sed "s|/rw_data/om|$TMP/om|g" backend/ioniqapp-ctl.sh > "$TMP/base/bin/ioniqapp-ctl.sh"
for c in chsmack sync; do printf '#!/bin/sh\nexit 0\n' > "$TMP/fake/$c"; chmod +x "$TMP/fake/$c"; done
PATH="$TMP/fake:$PATH"; export PATH
unset IONIQAPP_MOCK
F=$TMP/om/iap2/multitouch
ctl() { IONIQAPP_BASE="$TMP/base" IONIQAPP_IAP2_RUN="$TMP/run" IONIQAPP_OM_DIR="$TMP/om" IQ_EXTRA="${2:-}" sh "$TMP/base/bin/ioniqapp-ctl.sh" "$1"; }
status() { case "$(ctl status)" in *"\"multitouch\":$1,"*) ;; *) fail "status is not $1" ;; esac; }

status false
[ ! -e "$F" ] || fail "on by default"
case "$(ctl multitouch on)" in '{"ok":true,"multitouch":true,"message":"'*' CarPlay'*) ;; *) fail "on" ;; esac
[ -f "$F" ] || fail "no file"
status true
for x in '' ON 1 'on;off'; do
    case "$(ctl multitouch "$x")" in *'"error":"invalid_mode"'*) ;; *) fail "'$x' accepted" ;; esac
done
status true
case "$(ctl multitouch off)" in '{"ok":true,"multitouch":false,"message":"'*' CarPlay'*) ;; *) fail "off" ;; esac
[ ! -e "$F" ] || fail "the file is still there"
status false
IONIQAPP_MOCK=1; export IONIQAPP_MOCK
ctl multitouch on >/dev/null; status true
[ ! -e "$F" ] || fail "the mock writes the real file"
echo "multitouch: ok"
