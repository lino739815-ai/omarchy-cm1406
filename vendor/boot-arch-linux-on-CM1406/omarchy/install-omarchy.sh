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

# A full `pacman -Syu` is what makes hyprland installable (see 4b), but it is a
# download of everything the rootfs is behind by, and paying for it twice on a
# resume helps nobody. A marker file records that it succeeded once; --refresh
# forces it again. The file lives in /var of the target, so it survives a crash
# mid-install and is gone when the stick is rebuilt.
UPDATE_MARKER=/var/lib/omarchy-cmed/rootfs-updated
RESUME_SKIP_UPDATE=0
case "${1:-}" in
  --refresh) rm -f "$UPDATE_MARKER" ;;
esac
# The marker alone is enough: it is written only after a full upgrade returned
# 0, so its presence means the work was done.
[[ -e "$UPDATE_MARKER" ]] && RESUME_SKIP_UPDATE=1
log()  { printf '   %s\n' "$*"; }
warn() { printf '   [!] %s\n' "$*" >&2; }

# Where the time goes INSIDE this script.
#
# install-usb.sh times this whole step as "packages", which is true and useless:
# it lumps together two costs with completely different fixes.
#
#   catchup  - `pacman -Syu`: catching the rootfs up. The published rootfs is an
#              asset built on a fixed date (2026-11-16), so every install starts
#              some weeks behind and pays for that update forever. This is the
#              cost of shipping a static image, and the only real fix is a newer
#              image or a pre-warmed package store.
#   install  - the 181 Omarchy packages. This one is now one transaction, or a
#              bisect if that fails.
#
# Without this split, "packages took 40 minutes" cannot be acted on: it does not
# say whether to chase the image date or the package list.
CMED_T0=""
cmed_timed() { CMED_T0="$(date +%s)"; }
cmed_since() { local n; n=$(( $(date +%s) - ${CMED_T0:-0} )); printf '%dm%02ds' $(( n / 60 )) $(( n % 60 )); }
die()  { printf '   [-] %s\n' "$*" >&2; exit 1; }

# Put a key in pacman's [options] section.
#
# Appending to the end of pacman.conf puts it in the LAST repository section
# instead, and pacman only accepts repository-specific keys there:
#   warning: config file /etc/pacman.conf, line 34: directive 'IgnorePkg' in
#            section 'alarm' not recognized.
# That warning was on the fourth real run, and it meant the boot-path hold was
# silently NOT in effect: a later `pacman -Syu` could have replaced the
# ChromeOS kernel. This inserts into [options] properly, and is idempotent.
conf_set_option() {
  local key="$1" value="$2" f="${3:-/etc/pacman.conf}"
  [[ -f "$f" ]] || return 1
  # An existing line for this key is replaced wherever it is.
  if grep -q "^[[:space:]]*$key[[:space:]]*=" "$f"; then
    sed -i "s|^[[:space:]]*$key[[:space:]]*=.*|$key = $value|" "$f"
    return 0
  fi
  # Otherwise it goes right after the [options] header, which is where pacman
  # reads it. If there is no [options] section the file is not a pacman.conf.
  awk -v k="$key" -v v="$value" '
    /^\[options\]/ && !done { print; print k " = " v; done = 1; next }
    { print }
    END { exit (done ? 0 : 1) }
  ' "$f" >"$f.cmed" && mv "$f.cmed" "$f" && chmod 644 "$f"
}

OMARCHY_VERSION="$(tr -d '[:space:]' <"$HERE/OMARCHY_VERSION")"
[[ -n "$OMARCHY_VERSION" ]] || die "$HERE/OMARCHY_VERSION is empty"
CHANNEL="$(tr -d '[:space:]' <"$HERE/OMARCHY_CHANNEL" 2>/dev/null)"
CHANNEL="${CHANNEL:-stable}"
USER_NAME="$(tr -d '[:space:]' <"$HERE/INSTALL_USER" 2>/dev/null)"
USER_NAME="${USER_NAME:-alarm}"
DEADLINE="${OMARCHY_DEADLINE:-300}"

# Cache the package DATABASES, so a second attempt does not download them again.
#
# `pacman -Sy` fetches a fresh copy of every repository index on each run: a few
# megabytes over the same link the rootfs and the packages use, and this script
# runs `-Sy` in several places (4b's full upgrade, the rescue config, step 6's
# stubborn retries). On a slow connection, on a third attempt, that is a minute
# of pure repetition each time. "Packages are installed from the cache" is a
# different matter - that is the stick's own /var/cache/pacman/pkg, see below.
#
# A marker records that the databases were refreshed recently; the caller still
# does a plain `-Sy`-free `-S`, which pacman happily does against the existing
# indexes. The marker is touched only AFTER a successful refresh, so a failed
# attempt never leaves the cache looking fresh.
SYNC_MARKER=/var/lib/omarchy-cmed/synced-at
SYNC_TTL_MINUTES="${OMARCHY_SYNC_TTL:-30}"
# Both are plain numbers; a malformed value must not silently disable the check.
[[ "$SYNC_TTL_MINUTES" =~ ^[0-9]+$ ]] || SYNC_TTL_MINUTES=30
mirrors_are_fresh() {
  [[ -e "$SYNC_MARKER" ]] || return 1
  local age
  age=$(( ( $(date +%s) - $(stat -c %Y "$SYNC_MARKER") ) / 60 ))
  (( age < SYNC_TTL_MINUTES ))
}
mark_mirrors_fresh() {
  mkdir -p "$(dirname "$SYNC_MARKER")" 2>/dev/null || true
  : >"$SYNC_MARKER" 2>/dev/null || true
}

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

  # This transaction must not touch Omarchy's repository at all. It is the one
  # that has to work when everything else is broken, and Omarchy's repository
  # is precisely what was broken on the first runs (its key was not yet
  # trusted). A temporary pacman.conf with Arch Linux ARM only, and the
  # existing mirrorlist, makes this step independent of Omarchy.
  #
  # Without this, the whole `pacman -S` below failed on the Omarchy key and
  # installed NOTHING: no seatd, no cage, no foot, no Wi-Fi - a black screen.
  # The rescue config must be self-contained: it used to Include
  # /etc/pacman.d/mirrorlist, which still held whatever the Omarchy template
  # had written (the hosts that failed with "no alternative certificate subject
  # name matches"). A rescue path that depends on the thing that is broken is
  # not a rescue path.
  rescue_dir=/etc/pacman.d/omarchy-cmed-rescue
  mkdir -p "$rescue_dir"
  cat >"$rescue_dir/mirrorlist" <<'RESCUE_MIRRORS'
