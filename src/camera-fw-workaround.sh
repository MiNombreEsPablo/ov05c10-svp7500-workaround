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
# Runs as root from camera-fw-workaround.service.
set -u

PIN_HANDSHAKE=1   # VGPO pin 1, type 0x12 handshake/dvdd (from DSDT _DSM)
PIN_RESET=17      # VGPO pin 17, type 0x02 (inert for power, kept for parity)
SENSOR_DIR=/sys/bus/i2c/drivers/ov05c10/i2c-OVTI05C1:00

log() { echo "camera-fw-workaround: $*"; }

. /usr/local/lib/camera-workaround/camera-cvs-check.sh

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
log "sensor bound after boot; detaching kernel stack"

# -- 2. detach: sensor module out, int3472 unbound (one-way per boot) --------
echo i2c-OVTI05C1:00 > /sys/bus/i2c/drivers/ov05c10/unbind || { log "sysfs unbind ov05c10 failed"; exit 1; }
if [ -e /sys/bus/platform/drivers/int3472-discrete/INT3472:0c ]; then
    echo INT3472:0c > /sys/bus/platform/drivers/int3472-discrete/unbind 2>/dev/null \
        || { log "int3472 unbind failed"; exit 1; }
fi

# -- 3. GPIO power-cycle -> fresh POR sensor state ----------------------------
BUS=""
for d in /sys/class/i2c-dev/i2c-*; do
    [ "$(cat "$d/name" 2>/dev/null)" = "usbio-i2c.1" ] && BUS=$(basename "$d" | cut -d- -f2)
done
[ -z "$BUS" ] && { log "usbio-i2c.1 adapter not found"; exit 1; }
CHIP=""
for c in /sys/bus/gpio/devices/gpiochip*; do
    readlink -f "$c" | grep -q usbio && CHIP=$(basename "$c")
done
[ -z "$CHIP" ] && { log "usbio gpiochip not found"; exit 1; }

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

log "SUCCESS — camera ready (fresh-cycled sensor, int3472 unbound, power held by gpioset)"
exit 0
