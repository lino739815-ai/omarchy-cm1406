#!/bin/bash
# Step 07-console: the way back in.
#
# A ChromeOS kernel has no VT: when a session does not come up, there is no
# tty to press Ctrl+Alt+F3 on, and the reviewer's realistic recovery paths are
# (a) a cage+foot terminal on the panel, and (b) booting a rescue stick. The
# base installer already ships (a) as tarkin-console; this step keeps it as
# omarchy-console@<user>, disabled by default, and turns it into the recovery
# mode the overlay's boot menu can select.
#
# It also leaves the base installer's diagnostics intact (tarkin-diag,
# tarkin-gpu-check, check-usb.sh on the PC side), because they know this board
# better than anything the overlay could grow.
set -euo pipefail
DEV="$1"
# steps live in install/overlay/steps/, so the release root is three levels up.
# Two levels up is install/, which has no lib/: sourcing threw
# "lib/common.sh: No such file or directory" and every step died at line 1.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
CMED_ROOT="$HERE"
. "$HERE/lib/common.sh"
. "$HERE/lib/state.sh"
. "$CMED_ROOT/versions.env"
state_init "$DEV"
export CMED_STATE_FILE

MNT="${CMED_MNT:-/mnt/omarchy-cmed}"
mountpoint -q "$MNT" || cmed_die "$MNT is not mounted. Run the overlay from the beginning (step 01-rootfs mounts it)."
U="$(cmed_stick_user "$MNT")"

cmed_log "Recovery console"

# The console's script is this release's own (installed in step 06), so its
# behaviour cannot drift with the base installer's /etc/tarkin/console.env.
if [[ -x "$MNT/usr/local/libexec/omarchy-cmed/console" ]]; then
  cmed_info "Recovery console: /usr/local/libexec/omarchy-cmed/console (cage + foot, pixman)"
else
  cmed_die "The recovery console script is missing; the release is incomplete."
fi
if [[ ! -x "$MNT/usr/bin/cage" || ! -x "$MNT/usr/bin/foot" ]]; then
  cmed_warn "cage/foot are missing on the stick: the recovery console would not start. Install them with: pacman -S cage foot (the base installer's --no-pkgs path skips them)."
fi

if ((!CMED_DRY_RUN)); then
  # The console must not be stopped by the desktop's Conflicts= the other way
  # round: enabling it in step 06 was already undone, so make the intent
  # explicit and harmless if a user switch reorders things.
  rm -f "$MNT/etc/systemd/system/multi-user.target.wants/omarchy-console@$U.service"
  # The base installer's own switcher wrote these; they would make it think
  # XFCE/SDDM owns the display and refuse, and their default.target is not
  # used by the overlay (multi-user.target is unchanged).
  rm -f "$MNT/etc/systemd/system/display-manager.service"
  rm -f "$MNT/etc/tarkin/display-owner"
  # A second, weaker escape hatch on the PC: the overlay's own tarball keeps the
  # stock ChromeOS kernel image, and the recovery guide is on the stick.
  if [[ -f "$CMED_ROOT/docs/RECUPERATION.md" ]]; then
    install -D -m 644 "$CMED_ROOT/docs/RECUPERATION.md" "$MNT/var/lib/omarchy-cmed/RECOVERY.md"
  else
    cmed_warn "docs/RECUPERATION.md is missing from the release; no recovery guide on the stick."
  fi
fi

step_mark 07-console
