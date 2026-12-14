#!/usr/bin/env bash
# Static checks over the source tree, run with the bash half so the pre-commit
# hook covers them:
#  1. shellcheck at severity error over every shell file the repo ships.
#  2. Windows-side code calls a native exe by full path, never a bare
#     `& name.exe` that PATH resolves. maint.ps1 runs elevated, so whatever
#     PATH finds first runs as admin (CODING_STANDARDS.md, "Native calls").
set -uo pipefail
cd "$(dirname "$0")" || exit 1
. ./assert.sh

top=$(cd .. && pwd)

# --- 1. shellcheck ----------------------------------------------------------
# Severity error only: the warning level is mostly SC2034 across sourced libs
# (a variable set in config.sh and read in another file), noise until the
# libs are checked together with -x.
if command -v shellcheck >/dev/null 2>&1; then
  files=("$top/wsl/maint" "$top"/wsl/lib/*.sh "$top"/tools/*.sh "$top"/tests/*.sh "$top/.githooks/pre-commit")
  out=$(shellcheck -S error -f gcc "${files[@]}" 2>&1)
  assert_eq "0 " "$? $out" "shellcheck -S error is clean"
elif [ -n "${CI:-}" ]; then
  # A check that did not run must not read as green under CI.
  assert_eq "shellcheck" "missing" "shellcheck installed under CI"
else
  echo "  SKIP shellcheck not installed"
fi

# --- 2. native exe by full path ---------------------------------------------
# Prints file:line for every `& name.exe` / `& 'name.exe'` / `& "name.exe"`
# call in code (comment lines skipped) whose name is not allowlisted.
#
# Allowlist, each with its reason:
#   wsl.exe  the test seam: tests/win/FakeExe.ps1 compiles a fake wsl.exe and
#            puts its dir first on PATH, and the System32 inbox wsl.exe is a
#            launcher that hands off to %ProgramFiles%\WSL. Whether to pin it
#            is open: .scratch/review-standards/issues/01-wsl-exe-full-path.md
bare_native_calls() {
  grep -HnE "&[[:space:]]*['\"]?[A-Za-z0-9_.-]+\.exe['\"]?([[:space:]]|$)" "$@" \
    | grep -vE "^[^:]*:[0-9]+:[[:space:]]*#" \
    | grep -vE "&[[:space:]]*['\"]?wsl\.exe\b"
}

ps_files=("$top/maint.ps1" "$top"/win/*.ps1)
assert_eq "" "$(bare_native_calls "${ps_files[@]}")" "no bare native exe call in maint.ps1 or win/*.ps1"

# Negative control: the check must flag a planted bare call, in each quoting
# form, and stay quiet on a comment and on the allowlisted name.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/bad.ps1" <<'EOF'
& dism.exe /Online
$x = & 'powercfg.exe' /a
& "reg.exe" query HKLM
EOF
cat > "$tmp/good.ps1" <<'EOF'
# & dism.exe /Online is how not to do it
& $script:DismExe /Online
& wsl.exe -l
EOF
assert_eq "3" "$(bare_native_calls "$tmp/bad.ps1" | wc -l | tr -d ' ')" "planted bare calls are flagged"
assert_eq "" "$(bare_native_calls "$tmp/good.ps1")" "comment, variable path and allowlist pass"

echo "RESULT $ASSERT_PASS $ASSERT_FAIL"
