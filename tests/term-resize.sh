#!/bin/sh
# tests/term-resize.sh - the keyboard opens and closes over the terminal: the prompt stays in sight, no row is lost.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
command -v "${CC:-cc}" >/dev/null 2>&1 || { echo "term-resize: skipped (no cc)"; exit 0; }
[ "$(uname)" = Linux ] || { echo "term-resize: skipped (not Linux)"; exit 0; }
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/t.c" <<E2
#define main real_main
#include "$ROOT/backend/ioniqtermd.c"
#undef main
static Term t;
static int bad;
static void feed(const char *s) { term_feed(&t, (const unsigned char *)s, strlen(s)); }
static void row(int r, const char *want, const char *what) {
	char b[MAX_COLS + 1]; int n = t.cols;
	for (int c = 0; c < n; c++) b[c] = (char)t.main_buf[r][c].ch;
	while (n && b[n - 1] == ' ') n--;
	b[n] = 0;
	int ok = !strcmp(b, want); bad |= !ok;
	printf("%s: %s (row %d: '%s')\n", ok ? "ok" : "FAIL", what, r, b);
}
int main(void) {
	char b[32];
	term_init(&t, 122, 21);
	for (int i = 1; i <= 17; i++) { snprintf(b, sizeof b, "file%02d\r\n", i); feed(b); }
	feed("# ");
	term_resize(&t, 122, 9); feed("id");
	row(8, "# id", "keyboard opens: the prompt is the last row"); row(7, "file17", "with the newest output above");
	term_resize(&t, 122, 21);
	row(0, "file01", "keyboard closes: the first rows are back"); row(17, "# id", "and the prompt"); row(18, "", "nothing below it");
	term_resize(&t, 122, 9); feed("\r\nout\r\n# "); term_resize(&t, 122, 21);
	row(8, "#", "output meanwhile: the rows stay as they were"); row(7, "out", "in order"); row(9, "", "empty below");
	feed("\033[H\033[2J# "); term_resize(&t, 122, 9); term_resize(&t, 122, 21);
	row(0, "#", "a cleared screen stays cleared"); row(1, "", "without old rows");
	term_init(&t, 122, 21);
	for (int i = 1; i <= 17; i++) { snprintf(b, sizeof b, "file%02d\r\n", i); feed(b); }
	feed("\033[?1049hvi"); term_resize(&t, 122, 9); feed("\033[?1049l# ");
	row(8, "#", "an editor closes with the keyboard open: the prompt is there"); row(7, "file17", "below the output");
	return bad;
}
E2
"${CC:-cc}" -w -g ${SAN--fsanitize=address,undefined} -o "$TMP/t" "$TMP/t.c" -lpthread 2>/dev/null || "${CC:-cc}" -w -o "$TMP/t" "$TMP/t.c" -lpthread
"$TMP/t" > "$TMP/out" || { cat "$TMP/out"; echo "term-resize: FAILED"; exit 1; }
echo "term-resize: ok"

# The real program sleeps while nobody uses the terminal (it woke up ten times a second), answers, and notices the end of the shell
"${CC:-cc}" -w -o "$TMP/termd" "$ROOT/backend/ioniqtermd.c" -lutil -lpthread
cat > "$TMP/ask.c" <<'E2'
#include <arpa/inet.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
int main(int c, char **v) {
	struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons(atoi(v[1])), .sin_addr.s_addr = htonl(0x7f000001) };
	char b[65536]; int s = socket(AF_INET, SOCK_STREAM, 0), n;
	if (connect(s, (void *)&a, sizeof a)) return 1;
	n = snprintf(b, sizeof b, "%s HTTP/1.0\r\nHost: 127.0.0.1\r\nContent-Length: %zu\r\n\r\n%s", v[2], strlen(v[3]), v[3]);
	write(s, b, n);
	while ((n = read(s, b, sizeof b)) > 0) fwrite(b, 1, n, stdout);
	return 0;
}
E2
"${CC:-cc}" -w -o "$TMP/ask" "$TMP/ask.c"
P=$((20000 + $$ % 20000)); "$TMP/termd" -p $P 2>/dev/null & D=$!
trap 'kill $D 2>/dev/null; rm -rf "$TMP"' EXIT
sleep 2
if [ -r "/proc/$D/status" ]; then
	wakes() { awk '/^voluntary_ctxt_switches/ { print $2 }' "/proc/$D/status"; }
	a=$(wakes); sleep 3; b=$(wakes)
	[ $((b - a)) -le 3 ] || { echo "FAIL: $((b - a)) wake-ups in 3 s with nothing to do"; exit 1; }
	wmsg="$((b - a)) wake-ups in 3 s"
else
	sleep 1
	wmsg="no /proc"
fi
"$TMP/ask" $P "POST /api/term/input" 'data=echo%20four%24((2%2B2))%0A' > /dev/null; sleep 1
"$TMP/ask" $P "GET /api/term/screen" "" | grep -q four4 || { echo "FAIL: no output after a rest"; exit 1; }
"$TMP/ask" $P "POST /api/term/input" 'data=exit%0A' > /dev/null; sleep 1
"$TMP/ask" $P "GET /health" "" | grep -q '"alive":false' || { echo "FAIL: the end of the shell was not noticed"; exit 1; }
"$TMP/ask" $P "POST /api/term/reset" "" > /dev/null; sleep 1
"$TMP/ask" $P "GET /health" "" | grep -q '"alive":true' || { echo "FAIL: no new shell"; exit 1; }
echo "term-resize: idle ok ($wmsg)"
