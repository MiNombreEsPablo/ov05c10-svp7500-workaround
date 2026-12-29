#!/bin/bash
# camera-watchdog.sh — recover from a bridge timeout after a good startup.
#
# Seen 2026-12-29: camera-fw-workaround succeeded, but when an app opened the
# camera minutes later the SVP7500 timed out ("Error reading reg ...: -110")
# and there was no picture. The bridge was still on the USB bus, and repeating
# the power-cycle (restarting the workaround and the relay) brought it back.
#
# This follows the kernel log and does that restart automatically. It does NOT:
#   - react to errors from before the last successful power-cycle (-110 is
#     routine during boot, and camera-sensor-retry deals with it);
#   - act once the bridge has dropped off USB (-71 / disconnect): only a reboot
#     helps then, and touching the stack can oops the kernel;
#   - retry forever: after MAX_RECOVERIES within WINDOW seconds it stops.
# Exit 0 = done for this boot; non-zero = systemd restarts it.
set -u

WORKAROUND=camera-fw-workaround.service
STATE_DIR=${CAMERA_RUN_DIR:-/run/camera-fw-workaround}
STATE=$STATE_DIR/recoveries        # one unix timestamp per recovery
MAX_RECOVERIES=3
WINDOW=3600
SETTLE=${CAMERA_WATCHDOG_SETTLE:-3}    # let a USB disconnect reach the log

TIMEOUT_RE='ov05c10 .*Error (reading|writing) reg 0x[0-9a-f]+: -110'

log() { echo "camera-watchdog: $*"; }

# ready_since: unix time of the last successful power-cycle; fails if the
# workaround is not active (starting, stopped or failed).
ready_since() {
    local ts
    systemctl is-active --quiet "$WORKAROUND" || return 1
    ts=$(systemctl show "$WORKAROUND" -p ActiveEnterTimestamp --value --timestamp=unix)
    ts=${ts#@}
    case $ts in ''|*[!0-9]*) return 1 ;; esac
    echo "$ts"
}

# bridge_port: USB port name of the SVP7500 (e.g. 3-4), fails if it is gone.
bridge_port() {
    local d
    for d in "${CAMERA_SYSFS_ROOT:-/sys}"/bus/usb/devices/*; do
        [ "$(cat "$d/idVendor" 2>/dev/null)" = 06cb ] || continue
        [ "$(cat "$d/idProduct" 2>/dev/null)" = 0701 ] || continue
        echo "${d##*/}"; return 0
    done
    return 1
}

# bridge_lost SINCE: true if the bridge is gone or crashed since then. Reads the
# log too: a re-enumerated bridge looks healthy in sysfs but needs a reboot.
bridge_lost() {
    local port
    port=$(bridge_port) || return 0
    journalctl -k -b --no-pager -o cat --since "@$1" \
        | grep -E "usb $port: USB disconnect|ov05c10 .*(: -71|endpoint node not found)|usbio_bulk_msg" >/dev/null
}

recent_recoveries() {
    local now n=0 t
    now=$(date +%s)
    [ -r "$STATE" ] || { echo 0; return; }
    while read -r t; do [ $((now - t)) -lt "$WINDOW" ] && n=$((n + 1)); done < "$STATE"
    echo "$n"
}

# handle_timeout TS: returns 0 to keep watching, 1 to stop for this boot.
handle_timeout() {
    local ts=$1 ready units
    ready=$(ready_since) || return 0
    [ "$ts" -gt "$ready" ] || return 0

    log "sensor timeout (-110) after a successful startup"
    sleep "$SETTLE"
    if bridge_lost "$ready"; then
        log "the bridge crashed or left the USB bus — only a reboot recovers this; stopping"
        return 1
    fi
    # Someone may have restarted the workaround by hand while we waited.
    [ "$(ready_since)" = "$ready" ] || return 0
    if [ "$(recent_recoveries)" -ge "$MAX_RECOVERIES" ]; then
        log "already recovered $MAX_RECOVERIES times within $((WINDOW / 60)) min — stopping; reboot"
        return 1
    fi
    mkdir -p "$STATE_DIR" && date +%s >> "$STATE" \
        || { log "cannot record the recovery in $STATE — stopping"; return 1; }

    units=$(systemctl list-units --no-legend --plain --state=active 'v4l2-relayd@*' | awk '{print $1}')
    log "restarting $WORKAROUND ${units//$'\n'/ }"
    # shellcheck disable=SC2086
    if systemctl restart "$WORKAROUND" $units; then
        log "power-cycle repeated — if an app still shows no picture, turn its camera off and on"
        return 0
    fi
    log "restart failed (see journalctl -u $WORKAROUND) — stopping; reboot"
    return 1
}

main() {
    local line ts
    log "watching for sensor timeouts"
    # Whole boot, not only new lines: closes the gap before we started.
    # handle_timeout ignores everything older than the last power-cycle.
    while read -r line; do
        [[ $line =~ $TIMEOUT_RE ]] || continue
        ts=${line%%.*}
        case $ts in ''|*[!0-9]*) continue ;; esac
        handle_timeout "$ts" || exit 0
    done < <(journalctl -k -b -f --no-tail -o short-unix)
    log "journalctl ended"
    exit 1
}

[ "${BASH_SOURCE[0]}" = "$0" ] && main
true
