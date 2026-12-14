#!/system/bin/sh
# AlwaysStrong — Two-level keybox validation:
#   Level 1 (xml):    Full X.509 chain parse, expiry, signature chain & Google CRL check
#   Level 2 (attest): Real on-device AndroidKeyStore hardware attestation probe
#   full:             Runs both Level 1 + Level 2, saves report, prints KEY=VALUE summary
#
# Usage:
#   keybox_validate.sh xml <path> [--fresh]
#   keybox_validate.sh attest [--fresh]
#   keybox_validate.sh [full] [--fresh]

MODPATH="${MODPATH:-$(cd "${0%/*}" 2>/dev/null && pwd)}"
[ -z "$MODPATH" ] && MODPATH=/data/adb/modules/tricky_store
[ -f "$MODPATH/as_store.sh" ] && . "$MODPATH/as_store.sh"

CRL_URL="https://android.googleapis.com/attestation/status"
CONFIG_DIR=/data/adb/tricky_store
STORE_DIR="$CONFIG_DIR/alwaysstrong"
CRL_FILE="$STORE_DIR/crl.json"
REPORT_FILE="$STORE_DIR/kb_validate.txt"
DEX="$MODPATH/kbcheck.dex"
CRL_TTL=1800   # 30 minutes

CMD="full"
FRESH=0
XML_PATH="$CONFIG_DIR/keybox.xml"

case "${1:-}" in
    xml)
        CMD="xml"
        shift
        [ -n "${1:-}" ] && [ "${1#--}" = "$1" ] && { XML_PATH="$1"; shift; }
        ;;
    attest|full)
        CMD="$1"
        shift
        ;;
esac
for _arg in "$@"; do
    [ "$_arg" = "--fresh" ] && FRESH=1
done

[ -f "$DEX" ] || { echo "ERR=missing_kbcheck_dex"; exit 1; }

# ---- Resolve downloader tools (same engine priority as keybox_fetch/status_fetch) ----
BB=""
for p in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /data/adb/ap/bin/busybox /data/adb/modules/busybox-ndk/system/*/busybox; do
    [ -x "$p" ] && BB="$p" && break
done

case "$(uname -m)" in
    aarch64|arm64)  _ABI=arm64-v8a ;;
    armv7*|armv8l)  _ABI=armeabi-v7a ;;
    x86_64)         _ABI=x86_64 ;;
    i?86)           _ABI=x86 ;;
    *)              _ABI="" ;;
esac
ASFETCH="$MODPATH/bin/$_ABI/asfetch"

TO=""
if timeout -k 1 5 true >/dev/null 2>&1; then TO="timeout -k 3"
elif timeout 5 true >/dev/null 2>&1; then TO="timeout"
elif [ -n "$BB" ] && "$BB" timeout -k 1 5 true >/dev/null 2>&1; then TO="$BB timeout -k 3"
elif [ -n "$BB" ] && "$BB" timeout 5 true >/dev/null 2>&1; then TO="$BB timeout"
fi
bounded() { _bs="$1"; shift; if [ -n "$TO" ]; then $TO "$_bs" "$@"; else "$@"; fi; }

