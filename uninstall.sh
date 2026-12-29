#!/bin/bash
# Remove the OV05C10 / SVP7500 camera workaround.
# NOTE: stopping camera-fw-workaround cuts the sensor's power (the service's
# gpioset processes hold the power lines), so the camera will be unusable
# until the next reboot — after which the stock (crashing) behavior returns.
# Run: sudo ./uninstall.sh
set -u

[ "$(id -u)" = 0 ] || { echo "Please run as root: sudo ./uninstall.sh"; exit 1; }

# The watchdog goes first, so it cannot restart what we are stopping.
systemctl disable --now camera-watchdog.service 2>/dev/null || true
systemctl disable --now camera-fw-workaround.service camera-sensor-retry.service 2>/dev/null || true

rm -f /usr/local/sbin/camera-fw-workaround.sh \
      /usr/local/sbin/camera-sensor-retry.sh \
      /usr/local/sbin/camera-watchdog.sh \
      /etc/systemd/system/camera-fw-workaround.service \
      /etc/systemd/system/camera-sensor-retry.service \
      /etc/systemd/system/camera-watchdog.service \
      /etc/systemd/system/v4l2-relayd@.service.d/wait-for-workaround.conf \
      /etc/udev/rules.d/99-svp7500-camera.rules \
      /etc/udev/rules.d/71-hide-ipu6-raw.rules
rm -rf /usr/local/lib/camera-workaround /run/camera-fw-workaround
rmdir /etc/systemd/system/v4l2-relayd@.service.d 2>/dev/null || true

systemctl daemon-reload

echo "Workaround removed. Reboot to restore the default camera stack"
echo "(which will crash at first use again until fixed firmware ships)."
[ -e /etc/camera-fw-workaround.conf ] && echo "Kept your /etc/camera-fw-workaround.conf (delete it by hand if unwanted)."
true
