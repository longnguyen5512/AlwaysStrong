#!/system/bin/sh
# AlwaysStrong — keybox auto-fetch (Specter, Megatron, Evoker).
#
# Sources (configured via keybox_source in alwaysstrong/config or KEYBOX_SOURCE):
#   auto     tries Specter -> Megatron -> Evoker in order until one validates
#   specter  rawbin.dpejoh.com/catalog (non-revoked, non-AOSP; prefers non-softbanned)
#   megatron MeowDump/Integrity-Box archive/Megatron (10x base64 -> hex -> ROT13)
#   evoker   ${KEYBOX_BASE_URL:-http://evoker.qzz.io}/key (base64 XML)
#
# Exit codes:
#   0  keybox updated (new content written)
#   2  no change (already up to date)
#   1  fetch / verify failed (existing keybox preserved)

_ENV_KB_BASE="${KEYBOX_BASE_URL:-}"
BASE_URL="${KEYBOX_BASE_URL:-http://evoker.qzz.io}"
KEY_URL="$BASE_URL/key"
SPECTER_CATALOG_URL="https://rawbin.dpejoh.com/catalog"
SPECTER_KEY_BASE="https://rawbin.dpejoh.com/key"
MEGATRON_URL="https://github.com/MeowDump/Integrity-Box/releases/download/archive/Megatron"
GITHUB_IPS="140.82.112.3 140.82.113.3 140.82.114.3 140.82.115.3"

CONFIG_DIR=/data/adb/tricky_store
TARGET="$CONFIG_DIR/keybox.xml"
MODPATH="${MODPATH:-/data/adb/modules/tricky_store}"

log() { echo "keybox_fetch: $*"; }

# The custom-keybox switch lives in the store, and without it we cannot tell
# whether the user manages keybox.xml themselves - guessing wrong overwrites
# their file, so this fails closed rather than fetching blind.
if [ -f "$MODPATH/as_store.sh" ]; then
    . "$MODPATH/as_store.sh"
else
    log "as_store.sh missing - refusing to touch the keybox."
    exit 1
fi

# Custom-keybox mode: the user manages keybox.xml themselves via the WebUI —
# never fetch or overwrite it. (Defensive; action.sh/service.sh also gate on this.)
if as_on custom_keybox; then
    log "custom keybox active — skipping fetch."
    exit 2
fi

# ---- Resolve tools ----
# No single downloader works on every device: busybox wget's built-in TLS
# stalls mid-stream on CDNs on some devices, while our bundled rustls fetcher
# (asfetch) fails to connect on others. Try each available engine in turn and
# keep the first that returns bytes.
SELF_DIR=$(cd "${0%/*}" 2>/dev/null && pwd)
[ -z "$SELF_DIR" ] && SELF_DIR=/data/adb/modules/tricky_store
case "$(uname -m)" in
    aarch64|arm64)  ABI=arm64-v8a ;;
    armv7*|armv8l)  ABI=armeabi-v7a ;;
    x86_64)         ABI=x86_64 ;;
    i?86)           ABI=x86 ;;
    *)              ABI="" ;;