fetch_crl() {
    mkdir -p "$STORE_DIR" 2>/dev/null
    _now=$(date +%s 2>/dev/null || echo 0)
    if [ "$FRESH" -eq 0 ] && [ -s "$CRL_FILE" ]; then
        _mt=""
        if [ -n "$BB" ]; then _mt=$("$BB" stat -c %Y "$CRL_FILE" 2>/dev/null); fi
        [ -z "$_mt" ] && _mt=$(stat -c %Y "$CRL_FILE" 2>/dev/null)
        if [ -n "$_mt" ] && [ "$_now" -gt 0 ] && [ $((_now - _mt)) -lt "$CRL_TTL" ]; then
            return 0
        fi
    fi

    _tmp="${CRL_FILE}.tmp.$$"
    rm -f "$_tmp"
    if [ -n "$_ABI" ] && [ -x "$ASFETCH" ]; then
        bounded 20 "$ASFETCH" -T 10 -o "$_tmp" "$CRL_URL" 2>/dev/null || rm -f "$_tmp"
    fi
    if [ ! -s "$_tmp" ] && [ -n "$BB" ]; then
        bounded 20 "$BB" wget -q -T 12 -O "$_tmp" "$CRL_URL" 2>/dev/null || rm -f "$_tmp"
    fi
    if [ ! -s "$_tmp" ] && command -v curl >/dev/null 2>&1; then
        bounded 20 curl -fsSL --connect-timeout 10 --max-time 18 -o "$_tmp" "$CRL_URL" 2>/dev/null || rm -f "$_tmp"
    fi
    if [ -s "$_tmp" ] && grep -q '"entries"' "$_tmp" 2>/dev/null; then
        mv -f "$_tmp" "$CRL_FILE" 2>/dev/null
        chmod 0644 "$CRL_FILE" 2>/dev/null
        return 0
    fi
    rm -f "$_tmp"
    [ -s "$CRL_FILE" ]
}

STAGE=""
cleanup() {
    [ -n "$STAGE" ] && rm -rf "$STAGE" 2>/dev/null
}
trap cleanup EXIT INT TERM

prepare_stage() {
    STAGE="/data/local/tmp/as_kbcheck.$$"
    mkdir -p "$STAGE" 2>/dev/null || return 1
    chmod 0755 "$STAGE" 2>/dev/null
    cp -f "$DEX" "$STAGE/kbcheck.dex" 2>/dev/null || return 1
    chmod 0644 "$STAGE/kbcheck.dex" 2>/dev/null
    if [ -s "$CRL_FILE" ]; then
        cp -f "$CRL_FILE" "$STAGE/crl.json" 2>/dev/null && chmod 0644 "$STAGE/crl.json" 2>/dev/null
        STAGE_CRL="$STAGE/crl.json"
    else
        STAGE_CRL=""
    fi
    STAGE_DEX="$STAGE/kbcheck.dex"
    return 0
}

find_probe_uid() {
    for _pkg in gr.nikolasspyr.integritycheck com.eltavine.duckdetector com.google.android.gms com.android.vending; do
        _u=$(sed -n "s/^$_pkg \([0-9][0-9]*\) .*/\1/p" /data/system/packages.list 2>/dev/null | head -1)
        case "$_u" in
            [0-9]*) printf '%s %s\n' "$_u" "$_pkg"; return 0 ;;
        esac
    done
    return 1
}

run_xml_check() {
    _p="$1"
    fetch_crl >/dev/null 2>&1 || true
    prepare_stage || { echo "XML_OK=0"; echo "ERR=stage_failed"; return 1; }
    /system/bin/app_process -Djava.class.path="$STAGE_DEX" /system/bin KbCheck verify-xml "$_p" "$STAGE_CRL" 2>/dev/null
}

run_attest_check() {
    fetch_crl >/dev/null 2>&1 || true
    prepare_stage || { echo "ATTEST_OK=0"; echo "ATTEST_ERR=stage_failed"; return 1; }
    _vbmeta=$(getprop ro.boot.vbmeta.digest 2>/dev/null | tr -d ' \t\r\n')
    _pair=$(find_probe_uid)
    _uid="${_pair%% *}"
    _pkg="${_pair#* }"
    if [ -z "$_uid" ]; then
        echo "PROBE_PKG="
        echo "PROBE_UID="
        echo "ATTEST_OK=0"
        echo "ATTEST_ERR=no_probe_app_installed"
        return 2
    fi
    echo "PROBE_PKG=$_pkg"
    echo "PROBE_UID=$_uid"
    su -g "$_uid" "$_uid" -c "/system/bin/app_process -Djava.class.path='$STAGE_DEX' /system/bin KbCheck attest '$STAGE_CRL' '$_vbmeta'" 2>/dev/null
}

