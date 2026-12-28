# camera-discover.sh — sourced by camera-fw-workaround.sh and install.sh.
#
# Finds the hardware-specific values the workaround needs, instead of
# hardcoding them for one laptop:
#   - the INT3472 power-control device of the sensor   (find_int3472)
#   - the I2C bus the sensor sits on                   (find_sensor_bus)
#   - the SVP7500 bridge's gpiochip                    (find_gpiochip)
#   - the sensor's power (handshake) and reset pins    (resolve_pins)
#   - the bridge firmware version                      (bridge_fw)
#
# Precedence for every value: explicit setting in /etc/camera-fw-workaround.conf
# > hardware-validated values on a validated model > runtime discovery.
# On a validated model a discovery mismatch is only logged (the validated
# values were tested on real hardware); elsewhere an unresolvable value makes
# the caller stop BEFORE touching the sensor.
#
# Paths and the gpioinfo command can be redirected for tests:
# CAMERA_SYSFS_ROOT (default /sys), CAMERA_GPIOINFO (default gpioinfo),
# CAMERA_RUN_DIR (default /run/camera-fw-workaround).

SENSOR_CLIENT=i2c-OVTI05C1:00

# Models (DMI product_name, one per line) on which the whole sequence was
# validated end-to-end, and their pins (decoded from the DSDT _DSM of
# \_SB.PC00.DSC0 = INT3472:0c).
VALIDATED_PRODUCTS="Dell Pro 14 Plus PB14250"
VALIDATED_PIN_HANDSHAKE=1    # type 0x12 handshake (sensor power / dvdd)
VALIDATED_PIN_RESET=17       # type 0x02 (reset-like)

# SVP7500 firmware (USB bcdDevice) known to have the stream-on crash.
# 8489 validated; 8490 reported affected upstream (intel/ipu6-drivers#426).
AFFECTED_BRIDGE_FW="8489 8490"

_sys() { echo "${CAMERA_SYSFS_ROOT:-/sys}$1"; }
_dlog() { echo "camera-discover: $*" >&2; }

product_name() { cat "$(_sys /class/dmi/id/product_name)" 2>/dev/null; }

is_validated_model() {
    local p; p=$(product_name)
    [ -n "$p" ] || return 1
    printf '%s\n' "$VALIDATED_PRODUCTS" | grep -qxF -- "$p"
}

# bridge_fw: prints the SVP7500 bcdDevice (e.g. 8489), fails if no bridge.
bridge_fw() {
    local d
    for d in "$(_sys /bus/usb/devices)"/*; do
        [ "$(cat "$d/idVendor" 2>/dev/null)" = 06cb ] || continue
        [ "$(cat "$d/idProduct" 2>/dev/null)" = 0701 ] || continue
        cat "$d/bcdDevice" 2>/dev/null && return 0
    done
    return 1
}

is_affected_fw() {
    local fw; fw=$(bridge_fw) || return 1
    case " $AFFECTED_BRIDGE_FW " in *" $fw "*) return 0 ;; esac
    return 1
}

# find_int3472: prints the INT3472 device name (e.g. INT3472:0c).
# INT3472_DEV (conf) wins. Otherwise: the only INT3472 that ACPI reports as
# present and that has a platform device. Several (multi-camera designs):
# ambiguous, fail and ask for INT3472_DEV.
find_int3472() {
    if [ -n "${INT3472_DEV:-}" ]; then echo "$INT3472_DEV"; return 0; fi
    local a st found="" n=0
    for a in "$(_sys /bus/acpi/devices)"/INT3472:*; do
        [ -e "$a" ] || continue
        st=$(cat "$a/status" 2>/dev/null) || continue
        [ "$st" != 0 ] || continue
        [ -e "$a/physical_node" ] || continue
        found="$found ${a##*/}"; n=$((n + 1))
    done
    if [ "$n" -eq 1 ]; then echo "${found# }"; return 0; fi
    if [ "$n" -eq 0 ]; then _dlog "no present INT3472 device found"
    else _dlog "several present INT3472 devices:$found — set INT3472_DEV"; fi
    return 1
}

# find_sensor_bus: prints the i2c bus number the sensor client sits on
# (from its sysfs position, so it works whatever the adapter is called).
find_sensor_bus() {
    if [ -n "${SENSOR_I2C_BUS:-}" ]; then echo "$SENSOR_I2C_BUS"; return 0; fi
    local p parent
    p=$(readlink -f "$(_sys /bus/i2c/devices)/$SENSOR_CLIENT" 2>/dev/null) || return 1
    [ -n "$p" ] && [ -e "$p" ] || { _dlog "sensor i2c client $SENSOR_CLIENT not found"; return 1; }
    parent=${p%/*}; parent=${parent##*/}
    case $parent in i2c-[0-9]*) echo "${parent#i2c-}"; return 0 ;; esac
    _dlog "unexpected parent of $SENSOR_CLIENT: $parent"
    return 1
}

