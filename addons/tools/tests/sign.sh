#!/bin/bash
# Signing a release, with keys made for this test.
set -eu
sign=$(cd "$(dirname "$0")/.." && pwd)/sign.sh
folder=$(mktemp -d)
trap 'rm -rf "$folder"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

for name in other ours; do
    key=$(openssl genpkey -algorithm ed25519)
    echo "$key" | openssl pkey -pubout -outform DER | tail -c 32 | xxd -p -c 64 > "$folder/$name.pub"
done
# The one that was made last
export UPDATE_SIGNING_KEY=$key
echo '{"format": 1}' > "$folder/update.json"

bash "$sign" "$folder/update.json" "$folder/ours.pub"
[ "$(wc -c < "$folder/update.json.sig")" -eq 64 ] || fail "a signature has 64 bytes"

if bash "$sign" "$folder/update.json" "$folder/other.pub"; then fail "signed with a key that the car does not know"; fi
[ ! -e "$folder/update.json.sig" ] || fail "a wrong signature stayed"
echo "PASS: signing"
