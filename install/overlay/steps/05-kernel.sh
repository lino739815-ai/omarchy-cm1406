#!/bin/bash
# Step 05-kernel: give depthcharge a kernel that starts Omarchy.
#
# The ChromeOS kernel partition of the stick is a vboot keyblock around one
# FIT image. depthcharge only starts a keyblock signed by the developer keys,
# with the kernel command line replaced: that is exactly what the base
# installer does (futility vbutil_kernel --repack) and what happens again here,
# because the command line is the only place a ChromeOS board can be told to
# boot with VTs, cgroups and the rest of what a desktop needs.
#
# Only the command line changes here; the FIT image and its modules stay the
# ChromeOS kernel the base stick was built with, so Wi-Fi, the Mali GPU (kbase)
# and the panel keep working exactly as they did before the overlay.
#
# Backups: KERNEL_A_DEV's old image is kept on the stick at
# /var/lib/omarchy-cmed/stock-kernel.bin (64 MiB or less), so a bad repack can
# be undone from ChromeOS without a PC.
set -euo pipefail
DEV="$1"
# steps live in install/overlay/steps/, so the release root is three levels up.
# Two levels up is install/, which has no lib/: sourcing threw
# "lib/common.sh: No such file or directory" and every step died at line 1.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
CMED_ROOT="$HERE"
. "$HERE/lib/common.sh"
. "$HERE/lib/state.sh"
. "$HERE/lib/stick.sh"
. "$CMED_ROOT/versions.env"
state_init "$DEV"
export CMED_STATE_FILE

MNT="${CMED_MNT:-/mnt/omarchy-cmed}"
KERN="$(cmed_kernel_part "$DEV")"
[[ -b "$KERN" ]] || cmed_die "Kernel slot not found on $DEV."
KEEP_DIR="$MNT/var/lib/omarchy-cmed"
BACKUP="$KEEP_DIR/stock-kernel.bin"

# The base installer's command line, plus one explicit statement: cgroup v2,
# which systemd's user manager and every desktop unit expect. chromeos-6.6
# already boots unified, so this changes nothing on a current stick and keeps
# it true on an older kernel. The ChromeOS kernel has no VT driver, so there
# is no console to add: the session is started as a unit, not from a tty.
CMED_OVERLAY_CMDLINE="$CMED_CMDLINE systemd.unified_cgroup_hierarchy=1"

cmed_log "Repacking the ChromeOS kernel for $KERN"

if ((CMED_DRY_RUN)); then
  cmed_info "[dry-run] would back $KERN up to $BACKUP and repack it with the devkeys"
  cmed_info "[dry-run] command line: $CMED_OVERLAY_CMDLINE"
  step_mark 05-kernel
  exit 0
fi

mountpoint -q "$MNT" || cmed_die "$MNT is not mounted. Run the overlay from the beginning."

WORK="$(mktemp -d /var/tmp/omarchy-cmed-kernel.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

dd if="$KERN" of="$WORK/stock.bin" bs=1M status=none
[[ -s "$WORK/stock.bin" ]] || cmed_die "Could not read $KERN."

# Keep the stock image on the stick once. It is what makes a bad command line
# recoverable without a second computer.
if [[ ! -s "$BACKUP" ]]; then
  dd if="$WORK/stock.bin" of="$BACKUP" bs=1M conv=fsync status=none
  cmed_info "Stock kernel kept at $BACKUP"
fi

printf '%s\n' "$CMED_OVERLAY_CMDLINE" >"$WORK/cmdline"
futility vbutil_kernel --repack "$WORK/kernel.bin" \
  --oldblob "$WORK/stock.bin" \
  --keyblock "$CMED_DEVKEYS_DIR/kernel.keyblock" \
  --signprivate "$CMED_DEVKEYS_DIR/kernel_data_key.vbprivk" \
  --config "$WORK/cmdline" --flags 0
futility vbutil_kernel --verify "$WORK/kernel.bin" >/dev/null ||
  cmed_die "The repacked kernel does not verify; nothing was written to $KERN."
