# Shared helpers for omarchy-cm1406. Sourced, never executed: no shebang.
#
# Everything here is written to run on the PC (the overlay, from a copy of a
# boot-arch-linux-on-CM1406 stick) and on the CM1406 itself (the stick, from
# ChromeOS developer mode). It uses only bash and coreutils; no network.

OMARCHY_CMED_REPO_VERSION="$(cat "$(dirname "${BASH_SOURCE[0]}")/../VERSION" 2>/dev/null || echo unknown)"

# The Omarchy release this repo installs, and the channel it comes from. They
# are read from the vendored payload, not set here, so that the version printed
# on the console, the version written into /var/lib/omarchy-cmed, and the version
# the payload actually asks pacman for can never disagree.
CMED_PAYLOAD="${CMED_PAYLOAD:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/vendor/boot-arch-linux-on-CM1406/omarchy}"
CMED_OMARCHY_VERSION="$(tr -d "[:space:]" <"$CMED_PAYLOAD/OMARCHY_VERSION" 2>/dev/null || true)"
CMED_OMARCHY_VERSION="${CMED_OMARCHY_VERSION:-4.6.1}"
CMED_OMARCHY_CHANNEL="$(tr -d "[:space:]" <"$CMED_PAYLOAD/OMARCHY_CHANNEL" 2>/dev/null || true)"
CMED_OMARCHY_CHANNEL="${CMED_OMARCHY_CHANNEL:-stable}"

CMED_LOG=""
CMED_DRY_RUN="${CMED_DRY_RUN:-0}"
# Overridable roots so the tests can fake sysfs/procfs without root.
CMED_SYS="${CMED_SYS:-/sys}"
CMED_PROC="${CMED_PROC:-/proc}"

cmed_say()  { printf '%s\n' "$*"; }
cmed_info() { printf '== %s\n' "$*"; }
cmed_warn() { printf '[!] %s\n' "$*" >&2; }
cmed_die()  { printf '[-] %s\n' "$*" >&2; exit 1; }

# Progress lines go to the console and, when a log is open, to the log.
cmed_log() {
  local line
  line="$(date '+%F %T') ${CMED_TAG:-omarchy-cmed}: $*"
  printf '%s\n' "$line"
  [[ -z "$CMED_LOG" ]] || printf '%s\n' "$line" >>"$CMED_LOG"
}

cmed_open_log() {
  CMED_LOG="${1:-}"
  [[ -n "$CMED_LOG" ]] || return 0
  mkdir -p "$(dirname "$CMED_LOG")"
  printf '\n===== %s %s =====\n' "$(date '+%F %T')" "${CMED_TAG:-omarchy-cmed}" >>"$CMED_LOG"
}

# Run a command unless --dry-run was given. Returns 0 when skipped.
cmed_run() {
  if ((CMED_DRY_RUN)); then
    printf '[dry-run] %s\n' "$*"
    return 0
  fi
  "$@"
}

# Run a command as root: directly when already root, through sudo otherwise.
cmed_as_root() {
  if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
    cmed_run "$@"
  else
    cmed_run sudo "$@"
  fi
}

# Is this the CM1406 (google,tarkin)? ChromeOS device trees are the only place
# the board names itself; FORCE_BOARD=1 skips the check for tests and odd
# firmware revisions.
cmed_on_tarkin() {
  local compat=""
  [[ "${FORCE_BOARD:-0}" == 1 ]] && return 0
  if [[ -r "$CMED_PROC/device-tree/compatible" ]]; then
    compat="$(tr '\0' ' ' <"$CMED_PROC/device-tree/compatible" 2>/dev/null || true)"
  fi
  [[ "$compat" == *google,tarkin* ]]
}

cmed_require_tarkin() {
  cmed_on_tarkin && return 0
  cmed_die "This is not a google,tarkin board (the ASUS Chromebook CM1406). Refusing to touch anything. Set FORCE_BOARD=1 only if you know what you are doing."
}

# ChromeOS command line used by the boot-arch-linux-on-CM1406 USB sticks.
# Kept identical to its installer: the flags are what make a devmode-signed
# kernel start from a USB partition and mount the root after it.
CMED_CMDLINE='console= loglevel=7 init=/sbin/init root=PARTUUID=%U/PARTNROFF=1 rootwait rw noinitrd net.ifnames=0 lsm=capability,landlock,yama,bpf cpuidle.governor=teo irqchip.gicv3_pseudo_nmi=1'

# devkeys paths on ChromeOS (same as the CM1406 installer).
CMED_DEVKEYS_DIR="/usr/share/vboot/devkeys"

