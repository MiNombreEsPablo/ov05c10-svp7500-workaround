#!/bin/bash
# camera-fw-workaround.sh — make the OV05C10 camera usable on SVP7500 fw 84.89.
#
# The bridge firmware crashes at the first stream-on when the sensor is in its
# kernel-boot power-on state (intel/ipu6-drivers#426): the first 18 mode-table
# writes arm the firmware and the next bulk transfer makes it drop off the USB
# bus — but only on a never-power-cycled sensor. A userspace GPIO power-cycle
# of the sensor after boot, before first use, makes streaming work.
#
# Sequence: wait for the initial ov05c10 bind (camera-sensor-retry.service
# handles the boot -110 wedge) -> detach sensor driver + int3472 -> GPIO
# power-cycle (fresh POR state) -> reload ov05c10. int3472 stays unbound
# (it can only bind once per boot: its ACPI _DEP consumer entries are consumed
# at first probe) — that's fine, all ov05c10 resources are optional. The
# daemonized gpioset processes HOLD the sensor power lines from then on; they
# live in this service's cgroup, so `systemctl stop camera-fw-workaround`
# cuts sensor power — don't stop it while the camera is in use.
#
# Hardware-specific values (INT3472 device, I2C bus, gpiochip, power/reset
# pins) come from camera-discover.sh: config file > validated model > runtime
# discovery. If they can't be determined, it stops before touching anything.
#
# Runs as root from camera-fw-workaround.service.
# `camera-fw-workaround.sh --check` only discovers and prints the values.
set -u

SENSOR_DIR=/sys/bus/i2c/drivers/ov05c10/i2c-OVTI05C1:00
LIB=${CAMERA_LIB_DIR:-/usr/local/lib/camera-workaround}
CHECK_ONLY=""; [ "${1:-}" = "--check" ] && CHECK_ONLY=1

log() { echo "camera-fw-workaround: $*"; }

. "$LIB/camera-cvs-check.sh"
. "$LIB/camera-discover.sh"
# Optional overrides: INT3472_DEV, SENSOR_I2C_BUS, SENSOR_GPIOCHIP,
# PIN_HANDSHAKE, PIN_RESET (see README, "Other models").
# shellcheck disable=SC1091
[ -r /etc/camera-fw-workaround.conf ] && . /etc/camera-fw-workaround.conf

# discover: resolve everything hardware-specific; no side effects on hardware.
discover() {
    INT3472=$(find_int3472) || { log "INT3472 device not determinable"; return 1; }
    BUS=$(find_sensor_bus)  || { log "sensor i2c bus not found"; return 1; }
    CHIP=$(find_gpiochip)   || { log "bridge gpiochip not found"; return 1; }
    resolve_pins "$CHIP"    || { log "sensor power/reset pins not determinable"; return 1; }
    log "model '$(product_name)', bridge fw $(bridge_fw || echo '?'), $INT3472," \
        "i2c-$BUS, $CHIP, pins handshake=$PIN_HANDSHAKE reset=$PIN_RESET"
}

if [ -n "$CHECK_ONLY" ]; then
    discover || exit 1
    is_validated_model || log "note: model not in the validated list"
    is_affected_fw || log "note: bridge firmware not in the known-affected list"
    exit 0
fi

# -- 0. fail fast if intel_cvs is blocked: the sensor can never appear -------
cvs_check || { log "intel_cvs blocked — giving up"; exit 1; }

# -- 1. wait for the boot-race retry to get the sensor bound once ------------
bound=""
for i in $(seq 1 120); do
    [ -d "$SENSOR_DIR" ] && { bound=1; break; }
    # sensor client is created by intel_cvs; if it never loaded, stop waiting
    if [ "$i" -ge 30 ] && [ ! -e /sys/bus/i2c/devices/i2c-OVTI05C1:00 ] && ! cvs_loaded; then
        log "sensor i2c client missing and intel_cvs not loaded — giving up"; exit 1
    fi
    sleep 2
done
[ -z "$bound" ] && { log "sensor never bound (boot wedge unrecovered) — giving up"; exit 1; }

# -- 1b. resolve hardware values while INT3472/sensor still hold their GPIOs --
# (the kernel's consumer labels are what discovery reads). Nothing has been
# touched yet: if this fails, the camera is left in its stock state.
discover || { log "giving up before touching the sensor"; exit 1; }
log "sensor bound after boot; detaching kernel stack"

# -- 2. detach: sensor driver out, int3472 unbound (one-way per boot) --------
echo i2c-OVTI05C1:00 > /sys/bus/i2c/drivers/ov05c10/unbind || { log "sysfs unbind ov05c10 failed"; exit 1; }
if [ -e "/sys/bus/platform/drivers/int3472-discrete/$INT3472" ]; then
    echo "$INT3472" > /sys/bus/platform/drivers/int3472-discrete/unbind 2>/dev/null \
        || { log "int3472 unbind failed"; exit 1; }
fi

# -- 3. GPIO power-cycle -> fresh POR sensor state ----------------------------

chipid() { i2ctransfer -y "$BUS" w2@0x10 0xfd 0x00 w1@0x10 0x00 r4@0x10 2>&1; }

pkill -f "gpioset.*$CHIP" 2>/dev/null && sleep 0.3
gpioset -c "$CHIP" "$PIN_HANDSHAKE=0" "$PIN_RESET=0" & P=$!
sleep 0.5
kill $P 2>/dev/null; wait $P 2>/dev/null
gpioset -z -c "$CHIP" "$PIN_HANDSHAKE=1" "$PIN_RESET=0"
sleep 0.1
pkill -f "gpioset.*$CHIP"; sleep 0.2
gpioset -z -c "$CHIP" "$PIN_HANDSHAKE=1" "$PIN_RESET=1"   # resident holder
sleep 0.3

out=$(chipid)
case $out in
    0x43*) log "power-cycle ok (chip-id $out), gpioset holds the lines" ;;
    *)     log "sensor not answering after power-cycle ($out)"; exit 1 ;;
esac

# -- 4. reload the sensor driver (works without int3472: all deps optional) --
echo i2c-OVTI05C1:00 > /sys/bus/i2c/drivers/ov05c10/bind || { log "sysfs bind ov05c10 failed"; exit 1; }
bound=""
for i in $(seq 1 15); do
    [ -d "$SENSOR_DIR" ] && { bound=1; break; }
    sleep 2
done
[ -z "$bound" ] && { log "sensor did not rebind after cycle"; exit 1; }

# -- 5. make sure the IPU6 PSYS driver is loaded before the relay starts -------
# On the first boot after a kernel update, akmods builds intel_ipu6_psys only
# after the IPU6 was probed, so udev never autoloads it and the camera HAL fails
# with "Failed to open PSYS" (no picture). ov05c10 ships in the same package, so
# once the sensor has bound the module is installed. Load only, never unload:
# hot-removing psys crashes the kernel. Not fatal: libcamera works without it.
if [ ! -d /sys/module/intel_ipu6_psys ]; then
    if modprobe intel_ipu6_psys; then
        log "loaded intel_ipu6_psys (was not autoloaded at boot)"
    else
        log "warning: could not load intel_ipu6_psys; icamerasrc/v4l2-relayd will give no picture"
    fi
fi

log "SUCCESS — camera ready (fresh-cycled sensor, int3472 unbound, power held by gpioset)"
exit 0
