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
Usage: sudo bash install.sh [options]

Runs everything from ChromeOS developer mode (VT2, Ctrl+Alt+Refresh, user
chronos, sudo). Plug in a USB stick; it ends up an Omarchy CM1406 stick.

Modes:
  --fresh /dev/sdX   Make the stick from scratch, with Omarchy on it.
                     ERASES /dev/sdX. This is the normal path.
  (default)          A stick already made by boot-arch-linux-on-CM1406, before
                     Omarchy existed: Omarchy is installed on it without
                     rewriting it (keeps its Wi-Fi, its user, its kernel).
  --base             Write the stick but stop before the desktop (no Omarchy).
  --overlay          Same as the default: Omarchy onto an existing stick.
  --list             List USB disks and exit.
  --dry-run          Show the plan; download and write nothing.
  -h, --help         This help.

Environment:
  CMED_PASSWORD_FILE=FILE   non-interactive: the user's password is line 1 of
                     FILE (passed to the installer as TARKIN_PASSWORD_FILE).
  FORCE_BOARD=1      skip the google,tarkin check (tests only).

What runs is the reference installer itself (codebutnotnerd/boot-arch-linux-on-
CM1406, MIT), copied into this release under vendor/. Its boot sequence is
unchanged; only the two steps that would have installed Arch's desktop are
replaced, by Omarchy. It keeps its own prompts: when it asks which disk to
erase, answer with the same device you passed to --fresh. Answer "no" (n) if it
offers to resume an old install you do not want.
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
# The full path writes the ChromeOS firmware flags (dev_boot_external /
# dev_boot_usb), so crossystem really is required here. The overlay does not ask
# for it: see cmed_check_chromeos.
cmed_check_chromeos --needs-crossystem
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
  cmed_info "Installer: $dev will be erased and installed on."
  cmed_info "  It asks which disk itself: answer $dev."
  cmed_info "  If it offers to resume an earlier install, answer no (n) to start on this stick instead."
elif [[ "${CMED_OVERLAY_ONLY:-0}" == 1 || 1 -eq 1 ]]; then
  # (the two branches below used to be the same loop written twice; the only
  # difference was the message when nothing was found)
  mode=overlay
  cmed_select_boot_stick || exit 1
fi
[[ "${CMED_BASE_ONLY:-0}" == 1 ]] && mode=base

cmed_info "omarchy-cm1406 v$OMARCHY_CMED_REPO_VERSION   Omarchy v$CMED_OMARCHY_VERSION on the CM1406"
cmed_info "  stick : $dev"
cmed_info "  mode  : $mode"

# --- the stick itself: the vendored boot-arch-linux-on-CM1406 installer ------
#
# This is the code that boots on this machine, and it is here, in the release,
# not downloaded and wrapped. Its own sequence (repack the ChromeOS kernel with
# the devkeys, wipe_old_signatures, cgpt -S 1 -T 1 -P 15, root=PARTUUID=%U/
# PARTNROFF=1) is what the firmware accepts; the only things this release
# changes inside it are the two places that mention Arch:
#
#   - the package step installs Omarchy (install-omarchy.sh) instead of
#     wpa_supplicant/cage/foot/nano;
#   - the session step installs Omarchy's session (install-session.sh) instead
#     of enabling tarkin-console.
#
# Everything else is upstream, byte for byte, and says so in
# vendor/boot-arch-linux-on-CM1406/ORIGINE.md.

