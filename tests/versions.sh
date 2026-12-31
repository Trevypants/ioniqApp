#!/bin/sh
# tests/versions.sh - the version of addioCable for System Information, read from its script.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
awk '/^addio_version_into\(\) \{/ {f=1} f {print} f && /^\}/ {f=0}' backend/ioniqapp-ctl.sh > "$tmp/fn.sh"
grep -q '^addio_version_into' "$tmp/fn.sh"
. "$tmp/fn.sh"
is() { addio_version_into v "$tmp/b"; [ "$v" = "$1" ] || { echo "FAIL: '$v' instead of '$1'"; exit 1; }; }
rm -f "$tmp/b"; is ''
printf '#!/bin/sh\n# ADDIO_VERSION=no\nADDIO_VERSION=v1.2.105-beta6   # git describe\nADDIO_VERSION=later\n' > "$tmp/b"; is v1.2.105-beta6
printf 'ADDIO_VERSION="; reboot"\n' > "$tmp/b"; is ''
printf 'ADDIO_VERSION=v1.3\r\n' > "$tmp/b"; is v1.3
printf 'x=1\n' > "$tmp/b"; is ''
# both status lines are valid and carry it
[ "$(grep -c '"addio_version":"' backend/ioniqapp-ctl.sh)" = 2 ] || { echo "FAIL: addio_version is missing in a status"; exit 1; }
echo "versions: ok"
