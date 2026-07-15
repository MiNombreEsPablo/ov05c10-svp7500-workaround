#!/bin/sh
# Retry the OV05C10 probe if it lost the boot race against the SVP7500 bridge.
# Only ever touch the sensor module; IPU6/psys must not be hot-removed.
for i in $(seq 1 20); do
    if [ -e /sys/bus/i2c/devices/i2c-OVTI05C1:00/driver ]; then
        echo "ov05c10 bound (attempt $i)"
        exit 0
    fi
    modprobe -r ov05c10 2>/dev/null
    sleep 2
    modprobe ov05c10 2>/dev/null
    sleep 4
done
echo "ov05c10 still not bound after 20 attempts" >&2
exit 1
