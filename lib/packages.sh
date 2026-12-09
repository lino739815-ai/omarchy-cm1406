# Package selection and installation into a mounted Arch Linux ARM root.
# Sourced, never executed. Everything runs inside the target's own pacman
# (through arch-chroot on the PC, chroot on the CM1406), so the aarch64 build
# of each package is what gets installed.
#
# The failure mode this file is built around: an Arch Linux ARM rootfs that
# has never been keyring-initialised, and a package list meant for x86_64.
# Both must be handled as data, not guessed at.

# The boot path: the ChromeOS-derived kernel, its modules' firmware, and the
# initramfs tools that go with them. Held from pacman (see
# cmed_write_pacman_hold) and refused by cmed_plan_packages.
CMED_HOLD_PKGS="linux-aarch64 linux-aarch64-headers linux-firmware mkinitcpio busybox"

# How to run a command inside ROOT: arch-chroot when the host has it (a PC, or
# a ChromeOS with the extra tools), plain chroot on the Chromebook otherwise.
# Sets the caller's `run` array so a step can do:
#   cmed_target_run "$MNT"; "${run[@]}" pacman -Sy
cmed_target_run() {
  if command -v arch-chroot >/dev/null 2>&1; then
    run=(arch-chroot "$1")
  else
    run=(chroot "$1")
  fi
}

# Install pacman's keyring in a target that never had one. The CM1406 base
# stick does this; the PC path needs it after extracting a fresh tarball.
cmed_target_keyring_init() {
  local root="$1" run
  if [[ -s "$root/etc/pacman.d/gnupg/trustdb.gpg" ]]; then
    return 0
  fi
  cmed_info "Initialising the target's pacman keyring (once per stick)"
  cmed_target_run "$root"
  cmed_run "${run[@]}" /bin/bash -c 'pacman-key --init && pacman-key --populate archlinuxarm' ||
    cmed_die "pacman-key --init/--populate failed in the target."
}

# Install the Omarchy key (Omarchy packages are signed by pkgs@omarchy.org).
cmed_target_omarchy_key() {
  local root="$1" run src
  src="$root/usr/share/pacman/keyrings/omarchy.gpg"
  [[ -f "$src" ]] && return 0
  cmed_target_run "$root"
  cmed_info "Adding the Omarchy keyring package"
  cmed_run "${run[@]}" pacman -S --noconfirm --needed --noprogressbar omarchy-keyring ||
    cmed_die "Could not install omarchy-keyring."
  cmed_run "${run[@]}" pacman-key --lsign-key 40DFB630FF42BCFFB047046CF0134EE680CAC571 ||
    cmed_warn "Could not locally sign the Omarchy key; signatures are checked against the shipped keyring anyway."
}

# Write pacman.conf/mirrorlist from the template files the overlay ships, never
# from a network fetch: what the stick boots with must be exactly what the
# release was tested with.
cmed_write_target_pacman() {
  local root="$1" tpl="$2" channel="${3:-stable}"
  cmed_install_if_changed "$tpl/etc/pacman.d/mirrorlist-$channel" "$root/etc/pacman.d/mirrorlist" 644 || true
  cmed_install_if_changed "$tpl/etc/pacman.conf-$channel" "$root/etc/pacman.conf" 644 || true
}

# Omarchy's own default set for a generic aarch64 machine: its base list plus
# its aarch64 additions, with the base entries that only x86_64 builds removed.
# This is exactly what "omarchy-pkg-defaults aarch64" prints, reproduced here so
# the overlay never depends on Omarchy being installed to know its own list.
# cmed_omarchy_aarch64_list DIR [BASE] [AARCH] [X86ONLY] > NAMES
cmed_omarchy_aarch64_list() {
  local dir="$1"
  local base="${2:-$dir/omarchy-base.packages}"
  local aarch="${3:-$dir/omarchy-aarch64.packages}"
  local x86="${4:-$dir/omarchy-x86_64-only.packages}"
  local files=("$base" "$aarch")
  [[ -f "$aarch" ]] || files=("$base")
  {
    local f
    for f in "${files[@]}"; do
      sed -e 's/[[:space:]]*#.*$//' -e '/^[[:space:]]*$/d' "$f"
    done
  } | awk -v skips=<(
    if [[ -f "$x86" ]]; then
      sed -e 's/[[:space:]]*#.*$//' -e '/^[[:space:]]*$/d' "$x86"
    fi
  ) 'BEGIN { while ((getline name < skips) > 0) skip[name] = 1 }
           !skip[$0] && !seen[$0]++'
}

