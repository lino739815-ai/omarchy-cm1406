#!/bin/bash
# Point the target at Omarchy's session instead of upstream's terminal console.
# Runs inside the chroot, last, from install-omarchy.sh.
#
# This is the same configuration as the release's own step 06, reduced to what
# can be decided from inside the target: files in, units enabled, seatd told
# this kernel has no VT. Which GPU path to take is NOT decided here: it is
# decided when the session starts, from the running kernel and its modules.
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
log()  { printf '   %s\n' "$*"; }
warn() { printf '   [!] %s\n' "$*" >&2; }
die()  { printf '   [-] %s\n' "$*" >&2; exit 1; }

# Insert a key into pacman's [options] section. Appending to the end of the
# file puts it in the last repository section, where pacman ignores it:
#   warning: config file /etc/pacman.conf, line 34: directive 'IgnorePkg' in
#            section 'alarm' not recognized.
conf_set_option() {
  local key="$1" value="$2" f="${3:-/etc/pacman.conf}"
  [[ -f "$f" ]] || return 1
  if grep -q "^[[:space:]]*$key[[:space:]]*=" "$f"; then
    sed -i "s|^[[:space:]]*$key[[:space:]]*=.*|$key = $value|" "$f"
    return 0
  fi
  awk -v k="$key" -v v="$value" '
    /^\[options\]/ && !done { print; print k " = " v; done = 1; next }
    { print }
    END { exit (done ? 0 : 1) }
  ' "$f" >"$f.cmed" && mv "$f.cmed" "$f" && chmod 644 "$f"
}

SRC="$HERE/system"
[[ -d "$SRC" ]] || die "$SRC is missing: the payload was not copied completely"
U="$(tr -d '[:space:]' <"$HERE/INSTALL_USER" 2>/dev/null)"; U="${U:-alarm}"
[[ -d "/home/$U" ]] || die "no home directory for $U: the reference installer creates it before this step"

put() {
  local rel="$1" mode="${2:-644}"
  [[ -f "$SRC/$rel" ]] || { warn "missing $rel in the payload"; return 1; }
  install -D -m "$mode" "$SRC/$rel" "/$rel"
}

for f in \
  usr/local/bin/omarchy-cmed:755 \
  usr/local/bin/omarchy-cmed-first-boot:755 \
  usr/local/bin/cmed-install-emmc:755 \
  usr/local/bin/cmed-omarchy-session:755 \
  usr/local/libexec/omarchy-cmed/boot-good:755 \
  usr/local/libexec/omarchy-cmed/console:755 \
  usr/local/libexec/omarchy-cmed/cmed-cpu-boost:755 \
  etc/systemd/system/omarchy-desktop@.service:644 \
  etc/systemd/system/omarchy-console@.service:644 \
  etc/systemd/system/omarchy-cmed-fallback.service:644 \
  etc/systemd/system/omarchy-cmed-fallback.timer:644 \
  etc/pam.d/omarchy-login:644 \
  etc/pam.d/greetd:644 \
  etc/systemd/journald.conf.d/99-omarchy-cmed.conf:644 \
  usr/local/libexec/omarchy-cmed/desktop-fallback:755 \
  etc/systemd/system/omarchy-cmed-boot-good.service:644 \
  etc/systemd/system/seatd.service.d/novt.conf:644 \
  etc/tmpfiles.d/omarchy-cmed-seat.conf:644 \
  etc/omarchy-cmed/session.env:644
do
  put "${f%:*}" "${f##*:}"
done

mkdir -p /var/lib/omarchy-cmed /etc/omarchy-cmed
printf '%s\n' "$U" >/var/lib/omarchy-cmed/user

# A permanent copy of the payload. The one at /var/tmp/omarchy-cmed-payload is
# what this install used, but /var/tmp is cleaned by systemd after 30 days, and
# "install the desktop later" is exactly a month-later operation. Keeping it
# under /var/lib makes `omarchy-cmed desktop` work at any time, offline.
if [[ -d "$HERE" && "$HERE" != /var/lib/omarchy-cmed/payload ]]; then
  rm -rf /var/lib/omarchy-cmed/payload
  mkdir -p /var/lib/omarchy-cmed/payload
  cp -a "$HERE/." /var/lib/omarchy-cmed/payload/ 2>/dev/null \
    || warn "could not keep a copy of the payload in /var/lib/omarchy-cmed/payload"
