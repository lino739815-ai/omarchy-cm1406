# Resumable state for the overlay: one KEY=value file per target stick, so an
# interrupted run picks up after the step it finished. Sourced, never executed.
#
# The state is deliberately small (the STICK_PARTUUID lets a later run check it
# is looking at the same stick) and never holds secrets: the Wi-Fi passphrase
# is not written here, the password hash is in the target's /etc/shadow.

CMED_STATE_DIR="${CMED_STATE_DIR:-/var/tmp/omarchy-cmed}"

# The state file is named after the stick's ROOT PARTUUID, not after /dev/sdX.
#
# It used to be state-sda: a file keyed on the kernel's enumeration order. Unplug
# that stick, plug a different one in, let it land on sda, and the new stick
# inherited the old one's progress - "STEP_03-packages=done" for a stick where
# nothing had been installed, and the overlay would skip the work and then edit
# paths read from the previous stick (see cmed_state_verify_target).
#
# /dev/sda is a position, not a thing. The root PARTUUID is the thing.
#
# Before the overlay has run once, there is no PARTUUID for a stick whose base
# install is not finished, so the name falls back to the device - and in that
# case there is no state to inherit anyway, because nothing has been written yet.
cmed_state_file() {
  local dev="$1" rootpart uuid name
  rootpart="$(cmed_root_part "$dev" 2>/dev/null || true)"
  uuid=""
  if [[ -n "$rootpart" ]]; then
    uuid="$(blkid -s PARTUUID -o value "$rootpart" 2>/dev/null || true)"
  fi
  if [[ -n "$uuid" ]]; then
    name="uuid-${uuid//-/}"
  else
    name="dev-$(basename "$dev")"
  fi
  printf '%s/state-%s\n' "$CMED_STATE_DIR" "$name"
}

# Is this state file about the stick we are looking at?
#
# A state file carries the stick's own PARTUUID once 00-preflight has run. If it
# names a different one, the file belongs to another stick that happened to get
# the same device name - reuse it and every "already done" step is a lie.
cmed_state_verify_target() {
  local dev="$1" saved now rootpart
  [[ -n "${CMED_STATE_FILE:-}" && -f "$CMED_STATE_FILE" ]] || return 0
  saved="$(state_get STICK_PARTUUID)"
  [[ -n "$saved" ]] || return 0
  rootpart="$(cmed_root_part "$dev" 2>/dev/null || true)"
  now=""
  [[ -n "$rootpart" ]] && now="$(blkid -s PARTUUID -o value "$rootpart" 2>/dev/null || true)"
  [[ -n "$now" ]] || return 0
  if [[ "$saved" != "$now" ]]; then
    cmed_warn "The saved progress belongs to a DIFFERENT stick."
    cmed_warn "  recorded: $saved"
    cmed_warn "  this one: $now"
    cmed_warn "  It is not reused: every step will be redone on this stick."
    state_del STEP_00-preflight STEP_01-rootfs STEP_02-pacman STEP_03-packages \
              STEP_04-skel STEP_05-kernel STEP_06-session STEP_07-console \
              STEP_08-verify STICK_PARTUUID KERNEL_A_DEV ROOT_DEV ROOT_FS
  fi
  return 0
}

state_get() {
  local key="$1" file="${CMED_STATE_FILE:-}"
  [[ -n "$file" && -f "$file" ]] || return 0
  awk -v k="$key" 'index($0, k "=") == 1 { v = substr($0, length(k) + 2) } END { if (v != "") print v }' "$file"
  # Absent keys are not an error for callers that check the output; say so
  # with an empty string and a success status rather than awk's exit code.
  return 0
}

state_set() {
  local key="$1" value="$2" file="${CMED_STATE_FILE:-}" tmp
  [[ -n "$file" ]] || return 0
  ((CMED_DRY_RUN)) && { printf '[dry-run] state %s=%s\n' "$key" "$value"; return 0; }
  mkdir -p "$(dirname "$file")"
  tmp="$file.tmp"
  mkdir -p "$(dirname "$file")"
  if [[ -f "$file" ]]; then
    awk -v k="$key" 'index($0, k "=") != 1' "$file" >"$tmp"
  else
    : >"$tmp"
  fi
  printf '%s=%s\n' "$key" "$value" >>"$tmp"
  mv -f "$tmp" "$file"
  chmod 600 "$file"
}

state_del() {
  local file="${CMED_STATE_FILE:-}" k tmp
  [[ -n "$file" && -f "$file" ]] || return 0
  ((CMED_DRY_RUN)) && return 0
  tmp="$file.tmp"
  cp -f "$file" "$tmp"
  for k in "$@"; do
    awk -v k="$k" 'index($0, k "=") != 1' "$tmp" >"$tmp.2" && mv -f "$tmp.2" "$tmp"
  done
  mv -f "$tmp" "$file"
  # Keep /tmp's permissions out of the state file: it never holds secrets, but
  # it names devices and paths and root-only is the right default.
  chmod 600 "$file"
}

state_init() {
  local dev="$1"
  CMED_STATE_FILE="$(cmed_state_file "$dev")"
  export CMED_STATE_FILE
  mkdir -p "$CMED_STATE_DIR"
  # Nothing downstream may act on a state file that describes a different stick.
  cmed_state_verify_target "$dev"
  # cmed_log writes progress to the log opened by the orchestrator; keep the
  # function usable when a step or a test calls it without one.
  command -v cmed_log >/dev/null 2>&1 || cmed_log() { printf '%s\n' "$*"; }
}

step_done() { [[ "$(state_get "STEP_$1")" == done ]]; }
step_mark() {
  state_set "STEP_$1" done
  cmed_log "  [step $1 recorded]"
}