Server = http://mirror.archlinuxarm.org/$arch/$repo
RESCUE_MIRRORS
  rescue_conf="$rescue_dir/pacman.conf"
  cat >"$rescue_conf" <<'RESCUE'
[options]
Architecture = auto
CheckSpace
ParallelDownloads = 5
SigLevel = Required DatabaseOptional
LocalFileSigLevel = Optional
[core]
Include = /etc/pacman.d/omarchy-cmed-rescue/mirrorlist
[extra]
Include = /etc/pacman.d/omarchy-cmed-rescue/mirrorlist
[alarm]
Include = /etc/pacman.d/omarchy-cmed-rescue/mirrorlist
RESCUE

  pacman --config "$rescue_conf" -Sy --noconfirm --noprogressbar >>/var/log/omarchy-install.log 2>&1 || true
  # One package at a time, and seatd/sudo/Wi-Fi FIRST.
  #
  # This used to be a single transaction of nine packages, and on the seventh run
  # one of them could not be satisfied (a dependency pinned to a newer hyprutils
  # than the rootfs had), so pacman refused the whole transaction: seatd, sudo,
  # wpa_supplicant and the terminal were all withheld because of hyprland's
  # library. "The stick would boot to a black screen" was printed on a stick
  # whose console was one `pacman -S seatd sudo` away.
  #
  # Order matters as much as the split: the things that make the machine
  # reachable go in first, so a later failure cannot take them away.
  rescue_ok=0; rescue_bad=""
  for rp in seatd sudo nano wpa_supplicant iw pciutils foot foot-terminfo cage; do
    if pacman --config "$rescue_conf" -S --needed --noconfirm --noprogressbar "$rp" \
        >>/var/log/omarchy-install.log 2>&1; then
      rescue_ok=$(( rescue_ok + 1 ))
    else
      rescue_bad="$rescue_bad $rp"
    fi
  done
  if [[ -z "$rescue_bad" ]]; then
    log "recovery console installed (seatd, sudo, cage, foot, Wi-Fi tools)"
  else
    warn "the recovery console is incomplete. Could not install:$rescue_bad"
    warn "  pacman said:"
    tail -n 6 /var/log/omarchy-install.log 2>/dev/null | sed 's/^/      /' >&2 || true
    # Say what the user still has, rather than a blanket "black screen".
    if pacman -Qq seatd foot >/dev/null 2>&1; then
      warn "  seatd and foot are installed: the console can still come up."
    else
      warn "  without seatd and foot the stick will boot to a black screen."
    fi
  fi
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

# Omarchy's key, before pacman ever has to judge one of its packages.
#
# The first real runs died here:
#   error: omarchy-keyring: signature from "Omarchy (pkgs@omarchy.org)" is unknown trust
#   error: File .../omarchy-keyring-...pkg.tar.zst is corrupted (invalid or corrupted package (PGP signature))
#   Do you want to delete it? [Y/n] error: failed to commit transaction
#
# The cause was ordering, not a bad key: the keyring package was installed
# first and `pacman-key --lsign-key` came after it, so the very transaction
# that would have brought the key in was the one that needed it. Both paths
# that make the key trusted are tried before any Omarchy package is read.
omarchy_key_ok=0
OMARCHY_KEY=40DFB630FF42BCFFB047046CF0134EE680CAC571

key_present() { pacman-key --list-keys "$OMARCHY_KEY" >/dev/null 2>&1; }

if key_present; then
  omarchy_key_ok=1
fi

# Path 1: the key file that omarchy-keyring ships, fetched with curl.
#
# Deliberately NOT `pacman -Sw omarchy-keyring`: pacman refuses to download a
# package it cannot verify, and the whole point of this block is that no
# Omarchy package can be verified yet. curl has no opinion on signatures.
#
# The exact filename carries a version and must not be guessed: it is read out
# of the repository's package listing, then from the database as a fallback.
if (( ! omarchy_key_ok )); then
  tmpk="$(mktemp -d)"
  kpkg=""
  # (a) the directory listing, if the repository publishes one
  listing="$(curl -fsSL --connect-timeout 10 --max-time 60 \
      "https://pkgs.omarchy.org/$CHANNEL/aarch64/" 2>/dev/null || true)"
  kname="$(printf '%s\n' "$listing" \
      | grep -oE 'omarchy-keyring-[0-9][^"<>[:space:]]*\.pkg\.tar\.(zst|xz)' \
      | head -n1 || true)"
  [[ -n "$kname" ]] && kpkg="https://pkgs.omarchy.org/$CHANNEL/aarch64/$kname"
  # (b) the database, which always exists (it was just downloaded by -Sy)
  if [[ -z "$kpkg" ]] && [[ -f /var/lib/pacman/sync/omarchy.db ]]; then
    # The database entry is named "omarchy-keyring-<ver>-<rel>"; the package
    # file adds "-any" before the extension.
    kver="$(bsdtar -tf /var/lib/pacman/sync/omarchy.db 2>/dev/null \
        | grep -oE 'omarchy-keyring-[0-9][^/]*' | head -n1 || true)"
    if [[ -n "$kver" ]]; then
      kpkg="https://pkgs.omarchy.org/$CHANNEL/aarch64/${kver}-any.pkg.tar.zst"
    fi
  fi
  if [[ -n "$kpkg" ]] && curl -fsSL --connect-timeout 10 --max-time 120 \
       -o "$tmpk/k.pkg" "$kpkg" 2>/dev/null; then
    bsdtar -xf "$tmpk/k.pkg" -C "$tmpk" 2>/dev/null || tar -xf "$tmpk/k.pkg" -C "$tmpk" 2>/dev/null || true
    keyfile="$(find "$tmpk" -name '*.gpg' | head -n1)"
    if [[ -n "$keyfile" ]] && pacman-key --add "$keyfile" >/dev/null 2>&1; then
      omarchy_key_ok=1
      log "Omarchy's key read from $(basename "$kpkg")"
    fi
  fi
  rm -rf "$tmpk"
