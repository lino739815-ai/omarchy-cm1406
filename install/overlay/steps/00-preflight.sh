#!/bin/bash
# Step 00-preflight: prove that this stick is what the overlay expects before
# anything is written. Read-only; safe to run any number of times.
#
# Checks, in order of "how annoying it would be to find out later":
#   - the base layout: a ChromeOS kernel slot and an ext4/btrfs Arch root
#   - free space for the Omarchy packages (about 4 GiB with the heavy apps skipped)
#   - the Omarchy package lists match versions.env and cover a channel Omarchy
#     serves for aarch64
#   - the Omarchy package lists match versions.env
# It also remembers the partition devices in the state file, so later steps do
# not re-derive them from a partition table that has not changed.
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
. "$HERE/lib/packages.sh"
. "$CMED_ROOT/versions.env"
state_init "$DEV"
export CMED_STATE_FILE

cmed_log "Preflight on $DEV"

KERN="$(cmed_kernel_part "$DEV")" || cmed_die "No ChromeOS kernel slot found on $DEV (neither the kernel type GUID nor a KERN-* label)."
ROOT_DEV="$(cmed_root_part "$DEV")" || cmed_die "No Arch root partition found on $DEV (no ALARM/OMARCHY ext4 or btrfs partition)."
ROOT_FS="$(cmed_root_fs_type "$ROOT_DEV")"
case "$ROOT_FS" in
  ext4|btrfs) ;;
  *) cmed_die "$ROOT_DEV has filesystem '$ROOT_FS', expected ext4 or btrfs. Is $DEV really a CM1406 stick?" ;;
esac

# The kernel slot must be large enough for a repacked ChromeOS kernel.
slot_bytes="$(blockdev --getsize64 "$KERN")"
((slot_bytes >= 24 * 1024 * 1024)) ||
  cmed_die "Kernel slot $KERN is only $((slot_bytes / 1024 / 1024)) MiB; a repacked ChromeOS kernel needs more. Make the stick again with a current base installer."

# The root must not be mounted anywhere: the overlay replaces whole trees in it.
for p in "$DEV"?*; do
  [[ -b "$p" ]] || continue
  if findmnt -rn -S "$p" >/dev/null 2>&1; then
    cmed_die "$p is mounted. Eject the stick in the Files app and run the overlay again."
  fi
done

# Free space: read it from the unmounted filesystem without mounting it.
if [[ "$ROOT_FS" == ext4 ]]; then
  avail_kb="$(dumpe2fs -h "$ROOT_DEV" 2>/dev/null | awk -F: '/Free blocks:/ {gsub(/ /,"",$2); fb=$2} /Block size:/ {gsub(/ /,"",$2); bs=$2} END { if (fb && bs) print fb * bs / 1024 }')"
else
  avail_kb=""
  cmed_warn "btrfs: free space is checked after mounting in the next step."
fi
if [[ -n "$avail_kb" ]]; then
  cmed_info "Free space on $ROOT_DEV: $((avail_kb / 1024)) MiB"
  ((avail_kb >= 3 * 1048576)) ||
    cmed_die "Only $((avail_kb / 1024)) MiB free; the Omarchy packages need about 3 GiB (4 GiB to be comfortable). Free some space or use a bigger stick."
fi

CHANNEL="${CMED_OMARCHY_CHANNEL:-stable}"
case "$CHANNEL" in
  stable|rc|edge) ;;
  *) cmed_die "CMED_OMARCHY_CHANNEL=$CHANNEL is not one of stable, rc, edge." ;;
esac
[[ -f "$CMED_ROOT/install/templates/pacman/aarch64/pacman-$CHANNEL.conf" ]] ||
  cmed_die "This release has no Omarchy $CHANNEL template for aarch64 (install/templates/pacman/aarch64)."
cmed_info "Omarchy channel: $CHANNEL"

cmed_verify_lists "$CMED_ROOT/install/lists" "$CMED_OMARCHY_BASE_SHA256" "$CMED_OMARCHY_AARCH64_SHA256"
cmed_info "Omarchy package lists match versions.env ($CMED_OMARCHY_SOURCE)"

state_set KERNEL_A_DEV "$KERN"
state_set ROOT_DEV "$ROOT_DEV"
state_set ROOT_FS "$ROOT_FS"
state_set STICK_PARTUUID "$(blkid -s PARTUUID -o value "$ROOT_DEV")"
state_set BASE_VERSION "$CMED_BASE_VERSION"
state_set OMARCHY_VERSION "$CMED_OMARCHY_VERSION"
state_set OVERLAY_VERSION "$OMARCHY_CMED_REPO_VERSION"
step_mark 00-preflight
