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
3. **A udev rule** that keeps USB autosuspend off for the SVP7500 bridge
   (the firmware also wedges when resuming from autosuspend).
4. **A drop-in on `v4l2-relayd@.service`** (if v4l2-relayd is installed) so
   the camera relay — and therefore every app — cannot touch the camera
   before the power-cycle has completed.
5. **A udev rule that hides the raw IPU6 nodes from your desktop session**
   (only installed together with the v4l2-relayd drop-in). The relay is the
   camera; the ~48 "Intel IPU6 ISYS Capture" nodes behind it are internal
   pipeline endpoints. Without the rule, apps that read `/dev/video*` directly
   (Teams/Edge, Chrome) list dozens of unusable "ipu6" cameras, and libcamera
   (through PipeWire) offers the raw sensor as a second, untuned "Built-in
   Front Camera" (washed-out, sepia colors) that competes with the relay for
   the sensor. The rule only removes the per-user (`uaccess`) ACLs; the relay
   and the workaround run as root and are unaffected.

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
- **`intel_cvs` must not be blacklisted.** Newer kernels (Fedora ≥ 7.1.13)
  ship an in-tree `intel_cvs` driver that adds an "Intel CVS" step between
  the sensor and the IPU6 and is the only thing that creates the sensor's
  I2C device. Older ipu6-camera-hal builds (≤ 20250627) showed black frames
  with it loaded; the fix is **ipu6-camera-hal ≥ 20260925**, not blacklisting
  `intel_cvs` (that makes the sensor disappear entirely). The installer and
  both services refuse to run and say so if it is blacklisted.

## Install

```
git clone <this-repo>
cd ov05c10-svp7500-workaround
sudo ./install.sh
```

The installer also applies the workaround to the running boot, so the camera
should work immediately — test it with any camera app (pick
**"Intel MIPI Camera"**), or:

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
- Kernel updates are usually fine — the workaround uses only sysfs/GPIO/I2C
  interfaces, no compiled code. Kernel changes to the camera chain itself
  can still matter (see the `intel_cvs` note under Requirements).
- The sensor driver is detached/reattached through sysfs `unbind`/`bind`
  rather than `modprobe -r`, which could fail with "module in use" during
  boot while the media graph still held a reference.
- Hiding the raw IPU6 nodes relies on systemd-logind `uaccess` ACLs (the
  default on Fedora/Ubuntu desktops). If your user is in the `video` group,
  it can still open them through group permissions.
- Some values are specific to the Dell PB14250 wiring (`INT3472:0c`, the
  `usbio-i2c.1` adapter, GPIO pins 1 and 17). Check them against your
  DSDT if you have a different model with the same parts.

## Troubleshooting

- `camera-fw-workaround` log says **"intel_cvs blocked"** or **"intel_cvs
  not loaded"**: remove any `intel_cvs` blacklist in `/etc/modprobe.d/`,
  reboot.
- Camera listed but **black frames** in every app: check
  `cat /sys/class/video4linux/v4l-subdev*/name` for "Intel CVS"; if present,
  update ipu6-camera-hal (≥ 20260925).
- **"sensor never bound"**: the bridge wedged at boot and the retries did
  not recover it — reboot.
- **Many "ipu6" entries (or a "Built-in Front Camera") in an app's camera
  list**: the raw IPU6 nodes are still accessible to your user. Check that
  `/etc/udev/rules.d/71-hide-ipu6-raw.rules` exists (it is skipped when
  v4l2-relayd is missing) and that `getfacl /dev/media*` shows no
  `user:<you>` entry on the ipu6 media device; re-run the installer or reboot.
- **"Intel MIPI Camera" is black in a browser using PipeWire for cameras**
  (e.g. Edge/Chrome with `--enable-features=WebRtcPipeWireCamera`): PipeWire
  (seen with 1.6.12) fails to negotiate the v4l2loopback relay device when the
  app asks for a frame rate (`no more input formats` in
  `journalctl --user -u pipewire`), and the app stays black even after
  switching cameras. Leave that feature off so the browser opens
  `/dev/video*` directly; the udev rule keeps the list clean.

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