esac
ASFETCH="$SELF_DIR/bin/$ABI/asfetch"
BB=""
for bb in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /data/adb/ap/bin/busybox \
          /data/adb/modules/busybox-ndk/system/*/busybox "$(command -v busybox 2>/dev/null)"; do
    [ -n "$bb" ] && [ -x "$bb" ] && BB="$bb" && break
done

TO=""
if timeout -k 1 5 true >/dev/null 2>&1; then TO="timeout -k 3"
elif timeout 5 true >/dev/null 2>&1; then TO="timeout"
elif [ -n "$BB" ] && "$BB" timeout -k 1 5 true >/dev/null 2>&1; then TO="$BB timeout -k 3"
elif [ -n "$BB" ] && "$BB" timeout 5 true >/dev/null 2>&1; then TO="$BB timeout"
fi
bounded() { _bs="$1"; shift; if [ -n "$TO" ]; then $TO "$_bs" "$@"; else "$@"; fi; }

run_engine() {
    rm -f "$2"
    case "$1" in
        asfetch) [ -n "$ABI" ] && [ -f "$ASFETCH" ] && { [ -x "$ASFETCH" ] || chmod 0755 "$ASFETCH" 2>/dev/null; } && bounded 90 "$ASFETCH" -T 15 -o "$2" "$3" 2>/dev/null ;;
        bb)      [ -n "$BB" ] && bounded 90 "$BB" wget -q -T 20 -O "$2" "$3" 2>/dev/null ;;
        curl)    command -v curl >/dev/null 2>&1 && bounded 90 curl -fsSL --connect-timeout 15 --speed-limit 1 --speed-time 20 --max-time 85 -o "$2" "$3" 2>/dev/null ;;
        wget)    command -v wget >/dev/null 2>&1 && bounded 90 wget -q -T 20 -O "$2" "$3" 2>/dev/null ;;
    esac
    [ -s "$2" ]
}

# try_fetch OUTFILE URL — try each engine until one returns a non-empty file.
# The engine that last worked is remembered (kb_engine in alwaysstrong/state)
# and tried first, so we don't burn a fetcher's full timeout on every call.
try_fetch() {
    _o="$1"; _u="$2"
    _first=$(st_get kb_engine)
    for _e in "$_first" asfetch bb curl wget; do
        [ -z "$_e" ] && continue
        if run_engine "$_e" "$_o" "$_u"; then
            [ "$_e" != "$_first" ] && st_set kb_engine "$_e"
            return 0
        fi
    done
    return 1
}

try_github_fetch() {
    _o="$1"; _u="$2"
    try_fetch "$_o" "$_u" && return 0
    command -v curl >/dev/null 2>&1 || return 1
    for _ip in $GITHUB_IPS; do
        rm -f "$_o"
        bounded 90 curl -fsSL --connect-timeout 15 --max-time 85 \
            --resolve "github.com:443:$_ip" -o "$_o" "$_u" 2>/dev/null
        [ -s "$_o" ] && return 0
    done
    return 1
}

B64DEC=""
if echo dGVzdA== | base64 -d >/dev/null 2>&1; then
    B64DEC="base64 -d"
else
    for bb in /data/adb/magisk/busybox /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox; do
        if [ -x "$bb" ] && echo dGVzdA== | "$bb" base64 -d >/dev/null 2>&1; then
            B64DEC="$bb base64 -d"; break
        fi
    done
fi
[ -z "$B64DEC" ] && { log "no base64 decoder available."; exit 1; }

XXD=""
if command -v xxd >/dev/null 2>&1 && [ "$(printf '4f4b' | xxd -r -p 2>/dev/null)" = "OK" ]; then
    XXD="xxd"
elif [ -n "$BB" ] && [ "$(printf '4f4b' | "$BB" xxd -r -p 2>/dev/null)" = "OK" ]; then
    XXD="$BB xxd"
fi

SHA256=""
if command -v sha256sum >/dev/null 2>&1; then
    SHA256="sha256sum"
elif command -v shasum >/dev/null 2>&1; then
    SHA256="shasum -a 256"
else
    for bb in /data/adb/magisk/busybox /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox; do
        if [ -x "$bb" ] && echo x | "$bb" sha256sum >/dev/null 2>&1; then
            SHA256="$bb sha256sum"; break
        fi
    done
fi
[ -z "$SHA256" ] && { log "no sha256sum available."; exit 1; }

# Validate decoded XML, strip stray non-XML watermark lines outside
# <PrivateKey>/<Certificate>, and run Level-1 X.509 + chain + Google CRL check.
validate_keybox() {
    [ -s "$TMP/keybox.xml" ] || return 1
    grep -q "<Keybox" "$TMP/keybox.xml" 2>/dev/null || return 1
    grep -Eq "BEGIN CERTIFICATE|<Certificate|<PrivateKey|PRIVATE KEY" "$TMP/keybox.xml" 2>/dev/null || return 1
    awk '
        /<PrivateKey[ >]/ || /<Certificate[ >]/ { in_pem=1 }
        in_pem || /</ || /^[[:space:]]*$/ { print }
        /<\/PrivateKey>/ || /<\/Certificate>/ { in_pem=0 }
    ' "$TMP/keybox.xml" > "$TMP/keybox.clean.xml" 2>/dev/null \
        && [ -s "$TMP/keybox.clean.xml" ] \
        && mv -f "$TMP/keybox.clean.xml" "$TMP/keybox.xml"
    [ -s "$TMP/keybox.xml" ] || return 1

    if [ -f "$SELF_DIR/keybox_validate.sh" ] && [ -f "$SELF_DIR/kbcheck.dex" ]; then
        _vo=$(MODPATH="$MODPATH" sh "$SELF_DIR/keybox_validate.sh" xml "$TMP/keybox.xml" 2>/dev/null)
        _vrc=$?
        if [ "$_vrc" -eq 2 ]; then
            _kget() { printf '%s\n' "$_vo" | sed -n "s/^$1=//p" | head -1; }
            log "keybox failed L1 check (aosp=$(_kget IS_AOSP) sig=$(_kget SIG_OK) expiry=$(_kget EXPIRY_OK) crl=$(_kget CRL_STATUS) rev=$(_kget REVOKED_SERIAL))."
            return 1
        elif [ "$_vrc" -ne 0 ]; then
            log "keybox L1 validator unavailable (rc=$_vrc) — keeping basic XML check."
        fi
    fi
    return 0
}

fetch_specter() {
    rm -f "$TMP/catalog.json" "$TMP/entries.txt" "$TMP/cands.txt" "$TMP/specter.enc" "$TMP/specter.b64" "$TMP/keybox.xml"
    try_fetch "$TMP/catalog.json" "$SPECTER_CATALOG_URL" || { log "specter: catalog download failed."; return 1; }
    sed 's/},{/}\n{/g' "$TMP/catalog.json" > "$TMP/entries.txt"
    {
        awk '/"source":/ && /"revoked":false/ && /"softbanned":false/ && !/"source":"AOSP"/ { print }' "$TMP/entries.txt"
        awk '/"source":/ && /"revoked":false/ && /"softbanned":true/ && !/"source":"AOSP"/ { print }' "$TMP/entries.txt"
    } | head -n 5 > "$TMP/cands.txt"
    [ -s "$TMP/cands.txt" ] || { log "specter: no valid non-revoked entry in catalog."; return 1; }

    while IFS= read -r _entry || [ -n "$_entry" ]; do
        [ -n "$_entry" ] || continue
        _src=$(printf '%s\n' "$_entry" | sed -n 's/.*"source":"\([^"]*\)".*/\1/p')
        _ver=$(printf '%s\n' "$_entry" | sed -n 's/.*"version":"\([^"]*\)".*/\1/p')
        [ -n "$_src" ] && [ -n "$_ver" ] || continue
        rm -f "$TMP/specter.enc" "$TMP/specter.b64" "$TMP/keybox.xml"
        try_fetch "$TMP/specter.enc" "$SPECTER_KEY_BASE/$_src/$_ver" || { log "specter: payload download failed ($_src/$_ver)."; continue; }
        tr '1dgWnocayqxU3r6vA5lCIPYfHmkV08b4tz+KMsp2NQ9LRXihODwSj7BEFJ/ZuGTe' \
           'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/' \
           < "$TMP/specter.enc" > "$TMP/specter.b64" 2>/dev/null || continue
        $B64DEC < "$TMP/specter.b64" > "$TMP/keybox.xml" 2>/dev/null || continue
        if validate_keybox; then
            FETCHED_LABEL="specter-$_src-$_ver.xml"
            return 0
        fi
        log "specter: candidate invalid/revoked ($_src/$_ver), trying next."
    done < "$TMP/cands.txt"
    return 1
}

