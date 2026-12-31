#!/bin/sh
# tests/link-stage.sh - how far the phone is, for the pill on Home, from iap2bt's milestones: runs link_stage from
# backend/ioniqappd.c.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
command -v cc >/dev/null 2>&1 || { echo "link-stage.sh: skipped (no cc)"; exit 0; }
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
{
    printf '#include <stdio.h>\n#include <stdlib.h>\n#include <string.h>\n#include <sys/stat.h>\n#include <time.h>\n'
    awk '/^static int link_stage\(void\)/ { f = 1 } f { print } f && /^}/ { exit }' "${1:-$ROOT/backend/ioniqappd.c}"
    printf 'int main(void) { printf("%%d\\n", link_stage()); return 0; }\n'
} > "$TMP/t.c"
cc -Wall -Wextra -o "$TMP/t" "$TMP/t.c"
export IONIQAPP_STATE_FILE="$TMP/state"
is() { # <stage> <milestones>
    printf "$2" > "$TMP/state"
    [ "$("$TMP/t")" = "$1" ] || { echo "FAIL: $("$TMP/t") instead of $1 after: $2"; exit 1; }
}
is 0 ''
is 1 '1.0 waiting_for_phone\n5.0 phone_bt_connected\n'
is 2 '5.0 phone_bt_connected\n6.0 carplay_start_sent\n'
is 3 '6.0 carplay_start_sent\n9.1 tunnel_start\n9.5 phone_bt_connected\n'
is 0 '9.1 tunnel_start\n60.0 tunnel_end\n'
is 0 '9.1 tunnel_start\n60.0 shutdown\n'
is 1 '9.1 tunnel_start\n60.0 shutdown\n70.0 waiting_for_phone\n75.0 connect_early\n'
echo "link-stage.sh: ok"
