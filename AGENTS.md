# AGENTS.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A boot-time workaround (shell scripts + systemd units, no compiled code, no build system) for a firmware bug: on laptops where the OmniVision OV05C10 camera sensor sits behind a Synaptics SVP7500 USB bridge (fw 84.89, e.g. Dell Pro 14 Plus), the bridge firmware crashes at first stream-on unless the sensor was GPIO power-cycled from userspace after boot. Upstream: intel/ipu6-drivers#426. The README's "How it works, technically" section is the root-cause reference — keep it accurate if behavior changes.

## Commands

There is no build. `./tests/test-discover.sh` runs offline tests of the hardware discovery (fake sysfs + fake `gpioinfo`, no root); `./tests/test-watchdog.sh` tests the watchdog against stubbed `systemctl`/`journalctl`. Everything else needs the affected hardware:

- `sudo /usr/local/sbin/camera-fw-workaround.sh --check` (or `CAMERA_LIB_DIR=src bash src/camera-fw-workaround.sh --check` from the repo, works without root on the validated model) — prints the discovered values, touches nothing.
- `sudo ./install.sh [--force]` — installs scripts to `/usr/local/sbin/`, units to `/etc/systemd/system/`, enables and starts them (applies to the running boot, no reboot needed).
- `sudo ./uninstall.sh` — removes everything; camera is then dead until reboot.
- `systemctl status camera-fw-workaround` — success check ("SUCCESS" in log, active/exited).
- `journalctl -k` / `journalctl -u camera-fw-workaround` — debugging.
- `shellcheck install.sh uninstall.sh src/*.sh` — the scripts carry shellcheck directives where needed.

Since editing `src/` does not affect the installed copies, re-run `sudo ./install.sh` after changes to test them.

## Architecture

Four cooperating systemd pieces, strictly ordered (plus two udev rules, see below):

1. `camera-sensor-retry.service` → `src/camera-sensor-retry.sh`: retries `modprobe ov05c10` at boot because the sensor often loses a probe race against the bridge (-110). Must only ever touch the sensor module — never hot-remove IPU6/psys.
2. `camera-fw-workaround.service` → `src/camera-fw-workaround.sh`: the actual fix. Waits for the sensor to bind, detaches `ov05c10` via sysfs unbind (not `modprobe -r`, which can fail "module in use" at boot), unbinds `int3472-discrete`, GPIO power-cycles the sensor via the bridge's gpiochip (pin 1 = handshake/dvdd, pin 17 = reset, decoded from the DSDT `_DSM`), verifies via I2C chip-id read (expects `0x43…`), re-binds the driver.
3. `src/v4l2-relayd-wait.conf`: drop-in on the `v4l2-relayd@.service` *template* (not the stub `v4l2-relayd.service`, which only groups instances via PartOf) so no app can open the camera before step 2 finishes.
4. `camera-watchdog.service` → `src/camera-watchdog.sh`: follows the kernel log and restarts step 2 plus the relay when `ov05c10` logs a `-110` register error *after* step 2 last succeeded. Must have no `Requires=`/`PartOf=` on step 2 (its own restart would kill it). Must never act after a bridge disconnect/`-71` (reboot-only state, kernel oops risk), and must stay rate-limited.

udev rules: `src/99-svp7500-camera.rules` (USB autosuspend off for the bridge) and `src/71-hide-ipu6-raw.rules` (drops `uaccess` from the raw IPU6 ISYS video nodes and the ipu6 media device so desktop apps only see the relay's "Intel MIPI Camera"). The 71 rule is installed **only with the v4l2-relayd drop-in**: without the relay, libcamera in the user session needs those nodes. Its number is load-bearing (after 70-uaccess, before 73-seat-late).

## Non-obvious constraints

- **Resident `gpioset` processes are the power supply.** They live in `camera-fw-workaround.service`'s cgroup and hold the sensor's power lines. Stopping that unit cuts sensor power. Anything that kills those processes breaks the camera until restart of the unit.
- **`int3472` can only bind once per boot** (its ACPI `_DEP` consumer entries are consumed at first probe). The workaround deliberately leaves it unbound after the cycle; `ov05c10` treats all its resources as optional, so this is fine. Don't try to rebind it.
- **libgpiod v2 syntax only** (`gpioset -c CHIP line=value`); v1 syntax differs and the installer rejects v1 (detected via the `--toggle` flag).
- The bus/chip are discovered at runtime by name (`usbio-i2c.1` adapter, gpiochip whose sysfs path contains `usbio`) — never hardcode `i2c-N` or `gpiochipN` numbers.
- Timing `sleep`s in the power-cycle sequence in `camera-fw-workaround.sh` are load-bearing; don't shorten them without hardware testing.
- Hardware-specific values (INT3472 device, sensor i2c bus, bridge gpiochip, power/reset pins) live in `src/camera-discover.sh`, never inline. Precedence: `/etc/camera-fw-workaround.conf` > validated model (DMI `product_name` in `VALIDATED_PRODUCTS`, pins 1/17) > runtime discovery from `gpioinfo` consumer labels. Discovery must run **before** detaching ov05c10/INT3472 (the labels disappear after). On the validated model a discovery mismatch only warns — the validated values are hardware-tested; don't change that precedence without testing on the PB14250.
- If anything can't be resolved, the workaround must exit **before touching the sensor** (stock state, relay won't start). Never guess pins.
- The installer refuses without the `OVTI05C1:00` ACPI device or the SVP7500 bridge, and without `--force` on an unvalidated model or bridge firmware (USB `bcdDevice`) outside `AFFECTED_BRIDGE_FW`. Add a model to `VALIDATED_PRODUCTS` only after an end-to-end hardware test.
- **Tell the two bridge failures apart before acting.** `-71` / `USB disconnect` = firmware crash, only a reboot helps, don't touch the camera stack. `-110` after the workaround's SUCCESS line with the bridge still on USB = timeout, restart `camera-fw-workaround` and the relay (what the watchdog does). `-110` before SUCCESS = normal boot noise. Details: README, "Second failure mode".
- This is a temporary workaround: once fixed firmware ships via LVFS/fwupd, the repo becomes obsolete.

## Agent tool: model selection

Whenever spawning a subagent via the Agent tool, always set an explicit `model` tier rather than leaving it to inherit the default: `haiku` for simple/mechanical lookups, `sonnet` for typical research or coding, `opus` for hard reasoning, ambiguous judgment calls, or high-stakes review.