run_base() {
  local dir="$CMED_ROOT/vendor/boot-arch-linux-on-CM1406"

  # CMED_BASE_ARCHIVE used to let a user point at their own copy of the base
  # installer. It is refused rather than ignored: this release only works with
  # its vendored copy, whose boot sequence is the one that was tested, and
  # silently using a different one is how a support session becomes guesswork.
  if [[ -n "$BASE_ARCHIVE" ]]; then
    cmed_die "CMED_BASE_ARCHIVE is no longer used: this release runs its own vendored copy (vendor/boot-arch-linux-on-CM1406), which is the sequence that was tested on the machine. Unset the variable and run the same command."
  fi

  [[ -f "$dir/install.sh" ]] ||
    cmed_die "The vendored base installer is missing ($dir/install.sh). This release is incomplete: do not continue."
  [[ -f "$dir/install/go.sh" ]] ||
    cmed_die "The vendored base installer is incomplete ($dir/install/go.sh)."

  # From here on the release's own files are read from a directory that does
  # not move, so a reboot or a resume finds them again.
  local stage="/var/tmp/omarchy-cmed/base-omarchy"
  rm -rf "$stage"; mkdir -p "$stage"
  cp -a "$dir/." "$stage/"

  cmed_info "Running the Omarchy installer: sudo bash $stage/install.sh --no-desktop"
  cmed_info "  (the reference installer's own boot sequence, with Omarchy in place of Arch)"
  cmed_info "  (it asks which disk to erase: answer with $dev)"

  # The payload: every file the two hooks need. It has to be a directory at a
  # fixed path, not variables: the reference installer calls in_chroot, which
  # runs `env -i`, so nothing survives into the chroot.
  #
  # It is placed next to the reference installer's own work (/var/tmp, its
  # WORK), and install-usb.sh copies it under $MNT at the package step, which
  # is the only place that can reach the stick's filesystem.
  # The reference installer downloads the Arch Linux ARM rootfs (~800 MiB) unless
  # it finds the tarball by itself. Its go.sh looks in /var/tmp and in the
  # Downloads folders, but NOT next to its own files - and the place a user
  # naturally drops an image to "integrate" it is exactly there, beside the
  # archive they extracted.
  #
  # So it is put where go.sh already looks. Copy, not move: the stage directory
  # must stay usable if this attempt is abandoned. A user who does nothing
  # downloads as before; nothing changes for them.
  # A rootfs image sitting beside the extracted release is used IN PLACE, by
  # path, not copied to /var/tmp first.
  #
  # It used to be copied: `cp -f "$img" /var/tmp/ArchLinuxARM-aarch64-latest.tar.gz`.
  # That is ~800 MiB written for nothing - the reference installer accepts
  # `--alarm <file>` and reads the archive where it is. Measured on this
  # machine: 1.1 s for the copy, which is not the reason an install is slow,
  # but it is also 1.1 s of a drive that is about to be erased, and a second
  # copy that can be truncated without anyone noticing.
  #
  # The path is absolute (readlink -f) because the reference installer runs
  # after a `cd "$stage"`, so a relative path would point somewhere else by
  # the time it is read. It is passed as `--alarm <path>` through PASSTHRU -
  # the reference installer's own option - so nothing new has to be understood
  # by go.sh or install-usb.sh: they already accept a local file there.
  local img
  for img in "$dir/ArchLinuxARM-aarch64-latest.tar.gz" \
             "$dir"/../ArchLinuxARM-aarch64-latest.tar.gz; do
    if [[ -f "$img" ]]; then
      # -s, not -f: an empty file is found by -f and then fails during the
      # extraction, hours in.
      if [[ ! -s "$img" ]]; then
        cmed_warn "The rootfs beside the archive ($img) is empty; it will be downloaded instead."
        break
      fi
      # A .md5 must sit next to it: install-usb.sh refuses an unchecked
      # archive now, and go.sh already refused one it found by itself. Saying
      # it here, before anything is written, is the difference between a
      # message the user can act on and a refusal three steps later.
      if [[ ! -s "$img.md5" ]]; then
        cmed_warn "Found the rootfs beside the archive but no $img.md5 beside it."
        cmed_warn "  The Arch Linux ARM mirrors publish both files; download the .md5 too."
        cmed_warn "  Without it the archive cannot be checked, and the install will refuse it."
        break
      fi
      CMED_ALARM_SOURCE="$(readlink -f "$img")"
      cmed_info "Found the rootfs beside the archive: using it where it is"
      cmed_info "  $CMED_ALARM_SOURCE (not copied: the installer reads it in place)"
      cmed_info "  its .md5 will be checked before anything is written"
      # --alarm is the reference installer's own option (it takes a file or a
      # URL). PASSTHRU carries it to go.sh and then to install-usb.sh.
      PASSTHRU+=(--alarm "$CMED_ALARM_SOURCE")
      break
    fi
  done

  local payload=/var/tmp/omarchy-cmed-payload
  rm -rf "$payload"; mkdir -p "$payload"
  cp -a "$dir/omarchy/." "$payload/"
  printf '%s\n' "$CMED_OMARCHY_VERSION" >"$payload/OMARCHY_VERSION"
  printf '%s\n' "$CMED_OMARCHY_CHANNEL" >"$payload/OMARCHY_CHANNEL"
  printf '%s\n' "alarm" >"$payload/INSTALL_USER"
  printf '%s\n' "$OMARCHY_CMED_REPO_VERSION" >"$payload/OVERLAY_VERSION"
  chmod -R a+rX "$payload"

  if ((DO_DRY_RUN)); then
    cmed_info "[dry-run] would run: bash $stage/install.sh --no-desktop --dry-run"
    ( cd "$stage" && env CONFIRM_ERASE="$dev" \
        bash install/install-usb.sh --dry-run --no-desktop "$dev" ) ||
      cmed_warn "The installer's dry run reported something (see above)."
    return 0
  fi

  # Where downloaded packages are kept between runs. On the ChromeOS side, next
  # to the rootfs download, so that `--fresh` (which reformats the stick) does
  # not destroy the cache: the second stick then downloads no package at all.
  # Exported explicitly rather than relying on inheritance through go.sh.
  export CMED_PKG_STORE="${CMED_PKG_STORE:-/var/tmp/tarkin-install/packages}"

  local -a envs=("CONFIRM_ERASE=$dev")
  if [[ -n "${CMED_PASSWORD_FILE:-}" ]]; then
    [[ -r "$CMED_PASSWORD_FILE" ]] || cmed_die "$CMED_PASSWORD_FILE is not readable."
    envs+=("TARKIN_PASSWORD_FILE=$CMED_PASSWORD_FILE")
  fi

  # The disk is not an argument. go.sh lists the USB disks, prompts for one,
  # then appends "$DEV" itself when it execs install-usb.sh. Passing it as well
  # gave install-usb.sh two devices and it died with
  #   [-] Unknown argument: /dev/sda
  # That is the error this rewrite exists to make impossible: there is no
  # wrapper left to add a second device.
  ( cd "$stage" && exec env "${envs[@]}" bash install.sh --no-desktop "${PASSTHRU[@]}" )
}

