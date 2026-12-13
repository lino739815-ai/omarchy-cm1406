#!/bin/bash
# Step 06-session: replace the base stick's terminal-first console with the
# Omarchy session, as a systemd unit (there is no VT to log in from and no
# display manager that works on this board).
#
# Files come from the release's overlay/root tree, so what lands on the stick
# is exactly what the release ships and what tests/ reads. This step only
# decides what gets enabled for whom.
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
U="$(cmed_stick_user "$MNT")"
UID_N="$(awk -F: -v u="$U" '$1 == u {print $3}' "$MNT/etc/passwd")"

SRC="$CMED_ROOT/overlay/root"
[[ -d "$SRC" ]] || cmed_die "Missing $SRC (the release is incomplete)."

cmed_log "Installing the Omarchy session for $U"

changed=()
# cmed_install_if_changed returns 0 when it copied (the file changed) and 1
# when the destination was already identical.
inst() {
  local rel="$1" mode="${2:-644}"
  if cmed_install_if_changed "$SRC/$rel" "$MNT/$rel" "$mode"; then
    changed+=("$(basename "$rel")")
  fi
}
inst usr/local/bin/cmed-omarchy-session 755
inst usr/local/bin/omarchy-cmed 755
inst usr/local/bin/omarchy-cmed-first-boot 755
inst usr/local/libexec/omarchy-cmed/cmed-cpu-boost 755
# The panel every login shell prints. It was written for this project and never
# installed: `grep -c shell-notice 06-session.sh` was 0, so a stick with no
# desktop booted to a bare prompt with nothing to read. That is the one place a
# user looks, so it is installed now, and 04-skel.sh already sources it.
inst usr/local/libexec/omarchy-cmed/shell-notice 644
inst usr/local/libexec/omarchy-cmed/console 755
inst usr/local/libexec/omarchy-cmed/boot-good 755
inst usr/local/bin/cmed-install-emmc 755
inst etc/systemd/system/omarchy-cmed-boot-good.service 644
inst etc/systemd/system/omarchy-desktop@.service 644
inst etc/systemd/system/omarchy-console@.service 644
inst etc/systemd/system/seatd.service.d/novt.conf 644
inst etc/tmpfiles.d/omarchy-cmed-seat.conf 644
inst etc/omarchy-cmed/session.env 644

if ((!CMED_DRY_RUN)); then
  # /usr/bin/omarchy is where Omarchy's own binaries live; the short form is
  # what its docs use.
  if [[ -x "$MNT/usr/bin/omarchy" ]]; then
    mkdir -p "$MNT/usr/local/bin"
    ln -sfn /usr/bin/omarchy "$MNT/usr/local/bin/omarchy"
  fi
  # The user's identity for the units and the switchboard.
  mkdir -p "$MNT/var/lib/omarchy-cmed" "$MNT/etc/omarchy-cmed"
  printf '%s\n' "$U" >"$MNT/var/lib/omarchy-cmed/user"
  printf '%s\n' "$OMARCHY_CMED_REPO_VERSION" >"$MNT/var/lib/omarchy-cmed/overlay-version"
  if [[ ! -f "$MNT/etc/omarchy-cmed/console.env" ]]; then
    sed "s/^CMED_USER=.*/CMED_USER=$U/" "$SRC/etc/omarchy-cmed/console.env" >"$MNT/etc/omarchy-cmed/console.env"
  else
    sed -i "s/^CMED_USER=.*/CMED_USER=$U/" "$MNT/etc/omarchy-cmed/console.env"
  fi
  chmod 644 "$MNT/etc/omarchy-cmed/console.env" "$MNT/var/lib/omarchy-cmed/"*

  # The base stick's own console and first boot must not compete with the
  # session for DRM. Its console unit is masked rather than deleted: the base
  # installer's tarkin-diag and tarkin-display still reference it by name, and a
  # masked unit gives them a clear "masked" instead of a half-working start.
  rm -f "$MNT/etc/systemd/system/multi-user.target.wants/tarkin-console.service"
  rm -f "$MNT/etc/systemd/system/multi-user.target.wants/tarkin-firstboot.service"
  rm -f "$MNT/etc/systemd/system/multi-user.target.wants/tarkin-smooth.service"
  ln -sfn /dev/null "$MNT/etc/systemd/system/tarkin-console.service"

  # tarkin-display chose between cage+foot, Hyprland and SDDM, and rewrote
  # default.target and /etc/tarkin/display-owner to do it. Those three choices
  # are now omarchy-desktop@ (the default), omarchy-console@ and nothing, so
  # the switcher forwards to the overlay's own command. The base script is
  # kept beside it (tarkin-desktop calls tarkin-display by name).
  if [[ -f "$MNT/usr/local/bin/tarkin-display" && ! -e "$MNT/usr/local/bin/tarkin-display.base" ]]; then
    mv "$MNT/usr/local/bin/tarkin-display" "$MNT/usr/local/bin/tarkin-display.base"
    cat >"$MNT/usr/local/bin/tarkin-display" <<'EOF'
