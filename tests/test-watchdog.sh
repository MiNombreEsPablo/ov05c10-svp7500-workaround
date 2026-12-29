#!/bin/bash
# Offline tests for src/camera-watchdog.sh with stubbed systemctl/journalctl and
# a fake sysfs. No hardware access, no root. Run: ./tests/test-watchdog.sh
set -u
cd "$(dirname "$0")/.." || exit 1
T=$(mktemp -d) || exit 1
trap 'rm -rf "${T:?}"' EXIT
fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1 (got '$2', want '$3')"; fail=1; fi; }

mkdir -p "$T/bin"
cat > "$T/bin/systemctl" <<'X'
#!/bin/bash
case $1 in
    is-active)  [ -e "$T/active" ] ;;
    show)       echo "@$(cat "$T/ready")" ;;
    list-units) echo "v4l2-relayd@icamerasrc.service loaded active running relay" ;;
    restart)    echo "$*" >> "$T/restarts"
                [ -e "$T/restart-fails" ] && exit 1
                [ -e "$T/no-advance" ] || echo 2000 > "$T/ready" ;;
esac
X
cat > "$T/bin/journalctl" <<'X'
#!/bin/bash
case " $* " in *" -f "*) cat "$T/log" ;; *) cut -d' ' -f3- "$T/log" ;; esac
X
chmod +x "$T/bin/"*
export T PATH="$T/bin:$PATH" CAMERA_RUN_DIR=$T/run CAMERA_SYSFS_ROOT=$T/sys CAMERA_WATCHDOG_SETTLE=0

reset() {
    rm -rf "${T:?}/run" "${T:?}/sys"
    rm -f "${T:?}/restarts" "${T:?}/restart-fails" "${T:?}/no-advance"
    mkdir -p "$T/sys/bus/usb/devices/3-4"
    echo 06cb > "$T/sys/bus/usb/devices/3-4/idVendor"
    echo 0701 > "$T/sys/bus/usb/devices/3-4/idProduct"
    touch "$T/active"; echo 1000 > "$T/ready"; : > "$T/log"
}
kmsg() { echo "$1.632072 host kernel: $2" >> "$T/log"; }
# The real lines from 2026-12-29 09:39:17.
timeout_burst() {
    kmsg "$1" "usbio-bridge 3-4:1.0: Bulk out failed: -110"
    kmsg "$1" "ov05c10 i2c-OVTI05C1:00: Error reading reg 0x0035: -110"
    kmsg "$1" "ov05c10 i2c-OVTI05C1:00: failed to read VTS"
    kmsg "$1" "ov05c10 i2c-OVTI05C1:00: Error writing reg 0x00fd: -110"
}
run() { bash src/camera-watchdog.sh > "$T/out" 2>&1; rc=$?; }   # rc 1 = log ended, 0 = gave up
restarts() { if [ -e "$T/restarts" ]; then wc -l < "$T/restarts"; else echo 0; fi; }

reset; timeout_burst 1500; run
check "timeout burst: one recovery"   "$(restarts)/$rc" "1/1"
check "restarts workaround and relay" "$(cat "$T/restarts")" \
    "restart camera-fw-workaround.service v4l2-relayd@icamerasrc.service"

reset; timeout_burst 900; timeout_burst 1000; run
check "boot-time errors ignored" "$(restarts)/$rc" "0/1"

reset; rm -f "${T:?}/active"; timeout_burst 1500; run
check "ignored while workaround not active" "$(restarts)/$rc" "0/1"

reset; kmsg 1500 "usbio-bridge 3-4:1.0: Bulk out failed: -110"; run
check "bridge noise without sensor error ignored" "$(restarts)/$rc" "0/1"

reset; timeout_burst 1500; kmsg 1501 "usb 3-4: USB disconnect, device number 2"; run
check "USB disconnect: hands off" "$(restarts)/$rc" "0/0"

reset; timeout_burst 1500; kmsg 1501 "ov05c10 i2c-OVTI05C1:00: Error writing reg 0x0006: -71"; run
check "-71: hands off" "$(restarts)/$rc" "0/0"

reset; echo dead > "$T/sys/bus/usb/devices/3-4/idVendor"; timeout_burst 1500; run
check "bridge missing: hands off" "$(restarts)/$rc" "0/0"

reset; timeout_burst 1500; kmsg 1501 "usb 3-9: USB disconnect, device number 7"; run
check "other USB device unplugged: still recovers" "$(restarts)/$rc" "1/1"

reset; touch "$T/no-advance"; for i in 1 2 3; do timeout_burst "150$i"; done; run
check "stops after 3 recoveries" "$(restarts)/$rc" "3/0"

reset; mkdir -p "$T/run"; printf '1\n2\n3\n' > "$T/run/recoveries"; timeout_burst 1500; run
check "old recoveries do not count" "$(restarts)/$rc" "1/1"

reset; touch "$T/restart-fails"; timeout_burst 1500; run
check "failed restart: stops" "$(restarts)/$rc" "1/0"

[ "$fail" = 0 ] && echo "all tests passed" || { echo "SOME TESTS FAILED"; exit 1; }
