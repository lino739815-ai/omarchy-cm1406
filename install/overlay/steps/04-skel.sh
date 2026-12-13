#!/bin/bash
# Step 04-skel: make the stick's existing user an Omarchy user.
#
# /etc/skel only seeds accounts that do not exist yet, and the stick's account
# was created months of ChromeOS versions ago by the base installer. Rather
# than deleting it (its sudo password, groups and home are fine), the overlay
# replays omarchy-settings' own skel tree over it — exactly what
# omarchy-reinstall-configs does for an existing user — and records the Omarchy
# migrations as already shipped for it.
#
# Nothing needs enabling for the rest of the per-user setup: Omarchy's
# config/hypr/autostart.lua calls omarchy-provision-first-run at the first login,
# which finishes the account (themes, user units, browsers) with Omarchy's own
# code.
set -euo pipefail
DEV="$1"
# steps live in install/overlay/steps/, so the release root is three levels up.
# Two levels up is install/, which has no lib/: sourcing threw
# "lib/common.sh: No such file or directory" and every step died at line 1.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
CMED_ROOT="$HERE"
. "$HERE/lib/common.sh"
. "$HERE/lib/state.sh"
. "$CMED_ROOT/versions.env"
state_init "$DEV"
export CMED_STATE_FILE

MNT="${CMED_MNT:-/mnt/omarchy-cmed}"
mountpoint -q "$MNT" || cmed_die "$MNT is not mounted. Run the overlay from the beginning (step 01-rootfs mounts it)."

U="$(cmed_stick_user "$MNT")"
HOME_DIR="$MNT/home/$U"
UID_N="$(awk -F: -v u="$U" '$1 == u {print $3}' "$MNT/etc/passwd")"
GID_N="$(awk -F: -v u="$U" '$1 == u {print $4}' "$MNT/etc/passwd")"
UID_N="${UID_N:-1000}"; GID_N="${GID_N:-1000}"
[[ -d "$MNT/etc/skel" ]] || cmed_die "$MNT/etc/skel is missing: omarchy-settings did not install (see step 03)."
[[ -d "$HOME_DIR" ]] || cmed_die "$HOME_DIR does not exist for user $U."

cmed_log "Making $U an Omarchy user (replaying /etc/skel)"

# Replay skel only when the user has not been given Omarchy already: a second
# run would overwrite config edits the user made since.
if [[ -n "$(state_get SKEL_REPLAYED)" ]]; then
  cmed_info "Omarchy configs already replayed for $U; keeping the user's files"
else
  cmed_info "Replaying /etc/skel over /home/$U (the user's own dotfiles are replaced by Omarchy defaults)"
  if ((!CMED_DRY_RUN)); then
    # Back up EVERYTHING about to be overwritten, not only .config.
    #
    # This used to back up .config alone and then `cp -a` the whole of
    # /etc/skel over the home directory. skel carries .bashrc, .profile,
    # .bash_profile, .local/... - all of which were replaced with no copy kept.
    # A user's shell history file, their own functions, their ssh aliases: gone,
    # silently, with a message saying their "dotfiles are replaced" and no way
    # back.
    #
    # The rule is simply: for each top-level entry in skel, if the user already
    # has one, copy it aside first. Same suffix as before, so the existing
    # .config.before-omarchy-cmed keeps working for users who already ran it.
    backup="$HOME_DIR.before-omarchy-cmed"
    if [[ -d "$HOME_DIR" ]]; then
      mkdir -p "$backup"
      while IFS= read -r entry; do
        [[ -n "$entry" ]] || continue
        # Copy aside only what is about to be replaced, and only once: a second
        # run must not overwrite the first backup with the omarchy-ised files.
        if [[ -e "$HOME_DIR/$entry" && ! -e "$backup/$entry" ]]; then
          cp -a "$HOME_DIR/$entry" "$backup/$entry"
        fi
      done < <(cd "$MNT/etc/skel" && find . -mindepth 1 -maxdepth 1 -printf '%f\n')
      chown -R "$UID_N:$GID_N" "$backup" 2>/dev/null || true
      cmed_info "Your previous dotfiles are kept in $(basename "$backup")/"
    fi
    (cd "$MNT/etc/skel" && find . -mindepth 1 -maxdepth 1 -exec cp -a {} "$HOME_DIR/" \;)
    chown -R "$UID_N:$GID_N" "$HOME_DIR"
    state_set SKEL_REPLAYED "$(date -u +%FT%TZ)"
  fi
fi

# Migrations: the user is new to Omarchy, so the shipped ones are "done" the
# way a first install marks them, and only future ones run at login.
if ((!CMED_DRY_RUN)); then
  STATE_DIR="$HOME_DIR/.local/state/omarchy"
  mkdir -p "$STATE_DIR/migrations"
  if [[ -d "$MNT/usr/share/omarchy/migrations" ]]; then
    for m in "$MNT"/usr/share/omarchy/migrations/*.sh; do
      [[ -f "$m" ]] || continue
      : >"$STATE_DIR/migrations/$(basename "$m")"
    done
  fi
  chown -R "$UID_N:$GID_N" "$HOME_DIR/.local"
fi

# The base stick's own first-boot hooks must not run against an Omarchy user:
# they install Hyprland the tarkin way and would fight Omarchy's configs.
if ((!CMED_DRY_RUN)); then
  rm -f "$MNT/etc/systemd/system/multi-user.target.wants/tarkin-firstboot.service"
  rm -f "$MNT/var/lib/tarkin/firstboot.pending" \
        "$MNT/var/lib/tarkin/firstboot.failed" \
        "$MNT/var/lib/tarkin/firstboot.attempts" \
        "$MNT/var/lib/tarkin/firstboot.reason"
  # The reference project's notice is replaced, not removed.
  #
  # It said "no desktop: Omarchy's package graph could not be resolved", which
  # described a failure. On this design a stick with no desktop is the normal
  # state, and the honest message is the command that adds one. The old line
  # goes, and ours is installed in its place - once, guarded, so re-running the
  # overlay cannot stack two copies in .bashrc.
  if [[ -f "$HOME_DIR/.bashrc" ]]; then
    grep -qs 'tarkin/shell-notice' "$HOME_DIR/.bashrc" && \
      sed -i '\#tarkin/shell-notice#d' "$HOME_DIR/.bashrc"
    if ! grep -qs 'omarchy-cmed/shell-notice' "$HOME_DIR/.bashrc"; then
      printf '\n# Omarchy CM1406: what this stick still needs, if anything\n[ -r /usr/local/libexec/omarchy-cmed/shell-notice ] && . /usr/local/libexec/omarchy-cmed/shell-notice\n' \
        >> "$HOME_DIR/.bashrc"
    fi
  fi
fi

step_mark 04-skel
