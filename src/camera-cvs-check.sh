# camera-cvs-check.sh — sourced by camera-sensor-retry.sh and camera-fw-workaround.sh.
#
# On newer kernels (Fedora >= 7.1.13) the in-tree intel_cvs driver binds the
# SVP7500's CVS function (ACPI INTC10E0) and is the ONLY thing that creates the
# sensor's i2c client (i2c-OVTI05C1:00). If intel_cvs is blacklisted, the
# sensor never appears and the workaround could only wait and time out.
# Do not blacklist intel_cvs; if your camera HAL shows black frames with it
# loaded, update the HAL instead (ipu6-camera-hal >= 20260925 handles it).
#
# cvs_check: returns 0 if intel_cvs is fine or irrelevant, 1 (with a message
# on stderr) if it is blocked in modprobe config.

cvs_check() {
    # Platform without a CVS, or kernel without the driver: nothing to check.
    [ -e /sys/bus/acpi/devices/INTC10E0:00 ] || return 0
    modinfo -n intel_cvs >/dev/null 2>&1 || return 0

    if modprobe -c 2>/dev/null | grep -qE '^(blacklist intel_cvs$|install intel_cvs )'; then
        echo "intel_cvs is blocked in modprobe config (check /etc/modprobe.d/) —" \
             "the OV05C10 sensor cannot appear without it; remove the block and reboot" >&2
        return 1
    fi
    return 0
}

# cvs_loaded: 0 if the intel_cvs module is loaded (or not applicable).
cvs_loaded() {
    [ -e /sys/bus/acpi/devices/INTC10E0:00 ] || return 0
    modinfo -n intel_cvs >/dev/null 2>&1 || return 0
    [ -d /sys/module/intel_cvs ]
}
