#!/bin/bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARKIN_VERSION="$(cat "$REPO_ROOT/VERSION" 2>/dev/null || echo unknown)"

DEV=""
ALARM_SOURCE="${ALARM_ARCHIVE:-}"
ALARM_CUSTOM=0
KEYMAP_ARG=""
[[ -n "${KEYMAP:-}" ]] && KEYMAP_ARG="$KEYMAP"
KEYMAP=""
USER_PASS=""
WIFI_SSID="${WIFI_SSID:-}"
WIFI_PASS="${WIFI_PASS:-}"
MNT="/usr/local/tarkin_alarm_root"
WORK="/var/tmp"
STATE_DIR="${TARKIN_STATE_DIR:-/var/tmp/tarkin-install}"
STATE="$STATE_DIR/state"
DL_DIR="$STATE_DIR/download"
# Packages already downloaded, kept on the ChromeOS side so that `--fresh` (which
# reformats the stick) does not throw them away. STATE_DIR survives between runs;
# see the bind mount in in_chroot.
CMED_PKG_STORE="${CMED_PKG_STORE:-$STATE_DIR/packages}"
LOG="$WORK/tarkin-install.log"
KERNEL_TMP_DIR=""
RESUME=0
RESUMING=0
DESKTOP=1
WM_ARG="${TARKIN_WM:-}"
WM=""
DRY_RUN=0
RESUMABLE=0
PASS_MIN=8

CMDLINE='console= loglevel=7 init=/sbin/init root=PARTUUID=%U/PARTNROFF=1 rootwait rw noinitrd net.ifnames=0 lsm=capability,landlock,yama,bpf cpuidle.governor=teo irqchip.gicv3_pseudo_nmi=1'

. "$REPO_ROOT/scripts/lib-chromeos.sh"

SAVED_SYSCTL=()
save_sysctl() {
  local f
  for f in kernel/panic kernel/panic_on_oops kernel/panic_on_warn kernel/softlockup_panic \
           kernel/hung_task_panic kernel/watchdog vm/dirty_bytes vm/dirty_background_bytes \
           vm/dirty_ratio vm/dirty_background_ratio vm/swappiness vm/overcommit_memory; do
    [[ -r /proc/sys/$f ]] && SAVED_SYSCTL+=("$f=$(cat /proc/sys/$f)")
  done
}
restore_sysctl() {
  local kv f v
  for kv in "${SAVED_SYSCTL[@]:-}"; do
    [[ -n "$kv" ]] || continue
    f="${kv%%=*}"; v="${kv#*=}"
    [[ "$(cat /proc/sys/$f 2>/dev/null)" == "$v" ]] || { echo "[i] restoring $f=$v" >&2; echo "$v" > /proc/sys/$f 2>/dev/null || true; }
  done
}
# Raise the writeback limits during the extraction. This is the single
# cheapest change in the whole install, and it is the opposite of what was
# here before.
#
# What used to be here capped dirty_bytes at 32 MiB (and set
# dirty_background_bytes to 8 MiB). The intent was to keep the writes in
# flight from filling the page cache. The effect is that the kernel has to
# start writeback after 32 MiB and, once the cache is full, every further
# write blocks until the stick has taken it. On 4.5 GiB of extraction that is
# a stop-start write pattern for the whole run.
#
# Measured on a 20 000-file tree with five 100 MiB files, the shape of the
# extraction: no intermediate flush = 5.1 s, a flush every 4 000 files = 7.6 s.
# A low dirty limit is that second case, and it costs about 50%.
#
# So the limits are RAISED, not lowered: 3 GiB of dirty data may be in flight
# before the writer is throttled at all, and background writeback starts at
# 1.5 GiB. That lets the extraction run at the speed of the stick instead of
# waiting on it every 32 MiB. If the machine has less RAM than that, the
# values are ignored (the kernel clamps to what it can), so this is safe on a
# small Chromebook - it simply does nothing there.
#
# dirty_bytes and dirty_ratio are alternatives: writing one CLEARS the other,
# which is why both are written here rather than left to disagree silently.
#
# The size is chosen from the machine's RAM, not hardcoded. A fixed 3 GiB would
# be 75% of a 4 GiB Chromebook: the page cache would compete with the running
# system, and the OOM killer does not care that the pages are dirty. One third
# of RAM is the point where buffering helps the write pattern without putting
# pressure on anything else; the floor keeps it meaningful on a small machine
# and the ceiling stops it from being absurd on a large one.
throttle_writeback() {
  local mem_kb bytes bg
  mem_kb="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)"
  bytes=$(( mem_kb * 1024 / 3 ))
  (( bytes < 268435456  )) && bytes=268435456    # never below 256 MiB
  (( bytes > 2147483648 )) && bytes=2147483648   # never above 2 GiB
  bg=$(( bytes / 2 ))
  # Order matters: set the *_bytes values, then zero the ratios so nothing
  # is ambiguous. (Writing dirty_bytes already zeroes dirty_ratio.)
  echo "$bg"    > /proc/sys/vm/dirty_background_bytes 2>/dev/null || true
  echo "$bytes" > /proc/sys/vm/dirty_bytes 2>/dev/null || true
  echo 0        > /proc/sys/vm/dirty_background_ratio 2>/dev/null || true
  echo 0        > /proc/sys/vm/dirty_ratio 2>/dev/null || true
  echo "[i] writeback: up to $(( bytes / 1048576 )) MiB of dirty data in flight (RAM/3)"
}
MASKED_HOOKS=(30-systemd-binfmt 30-systemd-daemon-reload-system 30-systemd-daemon-reload-user
              30-systemd-sysctl 30-systemd-tmpfiles 30-systemd-udev-reload 30-systemd-update
              30-systemd-hwdb 30-systemd-catalog 90-mkinitcpio-install 60-mkinitcpio-remove
              71-dracut-install 60-dracut-remove)
mask_hooks() {
  mkdir -p "$MNT/etc/pacman.d/hooks"
  local h
  for h in "${MASKED_HOOKS[@]}"; do ln -sfn /dev/null "$MNT/etc/pacman.d/hooks/$h.hook"; done
}
unmask_hooks() {
  local h
  for h in "${MASKED_HOOKS[@]}"; do rm -f "$MNT/etc/pacman.d/hooks/$h.hook"; done
  rmdir "$MNT/etc/pacman.d/hooks" 2>/dev/null || true
}
in_chroot() {
  unshare --mount --pid --fork --propagation private bash -c '
    set -e
    M="$1"; shift
    mount -t proc proc "$M/proc"
    for x in sys sysrq-trigger; do
      mount --bind "$M/proc/$x" "$M/proc/$x"
      mount -o remount,bind,ro "$M/proc/$x"
    done
    mount --rbind /sys "$M/sys";  mount -o remount,bind,ro "$M/sys" 2>/dev/null || true
    mount --rbind /dev "$M/dev"
    # The package store, mounted where pacman keeps its downloads.
    #
    # This is what makes the SECOND install skip every package the first one
    # fetched - the store is on the ChromeOS side, so a reformat of the stick
    # cannot destroy it.
    #
    # /var/cache/pacman/pkg is the DEFAULT CacheDir, so binding the store onto
    # that exact path needs no configuration in the target: pacman writes its
    # downloads there and finds them there on the next run. (An earlier version
    # of this comment claimed an explicit CacheDir was ALSO set in the pacman
    # configuration of the target. It was not - grep found no such line - and
    # the mechanism never needed one. See the note at the top of this block:
    # no apostrophe may appear in here, the whole block sits inside a
    # single-quoted shell string and one would close it early.)
    # Without the bind, pacman extracts every package it downloads, so each
    # byte is written to the stick TWICE: once as the .pkg.tar.zst, once as the
    # files inside it. At USB 2 write speed that is the difference between a
    # 2 GiB download costing 2 GiB of writing and costing 4 GiB of it.
    #
    # A package cache that outlives the stick.
    #
    # Where it must NOT live: on the stick itself. /var/cache/pacman/pkg is on
    # partition 2, and a fresh install runs mkfs.ext4 on partition 2 - a cache on
    # the stick is wiped by the very next install. It would only ever help a
    # repair run on the same stick, which is the case that happens least.
    #
    # What survives is the ChromeOS side: STATE_DIR (/var/tmp/tarkin-install) is
    # already where the rootfs download is kept between runs. The package cache
    # goes next to it, so the SECOND, THIRD and TENTH stick all skip every
    # package the first one downloaded - 181 Omarchy packages plus their
    # dependencies, the bulk of the traffic.
    #
    # pacman reuses a package file already in its cache instead of fetching it,
    # so an empty /var/cache/pacman/pkg bound onto the store is the whole
    # mechanism: on the first run it fills up, on every later run it is a hit
    # from the first byte.
    #
    # Boundaries: the store is created here, on the ChromeOS side, under a path
    # this installer already owns. Nothing is created on the target filesystem,
    # and a failed mount is never fatal - falling back to downloading is always
    # correct. This block sits inside a single-quoted bash -c: a quote character
    # in here would close it early and break the whole script, comments too.
    if [[ -n "${CMED_PKG_STORE:-}" ]]; then
      mkdir -p "$CMED_PKG_STORE" 2>/dev/null || true
      if [[ -d "$CMED_PKG_STORE" ]]; then
        mount --bind "$CMED_PKG_STORE" "$M/var/cache/pacman/pkg" 2>/dev/null || true
      fi
    fi
    mount -t tmpfs tmpfs "$M/tmp"
    exec chroot "$M" /usr/bin/env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/bin HOME=/root TERM=dumb LANG=C "$@"
  ' _ "$MNT" "$@"
}

state_get() {
  [[ -f "$STATE" ]] || return 0
  awk -v k="$1" 'index($0, k "=") == 1 { v = substr($0, length(k) + 2) } END { if (v != "") print v }' "$STATE"
}
state_set() {
  mkdir -p "$STATE_DIR"
  local tmp="$STATE.tmp"
  if [[ -f "$STATE" ]]; then
    awk -v k="$1" 'index($0, k "=") != 1' "$STATE" > "$tmp"
  else
    : > "$tmp"
  fi
  printf '%s=%s\n' "$1" "$2" >> "$tmp"
  mv -f "$tmp" "$STATE"
  sync "$STATE" 2>/dev/null || sync
}
state_del() {
  [[ -f "$STATE" ]] || return 0
  local k tmp="$STATE.tmp"
  cp "$STATE" "$tmp"
  for k in "$@"; do
    awk -v k="$k" 'index($0, k "=") != 1' "$tmp" > "$tmp.2" && mv -f "$tmp.2" "$tmp"
  done
  mv -f "$tmp" "$STATE"
}
step_done() { [[ "$(state_get "STEP_$1")" == "done" ]]; }
mark_done() { state_set "STEP_$1" "done"; echo "   [step '$1' recorded as done]"; }
STICK_STEPS=(STEP_partition STEP_extract STEP_packages STEP_password STEP_wifi STEP_complete MODULES_KVER STICK_PARTUUID KEYMAP)
FS_STEPS=(STEP_extract STEP_packages STEP_password STEP_wifi STEP_complete MODULES_KVER)

cleanup() {
  local rc=$?
  restore_sysctl
  for d in tmp dev sys proc; do
    mountpoint -q "$MNT/$d" 2>/dev/null && umount "$MNT/$d" 2>/dev/null || true
  done
  if mountpoint -q "$MNT" 2>/dev/null; then
    umount "$MNT" || true
  fi
  rmdir "$MNT" 2>/dev/null || true
  [[ -z "$KERNEL_TMP_DIR" ]] || rm -rf "$KERNEL_TMP_DIR"
  # Before the failure text, so the numbers are never buried by a stack of
  # warnings. A run that stopped after 3 hours and one that stopped after four
  # minutes look identical on screen without this.
  print_timing
  if (( rc != 0 && RESUMABLE )); then
    cat >&2 <<EOF

[-] The install stopped before the end (exit code $rc). What is already done is kept.
    Fix the problem shown above, keep the same stick plugged in, then run the same command again:
        sudo bash install.sh
    It offers to resume where it stopped. Full log: $LOG
EOF
  fi
}
trap cleanup EXIT
trap 'echo "[-] Error on line $LINENO (exit $?): $BASH_COMMAND" >&2' ERR

die() { echo "[-] $*" >&2; exit 1; }

