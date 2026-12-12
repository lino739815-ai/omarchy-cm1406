#!/bin/bash
# Step 03-packages: install Omarchy's package set into the stick, then let
# Omarchy set up its own system configuration.
#
# Two things make this different from an ISO install:
#
#   1. The stick already boots. Anything that owns the boot path
#      (linux-aarch64, its modules, mkinitcpio, systemd, glibc) stays as the
#      base installer left it, and the kernel partition keeps its old kernel
#      until step 05 replaces it with a repacked one.
#   2. chromeos-6.6 has no VT and no fbcon. So the "login manager" step of
#      Omarchy's setup is skipped (greetd would have nothing to draw on and no
#      tty to run on); the session is a systemd unit instead, written in step
#      06-session. Everything else Omarchy would run in its ISO chroot runs
#      here: config/, hardware/, post-install/, and the per-user half is done
#      first-login by Omarchy itself (omarchy-provision-first-run).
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

# How to run commands in the target: arch-chroot or chroot (lib/packages.sh).
cmed_target_run "$MNT"
LOG="$MNT/var/log/omarchy-cmed-pacman.log"
PLAN="$MNT/var/lib/omarchy-cmed/packages.plan"

cmed_log "Installing Omarchy's package set"

STICK_USER="$(cmed_stick_user "$MNT")"
state_set STICK_USER "$STICK_USER"
cmed_info "Stick user: $STICK_USER"

# Omarchy's default set for a generic aarch64 machine: base + aarch64, minus
# the base entries that only x86_64 builds (omarchy-pkg-defaults aarch64 does
# the same subtraction, from the same file).
SET="$(mktemp)"
AVAIL="$(mktemp)"
trap 'rm -f "$SET" "$AVAIL"' EXIT
cmed_omarchy_aarch64_list "$CMED_ROOT/install/lists" >"$SET"
cmed_filter_available "$MNT" "$SET" >"$AVAIL"

cmed_info "Resolving the install set (installed packages are kept as they are)"
mkdir -p "$(dirname "$PLAN")"
: >"$PLAN"
if ((CMED_DRY_RUN)); then
  cmed_plan_packages "$MNT" "$AVAIL" "$CMED_FORCE_PACKAGES" >/dev/null
  cmed_info "[dry-run] would install:"
  cmed_plan_packages "$MNT" "$AVAIL" "$CMED_FORCE_PACKAGES" 2>/dev/null | sed 's/^/     /' | grep -v '^     skip:\|^     have:' | head -200
  step_mark 03-packages
  exit 0
fi

cmed_plan_packages "$MNT" "$AVAIL" "$CMED_FORCE_PACKAGES" >"$PLAN.all" 2>/dev/null || true
sed -n 's/^%//p' "$PLAN.all" >"$PLAN.install"
sed -n 's/^skip://p' "$PLAN.all" | tr '\n' ' ' | sed 's/^/     skipped (heavy, install later from Omarchy): /;s/$/\n/'
cmed_info "$(wc -l <"$PLAN.install") packages to install; $(grep -c '^have:' "$PLAN.all" || true) already present"
rm -f "$PLAN.all"

if [[ -s "$PLAN.install" ]]; then
  cmed_pacman_install "$MNT" "$PLAN.install" "$LOG" 1 ||
    cmed_die "Some packages failed. Rerun with --resume to retry them (already installed ones are skipped)."
fi

# The stick is also the installer for the internal disk: it needs rsync (copy
# the running system), cgpt (ChromeOS boot order) and sgdisk (--erase-chromeos
# rebuilds the table). Install them before Omarchy, so a failure names the
# package rather than being lost in the list.
if ((CMED_DRY_RUN)); then
  cmed_info "[dry-run] would install the stick's own tools: ${CMED_EXTRA_PACKAGES[*]}"
else
  cmed_pacman_install "$MNT" <(printf '%s\n' "${CMED_EXTRA_PACKAGES[@]}") "$LOG" 1 \
    "Installing the stick's own tools (${CMED_EXTRA_PACKAGES[*]})" ||
    cmed_warn "Some of the stick's own tools failed to install; cmed-install-emmc will refuse until they exist."
fi

# Omarchy itself. Its package lists are the *machine's* package set; the two
# packages that carry Omarchy are not in them, because an ISO bakes them into
# its own image. Without this the stick would have Hyprland and Omarchy's
# dependencies but no `omarchy` command, no /usr/share/omarchy and no /etc/skel
# - and every later step here would fail on something that looked installed.
# omarchy-settings first: omarchy depends on it.
CHANNEL="${CMED_OMARCHY_CHANNEL:-${CHANNEL:-stable}}"
cmed_info "Installing Omarchy itself (omarchy-settings, then omarchy)"
if ((CMED_DRY_RUN)); then
  cmed_info "[dry-run] would install omarchy-settings and omarchy from the $CHANNEL/aarch64 repository"
