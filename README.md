# OV05C10 / SVP7500 camera workaround for Linux

Makes the built-in camera work on laptops where the **OmniVision OV05C10**
sensor sits behind a **Synaptics SVP7500** USB bridge with **firmware 84.89**
— e.g. the **Dell Pro 14 Plus (PB14250)**. On these machines the camera is
detected fine, but the moment any app starts streaming, the bridge firmware
crashes and drops off the USB bus, and only a reboot brings the camera back.

Upstream tracking: [intel/ipu6-drivers#426](https://github.com/intel/ipu6-drivers/issues/426),
[Launchpad #2080622](https://bugs.launchpad.net/bugs/2080622).
This is a **workaround, not a fix** — the real bug is in the bridge firmware.
Once Synaptics/Dell ship fixed firmware (watch LVFS/fwupd and the issues
above), uninstall this and update.

## Symptoms

You likely have this bug if the camera lists correctly (`cam -l` shows
"Internal front camera", apps see "Intel MIPI Camera") but starting a stream
kills it, with this signature in `journalctl -k`:

```
usb 3-4: USB disconnect, device number 2
ov05c10 i2c-OVTI05C1:00: Error writing reg 0x0006: -71
...
ov05c10 i2c-OVTI05C1:00: endpoint node not found
```

(The USB port number may differ.) After that, nothing but a reboot recovers
the camera.

## What this does

The firmware crash only happens when the sensor is in the electrical state it
wakes up in at boot. A genuine power-off/on cycle of the sensor — done from
userspace via the bridge's GPIO lines — puts it in a clean state in which the
exact same streaming setup works.

The installer sets up:

1. **`camera-sensor-retry.service`** — retries the sensor probe a few times at
   boot (the sensor often loses a boot race against the bridge and fails its
   first probe with `-110`).
2. **`camera-fw-workaround.service`** — the actual fix: waits for the sensor
   to bind, detaches the kernel camera stack, power-cycles the sensor via
   GPIO, and reattaches the driver. Resident `gpioset` processes owned by this
   service hold the sensor's power lines from then on.
3. **A drop-in on `v4l2-relayd@.service`** (if v4l2-relayd is installed) so
   the camera relay — and therefore every app — cannot touch the camera
   before the power-cycle has completed.

The whole dance takes a few seconds during boot; afterwards the camera just
works.

## Requirements

- The affected hardware (the installer checks for the `OVTI05C1` ACPI device
  and refuses to install elsewhere).
- A working Intel IPU6 camera stack with the `ov05c10` and `usbio` drivers —
  i.e. the camera already *detects*, it just crashes on streaming.
  On Fedora that's RPM Fusion's `akmod-intel-ipu6`; on Ubuntu the OEM IPU6
  packages.
- `gpioset` from **libgpiod v2** (`libgpiod-utils` on Fedora, `gpiod` on
  Ubuntu ≥ 24.04) and `i2ctransfer` (`i2c-tools`).
- systemd.

## Install

```
git clone <this-repo>
cd ov05c10-svp7500-workaround
sudo ./install.sh
```

The installer also applies the workaround to the running boot, so the camera
should work immediately — test it with any camera app, or:

```
systemctl status camera-fw-workaround   # should be active (exited), SUCCESS in the log
```

## Uninstall

```
sudo ./uninstall.sh
```

Note: removing the workaround cuts the sensor's power (the service holds the
power lines), so the camera is unusable until the next reboot — and after
that reboot the stock crashing behavior is back.

## Caveats

- **Don't stop `camera-fw-workaround.service` manually.** Its `gpioset`
  processes hold the sensor's power lines; stopping the unit powers the
  sensor off (and stops v4l2-relayd with it). If you did:
  `systemctl restart camera-fw-workaround v4l2-relayd`.
- The sensor stays powered whenever the laptop is on. The kernel's runtime
  power management for it is effectively disabled (negligible battery cost).
- The INT3472 power-management companion device stays unbound after the
  cycle. This is unavoidable (it can only bind once per boot by design of its
  ACPI dependency handling) and harmless — the sensor driver treats all of
  its resources as optional. Side effect: the privacy LED that normally lights
  up during streaming is not driven by the kernel.
- Kernel updates are fine — the workaround uses only stable sysfs/GPIO/I2C
  interfaces, no compiled code.

## How it works, technically

Root-cause investigation (July 2026, Dell PB14250, fw 84.89): at the first
stream-on after boot, the first 18 sensor mode-table I2C writes put the
firmware into an "armed" state — the sensor stops responding, the firmware
idles fine indefinitely, and the **next bulk transfer of any kind on any of
the bridge's I2C adapters makes the firmware crash and drop off the USB bus**
(`usb disconnect`; the `-71` write errors are just the first transfers to
observe the corpse). Pacing, register, value, and transaction-shape changes
don't move the crash. The arming only happens when the sensor is in its
power-on-reset state from kernel boot power-up; after a userspace GPIO
power-cycle (bridge VGPO pin 1 = handshake/dvdd, pin 17 = reset, decoded
from the DSDT `_DSM`), the same full sequence streams fine.

Bonus finding from the same investigation: the in-tree `usbio` driver has a
NULL-pointer Oops in `usbio_bulk_msg` when an I2C transfer races the USB
disconnect — you may see that Oops in logs from before installing this
workaround.

## License

MIT — see [LICENSE](LICENSE).
