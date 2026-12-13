#!/bin/bash
# Turn a boot-arch-linux-on-CM1406 stick into an Omarchy CM1406 stick.
#
# Run on the CM1406 itself, from ChromeOS developer mode (VT2, user chronos,
# sudo), with the stick plugged in. Same no-SSH model as the base installer the
# stick was made with: everything happens from the ChromeOS shell.
#
#   sudo bash run-overlay.sh --list                 # which USB sticks there are
#   sudo bash run-overlay.sh --dry-run /dev/sda     # show the plan, change nothing
#   sudo bash run-overlay.sh /dev/sda               # do it (asks before erasing)
#   sudo bash run-overlay.sh --resume /dev/sda      # continue an interrupted run
#
# It never re-partitions and never touches files outside the chosen stick:
# the base stick keeps booting if the overlay fails halfway, and running it
# again picks up at the first step that did not finish.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CMED_ROOT="$HERE"
export CMED_ROOT
# shellcheck source=/dev/null
. "$HERE/lib/common.sh"
. "$HERE/lib/state.sh"
. "$HERE/lib/stick.sh"
. "$HERE/lib/packages.sh"

CMED_TAG="omarchy-cmed-overlay"
CMED_LOG="/var/tmp/omarchy-cmed-overlay.log"

DEV=""
DO_LIST=0
RESUME=0
ASSUME_YES=0
STEPS_FROM=""
STEPS_TO=""
ONLY_STEPS=""

usage() {
  cat <<'USAGE'
Usage: sudo bash run-overlay.sh [options] /dev/sdX

Turns a USB stick made with boot-arch-linux-on-CM1406 into an Omarchy CM1406
stick. Runs on the Chromebook, in ChromeOS developer mode (VT2), as root.

Options:
  --list             List the USB disks that look like CM1406 sticks; change nothing.
  --dry-run          Run every check and print the plan; download nothing, write nothing.
  --resume           Continue an interrupted run on the same stick.
  --yes              Do not ask for the final confirmation.
  --from <step>      Start at this step (skip earlier ones even if not recorded).
  --to <step>        Stop after this step.
  --only <a,b,...>   Run just these steps, in the given order.
  -h, --help         This help.

Steps: 00-preflight 01-rootfs 02-pacman 03-packages 04-skel 05-kernel 06-session 07-console 08-verify

Nothing on ChromeOS's disk is written, except the developer-mode flag that
allows booting a USB stick (the base installer sets the same flag). Stop with
Ctrl+C before the confirmation and nothing has changed.
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --list) DO_LIST=1; shift ;;
    --dry-run) CMED_DRY_RUN=1; shift ;;
    --resume) RESUME=1; shift ;;
    --yes) ASSUME_YES=1; shift ;;
    --from) STEPS_FROM="${2:?--from needs a step}"; shift 2 ;;
    --to) STEPS_TO="${2:?--to needs a step}"; shift 2 ;;
    --only) ONLY_STEPS="${2:?--only needs a step or a comma separated list}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    -*) usage >&2; cmed_die "Unknown option: $1" ;;
    *) [[ -z "$DEV" ]] || cmed_die "Unknown argument: $1"; DEV="$1"; shift ;;
  esac
done
export CMED_DRY_RUN

STEPS=(00-preflight 01-rootfs 02-pacman 03-packages 04-skel 05-kernel 06-session 07-console 08-verify)

# A step named "00-preflight" is the file install/overlay/steps/00-preflight.sh.
# The glob used to be "%s-*.sh", which asks for "00-preflight-*.sh" and matches
# nothing: every step was reported missing.
step_script() { printf '%s/install/overlay/steps/%s.sh\n' "$CMED_ROOT" "$1"; }

list_sticks() {
  local d
  cmed_info "USB disks"
  for d in $(cmed_usb_disks); do
    if cmed_is_boot_stick "$d"; then
      printf '   %-10s %8s  %s  [looks like a CM1406 stick: kernel %s, root %s]\n' \
        "$d" "$(lsblk -dno SIZE "$d" 2>/dev/null || true)" \
        "$(lsblk -dno MODEL "$d" 2>/dev/null || true)" \
        "$(cmed_kernel_part "$d" 2>/dev/null || echo '?')" \
        "$(cmed_root_part "$d" 2>/dev/null || echo '?')"
    else
      printf '   %-10s %8s  %s\n' "$d" "$(lsblk -dno SIZE "$d" 2>/dev/null || true)" "$(lsblk -dno MODEL "$d" 2>/dev/null || true)"
    fi
  done
  return 0
}

# Listing is read-only: no root needed, so a stuck user can always see what the
# machine has plugged in.
if ((DO_LIST)); then
  list_sticks
  exit 0
fi

[[ "$EUID" -eq 0 ]] || cmed_die "Run this as root, in VT2:  sudo bash run-overlay.sh /dev/sdX"