else
  for pkg in omarchy-settings omarchy; do
    if "${run[@]}" pacman -Qq -- "$pkg" >/dev/null 2>&1; then
      cmed_info "  $pkg already installed"
      continue
    fi
    "${run[@]}" pacman -S --needed --noconfirm --noprogressbar "$pkg" >>"$LOG" 2>&1 ||
      cmed_die "Could not install $pkg from the Omarchy $CHANNEL repository. Log: $LOG"
    cmed_info "  $pkg installed"
  done
fi

# Omarchy's own system setup, the way its ISO runs it in the target chroot.
# --first-install marks the migrations done for this user and makes the
# keyring; config/, hardware/ and post-install/ run here and see the real
# hardware through the ChromeOS kernel's /sys and /proc, which is what makes
# this better than deferring all of it to the first login.
cmed_info "Running Omarchy's system setup in the stick (omarchy apply system --first-install)"
mkdir -p "$MNT/dev" "$MNT/proc" "$MNT/sys"
for d in dev proc sys; do
  mountpoint -q "$MNT/$d" 2>/dev/null || mount --rbind "/$d" "$MNT/$d"
done
set +e
"${run[@]}" /bin/bash -lc 'export OMARCHY_FIRST_INSTALL=1 OMARCHY_PATH=/usr/share/omarchy; omarchy apply system --install-user '"$STICK_USER"' --first-install' \
  >>"$MNT/var/log/omarchy-install.log" 2>&1
rc=$?
set -e
for d in sys proc dev; do
  mountpoint -q "$MNT/$d" 2>/dev/null && umount -R "$MNT/$d" 2>/dev/null || true
done
if ((rc != 0)); then
  cmed_warn "omarchy apply system reported failures (exit $rc). Log: $MNT/var/log/omarchy-install.log"
  cmed_warn "The overlay continues: the Chromebook-specific units and files are written next."
else
  cmed_info "Omarchy's system setup completed"
fi

# Prove the two packages are Omarchy's, not just something with that name:
# /usr/share/omarchy and /etc/skel are what step 04 and Omarchy's own first
# login read, and a wrong repository would produce neither.
[[ -x "$MNT/usr/bin/omarchy" ]] ||
  cmed_die "omarchy is not runnable in the stick ($MNT/usr/bin/omarchy missing)."
[[ -f "$MNT/usr/share/omarchy/bin/omarchy-provision-first-run" ]] ||
  cmed_die "Omarchy's own tree is missing /usr/share/omarchy (omarchy-settings did not install)."
[[ -d "$MNT/etc/skel/.config/hypr" ]] ||
  cmed_die "Omarchy's /etc/skel was not installed; the user would start with no desktop configuration."

# omarchy apply system ends by rendering Omarchy's own channel template over
# pacman.conf (install/post-install/pacman.sh -> omarchy-apply-pacman), which
# drops any IgnorePkg line that was there. The boot path has to stay held, so
# write it now, after Omarchy has had its turn, and say what pacman resolves.
cmed_write_pacman_hold "$MNT"
if cmed_pacman_hold_ok "$MNT"; then
  cmed_info "pacman holds the boot path: $CMED_HOLD_PKGS"
else
  cmed_warn "pacman does not report the boot path as held; step 08-verify will flag it."
fi

# greetd is the login manager Omarchy's setup enables; on the ChromeOS kernel
# there is no VT for it to draw on. Remove what was enabled for it so the boot
# does not wait on a display manager that cannot start: this project's own
# session unit (step 06) replaces it.
rm -f "$MNT/etc/systemd/system/display-manager.service" 2>/dev/null || true
rm -f "$MNT/etc/systemd/system/multi-user.target.wants/greetd.service" 2>/dev/null || true

# The keyring Omarchy's setup builds in a background job must be finished
# before the first pacman run at first login; nothing else uses it here.
if [[ -e "$MNT/etc/pacman.d/gnupg.omarchy-next.done" ]]; then
  rm -rf "$MNT/etc/pacman.d/gnupg"
  mv "$MNT/etc/pacman.d/gnupg.omarchy-next" "$MNT/etc/pacman.d/gnupg"
fi

step_mark 03-packages
