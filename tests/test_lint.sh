#!/usr/bin/env bash
# Static checks over the source tree, run with the bash half so the pre-commit
# hook covers them:
#  1. shellcheck at severity error over every shell file the repo ships.
#  2. Windows-side code calls a native exe by full path, never by a bare name
#     that PATH resolves. maint.ps1 runs elevated, so whatever PATH finds first
#     runs as admin (REVIEW.md, "Native calls").
set -uo pipefail
cd "$(dirname "$0")" || exit 1
. ./assert.sh

top=$(cd .. && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# --- 1. shellcheck ----------------------------------------------------------
# Severity error only: the warning level is mostly SC2034 across sourced libs
# (a variable set in config.sh and read in another file), noise until the
# libs are checked together with -x.
if command -v shellcheck >/dev/null 2>&1; then
  files=("$top/wsl/maint" "$top"/wsl/lib/*.sh "$top"/tools/*.sh "$top"/tests/*.sh "$top/.githooks/pre-commit")
  out=$(shellcheck -S error -f gcc "${files[@]}" 2>&1)
  assert_eq "0 " "$? $out" "shellcheck -S error is clean"
  # Negative control: the same call must fail on a planted syntax error.
  printf '#!/usr/bin/env bash\nx=$(\n' > "$tmp/broken.sh"
  assert_fails 'shellcheck -S error "$tmp/broken.sh" >/dev/null 2>&1' "shellcheck -S error flags a planted error"
elif [ -n "${CI:-}" ]; then
  # A check that did not run must not read as green under CI.
  assert_fails true "shellcheck installed under CI"
else
  echo "  SKIP shellcheck not installed"
fi

# --- 2. native exe by full path ---------------------------------------------
# A bare native call is a command word that is either `<name>.exe` or one of
# the inbox tools below without `.exe`, in one of three positions:
#   - after the call operator:      & dism.exe /x    & 'reg' query
#   - first word of a statement:    dism /x    $r = (powercfg /a)    {cmd /c x}
#   - the program of Start-Process: Start-Process -FilePath 'dism.exe'
# Whole-line comments are skipped; a quoted string is not a command word, so
# "dism.exe not found" in a message does not count.
#
# Allowlisted, per call (not per line): wsl.exe. It is the test seam:
# tests/win/FakeExe.ps1 compiles a fake wsl.exe and puts its dir first on
# PATH. The real one is either %ProgramFiles%\WSL\wsl.exe or the System32
# launcher that hands off to it (win/Defender.ps1), and Windows builds PATH
# machine-first, so System32 wins unless a machine PATH entry is user-writable.
# Decided 2026-12-14: it stays bare. Hijacking it needs a user-writable machine
# PATH entry, which is already an admin-level compromise, while pinning it
# would mean picking between two real paths and repointing every native test.
tools='dism|powercfg|reg|cmd|schtasks|vssadmin|icacls|takeown|cleanmgr|diskpart|msiexec|netsh|bcdedit|wevtutil|robocopy|fsutil|cipher|powershell|pwsh|wsl'
name="([A-Za-z0-9_-]+\\.exe|($tools))"
end="([^A-Za-z0-9_.:\\\\-]|\$)"
call_re="&[[:space:]]*['\"]?${name}['\"]?${end}"
stmt_re="(^|[=(|;{])[[:space:]]*${name}([[:space:]]|[;)|}]|\$)"
proc_re="Start-Process[[:space:]]+(-FilePath[[:space:]]+)?['\"]?${name}['\"]?${end}"

# Prints file:line:match for every bare call outside the allowlist.
bare_native_calls() {
  local f
  for f in "$@"; do
    sed 's/^[[:space:]]*#.*//' "$f" \
      | grep --label="$f" -HnoiE "$call_re|$stmt_re|$proc_re" \
      | grep -viE ":[0-9]+:.*['\" &(=|;{]wsl(\\.exe)?['\"]?([^A-Za-z0-9_.-]|\$)|:[0-9]+:[[:space:]]*wsl(\\.exe)?([^A-Za-z0-9_.-]|\$)"
  done
}

ps_files=("$top/maint.ps1" "$top"/win/*.ps1)
assert_eq "" "$(bare_native_calls "${ps_files[@]}")" "no bare native exe call in maint.ps1 or win/*.ps1"

# Negative control: every form above is flagged, one per line, and a bare
# call sharing a line with the allowlisted wsl.exe is still caught.
cat > "$tmp/bad.ps1" <<'EOF'
& dism.exe /Online
$x = & 'powercfg.exe' /a
& "reg.exe" query HKLM
& powercfg /a
dism.exe /Online
dism /Online
$r = (& dism.exe)
if (1) {& dism.exe}
& dism.exe;
& "dism.exe"|Out-Null
Start-Process -FilePath 'dism.exe' -Wait
Start-Process cmd -ArgumentList '/c'
& wsl.exe -l; & dism.exe /Online
    $out = schtasks /Query
EOF
cat > "$tmp/good.ps1" <<'EOF'
# & dism.exe /Online is how not to do it
    # dism /Online in an indented comment
& $script:DismExe /Online
& wsl.exe -l
$o = & wsl.exe @args 2>&1
throw "dism.exe not found at $p"
Write-MaintLog -Message 'DRY would run dism /StartComponentCleanup'
$p = Join-Path $sys 'dism.exe'
& Get-Thing -Name x
Start-Process -FilePath $exe -Wait
EOF
assert_eq "14" "$(bare_native_calls "$tmp/bad.ps1" | cut -d: -f2 | sort -u | wc -l | tr -d ' ')" "each planted bare call line is flagged"
assert_eq "" "$(bare_native_calls "$tmp/good.ps1")" "comments, strings, full paths and the allowlist pass"

echo "RESULT $ASSERT_PASS $ASSERT_FAIL"