[[ -n "$DEV" ]] || { usage >&2; exit 1; }
[[ "$DEV" == /dev/* ]] || DEV="/dev/$DEV"
[[ "$DEV" =~ ^/dev/[a-z]+$ ]] || cmed_die "$DEV is not a whole disk."

cmed_require_tarkin
# No --needs-crossystem: the overlay installs packages onto a stick that already
# boots. It never writes firmware flags, so it must not refuse to run because a
# ChromeOS firmware tool is absent. install/overlay/steps/05-kernel.sh reports
# those flags when crossystem happens to exist.
cmed_check_chromeos
cmed_require_safe_usb "$DEV"
cmed_is_boot_stick "$DEV" ||
  cmed_die "$DEV does not look like a boot-arch-linux-on-CM1406 stick (no ChromeOS kernel slot or no ext4/btrfs root). Make the base stick first: sudo bash install.sh --fresh $DEV"
# The base stick's root partition cannot be swapped for btrfs without
# re-partitioning; say so once, early, rather than at the kernel step.
cmed_have_btrfs_tools || cmed_warn "btrfs-progs is not installed in ChromeOS: a btrfs root is used as ext4-style (its top-level) and snapshots are skipped."

cmed_open_log "$CMED_LOG"
state_init "$DEV"

[[ -f "$CMED_ROOT/versions.env" ]] || cmed_die "$CMED_ROOT/versions.env is missing; this overlay is incomplete."
# shellcheck source=/dev/null
. "$CMED_ROOT/versions.env"

cmed_info "omarchy-cm1406 overlay v$OMARCHY_CMED_REPO_VERSION"
cmed_info "  stick            : $DEV"
cmed_info "  kernel slot      : $(cmed_kernel_part "$DEV" || echo '?')"
cmed_info "  root partition   : $(cmed_root_part "$DEV" || echo '?') ($(blkid -s TYPE -o value "$(cmed_root_part "$DEV")" 2>/dev/null))"
cmed_info "  Omarchy          : v$CMED_OMARCHY_VERSION (${CMED_OMARCHY_CHANNEL:-stable} aarch64)"
cmed_info "  base installer   : boot-arch-linux-on-CM1406 v$CMED_BASE_VERSION"
cmed_info "  state            : $CMED_STATE_FILE"

# A finished stick is re-checked, not redone: say it once, plainly.
if [[ -n "$(state_get STEP_08-verify 2>/dev/null)" && "$(state_get STEP_08-verify)" == done ]]; then
  cmed_warn "This stick already finished the overlay ($(state_get COMPLETED_AT)). Rerunning only re-checks; pass --from 05-kernel to redo the boot files."
fi

if ((!CMED_DRY_RUN)) && ((!ASSUME_YES)); then
  echo
  echo "This will install Omarchy on $DEV:"
  echo "  - replace the base stick's desktop plumbing (its console and first-boot setup)"
  echo "  - install about 3-4 GiB of packages into $(cmed_root_part "$DEV")"
  echo "  - repack the kernel in $(cmed_kernel_part "$DEV") (the stock image is kept on the stick)"
  echo "Nothing on ChromeOS's own disk is written. The stick keeps booting if this is interrupted."
  read -r -p "Type the device name again to continue ($DEV): " confirm
  [[ "$confirm" == "$DEV" ]] || cmed_die "Confirmation did not match. Nothing was changed."
fi

STOPPED=0
for step in "${STEPS[@]}"; do
  if [[ -n "$ONLY_STEPS" ]]; then
    [[ ",$ONLY_STEPS," == *",$step,"* ]] || continue
  else
    if [[ -n "$STEPS_FROM" ]]; then
      if [[ "$STOPPED" == 0 ]]; then
        [[ "$step" == "$STEPS_FROM" ]] || continue
        STOPPED=1
      fi
    fi
  fi
  # step_script is a FUNCTION. `$step_script` used to expand an unset variable
  # and die under `set -u` with "step_script: unbound variable" before any step
  # ran, so the overlay could never start.
  script="$(step_script "$step")"
  [[ -f "$script" ]] || script="$(ls "${script%.sh}"-*.sh 2>/dev/null | head -n1)"
  [[ -n "$script" && -f "$script" ]] || cmed_die "Missing step script for $step"
  cmed_info "[$step] $(basename "$script")"
  # Steps see the state file and log through the environment.
  CMED_STEP="$step" bash "$script" "$DEV" || {
    rc=$?
    cmed_warn "Step $step stopped with exit code $rc."
    cmed_warn "Nothing on the stick was rolled back: it still boots as it did. Fix the cause and run:"
    cmed_warn "    sudo bash run-overlay.sh --resume $DEV"
    exit "$rc"
  }
  [[ -z "$STEPS_TO" || "$step" != "$STEPS_TO" ]] || { cmed_info "Stopped after $step (--to)."; break; }
done

if step_done 08-verify; then
  state_set COMPLETED_AT "$(date -u +%FT%TZ)"
  cat <<EOF

==========================================================================
[+] Omarchy is on $DEV.

Boot it:
 1. Power the Chromebook off cleanly (ChromeOS menu), with the stick plugged in.
 2. Press the power button.
 3. At the "OS verification is OFF" screen press Ctrl+U, or choose
    "Boot from external disk".
 4. Omarchy starts by itself. The ChromeOS kernel has no console, so a
    failure shows a black screen: the recovery paths are
      - docs/RECUPERATION.md on the stick (as /var/lib/omarchy-cmed/RECOVERY.md);
      - bash scripts/set-cmdline.sh on the PC copy of the base installer;
      - the stock kernel kept at var/lib/omarchy-cmed/stock-kernel.bin.

Everything can be redone:    sudo bash run-overlay.sh --resume $DEV
Boot files only:             sudo bash run-overlay.sh --from 05-kernel $DEV
Back to ChromeOS:            power off, unplug the stick, power on.
Log: $CMED_LOG
==========================================================================
EOF
fi
