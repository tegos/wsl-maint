# Windows-side cleanup: TEMP, app junk in %LOCALAPPDATA%, the NVIDIA App
# driver cache in %ProgramData% and the recycle bin.
# Dot-sourced by maint.ps1.
#
# Every statement through the "N entries" log line is read-only
# (Get-ChildItem/Test-Path), and so are the app-junk and NVIDIA cache walks
# (Get-AppJunkMatch, Get-TreeFileMatch). The -DryRun gate sits immediately
# before the first side-effecting call in each block (Remove-Item for TEMP,
# Remove-Item in Remove-AgedPlainFile for app junk and the NVIDIA cache, then
# Clear-RecycleBin); nothing before those gates deletes anything.
#
# Targets: the user TEMP dir and %LOCALAPPDATA%\Temp (the same directory
# unless TEMP was redirected; both are named in README and the usage text),
# files matching $script:AppJunkPatterns or the owner's winclean_extra
# (validated by Get-MaintConfig) untouched for winclean_age days, the files of
# NVIDIA App driver packages whose newest file is past the same age gate,
# plus the recycle bin.
# SoftwareDistribution\Download is deliberately not included: Disk Cleanup
# already does it.
#
# DISM component store cleanup runs only with -Dism (winclean -Dism; maint.ps1
# asserts admin for it), last, after every quick step has logged its outcome.
# It was left out until 2026-12-13, when C: filled up with 8.49 GB of
# component store backups that Windows' own scheduled cleanup had not
# removed. Opt-in because it takes 5 to 40 minutes and needs admin, so plain
# winclean and full never run it. It is refused while a reboot is pending
# (a cleanup started then sat at 0% CPU for 35 minutes), runs only when
# DISM's own analysis recommends it, and never passes /ResetBase, so
# installed updates stay uninstallable.
#
# Files in use are skipped by -ErrorAction SilentlyContinue, matching the
# behaviour of the del /q /f /s the old batch file used.

function Test-ReparsePoint {
    # A junction, a directory symlink or a file symlink: the one way a walk
    # that only steps into listed children can leave the tree it started in.
    param([Parameter(Mandatory)]$Item)
    ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0
}

function Remove-TempEntry {
    # Windows PowerShell 5.1's Remove-Item -Recurse walks INTO a junction or
    # directory symlink and deletes the TARGET's contents (fixed in PowerShell
    # 6, never in 5.1), so a junction an installer left in %TEMP% pointing at
    # a project turned "clear temp" into emptying that project, silently. A
    # reparse point is removed as a link only: .Delete() is RemoveDirectory /
    # DeleteFile, which never follow one. -Recurse is never used; directories
    # are walked here one entry at a time, so a link nested deeper is caught
    # too, and a directory that still holds something (a locked file) is left
    # for the re-count below to report.
    param([Parameter(Mandatory)]$Item)
    if (Test-ReparsePoint $Item) {
        try { $Item.Delete() } catch { }
        return
    }
    if ($Item.PSIsContainer) {
        foreach ($child in @(Get-ChildItem -LiteralPath $Item.FullName -Force -ErrorAction SilentlyContinue)) {
            Remove-TempEntry $child
        }
        if (@(Get-ChildItem -LiteralPath $Item.FullName -Force -ErrorAction SilentlyContinue).Count -gt 0) { return }
    }
    Remove-Item -LiteralPath $Item.FullName -Force -ErrorAction SilentlyContinue
}

# App junk: files apps leave under %LOCALAPPDATA% and download again when
# they need them. Relative to %LOCALAPPDATA%, `\`-separated, each segment
# matched against one directory level, with `*` and `?` the only wildcards
# (ConvertTo-AppJunkWildcard). Generic on purpose (the repo is public):
# electron-updater's cached installer and crash dumps, the Windows Error
# Reporting folder and the <vendor>\<app>\CrashDumps layout (TechSmith\Snagit)
# some apps use. The owner's winclean_extra patterns are
# appended to these and go through the same walk and gates.
$script:AppJunkPatterns = @(
    '*-updater\installer.exe',
    'CrashDumps\*.dmp',
    '*\*\CrashDumps\*.dmp'
)