# Names from Omarchy's lists that Arch Linux ARM (or Omarchy's aarch64 repo)
# does not carry are dropped, with a note. Missing from the *database* is the
# only safe test: an installed-but-unknown package must still be upgradable.
# cmed_package_availability ROOT LISTS... > AVAILABLE
cmed_filter_available() {
  local root="$1" run list pkg
  shift
  cmed_target_run "$root"
  {
    for list in "$@"; do
      cmed_package_list "$list"
    done
  } | sort -u | while IFS= read -r pkg; do
    if "${run[@]}" pacman -Sddp --print-format '%n' "$pkg" >/dev/null 2>&1; then
      printf '%s\n' "$pkg"
    else
      cmed_warn "not available for this architecture or not packaged: $pkg" >&2
    fi
  done
}

# Heavier parts of Omarchy's list. On a USB stick they cost hours and a lot of
# flash writes for tools the user can install later from Omarchy itself.
CMED_SKIP_PACKAGES=(
  libreoffice-fresh
  kdenlive
  obs-studio
  docker
  docker-buildx
  docker-compose
  dotnet-runtime
  qemu-user-static-binfmt
  moonlight
  pinta
  cursor-bin
)

cmed_is_skipped() {
  local pkg="$1" s
  for s in "${CMED_SKIP_PACKAGES[@]}"; do
    [[ "$pkg" == "$s" ]] && return 0
  done
  return 1
}

# Tools the stick needs beyond Omarchy's own set: cmed-install-emmc copies the
# running system (rsync) and edits the ChromeOS boot order (cgpt). Neither is a
# dependency of anything Omarchy installs, so the overlay asks for them by name
# and fails loudly if the repository cannot provide them.
CMED_EXTRA_PACKAGES=(rsync e2fsprogs vboot-utils gptfdisk)

# Never install these from the overlay's list: they are what the stick boots
# with, and replacing them is the one way this overlay could make a working
# stick stop booting. The set is CMED_HOLD_PKGS and nothing else: systemd and
# glibc are deliberately absent - a stick that never takes a glibc security
# update is a worse trade, and neither is in Omarchy's lists to begin with.
CMED_KEEP_PACKAGES=($CMED_HOLD_PKGS)

cmed_is_kept() {
  local pkg="$1" s
  for s in "${CMED_KEEP_PACKAGES[@]}"; do
    [[ "$pkg" == "$s" ]] && return 0
  done
  return 1
}

# cmed_plan_packages ROOT 'available-file' 'keep-file' > install-list
# Applies: drop explicit skips, drop the kernel/firmware keep list, and drop
# everything the target already has unless --force-packages was asked for.
cmed_plan_packages() {
  local root="$1" available="$2" force="$3" run pkg
  cmed_target_run "$root"
  while IFS= read -r pkg; do
    [[ -n "$pkg" ]] || continue
    if cmed_is_kept "$pkg"; then
      cmed_warn "keeping the stick's own $pkg (do not replace the boot path)"
      continue
    fi
    if cmed_is_skipped "$pkg"; then
      printf '%s\n' "skip:$pkg"
      continue
    fi
    if "${run[@]}" pacman -Qq -- "$pkg" >/dev/null 2>&1 && [[ "$force" != 1 ]]; then
      printf '%s\n' "have:$pkg"
      continue
    fi
    printf '%s\n' "%%$pkg"
  done <"$available" | tee "${CMED_PLAN_FILE:-/dev/null}" | sed -n 's/^%//p'
}

