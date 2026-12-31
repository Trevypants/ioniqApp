#!/bin/sh
# tests/quick-poll.sh - the questions Home asks several times a second are answered without a new process, and a client
# that is slow or odd cannot hold up the others.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
command -v cc >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 || { echo "quick-poll.sh: skipped (no cc or python3)"; exit 0; }
TMP=$(mktemp -d)
trap 'kill "${P:-}" 2>/dev/null || true; rm -rf "$TMP"' EXIT
# every fork of the server is written down
printf '#include <unistd.h>\n#include <fcntl.h>\nstatic pid_t noted_fork(void) { int f = open("%s/forks", O_WRONLY | O_CREAT | O_APPEND, 0600); if (f >= 0) { if (write(f, "x", 1) < 0) {} close(f); } return fork(); }\n#define fork noted_fork\n' "$TMP" > "$TMP/pre.h"
if ! cc -D_GNU_SOURCE -include "$TMP/pre.h" -o "$TMP/d" "$ROOT/backend/ioniqappd.c" 2> "$TMP/err"; then
    [ "$(uname)" = Linux ] && { cat "$TMP/err" >&2; exit 1; }
    echo "quick-poll.sh: skipped (does not build here)"; exit 0
fi
printf '#!/bin/sh\necho "{\\"ok\\":true}"\n' > "$TMP/ctl"; chmod +x "$TMP/ctl"
PORT=$((20000 + $$ % 20000))
echo "1 1.0" > "$TMP/opening"
IONIQAPP_OPENING_FILE="$TMP/opening" "$TMP/d" -p "$PORT" -c "$TMP/ctl" > "$TMP/out" 2>&1 &
P=$!
python3 - "$PORT" "$TMP/forks" <<'EOF'
import os, socket, sys, time
port, forks = int(sys.argv[1]), sys.argv[2]
n = lambda: os.path.getsize(forks) if os.path.exists(forks) else 0
def conn():
    s = socket.create_connection(("127.0.0.1", port), 5); s.settimeout(8); return s
def ask(req, s=None):
    s = s or conn(); s.sendall(req); out = b""
    while True:
        b = s.recv(4096)
        if not b: break
        out += b
    s.close(); return out
def get(path, extra=""): return ("GET %s HTTP/1.1\r\nHost: x\r\n%s\r\n" % (path, extra)).encode()
for _ in range(100):
    try: conn().close(); break
    except OSError: time.sleep(0.05)
time.sleep(1.5)                                   # what the server does once at its start
for path, word in (("/api/starkey/poll", b'"count"'), ("/api/carplay/opening", b'"opening"')):
    a = n()
    for _ in range(50):
        r = ask(get(path)); assert b" 200 OK" in r and word in r, r
    assert n() == a, "%s: %d processes for 50 questions" % (path, n() - a)
a = n(); r = ask(get("/health")); assert b"ioniqappd" in r and n() == a + 1, "others still get a process"
r = ask(get("/api/starkey/poll", "Origin: http://evil\r\n")); assert b" 403 " in r, r
r = ask(b"POST /api/starkey/poll HTTP/1.1\r\nHost: x\r\n\r\n"); assert b" 405 " in r, r
# in two pieces, with a body that never comes, and silent: the next question is answered at once
s1 = conn(); s1.sendall(b"GET /api/starkey/poll HT"); s2 = conn(); s2.sendall(get("/api/starkey/poll", "Content-Length: 5\r\n")); s3 = conn()
t = time.time(); r = ask(get("/api/starkey/poll")); d = time.time() - t
assert b'"count"' in r and d < 1, "held up for %.1f s" % d
r = ask(b"TP/1.1\r\nHost: x\r\n\r\n", s1); assert b'"count"' in r, r
s2.close(); s3.close()
EOF
echo "quick-poll.sh: ok"