function ConvertTo-AppJunkWildcard {
    # One pattern segment as a -like pattern with only `*` and `?` live:
    # backtick, `[` and `]` are escaped so they match themselves. -like would
    # read `[...]` as a character class (so Foo[1] never matched a folder named
    # Foo[1]) and throw on a lone `[`, at match time, after TEMP was emptied.
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Segment)
    $Segment -replace '([`\[\]])', '`$1'
}

function Get-AppJunkMatch {
    # Read-only. Every entry under $Base matching $Pattern, as
    # @{ Item; ViaLink }, ViaLink set when a directory on the way is a junction
    # or symlink. Such directories are still walked, so what lies behind one is
    # reported rather than silently missed; the caller refuses to delete it.
    # Windows' own compatibility junctions in %LOCALAPPDATA% (Application Data,
    # History, ...) deny listing, so they yield nothing and no noise.
    # -LiteralPath for the walk and -like on each name: the base (a profile
    # dir with brackets) is never read as a wildcard, only the pattern's `*`
    # and `?` are.
    param([Parameter(Mandatory)][string]$Base, [Parameter(Mandatory)][string]$Pattern)
    $segments = @($Pattern -split '\\' | ForEach-Object { ConvertTo-AppJunkWildcard $_ })
    $level = @([pscustomobject]@{ Dir = $Base; ViaLink = $false })
    for ($i = 0; $i -lt $segments.Count; $i++) {
        $next = @()
        foreach ($node in $level) {
            foreach ($child in @(Get-ChildItem -LiteralPath $node.Dir -Force -ErrorAction SilentlyContinue)) {
                if ($child.Name -notlike $segments[$i]) { continue }
                if ($i -eq $segments.Count - 1) {
                    [pscustomobject]@{ Item = $child; ViaLink = $node.ViaLink }
                } elseif ($child.PSIsContainer) {
                    $next += [pscustomobject]@{ Dir = $child.FullName; ViaLink = ($node.ViaLink -or (Test-ReparsePoint $child)) }
                }
            }
        }
        $level = $next
    }
}

function Get-TreeFileMatch {
    # Read-only. Every entry under $Base, recursively, in the same
    # @{ Item; ViaLink } shape as Get-AppJunkMatch, so Remove-AgedPlainFile
    # applies one set of rules to both. A junction or symlink is walked so
    # what lies behind it is reported (ViaLink set), but a second link met
    # behind the first is not entered: every cycle a link can make passes
    # through a link, so the walk always ends. That link is still returned,
    # and refused by the caller like any link.
    param([Parameter(Mandatory)][string]$Base)
    $level = @([pscustomobject]@{ Dir = $Base; ViaLink = $false })
    while ($level.Count -gt 0) {
        $next = @()
        foreach ($node in $level) {
            foreach ($child in @(Get-ChildItem -LiteralPath $node.Dir -Force -ErrorAction SilentlyContinue)) {
                $isLink = Test-ReparsePoint $child
                if ($child.PSIsContainer -and -not ($isLink -and $node.ViaLink)) {
                    $next += [pscustomobject]@{ Dir = $child.FullName; ViaLink = ($node.ViaLink -or $isLink) }
                }
                [pscustomobject]@{ Item = $child; ViaLink = $node.ViaLink }
            }
        }
        $level = $next
    }
}