fi
if [[ -f "$HERE/OMARCHY_VERSION" ]]; then
  tr -d '[:space:]' <"$HERE/OMARCHY_VERSION" >/var/lib/omarchy-cmed/omarchy-version
else
  warn "OMARCHY_VERSION is missing from the payload; the installed version will read unknown"
  printf 'unknown\n' >/var/lib/omarchy-cmed/omarchy-version
fi
[[ -f "$HERE/OVERLAY_VERSION" ]] && tr -d '[:space:]' <"$HERE/OVERLAY_VERSION" >/var/lib/omarchy-cmed/overlay-version

# console.env names the user whose session owns the display.
if [[ -f /etc/omarchy-cmed/console.env ]]; then
  sed -i "s/^CMED_USER=.*/CMED_USER=$U/" /etc/omarchy-cmed/console.env
else
  sed "s/^CMED_USER=.*/CMED_USER=$U/" "$SRC/etc/omarchy-cmed/console.env" >/etc/omarchy-cmed/console.env
fi

# seatd: this kernel has no VT, so it must not wait for one. Without this the
# session fails at "could not open seat", which looks exactly like a GPU fault.
mkdir -p /etc/systemd/system/seatd.service.d
printf '[Service]\nEnvironment=SEATD_VTBOUND=0\n' >/etc/systemd/system/seatd.service.d/novt.conf

# --- the seat ---------------------------------------------------------------
# seatd hands the seat to a client whose user is in the "seat" group (or root),
# and nothing in Omarchy 4.6 grants it: Hyprland would start and die with
# "could not open seat", which looks exactly like a broken GPU. This is the
# same check the overlay's own step 06 makes, done here because this is the
# only place that runs on the stick during the install.
seat_gid="$(awk -F: '$1 == "seat" {print $3}' /etc/group 2>/dev/null || true)"
if [[ -z "$seat_gid" ]]; then
  # seatd's package uses 986; match it so a later seatd install does not
  # silently create a second group.
  printf 'seat:x:986:\n' >>/etc/group
  seat_gid=986
  [[ -f /etc/gshadow ]] && grep -q '^seat:' /etc/gshadow || printf 'seat:!::%s\n' "$U" >>/etc/gshadow 2>/dev/null || true
  warn "no 'seat' group existed: created it (gid $seat_gid)"
fi

in_seat() {
  local primary=""
  primary="$(awk -F: -v u="$U" '$1 == u {print $4}' /etc/passwd 2>/dev/null || true)"
  [[ "$primary" == "$seat_gid" ]] && return 0
  awk -F: -v g="$seat_gid" -v u="$U" '
    $3 == g { n = split($4, a, ","); for (i = 1; i <= n; i++) if (a[i] == u) f = 1 }
    END { exit !f }' /etc/group 2>/dev/null
  return $?
}
if ! in_seat; then
  awk -F: -v g="$seat_gid" -v u="$U" 'BEGIN{FS=OFS=":"}
    $3 == g { if ($4 == "") $4 = u; else if ("," $4 "," !~ "," u ",") $4 = $4 "," u } {print}' \
    /etc/group >/etc/group.cmed && mv /etc/group.cmed /etc/group && chmod 644 /etc/group
  in_seat || die "could not add $U to the seat group: the session would never get a seat"
  log "$U added to the seat group (without it, seatd refuses the session)"
else
  log "$U is in the seat group"
fi