fetch_megatron() {
    [ -n "$XXD" ] || { log "megatron: no xxd available."; return 1; }
    rm -f "$TMP/mega.0" "$TMP/mega.hex" "$TMP/keybox.xml"
    try_github_fetch "$TMP/mega.0" "$MEGATRON_URL" || { log "megatron: download failed."; return 1; }
    _cur="$TMP/mega.0"
    for _i in 1 2 3 4 5 6 7 8 9 10; do
        _nxt="$TMP/mega.$_i"
        $B64DEC < "$_cur" > "$_nxt" 2>/dev/null || { rm -f "$_cur" "$_nxt"; log "megatron: base64 pass $_i failed."; return 1; }
        rm -f "$_cur"
        _cur="$_nxt"
    done
    "$XXD" -r -p < "$_cur" > "$TMP/mega.hex" 2>/dev/null || { rm -f "$_cur"; log "megatron: hex decode failed."; return 1; }
    rm -f "$_cur"
    tr 'A-Za-z' 'N-ZA-Mn-za-m' < "$TMP/mega.hex" > "$TMP/keybox.xml" 2>/dev/null || { rm -f "$TMP/mega.hex"; return 1; }
    rm -f "$TMP/mega.hex"
    validate_keybox || { log "megatron: decoded payload invalid."; return 1; }
    FETCHED_LABEL="megatron.xml"
    return 0
}

