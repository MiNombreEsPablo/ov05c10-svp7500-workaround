#!/bin/bash
# Offline tests for src/camera-discover.sh against a fake sysfs and fake
# gpioinfo output. No hardware access, no root. Run: ./tests/test-discover.sh
set -u
cd "$(dirname "$0")/.." || exit 1
# shellcheck source=../src/camera-discover.sh
. src/camera-discover.sh

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export CAMERA_SYSFS_ROOT=$T/sys CAMERA_RUN_DIR=$T/run CAMERA_GPIOINFO=$T/gpioinfo
fail=0
ok()   { echo "ok   $1"; }
bad()  { echo "FAIL $1"; fail=1; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }

# --- fake sysfs: PB14250-like layout --------------------------------------
mk() { mkdir -p "$(dirname "$1")"; printf '%s\n' "$2" > "$1"; }
reset_sys() {
    rm -rf "$T/sys" "$T/run"
    S=$T/sys
    mk "$S/class/dmi/id/product_name" "${1:-Dell Pro 14 Plus PB14250}"
    mkdir -p "$S/bus/usb/devices/3-4"
    mk "$S/bus/usb/devices/3-4/idVendor" 06cb
    mk "$S/bus/usb/devices/3-4/idProduct" 0701
    mk "$S/bus/usb/devices/3-4/bcdDevice" "${2:-8489}"
    for i in 01 06 0c; do
        mkdir -p "$S/bus/acpi/devices/INT3472:$i"
        mk "$S/bus/acpi/devices/INT3472:$i/status" 0
    done
    mk "$S/bus/acpi/devices/INT3472:0c/status" 15
    mkdir -p "$S/devices/platform/INT3472:0c"
    ln -s "$S/devices/platform/INT3472:0c" "$S/bus/acpi/devices/INT3472:0c/physical_node"
    mkdir -p "$S/devices/usb/usbio.usbio-i2c.1/i2c-18/i2c-OVTI05C1:00" "$S/bus/i2c/devices"
    ln -s "$S/devices/usb/usbio.usbio-i2c.1/i2c-18/i2c-OVTI05C1:00" "$S/bus/i2c/devices/i2c-OVTI05C1:00"
    mkdir -p "$S/devices/usb/usbio.usbio-gpio.0/gpiochip1" "$S/devices/pci/gpiochip0" "$S/bus/gpio/devices"
    ln -s "$S/devices/usb/usbio.usbio-gpio.0/gpiochip1" "$S/bus/gpio/devices/gpiochip1"
    ln -s "$S/devices/pci/gpiochip0" "$S/bus/gpio/devices/gpiochip0"
}
gpioinfo_out() { printf '#!/bin/sh\ncat <<"X"\n%s\nX\n' "$1" > "$T/gpioinfo"; chmod +x "$T/gpioinfo"; }
LABELS='gpiochip1 - 32 lines:
	line   0:	unnamed         	input
	line   1:	unnamed         	output consumer="dvdd"
	line   4:	unnamed         	output consumer="privacy-led"
	line  17:	unnamed         	output consumer="reset"'
NOLABELS='gpiochip1 - 32 lines:
	line   1:	unnamed         	output consumer="gpioset"
	line  17:	unnamed         	output consumer="gpioset"'

# --- basic discovery --------------------------------------------------------
reset_sys
check "bridge fw"          "$(bridge_fw)" 8489
is_affected_fw && ok "fw 8489 affected" || bad "fw 8489 affected"
is_validated_model && ok "PB14250 validated" || bad "PB14250 validated"
check "int3472"            "$(find_int3472)" "INT3472:0c"
check "sensor bus"         "$(find_sensor_bus)" 18
check "gpiochip"           "$(find_gpiochip)" gpiochip1
gpioinfo_out "$LABELS"
check "pins from labels"   "$(discover_pins gpiochip1)" "1 17"

# --- validated model: validated values win, mismatch only warns --------------
reset_sys
gpioinfo_out "${LABELS//line  17/line   9}"
unset PIN_HANDSHAKE PIN_RESET
resolve_pins gpiochip1 2>/dev/null
check "validated wins over labels" "$PIN_HANDSHAKE/$PIN_RESET" "1/17"

# --- other model: labels used; cached for a later restart -------------------
reset_sys "Some Other Laptop"
is_validated_model && bad "other model not validated" || ok "other model not validated"
gpioinfo_out "${LABELS//line  17/line   9}"
unset PIN_HANDSHAKE PIN_RESET
resolve_pins gpiochip1 2>/dev/null
check "other model uses labels" "$PIN_HANDSHAKE/$PIN_RESET" "1/9"
gpioinfo_out "$NOLABELS"
unset PIN_HANDSHAKE PIN_RESET
resolve_pins gpiochip1 2>/dev/null
check "restart uses cached pins" "$PIN_HANDSHAKE/$PIN_RESET" "1/9"

# --- other model, no labels, no cache: must refuse ----------------------------
rm -rf "$T/run"
unset PIN_HANDSHAKE PIN_RESET
if resolve_pins gpiochip1 2>/dev/null; then bad "refuses without pins"; else ok "refuses without pins"; fi

# --- other model, no reset label: must refuse (don't guess) -----------------
gpioinfo_out 'line   1:	unnamed	output consumer="dvdd"'
unset PIN_HANDSHAKE PIN_RESET
if resolve_pins gpiochip1 2>/dev/null; then bad "refuses without reset label"; else ok "refuses without reset label"; fi

# --- config overrides win ---------------------------------------------------
PIN_HANDSHAKE=5 PIN_RESET=6
resolve_pins gpiochip1 2>/dev/null
check "config pins win" "$PIN_HANDSHAKE/$PIN_RESET" "5/6"
unset PIN_HANDSHAKE PIN_RESET
INT3472_DEV=INT3472:01; check "config INT3472 wins" "$(find_int3472)" "INT3472:01"; unset INT3472_DEV

# --- ambiguity: two present INT3472 -> refuse ---------------------------------
reset_sys
mk "$S/bus/acpi/devices/INT3472:06/status" 15
ln -s "$S/devices/platform/INT3472:0c" "$S/bus/acpi/devices/INT3472:06/physical_node"
if find_int3472 2>/dev/null; then bad "refuses ambiguous INT3472"; else ok "refuses ambiguous INT3472"; fi

# --- two power candidates -> refuse ---------------------------------------------
gpioinfo_out "$LABELS
	line   2:	unnamed         	output consumer=\"avdd\""
if discover_pins gpiochip1 2>/dev/null; then bad "refuses 2 power lines"; else ok "refuses 2 power lines"; fi

# --- unknown firmware ---------------------------------------------------------
reset_sys "Dell Pro 14 Plus PB14250" 8501
is_affected_fw && bad "fw 8501 not known-affected" || ok "fw 8501 not known-affected"

[ "$fail" = 0 ] && echo "all tests passed" || { echo "SOME TESTS FAILED"; exit 1; }
