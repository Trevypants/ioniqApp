#!/bin/sh
# collect_logs.sh - 1-step, privacy-safe USB diagnostic collector for IONIQ Tools (Gen5W_L Linux 4.1).
# Usage:
#   sh /path/to/collect_logs.sh <usb_root>
#   sh /path/to/collect_logs.sh --redact-stdin   (stream redactor mode)
#
# Collects system summary, IONIQ Tools logs, QML bind-mount state, Smack audit entries,
# DLT extracts, and kernel/crash info, automatically redacting Wi-Fi passwords/PSKs,
# SSH keys, MAC addresses (preserving OUI + last byte), VINs, and phone numbers, then writes:
#   - <usb_root>/ioniqApp-bugreport.txt    (single self-contained file for GitHub Issues)
#   - <usb_root>/ioniqApp-logs.tar.gz      (full redacted archive)
#   - <usb_root>/IONIQAPP-LOGS-READY.txt   (written last after sync)
set -u

PATH=/usr/sbin:/sbin:/usr/bin:/bin:$PATH
export PATH

# Overridable paths (defaults are real Gen5W_L head-unit paths; overridable for host testing)
RW_IQ="${COLLECT_RW_IQ:-/rw_data/ioniqapp}"
RUN_IQ="${COLLECT_RUN_IQ:-/run/ioniqapp}"
RW_OM="${COLLECT_RW_OM:-/rw_data/om}"
RUN_OM="${COLLECT_RUN_OM:-/run/iap2bt}"
LOG_DATA="${COLLECT_LOG_DATA:-/log_data}"
ETC_DIR="${COLLECT_ETC_DIR:-/etc}"
APP_DIR="${COLLECT_APP_DIR:-/app}"
TMP_SRC="${COLLECT_TMP_DIR:-/tmp}"

# ---- Secret discovery (RAM only; never printed or saved) -----------------------------------
IONIQ_SECRETS=""
IONIQ_SSIDS=""
add_secret() {
    _s=$(printf '%s' "$1" | tr -d '\r\n')
    [ "${#_s}" -ge 4 ] || return 0
    case "
$IONIQ_SECRETS
" in
        *"
$_s
"*) return 0 ;;
    esac
    if [ -z "$IONIQ_SECRETS" ]; then
        IONIQ_SECRETS="$_s"
    else
        IONIQ_SECRETS="$IONIQ_SECRETS
$_s"
    fi
}

# Saved Wi-Fi PSKs from /rw_data/ioniqapp/wifi_saved.tsv (format: SSID<TAB>PSK<TAB>SEC)
if [ -f "$RW_IQ/wifi_saved.tsv" ]; then
    while IFS='	' read -r _ssid _psk _sec; do
        [ -n "${_psk:-}" ] && add_secret "$_psk"
        [ "${#_ssid}" -ge 4 ] && IONIQ_SSIDS="$IONIQ_SSIDS
$_ssid"
    done < "$RW_IQ/wifi_saved.tsv"
fi

# Active wpa_supplicant / CarPlay / Android Auto PSKs
for _cf in "$TMP_SRC/ioniqapp-wpa.conf" "$RUN_IQ/wpa.conf" "$RW_OM/iap2/wpa5.conf"; do
    if [ -f "$_cf" ]; then
        _p=$(sed -n 's/^[[:space:]]*\(wpa_passphrase\|psk\)=\"\?\([^\"]*\)\"\?$/\2/p' "$_cf" 2>/dev/null | head -n 1)
        [ -n "$_p" ] && add_secret "$_p"
    fi
done
[ -f "$RW_OM/iap2/ap.psk" ] && add_secret "$(head -n 1 "$RW_OM/iap2/ap.psk" 2>/dev/null || true)"
[ -f "$RW_OM/iap2/AP.txt" ] && add_secret "$(head -n 1 "$RW_OM/iap2/AP.txt" 2>/dev/null || true)"
if [ -f "$RUN_OM/aa.env" ]; then
    _p=$(sed -n 's/^psk=//p' "$RUN_OM/aa.env" 2>/dev/null | head -n 1)
    [ -n "$_p" ] && add_secret "$_p"
fi
for _cf in "$RW_OM/iap2/boot.conf" "$RW_OM/iap2/boot-ap.conf"; do
    [ -f "$_cf" ] || continue
    _p=$(sed -n \
        -e 's/^[[:space:]]*wpa_passphrase="*\([^"]*\)"*$/\1/p' \
        -e 's/^[[:space:]]*passphrase="*\([^"]*\)"*$/\1/p' \
        -e 's/^[[:space:]]*wpa_psk="*\([^"]*\)"*$/\1/p' \
        -e 's/^[[:space:]]*psk="*\([^"]*\)"*$/\1/p' "$_cf" 2>/dev/null | head -n 1)
    [ -n "$_p" ] && add_secret "$_p"
done
export IONIQ_SECRETS IONIQ_SSIDS

