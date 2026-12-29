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

Check your bridge firmware version (it is the USB `bcdDevice`):

```
lsusb -v -d 06cb:0701 2>/dev/null | grep bcdDevice    # 84.89 = affected
```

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
   to bind, works out the hardware-specific values (see below), detaches the
   kernel camera stack, power-cycles the sensor via GPIO, and reattaches the
   driver. Resident `gpioset` processes owned by this service hold the
   sensor's power lines from then on.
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
6. **`camera-watchdog.service`** — follows the kernel log and repeats the
   power-cycle if the bridge times out (`-110`) *after* a good startup, which
   otherwise leaves the camera without a picture. It stops after 3 recoveries
   within an hour, and leaves a bridge that dropped off USB alone (that needs a
   reboot).

The whole dance takes a few seconds during boot; afterwards the camera just
works.

## Tested on

Everything here was validated end-to-end on **one** machine:

| | |
|---|---|
| Laptop | Dell Pro 14 Plus PB14250 (SKU 0CE8), BIOS 2.20.1 |
| Bridge | Synaptics SVP7500 (06cb:0701), firmware 84.89 |
| Distro | Fedora 44 (July 2026) and Fedora 45 (December 2026) |
| Kernel | 7.1.x – 7.3.11 (Fedora), with and without in-tree `intel_cvs` |
| Camera stack | RPM Fusion `akmod-intel-ipu6` 20260819, `ipu6-camera-hal` 20260925, `v4l2-relayd` 0.2.0, `libgpiod` 2.2 |

Reports from other machines (working or not) are very welcome — please
include the output of `sudo /usr/local/sbin/camera-fw-workaround.sh --check`.

## Requirements