#!/bin/bash
# Replaced by omarchy-cmed: one desktop (Omarchy) and one recovery console.
# hyprland -> the Omarchy session, terminal -> the cage+foot console.
# The base installer's script is /usr/local/bin/tarkin-display.base.
case "${1:-}" in
  hyprland) exec omarchy-cmed display desktop ;;
  terminal) exec omarchy-cmed display console ;;
  xfce) echo "XFCE is not installed on this stick; use hyprland or terminal." >&2; exit 1 ;;
  *) exec omarchy-cmed display "${@:-show}" ;;
esac
EOF
    chmod 755 "$MNT/usr/local/bin/tarkin-display"
  fi

  # seatd hands the seat to a client whose user is in the "seat" group (or
  # root). The base installer does add its user to that group, but nothing in
  # Omarchy 4.6 does (its setup grants no group at all), and this overlay
  # keeps whatever account the stick has. A stick whose account was recreated,
  # or a user added later, would come up with no seat: Hyprland starts and dies
  # with "could not open seat", which looks exactly like a broken GPU. Verify
  # it here, once, instead of debugging it on a black screen.
  seat_gid="$(awk -F: '$1 == "seat" {print $3}' "$MNT/etc/group")"
  if [[ -z "$seat_gid" ]]; then
    # No seat group on the stick: seatd allows root only, and the session is
    # not root. Create it with the id seatd's package would use.
    printf 'seat:x:986:\n' >>"$MNT/etc/group"
    seat_gid=986
    if [[ ! -f "$MNT/etc/gshadow" ]] || ! grep -q '^seat:' "$MNT/etc/gshadow"; then
      printf 'seat:!::%s\n' "$U" >>"$MNT/etc/gshadow" 2>/dev/null || true
    fi
    cmed_warn "No 'seat' group on the stick: created it (gid $seat_gid)."
  fi
  # Return 0/1 and never anything else, so `set -e` cannot turn the check
  # itself into the failure it is looking for.
  in_seat() {
    local primary=""
    primary="$(awk -F: -v u="$U" '$1 == u {print $4}' "$MNT/etc/passwd" 2>/dev/null || true)"
    [[ "$primary" == "$seat_gid" ]] && return 0
    awk -F: -v g="$seat_gid" -v u="$U" '
      $3 == g { n = split($4, a, ","); for (i = 1; i <= n; i++) if (a[i] == u) found = 1 }
      END { exit !found }' "$MNT/etc/group" 2>/dev/null
    return $?
  }
  if in_seat; then
    cmed_info "$U is in the seat group (seatd will hand it the seat)"
  else
    # The same edit usermod -aG seat would make, without needing the stick's
    # usermod to run against a bind-mounted /etc.
    awk -F: -v g="$seat_gid" -v u="$U" 'BEGIN{FS=OFS=":"} $3 == g { if ($4 == "") $4 = u; else if ("," $4 "," !~ "," u ",") $4 = $4 "," u } {print}' \
      "$MNT/etc/group" >"$MNT/etc/group.cmed" && mv "$MNT/etc/group.cmed" "$MNT/etc/group"
    chmod 644 "$MNT/etc/group"
    if in_seat; then
      cmed_warn "$U was not in the seat group: added (without it, seatd refuses the session)."
    else
      cmed_die "Could not add $U to the seat group in $MNT/etc/group; the session would never get a seat."
    fi
  fi

  # The other groups the session needs, created at FIXED ids if they are
  # missing, and never at an id already taken.
  #
  # The payload's 20-session.sh does this too; this is the same work for the
  # other route (a stick built before this version, migrated by the overlay).
  # Without it the overlay route produced a session that could start but not
  # use the GPU (video/render), the touchpad (input) or the sound card (audio) -
  # and a GID is not a preference: it has to match the one the packages were
  # built around, which is why these are the standard Arch ids and not RANDOM.
  cmed_mnt_group_exists() {
    awk -F: -v n="$1" '$1 == n {found=1} END {exit !found}' "$MNT/etc/group" 2>/dev/null
  }
  cmed_mnt_group_gid_taken() {
    awk -F: -v id="$1" '$3 == id {found=1} END {exit !found}' "$MNT/etc/group" 2>/dev/null
  }
  cmed_mnt_ensure_group() {
    local g="$1" want="$2" n
    cmed_mnt_group_exists "$g" && return 0
    n="$want"
    while cmed_mnt_group_gid_taken "$n"; do n=$((n + 1)); done
    printf '%s:x:%s:\n' "$g" "$n" >>"$MNT/etc/group"
    cmed_info "Created the $g group (gid $n)."
  }
  cmed_mnt_ensure_group video 986
  cmed_mnt_ensure_group render 985
  cmed_mnt_ensure_group input 984
  cmed_mnt_ensure_group audio 983
  cmed_mnt_ensure_group wheel 998
  # And put $U in each of them.
  for g in video input render audio wheel; do
    gid="$(awk -F: -v n="$g" '$1 == n {print $3}' "$MNT/etc/group" 2>/dev/null || true)"
    [[ -n "$gid" ]] || { cmed_warn "Could not create the $g group."; continue; }
    if ! awk -F: -v g="$gid" -v u="$U" '
        $3 == g { n = split($4, a, ","); for (i = 1; i <= n; i++) if (a[i] == u) found = 1 }
        END { exit !found }' "$MNT/etc/group" 2>/dev/null; then
      awk -F: -v g="$gid" -v u="$U" 'BEGIN{FS=OFS=":"}
        $3 == g { if ($4 == "") $4 = u; else if ("," $4 "," !~ "," u ",") $4 = $4 "," u } {print}' \
        "$MNT/etc/group" >"$MNT/etc/group.cmed" && mv "$MNT/etc/group.cmed" "$MNT/etc/group"
    fi
  done
  chmod 644 "$MNT/etc/group"

  # PAMName=omarchy-login is a service file Omarchy ships; a stick that somehow
  # lacks it would start the session and fail to authenticate it, which looks
  # like a black screen. Say so now, not then.
  [[ -f "$MNT/etc/pam.d/omarchy-login" ]] ||
    cmed_warn "/etc/pam.d/omarchy-login is missing (omarchy-settings did not install): the session would not get a logind session."
  # omarchy-login includes the greetd stack, and pam_systemd records the
  # session type from login-session.env. A missing pam.d/greetd makes the
  # stack fail closed: no session at all.
  if [[ -f "$MNT/etc/pam.d/omarchy-login" && ! -f "$MNT/etc/pam.d/greetd" ]]; then
    cmed_warn "/etc/pam.d/greetd is missing: omarchy-login includes it, so the session would fail to open. Install greetd on the stick."
  fi

  # Enable exactly one display owner for this user.
  WANTS="$MNT/etc/systemd/system/multi-user.target.wants"
  mkdir -p "$WANTS"
  ln -sfn "/etc/systemd/system/omarchy-desktop@.service" "$WANTS/omarchy-desktop@$U.service"
  rm -f "$WANTS/omarchy-console@$U.service"

  # A lingering user is what makes /run/user/<uid> and the user manager exist
  # before the session connects to seatd (the base installer enables it too;
  # Omarchy's first-login step assumes it as well).
  mkdir -p "$MNT/var/lib/systemd/linger"
  : >"$MNT/var/lib/systemd/linger/$U"

  # The one-off first-boot hook (autostart entry shipped in overlay/root). It
  # deletes itself when it has run; /etc/skel keeps a copy for new accounts.
  # Hyprland does not run ~/.config/autostart, so it is also launched from the
  # session wrapper (below, via CMED_FIRST_BOOT) - one of the two runs it, the
  # marker makes that harmless.
  install -D -m 644 "$SRC/etc/skel/.config/autostart/omarchy-cmed-first-boot.desktop" \
    "$MNT/home/$U/.config/autostart/omarchy-cmed-first-boot.desktop" 2>/dev/null || true
  chown -R "$UID_N:$UID_N" "$MNT/home/$U/.config/autostart" 2>/dev/null || true
  install -D -m 644 "$SRC/etc/skel/.config/autostart/omarchy-cmed-first-boot.desktop" \
    "$MNT/etc/skel/.config/autostart/omarchy-cmed-first-boot.desktop" 2>/dev/null || true

  if ((${#changed[@]})); then
    cmed_info "Installed/updated: ${changed[*]}"
  else
    cmed_info "Session files already up to date"
  fi
else
  cmed_info "[dry-run] would install the session files and enable omarchy-desktop@$U"
fi

state_set SESSION_USER "$U"
step_mark 06-session