fetch_evoker() {
    [ -n "$BASE_URL" ] || { log "evoker: no KEYBOX_BASE_URL configured."; return 1; }
    rm -f "$TMP/key" "$TMP/keybox.xml"
    try_fetch "$TMP/key" "$KEY_URL" || { log "evoker: download failed ($KEY_URL)."; return 1; }
    $B64DEC < "$TMP/key" > "$TMP/keybox.xml" 2>/dev/null || return 1
    validate_keybox || { log "evoker: decoded payload invalid."; return 1; }
    FETCHED_LABEL="evoker.xml"
    return 0
}

# ---- Fetch ----
mkdir -p "$CONFIG_DIR"
TMP=$(as_tmp "keybox.$$")
mkdir -p "$TMP"
trap 'rm -rf "$TMP"' EXIT INT TERM

if [ -n "$_ENV_KB_BASE" ]; then
    KB_SRC="evoker"
else
    KB_SRC="${KEYBOX_SOURCE:-$(as_get keybox_source auto)}"
fi
case "$KB_SRC" in
    auto|specter|megatron|evoker) : ;;
    *) KB_SRC="auto" ;;
esac

FETCHED_LABEL=""
_ok=0
if [ "$KB_SRC" = "auto" ]; then
    for _src in specter megatron evoker; do
        if "fetch_$_src"; then
            log "fetched keybox from $_src ($FETCHED_LABEL)."
            _ok=1
            break
        fi
    done
else
    if "fetch_$KB_SRC"; then
        log "fetched keybox from $KB_SRC ($FETCHED_LABEL)."
        _ok=1
    fi
fi

[ "$_ok" = "1" ] || { log "keybox fetch failed (source=$KB_SRC)."; exit 1; }

NEW_XML_HASH=$($SHA256 < "$TMP/keybox.xml" | awk '{print tolower($1)}')
DISK_HASH=""
[ -s "$TARGET" ] && DISK_HASH=$($SHA256 < "$TARGET" | awk '{print tolower($1)}')

# ---- Change detection (compare actual on-disk XML, not a side-state) ---
if [ -n "$DISK_HASH" ] && [ "$DISK_HASH" = "$NEW_XML_HASH" ]; then
    [ -n "$FETCHED_LABEL" ] && st_set keybox_name "$FETCHED_LABEL"
    log "already up to date."
    exit 2
fi

# ---- Atomic replace ----
mv -f "$TMP/keybox.xml" "$TARGET" || { log "mv to $TARGET failed."; exit 1; }
chmod 600 "$TARGET"
[ -n "$FETCHED_LABEL" ] && st_set keybox_name "$FETCHED_LABEL"
log "$TARGET updated ($(wc -c < "$TARGET") bytes)."

# Tell the attestation engine the keybox changed. TEESimulator-RS and
# TrickyStoreOSS watch this directory themselves; JingMatrix TEESimulator only
# watches /data/adb/teesim, where our keybox is a symlink into here, and inotify
# never sees a write to a symlink's target — its adapter rewrites config.json so
# the daemon re-reads the keybox. No-op on the other engines. Subshell so the
# adapter's variables don't leak into this script.
_md=$(cd "${0%/*}" 2>/dev/null && pwd)
[ -f "$_md/attest.sh" ] || _md=/data/adb/modules/tricky_store
if [ -f "$_md/attest.sh" ]; then
    ( MODPATH="$_md"; . "$_md/attest.sh" 2>/dev/null
      command -v attest_notify >/dev/null 2>&1 && attest_notify ) >/dev/null 2>&1
fi
exit 0
