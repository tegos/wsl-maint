#!/usr/bin/env bash
# Usage table across all configured rules. Sourced, never executed directly.
set -uo pipefail

# audit_run RULES_FILE -- non-zero if the rules file could not be read.
audit_run() {
  local rules_file="$1"
  local path policy arg auto size freed prev delta_s diff total_size=0 total_freed=0 parsed

  # Read the file before printing a header. `done < <(rules_parse ...)` hid the
  # parser's exit status, so `audit --rules /typo` printed an empty table and
  # exited 0.
  parsed=$(rules_parse "$rules_file") || return 1

  printf '%-42s %-12s %8s %10s %10s %5s\n' \
    PATH POLICY SIZE "WOULD-FREE" "delta" AUTO
  printf '%.0s-' {1..92}; echo

  while IFS='|' read -r path policy arg auto; do
    [ -n "$path" ] || continue
    size=$(dir_bytes "$path")
    # A failed walk has already warned and leaves RULE_ESTIMATE at 0.
    rule_estimate "$path" "$policy" "$arg" || true
    freed="$RULE_ESTIMATE"
    prev=$(state_get "size.$path")
    if [ -n "$prev" ]; then
      diff=$(( size - prev ))
      # human() shells out to `numfmt --to=iec`, which reads a leading
      # "-<digit>" as an unrecognised option rather than a negative
      # number. Never hand it a negative value: format the magnitude and
      # attach the sign ourselves.
      if [ "$diff" -lt 0 ]; then
        delta_s="-$(human $(( -diff )))"
      else
        delta_s="+$(human "$diff")"
      fi
    else
      delta_s="-"
    fi
    state_set "size.$path" "$size"
    total_size=$(( total_size + size ))
    total_freed=$(( total_freed + freed ))
    printf '%-42s %-12s %8s %10s %10s %5s\n' \
      "${path/#$HOME/\~}" "$policy" "$(human "$size")" "$(human "$freed")" "$delta_s" "$auto"
  done <<< "$parsed"

  printf '%.0s-' {1..92}; echo
  printf '%-42s %-12s %8s %10s\n' TOTAL "" "$(human "$total_size")" "$(human "$total_freed")"
  echo
  audit_footer
}

# df_field PATH FIELD -- one `df -B1 --output` field of PATH in bytes, or
# non-zero when df fails or prints something that is not a number (no such
# mount, a stale 9p mount, no /mnt/c outside WSL).
df_field() {
  local out
  out=$(df -B1 --output="$2" "$1" 2>/dev/null | tail -n 1 | tr -d ' ') || return 1
  case "$out" in
    ''|*[!0-9]*) return 1 ;;
  esac
  echo "$out"
}

# audit_footer -- what the table cannot show: free space on C:, where the
# vhdx files live and what actually runs out, and the compact warning. A
# value that cannot be measured is shown as unknown and never warns.
audit_footer() {
  local c_mount="${MAINT_MNT_BASE:-/mnt}/c" c_free distro used avail slack
  if c_free=$(df_field "$c_mount" avail); then
    printf '%-12s %s\n' "C: free" "$(human "$c_free")"
  else
    c_free=""
    printf '%-12s %s\n' "C: free" "unknown (df cannot read $c_mount)"
  fi

  # The same disk and the same arithmetic as the vhdx line of `space`.
  distro=$(space_distro_name)
  used=$(df_field / used) || used=""
  if slack=$(space_distro_slack "$distro" "$used"); then
    printf '%-12s %s\n' "$distro slack" "up to ~$(human "$slack") (vhdx size - data; what maint.bat compact could return at most)"
  else
    slack=""
    printf '%-12s %s\n' "$distro slack" "unknown (vhdx not found, ambiguous, or not this distro's; see maint space)"
  fi
  if [ -n "$used" ] && avail=$(df_field / avail); then
    printf '%-12s %s\n' "inside" "$(human "$used") used, $(human "$avail") free in the distro"
  fi

  # No record and an unusable one both count as never run in the state
  # module; only the first is shown as such, the second has been warned
  # about and is no number of days.
  local last rc=0
  last=$(state_last_run clean) || rc=$?
  case "$rc" in
    0) echo "clean last ran $(( ($(date +%s) - last) / 86400 )) days ago" ;;
    1) echo "clean never ran" ;;
    *) echo "clean last ran: unknown (lastrun.clean in $(state_file) is unusable)" ;;
  esac

  if [ -n "$c_free" ] && [ "$CFG_COMPACT_WARN_FREE" -gt 0 ] \
     && [ "$c_free" -lt $(( CFG_COMPACT_WARN_FREE * 1073741824 )) ]; then
    log_warn "C: free $(human "$c_free") is below compact_warn_free (${CFG_COMPACT_WARN_FREE}G): run maint.bat compact from an admin prompt"
  fi
  if [ -n "$slack" ] && [ "$CFG_COMPACT_WARN_SLACK" -gt 0 ] \
     && [ "$slack" -gt $(( CFG_COMPACT_WARN_SLACK * 1073741824 )) ]; then
    log_warn "$distro slack $(human "$slack") is above compact_warn_slack (${CFG_COMPACT_WARN_SLACK}G): run maint.bat compact from an admin prompt"
  fi
}
