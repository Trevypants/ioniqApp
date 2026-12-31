#!/bin/sh
# save_wireless_mode: the file is written whole, and only real changes are noted.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/iap2"
awk '/^save_wireless_mode\(\) \{/ {f=1} f {print} f && /^\}/ {f=0}' backend/ioniqapp-ctl.sh > "$tmp/fn.sh"
grep -q '^save_wireless_mode' "$tmp/fn.sh"
. "$tmp/fn.sh"
for m in both both aa; do save_wireless_mode "$m" "$tmp"; done
[ "$(cat "$tmp/iap2/mode.conf")" = "mode=aa" ]
[ ! -e "$tmp/iap2/mode.conf.new" ]
[ "$(wc -l < "$tmp/mode-changes.log" | tr -d ' ')" -eq 2 ]
grep -q 'both -> aa by IONIQ Tools$' "$tmp/mode-changes.log"
i=0; while [ $i -lt 30 ]; do save_wireless_mode both "$tmp"; save_wireless_mode aa "$tmp"; i=$((i + 1)); done
[ "$(wc -l < "$tmp/mode-changes.log" | tr -d ' ')" -eq 50 ]
echo "wireless mode: ok"
