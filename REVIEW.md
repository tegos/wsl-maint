# Coding standards

Read at review time. Every rule here was a real bug once, usually one that a green
suite did not catch. `docs/how-it-works.md` "Pitfalls" 1-9 are rules too: review a
diff against both lists.

Enforced by `tests/test_lint.sh`, so skip them in review: `shellcheck -S error`, and no
bare native call in `maint.ps1` or `win/*.ps1` in the forms the test lists (`& x.exe`,
a statement starting with `x.exe` or a known inbox tool, `Start-Process x.exe`). A call
built another way (a name in a variable, splatting, `Invoke-Expression`) is still
reviewed by hand.

## Outcomes

- **Report the outcome, never the estimate.** A byte total, "freed", "pruned N" or
  "gained" is measured after the action (size before minus size after, or the daemon
  asked what is gone). A step that was skipped or refused counts what actually left
  the disk, so a skipped step counts 0.
- **Every real problem reaches the exit code.** A success line is printed only in the
  branch where the action succeeded, never after an `|| log_warn` fallback.
- **Read each native exit code as the tool documents it.** Windows servicing tools
  (`dism`, `msiexec`) return 3010 for "succeeded, reboot needed": that is success with
  a warning, and the measured gain is still logged.
- **Age a cache by the unit it is installed in.** Extracted files carry their build
  dates, not their install date, so a per-file age check can delete half of a fresh
  package. Group files by package (or folder) and use the newest
  `CreationTime`/`LastWriteTime` in the group.

## Native calls (PowerShell)

- **Full path for every native exe.** `maint.ps1` runs elevated, so a bare name runs
  whatever PATH resolves first, as admin. Resolve it from `%SystemRoot%\System32` or the
  install dir into a `$script:` variable that tests can repoint. `wsl.exe` is the one
  allowlisted exception, with the reason in `tests/test_lint.sh`.
- **Scoped `Continue` around a native call** that writes to stderr, `$LASTEXITCODE`
  captured inside the `try`, preference restored in `finally` (Pitfall 3).
- **PowerShell 5.1 syntax only:** no `? :`, `??`, `Get-Error` or `ForEach-Object
  -Parallel`. `Start-Process -Verb RunAs -Wait -PassThru` never with `-NoExit`.
- **`maint.ps1` stays a simple script:** no `[CmdletBinding()]` or `[Parameter()]` (either
  adds the common parameters), strays read from `$args`. Every switch keeps a distinct
  first letter, so a one-letter abbreviation stays unambiguous (`Test-Maint.ps1` checks
  this). A switch that would share one is matched exactly from `$args`.
- **Check hibernation with `Get-ChildItem C:\ -Force -Filter hiberfil.sys` or
  `powercfg /a`.** `Test-Path C:\hiberfil.sys` returns False while the file exists.

## Bash

- Sourced libs use `set -uo pipefail`, never `-e`.
- A loop over a glob sets `nullglob` (an unmatched glob expands to itself) and
  `local IFS=$'\n'` (paths with spaces).
- `numfmt` reads a negative number as an option: clamp or format it before.

## Batch

- `maint.bat` is CRLF (`.gitattributes` pins it, `tests/test_eol.sh` checks it).
- Pass the exit code out with `endlocal & exit /b %MAINT_RC%`.
- `pause` only on the interactive path: an unattended run that reaches it hangs.

## Docker

- `docker system df --format '{{.BuildCacheSize}}'` is invalid. Read
  `--format '{{json .}}'` and select `.Type == "Build Cache"`.
- `-f label=com.docker.volume.anonymous` matches only on Docker Desktop. On Docker
  Engine use `-f dangling=true`, which also returns named volumes, so the name guard
  behind it carries the safety.

## Tests

- **Negative control.** A new assertion is shown to fail once against deliberately broken
  code (break the thing the test names), so it cannot pass by construction.
- **A shadow function proves logic, not stream behaviour.** `function wsl.exe` is not
  subject to native stderr wrapping. Behaviour of a real process is tested with the
  compiled fake in `tests/win/FakeExe.ps1`, after asserting that `(Get-Command x.exe).Source`
  is the fake.
- **A shadow must be no more permissive than the real command**, or a negative control
  passes against broken code.
- **Scope:** a flag set inside `& { }` lives in a child scope, so use `$script:`.
  `$ErrorActionPreference` set inside a function is a local copy, so asserting the
  caller's value afterwards proves nothing.
- **A test that shims a binary leaves PATH pointing at the shim dir**
  (`"$TMP/bin:$REAL_PATH"`), never a bare `$REAL_PATH`. The next test would otherwise
  reach the real binary (real Docker daemon, real `dism`).
- Tests never touch real user data: TEMP, LOCALAPPDATA, ProgramData and the recycle bin
  are pointed at per-test sandboxes.