fi

# Path 2: a keyserver, if the file was not reachable.
if (( ! omarchy_key_ok )); then
  for ks in keyserver.ubuntu.com keys.openpgp.org pgp.mit.edu; do
    if pacman-key --recv-keys --keyserver "$ks" "$OMARCHY_KEY" >/dev/null 2>&1; then
      omarchy_key_ok=1; break
    fi
  done
fi

if (( omarchy_key_ok )); then
  # lsign, not sign: this is a local "I have seen this key and I accept it for
  # my own machine", which is exactly the trust Omarchy's ISO gives it. It
  # cannot be done over the network, and it is what turns "unknown trust" into
  # a package pacman will install.
  pacman-key --lsign-key "$OMARCHY_KEY" >/dev/null 2>&1 \
    || warn "the Omarchy key is present but could not be locally signed"
  log "Omarchy's key is trusted (locally signed)"
else
  warn "could not obtain Omarchy's key (file and keyservers): pacman will refuse Omarchy's packages"
fi

log "pacman.conf: Omarchy $CHANNEL aarch64 + Arch Linux ARM"
if ! pacman -Sy --noconfirm --noprogressbar; then
  # Show the actual reason, not just "it failed": on the real runs the useful
  # line ("SSL: no alternative certificate subject name matches...") was only
  # in the log file, and finding it needed a second trip to the machine.
  warn "pacman -Sy failed. pacman said:"
  pacman -Sy --noconfirm --noprogressbar 2>&1 | tail -n 8 | sed 's/^/      /' >&2 || true
  die "a repository is unreachable (see above). Fix the network, then run the same command again: it resumes."
fi

# The keyring package itself, now that its packages can be verified. Only
# cosmetic by this point: the key is already trusted and signed above.
if (( omarchy_key_ok )) && ! pacman -Qq omarchy-keyring >/dev/null 2>&1; then
  pacman -S --needed --noconfirm --noprogressbar omarchy-keyring >/dev/null 2>&1 \
    || warn "omarchy-keyring could not be installed (the key is already trusted, so this is only cosmetic)"
fi

# --- 4. hold the boot path ---------------------------------------------------
# linux-aarch64 IS the ChromeOS kernel here; its firmware drives the panel and
# the Wi-Fi. Replacing either is the one way this install could stop booting,
# so both are held before the first transaction. omarchy-apply-pacman renders
# Omarchy's own pacman.conf over this file and drops IgnorePkg, so the hold is
# re-applied at the end (see 20-session.sh) as well.
HOLD="linux-aarch64 linux-aarch64-headers linux-firmware mkinitcpio busybox"
conf_set_option IgnorePkg "$HOLD" /etc/pacman.conf \
  || warn "could not write IgnorePkg into /etc/pacman.conf: the boot path is NOT protected"
log "boot path held: $HOLD"
# pacman's own answer, not the file's appearance.
if pacman-conf IgnorePkg >/dev/null 2>&1; then
  log "pacman-conf sees IgnorePkg = $(pacman-conf IgnorePkg)"
else
  warn "pacman-conf does not report IgnorePkg: the hold is not in effect"
fi

