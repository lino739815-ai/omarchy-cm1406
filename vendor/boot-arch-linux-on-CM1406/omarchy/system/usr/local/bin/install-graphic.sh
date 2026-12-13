#!/bin/bash
# install-graphic.sh - put the graphical desktop on this stick, now, without
# rebuilding it.
#
# Why this exists: the install can finish with the terminal console only, when
# Omarchy's package graph cannot be resolved on aarch64 at that moment. The
# machine then boots and works, but there is no desktop - and rebuilding a stick
# to get one costs two hours of USB writing.
#
# This is the same job as the reference project's `tarkin-desktop`: a script on
# the stick, run by the user, that installs the graphics stack and makes it the
# session that starts at boot. Unlike tarkin-desktop it installs Omarchy's
# desktop rather than niri or a bare Hyprland config.
set -uo pipefail

SELF_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
PAYLOAD=/var/lib/omarchy-cmed/payload
[[ -x "$PAYLOAD/install-omarchy.sh" ]] && PAYLOAD_OK=1 || PAYLOAD_OK=0

say()  { printf '[*] %s\n' "$*"; }
ok()   { printf '[+] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }
die()  { printf '[-] %s\n' "$*" >&2; exit 1; }
need_root() { [[ ${EUID:-$(id -u)} -eq 0 ]] || exec sudo -- "$0" "$@"; }

usage() {
  cat <<'EOF'
Usage: sudo install-graphic.sh          install the desktop and start it at boot
       sudo install-graphic.sh --status  show what starts at boot now

What it does, in order:
  1. repairs the local package database if an entry is half-written
  2. brings the rootfs up to date (pacman -Syu), so versions match
  3. installs Hyprland and Omarchy's desktop packages
  4. installs the Mali GPU userspace (ChromeOS libmali + EGL shim)
  5. makes the desktop the session that starts at boot

It is safe to run again: every step is idempotent and only what is missing is
downloaded. The terminal console keeps working throughout, and if the desktop
fails to start, a 45 second timer gives the console back automatically.
EOF
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  --status)
    echo "what starts at boot:"
    for u in omarchy-desktop omarchy-console; do
      if [[ -L "/etc/systemd/system/multi-user.target.wants/$u@$(id -un).service" ]]; then
        echo "  $u@$(id -un).service  (enabled)"
      fi
    done
    echo "Hyprland: $(command -v Hyprland >/dev/null 2>&1 && Hyprland --version 2>/dev/null | head -1 || echo 'not installed')"
    echo "Mali launcher: $([[ -x /usr/local/bin/hyprland-mali ]] && echo present || echo absent)"
    echo "Omarchy: $(pacman -Q omarchy 2>/dev/null || echo 'not installed')"
    exit 0 ;;
  "") ;;
  *) die "unknown argument: $1 (try --help)" ;;
esac

need_root "$@"

(( PAYLOAD_OK )) || die "the installer payload is gone ($PAYLOAD/install-omarchy.sh is missing).
Rebuild the stick, or copy it back from the release archive into $PAYLOAD."

say "This downloads up to 4 GiB and can take 20 to 60 minutes on Wi-Fi."
say "The terminal keeps working the whole time; nothing is interrupted."
echo

# The payload does all five steps; it is the same code the installer runs, so
# there is no second path that can disagree with the first.
if ! bash "$PAYLOAD/install-omarchy.sh"; then
  warn "the installer reported a problem; checking what is actually on the machine"
fi

# Hyprland and hyprgraphics must come from the same repository, or pacman keeps
# one candidate for each half of the pair and the transaction fails forever.
#
# Verified on archlinuxarm.org, 2026-12-09: ALARM publishes hyprgraphics 0.8.0-1
# (Provides libhyprgraphics.so=7-64) and hyprland 0.57.2-4, built the same day.
# A Hyprland asking for =6-64 therefore did not come from ALARM: it came from
# Omarchy's repository, which builds it against a hyprgraphics it does not
# publish for aarch64.
#
# pacman.conf(5): the first repository wins "regardless of version number", and
# Omarchy is first on purpose. Naming the repository is the one form that steps
# around that order - and "an enabled repository can be operated on explicitly"
# is the documented guarantee. This is what the reference project gets by having
# no [omarchy] section at all: on that stick, `pacman -S hyprland` can only mean
# Arch Linux ARM's build.
soname_of() {
  pacman -Qi "$1" 2>/dev/null | sed -n 's/^Provides *: *//p' | tr ' ' '\n' \
    | sed -n "s/^libhyprgraphics\.so=\([0-9]*\)-64$/\1/p" | head -n1
}
need="$(soname_of hyprland)"
have="$(soname_of hyprgraphics)"
if [[ -n "$need" ]]; then
  if [[ "$need" == "$have" ]]; then
    ok "Hyprland and hyprgraphics agree (libhyprgraphics.so=$need)."
  else
    warn "Hyprland wants libhyprgraphics.so=$need, hyprgraphics provides $have."
    say "Replacing Hyprland with Arch Linux ARM's build, made against hyprgraphics."
    if pacman -S --needed --noconfirm --noprogressbar alarm/hyprland; then
      ok "Hyprland now comes from Arch Linux ARM (libhyprgraphics.so=$have)."
    else
      warn "Arch Linux ARM's build did not install; Hyprland is left as it was."
      warn "  Nothing here can rebuild a package that a repository does not publish."
    fi
  fi
  echo
fi

# The Mali userspace, separately and explicitly.
#
# This is what makes the difference between a desktop that draws and one that
# does not on this board, and it is the step that fails quietly: the payload
# skips it when gcc or the EGL headers are missing. Running it here, after the
# package step has installed those tools, is the second chance - and it is the
# one the user can trigger without rebuilding anything.
if [[ -x /home/alarm/install-hyprland.sh ]] && [[ ! -x /usr/local/bin/hyprland-mali ]]; then
  say "Installing the Mali GPU userspace (this is what makes Hyprland draw)."
  if FORCE_BOARD=1 bash /home/alarm/install-hyprland.sh --gpu-only --skip-gpu-test --no-gnome; then
    ok "Mali GPU userspace installed."
  else
    warn "the Mali GPU userspace could not be installed; Hyprland would fall back"
    warn "  to software rendering (slow, but it draws). The reason is above."
  fi
  echo
fi

if command -v Hyprland >/dev/null 2>&1 || [[ -x /usr/bin/Hyprland ]]; then
  ok "Hyprland is installed."
  if [[ -L "/etc/systemd/system/multi-user.target.wants/omarchy-desktop@$(id -un).service" ]]; then
    ok "The desktop starts by itself at boot."
    say "Reboot:  sudo reboot"
  else
    say "Making the desktop the session that starts at boot."
    omarchy-cmed display desktop || warn "could not switch the session; run: sudo omarchy-cmed display desktop"
    say "Reboot:  sudo reboot"
  fi
else
  die "Hyprland could not be installed. The terminal still works and nothing was broken.
The reason is above and in /var/log/omarchy-install.log.
Two commands that help:
  omarchy-cmed why
  pacman -Si hyprland ; pacman -Si hyprgraphics"
fi
