#!/bin/bash
# Install the OV05C10 / SVP7500 camera workaround: a one-shot post-boot sensor
# power-cycle service, a boot-race probe-retry service, and (if v4l2-relayd is
# present) an ordering drop-in so no app can touch the camera before the cycle,
# plus a udev rule hiding the raw IPU6 nodes from desktop sessions.
# Run: sudo ./install.sh
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)/src"

[ "$(id -u)" = 0 ] || { echo "Please run as root: sudo ./install.sh"; exit 1; }

# --- preflight ---------------------------------------------------------------
if [ ! -e /sys/bus/acpi/devices/OVTI05C1:00 ]; then
    echo "ERROR: no OVTI05C1 ACPI device found — this machine does not appear to"
    echo "have the OV05C10 camera module this workaround targets. Aborting."
    exit 1
fi

missing=""
command -v gpioset     >/dev/null || missing="$missing gpioset"
command -v i2ctransfer >/dev/null || missing="$missing i2ctransfer"
if [ -n "$missing" ]; then
    echo "ERROR: required tools missing:$missing"
    echo "  Fedora:        sudo dnf install libgpiod-utils i2c-tools"
    echo "  Ubuntu/Debian: sudo apt install gpiod i2c-tools"
    exit 1
fi

if ! modinfo ov05c10 >/dev/null 2>&1; then
    echo "ERROR: no ov05c10 kernel module found. Install the Intel IPU6 camera"
    echo "stack first (Fedora: RPM Fusion akmod-intel-ipu6; Ubuntu: the OEM"
    echo "ipu6 packages), then re-run this installer."
    exit 1
fi

# gpioset v2 syntax ("-c CHIP line=value") is required; libgpiod v1 differs.
if ! gpioset --help 2>&1 | grep -q -- '--toggle'; then
    echo "ERROR: gpioset is libgpiod v1; this workaround needs libgpiod v2 tools."
    exit 1
fi

if modprobe -c 2>/dev/null | grep -qE '^(blacklist intel_cvs$|install intel_cvs )'; then
    echo "ERROR: intel_cvs is blacklisted (see /etc/modprobe.d/). On kernels that"
    echo "ship it, the sensor only appears through intel_cvs. Remove the blacklist,"
    echo "reboot, and re-run this installer."
    exit 1
fi

# --- install -----------------------------------------------------------------
install -d /usr/local/lib/camera-workaround
install -m 0644 "$DIR/camera-cvs-check.sh"         /usr/local/lib/camera-workaround/camera-cvs-check.sh
install -m 0644 "$DIR/99-svp7500-camera.rules"     /etc/udev/rules.d/99-svp7500-camera.rules
udevadm control --reload 2>/dev/null || true
install -m 0755 "$DIR/camera-sensor-retry.sh"      /usr/local/sbin/camera-sensor-retry.sh
install -m 0755 "$DIR/camera-fw-workaround.sh"     /usr/local/sbin/camera-fw-workaround.sh
install -m 0644 "$DIR/camera-sensor-retry.service" /etc/systemd/system/camera-sensor-retry.service
install -m 0644 "$DIR/camera-fw-workaround.service" /etc/systemd/system/camera-fw-workaround.service

units="camera-sensor-retry.service camera-fw-workaround.service"

if systemctl list-unit-files --no-legend 'v4l2-relayd*' 2>/dev/null | grep -q v4l2-relayd; then
    install -d /etc/systemd/system/v4l2-relayd@.service.d
    install -m 0644 "$DIR/v4l2-relayd-wait.conf" \
        /etc/systemd/system/v4l2-relayd@.service.d/wait-for-workaround.conf
    systemctl unmask v4l2-relayd 2>/dev/null || true
    units="$units v4l2-relayd.service"
    have_relay=1

    # Hide the raw IPU6 nodes from desktop sessions: the relay is the camera.
    # (Only with the relay: without it, libcamera in the user session is the
    # only way to reach the sensor and needs these nodes.)
    install -m 0644 "$DIR/71-hide-ipu6-raw.rules" /etc/udev/rules.d/71-hide-ipu6-raw.rules
    udevadm control --reload 2>/dev/null || true
    # The rule applies from the next boot; drop ACLs already granted now.
    if command -v setfacl >/dev/null; then
        for d in /sys/class/video4linux/video*; do
            case "$(cat "$d/name" 2>/dev/null)" in
                "Intel IPU6 ISYS Capture"*) setfacl -b "/dev/${d##*/}" || true ;;
            esac
        done
        for m in /sys/bus/media/devices/media*; do
            if [ "$(cat "$m/model" 2>/dev/null)" = ipu6 ]; then
                setfacl -b "/dev/${m##*/}" || true
            fi
        done
    fi
else
    echo "note: v4l2-relayd not found — skipping the relay ordering drop-in."
    echo "      Make sure nothing opens the camera before camera-fw-workaround"
    echo "      has finished (check: systemctl status camera-fw-workaround)."
    have_relay=""
fi

systemctl daemon-reload
# shellcheck disable=SC2086
systemctl enable $units

# Apply to the RUNNING boot too: run the retry + cycle now (the gpioset power
# holder ends up in the service cgroup), then bring the relay up so apps see
# the camera without a reboot.
# Skipped when the workaround is already active: re-running it would cut
# sensor power under any app that is streaming right now.
if ! systemctl is-active --quiet camera-fw-workaround.service; then
    systemctl start camera-sensor-retry.service
    systemctl start camera-fw-workaround.service
    [ -n "$have_relay" ] && systemctl start v4l2-relayd.service
fi

echo
echo "Installed and active. Check:   systemctl status camera-fw-workaround"
echo "Then test the camera in any app (device name: 'Intel MIPI Camera')."
echo "Uninstall: sudo ./uninstall.sh"
