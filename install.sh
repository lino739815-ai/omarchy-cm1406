#!/bin/bash
# omarchy-cm1406: Omarchy on the ASUS Chromebook CM1406, from ChromeOS, no SSH.
#
# One command on the Chromebook, in ChromeOS developer mode (VT2, user chronos):
#
#   sudo bash install.sh                 # an existing CM1406 stick, or a new one
#   sudo bash install.sh --list          # what is plugged in
#   sudo bash install.sh --dry-run       # the whole plan, change nothing
#   sudo bash install.sh --fresh /dev/sdX  # build the base stick first, then overlay
#
# This is the exact combination of the two projects it grew from:
#
#   codebutnotnerd/boot-arch-linux-on-CM1406-asus-without-using-ssh
#     -> makes the stick: GPT with a ChromeOS kernel slot, Arch Linux ARM root,
#        the CM1406's own kernel modules and firmware, a devsigned kernel, and
#        the developer-mode flag that allows booting it. No SSH, no PC.
#
#   zoan37/lenovo-slim3-chromebook-omarchy
#     -> runs Omarchy on an MT8189 Chromebook where there is no UEFI: ChromeOS's
#        devkeys, the Omarchy aarch64 repositories, uwsm as a systemd unit
#        because there is no VT, seatd without VT binding, and the Mali
#        userspace the base stick already has.
#
# Which half runs is decided by what is plugged in: a stick the base installer
# already made gets the overlay only (fast, keeps its Wi-Fi and its user); an
# empty stick gets the whole thing. Nothing on ChromeOS's own disk is written.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CMED_ROOT="$HERE"
export CMED_ROOT
. "$HERE/lib/common.sh"
. "$HERE/lib/state.sh"
. "$HERE/lib/stick.sh"

CMED_TAG="omarchy-cmed-install"
CMED_LOG="/var/tmp/omarchy-cmed-install.log"
. "$CMED_ROOT/versions.env"

DO_LIST=0
DO_DRY_RUN=0
FRESH_DEV=""
BASE_ARCHIVE="${CMED_BASE_ARCHIVE:-}"

usage() {
  cat <<'USAGE'
Usage: sudo bash install.sh [options] [--] [EXTRA ARGS FOR THE BASE INSTALLER]

Runs everything from ChromeOS developer mode (VT2, Ctrl+Alt+Refresh, user
chronos, sudo). Plugs in a USB stick, ends with an Omarchy CM1406 stick.

Modes:
  (default)          Look at the USB sticks. A stick already made by
                     boot-arch-linux-on-CM1406 gets Omarchy installed on it
                     (fast: keeps its Wi-Fi, its user and its kernel modules).
                     No stick -> the wizard offers --fresh.
  --fresh /dev/sdX   Make the base stick from scratch, then install Omarchy.
                     ERASES /dev/sdX.
  --base             Stop after the base stick (Omarchy is not installed).
  --overlay          Only install Omarchy on an existing stick (same as default).
  --list             List USB disks and exit.
  --dry-run          Show the plan for both halves; download and write nothing.
  -h, --help         This help.

Environment:
  CMED_BASE_ARCHIVE=/path/to/boot-arch-linux-on-CM1406-v1.65.tar.gz
                     The base installer release to run for --fresh, instead of
                     downloading it (useful with no network or a local copy).
  CMED_PASSWORD_FILE=FILE   non-interactive: the user's password is line 1 of
                     FILE (passed to the base installer as its own
                     TARKIN_PASSWORD_FILE; keep the file root-only).
  FORCE_BOARD=1      skip the google,tarkin check (tests only).

The base installer is codebutnotnerd/boot-arch-linux-on-CM1406 (MIT), pinned to
the release named in versions.env. Its prompts are its own; answers given here
(SDDM, desktop, ...) should stay at "no desktop" because the overlay installs
Omarchy on top.
USAGE
}

PASSTHRU=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --list) DO_LIST=1; shift ;;
    --dry-run) DO_DRY_RUN=1; CMED_DRY_RUN=1; shift ;;
    --fresh) FRESH_DEV="${2:?--fresh needs a device (e.g. /dev/sda)}"; shift 2 ;;
    --base) CMED_BASE_ONLY=1; shift ;;
    --overlay) CMED_OVERLAY_ONLY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; PASSTHRU+=("$@"); break ;;
    -*) usage >&2; cmed_die "Unknown option: $1" ;;
    *) PASSTHRU+=("$1"); shift ;;
  esac
