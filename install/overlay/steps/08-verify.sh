#!/bin/bash
# Step 08-verify: the last thing before the stick is handed back. Everything
# here is a check, not a change, except recording the result and unmounting.
#
# The list is deliberately short and blunt: the failure modes that matter are
# "kernel does not boot", "session does not start", "session starts but there
# is no GPU", and "the user cannot sudo". Each has a check, and each check
# names the file or command that fixes it.
set -euo pipefail
DEV="$1"
# steps live in install/overlay/steps/, so the release root is three levels up.
# Two levels up is install/, which has no lib/: sourcing threw
# "lib/common.sh: No such file or directory" and every step died at line 1.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
CMED_ROOT="$HERE"
. "$HERE/lib/common.sh"
. "$HERE/lib/state.sh"
. "$HERE/lib/stick.sh"
. "$HERE/lib/packages.sh"
. "$CMED_ROOT/versions.env"
state_init "$DEV"
export CMED_STATE_FILE

MNT="${CMED_MNT:-/mnt/omarchy-cmed}"
KERN="$(cmed_kernel_part "$DEV")"
U="$(cmed_stick_user "$MNT" 2>/dev/null || echo alarm)"
FAILED=0

cmed_log "Verifying the stick"

check() {
  local what="$1" cmd="$2" fix="$3"
  if eval "$cmd" >/dev/null 2>&1; then
    printf '  ok    %s\n' "$what"
  else
    printf '  FAIL  %s\n        fix: %s\n' "$what" "$fix"
    FAILED=1
  fi
}

if ((CMED_DRY_RUN)); then
  cmed_info "[dry-run] skipping checks that read the mounted stick"
  step_mark 08-verify
  exit 0
fi

mountpoint -q "$MNT" || cmed_die "$MNT is not mounted; run --resume to redo from 01-rootfs."

cmed_info "Checks"
WORK="$(mktemp -d /var/tmp/omarchy-cmed-verify.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
dd if="$KERN" of="$WORK/kern.bin" bs=1M count=32 status=none
check "ChromeOS kernel slot $KERN is a verifiable devsigned image" \
  "futility vbutil_kernel --verify '$WORK/kern.bin'" \
  "rerun step 05: sudo bash run-overlay.sh --from 05-kernel $DEV"
check "kernel modules match the stick's kernel ($(state_get STICK_KVER))" \
  "test -d '$MNT/usr/lib/modules/$(state_get STICK_KVER)/kernel'" \
  "the stick was made by an older base installer; make it again"
