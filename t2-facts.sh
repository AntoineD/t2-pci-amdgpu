#!/usr/bin/env bash
# t2-facts.sh — facts install.sh and amdgpu-check.sh both judge, in one place.
#
# Usage: t2-facts.sh navi10-imac PCI_DEVICE_DIR
#          exit 0 and print "device:subsystem_vendor:subsystem_device" when the
#          GPU is a Navi 10 iMac20,x board (5700: 731b/106b:021a, 5700 XT:
#          7319/106b:021b); exit 1 otherwise.  These need amdgpu-navi10-imac.conf
#          while an installed kernel lacks an intact imac5k_table.
#        t2-facts.sh mic-lv2-missing
#          print the packages whose LV2 file the mic filter needs and that is
#          absent, one per line (nothing when all are present)
#        t2-facts.sh applesmc-kernels [MODULES_ROOT]
#          print the installed kernels that ship the applesmc module, one per
#          line; exit 0 when there is any, 1 when none.  A kernel counts when
#          its module tree is real (modules.dep exists), so a /lib/modules
#          directory left behind by a package removal is ignored.  MODULES_ROOT
#          (default $T2_MODULES_ROOT, else /lib/modules) allows a test tree.
#        t2-facts.sh imac5k-table [MODULES_ROOT]
#          print "KVER STATE SIZE" for each installed kernel (same rules as
#          applesmc-kernels): the size in hex of amdgpu's imac5k_table, or "-",
#          and STATE intact (408), broken (2b0), absent (module read, no such
#          symbol), other (any other size) or unreadable (no amdgpu.ko, nm or
#          decompressor, or a failed read).  Exit 0 when there is a kernel and
#          all are intact, 1 otherwise.
#        t2-facts.sh macsmc
#          exit 0 when the running kernel ships macsmc_acpi (the SMC's own curve
#          then drives the fan, unless install.sh --fan-daemon).  The units keep
#          their own inline ExecCondition=.
set -Eeuo pipefail

# The mic filter's limiter: file → package.
declare -A T2_MIC_LV2=(
  [/usr/lib64/lv2/fast_lookahead_limiter-swh.lv2/plugin-Linux.so]=lv2-swh-plugins
  [/usr/lib64/spa-0.2/filter-graph/libspa-filter-graph-plugin-lv2.so]=pipewire-module-filter-chain-lv2
)

case "${1:-}" in
  navi10-imac)
    ids=""
    for f in device subsystem_vendor subsystem_device; do
      ids+="$(cat "${2:?PCI device dir}/$f" 2>/dev/null):"
    done
    case "$ids" in
      0x731b:0x106b:0x021a:|0x7319:0x106b:0x021b:) echo "${ids%:}"; exit 0 ;;
    esac
    exit 1
    ;;
  mic-lv2-missing)
    for f in "${!T2_MIC_LV2[@]}"; do
      [[ -e "$f" ]] || echo "${T2_MIC_LV2[$f]}"
    done | sort
    ;;
  applesmc-kernels)
    root="${2:-${T2_MODULES_ROOT:-/lib/modules}}"
    found=1
    for d in "$root"/*/; do
      [[ -f "${d}modules.dep" ]] || continue
      if grep -qE '(^|/)applesmc\.ko(\.[a-z0-9]+)?:' "${d}modules.dep"; then
        basename "$d"
        found=0
      fi
    done
    exit "$found"
    ;;
  imac5k-table)
    # 7.2.9-310.t2 added an iMac20,x DMI quirk table, imac5k_table, without its
    # {} terminator: 0x2b0 bytes = 2 x 344-byte entries and no sentinel, so
    # dmi_check_system() reads past it.  Depending on the build that oopses the
    # probe or boots by luck (docs/gpu-boot.md, layer 4).  7.3.3-310.t2 ships it
    # intact: 0x408 = the same two entries plus the terminator.  The cursor
    # flicker of the tiled 5K mode shows with both sizes, so the overrun does
    # not cause it.  Only those two sizes are known.
    # An intact table also means display is initialised before the SMU, which
    # is what lets amdgpu-navi10-imac.conf go.
    root="${2:-${T2_MODULES_ROOT:-/lib/modules}}"
    # The decompressed module is tens of MB: one file, removed on any exit.
    tmp=""
    trap '[[ -z "$tmp" ]] || rm -f -- "$tmp"' EXIT
    tmp="$(mktemp)" || tmp=""
    kernels=0 all_intact=1
    for d in "$root"/*/; do
      [[ -f "${d}modules.dep" ]] || continue
      kernels=$((kernels + 1))
      state=unreadable size=-
      for ko in "${d}kernel/drivers/gpu/drm/amd/amdgpu/amdgpu.ko"{,.xz,.zst}; do
        [[ -f "$ko" && -n "$tmp" ]] || continue
        case "$ko" in
          *.xz)  xz -dc -- "$ko" ;;
          *.zst) zstd -dcq -- "$ko" ;;
          *)     cat -- "$ko" ;;
        esac >"$tmp" 2>/dev/null || break
        # awk reads all of nm's output (no SIGPIPE).  A failed nm, or one that
        # lists no symbol at all, is unreadable and not "absent".
        if found="$(nm -S "$tmp" 2>/dev/null \
                    | awk '$4 == "imac5k_table" { s = $2; sub(/^0+/, "", s) }
                           END { if (!NR) exit 1; print s }')"; then
          case "$found" in
            "")  state=absent ;;
            408) state=intact size=$found ;;
            2b0) state=broken size=$found ;;
            *)   state=other size=$found ;;
          esac
        fi
        break
      done
      [[ "$state" == intact ]] || all_intact=0
      d="${d%/}"
      echo "${d##*/} $state $size"
    done
    (( kernels && all_intact )) || exit 1
    ;;
  macsmc)
    modinfo -n macsmc_acpi &>/dev/null
    ;;
  *)
    sed -n '2,/^set /p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//' >&2
    exit 2
    ;;
esac