- The affected hardware: an OV05C10 sensor (`OVTI05C1` ACPI device) behind
  an SVP7500 bridge. The installer refuses machines without them. On models
  other than the validated one, or with bridge firmware not known to be
  affected, it stops and asks you to check (see [Other models](#other-models)).
- A working Intel IPU6 camera stack with the `ov05c10` and `usbio` drivers —
  i.e. the camera already *detects*, it just crashes on streaming.
  On Fedora that's RPM Fusion's `akmod-intel-ipu6`; on Ubuntu the OEM IPU6
  packages.
- `gpioset`/`gpioinfo` from **libgpiod v2** (`libgpiod-utils` on Fedora,
  `gpiod` on Ubuntu ≥ 24.04) and `i2ctransfer` (`i2c-tools`). Only tested
  on Fedora; the Ubuntu package names are untested.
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

The installer first prints the model, bridge firmware and the hardware
values it found, and refuses to continue on an unvalidated setup unless you
pass `--force`. It also applies the workaround to the running boot, so the
camera should work immediately — test it with any camera app (pick
**"Intel MIPI Camera"**), or:

```
systemctl status camera-fw-workaround   # should be active (exited), SUCCESS in the log
sudo /usr/local/sbin/camera-fw-workaround.sh --check   # only prints the values it uses
```

## Other models

The workaround needs a few values that depend on how the laptop wires the
sensor. It works them out like this, in order of precedence:

1. **`/etc/camera-fw-workaround.conf`**, if you set them there (template:
   `src/camera-fw-workaround.conf.example`).
2. **The validated values**, on a validated model (currently only the
   PB14250). A disagreement with what the kernel reports is logged, not
   acted on.
3. **Runtime discovery** on any other model:
   - *INT3472 device* (sensor power control): the only `INT3472` that ACPI
     reports as present. Several present (multi-camera designs) → you must
     set `INT3472_DEV`.
   - *I2C bus*: taken from where the sensor's I2C device sits in sysfs.
   - *Power and reset pins*: read from the kernel's GPIO consumer labels
     (`gpioinfo`) while INT3472 and the sensor driver still hold the lines —
     the power line is the one INT3472 uses for its `dvdd`/`avdd` regulator,
     the reset line the one the sensor driver requested as `reset`. Both must
     be found unambiguously; the result is cached in `/run` for later
     restarts of the service in the same boot.

If any value can't be determined, the service **stops before touching the
sensor** (the camera stays in its stock state) and logs what is missing.

To verify the values against your firmware before trusting them:

```
sudo cat /sys/firmware/acpi/tables/DSDT > dsdt.dat && iasl -d dsdt.dat   # acpica-tools
```

In `dsdt.dsl`, find the device whose `_HID` is `INT3472` and which the
sensor (`OVTI05C1`) lists in its `_DEP`. Its `_DSM` returns one 32-bit entry
per GPIO: byte 0 is the type (`0x12` = handshake / power), byte 1 the pin
on the bridge. On the PB14250 these are `0x01000112` (pin 1, handshake)
and `0x01001102` (pin 17, reset). Then run `sudo ./install.sh --force` and
check with `--check`. Toggling the wrong pins can drive unrelated lines,
so don't guess.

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
- The power-cycle sequence and its timings were only validated on the
  PB14250 with bridge firmware 84.89. On other models the values are
  discovered or configured (see [Other models](#other-models)), but the
  sequence itself is unverified there.

## Troubleshooting

- `camera-fw-workaround` log says **"intel_cvs blocked"** or **"intel_cvs
  not loaded"**: remove any `intel_cvs` blacklist in `/etc/modprobe.d/`,
  reboot.
- Camera listed but **black frames** in every app: check
  `cat /sys/class/video4linux/v4l-subdev*/name` for "Intel CVS"; if present,
  update ipu6-camera-hal (≥ 20260925).
- **No picture on the first boot after a kernel update**, with
  `Failed to open PSYS` in `journalctl -u 'v4l2-relayd@*'`: akmods built
  `intel_ipu6_psys` too late for it to autoload. The workaround loads it before
  the relay starts; to recover by hand:
  `sudo modprobe intel_ipu6_psys && sudo systemctl restart v4l2-relayd@icamerasrc`.
- **No picture although `camera-fw-workaround` says SUCCESS**, with
  `ov05c10 ... Error reading reg ...: -110` in `journalctl -k`: the bridge timed
  out when the camera was opened. The watchdog should recover it within seconds
  (`journalctl -u camera-watchdog`); turn the camera off and on in the app. By
  hand: `sudo systemctl restart camera-fw-workaround v4l2-relayd@icamerasrc`.
- **"sensor never bound"**: the bridge wedged at boot and the retries did
  not recover it — reboot.
- **"giving up before touching the sensor"**: a hardware value could not be
  determined; the log line before it says which. Set it in
  `/etc/camera-fw-workaround.conf`, then
  `sudo systemctl restart camera-fw-workaround v4l2-relayd`.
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

### Second failure mode: timeout after a good startup

Seen once so far (2026-12-29, kernel 7.3.11, fw 84.89). The power-cycle had
logged SUCCESS, but about four minutes later, probably when an app opened the
camera, the bridge timed out and there was no picture:

```
usbio-bridge 3-4:1.0: Bulk out failed: -110
ov05c10 i2c-OVTI05C1:00: Error reading reg 0x0035: -110
ov05c10 i2c-OVTI05C1:00: failed to read VTS
ov05c10 i2c-OVTI05C1:00: Runtime PM usage count underflow!
ov05c10 i2c-OVTI05C1:00: Error writing reg 0x00fd: -110
```

This is not the crash described above: the bridge stays on the USB bus (same
device number, no `USB disconnect`, `-110` instead of `-71`), and restarting
`camera-fw-workaround` and the relay recovers it without a reboot. The root
cause is unknown. The same `-110` errors *before* the SUCCESS line are routine
boot noise, which is why `camera-watchdog` only reacts to later ones.

### Kernel Oops in `usbio`

Bonus finding from the July 2026 investigation: the in-tree `usbio` driver has a
NULL-pointer Oops in `usbio_bulk_msg` when an I2C transfer races the USB
disconnect — you may see that Oops in logs from before installing this
workaround.

## License

MIT — see [LICENSE](LICENSE).
