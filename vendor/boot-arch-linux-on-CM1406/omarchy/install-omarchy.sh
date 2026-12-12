#!/bin/bash
# Omarchy, installed into the stick's rootfs by the vendored reference
# installer. This script is the ONLY thing the reference installer runs that
# talks about a desktop: it replaces upstream's fixed Arch package list and its
# tarkin-console unit.
#
# How it is reached
# -----------------
# The reference installer calls in_chroot, which runs
#     unshare --mount --pid --fork ... chroot "$MNT" /usr/bin/env -i ...
# Two consequences, both deliberate in upstream:
#   * the environment is empty inside (-i), so nothing can be passed by
#     variable. Everything this script needs must be a file, at a fixed path;
#   * the target's /var is already mounted by then, so this directory is at
#         /var/tmp/omarchy-cmed-payload
#     inside the chroot.
# install.sh copies this tree there before starting the reference installer,
# and the reference installer calls it by that absolute path.
#
# Nothing here knows the disk, the kernel or the firmware: the reference
# installer has already done all of that, and re-checking it would only give
# this script a chance to disagree with what was actually written.

set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
log()  { printf '   %s\n' "$*"; }
warn() { printf '   [!] %s\n' "$*" >&2; }
die()  { printf '   [-] %s\n' "$*" >&2; exit 1; }

OMARCHY_VERSION="$(tr -d '[:space:]' <"$HERE/OMARCHY_VERSION")"
[[ -n "$OMARCHY_VERSION" ]] || die "$HERE/OMARCHY_VERSION is empty"
CHANNEL="$(tr -d '[:space:]' <"$HERE/OMARCHY_CHANNEL" 2>/dev/null)"
CHANNEL="${CHANNEL:-stable}"
USER_NAME="$(tr -d '[:space:]' <"$HERE/INSTALL_USER" 2>/dev/null)"
USER_NAME="${USER_NAME:-alarm}"
DEADLINE="${OMARCHY_DEADLINE:-300}"

log "Omarchy $OMARCHY_VERSION ($CHANNEL channel) is going into this rootfs"

# --- 1. a working resolver ---------------------------------------------------
# in_chroot copies ChromeOS's /etc/resolv.conf in, but it may be a stub that
# points at a daemon the chroot cannot reach. Public resolvers are appended,
# never replaced, so a local one keeps working if it exists.
if ! getent hosts pkgs.omarchy.org >/dev/null 2>&1; then
  printf 'nameserver 1.1.1.1\nnameserver 9.9.9.9\n' >>/etc/resolv.conf
fi

# --- 2. the network ----------------------------------------------------------
log "Waiting for pkgs.omarchy.org (up to ${DEADLINE}s)"
waited=0
until curl -fsSI --connect-timeout 5 --max-time 10 https://pkgs.omarchy.org/aarch64/omarchy.db >/dev/null 2>&1; do
  if (( waited >= DEADLINE )); then
    die "No network to pkgs.omarchy.org after ${DEADLINE}s. Connect ChromeOS to Wi-Fi and run the same command again: the installer resumes at this step, nothing already written is lost."
  fi
  sleep 5; waited=$(( waited + 5 ))
done
log "pkgs.omarchy.org answers"

# --- 2b. the recovery console, BEFORE anything that can fail -----------------
# If the Omarchy install fails, the installer still writes a signed kernel and
# the stick still boots. What it must not boot into is nothing: no seatd, no
# cage, no foot, no Wi-Fi tool, i.e. a black screen with no way in. These are
# the same packages upstream's own step installs, and they come from Arch Linux
# ARM (not from Omarchy), so they can be fetched even when every Omarchy
# repository is unreachable. A failure here is not fatal: the desktop install
# below may still succeed.
if ! pacman -Qq seatd cage foot wpa_supplicant >/dev/null 2>&1; then
  log "Installing the recovery console first (it must exist even if the desktop fails)"
  pacman-key --init >/dev/null 2>&1 || warn "pacman-key --init failed"
  pacman-key --populate archlinuxarm >/dev/null 2>&1 || warn "could not populate archlinuxarm keys"
  pacman -Sy --needed --noconfirm --noprogressbar seatd cage foot foot-terminfo \
      wpa_supplicant iw pciutils sudo nano >>/var/log/omarchy-install.log 2>&1 \
    || warn "the recovery console could not be installed either: the stick would boot to a black screen"
  # Keep the user in the groups seatd and the console need, before anything else
  # can fail and leave them without a session.
  for g in seat video input render audio; do
    getent group "$g" >/dev/null 2>&1 || groupadd -r "$g" 2>/dev/null || true
  done
  [[ -n "$(awk -F: -v g=seat '$1 == "seat" {print $3}' /etc/group)" ]] || printf 'seat:x:986:\n' >>/etc/group
fi

# --- 3. keyring and repository ----------------------------------------------
pacman-key --init >/dev/null 2>&1 || warn "pacman-key --init failed"
pacman-key --populate archlinuxarm >/dev/null 2>&1 || warn "could not populate archlinuxarm keys"
install -m 644 "$HERE/templates/aarch64/mirrorlist-$CHANNEL" /etc/pacman.d/mirrorlist \
  || die "missing $HERE/templates/aarch64/mirrorlist-$CHANNEL"
install -m 644 "$HERE/templates/aarch64/pacman-$CHANNEL.conf" /etc/pacman.conf \
  || die "missing $HERE/templates/aarch64/pacman-$CHANNEL.conf"
log "pacman.conf: Omarchy $CHANNEL aarch64 + Arch Linux ARM"

pacman -Sy --noconfirm --noprogressbar \
  || die "pacman -Sy failed: a repository is unreachable. Retry with the same command; it resumes."

