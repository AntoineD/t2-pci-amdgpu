# Fan control

Detail behind the rules in [CLAUDE.md](../CLAUDE.md): reasoning, measurements and failed attempts. Moved there verbatim on 2026-11-25. Measurements are on iMac20,2 unless stated.

## Fan daemon config path

`t2fanrd` has **`/etc/t2fand.conf`** (no "r") compiled in and **ignores `--config`**.
Verified: the daemon reported `low_temp: 55, high_temp: 75` matching `/etc/t2fand.conf`
byte for byte while `--config /etc/t2fanrd.conf` pointed at a file saying 60/90.
Installers before 2026-07 wrote `/etc/t2fanrd.conf`, which was never read — edits
there silently did nothing.

The section header must be `[Fan1]`, capital F — the daemon looks up `Fan{i}`.

`speed_curve = exponential` is **cubic**, over the CPU *package* temperature
(`coretemp` `temp1_input`, not per-core):

```
speed = min_speed + (max_speed - min_speed) * ((T - low_temp) / (high_temp - low_temp))^3
```

Measured on iMac20,2, 2026-07 (min 1200 / max 3600 RPM — the daemon has
logged `max_speed: 2700` on every cold-boot start since 2026-08; see below): the formula predicts 2673 RPM at
72 °C and the daemon wrote exactly 2673. With the old 55/75 band, **one** busy
thread reached 2673 RPM and **two** pinned the fan at 3600. At 8-16 threads the
package still sat at 93 °C mean / 100 °C peak *with the fan at 3600* — the chassis
cannot hold this CPU lower at any RPM, so ending the curve below ~90 °C only buys
noise. Hence the 60/90 default.

The daemon does smooth. `calc_speed()` itself is a pure function, but upstream
has fed it the mean of the last 50 temperature samples since November 2023, not
the instantaneous package temperature, which slews 47 → 86 °C in one second.
Measured 2026-10-17 with the bundled binary (the packaged build reacts faster; see [files.md](files.md)):
- An 8 s, 8-thread burst took the package 41 → 81 °C. `fan1_output` stayed at
  1200 for ~4.5 s, then rose 1203 → 1581 while the temperature held at 80–81 °C,
  and was back at 1200 ~4 s after the load stopped.
- A 3 s burst to 76 °C left it at 1200. With no smoothing the curve gives ~1427 RPM.

Upstream also reads the GPU's `/sys/class/drm/card0/device/hwmon/hwmon*/temp1_input`
and uses the higher of the two, but globs both sensors once, at startup. At
~8 s amdgpu has not registered yet, and on probe-OK boots it gets DRM minor 1, not
0. So the GPU temperature never reaches the curve at boot. That is harmless at DPM
`low` (GPU ~40 °C), and mostly under `auto` too: 5 min of full GPU load reached
64 °C edge, just over the 60 °C curve start. A local T2FanRD build
(`/usr/local/bin/t2fanrd-dev`, drop-in `90-dev.conf`, outside this repo) globs
every card and rescans; with it the fan rose on GPU heat alone in that run.

`install.sh` **reconciles** an existing `/etc/t2fand.conf` rather than skipping it.
Skipping is what let a 55/75 band survive every re-install for months. Bands this
project has shipped (`55/75`, `55/85`, in `FAN_LEGACY_BANDS`) are backed up and
rewritten; a file the daemon cannot parse (`[fan1]` header, missing thresholds) is
rewritten because none of it was reaching the daemon anyway; anything else is
treated as hand-tuning and only warned about, overridable with `--force-fan-conf`.
Add any new shipped band to `FAN_LEGACY_BANDS` when changing the default, or the
old value becomes sticky again.

## Fan loud at idle — daemon dead, not curve wrong

This section, "Fan daemon config path" above and "Fan control across suspend"
below describe applesmc kernels (7.2 and older), where t2fanrd runs. For 7.3+
see "Fan on macsmc kernels" below.

Distinguish the two loud-fan modes by whether RPM tracks the CPU at all. If RPM
ramps while the package sits flat (measured: +551 RPM over 20 s at a constant
40 °C), the daemon is not running and the SMC firmware curve is driving the fan
off chassis/ambient sensors. A wrong curve, by contrast, still follows the CPU.