# --- 4a. repair the local package database -----------------------------------
# The ninth run's photo, at the top of a resolution that then failed:
#
#   error: could not open file /var/lib/pacman/local/linux-firmware-nvidia-.../desc:
#          No such file or directory
#
# A package directory without its `desc` file is a half-written entry. pacman
# cannot read the version of that package, so it cannot resolve anything that
# might involve it, and every transaction fails from then on for a reason that
# has nothing to do with the package being installed.
#
# This happens when an install is interrupted (a dead battery on a Chromebook is
# enough). The entries carrying a `files` file but no `desc` are the broken ones:
# `files` is written by a later step than `desc`, so its presence proves the
# package's files are on disk. Removing only that directory makes pacman forget
# the package; the next transaction reinstalls it from the repository.
if [[ -d /var/lib/pacman/local ]]; then
  db_broken=""
  for d in /var/lib/pacman/local/*/; do
    [[ -f "$d/desc" ]] && continue
    [[ -f "$d/files" ]] || continue
    db_broken="$db_broken $(basename "$d")"
  done
  if [[ -n "$db_broken" ]]; then
    warn "the local package database has incomplete entries:$db_broken"
    warn "  removing the broken entries only; the packages are reinstalled below"
    for e in $db_broken; do
      rm -rf "/var/lib/pacman/local/$e"
    done
    # A database with holes can make pacman complain about its own lock or
    # version; the packages themselves are still on disk, and are reinstalled.
    log "removed ${#db_broken} broken package entr(y/ies) from the local database"
  fi
fi

# --- 4b. bring the rootfs up to date ----------------------------------------
# The reference installer runs `pacman -Syu` at this exact point in the target
# ($MNT), and this payload replaced that command with a list of packages - so
# the update never happened here. The effect is visible on the seventh run:
#
#   warning: cannot resolve "libhyprgraphics.so=6-64", a dependency of "hyprland"
#   warning: cannot resolve "libhyprutils.so=9-64", a dependency of "hyprland"
#   error: failed to prepare transaction
#
# hyprland was built against a hyprutils newer than the one in a rootfs extracted
# months earlier. Installing hyprland alone cannot fix that: the *other* packages
# are the ones that are too old. A full upgrade is the documented fix, it is what
# upstream does, and it is safe here because the boot path is held (step 4).
#
# Doing it once, before the package set, also means the set installs against the
# final versions rather than being upgraded straight afterwards.
if (( RESUME_SKIP_UPDATE )); then
  log "package database already updated by an earlier attempt; not repeating it"
else
  log "Updating the rootfs (pacman -Syu) - this is what makes hyprland installable"
  log "  (the rootfs image is built on a fixed date, so this step is the price of"
  log "   every install; it is timed separately from the package set below)"
  cmed_timed
  # `-Syy` is not used here: a plain `-Syu` reuses the indexes already on disk
  # unless they are old, which is exactly what the marker is for.

  # --ignore on the command line as well as in [options]: belt and braces on
  # the boot path, exactly as the reference installer does it. IgnorePkg in
  # pacman.conf is the mechanism; this is the same list, stated where a future
  # pacman.conf rewrite cannot silently drop it.
  if pacman -Syu --needed --noconfirm --noprogressbar \
      --ignore linux-aarch64,linux-aarch64-headers,linux-firmware,mkinitcpio,busybox \
      >>/var/log/omarchy-install.log 2>&1; then
    mkdir -p "$(dirname "$UPDATE_MARKER")" 2>/dev/null || true
    : >"$UPDATE_MARKER" 2>/dev/null || true
    log "rootfs updated ($(cmed_since))"
    mark_mirrors_fresh
  else
    warn "the full upgrade did not finish; continuing (the package set may still work)"
    tail -n 6 /var/log/omarchy-install.log 2>/dev/null | sed 's/^/      /' >&2 || true
  fi
fi

# --- 4c. hold what cannot be upgraded, instead of skipping it ---------------
# The eighth run's photo reads:
#
#   :: The following packages cannot be upgraded due to unresolvable dependencies:
#      hyprland  hyprland-preview-share-picker  omarchy-hyprland-titlebars  omasnap
#
# "cannot be UPGRADED" - they are all installed and they all work. Arch Linux
# ARM publishes no hypr* package at all, and Omarchy builds Hyprland against a
# hyprgraphics it does not publish, so the NEW version cannot be satisfied while
# the INSTALLED one is fine.
#
# Skipping them is not enough: pacman would propose the same impossible upgrade
# on every later `-Syu`, and the desktop would be missing from the counted set on
# a fresh stick. So they are held, exactly like the kernel: keep what works, stop
# retrying what cannot work, and say so where the user can see it.
#
# Only genuinely broken upgrades are held. A package that can be upgraded is
# left alone, so this cannot quietly freeze the desktop.
if (( ! RESUME_SKIP_UPDATE )); then
  held_new=""
  for hp in hyprland hyprland-preview-share-picker omarchy-hyprland-titlebars omasnap; do
    pacman -Qq -- "$hp" >/dev/null 2>&1 || continue      # not installed: nothing to hold
    pacman -Sp --needed --print-format '%n' "$hp" </dev/null >/dev/null 2>&1 && continue  # upgrade works: leave it
    held_new="$held_new $hp"
  done
  if [[ -n "$held_new" ]]; then
    known_hold="$(pacman-conf IgnorePkg 2>/dev/null || true)"
    add_hold=""
    for hp in $held_new; do
      [[ " $known_hold " == *" $hp "* ]] || add_hold="$add_hold $hp"
    done
    if [[ -n "$add_hold" ]]; then
      conf_set_option IgnorePkg "$HOLD$add_hold" /etc/pacman.conf \
        || warn "could not add the held packages to pacman.conf"
      log "held at their working version (their upgrade needs a package with no aarch64 build):$add_hold"
    fi
    # And say it where the user reads it, not only in a log.
    printf 'Hyprland would not upgrade on this machine: the newer version needs\nhyprgraphics, which Arch Linux ARM does not publish for aarch64.\nThe installed Hyprland was kept and is what starts at boot.\n^' \
      >/etc/omarchy-cmed/held-desktop 2>/dev/null || true
  fi
fi

# --- 4d. name the providers pacman would otherwise ask about ---------------
# The ninth run stopped on this, in the middle of a resolution:
#
#   :: There are 14 providers available for ttf-font:
#      1) maplemono-nf-cn  2) maplemono-nf-cn-basic  ...
#   Enter a number (default=1):
#
# --noconfirm does not answer that prompt: it is not a yes/no, it is a choice
# among packages, so pacman waits for input on a terminal that is a log file.
# The transaction then fails with "failed to prepare transaction", which reads
# like a dependency problem and is not one.
#
# Naming a provider installs the virtual package, after which nothing asks
# again. noto-fonts and ttf-dejavu are already in the set, so the choice is
# consistent with what the desktop gets anyway.
#
# Install a provider up front, always, for the two virtual packages Omarchy's
# own dependency graph asks about. Simple on purpose: this must never be the
# reason an install fails. If the provider is already there nothing happens; if
# it cannot be installed, pacman will still ask, and the run is no worse than
# it was before.
for vp_provider in "ttf-font:noto-fonts" "ttf-font-nerd:ttf-jetbrains-mono-nerd-basic"; do
  vp="${vp_provider%%:*}"; provider="${vp_provider##*:}"
  pacman -Qq -- "$vp" >/dev/null 2>&1 && continue
  pacman -Qq -- "$provider" >/dev/null 2>&1 && pacman -S --needed --noconfirm --noprogressbar "$vp" \
    >>/var/log/omarchy-install.log 2>&1 && continue
  if pacman -S --needed --noconfirm --noprogressbar "$provider" >>/var/log/omarchy-install.log 2>&1; then
    log "installed $provider: it answers the $vp prompt that --noconfirm cannot"
  fi
done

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

# hyprland leaves this list, and this is not cosmetic.
#
# It is package 68 of the 181, and pacman resolves a sync transaction as a whole:
# one member whose dependency cannot be satisfied makes the WHOLE transaction
# fail to prepare. The bulk install then fell back to installing the other 180
# one at a time - 180 separate downloads, 180 separate transactions, and a wall
# of warnings - before step 6 could even try the compositor.
#
# Step 6 installs hyprland on its own, with the soname check and ALARM's
# repository named (see hyprland_matches_alarm). Taking it out here means the
# other 180 install in ONE transaction, which is what the reference project's
# `pacman -S ... hyprland ...` does on a repository set where hyprland is
# resolvable. Same outcome, one transaction instead of one hundred and eighty.
sed -i '/^hyprland$/d' "$set_list"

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
  # Which of these can actually be satisfied? Ask before installing, the way
  # the reference installer does (installable() in install-hyprland.sh): a
  # package whose dependency does not exist on this architecture is SKIPPED, not
  # fatal, and one unsatisfiable package no longer refuses the other 160.
  #
  # `pacman -Sp` prints the URLs it would download and touches nothing. On the
  # eighth run this is what separated the packages that matter (waybar, foot,
  # pipewire...) from hyprland, whose libhyprgraphics simply is not published for
  # aarch64. Those are two very different outcomes and the run had no way to
  # tell them apart.
  # Which of these can be installed? Asked in ONE call, not one per package.
  #
  # This used to be a `pacman -Sp` inside the loop: 183 invocations, each one
  # opening the aarch64 databases on the stick. Measured on a fast local disk,
  # a bare process spawn costs 19 ms, so the loop alone is 3.6 s before pacman
  # does any work - and on a USB stick every invocation re-reads the .db files,
  # which is the difference that matters. `pacman -Sp` accepts a list and
  # prints what it would download, so one call answers the whole question.
  #
  # A package that cannot be satisfied makes the bulk call fail as a whole,
  # which is exactly the information we want but without saying WHICH package
  # is at fault. So: try the bulk call, and only if it fails, fall back to the
  # per-package loop to name the culprits. The slow path is now the exception.
  want=(); skipped=(); essential=()
  local -a candidates=()
  while IFS= read -r p; do
    [[ -n "$p" ]] || continue
    candidates+=("$p")
  done <"$todo"

  if (( ${#candidates[@]} )) && \
     pacman -Sp --print-format '%n' "${candidates[@]}" </dev/null >/dev/null 2>&1; then
    # Every one of them resolves: no need to ask again.
    want=("${candidates[@]}")
    log "all ${#candidates[@]} packages resolve in one transaction"
  else
    # At least one does not. Find which, one by one - the only case that pays
    # for the per-package cost.
    local p
    for p in "${candidates[@]}"; do
      if pacman -Sp --print-format '%n' "$p" </dev/null >/dev/null 2>&1; then
        want+=("$p")
      else
        skipped+=("$p")
      fi
    done
  fi

  # The desktop itself is never skipped quietly.
  #
  # Skipping is right for the long tail (a titlebar plugin whose library has no
  # aarch64 build), and wrong for the one package the machine exists for. If
  # hyprland is missing, the run must say so in a way nobody can read past - and
  # then still leave a console, because that is the difference between a bug and
  # an unusable machine.
  # Every skipped package is checked, and hyprland is added explicitly.
  #
  # The previous test only looked at `skipped`, but hyprland is removed from
  # the set earlier (sed '/^hyprland$/d') so the other 180 install in one
  # transaction - which means it can NEVER appear in `skipped`, and the alarm
  # below could never fire for the one package it was written for. Dead code
  # in the only place that reports the failure the user actually sees.
  #
  # hyprland is therefore decided on what is INSTALLED after this step, not on
  # what the loop skipped.
  for p in "${skipped[@]:-}"; do
    [[ -n "$p" ]] || continue
    case "$p" in
      hyprland|Hyprland|omarchy) essential+=("$p") ;;
    esac
  done
  pacman -Qq hyprland >/dev/null 2>&1 || essential+=("hyprland (not installed)")
  if (( ${#essential[@]} )); then
    warn "==========================================================="
    warn " THE DESKTOP CANNOT BE INSTALLED: ${essential[*]} is not installable"
    warn " on this architecture. Its dependency graph is not published"
    warn " for aarch64 by any repository this stick has."
    warn ""
    warn " The stick will start on the recovery console instead."
    warn " Everything else is installed. Detail: /var/log/omarchy-install.log"
    warn "==========================================================="
  fi
  # `todo` is a file from mktemp, not an array. Expanding it as one is an
  # error under `set -u`, and it aborted the whole package step just after
  # printing "9 packages to install". The count is a plain variable.
  log "${#want[@]} of $n packages can be installed"
  if (( ${#skipped[@]} )); then
    warn "not installable on this architecture (skipped): ${skipped[*]}"
    warn "  these fail on a dependency that is not published for aarch64, not on"
    warn "  anything this installer can change. The rest of the desktop installs."
  fi

  cmed_timed
  if (( ${#want[@]} )) && ! pacman -S --needed --noconfirm --noprogressbar "${want[@]}"; then
    # Bisecting a failed transaction, not playing back a list.
    #
    # The old shape was one `pacman -S` per package, each preceded by its own
    # `pacman -Qq`. On a 181-package set whose transaction had already failed,
    # that is up to 362 process launches, and EVERY ONE opens the package
    # database - which on this machine lives on the USB stick. Each open is a
    # handful of small random reads on the slowest device in the system, and the
    # loop is strictly sequential: no read is ever overlapped with the next. It
    # is the most expensive shape this script can take, and it is taken exactly
    # when the user is already having a bad run.
    #
    # It was also doing pointless work: the retry exists to find the FEW
    # packages that are broken, and it re-tested all 181 to find them. A bisect
    # finds the same answer in about log2(181) ≈ 8 transactions, and installs
    # everything that works along the way.
    #
    # Recursive rather than a loop with a stack, because the two things a bisect
    # gets wrong are termination and misattribution, and both are visible at a
    # glance in this shape:
    #  - a batch that installs returns immediately;
    #  - a single package that fails is recorded and DROPPED, never retried, so
    #    a package that always fails cannot loop;
    #  - every recursive call gets a strictly smaller argument (half of it, or
    #    one element), so it terminates by construction.
    bad=(); first_bad=""
    try_batch() {
      local ok=0
      pacman -S --needed --noconfirm --noprogressbar "$@" >>/var/log/omarchy-install.log 2>&1 && ok=1
      if (( ok )); then return 0; fi
      if (( $# == 1 )); then
        bad+=("$1")
        if [[ -z "$first_bad" ]]; then
          first_bad="$1"
          warn "could not install $1"
          # Only the first failure's pacman output explains the rest.
          warn "  pacman said:"
          tail -n 6 /var/log/omarchy-install.log 2>/dev/null | sed 's/^/      /' >&2 || true
          warn "  the usual cause is a dependency pinned to a newer library than this"
          warn "  rootfs has; a full upgrade (pacman -Syu) is what fixes it, and step 4b"
          warn "  does that on the next run."
        else
          warn "could not install $1"
        fi
        return 1
      fi
      # Neither half is known good, so both are bisected. A failure reported
      # here is expected and already accounted for, hence the explicit return 0.
      local mid=$(( $# / 2 ))
      try_batch "${@:1:mid}" || true
      try_batch "${@:$(( mid + 1 ))}" || true
      return 0
    }
    try_batch "${want[@]}"
    if (( ${#bad[@]} )); then
      warn "${#bad[@]} package(s) could not be installed (first: ${first_bad})"
      warn "  full detail is in /var/log/omarchy-install.log"
    fi
  fi
  log "the package set took $(cmed_since)"
fi

# --- 6. Omarchy itself -------------------------------------------------------
# An ISO bakes these two in, so they are in neither list. omarchy-settings
# first: omarchy depends on it.
#
# A failure here does NOT stop the install. On the fourth real run it read:
#   warning: cannot resolve "libhyprgraphics.so=6-64", a dependency of "hyprland"
#   warning: cannot resolve "hyprland", a dependency of "omarchy"
#   error: failed to prepare transaction (could not satisfy dependencies)
# so a missing dependency of Hyprland took the whole install with it, and the
# stick was left with no console either. A machine with a broken Hyprland but
# a working terminal is recoverable in five minutes; a black screen is not.
# Install one package, and give the package database a chance to be wrong
# before believing that it cannot be installed.
#
# On the sixth real run the dependencies were missing and then, a moment later,
# the same install went through. That is the signature of a stale sync
# database: the lists this rootfs downloaded were older than the packages they
# name, so a dependency that exists looked absent. Refreshing and retrying is
# the whole fix, and it costs a few seconds - far less than sending the user
# back to ChromeOS to rebuild a stick.
# Hyprland is what the session starts; `omarchy` is a meta-package that brings
# it along with everything else. On this architecture the meta-package's graph
# cannot always be satisfied, while Hyprland itself installs from Omarchy's
# aarch64 repository. Asking for the compositor explicitly means a stick whose
# `omarchy` transaction failed still has a compositor - and therefore a desktop.
# Does this Hyprland match the hyprgraphics that ALARM publishes?
#
# This is the answer to a question that looked unanswerable for four runs.
# Verified on archlinuxarm.org, 2026-12-09:
#
#   huprgraphics 0.8.0-1  Provides: libhyprgraphics.so=7-64
#   hyprland     0.57.2-4 built  2026-12-09
#
# The stick reports hyprland asking for libhyprgraphics.so=6-64. ALARM has
# never published a 6: it ships the 7. So the Hyprland on the stick did NOT
# come from Arch Linux ARM - it came from Omarchy's repository, which builds
# it against a hyprgraphics it does not publish for aarch64. pacman then has
# one candidate for each half of the pair and the two disagree forever.
hyprland_matches_alarm() {
  pacman -Qq hyprland >/dev/null 2>&1 || return 1
  local need have
  need="$(pacman -Qi hyprland 2>/dev/null | sed -n 's/^Provides *: *//p' | tr ' ' '\n' \
          | sed -n 's/^libhyprgraphics\.so=\([0-9]*\)-64$/\1/p' | head -n1)"
  have="$(pacman -Qi hyprgraphics 2>/dev/null | sed -n 's/^Provides *: *//p' | tr ' ' '\n' \
          | sed -n 's/^libhyprgraphics\.so=\([0-9]*\)-64$/\1/p' | head -n1)"
  [[ -n "$need" && "$need" == "$have" ]]
}

