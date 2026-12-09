# Resumable state for the overlay: one KEY=value file per target stick, so an
# interrupted run picks up after the step it finished. Sourced, never executed.
#
# The state is deliberately small (the STICK_PARTUUID lets a later run check it
# is looking at the same stick) and never holds secrets: the Wi-Fi passphrase
# is not written here, the password hash is in the target's /etc/shadow.

CMED_STATE_DIR="${CMED_STATE_DIR:-/var/tmp/omarchy-cmed}"

cmed_state_file() {
  local dev="$1" name
  name="$(basename "$dev")"
  printf '%s/state-%s\n' "$CMED_STATE_DIR" "$name"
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
  # cmed_log writes progress to the log opened by the orchestrator; keep the
  # function usable when a step or a test calls it without one.
  command -v cmed_log >/dev/null 2>&1 || cmed_log() { printf '%s\n' "$*"; }
}

step_done() { [[ "$(state_get "STEP_$1")" == done ]]; }
step_mark() {
  state_set "STEP_$1" done
  cmed_log "  [step $1 recorded]"
}
