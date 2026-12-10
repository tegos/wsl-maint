#!/usr/bin/env bash
# The audit footer: C: free, distro slack, last clean and the compact warning,
# driven through the CLI with df and the vhdx lookup stubbed.
set -uo pipefail
cd "$(dirname "$0")"
. ./assert.sh

MAINT=../wsl/maint
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export STATE_FILE="$TMP/state" HOME="$TMP/home"
mkdir -p "$HOME" "$TMP/bin" "$TMP/mnt/c" "$TMP/cache/x"
head -c 2048 /dev/zero > "$TMP/cache/x/blob"
printf '%s purge - yes\n' "$TMP/cache" > "$TMP/rules.conf"

# df stub: answers from files, never execs the real df. `df ... /` is the
# distro's own disk, `df ... <mnt>/c` the Windows C: drive; each file holds
# "used avail" in bytes. An empty file or a non-zero rc file makes it fail
# like a missing mount.
cat > "$TMP/bin/df" <<SHIM
#!/usr/bin/env bash
last="\${!#}" field=""
for a in "\$@"; do
  case "\$a" in --output=*) field="\${a#--output=}" ;; esac
done
case "\$last" in
  /) f=root ;;
  "$TMP/mnt/c") f=c ;;
  *) echo "df: \$last: No such file or directory" >&2; exit 1 ;;
esac
rc=\$(cat "$TMP/df.\$f.rc" 2>/dev/null || echo 0)
[ "\$rc" = 0 ] || exit "\$rc"
# Header line plus one data line, as df -B1 --output=FIELD prints.
echo "\$field"
case "\$field" in
  used) awk '{print \$1}' "$TMP/df.\$f" ;;
  avail) awk '{print \$2}' "$TMP/df.\$f" ;;
  *) echo "df stub: unexpected --output=\$field" >&2; exit 9 ;;
esac
SHIM
chmod +x "$TMP/bin/df"
export PATH="$TMP/bin:$PATH"
# Must be the stub, never the real df.
assert_eq "$TMP/bin/df" "$(command -v df)" "df resolves to the stub"

G=1073741824
# root: used avail (bytes); c: avail (bytes)
echo "$(( 10 * G )) $(( 900 * G ))" > "$TMP/df.root"
echo "0 $(( 40 * G ))" > "$TMP/df.c"

# The vhdx lookup: no registry, the glob points at a temp file. The file is
# sparse: its size is what counts, not the blocks it holds.
export SPACE_REG=no-such-reg.exe WSL_DISTRO_NAME=Ubuntu MAINT_MNT_BASE="$TMP/mnt"
export SPACE_DISTRO_VHDX_GLOB="$TMP/vhdx/*.vhdx"
mkdir -p "$TMP/vhdx"
truncate -s $(( 15 * G )) "$TMP/vhdx/ext4.vhdx"

: > "$TMP/empty.conf"
export WSL_MAINT_CONFIG="$TMP/empty.conf"

audit() { "$MAINT" audit --rules "$TMP/rules.conf" "$@" 2>&1; }

# --- C: free ---
rc=0; out=$(audit) || rc=$?
assert_eq "0" "$rc" "audit exits 0"
assert_contains "$out" "C: free" "footer shows C: free"
assert_contains "$out" "40.0G" "C: free comes from df on the C: mount"
assert_fails "printf '%s' \"\$out\" | grep -q 'run maint.bat compact'" "40G free, 5G slack: no compact warning"

echo "0 $(( 2 * G ))" > "$TMP/df.c"
out=$(audit)
assert_contains "$out" "run maint.bat compact" "C: free below the default 15G warns"
assert_contains "$out" "compact_warn_free" "the warning names the key that set the limit"

# df cannot read C: (no /mnt/c, a failed mount): unknown, table intact, no
# warning on a guess.
for bad in rc empty; do
  if [ "$bad" = rc ]; then echo 1 > "$TMP/df.c.rc"; else : > "$TMP/df.c"; fi
  rc=0; out=$(audit) || rc=$?
  assert_eq "0" "$rc" "unreadable C: ($bad): audit still exits 0"
  assert_contains "$out" "TOTAL" "unreadable C: ($bad): the table is still printed"
  assert_ok "printf '%s' \"\$out\" | grep -q '^C: free.*unknown'" "unreadable C: ($bad) shows as unknown"
  assert_fails "printf '%s' \"\$out\" | grep -q 'run maint.bat compact'" "unreadable C: ($bad): no compact warning"
  rm -f "$TMP/df.c.rc"; echo "0 $(( 40 * G ))" > "$TMP/df.c"