desc_has() { grep -qx "$1" "$MNT"/var/lib/pacman/local/*/desc 2>/dev/null; }
check "omarchy installed" "desc_has omarchy" \
  "rerun step 03: sudo bash run-overlay.sh --from 03-packages $DEV"
check "user $U exists and owns a home" "test -d '$MNT/home/$U' && awk -F: '\$1==\"$U\"' '$MNT/etc/passwd' | grep -q ." \
  "the stick's user is gone; restore it from the base installer's backup"
user_in_group() {
  local primary
  primary="$(awk -F: -v u="$U" '$1 == u {print $4}' "$MNT/etc/passwd")"
  awk -F: -v g="$primary" -v u="$U" '
    $3 == g { n = split($4, a, ","); for (i = 1; i <= n; i++) if (a[i] == u) found = 1 }
    END { exit !found }' "$MNT/etc/group"
}
check "user $U is in its primary group" "user_in_group" \
  "restore the account, or redo the base installer"
in_wheel() {
  local g
  g="$(awk -F: '$1 == "wheel" {print $3}' "$MNT/etc/group")"
  [[ -n "$g" ]] || return 1
  awk -F: -v g="$g" -v u="$U" '
    $3 == g { n = split($4, a, ","); for (i = 1; i <= n; i++) if (a[i] == u) found = 1 }
    END { exit !found }' "$MNT/etc/group"
}
check "user $U is in wheel (sudo)" "in_wheel" \
  "usermod -aG wheel $U in the stick (arch-chroot), or the user cannot sudo"
check "session unit enabled" "test -L '$MNT/etc/systemd/system/multi-user.target.wants/omarchy-desktop@$U.service'" \
  "omarchy-cmed display desktop on the stick"
check "base console disabled" "test ! -e '$MNT/etc/systemd/system/multi-user.target.wants/tarkin-console.service'" \
  "remove that symlink from the stick"
check "seatd drops its VT requirement" "grep -q SEATD_VTBOUND=0 '$MNT/etc/systemd/system/seatd.service.d/novt.conf'" \
  "rerun step 06"
# seatd only hands the seat to a user in the "seat" group. Without it Hyprland
# starts and dies ("could not open seat"), which is indistinguishable from a
# GPU failure - the single most confusing way for this install to break.
seat_member() {
  local gid primary
  gid="$(awk -F: '$1 == "seat" {print $3}' "$MNT/etc/group")"
  [[ -n "$gid" ]] || return 1
  primary="$(awk -F: -v u="$U" '$1 == u {print $4}' "$MNT/etc/passwd")"
  [[ "$primary" == "$gid" ]] && return 0
  awk -F: -v g="$gid" -v u="$U" '
    $3 == g { n = split($4, a, ","); for (i = 1; i <= n; i++) if (a[i] == u) found = 1 }
    END { exit !found }' "$MNT/etc/group"
}
check "user $U is in the seat group (seatd hands out the seat)" "seat_member" \
  "rerun step 06, or: usermod -aG seat $U inside the stick"
check "PAM service omarchy-login and its greetd stack exist" \
  "test -f '$MNT/etc/pam.d/omarchy-login' && test -f '$MNT/etc/pam.d/greetd'" \
  "install omarchy-settings and greetd, then rerun step 06 (a missing include fails the session closed)"
check "PAM reads the session-type file omarchy-login points at" \
  "test -f '$MNT/usr/share/omarchy/default/splash/login-session.env'" \
  "omarchy-settings did not install its tree; the session would not be recorded as Wayland"
check "session wrapper is executable" "test -x '$MNT/usr/local/bin/cmed-omarchy-session'" \
  "rerun step 06"
# The hold, as pacman itself resolves it (not as the file looks): Omarchy
# rewrites pacman.conf, so the file is not the authority.
hold_check() { cmed_pacman_hold_ok "$MNT"; }
if hold_check; then
  printf '  ok    boot path held from pacman (%s)\n' "$CMED_HOLD_PKGS"
else
  cmed_write_pacman_hold "$MNT" || true
  if hold_check; then
    printf '  fix   IgnorePkg written to the stick\047s pacman.conf (Omarchy had dropped it)\n'
  else
    printf '  FAIL  boot path held from pacman\n        fix: omarchy-cmed hold set on the stick\n'
    FAILED=1
  fi
fi
check "Omarchy migrations marked done for $U" \
  "test -n \"\$(ls '$MNT/home/$U/.local/state/omarchy/migrations' 2>/dev/null)\"" \
  "rerun step 04"
check "recovery console present (cage, foot)" "test -x '$MNT/usr/bin/cage' && test -x '$MNT/usr/bin/foot'" \
  "install cage and foot, or accept no on-screen recovery"
check "eMMC installer present (cmed-install-emmc)" "test -x '$MNT/usr/local/bin/cmed-install-emmc'" \
  "rerun step 06; without it the stick cannot be cloned to the internal disk"
check "boot-good unit present (internal disk boot order)" "test -f '$MNT/etc/systemd/system/omarchy-cmed-boot-good.service'" \
  "rerun step 06"
check "stock kernel kept on the stick" "test -s '$MNT/var/lib/omarchy-cmed/stock-kernel.bin'" \
  "rerun step 05; without it a bad boot must be recovered from a PC"

# Wi-Fi and the touchpad are the two pieces of this board that come from
# ChromeOS's own firmware tree rather than from a package, so they are the two
# that can be missing for a reason the user cannot see. The reference installer
# (boot-arch-linux-on-CM1406) downloads the three MT7925 blobs when ChromeOS
# does not ship them; here they are checked and named, because this step runs
# with no network and cannot fetch anything.
fw_dir="$MNT/usr/lib/firmware/updates/mediatek/mt7925"
missing_fw=()
for blob in WIFI_MT7925_PATCH_MCU_1_1_hdr.bin WIFI_RAM_CODE_MT7925_1_1.bin BT_RAM_CODE_MT7925_1_1_hdr.bin; do
  [[ -s "$fw_dir/$blob" ]] || missing_fw+=("$blob")
done
if ((${#missing_fw[@]})); then
  printf '  warn  Wi-Fi firmware incomplete in %s: %s\n' "$fw_dir" "${missing_fw[*]}"
  printf '        fix: boot the stick once (its first boot runs on ChromeOS firmware), then\n'
  printf '             copy the three files by hand, or run the base installer again with the\n'
  printf '             network up: it downloads them from linux-firmware.\n'
else
  printf '  ok    Wi-Fi firmware present (MT7925, 3 blobs)\n'
fi
if [[ -x "$MNT/usr/local/libexec/tarkin/touchpad-bind" ]]; then
  printf '  ok    touchpad rebind helper present\n'
else
  printf '  info  no touchpad rebind helper on the stick (the base installer ships one;\n'
  printf '        the touchpad may stay on hid-generic until it is re-bound)\n'
fi

# Record what was verified, for the first boot and for support requests.
if ((!FAILED)); then
  printf '%s\n' "$(date -u +%FT%TZ)" >"$MNT/var/lib/omarchy-cmed/completed"
  chmod 644 "$MNT/var/lib/omarchy-cmed/completed"
  printf '%s\n' "$OMARCHY_CMED_REPO_VERSION" >"$MNT/var/lib/omarchy-cmed/overlay-version"
fi

sync
# Unmount in reverse order; a stick left mounted in ChromeOS is harmless but a
# clean unmount is what makes the next boot's fsck free.
for d in sys proc dev; do
  mountpoint -q "$MNT/$d" 2>/dev/null && umount -R "$MNT/$d" 2>/dev/null || true
done
mountpoint -q "$MNT" 2>/dev/null && umount "$MNT" 2>/dev/null || true

if ((FAILED)); then
  cmed_warn "Some checks failed (they are listed above, each with the file or command that fixes it)."
  cmed_warn "The stick is left mounted? No: it was unmounted. It still boots as before if no step wrote to the boot files."
  exit 1
fi

cmed_info "All checks passed."
step_mark 08-verify