(( $(stat -c %s "$WORK/kernel.bin") <= $(blockdev --getsize64 "$KERN") )) ||
  cmed_die "The repacked kernel is bigger than $KERN. This should not happen; the stock image is in place."

# Write, then read back and compare: a stick that fails halfway through this
# would be unbootable, so it is the one write that is verified byte for byte.
dd if="$WORK/kernel.bin" of="$KERN" bs=1M conv=fsync status=none
sync
ksize="$(stat -c %s "$WORK/kernel.bin")"
dd if="$KERN" of="$WORK/readback.bin" bs=1M count=$(( (ksize + 1048575) / 1048576 )) status=none
head -c "$ksize" "$WORK/readback.bin" >"$WORK/readback.trim"
[[ "$(cmed_sha256_of "$WORK/kernel.bin")" == "$(cmed_sha256_of "$WORK/readback.trim")" ]] ||
  cmed_die "The kernel read back from $KERN differs from what was written. Try another USB port or stick; the stock image is at $BACKUP."
futility vbutil_kernel --verify "$WORK/readback.trim" >/dev/null ||
  cmed_die "$KERN does not verify after writing; the stock image is at $BACKUP."
cmed_info "Kernel written and verified on $KERN (flags 0, devkeys, VT-less command line)"

# ChromeOS's own boot flag: developer-mode USB boot of devsigned kernels. The
# base installer sets it and it survives a powerwash-free life; setting it
# again is harmless. A flag that reads back wrong is reported, not forced: a
# managed Chromebook can refuse it, and the boot instructions say what to do
# then (Ctrl+U at the developer screen is the same flag).
if command -v crossystem >/dev/null 2>&1; then
  # Newer firmware calls it dev_boot_external, older ones dev_boot_usb, and
  # which one exists is not something to guess: ask crossystem about both and
  # set every name it knows, the way boot-arch-linux-on-CM1406's
  # tarkin_usb_boot_flags/tarkin_enable_usb_boot do. Setting the one the
  # firmware does not have is a silent no-op; setting only the wrong one is
  # the failure this avoids.
  flags=()
  for f in dev_boot_external dev_boot_usb; do
    crossystem "$f" >/dev/null 2>&1 && flags+=("$f")
  done
  if ((${#flags[@]} == 0)); then
    cmed_warn "crossystem knows neither dev_boot_external nor dev_boot_usb: cannot check USB boot."
  else
    for f in "${flags[@]}"; do
      crossystem "$f=1" >/dev/null 2>&1 || true
    done
  fi
  crossystem dev_boot_signed_only=0 >/dev/null 2>&1 || true
  usb_boot=""
  for f in "${flags[@]}"; do
    usb_boot+="$f=$(crossystem "$f" 2>/dev/null || echo unknown) "
  done
  signed_only="$(crossystem dev_boot_signed_only 2>/dev/null || echo unknown)"
  cmed_info "USB boot: ${usb_boot:-unknown}dev_boot_signed_only=$signed_only"
  if ((${#flags[@]})) && [[ "$(crossystem "${flags[0]}" 2>/dev/null || echo 0)" != 1 ]]; then
    cmed_warn "ChromeOS did not accept ${flags[0]}=1. The stick still boots with Ctrl+U at the developer screen;"
    cmed_warn "a managed Chromebook can refuse USB boot entirely (the base installer would have hit the same wall)."
  fi
fi

# Kernel modules: keep the directory name the running kernel expects. The
# overlay never removes modules; it only complains if the directory the
# repacked kernel needs is missing.
KVER="$(state_get STICK_KVER)"
if [[ -n "$KVER" && ! -d "$MNT/usr/lib/modules/$KVER" ]]; then
  cmed_die "Modules for $KVER are missing on the stick; step 03 must not have removed them. Nothing else was changed."
fi

state_set KERNEL_REPACKED_AT "$(date -u +%FT%TZ)"
step_mark 05-kernel