done

# --- slack: vhdx file size minus data used inside, same as `space` ---
out=$(audit)
assert_ok "printf '%s' \"\$out\" | grep -q '^Ubuntu slack.*5.0G'" "slack = 15G vhdx - 10G used, labelled with the distro"
truncate -s $(( 40 * G )) "$TMP/vhdx/ext4.vhdx"
out=$(audit)
assert_ok "printf '%s' \"\$out\" | grep -q '^Ubuntu slack.*30.0G'" "slack follows the vhdx size"
assert_contains "$out" "run maint.bat compact" "slack above the default 20G warns"
assert_contains "$out" "compact_warn_slack" "the slack warning names its key"

# Slack unknown: no vhdx, two candidate disks, used unknown (another
# distro's disk), df / failing. Each shows unknown and does not warn.
slack_unknown() {
  rc=0; out=$(audit) || rc=$?
  assert_eq "0" "$rc" "$1: audit exits 0"
  assert_contains "$out" "TOTAL" "$1: the table is still printed"
  assert_ok "printf '%s' \"\$out\" | grep -q '^Ubuntu slack.*unknown'" "$1: slack shows as unknown"
  assert_fails "printf '%s' \"\$out\" | grep -q 'run maint.bat compact'" "$1: no compact warning"
}
mv "$TMP/vhdx" "$TMP/vhdx.off"
slack_unknown "vhdx not found"
mv "$TMP/vhdx.off" "$TMP/vhdx"
truncate -s $(( 40 * G )) "$TMP/vhdx/other.vhdx"
slack_unknown "two candidate disks"
rm "$TMP/vhdx/other.vhdx"
printf 'distro = Ubuntu\n' > "$TMP/ubuntu.conf"
WSL_DISTRO_NAME=Debian WSL_MAINT_CONFIG="$TMP/ubuntu.conf" slack_unknown "another distro's disk"
echo 1 > "$TMP/df.root.rc"
slack_unknown "df / failing"
rm -f "$TMP/df.root.rc"
# Back to a quiet box for the sections below: 40G free, 5G slack.
truncate -s $(( 15 * G )) "$TMP/vhdx/ext4.vhdx"

# --- clean last ran, from lastrun.clean through the state module ---
rm -f "$STATE_FILE"
out=$(audit)
assert_ok "printf '%s' \"\$out\" | grep -q '^clean never ran'" "no record: clean never ran, not 0 days"
printf 'lastrun.clean=%s\n' "$(( $(date +%s) - 3 * 86400 - 60 ))" > "$STATE_FILE"
out=$(audit)
assert_ok "printf '%s' \"\$out\" | grep -q '^clean last ran 3 days ago'" "a record 3 days old"
printf 'lastrun.clean=%s\n' "$(( $(date +%s) - 86400 - 60 ))" > "$STATE_FILE"
out=$(audit)
assert_ok "printf '%s' \"\$out\" | grep -q '^clean last ran 1 day ago'" "a record 1 day old is 1 day, not 1 days"
printf 'lastrun.clean=%s\n' "$(( $(date +%s) - 60 ))" > "$STATE_FILE"
out=$(audit)
assert_ok "printf '%s' \"\$out\" | grep -q '^clean last ran 0 days ago'" "a record from today"
# The state module's own handling: a leading zero is decimal, not octal.
printf 'lastrun.clean=0%s\n' "$(( $(date +%s) - 3 * 86400 - 60 ))" > "$STATE_FILE"
out=$(audit)
assert_ok "printf '%s' \"\$out\" | grep -q '^clean last ran 3 days ago'" "a leading-zero record reads as decimal"
# Unusable records (not a number, in the future, overflowing): warned about
# by the state module, shown as unknown, never as a number of days.
for bad in abc "$(( $(date +%s) + 86400 ))" 99999999999999999999; do
  printf 'lastrun.clean=%s\n' "$bad" > "$STATE_FILE"
  rc=0; out=$(audit) || rc=$?
  assert_eq "0" "$rc" "unusable lastrun.clean '$bad': audit exits 0"
  assert_ok "printf '%s' \"\$out\" | grep -q '^clean last ran: unknown'" "unusable lastrun.clean '$bad' shows as unknown"
  assert_contains "$out" "[warn] $STATE_FILE: lastrun.clean" "unusable lastrun.clean '$bad' is warned about"
done
rm -f "$STATE_FILE"