# ---- Privacy & secret redaction helper (BusyBox 1.23 awk safe: uses ENVIRON, no -v) --------
redact_stream() {
    awk '
    BEGIN {
        n_ssid = split(ENVIRON["IONIQ_SSIDS"], ssid, "\n")
        n_sec = split(ENVIRON["IONIQ_SECRETS"], sec, "\n")
        for (i = 32; i < 127; i++) ord[sprintf("%c", i)] = sprintf("%02x", i)
        for (i = n_sec; i >= 1; i--) {
            h = to_hex(sec[i])
            if (length(sec[i]) < 4 || h == "") continue
            sec[++n_sec] = h
            sec[++n_sec] = toupper(h)
        }
        hx = "[0-9A-Fa-f][0-9A-Fa-f]"
        mac_re = hx ":" hx ":" hx ":" hx ":" hx ":" hx
        mac_us_re = hx "_" hx "_" hx "_" hx "_" hx "_" hx
        mac_hy_re = hx "-" hx "-" hx "-" hx "-" hx "-" hx
        mac_sp_re = hx " " hx " " hx " " hx " " hx " " hx
        hex12_re = hx hx hx hx hx hx
        dbyte = "[0-9][0-9]?[0-9]?"
        cs = ",[[:space:]]*"
        dec_arr_re = "\\[[[:space:]]*" dbyte cs dbyte cs dbyte cs dbyte cs dbyte cs dbyte "[[:space:]]*\\]"
        vc = "[A-HJ-NPR-Z0-9]"
        vin_re = "(K[MN][A-Z0-9]|U[56]Y|TMA|NLH|NLJ|5N[MPT]|5X[XY]|3KP|7YA|MAL|MZB|LBE|LJD|Z94|XWE|9BH)" vc vc vc vc vc vc vc vc vc vc vc vc vc vc
        qstr = "\"([^\"\\\\]|\\\\.)*\""
        sqstr = "\047[^\047]*\047"
    }
    function replace_literal(str, pat, rep,    idx, out, plen) {
        plen = length(pat)
        if (plen == 0) return str
        out = ""
        while ((idx = index(str, pat)) > 0) {
            out = out substr(str, 1, idx - 1) rep
            str = substr(str, idx + plen)
        }
        return out str
    }
    function trim_ws(s) {
        sub(/^[[:space:]]+/, "", s)
        sub(/[[:space:]]+$/, "", s)
        return s
    }
    # BusyBox awk compiles a pattern that is built from strings again for every line, and that was nearly all the time a
    # report took. A pattern between slashes is compiled once. So each line marked "gate" asks with such a pattern
    # whether the slow ones can match at all. A new rule below needs its word here: tests/redact-gate.sh compares.
    function plain(s) {
        if (s ~ /[Pp][Aa][Ss][Ss]|[Pp][Ss][Kk]|vendor_elements|_ie[[:space:]]|ssh-|[Ss][Ss][Ii][Dd]|chars |uuid|identifier|Serial|ATD|\+C|len=|len:|ch=|hexdump|bplist|MMUS|wifi_connect/) return 0
        if (s ~ /[Rr]oad|[Ss]treet|toward|[Dd]est|[Mm]aneuver|[Dd]esc|instruction|Some\(/) return 0
        if (s ~ /[0-9A-Fa-f][0-9A-Fa-f][-:_ ][0-9A-Fa-f][0-9A-Fa-f][-:_ ][0-9A-Fa-f][0-9A-Fa-f][-:_ ][0-9A-Fa-f][0-9A-Fa-f][-:_ ][0-9A-Fa-f][0-9A-Fa-f][-:_ ][0-9A-Fa-f][0-9A-Fa-f]/) return 0
        if (s ~ /[Mm][Aa][Cc]|evice|ID: |for peer |[Bb][Dd]_?[Aa][Dd]|:[Ff][Ee][0-9A-Fa-f][0-9A-Fa-f]:|000080FE/) return 0
        if (s ~ /[0-9][[:space:]]*,[[:space:]]*[0-9]+[[:space:]]*,[[:space:]]*[0-9]+[[:space:]]*,[[:space:]]*[0-9]+[[:space:]]*,[[:space:]]*[0-9]+[[:space:]]*,/) return 0
        if (s ~ /[A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9]/) return 0
        return 1
    }
    function mask_sep_macs(str, re, sep,    out, m, pre, post, ok) {
        out = ""
        while (match(str, re)) {
            m = substr(str, RSTART, RLENGTH)
            pre = (RSTART > 1) ? substr(str, RSTART - 1, 1) : ""
            post = substr(str, RSTART + RLENGTH, 1)
            ok = 1
            if (pre ~ /[0-9A-Fa-f]/ || post ~ /[0-9A-Fa-f]/) ok = 0
            if (ok && pre == sep && RSTART >= 3 && substr(str, RSTART - 2, 2) ~ ("^" hx "$")) ok = 0
            if (ok && post == sep && substr(str, RSTART + RLENGTH + 1, 2) ~ ("^" hx "$")) ok = 0
            if (ok) {
                out = out substr(str, 1, RSTART - 1) substr(m, 1, 8) sep "xx" sep "xx" sep substr(m, 16, 2)
            } else {
                out = out substr(str, 1, RSTART + RLENGTH - 1)
            }
            str = substr(str, RSTART + RLENGTH)
        }
        return out str
    }
    function mask_dec_macs(str,    out, m, inner, nb, b, j, ok, ctx) {
        if (str !~ /[0-9][[:space:]]*,[[:space:]]*[0-9]+[[:space:]]*,[[:space:]]*[0-9]+[[:space:]]*,[[:space:]]*[0-9]+[[:space:]]*,[[:space:]]*[0-9]+[[:space:]]*,/) return str	# gate
        out = ""
        while (match(str, dec_arr_re)) {
            m = substr(str, RSTART, RLENGTH)
            ctx = (RSTART > 8) ? substr(str, RSTART - 8, 8) : substr(str, 1, RSTART - 1)
            inner = substr(m, 2, length(m) - 2)
            nb = split(inner, b, ",")
            ok = (nb == 6 && ctx !~ /angles[[:space:]]*$/)
            for (j = 1; j <= nb && ok; j++) {
                b[j] = trim_ws(b[j])
                if (b[j] == "" || (b[j] + 0) > 255) ok = 0
            }
            if (ok) {
                out = out substr(str, 1, RSTART - 1) "[" b[1] ", " b[2] ", " b[3] ", xx, xx, " b[6] "]"
            } else {
                out = out substr(str, 1, RSTART + RLENGTH - 1)
            }
            str = substr(str, RSTART + RLENGTH)
        }
        return out str
    }
    function to_hex(str,    out, j, c) {
        out = ""
        for (j = 1; j <= length(str); j++) {
            c = substr(str, j, 1)
            if (!(c in ord)) return ""
            out = out ord[c]
        }
        return out
    }
    # Raw messages in the bridge and shim logs hold the Wi-Fi password, phone name and song titles.
    # Keep only the iAP2 header and message id (15 bytes).
    function mask_hex_dump(str,    h, head) {
        if (str !~ /(TX len=|RX ch=|iap2sock [rt]x len=|bplist-hex:)/) return str
        if (!match(str, / [0-9A-Fa-f]+(\.\.)?[[:space:]]*$/)) return str
        head = substr(str, 1, RSTART)
        h = substr(str, RSTART + 1)
        sub(/[^0-9A-Fa-f]+$/, "", h)
        if (h !~ /^[Ff][Ff]5[5Aa]/) return head "<HEX-REDACTED>"
        if (length(h) <= 30) return str
        return head substr(h, 1, 30) "<HEX-REDACTED>"
    }
    function mask_hex12_macs(str,    out, m, h, low) {
        if (str !~ /[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]/) return str	# gate
        out = ""
        while (match(str, "(bt_mac=0x|bt_mac=|mac=0x|mac=|bssid=0x|bssid=|device_id=0x|device_id=|Device ID is 0x|ID: |[Bb][Dd]_?[Aa][Dd][Dd][Rr]([Ee][Ss][Ss])?[[:space:]]*[:=]?[[:space:]]*(0x)?)" hex12_re)) {
            m = substr(str, RSTART, RLENGTH)
            if (substr(str, RSTART + RLENGTH, 1) ~ /[0-9A-Fa-f]/) {
                out = out substr(str, 1, RSTART + RLENGTH - 1)
            } else {
                h = substr(m, length(m) - 11, 12)
                low = tolower(h)
                if (low == "000000000000" || low == "ffffffffffff") {
                    out = out substr(str, 1, RSTART + RLENGTH - 1)
                } else {
                    out = out substr(str, 1, RSTART - 1) substr(m, 1, length(m) - 12) substr(h, 1, 6) "xxxx" substr(h, 11, 2)
                }
            }
            str = substr(str, RSTART + RLENGTH)
        }
        return out str
    }
    # An IPv6 address made from the MAC holds all of it: fe80::1234:56ff:fe78:9abc is 10:34:56:78:9a:bc.
    # /proc/net/tcp6 writes a link-local address as 000080FE00000000 and 16 more digits.
    function mask_eui64(str,    out, m, k) {
        out = ""
        while (match(str, /[0-9A-Fa-f]+:[0-9A-Fa-f]*[Ff][Ff]:[Ff][Ee][0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f]+/)) {
            k = RSTART
            m = substr(str, k, RLENGTH)
            out = out substr(str, 1, k - 1)
            str = substr(str, k + RLENGTH)
            sub(/:[Ff][Ee][0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f]+$/, ":fexx:xxxx", m)
            out = out m
        }
        str = out str
        out = ""
        while ((k = index(str, "000080FE00000000")) > 0) {
            out = out substr(str, 1, k + 15)
            str = substr(str, k + 16)
            if (match(str, /^[0-9A-F]+/) && RLENGTH == 16) {
                out = out "xxxxxxxxxxxxxxxx"
                str = substr(str, 17)
            }
        }
        return out str
    }
    function mask_joined_macs(str) {
        if (str !~ /[0-9A-Fa-f][0-9A-Fa-f][-:_][0-9A-Fa-f][0-9A-Fa-f][-:_][0-9A-Fa-f][0-9A-Fa-f][-:_][0-9A-Fa-f][0-9A-Fa-f][-:_][0-9A-Fa-f][0-9A-Fa-f][-:_][0-9A-Fa-f][0-9A-Fa-f]/) return str    # gate
        str = mask_sep_macs(str, mac_re, ":")
        str = mask_sep_macs(str, mac_us_re, "_")
        return mask_sep_macs(str, mac_hy_re, "-")
    }
    function mask_vin(str) {
        if (str !~ /[A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9]/) return str    # gate
        gsub(vin_re, "<VIN-REDACTED>", str)
        return str
    }
    # The Wi-Fi driver writes each byte as a signed number: "for peer ffffffde:ffffff9d:3:2f:62:4d"
    function mask_peer(str,    m, b) {
        if (!match(str, /for peer [0-9A-Fa-f]+:[0-9A-Fa-f]+:[0-9A-Fa-f]+:[0-9A-Fa-f]+:[0-9A-Fa-f]+:[0-9A-Fa-f]+/)) return str
        m = substr(str, RSTART + 9, RLENGTH - 9)
        if (m ~ /^[Ff:]+$/) return str
        split(m, b, ":")
        return substr(str, 1, RSTART + 8) b[1] ":" b[2] ":" b[3] ":xx:xx:" b[6] substr(str, RSTART + RLENGTH)
    }
    function mask_macs(str) {
        str = mask_peer(str)
        str = mask_eui64(str)
        str = mask_joined_macs(str)
        if (str ~ /(P2P|Beacon|Probe|Action|EAPOL)/ && str ~ /hexdump\(len=[0-9]+\):/) {
            sub(/hexdump\(len=[0-9]+\):.*$/, "hexdump: <FRAME-HEX-REDACTED>", str)
        }
        if (str ~ /(P2P|hexdump|peer|BSSID|addr)/) {
            str = mask_sep_macs(str, mac_sp_re, " ")
        }
        str = mask_hex12_macs(str)
        str = mask_dec_macs(str)
        gsub(/(wps_uuid|uuid)[[:space:]]*=[[:space:]]*[0-9A-Fa-f-]+/, "uuid=<UUID-REDACTED>", str)
        # iPhoneInfo of iap2bt: the USB identifier of the iPhone is its UDID
        gsub(/usb_transport_identifier[[:space:]]*[:=][[:space:]]*(Some\()?"?[0-9A-Fa-f-]+"?\)?/, "usb_transport_identifier: <UDID-REDACTED>", str)
        gsub(/SerialNumber[[:space:]]*[:=][[:space:]]*[^[:space:],;]+/, "SerialNumber=<SERIAL-REDACTED>", str)
        return str
    }
    function mask_key_val(str, key_re, tag,    out, m, eqp, brp, q1, sq1, head) {
        out = ""
        while (match(str, key_re)) {
            m = substr(str, RSTART, RLENGTH)
            if (index(m, "Some(") > 0) {
                head = substr(m, 1, index(m, "Some(") + 4)
                out = out substr(str, 1, RSTART - 1) head "\"<" tag ">\")"
            } else if ((q1 = index(m, "\"")) > 0) {
                head = substr(m, 1, q1)
                out = out substr(str, 1, RSTART - 1) head "<" tag ">\""
            } else if ((sq1 = index(m, "\047")) > 0) {
                head = substr(m, 1, sq1)
                out = out substr(str, 1, RSTART - 1) head "<" tag ">\047"
            } else if ((brp = index(m, "[")) > 0) {
                head = substr(m, 1, brp)
                out = out substr(str, 1, RSTART - 1) head "<" tag ">]"
            } else if ((eqp = index(m, "=")) > 0 || (eqp = index(m, ":")) > 0) {
                head = substr(m, 1, eqp)
                out = out substr(str, 1, RSTART - 1) head " <" tag ">"
            } else {
                out = out substr(str, 1, RSTART - 1) "<" tag ">"
            }
            str = substr(str, RSTART + RLENGTH)
        }
        return out str
    }
    function mask_nav(str,    val_re, road_k, dest_k, desc_k) {
        if (str !~ /[Rr]oad|[Ss]treet|toward|[Dd]est|[Mm]aneuver|[Dd]esc|instruction|Some\(|MMUS/) return str	# gate
        gsub("after Some\\(" qstr "\\)", "after Some(\"<ROAD-REDACTED>\")", str)
        gsub("road Some\\(" qstr "\\)", "road Some(\"<ROAD-REDACTED>\")", str)
        gsub("destination Some\\(" qstr "\\)", "destination Some(\"<DEST-REDACTED>\")", str)
        if (str ~ /hud: lane set #[0-9]+/) {
            gsub("Some\\(" qstr "\\)$", "Some(\"<DESC-REDACTED>\")", str)
        }
        val_re = "(Some\\(" qstr "\\)|" qstr "|" sqstr "|\\[[^]]*\\])"
        road_k = "([Cc]urrent_?[Rr]oad_?[Nn]ame|[Aa]fter_?[Mm]aneuver_?[Rr]oad_?[Nn]ame|[Nn]ext_?[Rr]oad_?[Nn]ame|[Tt]urn_?[Rr]oad_?[Nn]ame|[Rr]oad_?[Nn]ame|[Ss]treet_?[Nn]ame|road|street|toward)"
        dest_k = "([Dd]estination_?[Nn]ame|[Dd]est_?[Nn]ame|destination|dest)"
        desc_k = "([Mm]aneuver_?[Dd]escription|[Ll]ane_?[Gg]uidance_?[Dd]escription|[Ll]ane_?[Dd]escription|[Tt]urn_?[Dd]escription|[Ss]tep_?[Dd]escription|maneuver_text|instruction|description|desc)"
        str = mask_key_val(str, road_k "[[:space:]]*[:=][[:space:]]*" val_re, "ROAD-REDACTED")
        str = mask_key_val(str, road_k "\\[[^]]+\\]", "ROAD-REDACTED")
        str = mask_key_val(str, dest_k "[[:space:]]*[:=][[:space:]]*" val_re, "DEST-REDACTED")
        str = mask_key_val(str, dest_k "\\[[^]]+\\]", "DEST-REDACTED")
        str = mask_key_val(str, desc_k "[[:space:]]*[:=][[:space:]]*" val_re, "DESC-REDACTED")
        str = mask_key_val(str, desc_k "\\[[^]]+\\]", "DESC-REDACTED")
        str = mask_key_val(str, "([Cc]urrent_?[Rr]oad_?[Nn]ame|[Aa]fter_?[Mm]aneuver_?[Rr]oad_?[Nn]ame|[Rr]oad_?[Nn]ame|[Ss]treet_?[Nn]ame)[[:space:]]*[:=][[:space:]]*[^[:space:]\"\047\\[,;\\r\\n][^,;\\}\\r\\n]*", "ROAD-REDACTED")
        str = mask_key_val(str, "([Dd]estination_?[Nn]ame|[Dd]est_?[Nn]ame)[[:space:]]*[:=][[:space:]]*[^[:space:]\"\047\\[,;\\r\\n][^,;\\}\\r\\n]*", "DEST-REDACTED")
        str = mask_key_val(str, "([Mm]aneuver_?[Dd]escription|[Ll]ane_?[Gg]uidance_?[Dd]escription|[Tt]urn_?[Dd]escription)[[:space:]]*[:=][[:space:]]*[^[:space:]\"\047\\[,;\\r\\n][^\\}\\r\\n]*", "DESC-REDACTED")
        if (str ~ /MMUS.*WRITE Data/ && (str ~ /06 e7/ || str ~ /04 9b/)) {
            sub(/06 e7.*$/, "06 e7 <CANTP-ROAD-REDACTED>", str)
            sub(/04 9b.*$/, "04 9b <CANTP-ROAD-REDACTED>", str)
        }
        return str
    }
    function redact_kv_psk(str,    out, lead, m) {
        out = ""
        while (match(str, /(^|[^A-Za-z0-9_])[Pp][Ss][Kk][[:space:]]*=[[:space:]]*("[^"]*"|[^[:space:];,"]+)/)) {
            m = substr(str, RSTART, RLENGTH)
            lead = substr(m, 1, 1)
            if (lead ~ /[Pp]/) { lead = "" }
            out = out substr(str, 1, RSTART - 1) lead "psk=<PSK-REDACTED>"
            str = substr(str, RSTART + RLENGTH)
        }
        return out str
    }
    {
        line = $0
        for (i = 1; i <= n_sec; i++) {
            if (length(sec[i]) >= 4 && index(line, sec[i]) > 0) {
                line = replace_literal(line, sec[i], "<PSK-REDACTED>")
            }
        }
        # The most common line of iap2bt.log holds only a time, a message id and a size:
        # with no secret in it (above), it needs none of the filters below.
        if (line ~ /^[[:space:]]*\[ *[0-9]+\.[0-9]+\] (tunnel )?iAP2 <- 0x[0-9A-F][0-9A-F][0-9A-F][0-9A-F] \([0-9]+ bytes\)$/) {
            print line
            next
        }
        # Fast-path pure spaced-hex CAN / MCU trace lines (ioniq-canlog.sh) so large multi-thousand-line
        # CAN captures export in <0.1 s on Silvermont Atom instead of running 30+ full-text regex passes per line.
        if (line ~ /^[0-9][0-9]:[0-9][0-9]:[0-9][0-9](\.[0-9]+)?  (RX   0x[0-9A-Fa-f]+ |TX   0x[0-9A-Fa-f]+ |MCU[<>] )[0-9A-Fa-f ]+$/) {
            if (line ~ /  TX   0x0*(6[Ee]7|49[Bb])  /) {
                sub(/  [0-9A-Fa-f][0-9A-Fa-f]( [0-9A-Fa-f][0-9A-Fa-f])*$/, "  <CANTP-ROAD-REDACTED>", line)
            } else if (line ~ /  MCU> .* (06 [Ee]7|04 9[Bb]) /) {
                sub(/06 [Ee]7 .*$/, "06 e7 <CANTP-ROAD-REDACTED>", line)
                sub(/04 9[Bb] .*$/, "04 9b <CANTP-ROAD-REDACTED>", line)
            }
            print line
            next
        }
        for (i = 1; i <= n_ssid; i++) line = replace_literal(line, ssid[i], "<SSID-REDACTED>")
        if (plain(line)) { print line; next }	# gate
        gsub(/wpa_passphrase[[:space:]]*=[[:space:]]*"[^"]*"/, "wpa_passphrase=\"<PSK-REDACTED>\"", line)
        gsub(/wpa_passphrase[[:space:]]*=[[:space:]]*[^[:space:];,"]+/, "wpa_passphrase=<PSK-REDACTED>", line)
        gsub(/passphrase[[:space:]]*=[[:space:]]*"[^"]*"/, "passphrase=\"<PSK-REDACTED>\"", line)
        gsub(/passphrase[[:space:]]*=[[:space:]]*[^[:space:];,"]+/, "passphrase=<PSK-REDACTED>", line)
        gsub(/passphrase[[:space:]]*:[[:space:]]*"[^"]*"/, "passphrase: \"<PSK-REDACTED>\"", line)
        gsub(/password[[:space:]]*=[[:space:]]*"[^"]*"/, "password=\"<PSK-REDACTED>\"", line)
        gsub(/password[[:space:]]*=[[:space:]]*[^[:space:];,"]+/, "password=<PSK-REDACTED>", line)
        gsub(/ap_vendor_elements[[:space:]]*=[[:space:]]*"?[0-9A-Fa-f]+"?/, "ap_vendor_elements=<CARPLAY-IE-REDACTED>", line)
        gsub(/add_ie[[:space:]]+[0-9]+[[:space:]]+00[Aa]040[[:space:]]+[0-9A-Fa-f]+/, "add_ie <CARPLAY-IE-REDACTED>", line)
        line = redact_kv_psk(line)
        gsub(/IQ_PSK=[^[:space:]]+/, "IQ_PSK=<PSK-REDACTED>", line)
        gsub(/ssh-(rsa|ed25519|dss|ecdsa)[[:space:]]+[A-Za-z0-9+\/=]+/, "ssh-key <SSH-KEY-REDACTED>", line)
        gsub(/ chars \047.*\.\.\.\047 from /, " chars from ", line)
        if (line ~ /wifi_connect: /) {
            gsub("ssid=\\[[^]]*\\]", "ssid=[<SSID-REDACTED>]", line)
            gsub(" for \\[[^]]*\\]", " for [<SSID-REDACTED>]", line)
            gsub(" to \\[[^]]*\\]", " to [<SSID-REDACTED>]", line)
        }
        # wpa_cli, iw and wl status lines
        sub(/^ssid=.*/, "ssid=<SSID-REDACTED>", line)
        sub(/^[[:space:]]+ssid .*/, "ssid <SSID-REDACTED>", line)
        sub(/^SSID: .*/, "SSID: <SSID-REDACTED>", line)
        line = mask_hex_dump(line)
        line = mask_macs(line)
        line = mask_nav(line)
        line = mask_vin(line)
        gsub(/ATD[0-9+*#]+/, "ATD<PHONE-REDACTED>", line)
        gsub(/\+CLIP:[[:space:]]*"[^"]*"/, "+CLIP: \"<PHONE-REDACTED>\"", line)
        # the other answers of the phone with a number: call list, second call, own number (it may come after a name)
        while (match(line, /\+(CLCC|CCWA|CNUM|COLP):[^"<]*"[-+*# ()0-9]+"/) || match(line, /\+CNUM:[^<]*"[-+*# ()0-9]+"/)) {
            _ph = substr(line, RSTART, RLENGTH); sub(/"[-+*# ()0-9]+"$/, "\"<PHONE-REDACTED>\"", _ph)
            line = substr(line, 1, RSTART - 1) _ph substr(line, RSTART + RLENGTH)
        }
        print line
    }
    '
}

if [ "${1:-}" = "--redact-stdin" ]; then
    redact_stream
    exit 0
fi
# Collecting keeps both cores busy, often while CarPlay is running: let audio and video go first.
renice -n 15 -p $$ >/dev/null 2>&1 || true

POPUP_ONLY=0
if [ "${1:-}" = "--popup-only" ]; then
    POPUP_ONLY=1
    shift
fi

USB=${1:-}
if [ -z "$USB" ] || [ ! -d "$USB" ]; then
    echo "usage: $0 [--popup-only] <usb_root>" >&2
    exit 1
fi

# Per-file + directory fsync helper: Gen5W_L mounts exFAT sticks via Tuxera texfat.ko, whose
# super_operations::sync_fs (called by `sync`) does not update per-file ValidDataLength or issue
# a USB SCSI SYNCHRONIZE CACHE barrier (`exfat_io_barrier`), leaving large newly written files
# zero-filled if unplugged right after the popup. `fsync(2)` (`exfat_fsync`) commits both.
usb_fsync() {
    sync 2>/dev/null || true
    _fs_bin=""
    for _cand in "$RW_IQ/bin/ioniq-qmlpatch" "${0%/*}/ioniq-qmlpatch" "$USB/ioniqapp/bin/ioniq-qmlpatch"; do
        if [ -x "$_cand" ]; then
            _fs_bin="$_cand"
            break
        elif [ -f "$_cand" ]; then
            cp -f "$_cand" /tmp/.iq-fsync.$$ 2>/dev/null && chmod 755 /tmp/.iq-fsync.$$ 2>/dev/null && _fs_bin="/tmp/.iq-fsync.$$" && break
        fi
    done
    if [ -n "$_fs_bin" ]; then
        "$_fs_bin" --fsync "$@" 2>/dev/null || true
        case "$_fs_bin" in /tmp/.iq-fsync.*) rm -f "$_fs_bin" 2>/dev/null || true ;; esac
    else
        for _p in "$@"; do
            [ -f "$_p" ] && dd if=/dev/null of="$_p" conv=notrunc,fsync >/dev/null 2>&1 || true
        done
    fi
    sync 2>/dev/null || true
}

show_popup() {
    [ "${COLLECT_NO_POPUP:-0}" = "1" ] && return 0
    # Language files sit next to this script, or in the installed app; plain English if neither has them
    _T="IONIQ Tools - Logs Ready"
    _B="Diagnostic report saved to USB (passwords & private info removed). You can unplug the USB stick now."
    SETTINGS_FILE="$RW_IQ/settings.conf"
    for LANG_DIR in "${0%/*}" "$RW_IQ/bin"; do
        if [ -f "$LANG_DIR/ioniq-lang.sh" ] && [ -f "$LANG_DIR/lang_en.txt" ]; then
            . "$LANG_DIR/ioniq-lang.sh"
            _T=$(msg collect_done_title)
            _B=$(msg collect_done_body)
            break
        fi
    done
    if [ -x "$RW_IQ/bin/ioniq-popup.sh" ]; then
        /bin/sh "$RW_IQ/bin/ioniq-popup.sh" "$_T" "$_B" 10000 >/dev/null 2>&1 || true
        return 0
    fi
    command -v dbus-send >/dev/null 2>&1 || return 0
    [ -f /tmp/session_appmgr.env ] && . /tmp/session_appmgr.env 2>/dev/null || true
    [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ] || DBUS_SESSION_BUS_ADDRESS=$(cat /tmp/session_appmgr 2>/dev/null || true)
    if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
        for _sp in $(pidof NotificationManager ApplicationManager AppHomeScreen 2>/dev/null || true); do
            [ -r "/proc/$_sp/environ" ] || continue
            DBUS_SESSION_BUS_ADDRESS=$(tr '\0' '\n' < "/proc/$_sp/environ" 2>/dev/null | sed -n 's/^DBUS_SESSION_BUS_ADDRESS=//p' | head -n 1)
            [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ] && break
        done
    fi
    [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ] || return 0
    export DBUS_SESSION_BUS_ADDRESS
    _MS=10000
    _le() { echo "$(($1 & 255)),$(($1 >> 8 & 255)),$(($1 >> 16 & 255)),$(($1 >> 24 & 255))"; }
    _bytes() { printf %s "$1" | od -An -v -tu1 | tr -s ' \n' ',' | sed 's/^,//; s/,$//'; }
    _p="$(_le 1),$(_le 1),$(_le 0),$(_le 2001),$(_le "$_MS"),$(_le "$(printf %s "$_T" | wc -c)"),$(_le "$(printf %s "$_B" | wc -c)"),$(_le 1),$(_le 0),$(_le 0)"
    _tb=$(_bytes "$_T"); _bb=$(_bytes "$_B")
    [ -n "$_tb" ] && _p="$_p,$_tb"
    [ -n "$_bb" ] && _p="$_p,$_bb"
    dbus-send --session --print-reply --reply-timeout=2000 \
        --dest=com.lge.hkmc.avn.appfunc.NotificationManager \
        /com/lge/hkmc/avn/appfunc/notification \
        com.lge.hkmc.avn.appfunc.appInterface.NotifySystemPopupRequest \
        int32:250 "array:byte:$_p" >/dev/null 2>&1 || true
}

if [ "$POPUP_ONLY" = "1" ]; then
    show_popup
    exit 0
fi

STAGE="/tmp/ioniqcollect.$$"
REPORT_TMP="$USB/.ioniqApp-bugreport.tmp.$$"
ARCHIVE_TMP="$USB/.ioniqApp-logs.tmp.$$"
_job_pids=""
trap 'kill $_job_pids 2>/dev/null; rm -rf "$STAGE" "$REPORT_TMP" "$ARCHIVE_TMP"' EXIT
# A signal must end the script. Cleaning up without exiting would go on with an empty staging
# folder, overwrite a good report with a bare header and still write IONIQAPP-LOGS-READY.txt.
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -p "$STAGE/logs" || exit 1

sha_cmd() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$@" 2>&1
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$@" 2>&1
    else
        ls -la "$@" 2>&1
    fi
}

# How well the car hears the phone, asked once per report (addioCable asks during the drive only with diag-on, as it
# can hold up the stream). bcmdhd has no station dump; a USB adapter has no wl. No address is printed.
phone_signal() {
    echo "-- hotspot: settings and the phone's signal --"
    for _hf in no_vht band_24 ht40 vht80 diag; do [ ! -f "$RW_OM/iap2/$_hf" ] || echo "$_hf is set"; done
    _ph=""
    ! command -v wl >/dev/null 2>&1 || _ph=$(wl -i wlan0 assoclist 2>/dev/null | sed -n 's/^assoclist  *//p' | head -n 1)
    if [ -n "$_ph" ]; then
        echo "phone: $(wl -i wlan0 rssi "$_ph" 2>/dev/null | sed -n 's/^\(-[0-9][0-9]*\).*/\1/p' | head -n 1) dBm"
        wl -i wlan0 sta_info "$_ph" 2>/dev/null |
            grep -iE '^[[:space:]]*(idle|in network|tx (total|ucast|failures|pkts)|rate of last|rx (total|ucast|decrypt)|per antenna rssi)' | head -n 14
    elif command -v iw >/dev/null 2>&1; then
        iw dev wlan0 station dump 2>/dev/null | grep -E '^[[:space:]]*(inactive time|signal|tx (bitrate|retries|failed)|rx bitrate)' | head -n 14
    fi
    # with diag-on addioCable asks right after a dropout; that says more than one value at the end
    grep 'radio: ' "$RW_OM/flight-recorder.log" 2>/dev/null | tail -n 20
    return 0
}

redact_file() {    # <source> <result> [max bytes] [name of the source for the index]
    _src=$1; _dst=$2; _max=${3:-0}
    [ -f "$_src" ] || return 0
    if [ "$_max" -gt 0 ] 2>/dev/null && [ "$(wc -c < "$_src")" -gt "$_max" ]; then
        printf '%s\tend\t%s\n' "${_dst##*/}" "${4:-$_src}" >> "$STAGE/index.tmp"
        # Drop the first line: tail can cut off the label the filter needs.
        tail -c "$_max" "$_src" 2>/dev/null | sed 1d | redact_stream > "$_dst"
    else
        printf '%s\tall\t%s\n' "${_dst##*/}" "${4:-$_src}" >> "$STAGE/index.tmp"
        redact_stream < "$_src" > "$_dst"
    fi
}

# The filter is the slow part and uses one core per file. redact_bg <source> <result> [max bytes]
# runs it in the background and leaves a core to CarPlay; redact_wait must follow before the results are read.
_cpus=$(grep -c '^processor' /proc/cpuinfo 2>/dev/null)
case "$_cpus" in ''|*[!0-9]*) _cpus=2 ;; esac
_jobs_max=$((_cpus - 1)); [ "$_jobs_max" -ge 1 ] || _jobs_max=1; [ "$_jobs_max" -le 3 ] || _jobs_max=3
_jobs_max=${COLLECT_JOBS:-$_jobs_max}
_job_n=0
redact_wait() {
    [ -z "$_job_pids" ] || wait $_job_pids
    _job_pids=""; _job_n=0
}
redact_bg() {
    [ -f "$1" ] || return 0
    [ ! -e "$2" ] || redact_wait    # two sources with one name: the later one wins, as in order
    : > "$2"
    redact_file "$@" &
    _job_pids="$_job_pids $!"; _job_n=$((_job_n + 1))
    if [ "$_job_n" -ge "$_jobs_max" ]; then    # POSIX sh has no `wait -n`: wait for the oldest
        set -- $_job_pids
        wait "$1"; shift
        _job_pids="$*"; _job_n=$((_job_n - 1))
    fi
}

_ver=$(head -n 1 "$RW_IQ/bin/version.txt" 2>/dev/null | tr -cd 'A-Za-z0-9._-' || true)
[ -n "$_ver" ] || _ver="not recorded (not installed, or older than this file)"

# ---- 0. Problems found: known patterns, shown at the top of the report ----------------------
# Names from the logs pass only as letters, digits, dots and underscores.
problems() {
    _bl="$TMP_SRC/ioniqapp-boot.log"; _mounts=${COLLECT_MOUNTS:-/proc/mounts}
    if [ ! -f "$RW_IQ/bin/ioniqappd" ]; then
        echo "- IONIQ Tools is not installed"
    elif [ -f "$RW_IQ/disabled" ]; then
        echo "- IONIQ Tools is switched off (the file $RW_IQ/disabled)"
    else
        [ -s "$_bl" ] || echo "- no boot log: ioniqapp.service did not run since the car was switched on"
        if [ -r "$_mounts" ] && ! grep -q 'QHMI_HomeScreenMain_Advanced\.qml ' "$_mounts"; then
            echo "- the tiles are not on the Home screen: no patched Home file is in place"
        fi
        if command -v pidof >/dev/null 2>&1; then
            for _pn in ioniqappd ioniqtermd; do
                [ ! -f "$RW_IQ/bin/$_pn" ] || pidof "$_pn" >/dev/null 2>&1 || echo "- $_pn is not running"
            done
        fi
        for _pf in ui/IoniqControlApp.qml ui/icon_ioniq_control.png ui/icon_ioniq_terminal.png; do
            [ -s "$RW_IQ/$_pf" ] || echo "- a file is missing: $_pf (install again)"
        done
    fi
    [ ! -s "$_bl" ] || LC_ALL=C awk '
        function name(s) { gsub(/[^A-Za-z0-9._]/, "", s); return s }
        function once(s) { if (!(s in SEEN)) { SEEN[s] = 1; print "- " s } }
        {
            i = index($0, "] "); if (!i || $0 !~ /^\[[0-9][0-9]:[0-9][0-9]:[0-9][0-9]/) next
            m = substr($0, i + 2); split(m, a, " "); th = name(a[2])
            if (m ~ /^SELF-HEAL: boot_attempts=/) once("the Home screen did not stay up in the last boots, or they were very short: this boot has the stock Home screen")
            else if (m ~ /^REFUSED \[/) once(name(a[3]) " (theme " th ") stayed stock: the file of the car is not the one that was patched")
            else if (m ~ /^WARN \[.*QML patch failed/) once("theme " th " stayed stock: its files do not match any that the patch knows")
            else if (m ~ /^ERROR \[.*could not store/) once("the patched files of theme " th " could not be stored (is /rw_data full?)")
            else if (m ~ /^ERROR \[/) once(name(a[3]) " (theme " th ") stayed stock: it could not be put in place")
            else if (m ~ /^ERROR: chsmack/) once("a Smack label could not be set")
            else if (m ~ /^ERROR: could not save/) once("the settings could not be saved (is /rw_data full?)")
        }' "$_bl" 2>/dev/null
    _inst="$USB/IONIQAPP-INSTALL.log"
    if [ -s "$_inst" ]; then
        # only the last install in the file counts
        LC_ALL=C awk '/ERROR: .*(unit untouched|marker intact)/ { e = 1 } / DONE: / { e = 0 } END { if (e) print "- the last install from this stick was refused, see IONIQAPP-INSTALL.log" }' "$_inst" 2>/dev/null
    fi
    _full=$(df -P "$RW_IQ" 2>/dev/null | awk 'NR == 2 { sub(/%/, "", $5); if ($5 + 0 >= 98) print $5 }')
    [ -z "$_full" ] || echo "- the storage of the app is $_full% full"
    [ -f "$RW_OM/iap2/iap2bt" ] || echo "- addioCable is not installed: without it there is no wireless CarPlay or Android Auto"
}
{
    echo "== Problems found =="
    problems > "$STAGE/problems.tmp"
    if [ -s "$STAGE/problems.tmp" ]; then cat "$STAGE/problems.tmp"; else echo "none"; fi
    echo "Only known patterns are searched, so \"none\" does not prove that all is well."
    echo ""
} 2>/dev/null | redact_stream > "$STAGE/00-problems.txt"
rm -f "$STAGE/problems.tmp"

# ---- 1. Build 01-summary.txt ---------------------------------------------------------------
{
    echo "=== IONIQ Tools (ioniqApp) Diagnostic Summary ==="
    echo "Version: $_ver"
    echo "Timestamp: $(date 2>/dev/null || echo unknown)"
    echo "Uptime: $(cat /proc/uptime 2>/dev/null || uptime 2>/dev/null || echo unknown)"
    echo "Kernel: $(uname -a 2>/dev/null || echo unknown)"
    echo ""

    echo "== Firmware & Platform =="
    [ -f "$ETC_DIR/version.txt" ] && { echo "-- $ETC_DIR/version.txt --"; cat "$ETC_DIR/version.txt" 2>/dev/null; }
    for vf in "$APP_DIR"/share/version/* "$APP_DIR"/share/version/MAINCONFIG.json; do
        [ -f "$vf" ] && { echo "-- $vf (head) --"; head -n 30 "$vf" 2>/dev/null; break; }
    done
    [ -f "$APP_DIR/data/vbt/VBTConfig.json" ] && { echo "-- VBTConfig.json --"; cat "$APP_DIR/data/vbt/VBTConfig.json" 2>/dev/null; }
    [ -f /proc/cmdline ] && { echo "-- /proc/cmdline --"; cat /proc/cmdline 2>/dev/null; }
    echo "-- car type codes (micom) --"
    for vp in car_type eco_type lcd_type optNSport; do
        [ -f "/sys/module/micom/parameters/$vp" ] && printf '%s=%s\n' "$vp" "$(cat "/sys/module/micom/parameters/$vp" 2>/dev/null)"
    done
    echo ""

    echo "== Installed ioniqApp Hashes & Layout =="
    for f in \
        "$RW_IQ/bin/ioniqappd" \
        "$RW_IQ/bin/ioniqtermd" \
        "$RW_IQ/bin/ioniq-qmlpatch" \
        "$RW_IQ/bin/ioniq-autoheat" \
        "$RW_IQ/bin/ioniq-carinfo" \
        "$RW_IQ/bin/ioniqapp-ctl.sh" \
        "$RW_IQ/bin/ioniqapp-boot.sh" \
        "$RW_IQ/ui/IoniqControlApp.qml" \
        "$RW_IQ/ui/IoniqTerminalApp.qml"; do
        if [ -f "$f" ]; then
            sha_cmd "$f"
        else
            echo "absent: $f"
        fi
    done
    echo "-- ls $RW_IQ & $RUN_IQ --"
    ls -la "$RW_IQ" "$RW_IQ/bin" "$RW_IQ/ui" "$RW_IQ/qml" "$RW_IQ/qml"/* "$RUN_IQ" "$RUN_IQ/qml" "$RUN_IQ/qml"/* 2>&1 || true
    echo ""

    echo "== QML Stock Hashes & Active Bind-Mounts =="
    for _mf in "$RW_IQ"/qml/*/qml_stock.sha256 "$RW_IQ/qml/qml_stock.sha256"; do
        [ -f "$_mf" ] && { echo "-- $_mf --"; cat "$_mf" 2>/dev/null; }
    done
    echo "-- Live /app/share QML hashes --"
    for qf in \
        "$APP_DIR/share/AppHomeScreen/qml_eco3.0/component/QMenuPageNoDrag.qml" \
        "$APP_DIR/share/AppHomeScreen/qml_eco3.0/HomeScreen/QHMI_HomeScreenMain_Advanced.qml" \
        "$APP_DIR/share/AppHomeScreen/qml_eco3.0/component/QButtonBatteryHomeItemEco3.qml" \
        "$APP_DIR/share/AppStandbyClock/qml_eco3.0/Screen_AppStandbyClock_Confirm_Profile.qml" \
        "$APP_DIR/share/AppStandbyClock/qml_eco3.0/Screen_AppStandbyClock_Confirm.qml" \
        "$APP_DIR/share/Statusbar/qml_eco3.0/main.qml" \
        "$APP_DIR/share/AppOSDManager/qml_eco3.0/mainOSD.qml" \
        "$APP_DIR/share/AppHomeScreen/qml_new2.0/component/QMenuPageNoDrag.qml" \
        "$APP_DIR/share/AppHomeScreen/qml_new2.0/HomeScreen/QHMI_HomeScreenMain_Advanced.qml" \
        "$APP_DIR/share/AppStandbyClock/new_qml/Screen_AppStandbyClock_Confirm_Profile.qml" \
        "$APP_DIR/share/AppStandbyClock/new_qml/Screen_AppStandbyClock_Confirm.qml" \
        "$APP_DIR/share/Statusbar/qml_new2.0/main.qml" \
        "$APP_DIR/share/AppOSDManager/qml_new2.0/mainOSD.qml" \
        "$APP_DIR/share/AppHomeScreen/qml_genesis/component/QMenuPageNoDrag.qml" \
        "$APP_DIR/share/AppHomeScreen/qml_genesis/HomeScreen/QHMI_HomeScreenMain_Advanced.qml" \
        "$APP_DIR/share/AppStandbyClock/qml_genesis/Screen_AppStandbyClock_Confirm_Profile.qml" \
        "$APP_DIR/share/AppStandbyClock/qml_genesis/Screen_AppStandbyClock_Confirm.qml" \
        "$APP_DIR/share/Statusbar/qml_genesis/main.qml" \
        "$APP_DIR/share/AppOSDManager/qml_genesis/mainOSD.qml" \
        "$APP_DIR/share/AssistantWindow/qml/components/QHMI_RingList.qml" \
        "$APP_DIR/share/AssistantWindow/qml/components/QHMI_RingList4G.qml" \
        "$APP_DIR/plugins/ElectricityUseWidget/qml/main_AW.qml" \
        "$APP_DIR/plugins/ElectricityUseWidget/qml/QHMI_PHEVWidget_ScreenMain_AW.qml" \
        "$APP_DIR/plugins/CompassWidget/qml/QHMI_CompassWidget_Main_AW.qml" \
        "$APP_DIR/plugins/ClockWidget/qml/QHMI_ClockWidget_ScreenMain_AW.qml" \
        "$APP_DIR/plugins/PHEVWidget/qml/main_AW.qml"; do
        [ -f "$qf" ] && sha_cmd "$qf" || echo "absent: $qf"
    done
    echo "-- HomeTiles state --"
    _htd="/rw_data/eco-home-tiles"
    if [ -d "$_htd" ]; then
        ls -la "$_htd" 2>&1 || true
        if command -v chsmack >/dev/null 2>&1; then
            chsmack "$_htd" "$_htd"/* 2>&1 || true
        fi
        for _htj in "$_htd"/*.json; do
            [ -f "$_htj" ] || continue
            echo "-- $_htj --"
            cat "$_htj" 2>/dev/null || true
            echo ""
        done
    else
        echo "absent: $_htd"
    fi
    for _htq in "$APP_DIR"/share/AppHomeScreen/qml_*/HomeScreen/QHMI_HomeScreenMain_Advanced.qml; do
        [ -f "$_htq" ] || continue
        echo "-- $_htq (head -n 2) --"
        head -n 2 "$_htq" 2>/dev/null || true
    done
    echo "-- Relevant /proc/mounts --"
    [ -r /proc/mounts ] && grep -E 'AppHomeScreen|AppStandbyClock|Statusbar|AppOSDManager|AssistantWindow|ElectricityUseWidget|CompassWidget|ClockWidget|PHEVWidget|AppNavi|/navi|/app/bin/.*\.mp4|hyundaiENew|ioniqapp|/rw_data|/run' /proc/mounts 2>/dev/null || true
    echo "-- Active Navigation Partition (/update/activeNaviPath) --"
    [ -f /update/activeNaviPath ] && cat /update/activeNaviPath 2>/dev/null || echo "(absent: default /navi/Bin/AppNavi)"
    ls -la /navi/Bin/AppNavi* /navi2/Bin/AppNavi* 2>/dev/null || true
    echo ""

    echo "== IONIQ Tools Feature Configuration =="
    for cf in settings.conf boot_attempts skip_confirm fast_boot auto_projection ota_block no_statusbar no_evpanel evpanel_slot fuelpanel_slot fuelpanel.conf carinfo.state carinfo.reminded vehicle_et vehicle_gui panel.conf starkey_mode wheelkey_mode mapkey_mode navkey_mode mediakey_mode modekey_mode star_toggle swrc_swap tunekey_mode dual_nav tbt_onboard aa_dpi auto_precond auto_precond_min_soc precond_max_min sli_mode faw_off lka_mode hud_mode hud_offset hud_day hud_night autoheat.conf rclimate.conf rclimate_seats rclimate_extend rclimate_log mute_ims_osd ev6_home boot_logo boot_logo_target mock disabled; do
        if [ -f "$RW_IQ/$cf" ]; then
            printf '%s=%s\n' "$cf" "$(tr '\n' ' ' < "$RW_IQ/$cf" 2>/dev/null)"
        fi
    done
    if [ -f "$RW_IQ/bin/ioniq-carinfo.sh" ]; then
        echo "ioniq-carinfo: $(IONIQAPP_BASE="$RW_IQ" /bin/sh "$RW_IQ/bin/ioniq-carinfo.sh" state 2>/dev/null)"
    fi
    # One reading of the car's values on petrol and hybrid cars. The time limit is ours: a silent bus must not hold up the report
    if [ -x "$RW_IQ/bin/ioniq-carinfo" ] && [ "$(tr -d '\r\n ' 2>/dev/null < "$RW_IQ/vehicle_et")" != "8" ]; then
        echo "-- ioniq-carinfo once --"
        IONIQAPP_BASE="$RW_IQ" "$RW_IQ/bin/ioniq-carinfo" once </dev/null > "$STAGE/carinfo.tmp" 2>&1 &
        _cip=$!
        _i=0
        while kill -0 "$_cip" 2>/dev/null && [ "$_i" -lt 15 ]; do sleep 1; _i=$((_i + 1)); done
        kill -9 "$_cip" 2>/dev/null && echo "(stopped after 15 s)"
        wait "$_cip" 2>/dev/null || true
        head -c 4096 "$STAGE/carinfo.tmp" 2>/dev/null
        echo ""
        rm -f "$STAGE/carinfo.tmp"
    fi
    # What the frames behind "Drive data (beta)" say in this car, only when it is switched on. It ends after 3 s.
    if [ -x "$RW_IQ/bin/ioniq-carinfo" ] && grep -q '^DRIVE_DATA=on' "$RW_IQ/settings.conf" 2>/dev/null; then
        echo "-- drive data --"
        _ddw=nofuel
        [ "$(tr -d '\r\n ' 2>/dev/null < "$RW_IQ/vehicle_et")" = 0 ] && _ddw=fuel
        IONIQAPP_BASE="$RW_IQ" "$RW_IQ/bin/ioniq-carinfo" drive-once "$_ddw" </dev/null 2>&1 | head -c 2048
        cat /run/ioniqapp/drive-data 2>/dev/null
        echo ""
    fi
    for ad in "$RW_IQ"/addons/*/addon.conf; do
        [ -f "$ad" ] && echo "add-on: ${ad%/addon.conf}"
    done
    if [ -f "$RW_IQ/custom_boot.mp4" ]; then
        echo "custom_boot.mp4=$(wc -c < "$RW_IQ/custom_boot.mp4" 2>/dev/null | tr -d ' ') bytes"
    fi
    if [ -f "$RW_IQ/wifi_saved.tsv" ]; then
        echo "-- Saved Wi-Fi networks (names and PSKs omitted) --"
        awk -F '\t' '$1 != "" { printf "  network %d: sec=%s has_psk=%s\n", ++n, ($3 != "" ? $3 : "WPA2"), ($2 != "" ? "yes" : "no") }' "$RW_IQ/wifi_saved.tsv" 2>/dev/null || true
    fi
    if [ -d "$RW_OM/iap2" ] || [ -d "$RUN_OM" ]; then
        echo "-- Coexisting CarPlay Ultra / Dock / Corners State --"
        ls -la "$RW_OM/iap2/vs_listen" "$RW_OM/iap2/vs_classic" "$RW_OM/iap2/vs_apps" "$RW_OM/iap2/vs_ultra" "$RW_OM/iap2/vs_cmd" "$RW_OM/iap2/vs_radio" "$RW_OM/iap2/vs_seats" "$RW_OM/iap2/dock.conf" "$RW_OM/iap2/corners.conf" "$RW_OM/iap2/scale.conf" "$RW_OM/iap2/display.conf" \
               "$RUN_OM/cpaac.ultra" "$RUN_OM/cpaac.ultra.backoff" "$RUN_OM/cpaac.ultra.split_force" "$RUN_OM/cpaac.split" "$RUN_OM/cpaac.apps" "$RUN_OM/cpaac.vspi" "$RUN_OM/cpaac.dock" "$RUN_OM/cpaac.corners" "$RUN_OM/cpaac.scale" "$RUN_OM/cpaac.rhd" "$RUN_OM/state" "$RUN_OM/vs-cmd" /tmp/CANService 2>&1 || true
        for _vf in "$RW_OM/iap2/vs_cmd" "$RW_OM/iap2/vs_radio" "$RW_OM/iap2/vs_seats" "$RW_OM/iap2/vs_kept" "$RW_OM/iap2/dock.conf" "$RW_OM/iap2/corners.conf" "$RW_OM/iap2/scale.conf" "$RW_OM/iap2/display.conf" "$RUN_OM/cpaac.corners" "$RUN_OM/cpaac.scale" "$RUN_OM/cpaac.rhd" "$RUN_OM/cpaac.split" "$RUN_OM/state" "$RUN_OM/cpaac.ids" "$RUN_OM/vs-climate"; do
            [ -f "$_vf" ] && printf '%s=%s\n' "$_vf" "$(tr '\n' ' ' < "$_vf" 2>/dev/null)"
        done
    fi
    echo ""

    echo "== Jailbreak & Smack (UNECE=1) State =="
    ls -ld /rw_data/sinon* /rw_data/eris* /rw_data/lan 2>/dev/null | head -n 20 || true
    [ -f /sys/fs/smackfs/enforce ] && echo "smackfs/enforce: $(cat /sys/fs/smackfs/enforce 2>/dev/null)"
    [ -f /sys/fs/smackfs/bringup-switch ] && echo "smackfs/bringup-switch: $(cat /sys/fs/smackfs/bringup-switch 2>/dev/null)"
    if command -v chsmack >/dev/null 2>&1; then
        echo "-- chsmack --"
        chsmack "$RW_IQ" "$RW_IQ"/bin/* "$RW_IQ"/ui/* "$RW_IQ"/qml/* "$RW_IQ"/qml/*/* "$RUN_IQ" "$RUN_IQ"/qml/* "$RUN_IQ"/qml/*/* 2>/dev/null | head -n 90 || true
    fi
    if [ -f "$LOG_DATA/audit/audit.log" ]; then
        echo "-- Recent Smack AVC denials --"
        grep 'lsm=SMACK' "$LOG_DATA/audit/audit.log" 2>/dev/null | tail -n 30 || true
    fi
    echo ""

    echo "== Key Processes & Localhost Listeners =="
    for pdir in /proc/[0-9]*; do
        [ -r "$pdir/comm" ] || continue
        _comm=$(cat "$pdir/comm" 2>/dev/null || true)
        _cmd=$(tr '\0' ' ' < "$pdir/cmdline" 2>/dev/null || true)
        case "$_comm $_cmd" in
            *ioniq*|*AppHomeScreen*|*AppStandbyClock*|*Statusbar*|*ApplicationManager*|*NotificationManager*|*AppDMClient*|*micommanager*|*CANService*|*TestCrypto*|*dropbear*|*wpa_supplicant*|*udhcpc*|*iap2bt*|*iap2vs*|*AppProjection*)
                _pid=${pdir#/proc/}
                _rss=$(awk '/^VmRSS:/{print $2 " " $3}' "$pdir/status" 2>/dev/null || true)
                _smk=$(tr -d '\0\n' < "$pdir/attr/current" 2>/dev/null || true)
                echo "PID=$_pid COMM=$_comm RSS=[${_rss:-?}] SMACK=[${_smk:-?}] CMD=$_cmd"
                ;;
        esac
    done
    echo "-- TCP listeners (:8787=2253, :8788=2254, :2222=08AE) --"
    [ -r /proc/net/tcp ] && grep -iE ':(2253|2254|08AE) ' /proc/net/tcp /proc/net/tcp6 2>/dev/null || true
    echo ""

    echo "== Wi-Fi, Network & SocketCAN =="
    if command -v wpa_cli >/dev/null 2>&1; then
        echo "-- wpa_cli status --"
        if [ -e /var/run/wpa_supplicant/wlan0 ]; then
            wpa_cli -p /var/run/wpa_supplicant -i wlan0 status 2>&1 || true
        elif [ -d /run/iap2bt/usb-wpa ]; then
            _uif=$(ls /run/iap2bt/usb-wpa 2>/dev/null | head -n 1 || true)
            if [ -n "$_uif" ]; then
                wpa_cli -p /run/iap2bt/usb-wpa -i "$_uif" status 2>&1 || true
            else
                wpa_cli -p /run/iap2bt/usb-wpa status 2>&1 || true
            fi
        else
            wpa_cli -p /var/run/wpa_supplicant -i wlan0 status 2>&1 || true
        fi
    fi
    command -v iw >/dev/null 2>&1 && { echo "-- iw dev wlan0 info --"; iw dev wlan0 info 2>&1 || true; }
    command -v wl >/dev/null 2>&1 && { echo "-- wl status/chanspec --"; wl -i wlan0 status 2>&1 || true; wl -i wlan0 chanspec 2>&1 || true; }
    phone_signal
    command -v ip >/dev/null 2>&1 && {
        echo "-- ip addr wlan0 --"; ip addr show dev wlan0 2>&1 || true
        echo "-- ip route --"; ip route show 2>&1 || true
        echo "-- can0 / can1 / can2 (note: micom SPI can0 reports state DOWN even while RXing frames) --"
        ip -s -details link show can0 2>&1 || true
        ip -s -details link show can1 2>&1 || true
        ip -s -details link show can2 2>&1 || true
        [ -r /proc/net/can/stats ] && { echo "-- /proc/net/can/stats --"; cat /proc/net/can/stats 2>&1 || true; }
    }
    if [ -x "$RW_IQ/bin/ioniq-autoheat" ] && [ "${IONIQAPP_MOCK:-0}" != "1" ]; then
        echo "-- Raw SocketCAN 3s ID Inventory (ioniq-autoheat candump 3) --"
        "$RW_IQ/bin/ioniq-autoheat" candump 3 2>&1 || true
    fi
    echo ""

    echo "== Systemd Services =="
    if command -v systemctl >/dev/null 2>&1; then
        for svc in ioniqapp.service om-iap2-boot.service om-hudshim-early.service ApplicationLauncher.service; do
            echo "-- $svc --"
            systemctl is-enabled "$svc" 2>&1 || true
            systemctl is-active "$svc" 2>&1 || true
            systemctl status --no-pager -n 12 "$svc" 2>&1 || true
        done
        echo "-- failed units --"
        systemctl --failed --no-legend 2>&1 | head -n 20 || true
    fi
} | redact_stream > "$STAGE/01-summary.txt"

# ---- 2. Copy & redact individual logs into staging logs/ -----------------------------------
for f in IONIQAPP-INSTALL.log INSTALL.log CONTROL.log SINON.log ERIS.log; do
    redact_bg "$USB/$f" "$STAGE/logs/$f" 204800
done

redact_bg "$TMP_SRC/ioniqapp-boot.log" "$STAGE/logs/ioniqapp-boot.log" 204800
redact_bg "$TMP_SRC/ioniqapp.log" "$STAGE/logs/ioniqapp.log" 262144

if [ -d "$RW_IQ/logs" ]; then
    for lf in "$RW_IQ/logs"/*.log "$RW_IQ/logs"/*.txt; do
        [ -f "$lf" ] || continue
        redact_bg "$lf" "$STAGE/logs/$(basename "$lf")" 204800
    done
    _newest_can=$(ls -t "$RW_IQ/logs/can"/*.txt 2>/dev/null | grep -v -e '-can1\.txt$' -e '/radio-[^/]*$' | head -n 1 || true)
    [ -n "$_newest_can" ] || _newest_can=$(ls -t "$RW_IQ/logs/can"/*.txt 2>/dev/null | head -n 1 || true)
    if [ -n "$_newest_can" ] && [ -f "$_newest_can" ]; then
        redact_bg "$_newest_can" "$STAGE/logs/latest-can-capture-tail.log" 65536
    fi
    # A radio recording of the last days as a whole, with the CAN capture of that time and what the radio app offers:
    # a driver who puts the stick in instead of exporting brings it along too
    _radio=$(ls -t "$RW_IQ/logs/can"/radio-*.txt 2>/dev/null | head -n 1 || true)
    _now=$(date +%s 2>/dev/null || echo 0); _age=0
    [ -z "$_radio" ] || _age=$((_now - $(date -r "$_radio" +%s 2>/dev/null || echo "$_now")))
    if [ -n "$_radio" ] && [ "$_age" -lt 259200 ]; then
        redact_bg "$_radio" "$STAGE/logs/radio-recording.log" 8400000
        [ -n "$_newest_can" ] && redact_bg "$_newest_can" "$STAGE/logs/radio-can.log" 12000000
    else
        _radio=""
    fi
    # Include a recent (< 3 days) full CAN Logger capture + its matching can1 file in the archive
    # when not already packaged as radio-can.log, so users only need to attach ioniqApp-logs.tar.gz.
    if [ -z "$_radio" ] && [ -n "$_newest_can" ] && [ -f "$_newest_can" ]; then
        _can_age=$((_now - $(date -r "$_newest_can" +%s 2>/dev/null || echo "$_now")))
        if [ "$_can_age" -lt 259200 ]; then
            redact_bg "$_newest_can" "$STAGE/logs/latest-can-capture.log" 12000000
            _newest_can1="${_newest_can%.txt}-can1.txt"
            [ -f "$_newest_can1" ] && redact_bg "$_newest_can1" "$STAGE/logs/latest-can-capture-can1.log" 12000000
        fi
    fi
    if [ -n "$_radio" ] || [ -e "$RW_OM/iap2/vs_radio" ]; then
        # Asking the radio takes about a minute and the answer only changes with an update: ask once and keep it
        _rd="$RW_IQ/logs/can/radio-interfaces.cache"
        _rk="# $_ver, $(head -n 1 "$ETC_DIR/version.txt" 2>/dev/null | tr -d '\r\n'), $([ -e "$RW_OM/iap2/vs_radio" ] && echo radio app), ${_radio##*/}"
        if [ "$(head -n 1 "$_rd" 2>/dev/null)" != "$_rk" ]; then
            { echo "$_rk"; sh "${0%/*}/ioniq-radiolog.sh" describe 2>/dev/null; } > "$STAGE/radio-describe.tmp" || true
            # an empty answer (radio not up yet) is not kept
            if [ "$(wc -l < "$STAGE/radio-describe.tmp")" -gt 1 ]; then
                cp "$STAGE/radio-describe.tmp" "$_rd.new" 2>/dev/null && mv -f "$_rd.new" "$_rd" 2>/dev/null || rm -f "$_rd.new" 2>/dev/null
            fi
            _rd="$STAGE/radio-describe.tmp"
        fi
        redact_bg "$_rd" "$STAGE/logs/radio-interfaces.log" 1000000 "ioniq-radiolog.sh describe"
    fi
fi

# Include coexisting addioCable logs when present (many users run both suites together)
redact_bg "$RW_OM/iap2-bridge-boot.log" "$STAGE/logs/iap2-bridge-boot.log" 131072
redact_bg "$RW_OM/iap2bt.log" "$STAGE/logs/iap2bt.log" 196608
redact_bg "$RUN_OM/cpaac.log" "$STAGE/logs/cpaac-run.log" 131072
redact_bg "$RUN_OM/cpaac-ultra.log" "$STAGE/logs/cpaac-ultra.log" 65536
redact_bg "$RUN_OM/iap2vs.log" "$STAGE/logs/iap2vs.log" 131072
redact_bg "$RUN_OM/hud-shim.log" "$STAGE/logs/hud-shim.log" 131072

# ---- 3. Decoded DLT extracts (newest 3 .dlt files) -----------------------------------------
_dlt_files=""
for _dd in "$LOG_DATA/dltlog" "$LOG_DATA/standarddlt"; do
    [ -d "$_dd" ] || continue
    _found=$(ls -t "$_dd"/*.dlt 2>/dev/null | head -n 3 || true)
    if [ -n "$_found" ]; then
        _dlt_files="$_found"
        break
    fi
done
if [ -n "$_dlt_files" ]; then
    if command -v dlt-convert >/dev/null 2>&1; then
        _dlt_raw="$STAGE/dlt-decoded.tmp"
        {
            for _df in $_dlt_files; do
                echo "--- DLT: $_df ---"
                dlt-convert -a "$_df" 2>/dev/null || true
            done
        } > "$_dlt_raw"
        grep -aE 'IONIQAPP|auto-confirm|Confirm_Profile|NotifyConfirmStatus|AppHomeScreen|AppStandbyClock|Statusbar|NotificationManager|AppDMClient|TmsRemoteApp| PRJA | AMGR | AUDI | AUDM | UISH |Qml|qml|dropbear|wlan0|wpa_supplicant|SigNum|segfault|backtrace' \
            "$_dlt_raw" | tail -n 400 > "$STAGE/dlt-ioniqapp-hmi.tmp" || true
        redact_bg "$STAGE/dlt-ioniqapp-hmi.tmp" "$STAGE/logs/dlt-ioniqapp-hmi.log"
        grep -aiE 'NavigationTxMessage|BatteryCondition|WinterMode|setBatteryCondition|Precond|WRITE Data|0x04ed|0x00c7|0x0227|04 ed 08|00 c7 08|02 27 08' \
            "$_dlt_raw" | tail -n 250 > "$STAGE/dlt-can-precond.tmp" || true
        redact_bg "$STAGE/dlt-can-precond.tmp" "$STAGE/logs/dlt-can-precond.log"
        rm -f "$_dlt_raw" 2>/dev/null || true
    elif command -v strings >/dev/null 2>&1; then
        _dlt_raw="$STAGE/dlt-strings.tmp"
        {
            for _df in $_dlt_files; do
                echo "--- DLT (strings): $_df ---"
                strings "$_df" 2>/dev/null || true
            done
        } > "$_dlt_raw"
        grep -E 'IONIQAPP|auto-confirm|Confirm_Profile|NotifyConfirmStatus|AppHomeScreen|AppStandbyClock|Statusbar|AppDMClient|TmsRemoteApp|Qml|segfault' \
            "$_dlt_raw" | tail -n 300 > "$STAGE/dlt-ioniqapp-hmi.tmp" || true
        redact_bg "$STAGE/dlt-ioniqapp-hmi.tmp" "$STAGE/logs/dlt-ioniqapp-hmi.log"
        grep -iE 'NavigationTxMessage|BatteryCondition|WinterMode|setBatteryCondition|Precond|WRITE Data|04 ed 08|00 c7 08|02 27 08' \
            "$_dlt_raw" | tail -n 200 > "$STAGE/dlt-can-precond.tmp" || true
        redact_bg "$STAGE/dlt-can-precond.tmp" "$STAGE/logs/dlt-can-precond.log"
        rm -f "$_dlt_raw" 2>/dev/null || true
    fi
fi

# ---- 4. Kernel & crash summary (safe: uses dmesg, NEVER /dev/kmsg or LayerManagerControl) --
{
    echo "== Backtraces & Ramoops =="
    ls -lt "$LOG_DATA/backtrace" 2>/dev/null | head -n 20 || echo "no $LOG_DATA/backtrace"
    ls -lt "$LOG_DATA/ramoops" 2>/dev/null | head -n 20 || echo "no $LOG_DATA/ramoops"
    _newest_bt=$(ls -t "$LOG_DATA/backtrace"/* 2>/dev/null | head -n 1 || true)
    if [ -n "$_newest_bt" ] && [ -f "$_newest_bt" ]; then
        echo "-- newest backtrace ($_newest_bt, last 8 KB) --"
        tail -c 8192 "$_newest_bt" 2>/dev/null | tr -cd '\11\12\15\40-\176'
        echo ""
    fi
    echo "== dmesg (last 300 lines) =="
    dmesg 2>/dev/null | tail -n 300 || echo "dmesg unavailable"
} | redact_stream > "$STAGE/logs/kernel-and-crashes.log"

redact_wait
rm -f "$STAGE"/dlt-*.tmp "$STAGE/radio-describe.tmp" 2>/dev/null || true

# ---- Index: what each file of the archive is --------------------------------------------------
{
    echo "IONIQ Tools logs"
    echo "Version:  $_ver"
    echo "Firmware: $(head -n 1 "$ETC_DIR/version.txt" 2>/dev/null | tr -d '\r\n')"
    echo "Taken:    $(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null), $(cut -d' ' -f1 /proc/uptime 2>/dev/null) s after power-on"
    echo ""
    echo "Times in the logs: [HH:MM:SS up N] = clock of the car and seconds since power-on. iap2bt.log counts from the start"
    echo "of iap2bt, cpaac*.log from power-on. The clock can be wrong until the car has the time; the seconds are not."
    echo "Private data is masked. \"end\" = only the last part of a long file is here."
    echo ""
    printf '%-40s %9s  %-5s %s\n' FILE BYTES PART SOURCE
    for _if in "$STAGE"/logs/*; do
        [ -f "$_if" ] || continue
        _in=${_if##*/}
        _is=$(IX="$_in" awk -F '\t' '$1 == ENVIRON["IX"] { s = $2 "\t" $3 } END { print s }' "$STAGE/index.tmp" 2>/dev/null)
        [ -n "$_is" ] || _is="-	made for this report"
        printf '%-40s %9s  %-5s %s\n' "$_in" "$(wc -c < "$_if" | tr -d ' ')" "${_is%%	*}" "${_is#*	}"
    done
} | redact_stream > "$STAGE/00-index.txt"
rm -f "$STAGE/index.tmp"

# ---- 5. Assemble single-file ioniqApp-bugreport.txt (capped < 512 KB for GitHub Issues) ----
if [ ! -s "$STAGE/01-summary.txt" ]; then
    echo "collect: nothing was collected (is /tmp full?) - keeping any earlier report" >&2
    exit 1
fi
append_section() {
    _title=$1; _file=$2; _maxbytes=$3
    [ -s "$_file" ] || return 0
    echo ""
    echo "===== $_title ====="
    ( tail -c "$_maxbytes" "$_file" 2>/dev/null || cat "$_file" 2>/dev/null )
    echo ""
}

{
    cat <<'EOF'
================================================================================
  IONIQ Tools (ioniqApp) Diagnostic Bug Report (Privacy-Redacted)
================================================================================
Wi-Fi passwords/PSKs, SSH keys, VINs, phone numbers, and unique device MAC
addresses have been automatically redacted from this report.

Attach THIS file (ioniqApp-bugreport.txt) directly to your GitHub Issue at:
  https://github.com/LocalPaperAI/ioniqApp/issues/new/choose
================================================================================

EOF
    cat "$STAGE/00-problems.txt" 2>/dev/null
    cat "$STAGE/01-summary.txt"
    append_section "IONIQAPP-INSTALL.log" "$STAGE/logs/IONIQAPP-INSTALL.log" 24576
    append_section "ioniqapp-boot.log" "$STAGE/logs/ioniqapp-boot.log" 32768
    append_section "ioniqapp.log (tail)" "$STAGE/logs/ioniqapp.log" 65536
    for _af in ota-block.log precond.log remote-climate.log starkey.log sli.log autoheat.log autoproj.log carplay-taps.log bootlogo.log avatar.log fast-boot.log popup.log can-log.log latest-can-capture-tail.log usb-run.log; do
        append_section "$_af" "$STAGE/logs/$_af" 20480
    done
    append_section "iap2-bridge-boot.log (coexisting CarPlay)" "$STAGE/logs/iap2-bridge-boot.log" 24576
    append_section "iap2bt.log (coexisting CarPlay tail)" "$STAGE/logs/iap2bt.log" 32768
    append_section "cpaac-run.log (coexisting AppProjection shim)" "$STAGE/logs/cpaac-run.log" 24576
    append_section "cpaac-ultra.log (coexisting CarPlay Ultra keepalive)" "$STAGE/logs/cpaac-ultra.log" 16384
    append_section "iap2vs.log (coexisting CarPlay Ultra)" "$STAGE/logs/iap2vs.log" 24576
    append_section "dlt-ioniqapp-hmi.log" "$STAGE/logs/dlt-ioniqapp-hmi.log" 49152
    append_section "dlt-can-precond.log" "$STAGE/logs/dlt-can-precond.log" 24576
    append_section "kernel-and-crashes.log" "$STAGE/logs/kernel-and-crashes.log" 40960
} > "$REPORT_TMP"

# ---- 6. Build ioniqApp-logs.tar.gz & fsync large files to USB NAND before READY ------------
# Both files get their real name only once complete, so an interrupted run never replaces a good report.
if ! tar -czf "$ARCHIVE_TMP" -C "$STAGE" . 2>/dev/null ||
   ! mv -f "$REPORT_TMP" "$USB/ioniqApp-bugreport.txt" ||
   ! mv -f "$ARCHIVE_TMP" "$USB/ioniqApp-logs.tar.gz"; then
    echo "collect: could not write the report to $USB (stick full or removed?)" >&2
    exit 1
fi
usb_fsync "$USB/ioniqApp-bugreport.txt" "$USB/ioniqApp-logs.tar.gz" "$USB"

# ---- 7. Write IONIQAPP-LOGS-READY.txt LAST after fsync -------------------------------------
_fw=$(head -n 1 "$ETC_DIR/version.txt" 2>/dev/null | tr -d '\r\n' || true)
[ -n "$_fw" ] || _fw="unknown"

_unplug="You can safely unplug this USB stick from your car now."
[ "${COLLECT_MORE_FOLLOWS:-0}" = "1" ] && _unplug="Do NOT unplug the stick yet: addioCable is still writing its own report.
Wait for the pop-up in the car, or for LOGS-READY.txt."

cat > "$USB/IONIQAPP-LOGS-READY.txt" <<EOF
IONIQ Tools (ioniqApp) Diagnostic Logs Ready!
=============================================
Timestamp: $(date 2>/dev/null || echo unknown)
Firmware:  $_fw
Version:   $_ver

All Wi-Fi passwords, SSH keys, VINs, phone numbers, and unique device MACs
have been automatically redacted.

HOW TO SHARE YOUR LOGS:
  Drag and drop 'ioniqApp-bugreport.txt' (or 'ioniqApp-logs.tar.gz') into
  your GitHub Issue:
    https://github.com/LocalPaperAI/ioniqApp/issues/new/choose

$_unplug
EOF

usb_fsync "$USB/IONIQAPP-LOGS-READY.txt" "$USB"

# ---- 8. Best-effort native head-unit popup (unless deferred/suppressed by caller) ----------
if [ "${COLLECT_DEFER_POPUP:-0}" != "1" ]; then
    show_popup
fi

exit 0