Check `fan1_manual` (want `1`) and `NRestarts` (want `0`), not just
`systemctl is-active` — `Restart=always` makes a hard-failing unit report
`activating (auto-restart)` forever, and each cycle's `ExecStopPost` rewrites
`fan1_manual=0`, so the restart loop actively re-hands the fan to the SMC every
`RestartSec`. This is why every `ExecStartPre=` modprobe in the fallback `t2fanrd.service`
carries a `-` prefix: the `apple_bce` → `t2bce_core` rename in the 7.1 t2 kernel
turned one of them into a hard failure and silently cost fan control. The real
start gate is the `t2-wait-sysfs.sh` precondition, not the modprobes.

Read curve limits from the daemon's own startup log (`journalctl -u t2fanrd`,
`min_speed`/`max_speed`), not from memory. On iMac20,2 with 7.2.x t2 kernels,
all 157 starts from 2026-08-25 to 2026-10-12 21:13 logged `max_speed: 2700`,
post-resume restarts included. From the `install.sh` run at 2026-10-12 21:14 on,
five starts logged 3600 instead — installer `try-restart`s and a
`t2fanrd-resume` restart — and `fan1_max` then reads 3600 with `fan1_manual=1`;
every cold-boot start still logs 2700 (the packaged build too: 7 of 7 cold boots on
2026-10-17, while its later restarts in a boot logged 3600). Cause unknown. So neither "always 2700"
nor "3600 once the daemon holds the fan" holds. The 3600 figures in the curve
section above were measured 2026-07.

The 2700 cap is the daemon's alone. It reads `fan1_min`/`fan1_max` once, at
startup, and clamps every write to them. With the daemon stopped,
`fan1_manual=1` and `fan1_output=3600`, the SMC spun the fan to 3575–3668 RPM
while `fan1_max` read 2700 (2026-10-17). Under all-core load the fan therefore
stops ~900 RPM short of what the SMC allows.

Fixed in T2FanRD, not here: branch `fan-limits-gpu-sensor` in `~/Dev/T2FanRD`
(not upstream) adds optional `min_speed`/`max_speed` keys to `[FanN]` in
`/etc/t2fand.conf`, overriding what sysfs reports. On iMac20,2 it runs as
`/usr/local/bin/t2fanrd-dev` through
`/etc/systemd/system/t2fanrd.service.d/90-dev.conf`, which overrides
`ExecStart=` from this repo's `10-` drop-in; neither file is installed or
removed by this repo. With `max_speed=3600` it logged 3600 on every start,
the 2026-10-17 cold boot included, and an all-core burst ran the fan at
3551–3667 RPM. The packaged build ignores the key. `install.sh`'s fan-config
verdict looks only at the band, `speed_curve` and `always_full_speed`, so it
keeps the extra line, but a rewrite (legacy band, `--force-fan-conf`) drops it.
Since 2026-12-26 `install.sh --fan-daemon` replaces this set-up on macsmc kernels
(below) and retires `90-dev.conf`.

## Fan control across suspend

`t2fanrd` asserts the SMC manual-control bit (`fan1_manual`) once at startup and
thereafter only writes `fan1_output`. The T2 SMC clears that bit across S3, so
after a resume the daemon's writes are ignored, the SMC drives the fan itself,
and it runs loud until the daemon is restarted. `t2fanrd-resume.service` handles
this: `WantedBy=` + `After=` the four sleep targets, which run *after* the
resume because `suspend.target` is itself `After=systemd-suspend.service`. It
uses `systemctl try-restart` so a deliberately stopped daemon is not resurrected.

`applesmc` sysfs lives at a deep, machine-specific path
(`/sys/devices/LNXSYSTM:00/LNXSYBUS:00/PNP0A08:00/device:NN/APP0001:00/`). Use
`/sys/bus/acpi/devices/APP0001:*/` instead — flat and stable. A `*` glob spans
one path component only, so `/sys/devices/*/APP0001:*/` never matches.

## Fan on macsmc kernels (t2 7.3+)

The t2 kernels from 7.3 on bind the SMC (ACPI `APP0001`) with `macsmc_acpi`
(linux-t2-patches 3001–3014): `macsmc_core`, plus `macsmc_hwmon` (the fan, 83
temperatures and 45 powers on iMac20,2), `rtc_macsmc`, `macsmc_power` and
`macsmc_wdt`. The applesmc sections above do not apply there: no `fan1_manual`,
no `fan1_output`.

