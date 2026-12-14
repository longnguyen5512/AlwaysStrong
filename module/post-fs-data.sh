MODPATH="${0%/*}"
. $MODPATH/common_func.sh
# Our settings/state/logs live in one directory (as_store.sh). This is the
# earliest thing the module runs, so it is also where a pre-1.0.5 layout -
# a loose marker file per toggle - gets imported and cleared away.
[ -f "$MODPATH/as_store.sh" ] && . "$MODPATH/as_store.sh" && as_init && as_migrate
# scratch from before the reboot: a download killed mid-flight leaves its work
# directory behind, and nothing else ever cleans it up. The loop pids in state
# belong to processes that died with the last boot, and a line that outlives
# the process it names only makes a log harder to read.
[ -n "$AS_TMP" ] && rm -rf "$AS_TMP"/* 2>/dev/null
command -v st_del >/dev/null 2>&1 && { st_del refresh; st_del ts_loop; st_del teesim_loop; }

# Our PIF zygisk binary is binary-patched at build time to read its dex/config
# from /data/adb/modules/tricky_store (our module dir) instead of the upstream
# hardcoded /data/adb/modules/playintegrityfix. So there is NO separate
# playintegrityfix folder to create here — everything lives under our module.
[ -f "$MODPATH/common_setup.sh" ] && . $MODPATH/common_setup.sh

# --- DenyList: intentionally NOT managed ---------------------------------
# We must never force "Enforce DenyList" on. With Zygisk Next / ReZygisk /
# NeoZygisk (the recommended setup) plus a hider like Shamiko, enforcement is
# meant to stay OFF — the Zygisk implementation does the hiding, and turning
# Magisk's enforcement on can actually break it. A previous version called
# `magisk --denylist enable` here, which flipped a toggle users deliberately
# keep off. Leave the user's DenyList state exactly as they set it.

# --- Security patch level (attestation + Build consistency) ---------------
# Writes /data/adb/tricky_store/security_patch.txt for the TEE attestation and
# pins ro.build.version.security_patch to match the spoofed fingerprint.
[ -f "$MODPATH/sync_patch.sh" ] && sh "$MODPATH/sync_patch.sh" boot 2>/dev/null

# --- Bootloader / verified boot props + build tags/type (single-pass dump) ---
VBMETA_SIZE=""
for p in /dev/block/by-name/vbmeta /dev/block/by-name/vbmeta_a /dev/block/bootdevice/by-name/vbmeta; do
    if [ -e "$p" ]; then
        VBMETA_SIZE=$(blockdev --getsize64 "$p" 2>/dev/null)
        break
    fi
done

_SKIPDEL=0
$SKIPDELPROP && _SKIPDEL=1

resetprop 2>/dev/null | awk -v vbmeta_sz="$VBMETA_SIZE" -v skipdel="$_SKIPDEL" '
BEGIN {
    ex["ro.boot.warranty_bit"]="0"
    ex["ro.vendor.boot.warranty_bit"]="0"
    ex["ro.vendor.warranty_bit"]="0"
    ex["ro.warranty_bit"]="0"
    ex["ro.boot.fmp_config"]="1"
    ex["ro.boot.dp_fw_check"]="1"
    ex["ro.boot.realmebootstate"]="green"
    ex["ro.is_ever_orange"]="0"
    ex["ro.crypto.state"]="encrypted"
    ex["ro.boot.vbmeta.hash_alg"]="sha256"
    ex["ro.boot.vbmeta.avb_version"]="1.0"
    ex["ro.boot.vbmeta.invalidate_on_error"]="yes"
    if (vbmeta_sz != "") ex["ro.boot.vbmeta.size"]=vbmeta_sz
    ex["ro.adb.secure"]="1"
    ex["ro.boot.veritymode.managed"]="yes"
    ex["ro.debuggable"]="0"
    ex["ro.force.debuggable"]="0"
    ex["ro.secure"]="1"

    del_map["ro.boot.verifiedbooterror"]=1
    del_map["ro.boot.verifyerrorpart"]=1
}
/^\[.*\]: \[.*\]$/ {
    i = index($0, "]: [")
    if (i > 1) {
        k = substr($0, 2, i - 2)
        v = substr($0, i + 4, length($0) - i - 4)
        cur[k] = v
        has[k] = 1
        if (k ~ /^ro\.(.*\.)?build\.tags$/ && v != "" && v != "release-keys") print "set|" k "|release-keys"
        if (k ~ /^ro\.(.*\.)?build\.type$/ && v != "" && v != "user") print "set|" k "|user"
    }
}
END {
    for (k in ex) {
        if (has[k] && cur[k] != "" && cur[k] != ex[k]) {
            print "set|" k "|" ex[k]
        }
    }
    if (!skipdel) {
        for (k in del_map) {
            if (has[k] && cur[k] != "") print "del|" k "|"
        }
    }
}
' | while IFS='|' read -r _op _p _v; do
    case "$_op" in
        set) $RESETPROP "$_p" "$_v" 2>/dev/null ;;
        del) resetprop --delete "$_p" 2>/dev/null ;;
    esac
done

# Pin ro.boot.vbmeta.public_key_digest before zygote forks so Build.VBMETA_PUBLIC_KEY_DIGEST
# matches the value TEESimulator-RS sets from boot_key.bin after boot_completed.
if [ -z "$(resetprop ro.boot.vbmeta.public_key_digest 2>/dev/null)" ] && [ -s /data/adb/tricky_store/boot_key.bin ]; then
    _vbk=$(od -An -tx1 /data/adb/tricky_store/boot_key.bin 2>/dev/null | tr -d ' \t\r\n' | tr 'A-F' 'a-f')
    case "$_vbk" in
        *[!0-9a-f]*) : ;;
        *)
            if [ "${#_vbk}" -eq 64 ]; then
                case "$_vbk" in
                    *[!0]*) resetprop -n ro.boot.vbmeta.public_key_digest "$_vbk" 2>/dev/null ;;
                esac
            fi
            ;;
    esac
fi

# Strip custom-ROM build leaks (LineageOS, crDroid, etc.). These props are a
# tell to PI, BUT they are also what Settings → About phone reads to show the
# ROM version. Play Integrity relies on the fingerprint / bootloader / keybox
# and the zygisk's per-process Build.* spoof — NOT on these globally-visible
# props — so deleting them device-wide buys almost no integrity while it breaks
# the ROM-version display (shows "unknown"). Preserve them by default; only
# scrub when the user opts in via the WebUI Advanced tab.
#   Opt-in:  hide_rom_markers=1 in alwaysstrong/config (WebUI Advanced tab)
if as_on hide_rom_markers; then
    # Keep ro.lineage.build.version and ro.lineage.version: the LineageOS OTA
    # Updater reads ro.lineage.build.version (Constants.PROP_BUILD_VERSION) and
    # compares it in isCompatible() / canInstall(), so deleting it blanks the ROM
    # version AND makes every OTA vanish ("no updates" / dead Install button). PI
    # never reads these props (it uses the fingerprint / bootloader / keybox and
    # the per-process Build.* spoof), so hiding them buys no integrity. Only the
    # purely cosmetic markers below, which no updater reads, are scrubbed.
    for PROP in ro.lineage.display.version \
                ro.modversion ro.cm.version \
                ro.crdroid.version ro.crdroid.display.version ro.crdroid.build.version; do
        delprop_if_exist "$PROP" 2>/dev/null || true
    done
fi

# Disable ROM-level spoof engines (PixelPropsUtils / pihooks / entryhooks)
# before GMS starts. Gated by rom_spoof_block in alwaysstrong/config.
if [ -x "$MODPATH/rom_spoof_block.sh" ]; then
    sh "$MODPATH/rom_spoof_block.sh" 2>/dev/null || true
fi