# Which commands are REQUIRED depends on what is about to be done.
#
# cgpt, futility, rootdev, unshare, chroot, bsdtar, curl, awk, od, blkid,
# findmnt and blockdev are needed by the code in this repository that runs on
# every path: USB selection and identity, rootfs handling, the chroot session.
#
# `crossystem` is NOT. It is a ChromeOS firmware query, and the only thing that
# uses it is install/overlay/steps/05-kernel.sh, which already guards it with
# `command -v` and warns when it is missing - the firmware flags it reads are a
# nice-to-have reported at the end, not a prerequisite for writing a stick.
#
# Requiring it here meant the OVERLAY, which installs packages onto a stick that
# already exists and never touches firmware flags, refused to start on a machine
# where crossystem was not on PATH. That is a hard stop for no reason.
#
# For the full stick build the firmware flags DO matter, so crossystem is
# required there - and only there. The caller says so.
cmed_check_chromeos() {
  local c
  local -a required=(cgpt futility rootdev unshare chroot bsdtar curl awk od blkid findmnt blockdev)
  # Pass --needs-crossystem when the firmware flags will actually be written.
  local needs_crossystem=0
  [[ "${1:-}" == "--needs-crossystem" ]] && needs_crossystem=1
  (( needs_crossystem )) && required+=(crossystem)
  for c in "${required[@]}"; do
    command -v "$c" >/dev/null 2>&1 || cmed_die "Required ChromeOS command is missing: $c. Run this from ChromeOS developer mode (VT2, user chronos, sudo)."
  done
  [[ -f "$CMED_DEVKEYS_DIR/kernel.keyblock" && -f "$CMED_DEVKEYS_DIR/kernel_data_key.vbprivk" ]] ||
    cmed_die "ChromeOS developer signing keys are missing ($CMED_DEVKEYS_DIR)."
  [[ -f "$CMED_DEVKEYS_DIR/kernel_data_key.vbpubk" ]] || true
}

# Partition naming: /dev/sda1 vs /dev/mmcblk0p1.
cmed_part() {
  if [[ "$1" =~ [0-9]$ ]]; then printf '%sp%s\n' "$1" "$2"; else printf '%s%s\n' "$1" "$2"; fi
}

# USB disks only, never the eMMC/UFS ChromeOS runs from.
cmed_usb_disks() {
  local d
  for d in "${CMED_SYS%/}"/block/sd*; do
    [[ -e "$d" ]] || continue
    [[ "$(readlink -f "$d")" == *"/usb"* ]] || continue
    printf '/dev/%s\n' "$(basename "$d")"
  done
  return 0
}

# A target is only ever a whole USB disk that does not host anything mounted
# from the running system. Mirrors the CM1406 installer's safety checks.
cmed_require_safe_usb() {
  local dev="$1" name
  name="$(basename "$dev")"
  [[ "$dev" != *mmcblk* ]] || cmed_die "$dev looks like the internal eMMC; refusing."
  [[ -b "$dev" ]] || cmed_die "Not a block device: $dev"
  [[ -d "$CMED_SYS/block/$name" ]] || cmed_die "$dev is a partition, not a whole disk. Pass e.g. /dev/sda."
  [[ "$(readlink -f "$CMED_SYS/class/block/$name")" == *"/usb"* ]] ||
    cmed_die "$dev is not a USB disk (sysfs says its parent is not USB). Only USB sticks and USB SSDs are accepted."
  if command -v rootdev >/dev/null 2>&1; then
    [[ "$(rootdev -s -d 2>/dev/null || true)" != "$dev" ]] || cmed_die "$dev is the disk ChromeOS runs from."
  fi
  if command -v findmnt >/dev/null 2>&1; then
    if findmnt -rn -S "$dev" >/dev/null 2>&1; then
      cmed_die "$dev is in use: something is mounted from it. Eject the stick in the Files app, then retry."
    fi
    local p
    for p in "$dev"?*; do
      [[ -b "$p" ]] || continue
      findmnt -rn -S "$p" >/dev/null 2>&1 &&
        cmed_die "$p is mounted. Eject the stick in the Files app, then retry."
    done
  fi
  cmed_require_no_open_handles "$dev"
}

# A mounted filesystem is not the only way a stick is busy. ChromeOS's Files
# app (and its thumbnailer, and Android's media provider) keep a partition OPEN
# after the user "ejects" it, and the wipe then fails half way. fuser is what
# says which process holds it; when fuser is absent the check is skipped rather
# than guessed at.
cmed_require_no_open_handles() {
  local dev="$1" p pid found=""
  command -v fuser >/dev/null 2>&1 || return 0
  for p in "$dev" "$dev"?*; do
    [[ -b "$p" ]] || continue
    # fuser prints "  /dev/sda2:  4106 4200"; keep only the pids.
    pid="$(fuser -m "$p" 2>/dev/null | sed 's/^[^:]*://' | tr -s ' \n' '  ' | sed 's/^ //;s/ $//')"
    [[ -z "$pid" ]] && continue
    found+="$(basename "$p") -> process $pid; "
    cmed_warn "$p is still open by process $pid"
  done
  [[ -z "$found" ]] && return 0
  cmed_die "The stick is still in use ($found). Ejecting it in the Files app is not enough: close the Files window, then reopen and eject the stick, or reboot ChromeOS and run this first. Nothing was changed."
}