# Install Hyprland from Arch Linux ARM, explicitly, by repository.
#
# `pacman -S hyprland` resolves against the whole configuration and Omarchy's
# repository comes FIRST in it (that is deliberate: Omarchy must win for its own
# packages). "first takes precedence ... regardless of version number" is what
# pacman.conf(5) says, so asking in the normal way always lands on Omarchy's
# broken build. Naming the repository is the one form that steps around the
# order, and "an enabled repository can be operated on explicitly, regardless
# of the Usage level" is the documented guarantee for it.
#
# This is what the reference project does, and it does it by having no [omarchy]
# section at all: on that stick `pacman -S hyprland` can only mean ALARM's.
install_hyprland_from_alarm() {
  install_pkg_stubborn alarm/hyprland && return 0
  # A rootfs whose mirrorlist is stale may not have the package yet.
  pacman -Syy --noconfirm >>/var/log/omarchy-install.log 2>&1 || true
  install_pkg_stubborn alarm/hyprland && return 0
  # Say what ALARM actually offers, so the next run does not have to guess.
  local al
  al="$(pacman -Si alarm/hyprland 2>/dev/null | sed -n 's/^Version *: *//p' | head -n1)"
  if [[ -n "$al" ]]; then
    warn "Arch Linux ARM publishes hyprland $al but it will not install here."
  else
    warn "Arch Linux ARM does not offer hyprland at all in the current sync data."
  fi
  return 1
}

