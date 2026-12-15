#!/bin/sh
# Retry the OV05C10 probe if it lost the boot race against the SVP7500 bridge
# (bridge fw 84.89 wedges with "Bulk out failed: -110" during early boot).
#
# Re-probes through sysfs bind instead of `modprobe -r ov05c10 && modprobe`:
# module removal can deadlock/fail with "module in use" while the media graph
# holds a reference (the 2026-08-27 boot race). sysfs bind only re-runs probe().
# Only ever touch the sensor driver; IPU6/psys must never be hot-removed.
. /usr/local/lib/camera-workaround/camera-cvs-check.sh

CLIENT=i2c-OVTI05C1:00
DRV=/sys/bus/i2c/drivers/ov05c10

cvs_check || exit 1

for i in $(seq 1 20); do
    if [ -e /sys/bus/i2c/devices/$CLIENT/driver ]; then
        echo "ov05c10 bound (attempt $i)"
        exit 0
    fi
    if [ ! -d "$DRV" ]; then
        modprobe ov05c10 2>/dev/null          # driver not registered yet
    elif [ -e /sys/bus/i2c/devices/$CLIENT ]; then
        echo "$CLIENT" > "$DRV/bind" 2>/dev/null   # client exists, probe failed: retry
    elif [ "$i" -ge 5 ] && ! cvs_loaded; then
        echo "sensor i2c client missing and intel_cvs not loaded — giving up" >&2
        exit 1
    fi
    sleep 6
done
echo "ov05c10 still not bound after 20 attempts" >&2
exit 1
