#!/bin/sh
# A CAN log records can1 into a file of its own, and stopping the log stops that recorder too.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'touch "$tmp/end"; sleep 1; rm -rf "$tmp"' EXIT
mkdir -p "$tmp/logs/can" "$tmp/run" "$tmp/dlt" "$tmp/bin"
fail(){ echo "FAIL: $*" >&2; exit 1; }
sed "s|^RUNDIR=.*|RUNDIR=$tmp/run|; s|/proc/\$_p/cmdline|$tmp/cmdline|" backend/ioniq-canlog.sh > "$tmp/bin/ioniq-canlog.sh"
echo ioniq-canlog > "$tmp/cmdline"
cat > "$tmp/bin/ioniq-autoheat" <<EOF
#!/bin/sh
[ "\$1" = canrec ] || exit 2
trap 'touch "$tmp/stopped"; exit 0' TERM
echo '12:42:35.291  RX   0x2b0  01 02 03 04 05 06 07 08'
i=0; while [ ! -e "$tmp/end" ] && [ \$i -lt 60 ]; do sleep 1; i=\$((i + 1)); done
EOF
chmod 755 "$tmp/bin/"*
log(){ IONIQAPP_BASE="$tmp" IONIQAPP_DLTDIR="$tmp/dlt" IONIQAPP_MOCK=1 sh "$tmp/bin/ioniq-canlog.sh" "$@"; }
case "$(log on)" in started:*) ;; *) fail "start" ;; esac
sleep 2
f=$(ls "$tmp"/logs/can/*-can1.txt) || fail "no can1 file"
grep -q 'RX   0x2b0  01 02' "$f" || fail "can1 file is empty"
if grep -q 0x2b0 "$(cat "$tmp/run/canlog.cur")"; then fail "can1 lines in the main capture"; fi
log off > /dev/null
i=0; while [ ! -e "$tmp/stopped" ]; do i=$((i + 1)); [ $i -le 8 ] || fail "the can1 recorder still runs"; sleep 1; done
echo "canlog can1: ok"