# Internet, as the CM1406 installer checks it: an HTTPS HEAD on a small file.
cmed_require_network() {
  cmed_info "Checking network access (needs HTTPS to github.com and pkgs.omarchy.org)..."
  curl -sSIL --connect-timeout 15 --max-time 40 https://pkgs.omarchy.org/aarch64/omarchy.db >/dev/null 2>&1 ||
    cmed_die "Cannot reach pkgs.omarchy.org. Connect ChromeOS to Wi-Fi (a phone hotspot works), then run the same command again."
}

# Download with resume, retries and a hard HTTPS rule for the omarchy targets.
# fetch_resumable URL OUT
cmed_fetch_resumable() {
  local url="$1" out="$2" try before after rc
  local opts=(--fail --location --show-error --connect-timeout 20 --retry 3 --retry-delay 3 --speed-time 45 --speed-limit 2000)
  local redir=()
  [[ "$url" == https://* ]] && redir=(--proto-redir =https)
  mkdir -p "$(dirname "$out")"
  for try in 1 2 3 4; do
    before="$(stat -c %s "$out" 2>/dev/null || echo 0)"
    rc=0
    if ((before > 0)); then
      printf '   continuing at %s MiB (attempt %s)...\n' "$((before / 1048576))" "$try"
      curl "${opts[@]}" "${redir[@]}" -C - "$url" -o "$out" || rc=$?
    else
      curl "${opts[@]}" "${redir[@]}" "$url" -o "$out" || rc=$?
    fi
    ((rc == 0)) && return 0
    after="$(stat -c %s "$out" 2>/dev/null || echo 0)"
    if ((rc == 33 || rc == 36 || (rc == 22 && before > 0 && after == before))); then
      rm -f "$out"
      continue
    fi
    ((after > before)) || return "$rc"
  done
  return 1
}

cmed_sha256_of() { sha256sum "$1" | awk '{print tolower($1)}'; }

# cmed_fetch_verified URL OUT SHA256   (empty SHA256: fail closed, no checksum means no install)
cmed_fetch_verified() {
  local url="$1" out="$2" want="$3"
  [[ "$want" =~ ^[0-9a-f]{64}$ ]] ||
    cmed_die "$out: no valid sha256 given. Refusing to download without one; put the released sha256 in versions.env."
  if [[ -s "$out" && "$(cmed_sha256_of "$out")" == "$want" ]]; then
    printf '   %s already downloaded and its checksum matches.\n' "$(basename "$out")"
    return 0
  fi
  rm -f "$out"
  cmed_fetch_resumable "$url" "$out" || cmed_die "Download failed: $url"
  [[ "$(cmed_sha256_of "$out")" == "$want" ]] ||
    cmed_die "Checksum mismatch for $url (got $(cmed_sha256_of "$out"), expected $want). The file was left in place for inspection; remove it and retry."
}

# Entries of an Omarchy *.packages list: comments and blanks dropped.
cmed_package_list() {
  sed -e 's/[[:space:]]*#.*$//' -e '/^[[:space:]]*$/d' "$1"
}

# Write a file from stdin atomically (temp file in the same directory).
cmed_write() {
  local path="$1" tmp
  if ((CMED_DRY_RUN)); then
    printf '[dry-run] would write %s\n' "$path"
    cat >/dev/null
    return 0
  fi
  mkdir -p "$(dirname "$path")"
  tmp="$(mktemp "$(dirname "$path")/.cmed.XXXXXX")" || return 1
  cat >"$tmp"
  chmod 644 "$tmp"
  mv -f "$tmp" "$path"
}

# Copy a file into place unless it is already identical. Returns 0 when the
# destination changed.
cmed_install_if_changed() {
  local src="$1" dst="$2" mode="${3:-644}" owner="${4:-}"
  [[ -f "$src" ]] || return 1
  if [[ -f "$dst" && "$(cmed_sha256_of "$src")" == "$(cmed_sha256_of "$dst")" ]]; then
    return 1
  fi
  if ((CMED_DRY_RUN)); then
    printf '[dry-run] would install %s -> %s\n' "$src" "$dst"
    return 0
  fi
  mkdir -p "$(dirname "$dst")"
  install -m "$mode" "$src" "$dst"
  [[ -z "$owner" ]] || chown "$owner" "$dst"
  return 0
}

# Which non-root user the stick's system was installed for. The base installer
# always creates "alarm", but do not assume it: the first account with a home
# directory wins, and the overlay records the answer so every later step agrees.
cmed_stick_user() {
  local root="$1" u stored
  stored="$(state_get STICK_USER 2>/dev/null || true)"
  if [[ -n "$stored" ]]; then
    printf '%s\n' "$stored"
    return 0
  fi
  for u in $(awk -F: '$3 >= 1000 && $3 < 60000 {print $1}' "$root/etc/passwd" 2>/dev/null); do
    [[ -d "$root/home/$u" ]] || continue
    printf '%s\n' "$u"
    return 0
  done
  printf 'alarm\n'
}