# find_gpiochip: prints the gpiochip of the SVP7500 (gpio-usbio) bridge.
find_gpiochip() {
    if [ -n "${SENSOR_GPIOCHIP:-}" ]; then echo "$SENSOR_GPIOCHIP"; return 0; fi
    local c found="" n=0
    for c in "$(_sys /bus/gpio/devices)"/gpiochip*; do
        [ -e "$c" ] || continue
        readlink -f "$c" | grep -q usbio || continue
        found=${c##*/}; n=$((n + 1))
    done
    if [ "$n" -eq 1 ]; then echo "$found"; return 0; fi
    _dlog "expected exactly one usbio gpiochip, found $n"
    return 1
}

# discover_pins CHIP: while INT3472 and the sensor driver are bound, their
# GPIO lines carry consumer labels: the sensor requests "reset", INT3472
# requests the handshake/power line for its dvdd/avdd regulator.
# Prints "POWER RESET" (RESET may be "-" if no reset line is in use).
discover_pins() {
    local chip=$1 out line label power="" reset="" npower=0
    out=$("${CAMERA_GPIOINFO:-gpioinfo}" -c "$chip" 2>/dev/null) || return 1
    while read -r line label; do
        case $label in
            *gpioset*|*led*|*LED*|*privacy*|*clk*|*powerdown*) ;;
            *reset*) reset=$line ;;
            *dvdd*|*avdd*|*handshake*|*power*|*enable*) power=$line; npower=$((npower + 1)) ;;
        esac
    done <<EOF
$(printf '%s\n' "$out" | sed -n 's/^[[:space:]]*line[[:space:]]*\([0-9][0-9]*\):.*consumer="\{0,1\}\([^"]*\)"\{0,1\}.*/\1 \2/p')
EOF
    [ "$npower" -eq 1 ] || { _dlog "power line not identifiable on $chip ($npower candidates)"; return 1; }
    echo "$power ${reset:--}"
}

# resolve_pins CHIP: sets PIN_HANDSHAKE and PIN_RESET, or fails.
# Caches the result in CAMERA_RUN_DIR so a later restart of the service
# (when INT3472 is already unbound and the labels are gone) gets the same.
resolve_pins() {
    local chip=$1 run=${CAMERA_RUN_DIR:-/run/camera-fw-workaround}
    local disc="" dp="" dr=""
    if disc=$(discover_pins "$chip"); then
        dp=${disc% *}; dr=${disc#* }
        _dlog "kernel GPIO labels: power/handshake pin $dp, reset pin $dr"
    fi

    if [ -n "${PIN_HANDSHAKE:-}" ] && [ -n "${PIN_RESET:-}" ]; then
        _dlog "using pins from config: handshake $PIN_HANDSHAKE, reset $PIN_RESET"
        if [ -n "$dp" ] && { [ "$dp" != "$PIN_HANDSHAKE" ] || { [ "$dr" != - ] && [ "$dr" != "$PIN_RESET" ]; }; }; then
            _dlog "WARNING: config pins differ from kernel labels ($dp/$dr)"
        fi
    elif is_validated_model; then
        PIN_HANDSHAKE=$VALIDATED_PIN_HANDSHAKE; PIN_RESET=$VALIDATED_PIN_RESET
        _dlog "validated model ($(product_name)): pins $PIN_HANDSHAKE/$PIN_RESET"
        if [ -n "$dp" ] && { [ "$dp" != "$PIN_HANDSHAKE" ] || { [ "$dr" != - ] && [ "$dr" != "$PIN_RESET" ]; }; }; then
            _dlog "WARNING: kernel labels say $dp/$dr — keeping validated values; please report"
        fi
    elif [ -n "$dp" ] && [ "$dr" != - ]; then
        PIN_HANDSHAKE=$dp; PIN_RESET=$dr
    elif [ -r "$run/pins" ]; then
        read -r PIN_HANDSHAKE PIN_RESET < "$run/pins"
        _dlog "using pins cached earlier this boot: $PIN_HANDSHAKE/$PIN_RESET"
    else
        _dlog "cannot determine the sensor's power/reset pins on this model;" \
              "set PIN_HANDSHAKE and PIN_RESET in /etc/camera-fw-workaround.conf"
        return 1
    fi
    mkdir -p "$run" 2>/dev/null && echo "$PIN_HANDSHAKE $PIN_RESET" > "$run/pins" 2>/dev/null
    return 0
}