pacman -Qq omarchy-keyring >/dev/null 2>&1 || \
  pacman -S --needed --noconfirm --noprogressbar omarchy-keyring \
    || die "could not install omarchy-keyring"
pacman-key --lsign-key 40DFB630FF42BCFFB047046CF0134EE680CAC571 >/dev/null 2>&1 \
  || warn "could not locally sign Omarchy's key (the shipped keyring is still used)"

# --- 4. hold the boot path ---------------------------------------------------
# linux-aarch64 IS the ChromeOS kernel here; its firmware drives the panel and
# the Wi-Fi. Replacing either is the one way this install could stop booting,
# so both are held before the first transaction. omarchy-apply-pacman renders
# Omarchy's own pacman.conf over this file and drops IgnorePkg, so the hold is
# re-applied at the end (see 20-session.sh) as well.
HOLD="linux-aarch64 linux-aarch64-headers linux-firmware mkinitcpio busybox"
printf '\n# omarchy-cmed: the ChromeOS kernel is the boot path\nIgnorePkg = %s\n' "$HOLD" >>/etc/pacman.conf
log "boot path held: $HOLD"

# --- 5. the package set ------------------------------------------------------
# Computed exactly as Omarchy's own aarch64 installer does it:
# omarchy-base + omarchy-aarch64, minus omarchy-x86_64-only.
strip() { sed -e 's/[[:space:]]*#.*$//' -e 's/[[:space:]]*$//' -e '/^$/d' "$1"; }
set_list="$(mktemp)"; x86="$(mktemp)"
trap 'rm -f "$set_list" "$x86"' EXIT
strip "$HERE/lists/omarchy-x86_64-only.packages" >"$x86"
{ strip "$HERE/lists/omarchy-base.packages"
  strip "$HERE/lists/omarchy-aarch64.packages"; } | grep -vxF -f "$x86" >"$set_list" || true
# Upstream's own tools, unconditionally: cage and foot are the recovery
# console, seatd the seat, wpa_supplicant and pciutils the network. Upstream's
# installer checks for every one of them after this step, and so do we.
printf '%s\n' wpa_supplicant iw pciutils seatd cage foot foot-terminfo ttf-dejavu sudo nano \
  >>"$set_list"
sort -u "$set_list" -o "$set_list"

# Only what is missing: this rootfs is a full Arch Linux ARM tree, and
# reinstalling all of it would need the space twice over.
todo="$(mktemp)"; trap 'rm -f "$set_list" "$x86" "$todo"' EXIT
: >"$todo"; n=0
while IFS= read -r p; do
  [[ -n "$p" ]] || continue
  pacman -Qq -- "$p" >/dev/null 2>&1 && continue
  printf '%s\n' "$p" >>"$todo"; n=$(( n + 1 ))
done <"$set_list"
log "$n packages to install (the rest is already in the rootfs)"

if (( n > 0 )); then
  # One transaction, then package by package: one broken dependency must not
  # cost the whole desktop.
  if ! pacman -S --needed --noconfirm --noprogressbar $(tr '\n' ' ' <"$todo"); then
    warn "the bulk transaction failed; retrying package by package"
    bad=0
    while IFS= read -r p; do
      [[ -n "$p" ]] || continue
      pacman -Qq -- "$p" >/dev/null 2>&1 && continue
      pacman -S --needed --noconfirm --noprogressbar "$p" >/dev/null 2>&1 || { warn "could not install $p"; bad=$(( bad + 1 )); }
    done <"$todo"
    (( bad == 0 )) || warn "$bad package(s) could not be installed"
  fi
fi

# --- 6. Omarchy itself -------------------------------------------------------
# An ISO bakes these two in, so they are in neither list. omarchy-settings
# first: omarchy depends on it.
for p in omarchy-settings omarchy; do
  if pacman -Qq -- "$p" >/dev/null 2>&1; then log "$p already installed"; continue; fi
  pacman -S --needed --noconfirm --noprogressbar "$p" \
    || die "$p could not be installed from the Omarchy $CHANNEL repository. If this is a 404, the channel does not carry $OMARCHY_VERSION for aarch64: run scripts/sync-omarchy-lists.sh --check on the machine that builds the release."
  log "$p installed"
done

# --- 7. prove it is Omarchy --------------------------------------------------
# A repository carrying the right names but not Omarchy's files would pass
# every check above and produce a black screen.
[[ -x /usr/bin/omarchy ]] || die "/usr/bin/omarchy is missing after installing omarchy"
[[ -f /usr/share/omarchy/bin/omarchy-provision-first-run ]] || die "/usr/share/omarchy is incomplete (omarchy-settings did not install its files)"
[[ -d /usr/share/omarchy/config/hypr ]] || warn "/usr/share/omarchy/config/hypr is missing: Omarchy's defaults may not be in place"

# --- 8. Omarchy's own system setup ------------------------------------------
# The same entry point Omarchy's ISO runs in the target chroot. The chroot
# shares the running kernel's /sys and /proc, so its hardware detection sees
# this board, not a container.
log "Running Omarchy's system setup (first install)"
export OMARCHY_FIRST_INSTALL=1 OMARCHY_PATH=/usr/share/omarchy
/usr/bin/omarchy apply system --install-user "$USER_NAME" --first-install >>/var/log/omarchy-install.log 2>&1 \
  || warn "omarchy apply system reported failures (see /var/log/omarchy-install.log); the session is configured next and does not depend on it"

# --- 9. the session ----------------------------------------------------------
# Runs last: it needs the packages, a user, and a pacman.conf it can re-hold.
bash "$HERE/20-session.sh"
rc=$?
(( rc == 0 )) || die "the session step failed ($rc)"
exit 0
