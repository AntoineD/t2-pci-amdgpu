# Slow S3 resume

Detail behind the rules in [CLAUDE.md](../CLAUDE.md): reasoning, measurements and failed attempts. Moved there verbatim on 2026-11-25. Measurements are on iMac20,2 unless stated.

## Slow S3 resume — Apple's macOS `_PS0` methods

Every resume on iMac20,2 stalled 10.08–10.14 s in the noirq phase (102 resumes,
kernels 7.1.8–7.2.8, with and without GFXALT). `pm_print_times` plus an AML
method trace (`/sys/module/acpi/parameters/trace_state=enable`, layer `0x80`,
level `0x10` — the default level floods the 256 KB printk buffer) put 10.02 s of
it in four `_PS0` calls. Each one works only `If (OSDW ())`, and Linux answers
`_OSI("Darwin")` on Apple hardware, so `OSDW` is true:
- `RP05.UPSB._PS0` 5.39 s: two `CRMW` calls plus a 0.44 s link retrain that works.
- `NHI0._PS0` 2.47 s: one `CRMW`, via `CTBT`.
- `XHC2._PS0` 1.16 s: `PCED`'s 1 s DSB2 link wait plus 150 ms.
- `RP01._PS0` 1.01 s: the Wi-Fi link wait in `LNKW`. `_PS3` costs another 1.01 s on suspend.

`CRMW` reads through the UPSB PCIe2CIO mailbox (config `0x530`, the same layout
as `PCIE2CIO_CMD` in the kernel's `icm.c`), and the mailbox never answers: 15 of
15 `CIOR` timed out at 394 ms. Nothing was ever written. XHC2's wait never sees
DSB2's training bit clear, although `lspci` shows DSB2 `LLActRep-` and the link
up. `UGIO` took 0.4 ms, so the controller is already powered at resume. These
devices never runtime-suspend (`runtime_suspended_time` 0), so the methods run
only on system resume.

There is no knob to keep a PCI device in D0 across S3 (`pm_qos_no_power_off` is
not exposed for PCI). Hence `t2-tbt-acpi-patch.py`: it patches the *live*
firmware table at install time. `CRMW` becomes `Return (One)`. XHC2 `PCED`'s
second `Timer + 0x989680` becomes `+ 0`. The OEM revision goes from 0x1000 to
0x1001, because the table upgrade needs a higher one.

Once the override is active, `/sys/firmware/acpi/tables` shows the patched copy.
The patcher passes that copy through unchanged. `install.sh` re-emits it only
while `/sys/class/dmi/id/bios_version` matches `/var/lib/t2-pci-amdgpu/TbtOnPCH.bios`;
after a firmware update it leaves the table out so a boot shows the new one.

By default (since 2026-12-26; before, only with `--disable-wifi`) `install.sh`
installs `99-t2-wifi-off.rules`, which removes the `ARPT` parent
port at boot instead of patching RP01 in the DSDT. It also installs
`t2-wifi-off.conf` (blacklist `brcmfmac`): the driver otherwise probed before
the rule ran, and again after the warmfix's bus rescan re-added the port, with
a `__flush_work` WARN each time. The user of this repo does not use Wi-Fi, and
brcmfmac never bound the BCM4364 (no Apple firmware files). `--enable-wifi` leaves
both files out and is remembered in `/var/lib/t2-pci-amdgpu/wifi-enabled`.

The `pm_async=off` in `/proc/cmdline` comes from the t2 kernel's built-in
`CONFIG_CMDLINE`, not GRUB. The `Command line:` boot log line does not show it.

