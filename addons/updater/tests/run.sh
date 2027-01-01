#!/bin/bash
# The start script, with a stand-in for the program.
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
folder=$(mktemp -d)
trap 'run stop; rm -rf "$folder"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

run() { ${TEST_SHELL:-sh} "$here/package/run.sh" "$@"; }
printf '#!/bin/bash\necho "started $1"\nwhile :; do sleep 0.1; done\n' > "$folder/updater"
chmod +x "$folder/updater"
export UPDATER_RUN=$folder UPDATER_PROGRAM=$folder/updater

wait_for() {
    for ((i = 0; i < 100; i++)); do
        "$@" && return
        sleep 0.05
    done
    fail "waited in vain: $*"
}
started() { grep -q "started serve" "$folder/updater.log" 2>/dev/null; }
gone() { [ ! -d "/proc/$first" ] || grep -q '^State:.*Z' "/proc/$first/status"; }

run start
wait_for started
first=$(cat "$folder/updater.pid")

run start
[ "$(cat "$folder/updater.pid")" = "$first" ] || fail "a second start started another one"

run stop
wait_for gone
[ ! -e "$folder/updater.pid" ] || fail "the number is still there"
run stop || fail "stopping twice is an error"

# The number belongs to another program now
sleep 60 &
other=$!
echo "$other" > "$folder/updater.pid"
run stop
kill -0 "$other" || fail "stopped a program that is not ours"
kill "$other"

code=0
run dance 2> "$folder/usage" || code=$?
[ "$code" = 2 ] || fail "an unknown word gives $code"
grep -q usage "$folder/usage" || fail "no usage"
echo "PASS: start script"
