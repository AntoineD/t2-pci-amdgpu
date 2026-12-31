# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project overview

Stabilizes AMD GPU initialization on Apple T2 Intel Macs running Linux. The GPU fails to init reliably because Apple's ACPI tables lack power-resource methods the `amdgpu` driver expects, causing the PCI link to come up in an undefined state. The fix applies five ordered layers during boot: ACPI override → modprobe options → udev power pinning → PCI remove/rescan warmfix → display manager ordering.

Target hardware: iMac20,2 (i7-10700K + Navi10 / Radeon Pro 5700 XT). Should work on other T2 Macs with AMD GPUs.

## Detailed notes — read before changing an area

This file keeps the rules. The reasoning, measurements and failed attempts behind them live in `docs/`. Read the matching file before changing an area, and record new findings there, not here.

| File | Covers |
|---|---|
| `docs/gpu-boot.md` | The five layers in full: ACPI override, cold-probe mask, ASPM, DPM level, udev, tuned vs HDA audio, warmfix wait and end signals, HDMI audio gap, `imac5k_table`, 5K tiles and cursor flicker; unit ordering without udev-settle |
| `docs/fan.md` | t2fanrd config path and curve, loud-fan diagnosis, the 2700 RPM cap, suspend, macsmc kernels (7.3+) |
| `docs/s3-resume.md` | 10 s resume stall in Apple's `_PS0` methods, `t2-tbt-acpi-patch.py`, Wi-Fi off by default (`--enable-wifi`) |
| `docs/audio.md` | Stereo speaker filter and +40 dB mic filter (WirePlumber), how to verify them |
| `docs/files.md` | Every repo file: what it installs, when, and how the installer decides its "Action required" steps |

## Architecture — boot sequence layers

The layers must execute in this order; each depends on the previous.

1. **ACPI SSDT** (`GFXALT-multi.dsl` → `.aml`): `_PR3`/`_DSM` stubs for the GPU on four ACPI paths, matched with `CondRefOf`. Packed into `/boot/acpi_override.img`, loaded via `early_initrd=acpi_override.img` in `/boot/grub2/grubenv`. The cpio **must be uncompressed**: the kernel scans the raw initrd, and a gzipped one is skipped without error. Proof of load: `ACPI: SSDT … (v02 LH GFXALT …)` in `journalctl -k -b`. Recompile with `iasl -ve -tc GFXALT-multi.dsl`.
2. **modprobe.d**: `amdgpu.conf` sets `amdgpu.aspm=0`, `amdgpu.runpm=0`, blacklists `radeon` and sets `snd_hda_intel.power_save_controller=0`; it duplicates the GRUB params on purpose, for rescue boots. `amdgpu-navi10-imac.conf` (`ppfeaturemask=0xfff7bffd`, `PP_MCLK_DPM_MASK` cleared) is the cold-probe fix: without it the SMU hangs on `EnableAllSmuFeatures` (msg 6). It pins the memory clock at its 98 MHz boot level. Kernels with an intact `imac5k_table` start display before the SMU and do not need it (31 of 31 power-off boots). So the installer puts it in only for `1002:731B`/`106B:021A` and `1002:7319`/`106B:021B`, and only while an installed kernel's table is not intact (`t2-facts.sh imac5k-table`); otherwise it retires it. Re-run `install.sh` after installing an older or non-t2 kernel. ASPM is not the cause, and neither `amdgpu.aspm=0` nor `pcie_aspm=off` turns it off.
3. **udev**: `99-amdgpu-t2.rules` pins `power/control=on` for AMD VGA and HDMI audio, sets the DPM level on the card's `add` event (`T2_GPU_DPM` from `/etc/t2-pci-amdgpu.conf`, written by `t2-gpu-dpm.sh`, default `low`), and records amdgpu's `bind` as `AMDGPU_WARMFIX_BOUND=1` (cleared on `unbind`). HDMI audio stays awake through `power_save_controller=0` (check `runtime_status`, not `control`). tuned's `[audio]` plugin undoes that, so `install.sh` shadows each stock profile with an `[audio]` section with a marked `/etc/tuned/profiles/<name>/tuned.conf`. `99-t2-usb.rules` pins USB root hubs on: suspended T2 ports drop attach events silently.
4. **Warmfix** (`amdgpu-warmfix.service` → generated `amdgpu-pci-reset-load.sh`): oneshot before the display manager. Waits for amdgpu's probe of the VGA function to settle. If the GPU's own render node exists, the cold probe succeeded and the reset is skipped. Otherwise it removes `.1` then `.0`, rescans, waits up to 20 s for the render node, and retries once. It skips only on `nomodeset` without an `amdgpu.modeset=` (any value, `0` included, re-enables the probe). `Environment=AMDGPU_WARMFIX_ALWAYS_RESET=1` (exactly `1`) in a drop-in forces the reset.
5. **DM drop-in**: the installer makes the display manager `After=`/`Wants=` the warmfix.

