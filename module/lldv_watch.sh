#!/system/bin/sh
# lldv_watch.sh - keeps a Dolby Vision VSVDB present in the Fire TV Cube 3's view of the connected display.
#
# State based, not event based: hpd_state does not change on a standby wake (the kernel re-reads the EDID with
# HPD still high), so every POLL seconds this checks whether the sink currently reports Dolby Vision and, if not,
# injects the VSVDB. Real DV displays are left alone. The settings (lldv.conf, /data/adb/lldv.conf) are re-read on
# every pass, so a change made with the `lldv` command is applied within seconds, without a reboot.
#
# SAFETY - the kernel's edid_store() (hdmi_tx_main.c) always returns 16 whatever the write length, so a command
# longer or shorter than 16 bytes makes the shell resend the remainder as NEW commands; after a few dozen such
# writes the Cube panicked in edid_store/kstrdup (captures/pstore_dmesg.txt). Every write to the edid node here is
# therefore EXACTLY 16 bytes with no newline, and the files live at fixed short paths on the /dev tmpfs:
#     save bin /dev/ed     live EDID -> /dev/ed
#     load /dev/lldv_p     load the patched EDID
#     load /dev/lldv_o     load the original EDID again (restore)
#
# Usage: sh lldv_watch.sh [--once]      (--once = a single check/inject pass, no loop; used by the dev tests)