install_hyprland_first() {
  if pacman -Qq hyprland >/dev/null 2>&1; then
    if hyprland_matches_alarm; then
      log "hyprland already installed and it matches ALARM's hyprgraphics"
      return 0
    fi
    # Installed, but built against a hyprgraphics that does not exist: the
    # twelfth run's state. Installing it again cannot help - the README said so
    # and it was right - but REPLACING it with ALARM's build can, because that
    # build is made against the hyprgraphics the same mirror publishes.
    log "hyprland is installed but its sonames do not match: replacing it with Arch Linux ARM's build"
    if install_hyprland_from_alarm; then
      log "hyprland replaced with Arch Linux ARM's build"
      return 0
    fi
    warn "  Arch Linux ARM's build did not install either; keeping the installed one"
    return 0
  fi

  # The order matters, and it is the opposite of the first attempt: ALARM first.
  # Its Hyprland and its hyprgraphics are built together, from the same tree, so
  # they cannot disagree - which is exactly what the reference project relies on.
  if install_hyprland_from_alarm; then
    log "hyprland installed from Arch Linux ARM"
    return 0
  fi
  warn "  Trying Omarchy's aarch64 repository instead..."

  install_pkg_stubborn hyprland && { log "hyprland installed (from Omarchy's aarch64 repository)"; return 0; }

  # The current hyprland wants a hyphenation library newer than the one the
  # repositories publish ("hyprgraphics-0.8.0-1 is up to date -- skipping", while
  # hyprland asks for libhyprgraphics.so=6-64). The newest hyprland then cannot
  # be satisfied by anything - but an OLDER one, built against the hyprgraphics
  # that actually exists, can be.
  #
  # pacman's cache is not the place to look: it is emptied by the install and
  # never holds a package that was never downloaded. The package FILE in the
  # repository is: "download this URL" ignores dependencies and the version is
  # visible before anything is written.
  warn "hyprland in the repository needs a newer hyprgraphics than exists here."
  warn "  Looking for an older hyprland in the repository that fits..."
  local hypr_url hypr_ver
  # The last few versions the repository still serves. A rolling repository
  # keeps the previous ones for exactly this reason.
  for hypr_ver in $(pacman -Si hyprland 2>/dev/null | sed -n 's/^Version *: *//p' | head -n1 | \
                     awk -F. '{ if ($3+0 > 0) {
                                  printf "%s.%s.%d", $1, $2, $3-1
                                } else if ($2+0 > 0) {
                                  printf "%s.%d.0", $1, $2-1
                                } else if ($1+0 > 0) {
                                  printf "%d.0.0", $1-1
                                }
                              }') ; do
    hypr_url="https://pkgs.omarchy.org/$CHANNEL/aarch64/hyprland-$hypr_ver-1-aarch64.pkg.tar.zst"
    curl -fsSI --connect-timeout 5 --max-time 15 "$hypr_url" >/dev/null 2>&1 || continue
    if curl -fsSL --connect-timeout 10 --max-time 300 -o /tmp/hyprland-old.pkg.tar.zst "$hypr_url" 2>/dev/null \
       && pacman -U --noconfirm --noprogressbar /tmp/hyprland-old.pkg.tar.zst >>/var/log/omarchy-install.log 2>&1; then
      log "hyprland $hypr_ver installed (an older build whose dependencies exist)"
      rm -f /tmp/hyprland-old.pkg.tar.zst
      return 0
    fi
  done
  rm -f /tmp/hyprland-old.pkg.tar.zst 2>/dev/null || true
  warn "  No older hyprland fits either: the repositories are out of step."
  return 1
}