function Remove-AgedPlainFile {
    # The one copy of the deletion rules for app junk and the NVIDIA driver
    # cache. $Found holds @{ Item; ViaLink } from a read-only walk; $Label
    # names the target in the total line ("app junk: freed ..."), $Scope the
    # tree a link may lead out of in the skip warning.
    # Only plain files untouched for $AgeDays are deleted, so no rule can
    # empty a tree or reach outside the tree it walked: a plain directory is skipped
    # silently (an owner pattern ending in `*` matches folders on every run,
    # and a recursive walk lists every folder, a warn each time would be
    # noise), a link or a file reached through one is skipped with a warning.
    # A walk only ever steps from a directory to one of its listed children
    # (Get-ChildItem returns no `..`), so a reparse point is the one way out,
    # and those are refused here.
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Found,
        [Parameter(Mandatory)][string]$Scope,
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][int]$AgeDays,
        [switch]$DryRun
    )
    $cutoff = (Get-Date).AddDays(-$AgeDays)

    $seen = @{}
    $files = @()
    foreach ($m in $Found) {
        $item = $m.Item
        if ($seen.ContainsKey($item.FullName)) { continue }
        $seen[$item.FullName] = $true
        # A directory or junction is refused whatever its age: its
        # LastWriteTime is the link's or the folder's own, not a sign of
        # the content's, and it is never a delete candidate anyway.
        $isLink = Test-ReparsePoint $item
        if ($item.PSIsContainer -and -not $isLink) { continue }
        # A walk may judge age for a whole group (the NVIDIA cache's packages):
        # then the entry carries AgeTime and the file's own times are ignored.
        $ageTime = if ($m.PSObject.Properties['AgeTime']) { $m.AgeTime } else { $item.LastWriteTime }
        if (-not $item.PSIsContainer -and $ageTime -ge $cutoff) { continue }
        if ($isLink) {
            Write-MaintLog -Level warn -Message "skipped $($item.FullName): a junction or symlink"
            continue
        }
        if ($m.ViaLink) {
            Write-MaintLog -Level warn -Message "skipped $($item.FullName): reached through a junction or symlink, may be outside $Scope"
            continue
        }
        $files += $item
    }

    if ($DryRun) {
        $total = 0L
        foreach ($f in $files) {
            $total += $f.Length
            Write-MaintLog -Message "DRY would delete $($f.FullName) ($(Format-Mb $f.Length))"
        }
        Write-MaintLog -Message "DRY $Label would free: $(Format-Mb $total) ($($files.Count) files)"
        return
    }

    # SilentlyContinue: a file the app holds open must not abort the run. So
    # the outcome is read back from the disk: a file Test-Path still sees was
    # not deleted and its bytes are not freed (the clean_run lesson: never
    # report the pre-run sum as reclaimed).
    $freed = 0L
    $gone = 0
    foreach ($f in $files) {
        Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $f.FullName) {
            Write-MaintLog -Level warn -Message "$($f.FullName) : not deleted (locked or in use)"
            continue
        }
        $freed += $f.Length
        $gone++
        Write-MaintLog -Message "deleted $($f.FullName) ($(Format-Mb $f.Length))"
    }
    Write-MaintLog -Message "${Label}: freed $(Format-Mb $freed) ($gone of $($files.Count) files)"
}

function Invoke-AppJunkClean {
    # Files under $Base (%LOCALAPPDATA%) matching $Patterns, untouched for
    # $AgeDays, through Remove-AgedPlainFile's rules. A file two patterns
    # match is listed and deleted once.
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Base, [Parameter(Mandatory)][string[]]$Patterns, [Parameter(Mandatory)][int]$AgeDays, [switch]$DryRun)
    if (-not $Base -or -not (Test-Path -LiteralPath $Base -PathType Container)) { return }
    $Base = [IO.Path]::GetFullPath($Base).TrimEnd('\')
    $found = @(foreach ($pattern in $Patterns) { Get-AppJunkMatch -Base $Base -Pattern $pattern })
    Remove-AgedPlainFile -Found $found -Scope '%LOCALAPPDATA%' -Label 'app junk' -AgeDays $AgeDays -DryRun:$DryRun
}

# The NVIDIA App driver download cache: driver installers and the files
# unpacked from them, under %ProgramData% (resolved from the environment, so
# a relocated ProgramData works and tests can sandbox it). A built-in target,
# not a winclean_extra pattern: it lies outside the %LOCALAPPDATA% base
# patterns are relative to, and its depth varies by driver package, which
# one-segment-per-level patterns cannot express. Walked recursively, files
# only; the folders NVIDIA App created are left in place.
$script:NvidiaCacheRel = 'NVIDIA Corporation\NVIDIA App\UpdateFramework\ota-artifacts'