## Rules — do not break

Warmfix:
- Test only the GPU's own `<pci dev>/drm/renderD*`, never the global `/dev/dri/renderD*`: i915 or an eGPU publishes there too and would mask a dead dGPU.
- Never write `remove` while `amdgpu_pci_probe()` is in flight: it oopses in `vcn_v2_0_sw_fini` and wedges the boot. Neither the `driver` symlink nor udev's `DRIVER=` can gate this; both exist before the probe runs. Settled means DRM nodes, or no `driver` link with amdgpu `live` and the device off the deferred-probe list, held for 1.5 s. The bind record, the kernel's fbdev line and its `probe with driver amdgpu failed` line end the wait early. Deadlines run on `/proc/uptime`, not a poll count.
- Do not test `/sys/module/apple_gmux/initstate`: a built-in gmux has no such file.
- A probe that never settles aborts the unit (exit 1), never "remove anyway": that `remove` sat in D state forever and held the display manager ~7 min. The wait shortens to 15 s once taint bit 128 (oops) is set.
- Do not fix the HDMI audio lost on reset boots by removing `.1` again and rescanning: it leaked snd_hda's IRQ handler and oopsed (hard reset). A fix must keep `snd_hda_intel` off `.1` until after the mode1 reset.
- `imac5k_table` in `amdgpu.ko` (decompress first): `nm -S` size `2b0` is broken (no terminator), `408` is intact. No userspace step recovers a boot that hits it; boot another kernel. `amdgpu-check.sh` checks every installed kernel.

Boot, GRUB and initramfs:
- No unit may order itself after `systemd-udev-settle.service`. Wait on the precondition instead, with `t2-wait-sysfs.sh` as `ExecStartPre=`.
- `10-amdgpu-warmfix.conf` uses `force_drivers`. Every name must be a real `.ko` (`modinfo -n <name>`), or `dracut -f` fails (`pcieport` did). Do not add `apple_gmux`: it moved the failing probe into the initramfs and made boots worse.
- The real GRUB config is `/boot/grub2/grub.cfg`, even on EFI. Never overwrite `/boot/efi/EFI/fedora/grub.cfg`, a `configfile` stub. With BLS, cmdline params go in with `grubby --update-kernel=ALL --args=...`.
- `uninstall.sh --all` keeps `acpi_override.img` while GRUB or a BLS entry still names it: a missing `early_initrd` file makes EFI GRUB load no initramfs at all. Clearing it needs `grub2-editenv - unset early_initrd`.
- Never leave a backup or renamed copy in `/etc/environment.d/`: pam_env reads every file there whatever its suffix, so a `.bak` stays active. `backup()` puts those in `/var/lib/t2-pci-amdgpu/backup/environment.d/`.
- `install_file` must leave identical files untouched; rewritten mtimes bring back spurious dracut and reboot steps.

Fan:
- t2fanrd reads only `/etc/t2fand.conf` (no "r") and ignores `--config`. The section header is `[Fan1]`. Add every shipped band to `FAN_LEGACY_BANDS` when changing the default.
- Judge the daemon by `fan1_manual` and `NRestarts`, not `systemctl is-active`. Every `ExecStartPre=` modprobe keeps its `-` prefix.
- Reach applesmc sysfs through `/sys/bus/acpi/devices/APP0001:*/`.
- On macsmc kernels (t2 7.3+), applesmc must not load. By default t2fanrd skips itself and the SMC's own curve drives the fan. `install.sh --fan-daemon` (remembered by its `20-t2-macsmc.conf` drop-in, undone with `--no-fan-daemon`) runs `t2fanrd-macsmc` instead. Never point that drop-in at the packaged build: it misses the GPU sensor on `card1`.

