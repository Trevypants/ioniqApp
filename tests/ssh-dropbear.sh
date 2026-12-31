#!/bin/sh
# tests/ssh-dropbear.sh - Verify cmd_ssh_enable Dropbear flag probing (-e / -m)
# for both modern Dropbear (>= 2020.79) and older Yocto/ERIS Dropbear (lacks -e),
# plus authorized_keys seeding for SINON and ERIS root homes.
set -eu

REPO=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
PIDS=""
cleanup() {
    for p in $PIDS; do kill "$p" 2>/dev/null || true; done
    rm -rf "$TMP"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

BASE="$TMP/base"
LAN="$TMP/lan"
SHOME="$TMP/sinon-home"
RHOME="$TMP/root-home"
SSHTMP="$TMP/sshtmp"
mkdir -p "$BASE/bin" "$LAN" "$SHOME" "$RHOME" "$SSHTMP" "$TMP/run"
for f in ioniqapp-ctl.sh ioniq-lang.sh ioniq-vehicle.sh lang_en.txt; do
    cp "$REPO/backend/$f" "$BASE/bin/"
done
chmod +x "$BASE/bin/"*.sh
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKey eris@test\n' > "$LAN/authorized_keys"
printf 'dummy-host-key\n' > "$LAN/host_key"

# Helper to invoke cmd_ssh_enable with controlled env
run_ssh_enable() {
    _db=$1
    rm -f "$LAN/db.pid" "$TMP/db_args.log" "$SHOME/.ssh/authorized_keys" "$RHOME/.ssh/authorized_keys"
    IONIQAPP_BASE="$BASE" \
    IONIQAPP_RUNDIR="$TMP/run" \
    IONIQAPP_LAN_DIR="$LAN" \
    IONIQAPP_SINON_HOME="$SHOME" \
    IONIQAPP_SSH_TMP="$SSHTMP" \
    IONIQAPP_ROOT_HOMES="$RHOME" \
    IONIQAPP_DROPBEAR="$_db" \
    /bin/sh "$BASE/bin/ioniqapp-ctl.sh" ssh_enable
}

# Case 1: Modern dropbearmulti supporting both -e and -m (with real tab-indented help)
cat > "$TMP/dropbearmulti" <<EOF
#!/bin/sh
[ "\$1" = "dropbear" ] && shift
if [ "\${1:-}" = "-h" ]; then
    printf 'Dropbear server\n-e\t\tPass on server process environment\n-m\t\tDon'\''t display the motd on login\n-s\t\tDisable password logins\n' >&2
    exit 1
fi
printf '%s\n' "\$*" > "$TMP/db_args.log"
pidf=""
while [ \$# -gt 0 ]; do
    if [ "\$1" = "-P" ]; then pidf="\$2"; shift 2; else shift; fi
done
[ -n "\$pidf" ] && printf '%s\n' "\$\$" > "\$pidf"
exec sleep 30
EOF
chmod +x "$TMP/dropbearmulti"

res=$(run_ssh_enable "$TMP/dropbearmulti")
[ -f "$LAN/db.pid" ] && PIDS="$PIDS $(cat "$LAN/db.pid")"
printf '%s' "$res" | grep -q '"ok":true' || fail "modern dropbearmulti failed: $res"
args=$(cat "$TMP/db_args.log" 2>/dev/null || true)
case " $args " in
    *" -s -e -m -r "*) ;;
    *) fail "modern dropbearmulti expected '-s -e -m -r', got: $args" ;;
esac
[ -s "$SHOME/.ssh/authorized_keys" ] || fail "SINON authorized_keys not seeded"
[ -s "$RHOME/.ssh/authorized_keys" ] || fail "ERIS root authorized_keys not seeded"

# Case 2: Older Yocto/ERIS dropbear WITHOUT -e (actively fails with Invalid option -e if passed)
cat > "$TMP/dropbear_eris" <<EOF
#!/bin/sh
if [ "\${1:-}" = "-h" ]; then
    printf 'Dropbear server v2017.75\n-E\t\tLog to stderr\n-m\t\tDon'\''t display the motd on login\n-s\t\tDisable password logins\n' >&2
    exit 1
fi
for a in "\$@"; do
    if [ "\$a" = "-e" ]; then
        echo "Invalid option -e" >&2
        exit 1
    fi
done
printf '%s\n' "\$*" > "$TMP/db_args.log"
pidf=""
while [ \$# -gt 0 ]; do
    if [ "\$1" = "-P" ]; then pidf="\$2"; shift 2; else shift; fi
done
[ -n "\$pidf" ] && printf '%s\n' "\$\$" > "\$pidf"
exec sleep 30
EOF
chmod +x "$TMP/dropbear_eris"

res=$(run_ssh_enable "$TMP/dropbear_eris")
[ -f "$LAN/db.pid" ] && PIDS="$PIDS $(cat "$LAN/db.pid")"
printf '%s' "$res" | grep -q '"ok":true' || fail "ERIS dropbear (no -e) failed: $res"
args=$(cat "$TMP/db_args.log" 2>/dev/null || true)
case " $args " in
    *" -e "*) fail "ERIS dropbear must NOT receive -e, got: $args" ;;
    *" -s -m -r "*) ;;
    *) fail "ERIS dropbear expected '-s -m -r', got: $args" ;;
esac

# Case 3: Minimal dropbear without -e or -m
cat > "$TMP/dropbear_min" <<EOF
#!/bin/sh
if [ "\${1:-}" = "-h" ]; then
    printf 'Dropbear minimal\n-s\t\tDisable password logins\n' >&2
    exit 1
fi
for a in "\$@"; do
    case "\$a" in -e|-m) echo "Invalid option \$a" >&2; exit 1 ;; esac
done
printf '%s\n' "\$*" > "$TMP/db_args.log"
pidf=""
while [ \$# -gt 0 ]; do
    if [ "\$1" = "-P" ]; then pidf="\$2"; shift 2; else shift; fi
done
[ -n "\$pidf" ] && printf '%s\n' "\$\$" > "\$pidf"
exec sleep 30
EOF
chmod +x "$TMP/dropbear_min"

res=$(run_ssh_enable "$TMP/dropbear_min")
[ -f "$LAN/db.pid" ] && PIDS="$PIDS $(cat "$LAN/db.pid")"
printf '%s' "$res" | grep -q '"ok":true' || fail "minimal dropbear failed: $res"
args=$(cat "$TMP/db_args.log" 2>/dev/null || true)
case " $args " in
    *" -s -r "*) ;;
    *) fail "minimal dropbear expected '-s -r', got: $args" ;;
esac

echo "ssh-dropbear.sh: ALL PASS"