done
export CMED_DRY_RUN

# Listing is read-only (it reads /sys and lsblk), so it works without root:
# it is the first thing a stuck user runs, and it must never require sudo.
if ((DO_LIST)); then
  cmed_info "USB disks"
  for d in $(cmed_usb_disks); do
    if cmed_is_boot_stick "$d"; then
      printf '   %-10s %8s %s [CM1406 stick: %s / %s]\n' "$d" \
        "$(lsblk -dno SIZE "$d" 2>/dev/null)" "$(lsblk -dno MODEL "$d" 2>/dev/null)" \
        "$(cmed_kernel_part "$d" || echo '?')" "$(cmed_root_part "$d" || echo '?')"
    else
      printf '   %-10s %8s %s\n' "$d" "$(lsblk -dno SIZE "$d" 2>/dev/null)" "$(lsblk -dno MODEL "$d" 2>/dev/null)"
    fi
  done
  exit 0
fi

# What the run depends on is checked before anything else, and before anything
# asks for a password: a non-interactive run that cannot read its password file
# would otherwise stop an hour later, inside the base installer.
if [[ -n "${CMED_PASSWORD_FILE:-}" ]]; then
  [[ -r "$CMED_PASSWORD_FILE" ]] ||
    cmed_die "CMED_PASSWORD_FILE=$CMED_PASSWORD_FILE is not readable. A non-interactive run cannot continue without it."
fi

[[ "$EUID" -eq 0 ]] || cmed_die "Run this as root, in VT2:  sudo bash install.sh"

cmed_require_tarkin
cmed_check_chromeos
cmed_open_log "$CMED_LOG"

# --- decide the mode ---------------------------------------------------------