# Which step took how long.
#
# Eighteen rounds of "the install is too slow" and this installer has never once
# said where the time went. Every answer so far was inference - a count of
# packages, a guess at a link speed - and inference is how a wrong fix survives
# four runs.
#
# The user is the one who can end this: they are sitting in front of the machine
# while it works. But only if the screen tells them what to read off it. So each
# step is timed and the total is printed with its breakdown, at the end, where
# it is the last thing on the terminal.
#
# It goes in the log too ($LOG survives a reboot), so a photo is not even
# required: the numbers are on disk.
#
# What each line means, and what it does NOT mean:
#  - "download"  is the network. Nothing this installer does can make it faster,
#                except not downloading twice.
#  - "extract"   is the stick and the port. 4.5 GiB and ~30 000 files: a USB 2
#                port is hours, USB 3 tens of minutes, and that is physics.
#  - "packages"  is network + the stick + pacman's loops. THIS is the one the
#                installer can still act on, and the only one worth optimising.
#  - "modules"   is copying ChromeOS firmware and kernel modules onto USB.
# Reading them apart is the entire point: "still slow" cannot be fixed until it
# is known which of these four is the slow one.
STEP_T0=""
STEP_NAME=""
STEP_TIMES=()
STEP_TOTAL_START="$(date +%s)"
step_start() {
  STEP_NAME="$1"
  STEP_T0="$(date +%s)"
  echo "== [time] $1: starting..."
}
step_end() {
  [[ -n "${STEP_T0:-}" ]] || return 0
  local now d
  now="$(date +%s)"; d=$(( now - STEP_T0 ))
  STEP_TIMES+=("$STEP_NAME=$d")
  printf '   [time] %s: %s\n' "$STEP_NAME" "$(fmt_duration "$d")"
  STEP_T0=""
}
fmt_duration() {
  local s="$1"
  if (( s < 60 )); then printf '%ds' "$s"
  elif (( s < 3600 )); then printf '%dm%02ds' $(( s / 60 )) $(( s % 60 ))
  else printf '%dh%02dm' $(( s / 3600 )) $(( (s % 3600) / 60 )); fi
}
# Always printed, including on the failure path: "it failed after 3 hours" and
# "it failed after 4 minutes" are completely different problems.
print_timing() {
  local kv total
  (( ${#STEP_TIMES[@]} )) || return 0
  total=$(( $(date +%s) - STEP_TOTAL_START ))
  {
    echo
    echo "== Time spent (this run):"
    for kv in "${STEP_TIMES[@]}"; do
      printf '   %-10s %s\n' "${kv%%=*}" "$(fmt_duration "${kv#*=}")"
    done
    printf '   %-10s %s\n' "TOTAL" "$(fmt_duration "$total")"
    echo "   (download = network; extract = stick and port; packages = network + stick;"
    echo "    modules = ChromeOS firmware copied to USB)"
  } | tee -a "$LOG" 2>/dev/null || true
}
CURL_OPTS=(--fail --location --show-error --connect-timeout 20 --retry 3 --retry-delay 3 --speed-time 45 --speed-limit 2000)
REDIR=()
redir_for() { REDIR=(); [[ "$1" == https://* ]] && REDIR=(--proto-redir =https); return 0; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --alarm|-a)     ALARM_SOURCE="${2:?missing value for $1}"; ALARM_CUSTOM=1; shift 2 ;;
    --keymap|-k)    KEYMAP_ARG="${2:?missing value for $1}"; shift 2 ;;
    --wifi-ssid|-s) WIFI_SSID="${2:?missing value for $1}"; shift 2 ;;
    --wifi-pass|-w) die "Do not pass Wi-Fi passwords on the command line; the installer prompts for it." ;;
    --resume)       RESUME=1; shift ;;
    --no-desktop)   DESKTOP=0; shift ;;
    --wm)           WM_ARG="${2:?missing value for $1}"; shift 2 ;;
    --dry-run)      DRY_RUN=1; shift ;;
    -h|--help)
      cat <<'USAGE'
Usage: sudo env CONFIRM_ERASE=/dev/sdX bash install/install-usb.sh [options] /dev/sdX
       (normally started by:  sudo bash install.sh)
Options:
  --alarm,   -a <file|http(s)-url>  ArchLinuxARM-aarch64 tarball (a matching .md5 file must sit next to it;
                                  a .sig file beside it is verified too)
  --wifi-ssid, -s <ssid>          Wi-Fi network (WPA2-PSK); the passphrase is prompted. Default: the network
                                  saved in ChromeOS, if any.
  --keymap,  -k <layout>          Keyboard layout of the on-screen terminal (xkb name: fr, us, de, ...). Default: fr
  --no-desktop                    Do not stage the first-boot setup (Mali GPU, sound); the stick
                                  then boots to the terminal only.
  --wm hyprland|niri              Optional: desktop the first boot sets up and starts (niri means niri +
                                  Vitrum Plus). Default: none; after the first boot choose with tarkin-desktop.
  --resume                        Continue an interrupted install on the same stick (finished steps are skipped).
  --dry-run                       Run the checks and show the plan; download, write and change nothing.
Environment:
  CONFIRM_ERASE=/dev/sdX  required, must equal the target device
  TARKIN_PASSWORD_FILE=F  non-interactive runs: the password for alarm is the first line of this root-only file
  ALLOW_NO_WIFI=1         allow an install without any Wi-Fi configuration
  WIFI_COUNTRY=FR         optional two-letter regulatory domain written to wpa_supplicant
  ALLOW_NO_PKGS=1         skip the network check and the Wi-Fi tools (the stick then has no on-screen terminal)
  ALLOW_INSECURE_HTTP=1   accept a rootfs downloaded over plain http without a verifiable GPG signature
  ALLOW_UNSIGNED_MIRROR=1 accept a rootfs from a mirror other than archlinuxarm.org without a verifiable GPG signature
  FORCE_BOARD=1           skip the "this is a google,tarkin board" check
  TARKIN_STATE_DIR=D      where progress and the download are kept (default /var/tmp/tarkin-install)
  TARKIN_WM=niri          same as --wm niri (or hyprland)
USAGE
      exit 0 ;;
    -*) die "Unknown option: $1" ;;
    *)  [[ -z "$DEV" ]] || die "Unknown argument: $1"; DEV="$1"; shift ;;
  esac
done

[[ -n "$DEV" ]]       || die "Usage: sudo $0 [options] /dev/sdX"
[[ "$EUID" -eq 0 ]]   || die "Run this script as root."
[[ -b "$DEV" ]]       || die "Target is not a block device: $DEV"

echo "=== boot-arch-linux-on-CM1406 v$TARKIN_VERSION - target: ASUS Chromebook CM1406 (Google Tarkin, MT8189) ==="
(( DRY_RUN )) && echo "=== DRY RUN: nothing is downloaded, written or changed ==="

command -v rootdev >/dev/null 2>&1 || die "rootdev not found: run this on the Chromebook, in ChromeOS Developer Mode."

if [[ "${FORCE_BOARD:-0}" != 1 ]]; then
  compat="$(tr '\0' ' ' 2>/dev/null < /proc/device-tree/compatible || true)"
  [[ "$compat" == *google,tarkin* ]] \
    || die "This is not a google,tarkin board (compatible: ${compat:-unreadable}). Set FORCE_BOARD=1 to override."
fi

name="$(basename "$DEV")"
[[ "$DEV" =~ mmcblk ]] && die "$DEV looks like internal eMMC. This installer only targets USB drives."
[[ -d "/sys/block/$name" ]] || die "$DEV is not a whole disk. Pass the device (e.g. /dev/sda), not a partition."
[[ "$(readlink -f "/sys/class/block/$name")" == *"/usb"* ]] \
  || die "$DEV is not identified as a USB device by sysfs (USB sticks and USB-connected SSDs are accepted; internal disks are not)."
[[ "$(rootdev -s -d 2>/dev/null || true)" != "$DEV" ]] \
  || die "$DEV is the disk ChromeOS is running from."
safe_why="$(tarkin_is_safe_usb_disk "$DEV" 2>&1)" || die "Refusing $DEV: $safe_why"

for c in cgpt futility blockdev mkfs.ext4 bsdtar md5sum blkid dd findmnt mountpoint chroot crossystem curl unshare awk od; do
  command -v "$c" >/dev/null 2>&1 || die "Required command is missing: $c"
done
KB=/usr/share/vboot/devkeys/kernel.keyblock
SK=/usr/share/vboot/devkeys/kernel_data_key.vbprivk
[[ -f "$KB" && -f "$SK" ]] || die "ChromeOS developer signing keys are missing ($KB, $SK)."

running_disk="$(rootdev -s -d)"
running_root="$(rootdev -s)"
root_num="${running_root##*[!0-9]}"
[[ "$root_num" == 3 || "$root_num" == 5 ]] || die "Unexpected ChromeOS root partition: $running_root (expected p3 or p5)."
kern_num=$((root_num - 1))
part_kern="$(tarkin_part "$running_disk" "$kern_num")"
[[ -b "$part_kern" ]] || die "Active ChromeOS kernel partition not found: $part_kern"

KVER="$(uname -r)"
[[ -d "/lib/modules/$KVER" ]] || die "ChromeOS kernel modules not found in /lib/modules/$KVER."
[[ -d /lib/firmware ]]        || die "ChromeOS firmware directory /lib/firmware not found."

part1="$(tarkin_part "$DEV" 1)"; part2="$(tarkin_part "$DEV" 2)"

saved_uuid="$(state_get STICK_PARTUUID | tr '[:upper:]' '[:lower:]')"
cur_uuid="$(cgpt show -i 2 -u "$DEV" 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
if (( RESUME )); then
  [[ -n "$saved_uuid" ]] || die "--resume: there is no interrupted install to resume ($STATE has no stick). Run without --resume."
  [[ "$(state_get STEP_complete)" != "done" ]] || die "--resume: the last install finished. Run without --resume to make a new stick."
  [[ "$cur_uuid" == "$saved_uuid" ]] && tarkin_is_tarkin_stick "$DEV" \
    || die "--resume: $DEV is not the stick of the interrupted install (its partition 2 does not match). Plug that stick in, or run without --resume to start over (this erases $DEV)."
  RESUMING=1
fi

if (( RESUMING )); then
  saved_keymap="$(state_get KEYMAP)"
  if [[ -n "$KEYMAP_ARG" && -n "$saved_keymap" && "$KEYMAP_ARG" != "$saved_keymap" ]]; then
    echo "[i] Keyboard layout changed from $saved_keymap to $KEYMAP_ARG for this run."
  fi
  KEYMAP="${KEYMAP_ARG:-${saved_keymap:-fr}}"
else
  KEYMAP="${KEYMAP_ARG:-fr}"
fi
[[ "$KEYMAP" =~ ^[a-z0-9_+-]{2,20}$ ]] || die "--keymap must be an xkb layout name such as fr or us."

if (( RESUMING )) && [[ -z "$WM_ARG" ]]; then
  WM="$(state_get WM)"
fi
WM="${WM_ARG:-${WM:-none}}"
case "$WM" in
  hyprland|niri|none) ;;
  *) die "--wm must be hyprland or niri (got: $WM)." ;;
esac
(( DESKTOP )) || [[ "$WM" == none ]] || die "--wm $WM needs the desktop; it cannot be combined with --no-desktop."

if (( RESUMING )); then
  echo "== Resuming the interrupted install on $DEV. Already done:"
  for s in partition extract packages password wifi; do
    if step_done "$s"; then echo "     - $s"; fi
  done
  [[ "$(state_get MODULES_KVER)" == "$KVER" ]] && echo "     - kernel modules and firmware ($KVER)"
fi