# The other groups the session needs, without usermod against a bind-mounted
# /etc (the same edit, in place).
# Create a group that is missing, at a FIXED id, and never at an id that is
# already taken.
#
# This used to be `printf '%s:x:986%s:\\n' "$g" "$RANDOM"`: a random suffix on a
# fixed prefix. Two things wrong with that. RANDOM is not a source of unique
# ids - two groups could land on the same number in one run, and the second one
# would silently never be usable. And a GID is not a preference: files on the
# stick are owned by these numbers (video, render, input, audio), so a GID that
# differs from the one the packaged tools expect means a session that cannot
# open the GPU or the sound card, with no error that mentions groups.
#
# These four are the standard Arch Linux ids for the same groups, which is what
# the packages on this stick were built around. wheel keeps its own.
cmed_ensure_group() {
  local g="$1" want="$2" n
  awk -F: -v n="$g" '$1 == n {found=1} END {exit !found}' /etc/group 2>/dev/null && return 0
  # Pick the wanted id, or the first free one after it.
  n="$want"
  while awk -F: -v id="$n" '$3 == id {found=1} END {exit !found}' /etc/group 2>/dev/null; do
    n=$((n + 1))
  done
  printf '%s:x:%s:\n' "$g" "$n" >>/etc/group
  log "created the $g group with GID $n"
}
for g in video input render audio wheel; do
  case "$g" in
    video)  cmed_ensure_group "$g" 986 ;;
    render) cmed_ensure_group "$g" 985 ;;
    input)  cmed_ensure_group "$g" 984 ;;
    audio)  cmed_ensure_group "$g" 983 ;;
    wheel)  cmed_ensure_group "$g" 998 ;;
  esac
  gid="$(awk -F: -v n="$g" '$1 == n {print $3}' /etc/group 2>/dev/null || true)"
  [[ -n "$gid" ]] || { warn "could not create the $g group"; continue; }
  awk -F: -v g="$gid" -v u="$U" 'BEGIN{FS=OFS=":"}
    $3 == g { if ($4 == "") $4 = u; else if ("," $4 "," !~ "," u ",") $4 = $4 "," u } {print}' \
    /etc/group >/etc/group.cmed && mv /etc/group.cmed /etc/group
done
chmod 644 /etc/group

# Linger: /run/user/<uid> and the user manager must exist before the session
# asks seatd for the seat.
mkdir -p /var/lib/systemd/linger
: >"/var/lib/systemd/linger/$U"

# The session, enabled for this user; the terminal console stays available as
# the recovery mode but no longer owns the panel.
WANTS=/etc/systemd/system/multi-user.target.wants
mkdir -p "$WANTS"

# Which one owns the panel. The test is Hyprland, not the omarchy package.
#
# "omarchy" is a meta-package: on this architecture its own dependency graph is
# what cannot be resolved. The compositor is a separate question and a separate
# install (step 6 of install-omarchy.sh, which takes it from ALARM - see
# hyprland_matches_alarm there for why Omarchy's own build cannot be used: it
# asks for a libhyprgraphics soname that no aarch64 repository publishes).
# So a stick can have a perfectly good compositor and a failed meta-package. The
# previous test then chose the console - and the user, who asked for a desktop,
# got a terminal on a machine that could have drawn.
#
# That is the whole point of this project: the desktop starts by itself. The
# question is therefore "is there a compositor", and nothing else.
if { command -v Hyprland >/dev/null 2>&1 || [[ -x /usr/bin/Hyprland ]]; } \
   && command -v uwsm >/dev/null 2>&1; then
  ln -sfn /etc/systemd/system/omarchy-desktop@.service "$WANTS/omarchy-desktop@$U.service"
  rm -f "$WANTS/omarchy-console@$U.service"
  # A desktop that does not come up must hand the machine back to the console.
  # There is no VT on this kernel, so a black screen cannot be switched away
  # from - the sixth run ended exactly there. The timer does the giving back.
  mkdir -p /etc/systemd/system/timers.target.wants
  ln -sfn /etc/systemd/system/omarchy-cmed-fallback.timer     /etc/systemd/system/timers.target.wants/omarchy-cmed-fallback.timer
  log "Omarchy session enabled for $U (fallback to the console armed at 45 s)"
else
  if pacman -Qq omarchy >/dev/null 2>&1; then
    warn "omarchy is installed but there is no Hyprland on this stick: console instead"
  else
    warn "no Hyprland on this stick: enabling the terminal console instead"
  fi
  ln -sfn /etc/systemd/system/omarchy-console@.service "$WANTS/omarchy-console@$U.service"
  rm -f "$WANTS/omarchy-desktop@$U.service"
  rm -f /etc/systemd/system/timers.target.wants/omarchy-cmed-fallback.timer
  if ! pacman -Qq cage foot >/dev/null 2>&1; then
    warn "and cage/foot are not installed either: the machine may boot to a black screen."
    warn "  Recover from ChromeOS: see docs/RECUPERATION.md."
  fi
