#!/bin/bash
# Step 02-pacman: give the target a pacman that can actually install Omarchy.
#
# On a base CM1406 stick this is not a given: its pacman.conf points at Arch
# Linux ARM only, its keyring may never have been initialised (the installer
# only runs pacman-key when it has to install packages), and Omarchy's key is
# not there at all. All three are fixed here, in this order:
#
#   keyring  -> archlinuxarm-keyring (ALARM's own master keys)
#   key      -> omarchy-keyring, then lsign pkgs@omarchy.org
#   repos    -> Omarchy's aarch64 template for the channel, verbatim
#
# The channel is stable unless CMED_OMARCHY_CHANNEL says rc or edge: stable is
# the channel Omarchy's own aarch64 installer picks (install/helpers/pacman.sh,
# omarchy_pacman_default_channel), and the overlay must agree with it or the
# first `omarchy apply system` quietly moves the stick to a different channel.
#
# The templates are the ones Omarchy ships for aarch64 (default/pacman/aarch64),
# copied from the pinned Omarchy source at release time, never hand-written:
# they are what Omarchy's own ARM installer would put on the machine.
set -euo pipefail
DEV="$1"
# steps live in install/overlay/steps/, so the release root is three levels up.
# Two levels up is install/, which has no lib/: sourcing threw
# "lib/common.sh: No such file or directory" and every step died at line 1.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
CMED_ROOT="$HERE"
. "$HERE/lib/common.sh"
. "$HERE/lib/state.sh"
. "$HERE/lib/packages.sh"
. "$CMED_ROOT/versions.env"
state_init "$DEV"
export CMED_STATE_FILE

MNT="${CMED_MNT:-/mnt/omarchy-cmed}"
mountpoint -q "$MNT" || cmed_die "$MNT is not mounted. Run the overlay from the beginning (step 01-rootfs mounts it)."

# How to run pacman/keyring commands in the target: arch-chroot or chroot.
cmed_target_run "$MNT"

cmed_log "Preparing pacman in $MNT"

# 1. ALARM's keyring. The base installer's rootfs tarball ships the keyring
#    files but nothing has run pacman-key yet on most sticks.
cmed_target_keyring_init "$MNT"

# 2. Omarchy's keyring. Installing it needs a package database that has it, so
#    the Omarchy repository must already be visible; the template is written
#    first, then synced, then the keyring installed and locally signed.
TPL="$CMED_ROOT/install/templates/pacman/aarch64"
[[ -d "$TPL" ]] || cmed_die "Missing $TPL (the release is incomplete)."
CHANNEL="${CMED_OMARCHY_CHANNEL:-stable}"
case "$CHANNEL" in
  stable|rc|edge) ;;
  *) cmed_die "CMED_OMARCHY_CHANNEL=$CHANNEL is not one of stable, rc, edge." ;;
esac
[[ -f "$TPL/pacman-$CHANNEL.conf" ]] ||
  cmed_die "Missing $TPL/pacman-$CHANNEL.conf; this release only ships the channels it tested."
cmed_write_target_pacman "$MNT" "$TPL" "$CHANNEL"
state_set OMARCHY_CHANNEL "$CHANNEL"
cmed_info "pacman.conf: Omarchy $CHANNEL aarch64 + Arch Linux ARM mirror (Omarchy's own template)"

if ((CMED_DRY_RUN)); then
  printf '[dry-run] %s pacman -Sy; install omarchy-keyring; pacman-key --lsign-key 40DFB630FF42BCFFB047046CF0134EE680CAC571\n' "${run[*]}"
  step_mark 02-pacman
  exit 0
fi

# -Sy, deliberately - and the reason is written down, not assumed.
#
# Refreshing the databases without upgrading the system is a partial upgrade,
# and Arch Linux does not support partial upgrades in general. Here it is
# bounded and safe, for a reason the rest of this repo measures: this step
# installs a *keyring*, not a library chain. A keyring is data - it has no
# shared-object dependencies on the base system - so a newer keyring against an
# older rootfs cannot produce a binary that links a library that is not there.
#
# The packages that WOULD be exposed to that risk are not installed from this
# step at all. Before the 181 Omarchy packages go on, vendor/.../install-omarchy.sh
# does the full upgrade at line 412 ("Updating the rootfs (pacman -Syu) - this is
# what makes hyprland installable", then `pacman -Syu --needed` at 423). So the
# exposure window is bounded: step 02 touches the keyring, and the base is fully
# upgraded before anything links against it.
#
# That full upgrade is also why the USB build (install-usb.sh) deliberately does
# NOT upgrade - see README, "Le pacman -Syu de l'upstream a ete retire du chemin
# normal". Two different targets, two different answers, and both are argued.
#
# Do not "simplify" this to -Syu: step 02 would then upgrade every base package
# before step 03 has even checked whether the stick can hold the result.
cmed_info "Syncing the new repositories (pacman -Sy)"
"${run[@]}" pacman -Sy --noconfirm --noprogressbar ||
  cmed_die "pacman -Sy failed in the target. Check the network (curl https://pkgs.omarchy.org/aarch64/omarchy.db) and retry with --resume."
cmed_target_omarchy_key "$MNT"

# The keyring package itself comes from Arch Linux ARM; make sure it is there
# even on a stick made before this overlay existed.
if ! "${run[@]}" pacman -Qq archlinuxarm-keyring >/dev/null 2>&1; then
  cmed_info "Installing archlinuxarm-keyring"
  "${run[@]}" pacman -S --needed --noconfirm archlinuxarm-keyring || cmed_warn "archlinuxarm-keyring could not be installed; the existing keyring is used."
fi

# A stale database lock from an interrupted first boot is the single most
# common pacman failure on this stick; clear it only when no pacman runs.
if [[ -e "$MNT/var/lib/pacman/db.lck" ]] && ! pgrep -x pacman >/dev/null 2>&1; then
  cmed_warn "Removing a stale pacman lock (no pacman is running)."
  rm -f "$MNT/var/lib/pacman/db.lck"
fi

# Hyprland on this machine needs the RAM type: Omarchy's [omarchy] repo first,
# with Arch Linux ARM underneath. Verify both answer before the long step.
"${run[@]}" pacman -Sddp --print-format '%n' omarchy >/dev/null 2>&1 ||
  cmed_die "The target's pacman cannot see the 'omarchy' package. Check /etc/pacman.conf in the stick and retry with --resume."
cmed_info "omarchy is visible to the target's pacman"

step_mark 02-pacman