function Get-NvidiaPackageKey {
    # The package a cache entry belongs to, as its path relative to the cache
    # root, or $null for a loose file judged by its own age. Files unpacked
    # from a fresh driver package keep their old build timestamps (seen live:
    # installer 10.12, Display.Driver files dated 28-29.11), so age is judged
    # per package folder, never per file.
    # The rule: every top folder of the cache (grd, crd) holds packages, and
    # so does a folder inside it whose name has no digit (crd\post-processing).
    # A package is one folder directly inside a holder (grd\581.57,
    # crd\<hash>, crd\post-processing\<hash>): driver versions and hashes
    # always carry a digit. Misjudging errs safe: a holder with a digit in its
    # name is taken for one big package, judged by its newest file, so it
    # keeps more, never less.
    param([Parameter(Mandatory)][string[]]$Segments)
    if ($Segments.Count -lt 3) { return $null }
    if ($Segments[1] -match '\d') { return ($Segments[0..1] -join '\') }
    if ($Segments.Count -lt 4) { return $null }
    $Segments[0..2] -join '\'
}

function Invoke-NvidiaCacheClean {
    # A box without NVIDIA App has no such folder: no line, no warning.
    # Each entry gets AgeTime, the newest CreationTime or LastWriteTime of any
    # file in its package (Get-NvidiaPackageKey) or, for a loose file, its
    # own; Remove-AgedPlainFile gates on that, so a package goes whole or not
    # at all. Files behind a link count toward their package's age too, which
    # can only keep more.
    param([Parameter(Mandatory)][int]$AgeDays, [switch]$DryRun)
    if (-not $env:ProgramData) { return }
    $base = Join-Path $env:ProgramData $script:NvidiaCacheRel
    if (-not (Test-Path -LiteralPath $base -PathType Container)) { return }
    $base = [IO.Path]::GetFullPath($base).TrimEnd('\')
    $newest = @{}
    $found = @(Get-TreeFileMatch -Base $base | ForEach-Object {
        $item = $_.Item
        $own = $item.LastWriteTime
        if ($item.CreationTime -gt $own) { $own = $item.CreationTime }
        $key = Get-NvidiaPackageKey -Segments ($item.FullName.Substring($base.Length + 1) -split '\\')
        if ($key -and -not $item.PSIsContainer) {
            if (-not $newest.ContainsKey($key) -or $own -gt $newest[$key]) { $newest[$key] = $own }
        }
        $_ | Add-Member -NotePropertyName AgeTime -NotePropertyValue $own -PassThru |
            Add-Member -NotePropertyName PackageKey -NotePropertyValue $key -PassThru
    })
    foreach ($m in $found) {
        if ($m.PackageKey -and $newest.ContainsKey($m.PackageKey)) { $m.AgeTime = $newest[$m.PackageKey] }
    }
    Remove-AgedPlainFile -Found $found -Scope 'the NVIDIA driver cache' -Label 'NVIDIA driver cache' -AgeDays $AgeDays -DryRun:$DryRun
}

function Test-RebootPending {
    # Windows servicing has a reboot pending: the CBS RebootPending key exists.
    # The one place that reads it, so tests can shadow this function. Other
    # pending-reboot signals (Windows Update RebootRequired,
    # PendingFileRenameOperations) were not seen to stall DISM and are ignored.
    Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
}

# The only two DISM command lines winclean runs. Fixed arrays, so no code
# path can add /ResetBase. /English keeps the output parseable on a
# localized Windows.
$script:DismAnalyzeArgs = @('/English', '/Online', '/Cleanup-Image', '/AnalyzeComponentStore')
$script:DismCleanupArgs = @('/English', '/Online', '/Cleanup-Image', '/StartComponentCleanup')

# dism.exe by its full System32 path, never looked up on PATH: an elevated
# run must not pick up a dism.exe planted in an earlier PATH directory. Tests
# point this at their fake; nothing falls back to PATH when it is missing.
$script:DismExe = if ($env:SystemRoot) { Join-Path $env:SystemRoot 'System32\dism.exe' } else { '' }

function Invoke-Dism {
    # Runs dism.exe and returns its stdout and stderr lines as strings; throws
    # with the exit code on a non-zero exit other than 3010 (reboot needed).
    # 'Continue' for just the native call, as Invoke-WslNoThrow does: under
    # 'Stop', PS 5.1 turns the first
    # stderr line of a redirected native process into a terminating
    # NativeCommandError before the exit code can be read.
    param([Parameter(Mandatory)][string[]]$Arguments)
    $cmd = 'dism ' + ($Arguments -join ' ')
    if (-not $script:DismExe -or -not (Test-Path -LiteralPath $script:DismExe -PathType Leaf)) {
        throw "dism.exe not found at $($script:DismExe) (expected in %SystemRoot%\System32); component store cleanup not run"
    }
    Write-MaintLog -Message $cmd
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = @(& $script:DismExe @Arguments 2>&1 | ForEach-Object { [string]$_ })
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEap
    }
    # 3010 is ERROR_SUCCESS_REBOOT_REQUIRED: the operation succeeded and a
    # reboot completes it. Every other non-zero code is a failure.
    if ($code -eq 3010) {
        Write-MaintLog -Level warn -Message "dism exited 3010: a reboot is needed to finish ($cmd)"
        return $out
    }
    if ($code -ne 0) {
        $last = @($out | Where-Object { $_.Trim() }) | Select-Object -Last 1
        throw ("dism exited $code" + ": $cmd" + $(if ($last) { " ($($last.Trim()))" } else { '' }))
    }
    $out
}

function Get-DismAnalysisField {
    # The value of a `Name : value` line in /AnalyzeComponentStore output, or
    # $null when there is no such line.
    param([string[]]$Lines, [Parameter(Mandatory)][string]$Name)
    foreach ($l in $Lines) {
        if ($l -match ('^\s*' + [regex]::Escape($Name) + '\s*:\s*(.*?)\s*$')) { return $Matches[1] }
    }
    $null
}

function Invoke-ComponentStoreCleanup {
    # Analysis first, cleanup only when DISM recommends it. A pending reboot
    # throws before dism.exe starts (dry run: says so instead). An analysis
    # without a Yes/No verdict (a new build, a changed message) is "unknown":
    # a warn line and no cleanup, never a guess.
    param([switch]$DryRun)
    if (Test-RebootPending) {
        $reason = 'Windows has a reboot pending (CBS RebootPending); reboot first, then rerun winclean -Dism'
        if ($DryRun) {
            Write-MaintLog -Level warn -Message "DRY a real run would be refused: $reason"
            return
        }
        throw "component store cleanup refused: $reason"
    }

    $analysis = Invoke-Dism $script:DismAnalyzeArgs
    $recommended = Get-DismAnalysisField $analysis 'Component Store Cleanup Recommended'
    $figures = @(
        @('actual size', 'Actual Size of Component Store'),
        @('backups and disabled features', 'Backups and Disabled Features'),
        @('reclaimable packages', 'Number of Reclaimable Packages')
    ) | ForEach-Object {
        $v = Get-DismAnalysisField $analysis $_[1]
        if ($null -eq $v) { $v = '?' }
        "$($_[0]) $v"
    }
    $verdict = if ($recommended -in 'Yes', 'No') { $recommended } else { 'unknown' }
    Write-MaintLog -Message ('component store: ' + ($figures -join ', ') + ", cleanup recommended: $verdict")

    if ($verdict -eq 'unknown') {
        Write-MaintLog -Level warn -Message 'component store cleanup recommendation unknown (no Yes/No line in the dism analysis), skipped'
        return
    }
    if ($verdict -eq 'No') {
        Write-MaintLog -Message 'component store cleanup not recommended, skipped'
        return
    }
    if ($DryRun) {
        Write-MaintLog -Message 'DRY would run dism /StartComponentCleanup (5 to 40 minutes)'
        return
    }

    # Measured, not DISM's own figure: the free space DISM's run left on C:.
    $before = Get-FreeSpaceGb -DriveLetter 'C'
    Invoke-Dism $script:DismCleanupArgs | Out-Null
    $after = Get-FreeSpaceGb -DriveLetter 'C'
    Write-MaintLog -Message "component store cleanup: C: free before $before GB, after $after GB (gained $([math]::Round($after - $before, 2)) GB)"
}

function Invoke-MaintWinClean {
    param([Parameter(Mandatory)][hashtable]$Config, [switch]$DryRun, [switch]$Dism)

    $before = Get-FreeSpaceGb -DriveLetter 'C'
    Write-MaintLog -Message "C: free before: $before GB"

    $targets = @($env:TEMP, (Join-Path $env:LOCALAPPDATA 'Temp')) |
        Where-Object { $_ -and (Test-Path -LiteralPath $_) } |
        Select-Object -Unique

    foreach ($t in $targets) {
        # -LiteralPath on every path call here: a profile dir with brackets
        # (C:\Users\John [x]) read as a wildcard matches a sibling dir instead,
        # and the old -Path calls deleted that sibling.
        $items = @(Get-ChildItem -LiteralPath $t -Force -ErrorAction SilentlyContinue)
        Write-MaintLog -Message ("$t : " + $items.Count + " entries")
        if ($DryRun) {
            Write-MaintLog -Message "DRY would clear $t"
            continue
        }
        $items | ForEach-Object { Remove-TempEntry $_ }
        # -ErrorAction SilentlyContinue above means a locked file does not
        # throw and does not abort the loop (matching del /q /f /s), but that
        # also means a failure is otherwise invisible. Re-count afterwards so
        # a locked/in-use item is reported instead of silently disappearing
        # from the log.
        $remaining = @(Get-ChildItem -LiteralPath $t -Force -ErrorAction SilentlyContinue)
        if ($remaining.Count -gt 0) {
            Write-MaintLog -Level warn -Message ("$t : " + $remaining.Count + " entries left (locked or in use)")
        }
    }

    # A file both lists match is listed and deleted once (Invoke-AppJunkClean's $seen).
    $patterns = @($script:AppJunkPatterns)
    if ($Config.WinCleanExtra) { $patterns += @($Config.WinCleanExtra) }
    Invoke-AppJunkClean -Base $env:LOCALAPPDATA -Patterns $patterns -AgeDays $Config.WinCleanAge -DryRun:$DryRun
    Invoke-NvidiaCacheClean -AgeDays $Config.WinCleanAge -DryRun:$DryRun

    if ($DryRun) {
        Write-MaintLog -Message 'DRY would empty the recycle bin'
    } else {
        # SilentlyContinue keeps a failure from aborting the run; -ErrorVariable
        # keeps it from being logged as success. PS 5.1 reports an already empty
        # bin as Win32 error 3 (path not found), which is not a failure.
        $rbErr = $null
        Clear-RecycleBin -Force -ErrorAction SilentlyContinue -ErrorVariable rbErr
        if (-not $rbErr) {
            Write-MaintLog -Message 'recycle bin emptied'
        } else {
            # One error per drive is possible: classify each, so an empty
            # drive's error 3 cannot hide a real failure behind it.
            $realFailure = $false
            foreach ($e in $rbErr) {
                $ex = $e.Exception
                if ($ex -is [ComponentModel.Win32Exception] -and $ex.NativeErrorCode -eq 3) { continue }
                $realFailure = $true
                Write-MaintLog -Level warn -Message "recycle bin not emptied: $($ex.Message)"
            }
            if (-not $realFailure) {
                Write-MaintLog -Message 'recycle bin already empty'
            }
        }
    }

    $after = Get-FreeSpaceGb -DriveLetter 'C'
    Write-MaintLog -Message "C: free after: $after GB (gained $([math]::Round($after - $before, 2)) GB)"

    # Last, after every quick step has logged its outcome, so a refusal or a
    # DISM failure cannot hide or undo them.
    if ($Dism) { Invoke-ComponentStoreCleanup -DryRun:$DryRun }
}