mode=""
dev=""
if [[ -n "$FRESH_DEV" ]]; then
  mode=both
  dev="$FRESH_DEV"
  [[ "$dev" == /dev/* ]] || dev="/dev/$dev"
  cmed_require_safe_usb "$dev"
  # The base installer's go.sh does not take --fresh as an argument: it starts
  # a fresh install by default, and only offers to resume when a half-written
  # stick from an earlier run is plugged in (answer "n" there). Saying so now
  # beats an "Unknown argument" two steps later.
  cmed_info "Base installer: $dev is erased and installed on. If it offers to resume an"
  cmed_info "  earlier install, answer no (n) to start on this stick instead."
elif [[ "${CMED_OVERLAY_ONLY:-0}" == 1 ]]; then
  mode=overlay
  for d in $(cmed_usb_disks); do
    if cmed_is_boot_stick "$d"; then dev="$d"; break; fi
  done
  [[ -n "$dev" ]] || cmed_die "No CM1406 stick found. Make one first: sudo bash install.sh --fresh /dev/sdX"
else
  mode=overlay
  for d in $(cmed_usb_disks); do
    if cmed_is_boot_stick "$d"; then dev="$d"; break; fi
  done
  if [[ -z "$dev" ]]; then
    cmed_warn "No CM1406 stick is plugged in."
    cmed_info "Plug in an empty USB stick (8 GiB or more) and run:"
    cmed_info "    sudo bash install.sh --fresh /dev/sda"
    cmed_info "Or plug in a stick already made by boot-arch-linux-on-CM1406 and run this again."
    exit 1
  fi
fi
[[ "${CMED_BASE_ONLY:-0}" == 1 ]] && mode=base

cmed_info "omarchy-cm1406 v$OMARCHY_CMED_REPO_VERSION   Omarchy v$CMED_OMARCHY_VERSION on the CM1406"
cmed_info "  stick : $dev"
cmed_info "  mode  : $mode"

# --- base half: the pinned boot-arch-linux-on-CM1406 installer ---------------

run_base() {
  local dir archive
  if [[ -n "$BASE_ARCHIVE" ]]; then
    archive="$BASE_ARCHIVE"
  else
    dir="/var/tmp/omarchy-cmed/base-v$CMED_BASE_VERSION"
    archive="$dir/CM1406.tar.gz"
    if [[ ! -f "$dir/install.sh" ]]; then
      mkdir -p "$dir"
      cmed_require_network
      cmed_info "Downloading boot-arch-linux-on-CM1406 v$CMED_BASE_VERSION"
      local url="https://github.com/codebutnotnerd/boot-arch-linux-on-CM1406-asus-without-using-ssh/archive/refs/tags/v$CMED_BASE_VERSION.tar.gz"
      cmed_fetch_resumable "$url" "$archive" || cmed_die "Could not download the base installer ($url)."
      bsdtar -xf "$archive" -C "$dir" --strip-components=1 ||
        cmed_die "Could not unpack $archive."
    fi
  fi
  if [[ -n "$BASE_ARCHIVE" ]]; then
    [[ -f "$archive" ]] || cmed_die "CMED_BASE_ARCHIVE=$archive does not exist."
    mkdir -p "/var/tmp/omarchy-cmed/base-custom"
    bsdtar -xf "$archive" -C "/var/tmp/omarchy-cmed/base-custom" --strip-components=1 ||
      cmed_die "CMED_BASE_ARCHIVE must be the release's source .tar.gz."
    dir="/var/tmp/omarchy-cmed/base-custom"
  fi
  [[ -f "$dir/install.sh" ]] || cmed_die "$dir/install.sh is missing."
  cmed_info "Running the base installer: sudo bash $dir/install.sh --no-desktop"
  cmed_info "  (--no-desktop: Omarchy replaces its Hyprland; its own installer prompts are still its own)"
  cmed_info "  (it asks which disk to erase: answer with $dev)"
  # --no-desktop skips the base installer's Hyprland/Mali first boot: the
  # overlay installs Omarchy's session instead. -wm none is implicit then.
  if ((DO_DRY_RUN)); then
    cmed_info "[dry-run] would run: bash $dir/install.sh --no-desktop --dry-run $dev"
    ( cd "$dir" && env CONFIRM_ERASE="$dev" bash install/install-usb.sh --dry-run --no-desktop "$dev" ) ||
      cmed_warn "The base installer's dry run reported something (see above)."
    return 0
  fi
  # The base installer's own non-interactive switches are passed through as the
  # environment it documents, never as new command-line inventions of ours.
  local -a envs=("CONFIRM_ERASE=$dev")
  if [[ -n "${CMED_PASSWORD_FILE:-}" ]]; then
    [[ -r "$CMED_PASSWORD_FILE" ]] || cmed_die "CMED_PASSWORD_FILE=$CMED_PASSWORD_FILE is not readable."
    envs+=("TARKIN_PASSWORD_FILE=$CMED_PASSWORD_FILE")
  fi
  # The disk is NOT an argument to the base installer's install.sh: its go.sh
  # wrapper picks the stick itself (it lists the USB disks, prompts for one,
  # then appends "$DEV" when it execs install-usb.sh). Passing the device here
  # handed install-usb.sh two devices and it died with
  #   [-] Unknown argument: /dev/sda
  # before touching anything. --fresh would be a second cause of the same
  # message (go.sh does not accept it as an argument either), so it is not
  # forwarded.
  ( cd "$dir" && exec env "${envs[@]}" bash install.sh --no-desktop "${PASSTHRU[@]}" )
}

# --- overlay half -------------------------------------------------------------

run_overlay() {
  local args=()
  ((DO_DRY_RUN)) && args+=(--dry-run)
  args+=(--yes "$dev")
  cmed_info "Running the Omarchy overlay: run-overlay.sh ${args[*]}"
  bash "$CMED_ROOT/run-overlay.sh" "${args[@]}"
}

case "$mode" in
  base)
    run_base
    cmed_info "Base stick only (--base). Omarchy was not installed."
    ;;
  both)
    if ! run_base; then
      cmed_die "The base installer stopped. The stick is not finished; run the same command again (it resumes where it stopped)."
    fi
    cmed_info "Base stick ready. Installing Omarchy on it."
    run_overlay
    ;;
  overlay)
    run_overlay
    ;;
  *)
    cmed_die "internal: unknown mode $mode" ;;
esac