case "$CMD" in
    xml)
        run_xml_check "$XML_PATH"
        exit $?
        ;;
    attest)
        run_attest_check
        exit $?
        ;;
    full)
        _xml_out=$(run_xml_check "$XML_PATH")
        _xml_rc=$?
        _att_out=$(run_attest_check)
        _att_rc=$?

        _kget() { printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -1; }
        _xml_ok=$(_kget "$_xml_out" XML_OK)
        _is_aosp=$(_kget "$_xml_out" IS_AOSP)
        _crl_st=$(_kget "$_xml_out" CRL_STATUS)
        _exp_ok=$(_kget "$_xml_out" EXPIRY_OK)
        _sig_ok=$(_kget "$_xml_out" SIG_OK)
        _att_ok=$(_kget "$_att_out" ATTEST_OK)
        _att_crl=$(_kget "$_att_out" ATTEST_CRL_STATUS)
        _att_exp=$(_kget "$_att_out" ATTEST_EXPIRY_OK)
        _sec_lv=$(_kget "$_att_out" SEC_LEVEL)
        _locked=$(_kget "$_att_out" DEVICE_LOCKED)
        _vb_st=$(_kget "$_att_out" VB_STATE)
        _vb_mat=$(_kget "$_att_out" VB_HASH_MATCH)
        _kb_name=$(command -v st_get >/dev/null 2>&1 && st_get keybox_name 2>/dev/null)
        _kb_src=$(command -v as_get >/dev/null 2>&1 && as_get keybox_source auto 2>/dev/null)
        _checked=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)

        _verdict="🟢🟢🟢"
        _reason="OK"
        if [ "$_xml_ok" != "1" ] || [ "$_is_aosp" = "1" ] || [ "$_crl_st" = "REVOKED" ] || [ "$_crl_st" = "SUSPENDED" ] || [ "$_exp_ok" = "0" ] || [ "$_sig_ok" = "0" ]; then
            _verdict="🟢🔴🔴"
            if [ "$_is_aosp" = "1" ]; then _reason="AOSP_KEYBOX"
            elif [ "$_crl_st" = "REVOKED" ] || [ "$_crl_st" = "SUSPENDED" ]; then _reason="CRL_$_crl_st"
            elif [ "$_exp_ok" = "0" ]; then _reason="CERT_EXPIRED"
            elif [ "$_sig_ok" = "0" ]; then _reason="CHAIN_SIG_INVALID"
            else _reason="XML_INVALID"
            fi
        elif [ "$_att_ok" = "1" ] && { [ "$_att_crl" = "REVOKED" ] || [ "$_att_crl" = "SUSPENDED" ] || [ "$_att_exp" = "0" ]; }; then
            _verdict="🟢🔴🔴"
            [ "$_att_exp" = "0" ] && _reason="ATTEST_CERT_EXPIRED" || _reason="ATTEST_CRL_$_att_crl"
        elif [ "$_att_ok" = "1" ] && { [ "$_locked" != "true" ] || [ "$_vb_st" != "Verified" ] || [ "$_vb_mat" != "1" ] || [ "$_sec_lv" = "Software" ]; }; then
            _verdict="🟢🟢🔴"
            if [ "$_sec_lv" = "Software" ]; then _reason="SW_ATTESTATION"
            elif [ "$_locked" != "true" ]; then _reason="BOOTLOADER_UNLOCKED"
            elif [ "$_vb_st" != "Verified" ]; then _reason="VB_STATE_$_vb_st"
            else _reason="VB_HASH_MISMATCH"
            fi
        fi

        _full="$_xml_out
$_att_out
KEYBOX_NAME=$_kb_name
KEYBOX_SOURCE=$_kb_src
VERDICT_EMOJI=$_verdict
VERDICT_REASON=$_reason
CHECKED_AT=$_checked"

        mkdir -p "$STORE_DIR" 2>/dev/null
        printf '%s\n' "$_full" > "$REPORT_FILE.tmp" 2>/dev/null && mv -f "$REPORT_FILE.tmp" "$REPORT_FILE" 2>/dev/null
        printf '%s\n' "$_full"
        [ "$_verdict" = "🟢🟢🟢" ] && exit 0 || exit 2
        ;;
esac