fi
rm -f "$WANTS/tarkin-console.service"
# tarkin-firstboot and tarkin-smooth are the reference installer's own desktop
# staging (Mali userspace, sound, Hyprland). Omarchy's packages already carry a
# working session for this board, so those two would only race it for DRM.
rm -f "$WANTS/tarkin-firstboot.service" "$WANTS/tarkin-smooth.service"
ln -sfn /dev/null /etc/systemd/system/tarkin-console.service

# tarkin-display chose between cage+foot, Hyprland and SDDM, and rewrote
# default.target and /etc/tarkin/display-owner to do it. Those choices are now
# omarchy-desktop@ (the default), omarchy-console@ and nothing, so the switcher
# forwards to omarchy-cmed. The reference script is kept beside it because
# tarkin-desktop calls it by name.
if [[ -f /usr/local/bin/tarkin-display && ! -e /usr/local/bin/tarkin-display.base ]]; then
  mv /usr/local/bin/tarkin-display /usr/local/bin/tarkin-display.base
  cat >/usr/local/bin/tarkin-display <<'WRAP'
#!/bin/bash
# Replaced by omarchy-cmed: one desktop (Omarchy) and one recovery console.
# hyprland -> the Omarchy session, terminal -> the cage+foot console.
# The reference installer's script is /usr/local/bin/tarkin-display.base.
case "${1:-}" in
  hyprland) exec omarchy-cmed display desktop ;;
  terminal) exec omarchy-cmed display console ;;
  xfce) echo "XFCE is not installed on this stick; use hyprland or terminal." >&2; exit 1 ;;
  *) exec omarchy-cmed display "${@:-show}" ;;
esac
WRAP
  chmod 755 /usr/local/bin/tarkin-display
  log "tarkin-display forwards to omarchy-cmed (the reference script is .base)"
fi

# The boot path, held again: omarchy-apply-pacman renders Omarchy's own
# pacman.conf over ours and drops whatever IgnorePkg it finds. It goes into
# [options], not at the end of the file (see conf_set_option).
conf_set_option IgnorePkg "linux-aarch64 linux-aarch64-headers linux-firmware mkinitcpio busybox" /etc/pacman.conf \
  || warn "could not re-apply IgnorePkg: a later pacman -Syu could replace the ChromeOS kernel"

# greetd is what Omarchy's setup enables. This kernel has no VT, so it cannot
# draw; the unit below takes its place. Removing the enablement keeps boot from
# waiting on a display manager that can never come up.
rm -f /etc/systemd/system/display-manager.service
rm -f "$WANTS/greetd.service"
rm -f /etc/systemd/system/multi-user.target.wants/greetd.service

# Hyprland's PAM service: without it there is no logind session at all, and the
# screen stays black with nothing in the journal to explain why.
if [[ ! -f /etc/pam.d/omarchy-login ]]; then
  warn "/etc/pam.d/omarchy-login is missing (omarchy-settings did not install it): the session would get no logind session"
elif [[ ! -f /etc/pam.d/greetd ]]; then
  # omarchy-login includes the greetd stack. Missing includes fail closed: no
  # session at all, with nothing in the journal that names the cause.
  warn "/etc/pam.d/greetd is missing: omarchy-login includes it, so the session would fail to open"
fi

# The CM1406 touches Omarchy cannot know about run once, on the first login:
# the panel's rotation, the touchpad, the sound card, CPU boost.
for home in "/home/$U" /root /etc/skel; do
  [[ -d "$home" ]] || continue
  install -D -m 644 "$SRC/etc/skel/.config/autostart/omarchy-cmed-first-boot.desktop" \
    "$home/.config/autostart/omarchy-cmed-first-boot.desktop" 2>/dev/null || warn "could not install the first-boot hook in $home"
done
uid="$(id -u "$U" 2>/dev/null || echo 1000)"
gid="$(id -g "$U" 2>/dev/null || echo 1000)"
chown -R "$uid:$gid" "/home/$U/.config" 2>/dev/null || true

log "Omarchy session enabled for $U (seatd without VT; GPU path chosen at start)"
exit 0