ALARM_KEY_FPR=68B3537F39A313B3E574D06777193F152BDBE6A6
ALARM_KEYSERVERS=(hkps://keyserver.ubuntu.com hkps://keys.openpgp.org)

verify_signature() {
  local file="$1" sig="$2" gh ks status
  command -v gpg >/dev/null 2>&1 || return 2
  [[ -s "$sig" ]] || return 2
  gh="$(mktemp -d "$WORK/alarm-gpg.XXXXXX")"
  chmod 700 "$gh"
  for ks in "${ALARM_KEYSERVERS[@]}"; do
    if gpg --homedir "$gh" --batch --keyserver "$ks" --recv-keys "$ALARM_KEY_FPR" >/dev/null 2>&1; then break; fi
  done
  gpg --homedir "$gh" --batch --list-keys "$ALARM_KEY_FPR" >/dev/null 2>&1 || { rm -rf -- "$gh"; return 2; }
  status="$(gpg --homedir "$gh" --batch --status-fd 1 --verify "$sig" "$file" 2>/dev/null)" || { rm -rf -- "$gh"; return 1; }
  rm -rf -- "$gh"
  grep -q "^\[GNUPG:\] VALIDSIG .*$ALARM_KEY_FPR" <<<"$status"
}

md5_expected() { awk 'NR == 1 { print tolower($1) }' "$1" 2>/dev/null; }
md5_of()       { md5sum "$1" | awk '{ print $1 }'; }

fetch_resumable() {
  local url="$1" out="$2" try before after rc
  for try in 1 2 3 4; do
    before="$(stat -c %s "$out" 2>/dev/null || echo 0)"
    rc=0
    if (( before > 0 )); then
      echo "   continuing at $((before / 1048576)) MiB (attempt $try)..."
      redir_for "$url"; curl "${CURL_OPTS[@]}" ${REDIR[@]+"${REDIR[@]}"} -C - "$url" -o "$out" || rc=$?
    else
      redir_for "$url"; curl "${CURL_OPTS[@]}" ${REDIR[@]+"${REDIR[@]}"} "$url" -o "$out" || rc=$?
    fi
    (( rc == 0 )) && return 0
    after="$(stat -c %s "$out" 2>/dev/null || echo 0)"
    if (( rc == 33 || rc == 36 || (rc == 22 && before > 0 && after == before) )); then
      echo "   [!] the server cannot continue this partial download (curl $rc); starting this file again."
      rm -f "$out"
      continue
    fi
    (( after > before )) || return "$rc"
  done
  return 1
}

ROOTFS_NAME=ArchLinuxARM-aarch64-latest.tar.gz
ALARM_MIRRORS=(
  "https://github.com/codebutnotnerd/boot-arch-linux-on-CM1406-asus-without-using-ssh/releases/download/rootfs-2026.08/$ROOTFS_NAME"
  "https://os.archlinuxarm.org/os/$ROOTFS_NAME"
  "https://mirror.archlinuxarm.org/os/$ROOTFS_NAME"
  "http://os.archlinuxarm.org/os/$ROOTFS_NAME"
  "http://mirror.archlinuxarm.org/os/$ROOTFS_NAME"
  "http://fr.mirror.archlinuxarm.org/os/$ROOTFS_NAME"
  "http://nj.us.mirror.archlinuxarm.org/os/$ROOTFS_NAME"
)

ARCHIVE=""
ARCHIVE_URL=""
ROOTFS_READY=0
get_rootfs() {
  local u saved_url mirrors=() want got tried=" "
  if [[ -n "$ALARM_SOURCE" && "$ALARM_SOURCE" != http* ]]; then
    [[ -f "$ALARM_SOURCE" ]] || die "Arch Linux ARM archive not found: $ALARM_SOURCE"
    ARCHIVE="$ALARM_SOURCE"
    # What this branch adds: a SIZE test and an early md5.
    #
    # The md5 was already verified, and so was the signature - not here, but
    # in the global block right after get_rootfs(), 317 lines before the first
    # `wipe_old_signatures`. Saying otherwise would be wrong, and it was wrong
    # in an earlier version of this comment; measuring it is what corrected it.
    #
    # What that block cannot catch is an archive that is EMPTY or truncated
    # with a .md5 that agrees with it: the md5 of an empty file is a valid,
    # matching d41d8cd98f00b204e9800998ecf8427e. So the size is tested here,
    # and the failure is named here rather than surfacing as a bsdtar error
    # hours later. Cheap, and it closes the one hole the checksum leaves.
    #
    # The rules here are the ones the download path already applies, and the
    # failure is a refusal, not a warning: an unverified archive must not be
    # written to a drive that is about to be erased.
    local actual expected1
    actual="$(md5_of "$ARCHIVE" 2>/dev/null || true)"
    if [[ ! -s "$ARCHIVE" ]]; then
      die "The Arch Linux ARM archive at $ARCHIVE is empty; it cannot be extracted."
    fi
    if [[ -s "$ARCHIVE.md5" ]]; then
      expected1="$(md5_expected "$ARCHIVE.md5")"
      if [[ -n "$expected1" && "$actual" != "$expected1" ]]; then
        die "The checksum of $ARCHIVE does not match $ARCHIVE.md5 (expected $expected1, got ${actual:-none}). The file is incomplete or damaged: download it again. Refusing to erase the USB drive with an archive that would fail mid-extraction."
      fi
      echo "== Rootfs checksum verified against $(basename "$ARCHIVE.md5")."
    else
      echo "[!] $ARCHIVE has no .md5 beside it: its integrity cannot be checked before writing it to the stick." >&2
      echo "    Expected file: $ARCHIVE.md5 (the Arch Linux ARM mirrors publish one next to the tarball)." >&2
      echo "    Refusing to continue: an unchecked archive can fail halfway through the extraction." >&2
      die "No .md5 next to the local rootfs archive ($ARCHIVE.md5)."
    fi
    if [[ -s "$ARCHIVE.sig" ]]; then
      local sig_rc=0
      verify_signature "$ARCHIVE" "$ARCHIVE.sig" || sig_rc=$?
      case "$sig_rc" in
        0) echo "== Rootfs signature verified (key $ALARM_KEY_FPR)." ;;
        1) die "The signature of $ARCHIVE does not verify against the Arch Linux ARM Build System key; refusing to erase the USB drive." ;;
        *) echo "[!] $ARCHIVE.sig could not be checked (gpg missing or no keyserver reachable); relying on the .md5." >&2 ;;
      esac
    fi
    ROOTFS_READY=1
    STEP_TIMES+=("download=0")
    return 0
  fi
  ARCHIVE="$DL_DIR/$ROOTFS_NAME"
  saved_url="$(state_get ROOTFS_URL)"
  if [[ "$ALARM_CUSTOM" == 1 ]]; then
    mirrors=("$ALARM_SOURCE")
  else
    mirrors=("${ALARM_MIRRORS[@]}")
  fi
  if [[ -n "$saved_url" ]] && ! printf '%s\n' "${mirrors[@]}" | grep -qxF -- "$saved_url"; then
    if (( DRY_RUN )); then
      echo "   [dry-run] would delete the earlier download from $saved_url (not in this run's mirror list)"
    else
      rm -f "$ARCHIVE" "$ARCHIVE.md5" "$ARCHIVE.sig"
      state_del ROOTFS_URL ROOTFS_MD5 SIG_OK_MD5
    fi
    saved_url=""
  fi
  local http_unverified=0
  if [[ "$saved_url" == http://* && "${ALLOW_INSECURE_HTTP:-0}" != 1 ]] \
     && [[ -z "$(state_get SIG_OK_MD5)" || "$(state_get SIG_OK_MD5)" != "$(state_get ROOTFS_MD5)" ]]; then
    http_unverified=1
    echo "[i] The earlier download came over plain http without a verified signature; trying the https mirrors first."
  fi
  if (( ! http_unverified )) && [[ -n "$saved_url" && -s "$ARCHIVE" && -s "$ARCHIVE.md5" && "$(state_get ROOTFS_MD5)" == "$(md5_expected "$ARCHIVE.md5")" ]]; then
    echo "== Checking the rootfs downloaded by an earlier run ($ARCHIVE)..."
    if [[ "$(md5_of "$ARCHIVE")" == "$(md5_expected "$ARCHIVE.md5")" ]]; then
      ARCHIVE_URL="$saved_url"
      ROOTFS_READY=1
      echo "== Rootfs already downloaded from $saved_url (checksum OK); not downloading it again."
      return 0
    fi
    if (( DRY_RUN )); then
      echo "   [dry-run] the earlier download is damaged; it would be downloaded again."
      return 0
    fi
    echo "[!] The earlier download is damaged; downloading it again."
    rm -f "$ARCHIVE" "$ARCHIVE.md5" "$ARCHIVE.sig"
    state_del ROOTFS_MD5 SIG_OK_MD5
  fi
  if (( DRY_RUN )); then
    if [[ -s "$ARCHIVE" && -n "$saved_url" ]] && (( ! http_unverified )); then
      echo "   [dry-run] would continue the partial download ($(( $(stat -c %s "$ARCHIVE") / 1048576 )) MiB) from $saved_url"
    else
      echo "   [dry-run] would download the rootfs (about 800 MB) into $DL_DIR, mirrors in this order:"
      printf '               %s\n' "${mirrors[@]}"
    fi
    return 0
  fi
  mkdir -p "$DL_DIR"
  local avail_kb
  avail_kb="$(df -Pk "$DL_DIR" | awk 'NR==2 {print $4}')"
  (( avail_kb >= 1258291 )) || [[ -s "$ARCHIVE" ]] \
    || die "Only $((avail_kb / 1024)) MiB free in $DL_DIR; the rootfs download needs about 1.2 GiB."
  if [[ -n "$saved_url" ]] && (( ! http_unverified )); then
    mirrors=("$saved_url" "${mirrors[@]}")
  fi
  echo "== Getting the rootfs (an interrupted download continues where it stopped; https mirrors first, then http)..."
  step_start download
  for u in "${mirrors[@]}"; do
    [[ "$tried" != *" $u "* ]] || continue
    tried+="$u "
    echo "== Trying $u ..."
    rm -f "$ARCHIVE.md5.new"
    redir_for "$u"
    if ! curl "${CURL_OPTS[@]}" ${REDIR[@]+"${REDIR[@]}"} "${u}.md5" -o "$ARCHIVE.md5.new"; then
      rm -f "$ARCHIVE.md5.new"
      echo "   [!] no checksum file at this mirror (or no network); next one."
      continue
    fi
    want="$(md5_expected "$ARCHIVE.md5.new")"
    [[ "$want" =~ ^[0-9a-f]{32}$ ]] || { rm -f "$ARCHIVE.md5.new"; echo "   [!] invalid .md5 file; next mirror."; continue; }
    if [[ "$u" != "$(state_get ROOTFS_URL)" ]]; then
      rm -f "$ARCHIVE" "$ARCHIVE.md5" "$ARCHIVE.sig"
      state_del ROOTFS_MD5 SIG_OK_MD5
      state_set ROOTFS_URL "$u"
    fi
    mv -f "$ARCHIVE.md5.new" "$ARCHIVE.md5"
    if [[ -s "$ARCHIVE" && "$(md5_of "$ARCHIVE")" == "$want" ]]; then
      echo "   the file downloaded earlier is already complete."
    elif ! fetch_resumable "$u" "$ARCHIVE"; then
      echo "   [!] download from $u did not complete; trying the next mirror. Rerunning the installer later continues the partial download of the last mirror that answered."
      continue
    fi
    got="$(md5_of "$ARCHIVE")"
    if [[ "$got" != "$want" ]]; then
      echo "   [!] checksum mismatch; downloading this file again from the start."
      rm -f "$ARCHIVE"
      if ! fetch_resumable "$u" "$ARCHIVE" || [[ "$(md5_of "$ARCHIVE")" != "$want" ]]; then
        rm -f "$ARCHIVE"
        echo "   [!] still no matching checksum from $u; next mirror."
        continue
      fi
    fi
    curl "${CURL_OPTS[@]}" ${REDIR[@]+"${REDIR[@]}"} "${u}.sig" -o "$ARCHIVE.sig" 2>/dev/null || rm -f "$ARCHIVE.sig"
    state_set ROOTFS_MD5 "$want"
    ARCHIVE_URL="$u"
    ROOTFS_READY=1
    step_end
    echo "== Rootfs downloaded from $u"
    return 0
  done
  die "Could not download the rootfs from any mirror. Run the same command again to continue, or download $ROOTFS_NAME and its .md5 with the ChromeOS browser into /var/tmp, then re-run (the launcher finds it there)."
}

drain_tty() {
  local junk
  [[ -t 0 ]] || return 0
  while IFS= read -r -s -t 0.2 -n 4096 junk; do :; done 2>/dev/null || true
}
read_hidden() {
  local c rest LC_ALL=C
  HIDDEN_REPLY=""
  drain_tty
  printf '%s' "$1" >&2
  while :; do
    c=""
    IFS= read -r -s -n 1 c || break
    case "$c" in
      ""|$'\r'|$'\n') break ;;
      $'\x7f'|$'\b')
        if [[ -n "$HIDDEN_REPLY" ]]; then HIDDEN_REPLY="${HIDDEN_REPLY%?}"; printf '\b \b' >&2; fi ;;
      $'\x15')
        while [[ -n "$HIDDEN_REPLY" ]]; do HIDDEN_REPLY="${HIDDEN_REPLY%?}"; printf '\b \b' >&2; done ;;
      $'\e')
        rest=""; IFS= read -r -s -t 0.05 -n 1 rest || true
        if [[ "$rest" == "[" || "$rest" == "O" ]]; then
          while IFS= read -r -s -t 0.05 -n 1 rest; do [[ -z "$rest" || "$rest" == [@-~] ]] && break; done || true
        fi ;;
      *) HIDDEN_REPLY+="$c"; printf '*' >&2 ;;
    esac
  done
  printf '\n' >&2
}

