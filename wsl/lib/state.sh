#!/usr/bin/env bash
# Persistent key/value state. Sourced, never executed directly.
set -uo pipefail

state_file() {
  echo "${STATE_FILE:-$REPO_ROOT/logs/.state}"
}

state_get() {
  local key="$1" f
  f=$(state_file)
  [ -f "$f" ] || { echo ""; return 0; }
  awk -F= -v k="$key" '$1 == k {sub(/^[^=]*=/, ""); v=$0} END{print v}' "$f"
}

state_set() {
  local key="$1" value="$2" f tmp
  f=$(state_file)
  mkdir -p "$(dirname "$f")"
  touch "$f"
  tmp=$(mktemp)
  # Filter by exact key (field before the first '='), not by a grep
  # regex built from the key -- keys are derived from filesystem paths,
  # which routinely contain regex metacharacters (e.g. version dirs
  # like "91.0.4472.101"), so a regex-based match risks false positives.
  awk -F= -v k="$key" '$1 != k' "$f" > "$tmp" 2>/dev/null || true
  echo "${key}=${value}" >> "$tmp"
  mv "$tmp" "$f"
}

state_mark_run() {
  state_set "lastrun.$1" "$(date +%s)"
}

# state_last_run NAME -- epoch seconds of NAME's last recorded run, in base
# 10. Returns 1 when there is no record, 2 (after a warning) when the record
# is unusable. state_is_stale treats both as never run; audit shows 1 as
# "never ran" and 2 as "unknown".
state_last_run() {
  local name="$1" last now
  last=$(state_get "lastrun.$name")
  [ -n "$last" ] || return 1
  # A hand-edited or truncated value would otherwise abort under set -u on
  # every run; report it unusable (2), and --if-stale runs, which rewrites it.
  case "$last" in
    *[!0-9]*)
      echo "[warn] $(state_file): lastrun.$name is not a timestamp ($last), ignored" >&2
      return 2 ;;
  esac
  # Base 10 explicitly: a leading zero ("08") would otherwise read as octal
  # and abort with "value too great for base". Strip the zeros first so the
  # length check below sees the real magnitude.
  last=${last#"${last%%[!0]*}"}
  last=${last:-0}
  now=$(date +%s)
  # More than 18 digits wraps 64-bit arithmetic; a future value never ages.
  # Either one would make --if-stale skip forever, so report it unusable too.
  if [ ${#last} -gt 18 ] || [ $(( 10#$last )) -gt "$now" ]; then
    echo "[warn] $(state_file): lastrun.$name is in the future ($last), ignored" >&2
    return 2
  fi
  echo $(( 10#$last ))
}

# state_is_stale NAME DAYS -> 0 when older than DAYS or never run
state_is_stale() {
  local name="$1" days="$2" last
  last=$(state_last_run "$name") || return 0
  [ $(( $(date +%s) - last )) -ge $(( days * 86400 )) ]
}
