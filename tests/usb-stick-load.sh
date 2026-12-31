#!/bin/sh
# tests/usb-stick-load.sh - what a stick that stays in the car costs: payload.sh runs at every start, when CarPlay
# connects. Looking for markers must not start programs for every file, and an install must not turn every start into a
# log collection. A setting for addioCable does not wait for a report either.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
U="$TMP/usb"; mkdir -p "$TMP/bin" "$TMP/t"
for c in basename tr; do printf '#!/bin/sh\necho x >> "%s/calls"\nexec %s "$@"\n' "$TMP" "$(command -v $c)" > "$TMP/bin/$c"; done
chmod +x "$TMP/bin/basename" "$TMP/bin/tr"
sed -e "s|^PATH=|PATH=$TMP/bin:|; s|/tmp/|$TMP/t/|g; s|/rw_data|$TMP/rw|g; s|/run/|$TMP/t/|g" "$ROOT/deploy/payload.sh" > "$TMP/payload.sh"
stick() {
    rm -rf "$U"; mkdir -p "$U/iap2" "$U/ioniqapp/bin"; : > "$TMP/calls"; : > "$TMP/did"
    cp "$TMP/payload.sh" "$U/payload.sh"
    for f in CONTROL.log INSTALL.log LICENSE NOTICE.md README-FIRST.txt SHA256SUMS SINON.log LOGS-READY.txt addioCable-bugreport.txt \
        ioniqApp-bugreport.txt ioniqApp-logs.tar.gz addioCable-logs.tar.gz deploy-all.done collect.done; do : > "$U/$f"; done
    printf 'MARKERS="deploy collect collect-keep logs ampdu-default lang-pl"\necho addio >> "%s/did"\n' "$TMP" > "$U/iap2/payload.sh"
    printf 'case "$1" in --*) ;; *) echo collect >> "%s/did" ;; esac\n' "$TMP" > "$U/ioniqapp/bin/collect_logs.sh"
}
run() { echo "$1.00 1.00" > "$TMP/uptime"; UPTIME_FILE="$TMP/uptime" sh "$U/payload.sh" "$U" > "$TMP/out" 2>&1 || fail "$2: $(cat "$TMP/out")"; }
did() { tr '\n' ' ' < "$TMP/did"; }
want() { [ "$(did)" = "$1" ] || fail "$2: did '$(did)'"; }

stick; run 14 "nothing to do"; want "addio " "nothing to do"
n=$(wc -l < "$TMP/calls"); [ "$n" -lt 100 ] || fail "$n programs only to look for markers"

for v in auto-post-deploy auto; do
    stick; echo $v > "$U/collect-keep"; run 14 "$v at a start"; want "addio " "$v, the stick was in at the start"
    stick; echo $v > "$U/collect-keep"; run 300 "$v later"; want "collect addio " "$v, put in later"
done
stick; echo 1 > "$U/collect-keep"; run 14 "asked for"; want "collect addio " "collect-keep of a person counts at a start too"
stick; echo auto > "$U/collect-keep"; : > "$U/ampdu-default"; run 300 "setting"; want "addio " "a setting must not wait for a report"
stick; echo auto > "$U/collect-keep"; : > "$U/aa-dpi-160"; run 300 "dpi"; want "addio " "aa-dpi-160 must not wait for a report"
stick; : > "$U/collect"; : > "$U/ampdu-default"; run 300 "both"; want "collect addio " "both asked for"
# the names Windows and people give them
stick; : > "$U/Collect.TXT"; run 300 "Collect.TXT"; want "collect addio " "Collect.TXT"
stick; : > "$U/COLLECT-IONIQAPP"; run 300 "capitals"; want "collect addio " "COLLECT-IONIQAPP"
[ -f "$U/collect-ioniqapp.done" ] || fail "COLLECT-IONIQAPP is not used up"
stick; : > "$U/collect.text"; : > "$U/xcollect"; : > "$U/collect.done"; run 300 "others"; want "addio " "other names"
echo "usb-stick-load: ok ($n programs for a stick with nothing to do)"
