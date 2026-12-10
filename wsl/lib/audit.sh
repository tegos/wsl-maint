#!/usr/bin/env bash
# Usage table across all configured rules. Sourced, never executed directly.
set -uo pipefail

# audit_run RULES_FILE [--no-record] -- non-zero if the rules file could not
# be read or any rule's scan failed. Records each rule's size as the next
# delta baseline, except for a rule whose scan failed; --no-record leaves the
# saved size.* baselines untouched.
audit_run() {
  local rules_file="$1" record=1
  [ "${2:-}" != "--no-record" ] || record=0
  local path policy arg auto size freed freed_s prev delta_s diff total_size=0 total_freed=0 parsed
  local failures=0 total_label=TOTAL scanned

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
    # A failed walk has already warned. Its RULE_ESTIMATE of 0 is unknown, not
    # "nothing to free": shown as ?, left out of TOTAL, and counted for the
    # exit status, as clean counts a failed rule.
    if rule_estimate "$path" "$policy" "$arg"; then
      scanned=1
      freed="$RULE_ESTIMATE"
      freed_s=$(human "$freed")
    else
      scanned=0
      freed=0
      freed_s="?"
      failures=$((failures + 1))
    fi
    prev=$(state_get "size.$path")
    # A failed scan's size is a partial walk: no delta against the baseline.
    if [ "$scanned" -eq 0 ]; then
      delta_s="?"
    elif [ -n "$prev" ]; then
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
    # A failed scan's size is a partial walk: keep the previous baseline.
    if [ "$record" -eq 1 ] && [ "$scanned" -eq 1 ]; then
      state_set "size.$path" "$size"
    fi
    # Nor in TOTAL SIZE, which the label already marks partial.
    [ "$scanned" -eq 0 ] || total_size=$(( total_size + size ))
    total_freed=$(( total_freed + freed ))
    printf '%-42s %-12s %8s %10s %10s %5s\n' \
      "${path/#$HOME/\~}" "$policy" "$(human "$size")" "$freed_s" "$delta_s" "$auto"
  done <<< "$parsed"

  printf '%.0s-' {1..92}; echo
  [ "$failures" -eq 0 ] || total_label="TOTAL (partial)"
  printf '%-42s %-12s %8s %10s\n' "$total_label" "" "$(human "$total_size")" "$(human "$total_freed")"
  if [ "$failures" -gt 0 ]; then
    echo "WOULD-FREE excludes $failures rule(s) not scanned (? above)"
  fi
  echo
  audit_tmp
  audit_footer

  # After the footer, so a failed scan never hides C: free or the compact
  # warning; non-zero so a script or maint.ps1 sees it, like clean.
  if [ "$failures" -gt 0 ]; then
    log_err "$failures rule(s) could not be scanned"
    return 1
  fi
}

# audit_tmp -- the user's own biggest top-level entries in /tmp, by disk usage.
# Read-only: no rule covers /tmp, so live sockets and session dirs
# (claude-1000, tmux-1000) are never at risk, yet a pile of venvs is visible.
# An entry on another filesystem (a mount point such as .X11-unix) is skipped,
# and du -x never crosses into one further down. MAINT_TMP_ROOT is a test
# seam, independent of TMPDIR.
AUDIT_TMP_TOP=5
audit_tmp() {
  local root="${MAINT_TMP_ROOT:-/tmp}" dev rows b p
  echo "== biggest of yours in $root (top $AUDIT_TMP_TOP; read-only, no rule cleans here)"
  if ! dev=$(stat -c %d -- "$root" 2>/dev/null); then
    echo "  unknown (cannot read $root)"
    echo
    return 0
  fi
  # Only find's status counts: head closing early SIGPIPEs sort, which is
  # harmless. A root find cannot list is unknown, not "nothing of yours". An
  # entry that vanishes mid-walk is simply not listed (-ignore_readdir_race).
  if ! rows=$(find "$root" -ignore_readdir_race -mindepth 1 -maxdepth 1 -user "$(id -u)" -print0 2>/dev/null \
    | while IFS= read -r -d '' p; do
        [ "$(stat -c %d -- "$p" 2>/dev/null)" = "$dev" ] || continue
        printf '%s\t%s\n' "$(dir_bytes "$p")" "$p"
      done | sort -rn | head -n "$AUDIT_TMP_TOP"
      [ "${PIPESTATUS[0]}" -eq 0 ]); then
    echo "  unknown (cannot list $root)"
  elif [ -z "$rows" ]; then
    echo "  nothing of yours"
  else
    while IFS=$'\t' read -r b p; do
      printf '%9s  %s\n' "$(human "$b")" "$p"
    done <<< "$rows"
  fi
  echo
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
  local c_mount="${MAINT_MNT_BASE:-/mnt}/c" c_free c_dev root_dev distro used avail slack
  # An unmounted C: is an empty dir on the distro's own disk, where df would
  # report the distro's free space as C:. Same device check as audit_tmp;
  # MAINT_ROOTFS is a test seam for /.
  c_dev=$(stat -c %d -- "$c_mount" 2>/dev/null) || c_dev=""
  root_dev=$(stat -c %d -- "${MAINT_ROOTFS:-/}" 2>/dev/null) || root_dev=""
  if [ -n "$c_dev" ] && [ "$c_dev" = "$root_dev" ]; then
    c_free=""
    printf '%-12s %s\n' "C: free" "unknown ($c_mount is not mounted)"
  elif c_free=$(df_field "$c_mount" avail); then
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
    0)
      local days=$(( ($(date +%s) - last) / 86400 ))
      if [ "$days" -eq 1 ]; then
        echo "clean last ran 1 day ago"
      else
        echo "clean last ran $days days ago"
      fi
      ;;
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
