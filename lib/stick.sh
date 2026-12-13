# Read-only inspection of a CM1406 stick's layout. Sourced, never executed.
# Answers one question: which partition is the ChromeOS kernel slot (KERN-A)
# and which is the Arch root, whatever past version of the CM1406 installer
# wrote the table.
#
# Layouts seen in the wild:
#   v1.65 and earlier : p1 KERN-A (32 MiB, type GUID kernel), p2 ALARM (ext4, root)
#   omarchy-cm1406    : p1 KERN-A (128 MiB), p2 OMARCHY (btrfs: @, @home, @snapshots), p3 SWAP? (optional)
#
# Everything here only reads: cgpt show and blkid. Writing the kernel partition
# is the job of install/overlay/steps/05-kernel.sh.

CMED_KERNEL_TYPE_GUID="fe3a2a5d-4f32-41a7-b725-accc3285a309"

# cmed_efi_part_of_blkfs_filesystem FS_OUTPUT
# blkid prints a filesystem's mount options; keep the partition number of a
# "systemd" root, which tells us the ESP is the same number on another device.
cmed_first_word() { awk '{print $1}'; }

# Print "device|partno|partlabel|fsuuid|type" for every partition of $1.
cmed_layout_dump() {
  local dev="$1" p n label typ partuuid
  for p in "$dev"?*; do
    [[ -b "$p" ]] || continue
    n="${p##*[!0-9]}"
    label="$(blkid -s PARTLABEL -o value "$p" 2>/dev/null || true)"
    typ="$(blkid -s TYPE -o value "$p" 2>/dev/null || true)"
    partuuid="$(blkid -s PARTUUID -o value "$p" 2>/dev/null || true)"
    printf '%s|%s|%s|%s|%s\n' "$p" "$n" "$label" "$partuuid" "$typ"
  done
}

# Print the kernel slot device: the stored KERNEL_A_DEV when it still exists,
# else the first partition carrying ChromeOS's kernel type GUID, else a
# partition labelled KERN-A / KERN-*.
cmed_kernel_part() {
  local dev="$1" stored p t
  stored="$(state_get KERNEL_A_DEV 2>/dev/null || true)"
  if [[ -n "$stored" && -b "$stored" ]]; then
    printf '%s\n' "$stored"
    return 0
  fi
  for p in "$dev"?*; do
    [[ -b "$p" ]] || continue
    t="$(cgpt show -i "${p##*[!0-9]}" -t "$dev" 2>/dev/null || true)"
    if [[ "${t,,}" == "$CMED_KERNEL_TYPE_GUID" ]]; then
      printf '%s\n' "$p"
      return 0
    fi
  done
  for p in "$dev"?*; do
    [[ -b "$p" ]] || continue
    case "$(blkid -s PARTLABEL -o value "$p" 2>/dev/null || true)" in
      KERN-A|KERN-B|KERN*) printf '%s\n' "$p"; return 0 ;;
    esac
  done
  return 1
}

# Print the Arch root partition: stored ROOT_DEV if valid, else the ext4/btrfs
# partition labelled ALARM/OMARCHY, else the biggest non-kernel partition.
cmed_root_part() {
  local dev="$1" stored p label typ best="" bestsize=0 size
  stored="$(state_get ROOT_DEV 2>/dev/null || true)"
  if [[ -n "$stored" && -b "$stored" ]]; then
    printf '%s\n' "$stored"
    return 0
  fi
  for p in "$dev"?*; do
    [[ -b "$p" ]] || continue
    label="$(blkid -s PARTLABEL -o value "$p" 2>/dev/null || true)"
    case "$label" in
      KERN-A|KERN-B|KERN-C|ALARM|OMARCHY|ROOT) ;;
      *) continue ;;
    esac
    case "$label" in
      ALARM|OMARCHY|ROOT)
        typ="$(blkid -s TYPE -o value "$p" 2>/dev/null || true)"
        case "$typ" in ext4|btrfs) printf '%s\n' "$p"; return 0 ;; esac
        ;;
    esac
    size="$(blockdev --getsize64 "$p" 2>/dev/null || echo 0)"
    if ((size > bestsize)); then bestsize=$size; best="$p"; fi
  done
  [[ -n "$best" ]] && printf '%s\n' "$best"
}

# Which filesystem the stick's root is, and whether it is the btrfs layout this
# project writes ("@" subvolume present).
cmed_root_fs_type() {
  blkid -s TYPE -o value "$1" 2>/dev/null || true
}

cmed_have_btrfs_tools() { command -v btrfs >/dev/null 2>&1; }

# Mounts printed one per line for a device (used when asking the user to unmount).
cmed_is_boot_stick() {
  local dev="$1" p
  cmed_kernel_part "$dev" >/dev/null || return 1
  p="$(cmed_root_part "$dev" || true)"
  [[ -n "$p" ]] || return 1
  return 0
}

# How to say WHICH stick this is, in a way that survives a reboot.
#
# /dev/sda is a position in the kernel's enumeration order, not an identity: unplug
# that stick, plug another one in, and /dev/sda is now a different disk. Anything
# the user reads to decide - or anything the code remembers to recognise the
# stick later - has to be a property of the thing, not of the slot.
#
# The size separates sticks of different capacity; the root PARTUUID identifies
# one exactly. Nothing here is written; it is for display and for state checks.
cmed_describe_stick() {
  local dev="$1" rp size uuid
  rp="$(cmed_root_part "$dev" 2>/dev/null || true)"
  size="$(blockdev --getsize64 "$dev" 2>/dev/null || true)"
  if [[ -n "$size" ]]; then
    size="$(( size / 1000000000 )) GB"
  else
    size="size unknown"
  fi
  uuid=""
  if [[ -n "$rp" ]]; then
    uuid="$(blkid -s PARTUUID -o value "$rp" 2>/dev/null || true)"
  fi
  if [[ -n "$uuid" ]]; then
    printf '%s, root PARTUUID %s' "$size" "$uuid"
  else
    printf '%s, no root PARTUUID yet (base stick not finished)' "$size"
  fi
}