# Install a list of packages in one transaction, with a per-package retry when
# the bulk transaction fails: one broken dependency must not cost the whole
# Omarchy setup.
#
# cmed_pacman_install ROOT LISTFILE LOGFILE [APPEND] [LOG_LINE]
#   LISTFILE  a file, or a process substitution (both are read once)
#   APPEND    1 to append to LOGFILE instead of truncating it (several calls
#            share one log)
#   LOG_LINE what to say; default is the package count
cmed_pacman_install() {
  local root="$1" listfile="$2" logfile="$3" append="${4:-0}" line="${5:-}" run rc=0 pkg
  local -a failed=() pkgs=()
  cmed_target_run "$root"
  mapfile -t pkgs <"$listfile"
  ((${#pkgs[@]})) || return 0
  cmed_info "${line:-Installing ${#pkgs[@]} packages} (log: $logfile)"
  if [[ "$CMED_DRY_RUN" == 1 ]]; then
    printf '[dry-run] %s pacman -S --needed %s ...\n' "${run[*]}" "${pkgs[0]}"
    return 0
  fi
  if ((append)); then
    : >>"$logfile"
  else
    : >"$logfile"
  fi
  if ! "${run[@]}" pacman -S --needed --noconfirm --noprogressbar "${pkgs[@]}" >"$logfile" 2>&1; then
    rc=1
    cmed_warn "Bulk install failed; retrying package by package (this takes longer)."
    : >"$logfile"
    for pkg in "${pkgs[@]}"; do
      if ! "${run[@]}" pacman -S --needed --noconfirm --noprogressbar "$pkg" >>"$logfile" 2>&1; then
        printf 'FAILED: %s\n' "$pkg" >>"$logfile"
        failed+=("$pkg")
      fi
    done
  fi
  if ((${#failed[@]})); then
    cmed_warn "These packages failed to install: ${failed[*]}"
    cmed_warn "Details: $logfile. Rerun the overlay to retry just them."
    return 1
  fi
  return "$rc"
}

# Hold the boot path back from pacman.
#
# This has to live in pacman.conf's [options]: pacman has no drop-in directory
# (no /etc/pacman.conf.d, and /etc/pacman.d is only -Include-d by whatever the
# file already lists). The cost is that Omarchy owns that file: a channel
# change, `omarchy refresh pacman` or its own `omarchy apply system` rewrites it
# from Omarchy's template and the hold is gone. The overlay therefore writes it
# *after* Omarchy's setup has run, the verify step re-checks it, and
# `omarchy-cmed hold set` restores it on the stick.
cmed_write_pacman_hold() {
  local root="$1" conf="$1/etc/pacman.conf"
  [[ -f "$conf" ]] || cmed_die "$conf is missing; step 02-pacman should have written it."
  if grep -q '^IgnorePkg' "$conf"; then
    # Keep anything else the file already ignores, add ours once.
    if ! grep -q '^IgnorePkg.*linux-aarch64' "$conf"; then
      sed -i "s|^IgnorePkg.*|& $CMED_HOLD_PKGS|" "$conf"
    fi
  else
    sed -i "/^\[options\]/a IgnorePkg   = $CMED_HOLD_PKGS" "$conf"
  fi
  grep -q "^IgnorePkg.*linux-aarch64" "$conf" ||
    cmed_die "Could not write IgnorePkg into $conf; the boot path would not be held."
}

cmed_pacman_hold_ok() {
  grep -qE '^IgnorePkg.*\blinux-aarch64\b' "$1/etc/pacman.conf" 2>/dev/null
}

# The Omarchy lists are snapshots; verify them before using them so a release
# cannot silently install a different package set.
cmed_verify_lists() {
  local dir="$1" base="$2" aarch="$3" got
  [[ -f "$dir/omarchy-base.packages" ]] || cmed_die "Missing $dir/omarchy-base.packages"
  [[ -f "$dir/omarchy-aarch64.packages" ]] || cmed_die "Missing $dir/omarchy-aarch64.packages"
  got="$(cmed_sha256_of "$dir/omarchy-base.packages")"
  [[ "$got" == "$base" ]] || cmed_die "omarchy-base.packages does not match versions.env (got $got)."
  got="$(cmed_sha256_of "$dir/omarchy-aarch64.packages")"
  [[ "$got" == "$aarch" ]] || cmed_die "omarchy-aarch64.packages does not match versions.env (got $got)."
}