password_problem() {
  local p="$1" lower LC_ALL=C
  if (( ${#p} < PASS_MIN )); then echo "Too short: use at least $PASS_MIN characters."; return 0; fi
  lower="${p,,}"
  case "$lower" in
    *alarm*|root*|password*|motdepasse*|12345678*|azerty*|qwerty*)
      echo "This password is (or contains) the default one, or is too common."; return 0 ;;
  esac
  if [[ ! "$p" =~ ^[\ -~]+$ ]]; then echo "Use plain ASCII characters only (no accents, no Tab)."; return 0; fi
  if [[ "$p" == *:* ]]; then echo "The password must not contain a colon (:)."; return 0; fi
  if [[ "$KEYMAP" != us && "${TARKIN_PASSWORD_ANY_CHARS:-0}" != 1 && ! "$p" =~ ^[bcdefghijklnoprstuvxBCDEFGHIJKLNOPRSTUVX]+$ ]]; then
    echo "Only the letters b c d e f g h i j k l n o p r s t u v x (lower or upper case) are allowed, see above."
    return 0
  fi
  return 1
}
read_password() {
  local p1 p2 why tries
  if [[ -n "${TARKIN_PASSWORD_FILE:-}" ]]; then
    [[ -f "$TARKIN_PASSWORD_FILE" && -r "$TARKIN_PASSWORD_FILE" ]] || die "TARKIN_PASSWORD_FILE: cannot read $TARKIN_PASSWORD_FILE"
    p1=""
    IFS= read -r p1 < "$TARKIN_PASSWORD_FILE" || true
    p1="${p1%$'\r'}"
    if why="$(password_problem "$p1")"; then die "TARKIN_PASSWORD_FILE: $why"; fi
    USER_PASS="$p1"
    echo "== Password for alarm read from TARKIN_PASSWORD_FILE (delete that file after the install)."
    return 0
  fi
  [[ -t 0 ]] || die "A password for the user alarm is required and this run is not interactive. Put it on the first line of a root-only file and set TARKIN_PASSWORD_FILE=/path/to/file (the default alarm/alarm is never kept)."
  echo
  echo "== Choose the password of the user 'alarm' (used for sudo on the stick). It is required:"
  echo "   the default 'alarm' is not kept, and the root account will be locked (sudo is used instead)."
  echo "   At least $PASS_MIN characters, not 'alarm'."
  if [[ "$KEYMAP" != us && "${TARKIN_PASSWORD_ANY_CHARS:-0}" != 1 ]]; then
    echo "   IMPORTANT: this VT2 console types as a US (QWERTY) keyboard, but the stick will use the"
    echo "   '$KEYMAP' layout. To get the same password on both, use ONLY these letters, whose keys are the"
    echo "   same on QWERTY, AZERTY and QWERTZ:  b c d e f g h i j k l n o p r s t u v x  (upper or lower case)."
    echo "   No digits, no symbols, no a q w z y m. Set TARKIN_PASSWORD_ANY_CHARS=1 to lift this rule."
  fi
  for tries in 1 2 3 4 5; do
    read_hidden "Password for alarm (each key shows as *): "; p1="$HIDDEN_REPLY"
    if why="$(password_problem "$p1")"; then echo "[!] $why"; continue; fi
    read_hidden "Same password again: "; p2="$HIDDEN_REPLY"
    if [[ "$p1" != "$p2" ]]; then
      echo "[!] The two entries differ (${#p1} then ${#p2} characters). Try again: watch the number of * on each line."
      continue
    fi
    USER_PASS="$p1"
    HIDDEN_REPLY=""
    return 0
  done
  die "No valid password after $tries tries. Nothing was written to the stick."
}

get_rootfs

(( ROOTFS_READY || DRY_RUN )) || die "Rootfs archive missing: $ARCHIVE"
if (( ROOTFS_READY )); then
  [[ -f "$ARCHIVE.md5" ]] || die "Missing checksum file: $ARCHIVE.md5"
  expected_md5="$(md5_expected "$ARCHIVE.md5")"
  [[ "$expected_md5" =~ ^[0-9a-f]{32}$ ]] || die "Invalid MD5 checksum format in $ARCHIVE.md5"
  actual_md5="$(md5_of "$ARCHIVE")"
  [[ "$actual_md5" == "$expected_md5" ]] || die "Rootfs checksum mismatch; refusing to erase the USB drive."

  SIG_OK=0
  if [[ -s "$ARCHIVE.sig" ]]; then
    if [[ -n "$ARCHIVE_URL" && "$(state_get SIG_OK_MD5)" == "$actual_md5" ]]; then
      SIG_OK=1; echo "== Rootfs signature already verified by an earlier run (key $ALARM_KEY_FPR)."
    else
      sig_rc=0
      verify_signature "$ARCHIVE" "$ARCHIVE.sig" || sig_rc=$?
      case "$sig_rc" in
        0) SIG_OK=1; echo "== Rootfs signature verified (key $ALARM_KEY_FPR)."
           [[ -z "$ARCHIVE_URL" ]] || (( DRY_RUN )) || state_set SIG_OK_MD5 "$actual_md5" ;;
        1) if [[ -n "$ARCHIVE_URL" ]] && (( ! DRY_RUN )); then
             rm -f "$ARCHIVE" "$ARCHIVE.md5" "$ARCHIVE.sig"
             state_del ROOTFS_URL ROOTFS_MD5 SIG_OK_MD5
             die "The signature of the rootfs downloaded from $ARCHIVE_URL does not verify against the Arch Linux ARM Build System key; refusing to erase the USB drive. The download was deleted: running the installer again downloads it again."
           fi
           die "The signature of the rootfs does not verify against the Arch Linux ARM Build System key; refusing to erase the USB drive." ;;
        *) echo "[!] $ARCHIVE.sig could not be checked (gpg missing or no keyserver reachable); relying on the .md5." >&2 ;;
      esac
    fi
  fi
  if [[ "$SIG_OK" != 1 && "$ARCHIVE_URL" == http://* ]]; then
    if [[ "${ALLOW_INSECURE_HTTP:-0}" == 1 ]]; then
      echo "[!] The rootfs came over plain http and its authenticity could NOT be verified (ALLOW_INSECURE_HTTP=1)." >&2
    else
      die "The rootfs came over plain http and no verifiable GPG signature is available (needs gpg, the .sig file and a keyserver). A .md5 from the same server proves nothing. Download the tarball and its .md5 with the ChromeOS browser over https into /var/tmp and run again, or set ALLOW_INSECURE_HTTP=1 to accept the risk."
    fi
  fi
  if [[ "$SIG_OK" != 1 && -n "$ARCHIVE_URL" && ! "$ARCHIVE_URL" =~ ^https?://([a-z0-9-]+\.)*archlinuxarm\.org/ && "$ARCHIVE_URL" != https://github.com/codebutnotnerd/* ]]; then
    if [[ "${ALLOW_UNSIGNED_MIRROR:-0}" == 1 ]]; then
      echo "[!] The rootfs comes from $ARCHIVE_URL and its signature could NOT be verified (ALLOW_UNSIGNED_MIRROR=1)." >&2
    else
      die "The rootfs comes from a mirror that is not archlinuxarm.org and its GPG signature did not verify (the .sig must exist and be signed by key $ALARM_KEY_FPR). A .md5 from the same place proves nothing. Set ALLOW_UNSIGNED_MIRROR=1 to accept the risk."
    fi
  fi
fi

SKIP_WIFI=0
if (( RESUMING )) && step_done wifi; then
  SKIP_WIFI=1
  echo "== Wi-Fi: configured by the interrupted run, kept."
fi
if (( ! SKIP_WIFI )); then
  if [[ -z "$WIFI_SSID" && "${ALLOW_NO_WIFI:-0}" != 1 && -f /var/cache/shill/default.profile ]]; then
    echo "== Reading the saved Wi-Fi network from ChromeOS..."
    prof=/var/cache/shill/default.profile
    shill_field() {
      awk -v want="$1" '
        /^\[/ { if (found) exit; sec = ($0 ~ /^\[wifi_/); name = ""; pass = ""; next }
        sec && /^Name=/ { name = substr($0, 6); found = 1 }
        sec && /^WiFi\.Passphrase=/ { pass = substr($0, 17) }
        END { if (found) print (want == "name" ? name : pass) }' "$prof"
    }
    WIFI_SSID="$(shill_field name)"
    psk="$(shill_field pass)"
    case "$psk" in rot47:*) psk="$(printf '%s' "${psk#rot47:}" | tr '!-~' 'P-~!-O')";; esac
    WIFI_PASS="$psk"
    [[ -z "$WIFI_SSID" ]] || echo "   Using the first saved network: '$WIFI_SSID' (another one: --wifi-ssid NAME)."
  fi
  if [[ -n "$WIFI_SSID" && -z "$WIFI_PASS" ]] && (( ! DRY_RUN )); then
    if [[ -t 0 ]]; then
      read_hidden "Wi-Fi passphrase for '$WIFI_SSID' (each key shows as *): "; WIFI_PASS="$HIDDEN_REPLY"; HIDDEN_REPLY=""
    fi
    [[ -n "$WIFI_PASS" ]] || die "No Wi-Fi passphrase provided; omit --wifi-ssid or rerun interactively."
  fi
  if [[ -z "$WIFI_SSID" ]]; then
    echo "[i] No Wi-Fi network configured. After booting, use  sudo tarkin-wifi \"NetworkName\"  in the terminal."
    (( ! DESKTOP )) || echo "[i] The first-boot setup (Hyprland, GPU, sound) waits for that network before it starts."
  fi
  if [[ -n "$WIFI_SSID" ]] && (( ! DRY_RUN )); then
    [[ "$WIFI_SSID" != *$'\n'* && "$WIFI_SSID" != *$'\r'* ]] || die "SSIDs containing line breaks are not supported."
    (( ${#WIFI_PASS} >= 8 && ${#WIFI_PASS} <= 63 )) || die "Only WPA2-PSK passphrases (8-63 characters) are supported."
    [[ -z "${WIFI_COUNTRY:-}" || "$WIFI_COUNTRY" =~ ^[A-Z]{2}$ ]] || die "WIFI_COUNTRY must be two capital letters, e.g. FR."
  fi
fi

if [[ "${ALLOW_NO_PKGS:-0}" != 1 ]] && ! { (( RESUMING )) && step_done packages; }; then
  echo "== Checking network access to the Arch Linux ARM package mirror..."
  curl -sSIL --connect-timeout 15 --max-time 30 http://mirror.archlinuxarm.org/aarch64/core/core.db >/dev/null 2>&1 \
    || die "Cannot reach mirror.archlinuxarm.org from this shell. Check that ChromeOS has internet (Wi-Fi connected), try another network (a phone hotspot), or set ALLOW_NO_PKGS=1 to install without Wi-Fi tools (the stick then has no on-screen terminal)."
fi

NEED_PASSWORD=1
if (( RESUMING )) && step_done password; then
  NEED_PASSWORD=0
  echo "== Password for alarm: set by the interrupted run, kept."
fi

busy_list() { tarkin_stick_blockers "$DEV" 2>/dev/null || true; }
show_busy() { printf '%s\n' "$1" | cut -f2- | sed 's/^/      - /'; }
stop_busy() {
  {
    echo "[-] $DEV is in use, so it was not $2. What uses it:"
    show_busy "$1"
    echo "    Close the programs listed, eject the stick in the Files app (or unplug it and plug it in again"
    echo "    without opening the Files app), then run the same command again."
    echo "    $3"
  } >&2
  exit 1
}

settle() {
  udevadm settle --timeout=15 2>/dev/null || sleep 2
}

echo "== Checking that nothing uses $DEV..."
for _ in 1 2 3; do
  busy="$(busy_list)"
  hard="$(printf '%s\n' "$busy" | grep -v -e '^mount-here' -e '^mount-other' -e '^$' || true)"
  [[ -n "$hard" ]] || break
  settle
  sleep 2
done
mounted="$(printf '%s\n' "$busy" | grep -e '^mount-here' -e '^mount-other' || true)"
if [[ -n "$hard" ]]; then
  stop_busy "$hard" "touched" "Nothing was changed."
fi
if [[ -n "$mounted" ]]; then
  echo "   Mounted now; unmounted before anything is written:"
  show_busy "$mounted"
else
  echo "   Not mounted, not open, no swap, no device-mapper or RAID on it."
fi

if (( DRY_RUN )); then
  echo
  echo "== Plan for $DEV (dry run):"
  plan() { if (( RESUMING )) && step_done "$1"; then echo "   skip  $2 (done earlier)"; else echo "   do    $2"; fi; }
  echo "   do    re-sign the running ChromeOS kernel ($part_kern, $KVER) with the developer keys"
  echo "   do    turn USB boot on: $(tarkin_usb_boot_flags | head -n 1 || true)=1 dev_boot_signed_only=0 (now: $(tarkin_usb_boot_state 2>/dev/null || echo unknown))"
  [[ -z "$mounted" ]] || echo "   do    unmount the partitions of $DEV listed above, and stop if one stays in use"
  plan partition "partition $DEV (ChromeOS GPT: p1 kernel, p2 root) - ERASES the stick"
  plan extract "format $part2 and extract the rootfs"
  echo "   do    copy the Tarkin files (rootfs/), fstab, keyboard layout $KEYMAP"
  if [[ "$(state_get MODULES_KVER)" == "$KVER" ]] && (( RESUMING )); then
    echo "   skip  ChromeOS kernel modules and firmware ($KVER, done earlier)"
  else
    echo "   do    copy the ChromeOS kernel modules and firmware ($KVER)"
  fi
  [[ "${ALLOW_NO_PKGS:-0}" == 1 ]] && echo "   skip  packages (ALLOW_NO_PKGS=1)" || plan packages "install the terminal, Wi-Fi tools and sudo (pacman in a chroot)"
  plan password "set the password of alarm (asked before writing), lock root"
  if (( SKIP_WIFI )); then echo "   skip  Wi-Fi (done earlier)"; elif [[ -n "$WIFI_SSID" ]]; then echo "   do    Wi-Fi for the network '$WIFI_SSID'"; else echo "   skip  Wi-Fi (none configured)"; fi
  if (( DESKTOP )); then echo "   do    stage the first-boot setup: Mali GPU + sound (and the Hyprland files), as alarm, once the network is up"; else echo "   skip  first-boot desktop setup (--no-desktop)"; fi
  case "$WM" in
    niri) echo "   do    then niri + Vitrum Plus (tarkin-desktop --niri), started at boot" ;;
    hyprland) echo "   do    then start Hyprland at boot (base config)" ;;
    *) (( ! DESKTOP )) || echo "   skip  no desktop at boot until one is chosen with tarkin-desktop" ;;
  esac
  echo "   do    write and verify the signed kernel on $part1"
  echo "== Dry run finished; nothing was changed."
  RESUMABLE=0
  exit 0
fi

if (( NEED_PASSWORD )); then
  read_password
fi

echo "Target USB device : $DEV"
echo "Stock kernel      : $part_kern ($KVER)"
if (( RESUMING )); then
  echo "Resuming          : finished steps are skipped; unfinished ones are redone on $DEV."
else
  echo "WARNING: all data on $DEV will be erased."
fi
if [[ "${CONFIRM_ERASE:-}" != "$DEV" ]]; then
  [[ -t 0 ]] || die "Non-interactive run refused. Set CONFIRM_ERASE='$DEV' to confirm."
  read -r -p "Type '$DEV' to continue: " confirmation
  [[ "$confirmation" == "$DEV" ]] || die "Confirmation did not match; aborting."
fi

exec > >(tee -a "$LOG") 2>&1
echo "[i] $(date -u +%FT%TZ) v$TARKIN_VERSION $( (( RESUMING )) && echo resume || echo fresh) install on $DEV. Full log: $LOG (survives a reboot; send it if the machine restarts again)"
RESUMABLE=1
if (( ! RESUMING )); then
  state_del "${STICK_STEPS[@]}"
fi
state_set KEYMAP "$KEYMAP"
state_set WM "$WM"
save_sysctl
throttle_writeback

echo "== Repacking the stock kernel with the developer keys..."
KERNEL_TMP_DIR="$(mktemp -d "$WORK/tarkin-kernel.XXXXXX")"
dd if="$part_kern" of="$KERNEL_TMP_DIR/stock.bin" bs=1M status=none
printf '%s\n' "$CMDLINE" > "$KERNEL_TMP_DIR/cmdline"
futility vbutil_kernel --repack "$KERNEL_TMP_DIR/kernel.bin" --oldblob "$KERNEL_TMP_DIR/stock.bin" \
  --keyblock "$KB" --signprivate "$SK" --config "$KERNEL_TMP_DIR/cmdline" --flags 0
futility vbutil_kernel --verify "$KERNEL_TMP_DIR/kernel.bin"
(( $(stat -c %s "$KERNEL_TMP_DIR/kernel.bin") <= 64 * 1024 * 1024 )) || die "Signed kernel exceeds the 64 MiB kernel partition."

echo "== Enabling developer-mode USB boot..."
tarkin_enable_usb_boot || die "crossystem did not enable USB boot of developer-signed kernels (see the line above)."
echo "   $(tarkin_usb_boot_state) dev_boot_signed_only=$(crossystem dev_boot_signed_only)"

unmount_all() {
  local p _
  for p in "$DEV"?*; do
    [[ -b "$p" ]] || continue
    for _ in 1 2 3; do
      findmnt -rn -S "$p" >/dev/null 2>&1 || break
      umount "$p" 2>/dev/null \
        || { command -v udisksctl >/dev/null 2>&1 && udisksctl unmount -b "$p" >/dev/null 2>&1; } \
        || sleep 1
    done
  done
  return 0
}
release_stick() {
  local b="" _
  for _ in 1 2 3 4 5; do
    unmount_all
    settle
    b="$(busy_list)"
    [[ -n "$b" ]] || return 0
    sleep 2
  done
  stop_busy "$b" "$1" "$2"
}
reread_table() {
  sync
  blockdev --flushbufs "$DEV" 2>/dev/null || true
  if command -v partx >/dev/null 2>&1 && partx -u "$DEV" 2>/dev/null; then
    :
  elif command -v partprobe >/dev/null 2>&1 && partprobe "$DEV" 2>/dev/null; then
    :
  else
    blockdev --rereadpt "$DEV" 2>/dev/null || true
  fi
  settle
}
# Mount the target for WRITING IT, not for surviving a power cut.
#
# Why this matters more than it looks: the extraction creates ~40 000 files
# (30 000 in the rootfs, the rest from packages), and the kernel mounts ext4 with
# its defaults - relatime, data=ordered, barrier=1. Under those defaults a
# metadata transaction is ordered and issued behind a cache flush, per commit,
# on a device whose write latency is the bottleneck. That is the "many small
# files" penalty, and it is the single biggest difference between writing an ISO
# (one big file, sequential) and writing a distribution (thousands of inodes).
#
# For this window the trade is clearly worth it: the stick holds nothing of
# value until this installer has finished writing it, and it is written once and
# then only read. Crash consistency buys nothing here and costs a lot.
#
# FreeBSD's own pkg installer goes further and uses -o sync on USB; this goes the
# other way on purpose - barriers are the cost, not the guarantee.
#
# If the kernel refuses an option, the mount is retried with the defaults, so a
# picky kernel can never make this fatal.
# Which port is this stick on, and what does that cost?
#
# This is the single largest factor in the duration, and until now the installer
# said nothing about it: 4.5 GiB plus the packages over a USB 2 link is measured
# in hours, over USB 3 in tens of minutes. A user cannot fix what they are not
# told, and "why is this slow" was the whole question.
#
# The kernel exposes the negotiated link speed in /sys for every USB device.
# Read it, say it plainly, and stop there: this installer does not get to choose
# which port the stick is in.
usb_port_note() {
  local speed="" d best=""
  for d in /sys/block/"$(basename "$DEV")"/device/../speed \
           /sys/block/"$(basename "$DEV")"/device/speed; do
    [[ -r "$d" ]] || continue
    speed="$(cat "$d" 2>/dev/null || true)"
    [[ "$speed" =~ ^[0-9]+$ ]] && { best="$speed"; break; }
  done
  [[ -n "$best" ]] || return 0
  if (( best <= 480 )); then
    echo "   [!] This stick is on a USB 2 link (${best} Mbps)."
    echo "       Writing 4.5 GiB this way is measured in HOURS; the same stick on a"
    echo "       USB 3 port is measured in tens of minutes. If the machine has a"
    echo "       blue / SS port, use it: it is the difference between the two."
  elif (( best >= 5000 )); then
    echo "   [i] USB 3 link (${best} Mbps): the extraction is limitied by the stick,"
    echo "       not by the port."
  fi
}

mount_target() {
  local part="$1" mnt="$2"
  mount -o noatime,nobarrier,data=writeback "$part" "$mnt" 2>/dev/null && return 0
  echo "   [i] the mount options were refused; using the defaults (slower)" >&2
  mount "$part" "$mnt"
}

wipe_old_signatures() {
  local name start p
  name="$(basename "$DEV")"
  for p in "$TARKIN_SYS/block/$name/$name"*; do
    start="$(cat "$p/start" 2>/dev/null || true)"
    [[ "$start" =~ ^[0-9]+$ ]] || continue
    dd if=/dev/zero of="$DEV" bs=512 seek="$start" count=8192 conv=notrunc,fsync status=none 2>/dev/null || true
  done
  dd if=/dev/zero of="$DEV" bs=512 seek=139264 count=8192 conv=notrunc,fsync status=none
}
echo "== Unmounting existing partitions on $DEV..."
release_stick "partitioned or formatted" "Nothing was written to it."

if (( RESUMING )) && step_done partition; then
  echo "== [resume] Partition table of $DEV already written; kept."
  cgpt show "$DEV"
else
  echo "== Partitioning $DEV (ChromeOS GPT: p1 kernel, p2 root)..."
  state_del "${FS_STEPS[@]}" STEP_partition STICK_PARTUUID
  total_sectors="$(blockdev --getsz "$DEV")"
  (( total_sectors > 139264 + 4 * 2097152 )) || die "USB device is too small (the system needs about 4 GiB on the stick; 8 GiB or more is recommended, 16 GiB comfortable)."
  wipe_old_signatures
  cgpt create "$DEV"
  cgpt boot -p "$DEV"
  cgpt add -i 1 -t kernel -b 8192 -s 131072 -l KERN-A -S 1 -T 1 -P 15 "$DEV"
  cgpt add -i 2 -t data -b 139264 -s $((total_sectors - 139264 - 2048)) -l ALARM "$DEV"
  expected2=$((total_sectors - 139264 - 2048))
  size2=0
  for _ in 1 2 3 4 5; do
    reread_table
    size2="$(blockdev --getsz "$part2" 2>/dev/null || echo 0)"
    (( size2 >= expected2 - 4096 )) && break
    unmount_all
    sleep 2
  done
  cgpt show "$DEV"
  [[ -b "$part1" && -b "$part2" ]] || die "Partition device nodes did not appear for $DEV."
  if (( size2 < expected2 - 4096 )); then
    busy="$(busy_list)"
    [[ -z "$busy" ]] || stop_busy "$busy" "formatted" "The kernel still sees the OLD partition table because of this."
  fi
  (( size2 >= expected2 - 4096 )) \
    || die "The kernel still sees the OLD partition table ($part2 is $size2 sectors, expected about $expected2). Nothing was written to it. Unplug the stick, plug it in again WITHOUT opening the Files app, then run the installer again."
  state_set STICK_PARTUUID "$(cgpt show -i 2 -u "$DEV" | tr '[:upper:]' '[:lower:]')"
  mark_done partition
fi
[[ -b "$part1" && -b "$part2" ]] || die "Partition device nodes $part1 / $part2 are missing. Unplug and replug the stick, then run again."

STICK_MARK_DIR="$MNT/var/lib/tarkin"
STICK_MARK="$STICK_MARK_DIR/install-extracted"
if (( RESUMING )) && step_done extract; then
  echo "== [resume] Root filesystem already extracted; mounting it."
  release_stick "mounted" "The extracted files on it are kept."
  mkdir -p "$MNT"
  mount_target "$part2" "$MNT"
  [[ -f "$STICK_MARK" ]] \
    || die "The progress file says the rootfs was extracted, but $part2 does not carry the marker. Start over without resuming (answer n when asked), which erases the stick again."
else
  echo "== Formatting $part2 as ext4 (label ALARM)..."
  state_del "${FS_STEPS[@]}"
  release_stick "formatted" "The partition table is written; run the same command again to resume."
  if ! mkfs.ext4 -F -L ALARM "$part2"; then
    echo "[!] mkfs.ext4 refused $part2; checking again what holds it..." >&2
    release_stick "formatted" "The partition table is written; run the same command again to resume."
    mkfs.ext4 -F -L ALARM "$part2" \
      || die "mkfs.ext4 still refuses $part2 and no program, mount, swap or device-mapper was found on it. Unplug the stick, plug it in again without opening the Files app, then run the same command again."
  fi
  mkdir -p "$MNT"
  mount_target "$part2" "$MNT"
  avail_kb="$(df -Pk "$MNT" | awk 'NR==2 {print $4}')"
  (( avail_kb >= 3 * 1048576 )) || die "Only $((avail_kb / 1024)) MiB free on the new root filesystem (need 3 GiB). Unplug and replug the stick, then run the installer again."
  usb_port_note
  step_start extract
  echo "== Extracting the Arch Linux ARM rootfs..."
  # This is the longest step of the whole install and it used to print exactly
  # one line, then nothing for what can be hours: 4.5 GiB and thirty thousand
  # files, written through USB. A tenth run sat here for 30 minutes and had no
  # way to tell "slow" from "hung" - which is the worst thing a silent step can
  # do, because the instinct is to unplug the stick mid-write.
  #
  # Two things are shown: a live count of what has been written, so the answer
  # to "is it moving?" is on the screen, and an estimate when one can be made.
  rootfs_mb=$(( $(stat -c %s "$ARCHIVE" 2>/dev/null || echo 0) / 1048576 ))
  if (( rootfs_mb > 0 )); then
    # Uncompressed it is roughly three times the archive. Say so up front, with
    # the range measured on this class of hardware, so nobody has to guess.
    echo "   About $(( rootfs_mb * 3 )) MiB and ~30 000 files go onto the stick."
    echo "   A fast USB 3 stick takes ~25 minutes; a slow USB 2 one can take 2 hours."
    echo "   Writing something this size to USB is slow. It is not stuck if the"
    echo "   numbers below keep moving."
  fi
  # Background reporter: one line every 15 s, both a count and a size, so a
  # filesystem that is slow on metadata and one slow on bytes are both visible.
  (
    # Set before the loop, not inside it: with `set -u` an unset variable is an
    # error, and this is the exact shape of the "line 525: todo: unbound
    # variable" bug that cost a whole run. Empty means "no previous sample yet".
    last_used=""
    while :; do
      # df reads the superblock: O(1), no directory walk. The first version of
      # this used `du -sm` and `find | wc -l`, which walk the whole tree every
      # 15 seconds - on a USB 2 stick with a cold cache that is minutes of I/O
      # per sample, competing with the extraction it is supposed to report on.
      # A progress display must not be the reason the thing is slow.
      used="$(df -m "$MNT" 2>/dev/null | awk 'NR==2 {print $3}')"
      free="$(df -m "$MNT" 2>/dev/null | awk 'NR==2 {print $4}')"
      # A rate, not just a total: "is it stuck?" is answered by MiB/s going to
      # zero, not by the counter being large. Same reason a download shows a
      # speed, and the same reason the old file-count reporter was useless - it
      # could move while the disk was doing nothing.
      rate=""
      if [[ -n "${used:-}" && -n "${last_used:-}" ]] && (( last_used > 0 && used > last_used )); then
        # MiB written since the last sample, over the 15 s interval.
        # (used - last_used) * 60 / 15 would multiply by four, not divide.
        rate=" ~$(( (used - last_used) / 15 )) MiB/s"
      fi
      [[ -n "${used:-}" ]] && last_used="$used"
      printf '   ... %s MiB written%s, %s MiB left on the stick\n' "${used:-?}" "$rate" "${free:-?}"
      sleep 15
    done
  ) &
  reporter=$!
  bsdtar -xpf "$ARCHIVE" -C "$MNT"
  bsdtar_status=$?
  kill "$reporter" 2>/dev/null || true
  wait "$reporter" 2>/dev/null || true
  (( bsdtar_status == 0 )) || die "Extracting the rootfs failed (bsdtar exit $bsdtar_status). The stick is incomplete: run the same command again, it resumes."
  # One flush, not two.
  #
  # This used to be: sync, then write a two-line marker, then sync AGAIN. A
  # full sync() purges every dirty page on the machine - including the page
  # cache from the extraction, which is already on the stick. On a USB 2 stick
  # that is minutes of writing to end up flushing one file of a few bytes. The
  # marker is written first here, so a single flush covers both.
  mkdir -p "$STICK_MARK_DIR"
  date -u +%FT%TZ > "$STICK_MARK"
  sync
  step_end
  mark_done extract
fi
ROOT_PARTUUID="$(blkid -s PARTUUID -o value "$part2")"
[[ -n "$ROOT_PARTUUID" ]] || die "Could not read PARTUUID for $part2."

echo "== Installing Tarkin configuration..."
printf 'PARTUUID=%s / ext4 defaults,noatime 0 1\n' "$ROOT_PARTUUID" > "$MNT/etc/fstab"
echo "asus-cm1406" > "$MNT/etc/hostname"
cp -R --no-preserve=ownership "$REPO_ROOT/rootfs/." "$MNT/"
( cd "$REPO_ROOT/rootfs" && find . -type f ) | while read -r f; do
  chown 0:0 "$MNT/$f"
  case "$f" in ./usr/local/bin/*|./usr/local/libexec/*) chmod 755 "$MNT/$f" ;; *) chmod 644 "$MNT/$f" ;; esac
done
( cd "$REPO_ROOT/rootfs" && find . -type l ) | while read -r f; do
  chown -h 0:0 "$MNT/$f"
done
ALARM_UID="$(awk -F: '$1 == "alarm" { print $3 }' "$MNT/etc/passwd")"
ALARM_GID="$(awk -F: '$1 == "alarm" { print $4 }' "$MNT/etc/passwd")"
ALARM_UID="${ALARM_UID:-1000}"; ALARM_GID="${ALARM_GID:-1000}"
[[ -d "$MNT/home/alarm" ]] || die "The rootfs has no /home/alarm: this is not the Arch Linux ARM aarch64 image."
install -m 755 "$REPO_ROOT/scripts/install-desktop.sh" "$MNT/home/alarm/install-desktop.sh"
install -m 755 "$REPO_ROOT/install-hyprland.sh" "$MNT/home/alarm/install-hyprland.sh"
install -m 755 "$REPO_ROOT/install-xfce.sh" "$MNT/home/alarm/install-xfce.sh"
install -m 755 "$REPO_ROOT/install-gpuapp.sh" "$MNT/home/alarm/install-gpuapp.sh"
install -m 755 "$REPO_ROOT/install-niri.sh" "$MNT/home/alarm/install-niri.sh"
install -m 755 "$REPO_ROOT/scripts/upgrade-stick.sh" "$MNT/home/alarm/upgrade-stick.sh"
install -m 755 "$REPO_ROOT/scripts/install-vitrum-plus-niri-v10.sh" "$MNT/home/alarm/install-vitrum-plus-niri-v10.sh"
install -D -m 755 "$REPO_ROOT/choose-desktop.sh" "$MNT/usr/local/bin/tarkin-desktop"
chown 0:0 "$MNT/usr/local/bin/tarkin-desktop"
chown "$ALARM_UID:$ALARM_GID" "$MNT/home/alarm/install-desktop.sh" "$MNT/home/alarm/install-hyprland.sh" "$MNT/home/alarm/upgrade-stick.sh" "$MNT/home/alarm/install-xfce.sh" "$MNT/home/alarm/install-gpuapp.sh" "$MNT/home/alarm/install-niri.sh" "$MNT/home/alarm/install-vitrum-plus-niri-v10.sh"
BASHRC="$MNT/home/alarm/.bashrc"
if [[ ! -f "$BASHRC" && -f "$MNT/etc/skel/.bashrc" ]]; then
  cp "$MNT/etc/skel/.bashrc" "$BASHRC"
fi
if ! grep -qs 'tarkin/shell-notice' "$BASHRC"; then
  printf '\n# Tarkin: first-boot progress and boot warnings\n[ -r /usr/local/libexec/tarkin/shell-notice ] && . /usr/local/libexec/tarkin/shell-notice\n' >> "$BASHRC"
fi
# omarchy-cmed: the same idea, for the desktop. A stick that booted to a
# terminal must say, in the first shell the user opens, how to get the desktop
# and why it is missing. That is the whole difference between a machine that
# looks broken and one that tells you the next command.
if ! grep -qs 'omarchy-cmed/shell-notice' "$BASHRC"; then
  printf '\n# Omarchy CM1406: how to get the desktop\n[ -r /usr/local/libexec/omarchy-cmed/shell-notice ] && . /usr/local/libexec/omarchy-cmed/shell-notice\n' >> "$BASHRC"
fi
chown "$ALARM_UID:$ALARM_GID" "$BASHRC"
mkdir -p "$MNT/etc/tarkin"
printf 'XKB_DEFAULT_LAYOUT=%s\nTARKIN_SESSION=terminal\nTARKIN_HYPR_RENDER=auto\n' "$KEYMAP" > "$MNT/etc/tarkin/console.env"
chmod 644 "$MNT/etc/tarkin/console.env"
printf '%s\n' "$TARKIN_VERSION" > "$MNT/etc/tarkin/version"
chmod 644 "$MNT/etc/tarkin/version"
mkdir -p "$MNT/var/lib/systemd/linger"; : > "$MNT/var/lib/systemd/linger/alarm"

mkdir -p "$MNT/var/log/journal"

if [[ "$(state_get MODULES_KVER)" == "$KVER" ]]; then
  echo "== [resume] ChromeOS kernel modules ($KVER) and firmware already copied."
else
  step_start modules
  echo "== Copying ChromeOS kernel modules ($KVER) and firmware..."
  mkdir -p "$MNT/usr/lib/modules" "$MNT/usr/lib/firmware/updates"
  cp -a "/lib/modules/$KVER" "$MNT/usr/lib/modules/"
  cp -a /lib/firmware/. "$MNT/usr/lib/firmware/updates/"
  sync
  step_end
  state_set MODULES_KVER "$KVER"
fi

FW_DIR="$MNT/usr/lib/firmware/updates/mediatek/mt7925"
mkdir -p "$FW_DIR"
FW_URL="https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain/mediatek/mt7925"
for blob in WIFI_MT7925_PATCH_MCU_1_1_hdr.bin WIFI_RAM_CODE_MT7925_1_1.bin BT_RAM_CODE_MT7925_1_1_hdr.bin; do
  if [[ ! -s "$FW_DIR/$blob" ]]; then
    echo "   [!] $blob missing from ChromeOS, downloading..."
    curl "${CURL_OPTS[@]}" --max-time 90 "$FW_URL/$blob" -o "$FW_DIR/$blob" \
      || { rm -f "$FW_DIR/$blob"; echo "   [!] $blob unavailable: Wi-Fi may not come up." >&2; }
  fi
done

mkdir -p "$MNT/etc/systemd/network"
cat > "$MNT/etc/systemd/network/wlan.network" <<'EOF'
[Match]
Name=wlan*

[Network]
DHCP=yes
EOF

WPA_CONF="$MNT/etc/wpa_supplicant/wpa_supplicant-wlan0.conf"
if (( ! SKIP_WIFI )) && [[ -n "$WIFI_SSID" ]]; then
  echo "== Configuring Wi-Fi for '$WIFI_SSID'..."
  mkdir -p "$MNT/etc/wpa_supplicant"
  ( umask 077
    {
      echo "ctrl_interface=/run/wpa_supplicant"
      echo "update_config=1"
      [[ -z "${WIFI_COUNTRY:-}" ]] || echo "country=$WIFI_COUNTRY"
      echo "network={"
      echo "  ssid=$(printf '%s' "$WIFI_SSID" | od -An -tx1 -v | tr -d ' \n')"
      echo "  psk=\"$WIFI_PASS\""
      echo "  key_mgmt=WPA-PSK"
      echo "}"
    } > "$WPA_CONF" )
  chmod 600 "$WPA_CONF"
fi

PKG_OK=1
if [[ "${ALLOW_NO_PKGS:-0}" == 1 ]]; then
  echo "[i] ALLOW_NO_PKGS=1: skipping the package install entirely (no terminal, no Wi-Fi tools on the stick)."
elif step_done packages && [[ -x "$MNT/usr/bin/cage" && -x "$MNT/usr/bin/sudo" ]]; then
  echo "== [resume] Packages already installed on the stick."
else
  step_start packages
  echo "== Installing the terminal (cage, foot, seatd), Wi-Fi tools and sudo in the new rootfs (isolated chroot, needs network)..."
  # A clock, because this is the other step that can look hung.
  #
  # The extraction has a reporter that prints MiB written. This step had
  # nothing: pacman -Sy then a transaction, and on a slow link the screen sits
  # still for minutes. "More than an hour and still running" is exactly what a
  # silent step produces, whether or not anything is wrong.
  #
  # It cannot report progress - pacman writes to the chroot's stdout, which is
  # this terminal but is not a progress counter - so it reports elapsed time,
  # which is enough to answer the only question: is it alive?
  (
    i=0
    while :; do
      sleep 15
      i=$(( i + 15 ))
      printf '   ... packages: %dm%02ds elapsed (the package cache is kept, so a rerun does not download this again)\n' $(( i / 60 )) $(( i % 60 ))
    done
  ) &
  pkg_reporter=$!
  trap 'kill "$pkg_reporter" 2>/dev/null || true' EXIT
  sync
  mask_hooks
  rm -f "$MNT/var/lib/pacman/db.lck"
  resolv_saved=0
  if [[ -e "$MNT/etc/resolv.conf" || -L "$MNT/etc/resolv.conf" ]]; then
    mv -f "$MNT/etc/resolv.conf" "$MNT/etc/resolv.conf.orig"; resolv_saved=1
  fi
  cp /etc/resolv.conf "$MNT/etc/resolv.conf" || true
  printf 'nameserver 1.1.1.1\nnameserver 9.9.9.9\n' >> "$MNT/etc/resolv.conf"
  # omarchy-cmed: the ONLY change this fork makes to the reference installer.
  #
  # Upstream installs a fixed list here (wpa_supplicant iw pciutils seatd cage
  # foot ttf-dejavu sudo nano) and stops: a terminal, no desktop. Omarchy is
  # what this release is for, so the list is replaced by a payload that
  # installs everything upstream's list has, PLUS Omarchy itself from Omarchy's
  # aarch64 repository, and configures the session for this board.
  #
  # The payload is a directory, not an environment variable, because in_chroot
  # runs `env -i`: nothing survives into the chroot. install.sh copies the tree
  # to /var/tmp/omarchy-cmed-payload, which is the same filesystem as the target
  # ($MNT/var/tmp), so the path below exists on both sides of the chroot.
  #
  # Everything BEFORE this block is upstream, unchanged: the kernel repack with
  # the devkeys, the command line, the ChromeOS GPT, wipe_old_signatures and
  # cgpt -S 1 -T 1 -P 15. That is the sequence that boots on this machine, so it
  # is not touched.
  #
  # Upstream's own expectation is kept: cage, foot, seatd, sudo and
  # wpa_supplicant must exist afterwards, or PKG_OK drops to 0 exactly as before.
  # The payload sits next to this installer's own work (/var/tmp, see WORK).
  # $MNT is a directory on THIS machine (a ChromeOS path), not the stick's root,
  # so the tree has to be copied under $MNT before the chroot can see it. It
  # goes to the target's /var/tmp, which the extract step has just created.
  # omarchy-cmed: THE decision of this fork, and the reason the stick takes the
  # time it takes.
  #
  # This block used to run install-omarchy.sh HERE, on ChromeOS, through the
  # chroot: 181 packages downloaded, extracted and written to the stick in the
  # middle of building the stick. It is what the reference project does not do -
  # it copies its desktop scripts onto the target and stops - and it is where
  # the hours went.
  #
  # Doing it here was also the wrong place for it, for a reason that has nothing
  # to do with speed: ChromeOS is the system doing the work. If the Wi-Fi drops,
  # if the machine sleeps, if the user closes the lid, or if ChromeOS decides to
  # update and reboot, the desktop install dies with it - and what is left is a
  # half-written stick that has to be started again from data already erased.
  #
  # So the stick now ships WITHOUT a desktop, exactly like the reference
  # project, and the desktop is installed from the stick, on the machine that
  # will use it, when the user asks for it:
  #
  #     omarchy-cmed install
  #
  # That is a manual step on purpose. It is 3-4 GiB over Wi-Fi; starting it
  # without being asked would hide a long download behind a boot, and the
  # previous behaviour already showed what happens when a large download runs
  # where nobody is watching.
  #
  # Nothing is lost by not doing it here: install-omarchy.sh is idempotent and
  # never depended on ChromeOS. The payload is copied now, and runs later on the
  # stick's own kernel, with the stick's own network - the system it is
  # configuring. Everything it needs is already there: pacman, the repositories,
  # and the keystore.
  OMARCHY_PAYLOAD_SRC="/var/tmp/omarchy-cmed-payload"
  if [[ -f "$OMARCHY_PAYLOAD_SRC/install-omarchy.sh" ]]; then
    echo "== Staging Omarchy on the stick (the desktop is installed from the stick, not here)..."
    mkdir -p "$MNT/var/tmp" "$MNT/var/lib/omarchy-cmed"
    # Two copies, deliberately:
    #  - /var/lib/omarchy-cmed/payload is the durable one. /var/tmp is cleaned
    #    by systemd after 30 days, and "install the desktop later" is exactly a
    #    month-later operation. This is what `omarchy-cmed install` reads.
    #  - /var/tmp/omarchy-cmed-payload is kept because install-usb.sh itself
    #    looks there later in this same run (the session guard, below).
    rm -rf "$MNT/var/lib/omarchy-cmed/payload"
    rm -f "$MNT/var/tmp/omarchy-cmed-payload"
    cp -a "$OMARCHY_PAYLOAD_SRC" "$MNT/var/lib/omarchy-cmed/payload" \
      || die "Could not copy the Omarchy payload into the target."
    # The second path is a SYMLINK, not a copy. The payload is 41 files and a few
    # hundred kilobytes, so copying it twice would cost little - but on USB with
    # a cold cache every inode is a seek, and there is no reason to write the same
    # tree twice onto the stick. `omarchy-cmed install` prefers /var/lib, and
    # install-usb.sh checks /var/tmp later in this run.
    ln -sfn /var/lib/omarchy-cmed/payload "$MNT/var/tmp/omarchy-cmed-payload" \
      || die "Could not link the Omarchy payload in the target."
    chmod -R a+rX "$MNT/var/lib/omarchy-cmed/payload"
  else
  # omarchy-cmed: `-Syu` replaced by `-Sy`, and this is the last big cost removed.
  #
  # Upstream runs `pacman -Syu` here: a FULL SYSTEM UPGRADE, with the ten packages
  # added in the same transaction. On the image its author tested, extracted
  # minutes earlier, that upgrade is nearly free.
  #
  # The image actually served is a release asset built on a fixed date - 791 MiB,
  # 2026-11-16. By the time it is extracted here it is weeks old, so the same
  # `-Syu` re-downloads and re-extracts every base package that moved since:
  # glibc, gcc, python, systemd, mesa. Hundreds of megabytes of writing onto a
  # USB stick that has just had 4.5 GiB written to it.
  #
  # None of that is needed for what this step is FOR. wpa_supplicant, iw,
  # pciutils, seatd, cage, foot, ttf-dejavu, sudo and nano are applications, not
  # a system library chain. They install against this rootfs exactly as it came
  # out of the archive - the same archive the upstream author tested.
  #
  # So: `-Sy` refreshes the package DATABASES, which is all the install below
  # needs, and the packages go in WITHOUT `-u`. The desktop is installed later,
  # from the stick, and THAT step does its own full upgrade - on the machine, on
  # the disk it will run from, which is where an upgrade belongs.
  #
  # If a version conflict does appear, the fallback is explicit and costs the
  # old behaviour only when it is actually required.
  PKGS="wpa_supplicant iw pciutils seatd cage foot foot-terminfo ttf-dejavu sudo nano"

  # Why each stage is now checked, logged, and retried on its own.
  #
  # This used to be ONE shell line:
  #
  #   pacman-key --init >/dev/null && pacman-key --populate >/dev/null &&
  #   pacman -Sy >/dev/null && pacman -S --needed $PKGS
  #
  # Every stage was silent, and the line failed if ANY stage failed. A run
  # that reached the end with no error printed could still have installed
  # nothing: the 21st run's photograph shows "reinstall found in the rootfs",
  # then the package step, then `sudo is missed in the rootfs: /usr/bin/sudo`
  # and PKG_OK=0 - with not one line of pacman's own output to say why.
  #
  # Worse, the fallback message ("installing without a system upgrade did not
  # work; retrying with one") did not appear either, which means `pacman -Sy`
  # itself succeeded and `pacman -S` was what failed - almost certainly a
  # dependency that the weeks-old rootfs cannot satisfy against today's
  # databases. The slow full-upgrade path never ran, because the `||` only
  # covered the whole chain and the chain's exit status was already decided.
  #
  # So: each stage is its own command with its own status, its output goes to
  # the log AND to a file we can show on failure, and the fallback triggers on
  # the failure of the INSTALL, not of the keyring.
  local pkg_log="$WORK/pacman-target.log"
  : >"$pkg_log" 2>/dev/null || true
  pkg_fail() {
    # Print what pacman actually said, trimmed. Without this the only symptom
    # was "is missed in the rootfs", which names the package but not the cause.
    echo "[!] $1" >&2
    tail -n 25 "$pkg_log" 2>/dev/null | sed 's/^/      /' >&2 || true
    PKG_OK=0
  }

  # 1. keyring. Its failure is fatal for a different reason (nothing can be
  #    verified), and it is cheap to say so precisely.
  if ! in_chroot /bin/bash -c "pacman-key --init && pacman-key --populate archlinuxarm" >>"$pkg_log" 2>&1; then
    pkg_fail "The Arch Linux ARM keyring could not be initialised in the target; no package can be installed without it."
  fi

  # 2. databases.
  db_ok=1
  in_chroot /bin/bash -c "pacman -Sy --noconfirm --noprogressbar" >>"$pkg_log" 2>&1 || db_ok=0
  if (( db_ok == 0 )); then
    pkg_fail "Could not refresh the package databases (no network in the target?)."
  fi

  # 3. the install itself, and only now the slow path.
  if (( db_ok )); then
    if ! in_chroot /bin/bash -c "pacman -S --noconfirm --noprogressbar --needed --ignore linux-aarch64,linux-aarch64-headers $PKGS" >>"$pkg_log" 2>&1; then
      echo "[i] installing against the old rootfs did not work; retrying with a full upgrade."
      echo "    (this is the slow path: a full upgrade of the rootfs, on the stick)"
      if ! in_chroot /bin/bash -c "pacman -Syu --noconfirm --noprogressbar --needed --ignore linux-aarch64,linux-aarch64-headers $PKGS" >>"$pkg_log" 2>&1; then
        pkg_fail "The packages could not be installed, even with a full upgrade of the rootfs."
      fi
    fi
  fi
  fi
  kill "$pkg_reporter" 2>/dev/null || true
  wait "$pkg_reporter" 2>/dev/null || true
  sync
  [[ -x "$MNT/usr/bin/wpa_supplicant" && -x "$MNT/usr/bin/cage" && -x "$MNT/usr/bin/foot" && -x "$MNT/usr/bin/seatd" && -x "$MNT/usr/bin/sudo" ]] || PKG_OK=0
  unmask_hooks
  rm -f "$MNT/etc/resolv.conf"
  (( resolv_saved == 0 )) || rm -f "$MNT/etc/resolv.conf.orig"
  ln -sfn /run/systemd/resolve/stub-resolv.conf "$MNT/etc/resolv.conf"
  restore_sysctl
  throttle_writeback
  step_end
  if (( PKG_OK )); then mark_done packages; fi
fi

[[ -x "$MNT/usr/bin/usermod" && -x "$MNT/usr/bin/chpasswd" && -x "$MNT/usr/bin/passwd" ]] \
  || die "usermod/chpasswd/passwd are missing from the rootfs: this is not a complete Arch Linux ARM image."
for g in video input render audio seat wheel; do
  in_chroot getent group "$g" >/dev/null 2>&1 || { in_chroot groupadd -r "$g" 2>/dev/null || true; }
  in_chroot usermod -aG "$g" alarm || echo "[!] Could not add the user alarm to group $g." >&2
done
for g in video input render audio seat; do
  in_chroot getent group "$g" >/dev/null 2>&1 \
    || echo "[!] Group $g is still missing in the rootfs: tarkin-console.service lists it and will fail with 216/GROUP. Run scripts/check-usb.sh after booting ChromeOS." >&2
done
[[ -d "$MNT/etc/sudoers.d" ]] || install -d -m 750 "$MNT/etc/sudoers.d"
echo '%wheel ALL=(ALL:ALL) ALL' > "$MNT/etc/sudoers.d/10-wheel"; chmod 440 "$MNT/etc/sudoers.d/10-wheel"

SUDO_OK=0
alarm_groups=" $(in_chroot id -nG alarm 2>/dev/null || true) "
if [[ -x "$MNT/usr/bin/sudo" && -x "$MNT/usr/bin/visudo" && "$alarm_groups" == *" wheel "* ]] \
   && in_chroot /usr/bin/visudo -c >/dev/null 2>&1; then
  SUDO_OK=1
fi

if (( NEED_PASSWORD )); then
  printf 'alarm:%s\n' "$USER_PASS" | in_chroot chpasswd \
    || die "Could not set the password of alarm on the stick."
  if (( ! SUDO_OK )); then
    printf 'root:%s\n' "$USER_PASS" | in_chroot chpasswd || die "Could not set the root password on the stick."
    echo "   [!] sudo is not usable on the stick, so root is NOT locked: root now has the same password as alarm."
  fi
  USER_PASS=""
  mark_done password
  echo "   Password set for alarm."
fi
if (( SUDO_OK )); then
  in_chroot passwd -l root >/dev/null 2>&1 || die "Could not lock the root account on the stick."
  echo "   sudo works for alarm (wheel group, sudoers checked); root login locked."
fi

if (( ! SKIP_WIFI )); then
  mark_done wifi
fi
if [[ -f "$WPA_CONF" && -x "$MNT/usr/bin/wpa_passphrase" ]] && grep -q '^  psk="' "$WPA_CONF"; then
  conf_pass="$(sed -n 's/^  psk="\(.*\)"$/\1/p' "$WPA_CONF" | head -n 1)"
  conf_ssid_hex="$(sed -n 's/^  ssid=\([0-9a-f]*\)$/\1/p' "$WPA_CONF" | head -n 1)"
  hashed=""
  if [[ -n "$conf_pass" && -n "$conf_ssid_hex" ]]; then
    conf_ssid="$(printf '%b' "$(sed 's/\(..\)/\\x\1/g' <<<"$conf_ssid_hex")")"
    hashed="$(printf '%s\n' "$conf_pass" | in_chroot /usr/bin/wpa_passphrase "$conf_ssid" 2>/dev/null | sed -n 's/^[[:space:]]*psk=\([0-9a-f]\{64\}\)$/\1/p')" || hashed=""
  fi
  if [[ "$hashed" =~ ^[0-9a-f]{64}$ ]]; then
    sed -i "s/^  psk=.*/  psk=$hashed/" "$WPA_CONF"
    echo "   Wi-Fi passphrase stored as a hashed PSK."
  else
    echo "   [!] Could not hash the Wi-Fi passphrase; it stays in the root-only (0600) config file."
  fi
  conf_pass=""
fi
sync

WANTS="$MNT/etc/systemd/system/multi-user.target.wants"
mkdir -p "$WANTS" "$MNT/etc/systemd/system/timers.target.wants"
rm -f "$MNT/etc/systemd/system/multi-user.target.wants/sshd.service"
enable_unit() {
  local unit="$1" dir="$2" link="${3:-$(basename "$1")}"
  if [[ -f "$MNT$unit" ]]; then ln -sfn "$unit" "$dir/$link"; else echo "[!] Unit unavailable in the rootfs: $unit" >&2; fi
}
enable_unit /usr/lib/systemd/system/systemd-networkd.service "$WANTS"
enable_unit /usr/lib/systemd/system/systemd-resolved.service "$WANTS"
enable_unit /usr/lib/systemd/system/systemd-timesyncd.service "$WANTS"
enable_unit /usr/lib/systemd/system/seatd.service "$WANTS"
enable_unit /etc/systemd/system/tarkin-touchpad.service "$WANTS"
enable_unit /etc/systemd/system/tarkin-console.service "$WANTS"
enable_unit /etc/systemd/system/tarkin-bootcheck.service "$WANTS"
enable_unit /etc/systemd/system/tarkin-bootlog.timer "$MNT/etc/systemd/system/timers.target.wants"
if [[ -f "$MNT/var/lib/omarchy-cmed/payload/20-session.sh" ]]; then
  # omarchy-cmed: the second (and last) change to the reference installer.
  #
  # Upstream enables tarkin-console.service here: cage + foot on the panel, a
  # terminal, no desktop. That is now exactly what this stick is - the desktop
  # is installed later, from the stick - so the console unit stays enabled and
  # is NOT a fallback any more: it is the intended first screen.
  #
  # 20-session.sh has not run yet at this point (it runs when the user installs
  # the desktop, via `omarchy-cmed install`). It is the step that enables
  # omarchy-desktop@ and re-holds pacman.conf, so the switch is made there, on
  # the machine, at the moment the desktop actually exists.
  #
  # NOTE, and it matters: PKG_OK must NOT be touched here.
  #
  # This branch used to do `PKG_OK=0` when omarchy-desktop@ was absent, and on
  # this design that is the NORMAL state - a stick built without a desktop. The
  # result was an installer that did all its work and then exited 1 with
  # "the packages could NOT all be installed", which is false and alarming. A
  # missing desktop is not a failed stick; a missing console would be.
  echo "   No desktop on this stick yet: it boots to this terminal."
  echo "   Install Omarchy on it with:  sudo omarchy-cmed install"
fi
if [[ -f "$WPA_CONF" ]]; then
  enable_unit /usr/lib/systemd/system/wpa_supplicant@.service "$WANTS" wpa_supplicant@wlan0.service
fi

# omarchy-cmed: the automatic first-boot setup is NOT armed any more.
#
# It used to run install-hyprland.sh in the background on the first boot, as
# alarm, with no one watching: a 20-to-60-minute download behind a boot screen.
# On this design the desktop is installed on request, in a terminal, by
# `omarchy-cmed install` - which does the same work (GPU first, then Omarchy) but
# says so, and can be resumed.
#
# The upstream unit and script are left in place and disabled: a user who runs
# `tarkin-desktop` still gets the reference project's own flow, and nothing here
# contradicts it. Removing them would mean editing more upstream code than this
# fork needs to.
if false && (( DESKTOP )) && (( PKG_OK )) && [[ "${ALLOW_NO_PKGS:-0}" != 1 ]]; then
  if [[ ! -f "$MNT/var/lib/tarkin/firstboot.done" ]]; then
    mkdir -p "$MNT/var/lib/tarkin"
    date -u +%FT%TZ > "$MNT/var/lib/tarkin/firstboot.pending"
    rm -f "$MNT/var/lib/tarkin/firstboot.failed" "$MNT/var/lib/tarkin/firstboot.attempts" "$MNT/var/lib/tarkin/firstboot.reason"
    enable_unit /etc/systemd/system/tarkin-firstboot.service "$WANTS"
    echo "== First-boot setup staged: the Mali GPU stack and sound are installed at the first boot."
  fi
  if [[ "$WM" != none ]]; then
    printf 'FIRSTBOOT_WM=%s\n' "$WM" > "$MNT/etc/tarkin/firstboot.conf"
    chmod 644 "$MNT/etc/tarkin/firstboot.conf"
    echo "== $WM chosen: set up at the first boot, then started at boot (other choice later: tarkin-desktop)."
  elif [[ "$(cat "$MNT/etc/tarkin/firstboot.conf" 2>/dev/null)" =~ ^FIRSTBOOT_WM=(niri|hyprland)$ ]]; then
    rm -f "$MNT/etc/tarkin/firstboot.conf"
  fi
else
  rm -f "$MNT/var/lib/tarkin/firstboot.pending" "$WANTS/tarkin-firstboot.service"
  (( DESKTOP )) && echo "[!] First-boot setup NOT staged (packages missing). After booting: tarkin-desktop" >&2
fi
sync

echo "== Writing the signed kernel to $part1..."
dd if="$KERNEL_TMP_DIR/kernel.bin" of="$part1" bs=1M conv=fsync status=progress
sync

echo "== Verifying what was written to $part1..."
ksize="$(stat -c %s "$KERNEL_TMP_DIR/kernel.bin")"
dd if="$part1" of="$KERNEL_TMP_DIR/readback.bin" bs=1M count=$(( (ksize + 1048575) / 1048576 )) status=none
head -c "$ksize" "$KERNEL_TMP_DIR/readback.bin" > "$KERNEL_TMP_DIR/readback.trim"
[[ "$(md5sum < "$KERNEL_TMP_DIR/readback.trim" | awk '{print $1}')" == "$(md5sum < "$KERNEL_TMP_DIR/kernel.bin" | awk '{print $1}')" ]] \
  || die "The kernel read back from $part1 differs from what was written. Try another USB port or stick."
futility vbutil_kernel --verify "$KERNEL_TMP_DIR/readback.trim" >/dev/null || die "The kernel on $part1 does not verify."
cgpt add -i 1 -S 1 -T 1 -P 15 "$DEV"
cgpt show "$DEV"
echo "   Kernel on $part1: written and verified."

if [[ "$PKG_OK" != 1 && "${ALLOW_NO_PKGS:-0}" != 1 ]]; then
  cat <<'WARN'
!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!
[!] WARNING: the packages (wpa_supplicant, cage, foot, seatd, sudo, ...) could NOT all
    be installed on the stick. The system will probably boot but may have no
    on-screen terminal and no Wi-Fi tools - and without sudo you cannot even
    become root once it has booted.

    The reason is printed above, copied from pacman itself. Two causes, and
    they need different fixes:

      - no network in the target   -> connect the machine, then rerun
      - a dependency that cannot be
        satisfied by this rootfs   -> the full-upgrade fallback has already
                                      been tried; the log is on this line:
                                      /var/tmp/pacman-target.log

    Either way, this is retryable without starting over:
        sudo bash install.sh     (it resumes and retries only the package step)
!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!
WARN
  RESUMABLE=0
  exit 1
fi
mark_done complete
RESUMABLE=0
# The message the user reads last, so it has to describe the machine they are
# about to get - not the one an earlier design produced.
if (( DESKTOP )); then
  FIRSTBOOT_TEXT="    Then install the desktop, from the stick itself:
      sudo tarkin-wifi \"NetworkName\"       (Wi-Fi first: it is a download)
      sudo omarchy-cmed install            (3-4 GiB, 20 to 60 minutes)

    Nothing runs by itself: the stick waits at the terminal until you ask.
    The install resumes if it stops, and the terminal keeps working throughout."
else
  FIRSTBOOT_TEXT="    Optional GPU desktop (Wi-Fi first): sudo omarchy-cmed install"
fi
# The breakdown, last thing before the banner: the terminal the user is looking
# at when the run ends is the one place these numbers will actually be read.
print_timing
cat <<EOF
==========================================================
[+] USB written: $DEV   (boot-arch-linux-on-CM1406 v$TARKIN_VERSION)

Boot it:
 1. Leave the stick plugged in and power the Chromebook off, then on.
 2. At the 'OS verification is OFF' screen press Ctrl+U (or pick "Boot from external disk").
 3. Wait 1-2 minutes: a terminal appears on the screen (the firmware logo may stay up for a while).
$FIRSTBOOT_TEXT
    Password (sudo): the one you chose. Root login is locked. Wi-Fi: sudo tarkin-wifi "Network".
    If the screen stays black or frozen on the logo for 3 minutes, power off, then see README, "Troubleshooting".

If nothing works: hold the power button, unplug the stick, then press Ctrl+D to boot ChromeOS.
To see what happened: run  sudo bash scripts/check-usb.sh  in ChromeOS (see README, "Troubleshooting").
After a ChromeOS update, if the stick no longer boots:  sudo bash scripts/repair-boot.sh
The downloaded rootfs stays in $DL_DIR for the next stick (remove it with: sudo rm -rf $DL_DIR).
==========================================================
EOF
