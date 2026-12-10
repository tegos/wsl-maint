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
# The fixture C: lives under $TMP, on the same filesystem as / here. The
# footer reads a C: dir on the root filesystem as not mounted; MAINT_ROOTFS
# stands in for / and /proc is never the fixture's filesystem.
export MAINT_ROOTFS=/proc
mkdir -p "$TMP/vhdx"
truncate -s $(( 15 * G )) "$TMP/vhdx/ext4.vhdx"

: > "$TMP/empty.conf"
export WSL_MAINT_CONFIG="$TMP/empty.conf"
# The /tmp listing reads a fixture, never the real /tmp.
mkdir -p "$TMP/tmp"
export MAINT_TMP_ROOT="$TMP/tmp"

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
# C: not mounted: the empty mount dir sits on the distro's own disk, where df
# would answer with the distro's free space and call it C:.
echo "0 $(( 2 * G ))" > "$TMP/df.c"
rc=0; out=$(MAINT_ROOTFS="$TMP" audit) || rc=$?
assert_eq "0" "$rc" "C: not mounted: audit exits 0"
assert_ok "printf '%s' \"\$out\" | grep -q '^C: free.*unknown'" "C: not mounted shows as unknown"
assert_fails "printf '%s' \"\$out\" | grep -q '2.0G'" "C: not mounted: the root disk's free space is not shown as C:"
assert_fails "printf '%s' \"\$out\" | grep -q 'run maint.bat compact'" "C: not mounted: no compact warning"
echo "0 $(( 40 * G ))" > "$TMP/df.c"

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
  # The state module's warning is shared with --if-stale; it must not claim a
  # treatment the audit does not apply.
  assert_fails "printf '%s' \"\$out\" | grep -q 'treating as stale'" "unusable lastrun.clean '$bad': the warning does not say stale"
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
  # A readable run first records the locked rule's baseline.
  "$MAINT" audit --rules "$TMP/fail.rules" >/dev/null 2>&1
  before=$(grep "^size\.$TMP/locked=" "$STATE_FILE")
  chmod 000 "$TMP/locked"
  rc=0; out=$("$MAINT" audit --rules "$TMP/fail.rules" 2>&1) || rc=$?
  chmod 755 "$TMP/locked"
  assert_ok "[ -n \"\$before\" ]" "a readable audit records the locked rule's size"
  assert_eq "$before" "$(grep "^size\.$TMP/locked=" "$STATE_FILE")" "a failed scan keeps the rule's previous size baseline"
  assert_eq "1" "$rc" "a failed scan makes audit exit 1, as clean does"
  row=$(printf '%s\n' "$out" | grep "^$TMP/locked ")
  assert_eq "?" "$(printf '%s' "$row" | awk '{print $4}')" "the failed rule's WOULD-FREE is ?, not 0"
  assert_eq "?" "$(printf '%s' "$row" | awk '{print $5}')" "the failed rule's delta is ?, not a partial walk against the baseline"
  good=$(printf '%s\n' "$out" | grep "^$TMP/cache " | awk '{print $4}')
  total=$(printf '%s\n' "$out" | grep '^TOTAL' | awk '{print $NF}')
  assert_eq "$good" "$total" "TOTAL WOULD-FREE leaves the failed rule out"
  good_size=$(printf '%s\n' "$out" | grep "^$TMP/cache " | awk '{print $3}')
  total_size=$(printf '%s\n' "$out" | grep '^TOTAL' | awk '{print $(NF-1)}')
  assert_eq "$good_size" "$total_size" "TOTAL SIZE leaves the failed rule out"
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

# --- the biggest of the user's own /tmp entries: listed, never deleted ---
# Seven entries, each a different size on disk; only the top 5 are shown,
# biggest first, sized like every other size here (disk usage).
K=$(( 64 * 1024 ))
fill_target "$TMP/tmp/venv-a" $(( 8 * K ))
fill_target "$TMP/tmp/venv-b" $(( 7 * K ))
fill_target "$TMP/tmp/.hidden-c" $(( 6 * K ))
fill_target "$TMP/tmp/d" $(( 5 * K ))
fill_target "$TMP/tmp/e" $(( 4 * K ))
fill_target "$TMP/tmp/small-f" $(( 2 * K ))
head -c 4096 /dev/zero > "$TMP/tmp/small-g.log"
# Apparent 1G, no blocks: by apparent size it would top the list.
truncate -s "$G" "$TMP/tmp/sparse.img"
before=$(cd "$TMP/tmp" && find . | sort)
rc=0; out=$(audit) || rc=$?
assert_eq "0" "$rc" "audit with a /tmp listing exits 0"
sect=$(printf '%s\n' "$out" | sed -n '/^== biggest of yours in /,/^$/p')
assert_contains "$sect" "== biggest of yours in $TMP/tmp" "the section names the /tmp root it read"
rows=$(printf '%s\n' "$sect" | grep -c "  $TMP/tmp/")
assert_eq "5" "$rows" "the listing is capped at 5 entries"
assert_eq "$TMP/tmp/venv-a" "$(printf '%s\n' "$sect" | grep "  $TMP/tmp/" | head -n 1 | awk '{print $2}')" "biggest entry first"
assert_ok "printf '%s\n' \"\$sect\" | grep -q '^ *512.0K  $TMP/tmp/venv-a\$'" "sizes are disk usage (8 x 64K = 512.0K)"
assert_ok "printf '%s\n' \"\$sect\" | grep -q '  $TMP/tmp/.hidden-c\$'" "dot entries count"
assert_fails "printf '%s\n' \"\$sect\" | grep -q 'sparse.img'" "a sparse file is ranked by its blocks, not its length"
assert_fails "printf '%s\n' \"\$sect\" | grep -q 'small-'" "entries past the top 5 are left out"
assert_eq "$before" "$(cd "$TMP/tmp" && find . | sort)" "audit deletes nothing in /tmp"
rm -f "$TMP/tmp/sparse.img"

