#!/bin/sh
# Starts and stops the program behind the page. IONIQ Tools calls it with "start" at boot and "stop" before an update.
set -u
PROGRAM=${COMFORT_PROGRAM:-$(cd "$(dirname "$0")" && pwd)/comfort}
RUN=${COMFORT_RUN:-/run}
PID=$RUN/comfort.pid

# Only our own process: after a while its number may belong to another one
running() {
    [ -s "$PID" ] && tr '\0' ' ' 2>/dev/null < "/proc/$(cat "$PID")/cmdline" | grep -qF "$PROGRAM serve"
}

case "${1:-}" in
    start)
        running && exit 0
        "$PROGRAM" serve < /dev/null > "$RUN/comfort.log" 2>&1 &
        echo "$!" > "$PID"
        ;;
    stop)
        if running; then
            kill "$(cat "$PID")"
        fi
        rm -f "$PID"
        ;;
    *)
        echo "usage: run.sh start | stop" >&2
        exit 2
        ;;
esac