- **applesmc must not load.** On 7.3.3-310.t2 its probe failed with `-EIO`
  after 54 s, and its init with `driver init failed (ret=-5)` after 107 s, while
  it polled the ports macsmc drives. Its loader hung for as long, and
  `t2fanrd` (`After=applesmc-late`) started at 114 s, only to loop on the
  `fan1_manual` wait. `t2-applesmc.conf` blacklists the DMI autoload on every
  kernel. `applesmc-late` loads it explicitly, behind
  `ExecCondition=/bin/sh -c '! modinfo -n macsmc_acpi …'`. The check reads the
  running kernel's modules, not what is bound: macsmc_acpi may not have loaded
  yet when the unit starts. `install.sh` installs `t2-applesmc.conf` and
  `applesmc-late.service` only while some *installed* kernel ships `applesmc.ko`
  (`t2-facts.sh applesmc-kernels`, read from each `/lib/modules/*/modules.dep`).
  Once none does (7.3.8 and later only), it disables and retires both, and
  `t2-unit-state.sh` reports `applesmc-late` as absent, not missing.
  `t2fanrd`'s `After=applesmc-late.service` is harmless without the unit.
  After installing an older kernel that ships applesmc, re-run `install.sh`;
  `amdgpu-check.sh` warns until then.
- **By default the SMC's own curve drives the fan, and t2fanrd skips itself** (same
  check; the package drop-in needs `+`, because `ProtectKernelModules=` hides
  `/usr/lib/modules` from the sandbox). Measured 2026-11-13 on iMac20,2, 1 Hz:
  - Idle: target 1200 for 10 min, through 40 min of normal use, and for 10 min
    after a resume. The applesmc-era "loud at idle" and "loud after resume"
    did not happen; why the SMC behaves differently is unknown.
  - 8 busy threads: the target stayed at 1200 for 16 s (package ~91 °C), then
    went 1200 → 2700 in 47 s. Meanwhile the package hit 100 °C for 11 s and the
    SMC's CPU throttle key `PZ1T` read 20–97 W for 13 s. Then 2660–2740 RPM,
    package 93.9 °C mean, 4349 MHz, 130 W: the same 93/100 °C as t2fanrd at
    3600 RPM in 2026-07. Back to 1200 52 s after the load.
  - glmark2 terrain (45 W): the target stayed at 1200 for ~290 s (junction
    63–64 °C), then rose to ~2000 and peaked 14 s after the load ended. ~110 s
    later came an idle pulse to ~1900 for 35 s, with every logged temperature
    falling. A second run, logging all 128 SMC sensors, explains the shape:
    its one pulse (to 2171 for 59 s, from 8 s after the load ended) lasted
    exactly as long as an SMC power-zone event. For 29 s `PZ3T` ("Batt aux
    Throttle") read 100 and the zone targets `PZ2E` (dGPU) and `PZ3E` read 0,
    with no temperature crossing anything. It was the only such event in an
    hour of logging. The SMC's own power logic, not a sensor threshold.
  - The trigger, found 2026-11-28 (7.3.4): the SMC loses its read of
    `TG1D`/`TG1F` ("GPU Digital Die Temperature"). These read 0 normally; for
    12–23 s they read −125/−128 °C, and in the same second `PZ3T` goes to 100
    and `PZ2E`/`PZ3E` to 0. The SMC then ramps to ~1900–2050 RPM and returns
    to 1200 ~30 s after `TG1D` does. 8 of 8 pulses matched. The kernel logs
    nothing (the read is SMC-side). On a boot **without** the memory-clock
    mask (`amdgpu.ppfeaturemask=0xfff7bfff`), it came every 1–2.5 min at idle
    (GPU busy 0 %, 25 W), and the user heard it. Neither the memory-clock
    switching nor the DPM level is the cause: the errors started with mclk
    steady, and DPM `low` (sclk 300 MHz, mclk at one level) still gave 3 in
    6 min. After a power-off boot **with** the mask (`0xfff7bffd`, DPM
    `auto`): 0 in 10 min, target flat at 1200, GPU 16.6 W. On that masked
    boot, re-enabling `MEM_MVDD_SCALING`, `MEM_VDDCI_SCALING` or `DPM_UCLK`
    through `pp_features`, alone or all three, also gave 0 in 10 min each.
    But a fresh power-off boot unmasked again (17:39) gave 0 in 10 min too,
    with mclk at 625/750 MHz and 30.5 W. The user had not noticed pulses on
    the 8 unmasked boots of 2026-11-18..27 either. So the mask is not the
    cause on its own: the morning's pulses (4 h after boot) needed a second
    factor. The 2026-11-13 pulses were on masked boots.
  - The second factor is GPU load (4 h log from 2026-11-28 17:55, unmasked,
    1 Hz): all 18 `TG1D` losses fell inside two game sessions (GPU busy
    76–99 %, 52–64 W, die up to 86 °C) or in the 1–3 min after them, and
    none in the 3 h of idle that followed (die 48–53 °C). Onsets spanned a
    die temperature of 53–86 °C, so it is recent load, not a threshold.
    During a loss the SMC ramps to 2000–3100 RPM, and between losses it
    falls back to 1200 even with the die at 70–80 °C: that is the
    intermittent fan heard in games. Zones 0–2 and 4–5 stayed at throttle 0,
    and GPU power was the same with and without a loss (61.6 W at busy
    > 80 %), so nothing was throttled. Not yet tested: the mask under load.
    Load is not the only trigger: on 2026-11-30 (unmasked, boot 14:37) the
    user heard pulses at idle around 15:30, and the 4 h log from 15:36 caught
    2 losses at idle (15:36 and 15:42, die 51–52 °C, GPU 24 W, no load above
    36 % in the 5 min before), then none until 19:36 with no game played.
  The SMC reads the GPU die (`TG0D`, equal to amdgpu's edge reading). The
  packaged t2fanrd globs `card0` only, and the GPU is `card1` on iMac20,2.
- **Taking the fan from the SMC: `install.sh --fan-daemon`.** Off by default,
  remembered once given, undone with `--no-fan-daemon`. It installs
  `t2fanrd-macsmc.conf` as `t2fanrd.service.d/20-t2-macsmc.conf`, which clears
  the `ExecCondition=` above and runs `/usr/local/bin/t2fanrd-macsmc`.
  - The driver: in mainline `macsmc-hwmon.c` a target inside
    [`fan1_min`, `fan1_max`] sets the mode key to manual, 0 sets it back to
    auto, anything else is `EINVAL`. Writes need the unsafe `fan_control=1`,
    which taints the kernel (64); patch 9004 only makes `fan1_target` 0644.
    `--no-fan-daemon` leaves the parameter and the taint until the next reboot.
  - The build: branch `macsmc-fan-test-on-pr2` (4301f72) of the
    [AntoineD/T2FanRD](https://github.com/AntoineD/T2FanRD) fork, on top of
    sharpenedblade PR #2. It hands the fan back by writing 0 to `fanN_target`,
    finds the GPU on any DRM card, keeps the last GPU temperature while its
    sensor is gone, and accepts `max_speed`. Each write is clamped to the live
    `fan1_max`, which flips between 2700 and 3600 within a boot (cause
    unknown), so `max_speed=3600` cannot exceed 2700 while the SMC reports it.
  - Why not the packaged build (`0.1.2-2.20261113git4b5439a`): it supports
    macsmc, but globs `card0` only, and the GPU is `card1` on iMac20,2, so GPU
    heat would not reach the curve. On stop it writes nothing to a hwmon fan,
    which stays manual at the last RPM.
  - **The daemon's target wins over the fail-safe** (2026-12-19, 7.3.9,
    unmasked). Started during a pulse, it brought the fan from the SMC's 1898
    target to ~1200 RPM within 4 s, with `TG1D` still lost and `PZ3T` at 100.
    In a 4 h log without games, `TG1D` was lost in 24 % of the samples and no
    pulse followed: all 10 rises above 1500 RPM came with the CPU at 82–100 °C.
  - Games, with `TG1D` lost throughout, no pulse either:

    | | SMC curve, 11-28 | daemon 60/90, 12-19 | daemon 60/85, 12-26 |
    |---|---|---|---|
    | Load logged | ~21 min | ~27 min | ~8 min |
    | GPU edge, median / max | 67 / 81 °C | 79 / 84 °C | 75 / 80 °C |
    | GPU power, median | 56 W | 73 W | 69 W |
    | Fan, median / max | 1972 / 3093 RPM | 1803 / 2242 RPM | 1726 / 2493 RPM |

    The loads differ, so this does not rank the curves. At an edge of
    75–80 °C both daemon bands ran the fan at the same median (1742 and
    1760 RPM): the gain from ending the curve at 85 is not established, and
    the shipped default stays 60/90.
  - S3 (2026-12-26, 7.3.10, 12.5 min asleep): `t2fanrd-resume` restarted the
    daemon, the target stayed at 1220, and the fan read 1459 RPM for a moment
    before settling at ~1220. `TG1D`, lost before the suspend, was readable in
    all 252 samples of the 4.5 min after it.
  - Not tested: this build on an applesmc kernel, and a T2 Mac other than
    iMac20,2.
- `rtc_macsmc` is `rtc0` (patch 3009 disables the other RTCs) and set the
  system clock ~21 min fast at boot; chrony stepped it back.

