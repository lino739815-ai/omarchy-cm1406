#!/bin/bash
# Step 01-rootfs: stage the root filesystem at /mnt/omarchy-cmed for the rest
# of the run, and do the small, permanent rootfs-level changes.
#
# On the CM1406 this mounts the stick's root (btrfs: the "@" subvolume, so the
# paths are the installed system's own). Nothing is copied: the base stick's
# Arch Linux ARM tree already is the root filesystem.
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

# Mount into $MNT and hand it over to the rest of the run: the orchestrator
# runs the steps in one shell, so the mount survives this script and the next
# steps see the same tree. It is unmounted by 08-verify (or by hand, or by a
# reboot: a USB stick left mounted in ChromeOS is harmless).
mount_root() {
  mkdir -p "$MNT"
  case "$ROOT_FS" in
    btrfs)
      cmed_have_btrfs_tools || cmed_warn "btrfs-progs missing: mounting the btrfs top level (subvolumes stay as directories)."
      if cmed_have_btrfs_tools; then
        mount -o subvol=@,noatime "$ROOT_DEV" "$MNT" 2>/dev/null ||
          mount -o noatime "$ROOT_DEV" "$MNT"
      else
        mount -o noatime "$ROOT_DEV" "$MNT"
      fi
      ;;
    ext4) mount -o noatime "$ROOT_DEV" "$MNT" ;;
    *) cmed_die "Unsupported root filesystem: $ROOT_FS" ;;
  esac
  mountpoint -q "$MNT" || cmed_die "Could not mount $ROOT_DEV on $MNT"
}

if ((CMED_DRY_RUN)); then
  cmed_info "[dry-run] would mount $ROOT_DEV ($ROOT_FS) on $MNT and prepare the target tree"
  step_mark 01-rootfs
  exit 0
fi

# A running first-boot setup on the stick writing to the same tree while we
# replace Omarchy's files would corrupt both. The marker is the CM1406
# installer's own.
ROOT_DEV="$(cmed_root_part "$DEV")"
KERN="$(cmed_kernel_part "$DEV")"
ROOT_FS="$(cmed_root_fs_type "$ROOT_DEV")"
mount_root
if [[ -e "$MNT/var/lib/tarkin/firstboot.pending" ]]; then
  cmed_die "The stick's first-boot setup never finished (var/lib/tarkin/firstboot.pending exists). Boot the stick once so it completes, then run the overlay again."
fi

# ChromeOS's kernel-module tree on the stick belongs to the kernel that will
# still be booted; make sure it is complete before replacing anything.
KVER="$(ls "$MNT"/usr/lib/modules 2>/dev/null | sort -V | tail -n1 || true)"
if [[ -z "$KVER" || ! -d "$MNT/usr/lib/modules/$KVER/kernel" ]]; then
  cmed_die "No kernel modules under $MNT/usr/lib/modules. The base stick is incomplete; make it again."
fi
state_set STICK_KVER "$KVER"
cmed_info "Stick kernel modules: $KVER"

# The base stick's ChromeOS-kernel setup (console, first boot) is what the
# overlay's session replaces. Keep its tools: they are the recovery path
# (tarkin-display terminal, tarkin-diag, run from a VT that does not exist on
# the ChromeOS kernel, but reachable from the PC). Nothing to remove yet: the
# console is disabled by step 07-console so the two never compete for DRM.

# Locales: Arch Linux ARM ships LANG=C; Omarchy's setup repairs that later, and
# doing it here keeps the installer's own output readable.
if ! grep -qs '^LANG=.*UTF-8' "$MNT/etc/locale.conf" 2>/dev/null; then
  cmed_write "$MNT/etc/locale.conf" <<'EOF'
LANG=en_US.UTF-8
EOF
fi

# /mnt/omarchy-cmed must not leak into the installed system's fstab.
if grep -qs '/mnt/omarchy-cmed' "$MNT/etc/fstab"; then
  cmed_warn "fstab already mentions $MNT; leaving it alone (fix it by hand)."
fi

# Marker: the installer's own file layout (the first-boot hook lives on the
# stick until the overlay has written the session).
mkdir -p "$MNT/var/lib/omarchy-cmed"
printf '%s\n' "$OMARCHY_CMED_REPO_VERSION" >"$MNT/var/lib/omarchy-cmed/overlay-version"
chmod 644 "$MNT/var/lib/omarchy-cmed/overlay-version"

cmed_log "Root filesystem staged on $MNT (kernel slot $KERN)"
step_mark 01-rootfs