# --- the limits come from maint.conf; 0 turns a warning off ---
# Box: 40G free on C:, 5G slack.
printf 'compact_warn_free = 50\n' > "$TMP/limits.conf"
out=$(audit --config "$TMP/limits.conf")
assert_contains "$out" "below compact_warn_free (50G)" "compact_warn_free = 50 warns at 40G free"
printf 'compact_warn_slack = 4\n' > "$TMP/limits.conf"
out=$(audit --config "$TMP/limits.conf")
assert_contains "$out" "above compact_warn_slack (4G)" "compact_warn_slack = 4 warns at 5G slack"
echo "0 $(( 1 * G ))" > "$TMP/df.c"
truncate -s $(( 90 * G )) "$TMP/vhdx/ext4.vhdx"
printf 'compact_warn_free = 0\ncompact_warn_slack = 0\n' > "$TMP/limits.conf"
out=$(audit --config "$TMP/limits.conf")
assert_fails "printf '%s' \"\$out\" | grep -q 'run maint.bat compact'" "0 turns both warnings off (1G free, 80G slack)"
printf 'compact_warn_free =\ncompact_warn_slack =\n' > "$TMP/limits.conf"
out=$(audit --config "$TMP/limits.conf")
assert_contains "$out" "below compact_warn_free (15G)" "an empty compact_warn_free means the default"
assert_contains "$out" "above compact_warn_slack (20G)" "an empty compact_warn_slack means the default"

# --- a failed scan: `?`, left out of TOTAL, non-zero exit like clean ---
# A purge root the walk cannot read fails its rule; the readable rule still
# counts. Root reads everything, so the fixture means nothing there.
if [ "$(id -u)" -ne 0 ]; then
  mkdir -p "$TMP/locked/y"
  head -c 4096 /dev/zero > "$TMP/locked/y/blob"
  printf '%s purge - yes\n%s purge - yes\n' "$TMP/cache" "$TMP/locked" > "$TMP/fail.rules"
  chmod 000 "$TMP/locked"
  rc=0; out=$("$MAINT" audit --rules "$TMP/fail.rules" 2>&1) || rc=$?
  chmod 755 "$TMP/locked"
  assert_eq "1" "$rc" "a failed scan makes audit exit 1, as clean does"
  row=$(printf '%s\n' "$out" | grep "^$TMP/locked ")
  assert_eq "?" "$(printf '%s' "$row" | awk '{print $4}')" "the failed rule's WOULD-FREE is ?, not 0"
  good=$(printf '%s\n' "$out" | grep "^$TMP/cache " | awk '{print $4}')
  total=$(printf '%s\n' "$out" | grep '^TOTAL' | awk '{print $NF}')
  assert_eq "$good" "$total" "TOTAL WOULD-FREE leaves the failed rule out"
  assert_ok "printf '%s' \"\$out\" | grep -q '^TOTAL (partial)'" "TOTAL is marked partial"
  assert_contains "$out" "excludes 1 rule(s) not scanned" "the partial TOTAL says what it leaves out"
  assert_contains "$out" "C: free" "the footer still prints after a failed scan"
  rc=0; out=$(audit) || rc=$?
  assert_eq "0" "$rc" "every rule scanned: audit exits 0"
  assert_fails "printf '%s' \"\$out\" | grep -q 'partial'" "every rule scanned: TOTAL is not partial"
fi

# --- --no-record leaves the saved sizes alone ---
rm -f "$STATE_FILE"
rc=0; out=$(audit --no-record) || rc=$?
assert_eq "0" "$rc" "audit --no-record is accepted and exits 0"
assert_contains "$out" "TOTAL" "audit --no-record still prints the table"
assert_fails "grep -q '^size\.' \"$STATE_FILE\" 2>/dev/null" "audit --no-record writes no size.* baseline"
audit >/dev/null
before=$(grep "^size\.$TMP/cache=" "$STATE_FILE")
assert_ok "[ -n \"\$before\" ]" "plain audit records size.*"
head -c 65536 /dev/urandom > "$TMP/cache/x/grow"
audit --no-record >/dev/null
assert_eq "$before" "$(grep "^size\.$TMP/cache=" "$STATE_FILE")" "audit --no-record keeps the old baseline"
out=$(audit)
assert_fails "printf '%s\n' \"\$out\" | grep \"^$TMP/cache \" | grep -q ' +0 '" "the next plain audit still shows the growth as delta"
rm -f "$TMP/cache/x/grow" "$STATE_FILE"
help=$("$MAINT" help)
assert_contains "$help" "--no-record" "help documents --no-record"
assert_contains "$help" "records" "help says plain audit records sizes"

echo RESULT $ASSERT_PASS $ASSERT_FAIL