# Another user's entry (root only: chown needs it) is not the user's to see.
if [ "$(id -u)" -eq 0 ]; then
  fill_target "$TMP/tmp/theirs" $(( 32 * K ))
  chown 65534 "$TMP/tmp/theirs"
  out=$(audit)
  assert_fails "printf '%s\n' \"\$out\" | grep -q '  $TMP/tmp/theirs\$'" "an entry owned by someone else is not listed"
  rm -rf "$TMP/tmp/theirs"
fi

mkdir -p "$TMP/tmp-empty"
out=$(MAINT_TMP_ROOT="$TMP/tmp-empty" audit)
assert_contains "$out" "nothing of yours" "an empty /tmp says so"
rc=0; out=$(MAINT_TMP_ROOT="$TMP/no-such-tmp" audit) || rc=$?
assert_eq "0" "$rc" "an unreadable /tmp root does not fail audit"
assert_contains "$out" "C: free" "an unreadable /tmp root still prints the footer"
# A root it can stat but not list: find fails. That is unknown, not "nothing
# of yours". Root reads everything, so the fixture means nothing there.
if [ "$(id -u)" -ne 0 ]; then
  mkdir -p "$TMP/tmp-locked"
  fill_target "$TMP/tmp-locked/venv" $(( 8 * K ))
  chmod 000 "$TMP/tmp-locked"
  rc=0; out=$(MAINT_TMP_ROOT="$TMP/tmp-locked" audit) || rc=$?
  chmod 755 "$TMP/tmp-locked"
  sect=$(printf '%s\n' "$out" | sed -n '/^== biggest of yours in /,/^$/p')
  assert_eq "0" "$rc" "a /tmp root find cannot list does not fail audit"
  assert_contains "$sect" "unknown" "a /tmp root find cannot list shows as unknown"
  assert_fails "printf '%s' \"\$sect\" | grep -q 'nothing of yours'" "a /tmp root find cannot list is not 'nothing of yours'"
fi

# --- a held-open target: audit's WOULD-FREE is what clean --dry-run reports ---
# clean keeps a target a process holds open, in a dry run too; audit used to
# count it anyway, so the two disagreed on the same rules.
fill_target "$TMP/held/a" 1048576
fill_target "$TMP/held/b" 2097152
printf '%s purge - yes\n' "$TMP/held" > "$TMP/held.rules"
( exec 3<"$TMP/held/a/blob"; exec sleep 300 ) &
HELD_PID=$!
trap 'kill "$HELD_PID" 2>/dev/null; rm -rf "$TMP"' EXIT
# Wait until the holder has the file open, not just until it is forked.
for _ in $(seq 50); do
  [ "$(readlink "/proc/$HELD_PID/fd/3" 2>/dev/null)" = "$TMP/held/a/blob" ] && break
  sleep 0.1
done
out=$("$MAINT" audit --no-record --rules "$TMP/held.rules" 2>&1)
audit_free=$(printf '%s\n' "$out" | grep "^$TMP/held " | awk '{print $4}')
dry=$("$MAINT" clean --dry-run --rules "$TMP/held.rules" 2>&1)
dry_free=$(printf '%s\n' "$dry" | sed -n 's/^would free: //p')
assert_eq "2.0M" "$audit_free" "held-open: audit's WOULD-FREE leaves the held target out"
assert_eq "$dry_free" "$audit_free" "held-open: audit's WOULD-FREE equals clean --dry-run's would free"
assert_contains "$dry" "frees $dry_free" "held-open: the dry run's per-rule line matches its would free"
assert_ok "[ -e \"$TMP/held/a/blob\" ] && [ -e \"$TMP/held/b/blob\" ]" "held-open: neither audit nor the dry run deletes"
kill "$HELD_PID" 2>/dev/null
wait "$HELD_PID" 2>/dev/null

echo RESULT $ASSERT_PASS $ASSERT_FAIL