Audio and tuned:
- Change the tuned template's settings only with a migration: older generated files would otherwise look user-edited.
- Capture with explicit channel maps (`front-left,front-right,rear-left,rear-right` for the speaker monitor, `aux0,aux1,aux2` for the raw mic). Without them parecord remixes, and the result misleads.
- Install the mic filter only when its LV2 limiter is present.

## Key files

- `install.sh` / `uninstall.sh`: both take `--dry-run`. The installer ends with an "Action required" block listing only outstanding steps, or "No action required". `uninstall.sh --all` also removes the ACPI image, fan config, `/etc/t2-pci-amdgpu.conf` and `/var/lib/t2-pci-amdgpu`, but keeps that directory's `backup/` subdirectory while it holds files.
- `amdgpu-reset-pci-template`: a fragment, not a script. `install.sh` substitutes `ADDR` (the GPU slot, e.g. `03:00`) and wraps it into `/usr/local/bin/amdgpu-pci-reset-load.sh`, which must stand alone.
- `install.sh` copies every `*.sh` into `/usr/local/bin`. Sourced helpers are therefore `.bash`: `t2-grub-common.bash` (GRUB facts) and `t2-tuned.bash` (tuned facts). Their functions end in `return 0` where the last test could fail, since callers run under `set -e`.
- One copy each, called from the scripts' own directory: `t2-unit-state.sh` (unit list and oneshot state), `t2-amd-nodes.sh` (DRM nodes of an AMD VGA function), `t2-facts.sh` (Navi 10 iMac IDs, each kernel's `imac5k_table` state, missing mic LV2 plugin, macsmc).
- Diagnostics: `amdgpu-check.sh` (full health check), `t2-gpu-status.sh` (snapshot), `t2-tuned-audio.sh` (what tuned does to `power_save_controller`). `t2-gpu-dpm.sh` sets the DPM level.
- `t2-tbt-acpi-patch.py`: patches the live TbtOnPCH table at install time (S3 resume fix); run with `python3`, never installed.
- `t2fanrd`: the t2linux package's build and unit win when installed, with `t2fanrd-dropin.conf` as a drop-in; otherwise the bundled binary and unit are installed. `t2fanrd-macsmc` (binary) and `t2fanrd-macsmc.conf` go in only with `--fan-daemon`.

## Testing and verification

No automated test suite — this is a system-level boot fix tested on real hardware. Verification after install + reboot:

```bash
# Check ACPI overrides loaded (journal, not dmesg: the printk buffer wraps)
journalctl -k -b | grep -E "Table Upgrade|GFXALT|TbtOnPCH"
# want: "Table Upgrade: install [SSDT-    LH-  GFXALT]", "Table Upgrade: override [SSDT-APPLE-TbtOnPCH]"

# Check resume speed: gap between these two lines was 10.1 s before the TbtOnPCH patch.
# Use the kernel's own timestamp (_SOURCE_MONOTONIC_TIMESTAMP). `-o short-monotonic`
# shows journald's receive time, and the resume lines all arrive in one burst
# (measured: 0.01 ms receive gap vs 0.677 s real).
journalctl -k -b -o json | jq -r 'select(.MESSAGE|test("Waking up from system sleep|EC: interrupt unblocked|PM: suspend exit")) | "\((._SOURCE_MONOTONIC_TIMESTAMP|tonumber)/1e6) \(.MESSAGE)"'

# Check warmfix ran successfully
sudo amdgpu-check.sh          # comprehensive health check
sudo t2-gpu-status.sh          # quick status snapshot
systemctl status amdgpu-warmfix.service
journalctl -u amdgpu-warmfix.service -b --no-pager
```

## Shell script conventions

- All scripts use `#!/usr/bin/env bash` with `set -Eeuo pipefail`, except `amdgpu-check.sh` — it is an interactive diagnostic and must report every failed probe rather than abort on the first one
- `install.sh` enables `DEBUG=1` tracing via `PS4` and `set -x`
- Colored output helpers: `say()` (cyan), `warn()` (yellow), `err()` (red)
- `install.sh` backs up existing files as `<file>.bak.YYYYMMDD-HHMMSS` before overwriting (files in `/etc/environment.d` are backed up to `/var/lib/t2-pci-amdgpu/backup/environment.d/` instead; `*.sh` scripts in `/usr/local/bin` are not backed up, the repo regenerates them; anything else there, such as `t2fanrd`, is)
- PCI slot addresses: strip domain prefix (`0000:`) to get slot root (e.g., `03:00`), but use full `0000:XX:XX.N` form in sysfs paths
