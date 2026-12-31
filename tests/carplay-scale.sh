#!/bin/sh
# tests/carplay-scale.sh - the display scale of CarPlay and of CarPlay Ultra: what addioCable reads, what the page shows,
# and when it is not offered: without addioCable, with one that cannot do it, or with a size set by the owner.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'chmod 755 "$tmp/om/iap2" 2>/dev/null; rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*"; exit 1; }
O=$tmp/om/iap2; R=$tmp/iap2run
mkdir -p "$tmp/base/bin" "$tmp/base/logs" "$tmp/run" "$R" "$O" "$tmp/bin"
cp backend/*.sh backend/lang_*.txt "$tmp/base/bin/"
for c in systemctl mount umount setsid nohup chsmack; do printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/$c"; chmod +x "$tmp/bin/$c"; done
PATH=$tmp/bin:$PATH; export PATH
unset IONIQAPP_MOCK
export IONIQAPP_BASE="$tmp/base" IONIQAPP_RUNDIR="$tmp/run" IONIQAPP_IAP2_RUN="$R" IONIQAPP_OM_DIR="$tmp/om" IONIQAPP_OM_IAP2_DIR="$O"
printf 'LANG_MODE=en\nLANG=en\n' > "$tmp/base/settings.conf"
ctl() { IQ_ACTION=$1 IQ_EXTRA=${2:-} /bin/sh "$tmp/base/bin/ioniqapp-ctl.sh" < /dev/null; }
status() { # status NORMAL ULTRA
    r=$(ctl status)
    case "$r" in *"\"scale\":\"$1\",\"scale_ultra\":\"$2\""*) ;; *) fail "status is not $1/$2: $(echo "$r" | grep -o '"scale.*' | cut -c1-60)" ;; esac
}
set_to() { case "$(ctl carplay_scale "$1")" in *"\"ok\":true,\"scale\":\"$1\",\"message\":\"Display scale saved"*) ;; *) fail "$1: $(ctl carplay_scale "$1")" ;; esac; }
refused() { case "$(ctl carplay_scale "$1")" in *"\"ok\":false,\"error\":\"$2\",\"message\":\""[A-Z]*) ;; *) fail "$1 is not $2: $(ctl carplay_scale "$1")" ;; esac; }
files() { # both copies are the same
    for _f in "$O/scale.conf" "$R/cpaac.scale"; do
        if [ -z "$1" ]; then [ ! -e "$_f" ] || fail "$_f is still there"; else [ "$(tr '\n' ' ' < "$_f")" = "$1 " ] || fail "$_f: $(cat "$_f")"; fi
    done
}

status "" ""; refused classic=large not_installed
echo '# an older addioCable' > "$O/iap2_bridge.sh"
status "" ""; refused classic=large not_installed; files ""
echo 'cp "$OM/iap2/scale.conf" "$R/cpaac.scale"' > "$O/iap2_bridge.sh"
status default default
for x in "" large classic classic= classic=huge both=large classic=120 'classic=large ultra=small'; do refused "$x" invalid_scale; done
files ""

set_to classic=large; files 'classic=150 ultra=100'; status large default
set_to ultra=small;   files 'classic=150 ultra=80';  status large small
set_to classic=small; files 'classic=80 ultra=80'
set_to ultra=medium;  files 'classic=80 ultra=120';  status small medium
set_to classic=default; files 'classic=100 ultra=120'; status default medium
set_to ultra=default; files ""; status default default

# set by hand
printf 'classic=110\r\nultra=5\r\n' > "$O/scale.conf"; status 110 default
set_to ultra=large; files 'classic=110 ultra=150'
# an own size comes first and is kept; one with the scale of Android Auto only is no size
for f in display.conf=n5=243 display.conf=n6=0 display_stock=; do
    echo "${f#*=}" > "$O/${f%%=*}"; status custom custom; refused classic=small custom_scale; files 'classic=110 ultra=150'; rm "$O/${f%%=*}"
done
echo aa_dpi=160 > "$O/display.conf"; status 110 large; rm "$O/display.conf"
printf 'n5=292\nn6=110\n' > "$R/cpaac.display"; status 110 large      # what addioCable sets by itself
printf 'n5=250\nn6=94\n' > "$R/cpaac.display"; status custom custom   # from a stick
rm "$R/cpaac.display"

if [ "$(id -u)" != 0 ]; then
    chmod 555 "$O"
    refused classic=small save_failed
    status 110 large; files 'classic=110 ultra=150'
    chmod 755 "$O"
fi
[ -z "$(find "$O" "$R" -name '*.tmp.*')" ] || fail "temporary files left behind"
echo "carplay-scale: ok"