install_pkg_stubborn() {
  local p="$1" attempt
  for attempt in 1 2 3; do
    pacman -S --needed --noconfirm --noprogressbar "$p" >>/var/log/omarchy-install.log 2>&1 && return 0
    (( attempt == 3 )) && break
    case "$attempt" in
      1) if mirrors_are_fresh; then
           log "$p: retrying without a database refresh (refreshed less than ${SYNC_TTL_MINUTES} min ago)"
         else
           log "$p: refreshing the package database and retrying"
           pacman -Syy --noconfirm >>/var/log/omarchy-install.log 2>&1 && mark_mirrors_fresh || true
         fi ;;
      2) log "$p: installing the dependency the failure named, then retrying"
         # Name the thing pacman could not resolve, if it named one, and ask for
         # it directly: on this repository set, hyprgraphics has been seen to be
         # absent from the resolved set while being installable on its own.
         local missing
         missing="$(tail -n 30 /var/log/omarchy-install.log 2>/dev/null \
           | sed -n 's/.*cannot resolve "\([^"]*\)".*/\1/p' | head -n 1)"
         missing="${missing%%.so*}"   # libhyprgraphics.so=6-64 -> libhyprgraphics
         missing="${missing#lib}"     # libhyprgraphics -> hyprgraphics (the package name)
         if [[ -n "$missing" ]]; then
           log "$p: asking for $missing directly"
           pacman -S --needed --noconfirm --noprogressbar "$missing" >>/var/log/omarchy-install.log 2>&1 || true
         fi
         ;;
    esac
  done
  return 1
}

# Before the meta-package, so the compositor is never hostage to it. This does
# not depend on omarchy_core_ok: that flag is about the meta-package, and the
# whole point is that the two can disagree.
install_hyprland_first || true

omarchy_core_ok=1
for p in omarchy-settings omarchy; do
  if pacman -Qq -- "$p" >/dev/null 2>&1; then log "$p already installed"; continue; fi
  if install_pkg_stubborn "$p"; then
    log "$p installed"
    continue
  fi
  omarchy_core_ok=0
  warn "$p could not be installed. pacman said:"
  tail -n 8 /var/log/omarchy-install.log 2>/dev/null | sed 's/^/      /' >&2 || true
  # Say precisely which of the three possible problems this is. They look
  # identical in pacman's output and have completely different fixes:
  #
  #   a) the library is not installed at all      -> install it
  #   b) it is installed, at the wrong version    -> install the version Hyprland
  #                                                  was built against
  #   c) the repository has no such package       -> nothing to install
  #
  # The ninth run was case (b): "hyprgraphics-0.8.0-1 is up to date -- skipping",
  # while hyprland wanted libhyprgraphics.so=6-64. An earlier version of this
  # message said (c) and sent the user looking for a package that was already
  # there. Never claim a package is missing without looking at what is installed.
  hp_inst="$(pacman -Q hyprgraphics 2>/dev/null | awk '{print $2}')"
  if [[ -n "$hp_inst" ]]; then
    warn "hyprgraphics is installed ($hp_inst) but hyprland was built against a"
    warn "  different soname (it wants libhyprgraphics.so=6-64). Installing the"
    warn "  package again cannot help: the versions do not match."
    warn "  Useful next step, on the stick:"
    warn "    pacman -Si hyprgraphics      # what the repositories offer"
    warn "    pacman -Si hyprland          # what it asks for"
    warn "  If both are the same channel and still disagree, the aarch64 repository"
    warn "  is out of step with itself and no local fix exists."
  elif pacman -Si hyprgraphics >/dev/null 2>&1; then
    warn "hyprgraphics is available but not installed. Try:  pacman -Sy hyprgraphics"
  else
    warn "hyprgraphics is in none of the repositories this stick has."
  fi
done

if (( ! omarchy_core_ok )); then
  warn "Omarchy itself is not fully installed: the session below will still be set up,"
  warn "and the terminal console will be kept enabled so the machine boots to something usable."
fi

# The recovery console is installed whether or not the desktop worked.
#
# cage appears in no package list; it only ever arrives through the rescue step
# in 2b, which runs before the repositories are trusted. On the sixth real run
# the rescue failed at that point, omarchy then succeeded, and the desktop was
# enabled - so the machine had a compositor that might not come up and, if it
# did not, nothing at all to fall back to. A desktop is not installed until the
# way out of it is.
if ! pacman -Qq seatd cage foot >/dev/null 2>&1; then
  log "Second attempt at the recovery console, now that the network is proven"
  if pacman --config "$rescue_conf" -S --needed --noconfirm --noprogressbar \
      seatd cage foot foot-terminfo wpa_supplicant iw pciutils sudo nano \
      >>/var/log/omarchy-install.log 2>&1; then
    log "recovery console installed on the second attempt"
  else
    warn "still could not install the console: the desktop will be the only session"
    tail -n 8 /var/log/omarchy-install.log 2>/dev/null | sed 's/^/      /' >&2 || true
  fi
fi

# --- 6b. the Mali GPU userspace ----------------------------------------------
# Without this, Hyprland comes up on llvmpipe or not at all, and the screen stays
# black. Omarchy ships no aarch64 GPU userspace for a Mali-G57, and the one that
# is known to work on this exact board (ChromeOS's own libmali plus a small EGL
# shim) is produced by the reference installer's install-hyprland.sh, which is
# already on the stick at /home/alarm/install-hyprland.sh.
#
# --gpu-only installs the driver, the launcher (/usr/local/bin/hyprland-mali)
# and the probe, and touches nothing else: no packages, no config, no display
# unit. That is exactly the part this fork needs, because the session, the
# config and the unit are Omarchy's (see cmed-omarchy-session, which already
# prefers /usr/local/bin/hyprland-mali when it exists).
#
# It reads libmali out of the ChromeOS ROOT-A partition, read-only, from the
# kernel that is already running, so it works on the stick with no second
# computer. If ChromeOS has been erased, it has nowhere to read from: that is a
# warning here, not a failure, because a console is still a usable machine.
mali_ok=0
if (( omarchy_core_ok )); then
  mali_launcher=/usr/local/bin/hyprland-mali
  if [[ -x "$mali_launcher" ]]; then
    log "the Mali GPU launcher is already installed"
    mali_ok=1
  elif [[ -f /home/alarm/install-hyprland.sh ]]; then
    # It compiles the EGL shim and two probes, so it needs a compiler, readelf
    # and the EGL/DRM headers. None of these is in Omarchy's package set, and
    # installing them AFTER is too late: install-hyprland.sh checks first and
    # exits with "gcc is missing" every time - which is the "install-graphic is
    # not installed" loop the twelfth run ended on.
    log "Installing the tools the Mali userspace needs (gcc, binutils, headers)"
    pacman -S --needed --noconfirm --noprogressbar \
      gcc binutils libglvnd libdrm mesa >>/var/log/omarchy-install.log 2>&1 || \
      warn "could not install the build tools; the Mali userspace will be skipped"
    log "Installing the Mali GPU userspace (libmali from ChromeOS + EGL shim)"
    # FORCE_BOARD: the check refuses anything but google,tarkin, which is what
    # this is; on this kernel the board name is not always readable, and
    # refusing to install the GPU because of that would be worse than useless.
    # --skip-gpu-test: the probe needs a running compositor to mean anything;
    # the session below is what actually proves it.
    if FORCE_BOARD=1 bash /home/alarm/install-hyprland.sh --gpu-only --skip-gpu-test --no-gnome \
        >>/var/log/omarchy-install.log 2>&1; then
      [[ -x "$mali_launcher" ]] && mali_ok=1
      log "Mali GPU userspace installed${mali_ok:+ }"
    else
      tail -n 10 /var/log/omarchy-install.log 2>/dev/null | sed 's/^/      /' >&2 || true
    fi
    if (( ! mali_ok )); then
      warn "the Mali GPU userspace could not be installed; Hyprland will have to"
      warn "  use software rendering. That is slow but it does draw."
      warn "  Retry on the stick:  sudo bash ~/install-hyprland.sh --gpu-only"
    fi
  else
    warn "/home/alarm/install-hyprland.sh is not on this stick: no Mali userspace"
  fi
fi

# --- 7. prove it is Omarchy --------------------------------------------------
# A repository carrying the right names but not Omarchy's files would pass
# every check above and produce a black screen.
if (( ! omarchy_core_ok )); then
  # Nothing to verify: the package is not installed. Dying here would defeat
  # the whole point of continuing, which is to leave a usable console.
  warn "skipping the Omarchy self-checks: the package is not installed"
else
  [[ -x /usr/bin/omarchy ]] || die "/usr/bin/omarchy is missing after installing omarchy"
  [[ -f /usr/share/omarchy/bin/omarchy-provision-first-run ]] \
    || die "/usr/share/omarchy is incomplete (omarchy-settings did not install its files)"
  [[ -d /usr/share/omarchy/config/hypr ]] \
    || warn "/usr/share/omarchy/config/hypr is missing: Omarchy's defaults may not be in place"
fi

# --- 8. Omarchy's own system setup ------------------------------------------
# The same entry point Omarchy's ISO runs in the target chroot. The chroot
# shares the running kernel's /sys and /proc, so its hardware detection sees
# this board, not a container.
log "Running Omarchy's system setup (first install)"
export OMARCHY_FIRST_INSTALL=1 OMARCHY_PATH=/usr/share/omarchy
if (( omarchy_core_ok )); then
  /usr/bin/omarchy apply system --install-user "$USER_NAME" --first-install >>/var/log/omarchy-install.log 2>&1 \
    || warn "omarchy apply system reported failures (see /var/log/omarchy-install.log); the session is configured next and does not depend on it"
fi

# --- 9. the session ----------------------------------------------------------
# Runs last: it needs the packages, a user, and a pacman.conf it can re-hold.
bash "$HERE/20-session.sh"
rc=$?
(( rc == 0 )) || die "the session step failed ($rc)"
exit 0