# --- overlay half -------------------------------------------------------------

# Which stick is being written. Never a guess.
#
# The previous code took the FIRST USB disk that looked like a CM1406 stick and
# moved on. With one stick plugged in that is harmless; with two it silently
# picks whichever the kernel enumerated first, which is not a decision the user
# made and not one they can see. A stick carries a whole install, and picking
# the wrong one costs an hour.
#
# So: exactly one candidate is used and named; several candidates are listed and
# the run stops until the user says which. The stick is also shown by identity
# (size, and the PARTUUID of its root) rather than only by device name, because
# /dev/sda is a position, not a thing.
cmed_select_boot_stick() {
  local d
  local -a found=()
  for d in $(cmed_usb_disks); do
    if cmed_is_boot_stick "$d"; then found+=("$d"); fi
  done
  if ((${#found[@]} == 0)); then
    cmed_warn "No CM1406 stick is plugged in."
    cmed_info "Plug in an empty USB stick (8 GiB or more) and run:"
    cmed_info "    sudo bash install.sh --fresh /dev/sda"
    cmed_info "Or plug in a stick already made by boot-arch-linux-on-CM1406 and run this again."
    return 1
  fi
  if ((${#found[@]} == 1)); then
    dev="${found[0]}"
    cmed_info "Stick: $dev ($(cmed_describe_stick "$dev"))"
    return 0
  fi
  # More than one: the user decides. No default, no first-in-the-list.
  cmed_warn "More than one CM1406 stick is plugged in. Which one?"
  local i=1
  for d in "${found[@]}"; do
    cmed_info "  $i) $d  ($(cmed_describe_stick "$d"))"
    i=$((i + 1))
  done
  local answer
  if [[ ! -t 0 ]]; then
    cmed_die "Refusing to guess with ${#found[@]} sticks plugged in. Plug in only the one to write, or pass it explicitly."
  fi
  while :; do
    read -r -p "Number (1-${#found[@]}), or Ctrl+C to stop: " answer || return 1
    [[ "$answer" =~ ^[0-9]+$ ]] || continue
    (( answer >= 1 && answer <= ${#found[@]} )) || continue
    dev="${found[answer-1]}"
    break
  done
  cmed_info "Selected: $dev ($(cmed_describe_stick "$dev"))"
  return 0
}

run_overlay() {
  local args=()
  ((DO_DRY_RUN)) && args+=(--dry-run)
  # --yes only when nobody can be asked.
  #
  # It used to be passed unconditionally, which disabled the confirmation that
  # run-overlay.sh implements (type the device name again) - a safety check that
  # was written, tested, and then never reached from the only path that calls
  # it. On a terminal the user is asked; when stdin is not a terminal there is
  # nobody to ask, and the choice was already made explicit above.
  [[ -t 0 ]] || args+=(--yes)
  args+=("$dev")
  cmed_info "Running the Omarchy overlay: run-overlay.sh ${args[*]}"
  bash "$CMED_ROOT/run-overlay.sh" "${args[@]}"
}

# run_base is not "the base half" any more: it is the whole install. The
# vendored installer makes the stick AND puts Omarchy on it, at the two points
# where upstream would have installed Arch's desktop packages. Adding the
# overlay afterwards would install Omarchy twice, over itself, from a second
# copy of the same lists — which is exactly the kind of second path that used
# to disagree with the first.
case "$mode" in
  base)
    run_base
    cmed_info "Stick written with --base: the installer ran to the end."
    cmed_info "  (--base stops before the desktop; without it, Omarchy is installed too)"
    ;;
  both)
    if ! run_base; then
      cmed_die "The installer stopped. The stick is not finished: run the same command again (it resumes where it stopped)."
    fi
    cmed_info "Stick ready: Omarchy is installed on it."
    ;;
  overlay)
    # An existing stick made by the reference project, before this release
    # existed. It has no Omarchy, so the overlay brings it up to date without
    # rewriting the stick.
    cmed_info "Stick already made by boot-arch-linux-on-CM1406: installing Omarchy on it."
    run_overlay
    ;;
  *)
    cmed_die "internal: unknown mode $mode" ;;
esac