MODDIR=${MODDIR:-${0%/*}}
E=/sys/class/amhdmitx/amhdmitx0
LOG=${LLDV_LOG:-/data/local/tmp/lldv.log}
PIDF=/dev/lldv_watch.pid

SAVED=/dev/ed
PATCHED=/dev/lldv_p
ORIG=/dev/lldv_o
HDR_IF_FILE=${LLDV_HDR_IF_FILE:-/dev/lldv_hdr_if}
CMD_SAVE='save bin /dev/ed'
CMD_LOAD_PATCHED='load /dev/lldv_p'
CMD_LOAD_ORIG='load /dev/lldv_o'

. "$MODDIR/lldv_edid.sh"
. "$MODDIR/lldv_lum.sh"
. "$MODDIR/lldv_gamut.sh"
. "$MODDIR/lldv_guard.sh"

log() {
    echo "$(date '+%m-%d %H:%M:%S') $*" >> "$LOG"
    if [ "$(wc -c < "$LOG")" -gt 102400 ]; then
        tail -n 200 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
    fi
}

# (Re)reads the settings and computes VSVDB_EFF; logs setting problems once per distinct problem.
# VSVDB_EFF is cached: it only changes when VSVDB/PRIMARIES/MAXLUM change, so lldv_effective
# (which spawns subshells for primaries/maxlum) runs once per settings change, not every poll.
_CFG_KEY=""
reload_cfg() {
    . "$MODDIR/lldv_cfg.sh"
    _key="${VSVDB}|${PRIMARIES}|${MAXLUM}|${HDR_INFOFRAME}|${VSVDB_MODE}"
    if [ "$_key" != "$_CFG_KEY" ]; then
        lldv_effective
        _CFG_KEY="$_key"
    fi
    _msg="$LLDV_CFG_WARN$CFG_ERRORS"
    if [ "$_msg" != "$LAST_CFG_MSG" ]; then
        LAST_CFG_MSG=$_msg
        [ -n "$_msg" ] && log "WARN settings:$_msg"
    fi
}

# Writes one command to the kernel's edid node. Refuses anything that is not exactly 16 bytes.
edid_cmd() {
    if [ "${#1}" -ne 16 ]; then
        log "BUG refusing edid command of ${#1} bytes: $1"
        return 1
    fi
    printf '%s' "$1" > "$E/edid"
}

# Value of a sysfs node with CR/LF/space stripped. Built from shell builtins only (read, set, printf): no cat,
# tr or head to start on every poll. Some nodes end in CRLF (hpd_state does not, hdr_priority_mode does), and
# read -r keeps the CR, so it is cut off with a CR held in a variable set once (a fork here would defeat the point).
# The braces matter: a failing "read < file" redirect reports its error before a trailing 2>/dev/null applies.
_CR=$(printf '\r')
rd() {
    _v=""
    { read -r _v < "$1"; } 2>/dev/null || true
    _v=${_v%"$_CR"}
    set -- $_v
    _v=$1
    printf '%s\n' "$_v"
}

# 0 when the sink reports Dolby Vision (real or injected). dv_cap2 is the unmasked copy of dv_cap.
# Only its first line is needed (read -r, not head -1).
sink_has_dv() {
    _l=""
    { read -r _l < "$E/dv_cap2"; } 2>/dev/null || true
    case "$_l" in
        "" | *"don't support"*) return 1 ;;
    esac
    return 0
}

# The VSVDB (lowercase hex) the kernel currently reports, empty if none
vsvdb_now() {
    _vl=$(grep -m1 'VSVDB:' "$E/dv_cap2" 2>/dev/null)
    _vl=${_vl#*VSVDB: }
    case "$_vl" in *VSVDB*) _vl= ;; esac
    _vl=${_vl%"$_CR"}
    set -- $_vl
    _vl=$1
    printf '%s\n' "$_vl"
}

# md5 of the EDID the kernel currently holds
edid_sig() {
    _m=$(cat "$E/rawedid" 2>/dev/null | md5sum)
    echo "${_m%% *}"
}

# 0 when the kernel holds a plausible EDID (starts with the 8-byte header, at least two blocks)
have_edid() {
    _r=$(cat "$E/rawedid" 2>/dev/null | tr -d '\r\n ')
    [ "${#_r}" -ge 512 ] && [ "${_r:0:16}" = "00ffffffffffff00" ]
}

# Android only re-reads the display capabilities on a plug event (fake_plug keeps the loaded EDID).
# When HDR_INFOFRAME=1, we hold AVMUTE via mask1 (`r1`) and lock bist_lock=1 across the fake_plug mode switch,
# load the 31-byte HDR10 DRM InfoFrame into Bank 6, and only then release AVMUTE (`r-1`) so the AVR/projector
# sees the HDR10 DRM InfoFrame from the very first unmuted frame of the new 422,12bit LLDV mode.
plug_cycle() {
    if [ "${HDR_INFOFRAME:-0}" = "1" ]; then
        _dbg=${LLDV_DEBUG_NODE:-$E/debug}
        [ -e "$E/avmute" ] && echo r1 > "$E/avmute"
        if [ -e "$_dbg" ]; then
            echo bistline > "$_dbg"
            [ -e /sys/class/display/bist ] && echo 0 > /sys/class/display/bist
        fi
        echo 0 > "$E/fake_plug"
        sleep 2
        echo 1 > "$E/fake_plug"
        sleep 2
        hdr_if_write_payload
        if [ -e "$E/avmute" ]; then
            echo r-1 > "$E/avmute"
            echo -1 > "$E/avmute"
        fi
    else
        echo 0 > "$E/fake_plug"
        sleep 2
        echo 1 > "$E/fake_plug"
    fi
}

# Switches the HDMI TX InfoFrame state from Dolby Vision VSIF (Bank 8) to CTA-861.3 HDR10 (SMPTE ST 2084 PQ)
# DRM InfoFrame (Bank 6) + BT.2020 AVI InfoFrame.
# Never read /sys/kernel/debug/amhdmitx/hdmi_reg on a live box.
hdr_if_write_payload() {
    _cfg=${LLDV_CONFIG_NODE:-$E/config}
    _dbg=${LLDV_DEBUG_NODE:-$E/debug}
    [ -e "$_cfg" ] || return 1
    if [ -e "$_dbg" ]; then
        echo bistline > "$_dbg"
        [ -e /sys/class/display/bist ] && echo 0 > /sys/class/display/bist
    fi
    echo hdr > "$_cfg"
    if [ -e "$_dbg" ]; then
        echo "wh6bf 6" > "$_dbg"
        echo "wh6c0 87" > "$_dbg"
        echo "wh6c1 01" > "$_dbg"
        echo "wh6c2 1a" > "$_dbg"
        echo "wh6c3 0e" > "$_dbg"
        echo "wh6c4 02" > "$_dbg"
        echo "wh6c5 00" > "$_dbg"
        echo "wh6c6 48" > "$_dbg"
        echo "wh6c7 8a" > "$_dbg"
        echo "wh6c8 08" > "$_dbg"
        echo "wh6c9 39" > "$_dbg"
        echo "wh6ca 34" > "$_dbg"
        echo "wh6cb 21" > "$_dbg"
        echo "wh6cc aa" > "$_dbg"
        echo "wh6cd 9b" > "$_dbg"
        echo "wh6ce 96" > "$_dbg"
        echo "wh6cf 19" > "$_dbg"
        echo "wh6d0 fc" > "$_dbg"
        echo "wh6d1 08" > "$_dbg"
        echo "wh6d2 13" > "$_dbg"
        echo "wh6d3 3d" > "$_dbg"
        echo "wh6d4 42" > "$_dbg"
        echo "wh6d5 40" > "$_dbg"
        echo "wh6d6 e8" > "$_dbg"
        echo "wh6d7 03" > "$_dbg"
        echo "wh6d8 31" > "$_dbg"
        echo "wh6d9 00" > "$_dbg"
        echo "wh6da 00" > "$_dbg"
        echo "wh6db 00" > "$_dbg"
        echo "wh6dc 00" > "$_dbg"
        echo "wh6dd 00" > "$_dbg"
        echo "wh6de 00" > "$_dbg"
        echo "wh6df e0" > "$_dbg"
        [ -e /sys/class/display/bist ] && echo 0 > /sys/class/display/bist
    fi
    echo 1 > "$HDR_IF_FILE"
    log "HDR10 InfoFrame enabled (SMPTE ST 2084 PQ)"
    return 0
}

hdr_if_enable() {
    plug_cycle
}

hdr_if_disable() {
    _cfg=${LLDV_CONFIG_NODE:-$E/config}
    _dbg=${LLDV_DEBUG_NODE:-$E/debug}
    [ -e "$_dbg" ] && echo bistoff > "$_dbg"
    if [ -e "$_cfg" ]; then
        if [ "$1" = "SDR" ]; then
            echo sdr > "$_cfg"
        else
            echo vsif41 > "$_cfg"
            sleep 2
            if [ -e "$_dbg" ]; then
                echo "wh6bf 0" > "$_dbg"
                echo "wh6c3 92" > "$_dbg"
                echo "wh6c5 e8" > "$_dbg"
                echo "wh6c6 64" > "$_dbg"
                echo "wh6df e0" > "$_dbg"
                echo "wh6bf 8" > "$_dbg"
                echo "wh6c3 4a" > "$_dbg"
                echo "wh6c7 03" > "$_dbg"
                echo "wh6df e0" > "$_dbg"
            fi
        fi
    fi
    rm -f "$HDR_IF_FILE"
    log "HDR10 InfoFrame disabled"
}

sync_hdr_infoframe() {
    [ "${HDR_INFOFRAME:-0}" = "1" ] || [ -f "$HDR_IF_FILE" ] || return 0
    _hst=$(rd "$E/hdmi_hdr_status")
    if [ "${HDR_INFOFRAME:-0}" = "1" ]; then
        if [ "$_hst" = "DolbyVision-Lowlatency" ]; then
            hdr_if_enable
        elif [ "$_hst" = "SDR" ] && [ -f "$HDR_IF_FILE" ]; then
            # Transient SDR during HPD / projector power-cycle: keep bist_lock=1 and do not send `echo sdr > config`;
            # just clear the marker so hdr_if_enable runs as soon as LLDV is ready.
            rm -f "$HDR_IF_FILE"
        fi
    else
        if [ -f "$HDR_IF_FILE" ]; then
            hdr_if_disable "$_hst"
        fi
    fi
}

# Patches the EDID file $1 with VSVDB_EFF, loads it, checks the kernel now reports DV, cycles the plug.
# $2 = what happened, for the log. On failure the display's original EDID is loaded again.
do_inject() {
    rm -f "$PATCHED"
    if [ "$INJ_REPLACE" = "1" ]; then
        _res=$(lldv_replace_edid "$1" "$PATCHED" "$VSVDB_EFF")
    else
        _res=$(lldv_patch_edid "$1" "$PATCHED" "$VSVDB_EFF")
    fi
    case "$_res" in
        OK) ;;
        PRESENT)
            log "EDID already contains a Dolby VSVDB but dv_cap2 does not report it; leaving it alone"
            return 1
            ;;
        *)
            log "ERROR cannot patch EDID: $_res"
            return 1
            ;;
    esac

    if [ "${HDR_INFOFRAME:-0}" = "1" ]; then
        _dbg=${LLDV_DEBUG_NODE:-$E/debug}
        [ -e "$E/avmute" ] && echo r1 > "$E/avmute"
        if [ -e "$_dbg" ]; then
            echo bistline > "$_dbg"
            [ -e /sys/class/display/bist ] && echo 0 > /sys/class/display/bist
        fi
    fi

    if ! edid_cmd "$CMD_LOAD_PATCHED"; then
        if [ "${HDR_INFOFRAME:-0}" = "1" ] && [ -e "$E/avmute" ]; then
            echo r-1 > "$E/avmute"
            echo -1 > "$E/avmute"
        fi
        return 1
    fi
    sleep 2
    # Give the kernel a few more seconds to re-parse the EDID and report DV.
    # Some sinks take longer than 2 s; retrying the check avoids a spurious
    # restore of the original EDID. We only re-read dv_cap2 (read-only sysfs);
    # we do not write to the edid node again.
    _tries=0
    while [ "$_tries" -lt 2 ]; do
        if sink_has_dv && { [ "$INJ_REPLACE" != "1" ] || [ "$(vsvdb_now)" = "$VSVDB_EFF" ]; }; then
            rm -f "$HDR_IF_FILE"
            LAST_HDR_IF_KEY=""
            plug_cycle
            INJECTED=$VSVDB_EFF
            log "$2 Dolby VSVDB $VSVDB_EFF (EDID now $(wc -c < "$PATCHED") bytes, kernel reports $(vsvdb_now)) and cycled fake_plug"
            return 0
        fi
        _tries=$((_tries + 1))
        [ "$_tries" -lt 2 ] && sleep 2
    done
    if [ "${HDR_INFOFRAME:-0}" = "1" ] && [ -e "$E/avmute" ]; then
        echo r-1 > "$E/avmute"
        echo -1 > "$E/avmute"
    fi
    log "WARN loaded EDID but the kernel still reports no DV; keeping patched EDID loaded"
    return 1

    plug_cycle
    INJECTED=$VSVDB_EFF
    log "$2 Dolby VSVDB $VSVDB_EFF (EDID now $(wc -c < "$PATCHED") bytes, kernel reports $(vsvdb_now)) and cycled fake_plug"
    return 0
}

# The display reported no DV: save its EDID (kept as the original) and inject
inject_new() {
    # dump_edid_data() opens with O_CREAT but no O_TRUNC, so a stale longer file would leave trailing bytes
    rm -f "$SAVED" "$ORIG"
    edid_cmd "$CMD_SAVE" || return 1
    sleep 1
    if [ ! -s "$SAVED" ]; then
        log "ERROR save of the live EDID failed"
        return 1
    fi
    cp "$SAVED" "$ORIG"
    INJ_REPLACE=0
    do_inject "$SAVED" injected
}

# VSVDB_MODE=replace on a display that reports its own Dolby VSVDB: save its EDID (kept as the original) and
# overwrite that 12-byte block in place. lldv_replace_edid refuses anything but exactly one 12-byte block.
inject_replace() {
    rm -f "$SAVED" "$ORIG"
    edid_cmd "$CMD_SAVE" || return 1
    sleep 1
    if [ ! -s "$SAVED" ]; then
        log "ERROR save of the live EDID failed"
        return 1
    fi
    cp "$SAVED" "$ORIG"
    INJ_REPLACE=1
    do_inject "$SAVED" replaced || { INJ_REPLACE=0; return 1; }
}

# Settings changed while our own block is active: patch the saved original with the new block
inject_changed() {
    if [ ! -s "$ORIG" ]; then
        log "ERROR no saved original EDID, cannot apply the new settings until the next hotplug"
        return 1
    fi
    do_inject "$ORIG" "settings changed, re-injected"
}

# One check. Returns 0 when it injected, 1 otherwise.
check_once() {
    reload_cfg
    [ "$(rd "$E/hpd_state")" = "1" ] || return 1
    # hdr_priority_mode != 0 deliberately hides DV (dv_cap and dv_cap2); respect it
    [ "$(rd "$E/hdr_priority_mode")" = "0" ] || return 1
    sync_hdr_infoframe

    if sink_has_dv; then
        # Opt-in VSVDB_MODE=replace: the display's own block (not ours, not already the wanted one) is overwritten.
        # Same safety as an injection: settle first, one attempt per EDID+settings, hold-off afterwards.
        if [ "$VSVDB_MODE" = "replace" ]; then
            _vn=$(vsvdb_now)
            if [ -n "$_vn" ] && [ "$_vn" != "$VSVDB_EFF" ] && [ "$_vn" != "$INJECTED" ] && have_edid; then
                _sig=$(edid_sig)
                if [ "$_sig|$VSVDB_EFF" != "$LAST_FAIL" ]; then
                    sleep "$SETTLE"
                    [ "$(rd "$E/hpd_state")" = "1" ] || return 1
                    [ "$(edid_sig)" = "$_sig" ] || return 1
                    log "display reports its own Dolby VSVDB $_vn (edid $_sig), replacing"
                    if inject_replace; then
                        LAST_FAIL=""
                    else
                        LAST_FAIL="$_sig|$VSVDB_EFF"
                    fi
                    sleep "$HOLDOFF"
                    sync_hdr_infoframe
                    [ "$LAST_FAIL" = "" ]
                    return
                fi
            fi
        fi
        # Only ever touch a DV block that we injected ourselves (reported VSVDB == what we injected), and
        # only once per distinct settings value.
        if [ -n "$INJECTED" ] && [ "$VSVDB_EFF" != "$INJECTED" ] && [ "$(vsvdb_now)" = "$INJECTED" ] &&
           [ "$VSVDB_EFF" != "$LAST_CHANGE_FAIL" ]; then
            log "settings changed: injected $INJECTED -> wanted $VSVDB_EFF"
            if inject_changed; then
                LAST_CHANGE_FAIL=""
            else
                LAST_CHANGE_FAIL=$VSVDB_EFF
            fi
            sleep "$HOLDOFF"
        fi
        sync_hdr_infoframe
        return 1
    fi
    have_edid || return 1

    _sig=$(edid_sig)
    # one attempt per EDID and settings: if injecting failed for this exact case, do not hammer the kernel again
    [ "$_sig|$VSVDB_EFF" = "$LAST_FAIL" ] && return 1
    # let a hotplug / EDID re-read finish before touching the edid node
    sleep "$SETTLE"
    [ "$(rd "$E/hpd_state")" = "1" ] || return 1
    [ "$(edid_sig)" = "$_sig" ] || return 1
    sink_has_dv && return 1

    log "sink reports no Dolby Vision (edid $_sig)"
    if inject_new; then
        LAST_FAIL=""
        LAST_CHANGE_FAIL=""
    else
        LAST_FAIL="$_sig|$VSVDB_EFF"
    fi
    # hold off before the next attempt whatever happened, so a misbehaving sink cannot cause a tight loop
    sleep "$HOLDOFF"
    [ "${HDR_INFOFRAME:-0}" = "1" ] && [ "$LAST_FAIL" = "" ] && hdr_if_write_payload
    sync_hdr_infoframe
    [ "$LAST_FAIL" = "" ]
}

# The boot-loop guard state is cleared once the Cube has been up for 5 minutes
guard_clear_if_stable() {
    [ "$GUARD_CLEARED" = "1" ] && return 0
    read _up _ < /proc/uptime
    _up=${_up%.*}
    case "$_up" in "" | *[!0-9]*) return 0 ;; esac
    if [ "$_up" -ge 300 ]; then
        rm -f "$LLDV_GUARD_STATE"
        GUARD_CLEARED=1
        log "boot guard: stable for 5 minutes, counter cleared"
    fi
}

LAST_FAIL=""
LAST_CHANGE_FAIL=""
LAST_CFG_MSG=""
LAST_HDR_IF_KEY=""
INJECTED=""
INJ_REPLACE=0
GUARD_CLEARED=0

if [ "$1" = "--once" ]; then
    check_once
    exit $?
fi

if [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF")" 2>/dev/null; then
    exit 0
fi
echo $$ > "$PIDF"

reload_cfg
log "watcher started (pid $$, poll ${POLL}s, settle ${SETTLE}s, holdoff ${HOLDOFF}s, base vsvdb $VSVDB, primaries ${PRIMARIES:-base}, maxlum ${MAXLUM:-unset}, effective vsvdb $VSVDB_EFF)"
while true; do
    check_once
    guard_clear_if_stable
    sleep "$POLL"
done
