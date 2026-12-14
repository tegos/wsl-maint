# win\WinClean.ps1 -- Invoke-MaintWinClean.
#
# LOGIC-ONLY COVERAGE for the deletion itself: Remove-Item is shadowed to a
# recorder that REFUSES any path outside the system temp root, and
# Clear-RecycleBin is shadowed to a counter so the operator's real recycle bin
# is never emptied by a test run. $env:TEMP, $env:LOCALAPPDATA and
# $env:ProgramData are pointed at per-test sandboxes (ProgramData at a missing
# directory unless a test builds an NVIDIA cache in it), so the only files
# this file can touch are ones it created itself.
#
# The -Dism step runs against FakeExe.ps1's REAL native stand-in compiled as
# dism.exe: $script:DismExe (production: the System32 path) is pointed at it,
# and it is also put first on PATH (Invoke-WithFakeExe refuses to run unless
# dism.exe resolves to it), so the real component store cleanup never runs
# here, even if production looked dism.exe up on PATH. The reboot-pending check is shadowed to a script variable.
#
# The first test is a hard precondition: if either shadow is NOT in effect the
# file bails out immediately rather than running the destructive cases.

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repo = Split-Path -Parent (Split-Path -Parent $here)
. (Join-Path $here 'Assert.ps1')
# Common.ps1 for Format-Mb; its Write-MaintLog and Get-FreeSpaceGb are
# shadowed below, after it, so the shadows win.
. (Join-Path $repo 'win\Common.ps1')
. (Join-Path $repo 'win\WinClean.ps1')
# The dism.exe path production would use, before any test points it at the fake.
$script:DefaultDismExe = $script:DismExe

$script:TempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$script:Removed = @()
$script:RecycleBinCleared = 0
$script:Logs = @()
$script:LockedPattern = $null
$script:RecycleBinError = $null

function Remove-Item {
    [CmdletBinding()]
    param([Parameter(Position = 0, ValueFromPipeline = $true)][Alias('LiteralPath')]$Path, [switch]$Force, [switch]$Recurse)
    $full = [IO.Path]::GetFullPath("$Path")
    if (-not $full.StartsWith($script:TempRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw "TEST GUARD: refused to delete outside temp: $full"
    }
    # Simulates a file held open: production passes -ErrorAction SilentlyContinue,
    # so a failure here must not abort the loop.
    if ($script:LockedPattern -and $full -like $script:LockedPattern) { return }
    $script:Removed += $full
    Microsoft.PowerShell.Management\Remove-Item -LiteralPath $full -Force:$Force -Recurse:$Recurse
}

function Clear-RecycleBin {
    [CmdletBinding()] param([switch]$Force)
    # A scripted failure is a non-terminating error, like the real cmdlet's,
    # so production's -ErrorAction decides whether it throws.
    # One error or several: the real cmdlet can report one per drive.
    if ($script:RecycleBinError) {
        foreach ($e in @($script:RecycleBinError)) { Write-Error -Exception $e }
        return
    }
    $script:RecycleBinCleared++
}

function Write-MaintLog { param([string]$Level = 'info', [string]$Message) $script:Logs += "[$Level] $Message" }
# Replays $script:FreeSpace one reading per call, then 42.5 once it runs out.
$script:FreeSpace = @()
function Get-FreeSpaceGb {
    param($DriveLetter)
    if ($script:FreeSpace.Count -eq 0) { return 42.5 }
    $v = $script:FreeSpace[0]
    $script:FreeSpace = @($script:FreeSpace | Select-Object -Skip 1)
    $v
}
$script:RebootPending = $false
function Test-RebootPending { $script:RebootPending }

. (Join-Path $here 'FakeExe.ps1')
try {
    $script:DismFake = New-FakeNativeExe -Name 'dism.exe'
} catch {
    $script:DismFake = $null
    [Console]::Out.WriteLine("  SKIP the -Dism cases in Test-WinClean.ps1: cannot build or run the fake dism.exe ($_)")
}

# What `dism /English /Online /Cleanup-Image /AnalyzeComponentStore` printed
# on the owner's box on 2026-12-13, as FakeExe script lines.
function Get-DismAnalysisLines {
    param([string]$Recommended = 'Yes')
    @(
        'out:Deployment Image Servicing and Management tool',
        'out:Version: 10.0.26100.1',
        'out:',
        'out:Image Version: 10.0.26100.2605',
        'out:',
        'out:[==========================100.0%==========================]',
        'out:',
        'out:Component Store (WinSxS) information:',
        'out:',
        'out:Windows Explorer Reported Size of Component Store : 19.42 GB',
        'out:',
        'out:Actual Size of Component Store : 16.59 GB',
        'out:',
        'out:    Shared with Windows : 6.85 GB',
        'out:    Backups and Disabled Features : 8.49 GB',
        'out:    Cache and Temporary Data : 1.24 GB',
        'out:',
        'out:Date of Last Cleanup : 2026-12-13 10:02:11',
        'out:',
        'out:Number of Reclaimable Packages : 7',
        "out:Component Store Cleanup Recommended : $Recommended",
        'out:',
        'out:The operation completed successfully.'
    )
}

function New-CleanSandbox {
    param([int]$Files = 3, [string]$Prefix = 'f')
    $d = New-TestDir 'winclean'
    for ($i = 0; $i -lt $Files; $i++) {
        Set-Content -LiteralPath (Join-Path $d "$Prefix$i.tmp") -Value 'junk'
    }
    $d
}

# A file of $Bytes under $Root\$Rel, last written $AgeDays days ago and
# created $CreatedDaysAgo days ago (default: the same day it was last written).
function New-JunkFile {
    param([string]$Root, [string]$Rel, [long]$Bytes = 1MB, [int]$AgeDays = 30, [int]$CreatedDaysAgo = -1)
    if ($CreatedDaysAgo -lt 0) { $CreatedDaysAgo = $AgeDays }
    $p = Join-Path $Root $Rel
    [IO.Directory]::CreateDirectory((Split-Path -Parent $p)) | Out-Null
    $fs = [IO.File]::Create($p)
    try { $fs.SetLength($Bytes) } finally { $fs.Dispose() }
    [IO.File]::SetCreationTime($p, (Get-Date).AddDays(-$CreatedDaysAgo))
    [IO.File]::SetLastWriteTime($p, (Get-Date).AddDays(-$AgeDays))
    $p
}

function Invoke-WinCleanScenario {
    param([string]$TempDir, [string]$LocalAppData, [string]$ProgramData, [switch]$DryRun, [string]$Locked, $RecycleError, [int]$Age = 14, [string[]]$Extra = @(),
        [switch]$Dism, [switch]$RebootPending, [double[]]$FreeSpace = @())
    # Never the real ProgramData: a box with NVIDIA App installed would have
    # its driver cache walked (and the Remove-Item guard would throw on it).
    if (-not $ProgramData) { $ProgramData = Join-Path $script:TempRoot 'wsl-maint-no-programdata' }
    $script:Removed = @()
    $script:RebootPending = [bool]$RebootPending
    $script:FreeSpace = @($FreeSpace)
    $script:RecycleBinCleared = 0
    $script:Logs = @()
    $script:LockedPattern = $Locked
    $script:RecycleBinError = $RecycleError

    $oldTemp = $env:TEMP
    $oldLad = $env:LOCALAPPDATA
    $oldPd = $env:ProgramData
    $env:TEMP = $TempDir
    $env:LOCALAPPDATA = $LocalAppData
    $env:ProgramData = $ProgramData
    $err = $null
    try { Invoke-MaintWinClean -Config @{ WinCleanAge = $Age; WinCleanExtra = $Extra } -DryRun:$DryRun -Dism:$Dism } catch { $err = "$_" } finally {
        $env:TEMP = $oldTemp
        $env:LOCALAPPDATA = $oldLad
        $env:ProgramData = $oldPd
        $script:LockedPattern = $null
        $script:RecycleBinError = $null
        $script:RebootPending = $false
        $script:FreeSpace = @()
    }
    [pscustomobject]@{
        Error    = $err
        Removed  = @($script:Removed)
        Recycled = $script:RecycleBinCleared
        Log      = ($script:Logs -join "`n")
    }
}

# --- Precondition ------------------------------------------------------------
function Test-DestructiveCmdletsAreShadowed {
    $rb = (Get-Command Clear-RecycleBin).CommandType
    $ri = (Get-Command Remove-Item).CommandType
    Assert-Eq 'Function' $rb 'Clear-RecycleBin is shadowed by this test file'
    Assert-Eq 'Function' $ri 'Remove-Item is shadowed by this test file'
    if ($rb -ne 'Function' -or $ri -ne 'Function') {
        [Console]::Error.WriteLine('  ABORT: shadows not in effect, refusing to run destructive tests')
        Write-AssertSummary
        exit 1
    }
}

# --- -DryRun -----------------------------------------------------------------
function Test-DryRunDeletesNothing {
    $t = New-CleanSandbox -Files 3
    $lad = New-TestDir 'winclean-lad'
    New-Item -ItemType Directory -Path (Join-Path $lad 'Temp') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $lad 'Temp\a.tmp') -Value 'junk'
    try {
        $r = Invoke-WinCleanScenario -TempDir $t -LocalAppData $lad -DryRun

        Assert-Null $r.Error '-DryRun does not throw'
        Assert-Eq 0 $r.Removed.Count '-DryRun deletes nothing'
        Assert-Eq 0 $r.Recycled '-DryRun does not empty the recycle bin'
        Assert-Eq 3 (Get-ChildItem -LiteralPath $t -File).Count 'the TEMP files are all still there'
        Assert-Contains $r.Log 'DRY would clear' '-DryRun says what it would clear'
        Assert-Contains $r.Log 'DRY would empty the recycle bin' '-DryRun says it would empty the bin'
        Assert-Contains $r.Log ' : 3 entries' 'the entry count is still reported'
    } finally { Remove-TestDir $t; Remove-TestDir $lad }
}

# --- Real run ----------------------------------------------------------------
function Test-BothTempTargetsAreClearedAndBinEmptied {
    $t = New-CleanSandbox -Files 3 -Prefix 'a'
    $lad = New-TestDir 'winclean-lad'
    $ladTemp = Join-Path $lad 'Temp'
    New-Item -ItemType Directory -Path $ladTemp -Force | Out-Null
    1..2 | ForEach-Object { Set-Content -LiteralPath (Join-Path $ladTemp "b$_.tmp") -Value 'junk' }
    try {
        $r = Invoke-WinCleanScenario -TempDir $t -LocalAppData $lad

        Assert-Null $r.Error 'a real run does not throw'
        Assert-Eq 5 $r.Removed.Count 'every entry in both targets was removed'
        Assert-Eq 0 (Get-ChildItem -LiteralPath $t -Force).Count 'the TEMP target is empty'
        Assert-Eq 0 (Get-ChildItem -LiteralPath $ladTemp -Force).Count 'the LOCALAPPDATA\Temp target is empty'
        Assert-Eq 1 $r.Recycled 'the recycle bin was emptied exactly once'
        Assert-Contains $r.Log 'recycle bin emptied' 'the bin is logged'
        Assert-NotContains $r.Log 'locked or in use' 'nothing was reported stuck'
        Assert-Contains $r.Log 'C: free before: 42.5 GB' 'free space is reported before'
        Assert-Contains $r.Log 'C: free after: 42.5 GB' 'free space is reported after'
    } finally { Remove-TestDir $t; Remove-TestDir $lad }
}

# -ErrorAction SilentlyContinue means a held-open file neither throws nor
# aborts the loop -- but it must not disappear from the log either.
function Test-LockedEntryIsReportedNotSwallowed {
    $t = New-CleanSandbox -Files 2 -Prefix 'ok'
    Set-Content -LiteralPath (Join-Path $t 'locked.tmp') -Value 'held open'
    $lad = New-TestDir 'winclean-lad'
    try {
        $r = Invoke-WinCleanScenario -TempDir $t -LocalAppData $lad -Locked '*locked.tmp'

        Assert-Null $r.Error 'a locked file does not abort the run'
        Assert-Eq 2 $r.Removed.Count 'the other entries were still removed'
        Assert-FileExists (Join-Path $t 'locked.tmp') 'the locked file survives'
        Assert-Contains $r.Log '[warn] ' 'a warning was raised'
        Assert-Contains $r.Log '1 entries left (locked or in use)' 'the stuck entry is counted and reported'
        Assert-Eq 1 $r.Recycled 'the run still finished and emptied the bin'
    } finally { Remove-TestDir $t; Remove-TestDir $lad }
}

# $env:TEMP normally IS %LOCALAPPDATA%\Temp. Select-Object -Unique must stop
# the same directory being walked twice.
function Test-IdenticalTargetsAreDeduplicated {
    $lad = New-TestDir 'winclean-lad'
    $ladTemp = Join-Path $lad 'Temp'
    New-Item -ItemType Directory -Path $ladTemp -Force | Out-Null
    1..4 | ForEach-Object { Set-Content -LiteralPath (Join-Path $ladTemp "c$_.tmp") -Value 'junk' }
    try {
        $r = Invoke-WinCleanScenario -TempDir $ladTemp -LocalAppData $lad

        Assert-Null $r.Error 'no throw'
        Assert-Eq 1 (@($r.Log -split "`n") | Where-Object { $_ -like '* entries' }).Count 'the shared directory is walked once, not twice'
        Assert-Eq 4 $r.Removed.Count 'each file was removed exactly once'
    } finally { Remove-TestDir $lad }
}

function Test-MissingTargetsAreSkipped {
    $lad = New-TestDir 'winclean-lad'
    try {
        # Neither $env:TEMP nor %LOCALAPPDATA%\Temp exists.
        $r = Invoke-WinCleanScenario -TempDir (Join-Path $lad 'no-such-dir') -LocalAppData $lad

        Assert-Null $r.Error 'a missing temp directory is not an error'
        Assert-Eq 0 $r.Removed.Count 'nothing was deleted'
        Assert-Eq 1 $r.Recycled 'the recycle bin step still runs'
        Assert-NotContains $r.Log ' entries' 'no target was reported'
    } finally { Remove-TestDir $lad }
}

# Clear-RecycleBin runs with -ErrorAction SilentlyContinue so a failure does
# not abort the run, but the log must not then claim the bin was emptied.
function Test-FailedRecycleBinIsAWarningNotEmptied {
    $lad = New-TestDir 'winclean-lad'
    try {
        $r = Invoke-WinCleanScenario -TempDir (Join-Path $lad 'no-such-dir') -LocalAppData $lad `
            -RecycleError ([UnauthorizedAccessException]::new('Access is denied'))

        Assert-Null $r.Error 'a failed recycle bin does not abort the run'
        Assert-NotContains $r.Log 'recycle bin emptied' 'a failure is not logged as emptied'
        Assert-Contains $r.Log '[warn] recycle bin not emptied: Access is denied' 'the failure is a warning with the reason'
        Assert-Contains $r.Log 'C: free after:' 'the run still reports free space after'
    } finally { Remove-TestDir $lad }
}

# PS 5.1 Clear-RecycleBin errors with "path not found" (Win32 error 3) when
# the bin is already empty. That is not a failure.
function Test-AlreadyEmptyRecycleBinIsNotAWarning {
    $lad = New-TestDir 'winclean-lad'
    try {
        $r = Invoke-WinCleanScenario -TempDir (Join-Path $lad 'no-such-dir') -LocalAppData $lad `
            -RecycleError ([ComponentModel.Win32Exception]::new(3))

        Assert-Null $r.Error 'an already empty bin does not abort the run'
        Assert-NotContains $r.Log '[warn]' 'an already empty bin is not a warning'
        Assert-Contains $r.Log 'recycle bin already empty' 'an already empty bin is logged as such'
    } finally { Remove-TestDir $lad }
}

# Several errors (one per drive): each is classified, not only the first.
# An "already empty" drive must not hide a real failure behind it.
function Test-EveryRecycleBinErrorIsClassified {
    $lad = New-TestDir 'winclean-lad'
    try {
        $r = Invoke-WinCleanScenario -TempDir (Join-Path $lad 'no-such-dir') -LocalAppData $lad `
            -RecycleError @([ComponentModel.Win32Exception]::new(3),
                            [UnauthorizedAccessException]::new('Access is denied'),
                            [IO.IOException]::new('Disk is busy'))

        Assert-Null $r.Error 'mixed recycle bin errors do not abort the run'
        Assert-Contains $r.Log '[warn] recycle bin not emptied: Access is denied' 'the second error is warned'
        Assert-Contains $r.Log '[warn] recycle bin not emptied: Disk is busy' 'the third error is warned'
        Assert-NotContains $r.Log 'already empty' 'not "already empty" when a real error is present'
        Assert-NotContains $r.Log 'recycle bin emptied' 'not logged as emptied'
    } finally { Remove-TestDir $lad }
}

# Every drive reporting error 3 is still just an empty bin.
function Test-AllAlreadyEmptyErrorsAreNotAWarning {
    $lad = New-TestDir 'winclean-lad'
    try {
        $r = Invoke-WinCleanScenario -TempDir (Join-Path $lad 'no-such-dir') -LocalAppData $lad `
            -RecycleError @([ComponentModel.Win32Exception]::new(3), [ComponentModel.Win32Exception]::new(3))

        Assert-NotContains $r.Log '[warn]' 'two error-3 drives are not a warning'
        Assert-Contains $r.Log 'recycle bin already empty' 'logged as already empty'
    } finally { Remove-TestDir $lad }
}

# A profile dir with brackets (C:\Users\John [x]) puts them in TEMP. Read as a
# wildcard, `Tmp [ab]` names no such dir and matches the sibling `Tmp a`
# instead, so the old -Path calls cleared the wrong directory.
function Test-BracketedTempIsClearedLiterallyNotItsWildcardSibling {
    $root = New-TestDir 'winclean-brackets'
    $target = [IO.Directory]::CreateDirectory((Join-Path $root 'Tmp [ab]')).FullName
    $sibling = [IO.Directory]::CreateDirectory((Join-Path $root 'Tmp a')).FullName
    1..2 | ForEach-Object { Set-Content -LiteralPath (Join-Path $target "t$_.tmp") -Value 'junk' }
    1..3 | ForEach-Object { Set-Content -LiteralPath (Join-Path $sibling "keep$_.tmp") -Value 'keep' }
    try {
        $r = Invoke-WinCleanScenario -TempDir $target -LocalAppData $root

        Assert-Null $r.Error 'a bracketed TEMP does not throw'
        Assert-Eq 0 (Get-ChildItem -LiteralPath $target -Force).Count 'the bracketed TEMP is emptied'
        # The old wildcard did not stop at the sibling's children: it removed
        # the sibling dir itself, so check it exists before counting in it.
        Assert-True (Test-Path -LiteralPath $sibling -PathType Container) 'the sibling the wildcard matches still exists'
        $kept = @(if (Test-Path -LiteralPath $sibling) { Get-ChildItem -LiteralPath $sibling -Force })
        Assert-Eq 3 $kept.Count 'the sibling the wildcard matches is untouched'
        Assert-Eq 2 $r.Removed.Count 'exactly the two TEMP entries were removed'
        Assert-Contains $r.Log 'Tmp [ab] : 2 entries' 'the bracketed dir is counted by its literal name'
    } finally { Remove-TestDir $root }
}

# PS 5.1's Remove-Item -Recurse follows a junction into its target. A junction
# in %TEMP% (top level, and nested inside a directory) must go as a link, with
# every file behind it untouched. Junctions need no privilege, unlike symlinks.
# The target lives in its own sandbox: a .Delete() on the link bypasses the
# Remove-Item shadow, so this test asserts on the filesystem.
function Test-JunctionInTempIsRemovedAsALinkNotFollowed {
    $t = New-CleanSandbox -Files 1 -Prefix 'j'
    $lad = New-TestDir 'winclean-lad'
    $target = New-TestDir 'winclean-junction-target'
    1..3 | ForEach-Object { Set-Content -LiteralPath (Join-Path $target "keep$_.txt") -Value 'keep' }
    $nested = Join-Path $t 'build'
    New-Item -ItemType Directory -Path $nested -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $nested 'obj.tmp') -Value 'junk'
    try {
        New-Item -ItemType Junction -Path (Join-Path $t 'link') -Target $target | Out-Null
        New-Item -ItemType Junction -Path (Join-Path $nested 'link2') -Target $target | Out-Null

        $r = Invoke-WinCleanScenario -TempDir $t -LocalAppData $lad

        Assert-Null $r.Error 'a junction in TEMP does not throw'
        Assert-Eq 3 @(Get-ChildItem -LiteralPath $target -Force).Count 'every file behind the junctions survives'
        Assert-False (Test-Path -LiteralPath (Join-Path $t 'link')) 'the top-level junction itself is gone'
        Assert-False (Test-Path -LiteralPath $nested) 'the directory holding a nested junction is gone'
        Assert-Eq 0 @(Get-ChildItem -LiteralPath $t -Force).Count 'TEMP is empty afterwards'
        Assert-NotContains $r.Log 'entries left' 'nothing is reported stuck'
    } finally { Remove-TestDir $t; Remove-TestDir $lad; Remove-TestDir $target }
}

# --- App junk in %LOCALAPPDATA% ----------------------------------------------
# One match per built-in pattern, all older than the default 14 days.
function New-AppJunkSandbox {
    $lad = New-TestDir 'winclean-lad'
    [pscustomobject]@{
        Root      = $lad
        Installer = New-JunkFile $lad 'obsidian-updater\installer.exe' -Bytes 1MB
        Dump      = New-JunkFile $lad 'CrashDumps\app.exe.123.dmp' -Bytes 2MB
        AppDump   = New-JunkFile $lad 'TechSmith\Snagit\CrashDumps\snagit.dmp' -Bytes 1MB
    }
}

function Test-AppJunkDryRunListsEachMatchWithSizeAndDeletesNothing {
    $j = New-AppJunkSandbox
    try {
        $r = Invoke-WinCleanScenario -TempDir (Join-Path $j.Root 'no-such-dir') -LocalAppData $j.Root -DryRun

        Assert-Null $r.Error '-DryRun does not throw'
        Assert-Eq 0 $r.Removed.Count '-DryRun deletes no app junk'
        foreach ($f in $j.Installer, $j.Dump, $j.AppDump) { Assert-FileExists $f "still there: $f" }
        Assert-Contains $r.Log "DRY would delete $($j.Installer) (1.0 MB)" 'the updater installer is listed with its size'
        Assert-Contains $r.Log "DRY would delete $($j.Dump) (2.0 MB)" 'a top-level crash dump is listed with its size'
        Assert-Contains $r.Log "DRY would delete $($j.AppDump) (1.0 MB)" 'an app crash dump is listed with its size'
        Assert-Contains $r.Log 'DRY app junk would free: 4.0 MB (3 files)' 'the total is an estimate, worded like the WSL side'
    } finally { Remove-TestDir $j.Root }
}

function Test-AppJunkRealRunDeletesEveryMatch {
    $j = New-AppJunkSandbox
    try {
        $r = Invoke-WinCleanScenario -TempDir (Join-Path $j.Root 'no-such-dir') -LocalAppData $j.Root

        Assert-Null $r.Error 'a real run does not throw'
        Assert-Eq 3 $r.Removed.Count 'each match went through Remove-Item'
        foreach ($f in $j.Installer, $j.Dump, $j.AppDump) { Assert-FileMissing $f "deleted: $f" }
        Assert-True (Test-Path -LiteralPath (Join-Path $j.Root 'TechSmith\Snagit\CrashDumps') -PathType Container) 'the folder holding a dump is left in place'
        Assert-Contains $r.Log "deleted $($j.Dump) (2.0 MB)" 'each deletion is logged with its size'
        Assert-Contains $r.Log 'app junk: freed 4.0 MB (3 of 3 files)' 'the freed total is logged'
        Assert-NotContains $r.Log '[warn]' 'nothing was reported stuck'
    } finally { Remove-TestDir $j.Root }
}

# Remove-Item runs with -ErrorAction SilentlyContinue, so a file an app holds
# open is neither an error nor freed space: only what Test-Path no longer sees
# counts, never the pre-run sum.
function Test-AppJunkLockedFileIsAWarnAndNotCountedAsFreed {
    $j = New-AppJunkSandbox
    try {
        $r = Invoke-WinCleanScenario -TempDir (Join-Path $j.Root 'no-such-dir') -LocalAppData $j.Root -Locked '*\CrashDumps\app.exe.123.dmp'

        Assert-Null $r.Error 'a locked file does not abort the run'
        Assert-FileExists $j.Dump 'the locked dump survives'
        Assert-FileMissing $j.Installer 'the other matches are still deleted'
        Assert-Contains $r.Log "[warn] $($j.Dump) : not deleted (locked or in use)" 'the locked file is a warn line'
        Assert-NotContains $r.Log "deleted $($j.Dump)" 'the locked file is not logged as deleted'
        Assert-Contains $r.Log 'app junk: freed 2.0 MB (2 of 3 files)' 'the 2 MB still on disk is not counted as freed'
        Assert-Eq 1 $r.Recycled 'the run still goes on to the recycle bin'
    } finally { Remove-TestDir $j.Root }
}

# An in-progress crash report or a pending update is recent: only files
# untouched for winclean_age days are junk, and a fresh one is not even listed.
function Test-AppJunkNewerThanAgeIsKeptAndNotListed {
    $lad = New-TestDir 'winclean-lad'
    $old = New-JunkFile $lad 'CrashDumps\old.dmp' -AgeDays 20
    $fresh = New-JunkFile $lad 'CrashDumps\fresh.dmp' -AgeDays 5
    $pending = New-JunkFile $lad 'ueli-updater\installer.exe' -AgeDays 0
    try {
        $r = Invoke-WinCleanScenario -TempDir (Join-Path $lad 'no-such-dir') -LocalAppData $lad -DryRun
        Assert-Contains $r.Log "DRY would delete $old" 'a dump older than 14 days is listed'
        Assert-NotContains $r.Log 'fresh.dmp' 'a dump younger than 14 days is not listed'
        Assert-NotContains $r.Log 'ueli-updater' 'an installer written today is not listed'

        $r = Invoke-WinCleanScenario -TempDir (Join-Path $lad 'no-such-dir') -LocalAppData $lad
        Assert-FileMissing $old 'the old dump is deleted'
        Assert-FileExists $fresh 'the fresh dump is kept'
        Assert-FileExists $pending 'the fresh installer is kept'
        Assert-Contains $r.Log 'app junk: freed 1.0 MB (1 of 1 files)' 'kept files are not part of the count'

        # The gate is winclean_age, not a constant.
        $r = Invoke-WinCleanScenario -TempDir (Join-Path $lad 'no-such-dir') -LocalAppData $lad -DryRun -Age 3
        Assert-Contains $r.Log "DRY would delete $fresh" 'winclean_age = 3 lists a 5-day-old dump'
        Assert-NotContains $r.Log 'ueli-updater' 'winclean_age = 3 still keeps a file written today'
    } finally { Remove-TestDir $lad }
}

# A vendor folder moved to another drive and linked back is the realistic
# case: the dump behind the junction lies outside %LOCALAPPDATA%, so it is
# reported, never deleted. Junctions need no privilege, unlike symlinks.
function Test-AppJunkBehindAJunctionIsSkippedWithAWarn {
    $lad = New-TestDir 'winclean-lad'
    $outside = New-TestDir 'winclean-outside'
    $dump = New-JunkFile $outside 'CrashDumps\moved.dmp'
    try {
        New-Item -ItemType Directory -Path (Join-Path $lad 'Vendor') -Force | Out-Null
        New-Item -ItemType Junction -Path (Join-Path $lad 'Vendor\App') -Target $outside | Out-Null
        $seen = Join-Path $lad 'Vendor\App\CrashDumps\moved.dmp'

        $r = Invoke-WinCleanScenario -TempDir (Join-Path $lad 'no-such-dir') -LocalAppData $lad

        Assert-Null $r.Error 'a junction on the way does not throw'
        Assert-FileExists $dump 'the dump behind the junction survives'
        Assert-Eq 0 $r.Removed.Count 'nothing went through Remove-Item'
        Assert-Contains $r.Log "[warn] skipped ${seen}: reached through a junction or symlink" 'the skip is a warn line naming the path'
    } finally { Remove-TestDir $lad; Remove-TestDir $outside }
}

# The match itself a junction (named like a dump), or a real directory: only
# files are deleted, so neither the link nor anything in or behind it goes.
# The junction is a warn line; a plain directory is skipped silently, since an
# owner pattern ending in `*` matches folders on every run and a warn each time
# would be noise.
function Test-AppJunkDirectoryOrJunctionMatchIsNeverDeleted {
    $lad = New-TestDir 'winclean-lad'
    $outside = New-TestDir 'winclean-outside'
    $behind = New-JunkFile $outside 'keep.txt'
    $inside = New-JunkFile $lad 'CrashDumps\folder.dmp\keep.txt'
    [IO.Directory]::SetLastWriteTime((Join-Path $lad 'CrashDumps\folder.dmp'), (Get-Date).AddDays(-30))
    $link = Join-Path $lad 'CrashDumps\link.dmp'
    try {
        New-Item -ItemType Junction -Path $link -Target $outside | Out-Null

        $r = Invoke-WinCleanScenario -TempDir (Join-Path $lad 'no-such-dir') -LocalAppData $lad

        Assert-Null $r.Error 'a directory match does not throw'
        Assert-Eq 0 $r.Removed.Count 'nothing went through Remove-Item'
        Assert-FileExists $inside 'the directory match and its content survive'
        Assert-True (Test-Path -LiteralPath $link) 'the junction match survives'
        Assert-FileExists $behind 'the file behind the junction survives'
        Assert-NotContains $r.Log 'folder.dmp' 'a plain directory match is skipped silently, no warn on every run'
        Assert-Contains $r.Log "[warn] skipped ${link}: a junction or symlink" 'the junction is a warn line'
        Assert-Contains $r.Log 'app junk: freed 0.0 MB (0 of 0 files)' 'nothing is counted'
    } finally { Remove-TestDir $lad; Remove-TestDir $outside }
}

# The same bracket hazard as TEMP: a profile dir `Local [ab]` read as a
# wildcard would walk the sibling `Local a` instead.
function Test-AppJunkUnderABracketedLocalAppDataIsMatchedLiterally {
    $root = New-TestDir 'winclean-brackets'
    $lad = [IO.Directory]::CreateDirectory((Join-Path $root 'Local [ab]')).FullName
    $sibling = [IO.Directory]::CreateDirectory((Join-Path $root 'Local a')).FullName
    $mine = New-JunkFile $lad 'CrashDumps\mine.dmp'
    $theirs = New-JunkFile $sibling 'CrashDumps\theirs.dmp'
    try {
        $r = Invoke-WinCleanScenario -TempDir (Join-Path $root 'no-such-dir') -LocalAppData $lad

        Assert-FileMissing $mine 'the dump under the bracketed dir is deleted'
        Assert-FileExists $theirs 'the sibling the wildcard matches is untouched'
        Assert-Contains $r.Log 'app junk: freed 1.0 MB (1 of 1 files)' 'exactly one file counted'
    } finally { Remove-TestDir $root }
}

# winclean_extra: owner patterns go through the same walk and the same gates
# as the built-in ones: listed in -DryRun with their size, deleted on a real
# run, kept while younger than winclean_age.
function Test-AppJunkExtraPatternIsListedAndDeletedLikeTheBuiltIns {
    $lad = New-TestDir 'winclean-lad'
    $old = New-JunkFile $lad 'TechSmith\Updater\Installers\snagit.exe' -Bytes 3MB -AgeDays 400
    $fresh = New-JunkFile $lad 'TechSmith\Updater\Installers\snagit-new.exe' -AgeDays 2
    $cache = New-JunkFile $lad 'Acme\Tool\Cache\blob.bin' -Bytes 1MB
    $dump = New-JunkFile $lad 'CrashDumps\app.dmp' -Bytes 1MB
    $other = New-JunkFile $lad 'TechSmith\Snagit\DataStore\library.db'
    $extra = @('TechSmith\Updater\Installers\*.exe', 'Acme\*\Cache\*', 'CrashDumps\*.dmp')
    try {
        $r = Invoke-WinCleanScenario -TempDir (Join-Path $lad 'no-such-dir') -LocalAppData $lad -DryRun -Extra $extra
        Assert-Null $r.Error '-DryRun with extra patterns does not throw'
        Assert-Eq 0 $r.Removed.Count '-DryRun deletes nothing'
        Assert-Contains $r.Log "DRY would delete $old (3.0 MB)" 'an extra-pattern match is listed with its size'
        Assert-Contains $r.Log "DRY would delete $cache (1.0 MB)" 'a wildcard segment in an extra pattern matches one level'
        Assert-NotContains $r.Log 'snagit-new.exe' 'an extra-pattern match younger than winclean_age is not listed'
        Assert-NotContains $r.Log 'library.db' 'a file no pattern names is not listed'
        Assert-Eq 1 @($r.Log -split "`n" | Where-Object { $_ -like "*would delete $dump *" }).Count 'a file both lists match is listed once'
        Assert-Contains $r.Log 'DRY app junk would free: 5.0 MB (3 files)' 'the total covers built-in and extra matches'

        $r = Invoke-WinCleanScenario -TempDir (Join-Path $lad 'no-such-dir') -LocalAppData $lad -Extra $extra
        Assert-Null $r.Error 'a real run with extra patterns does not throw'
        Assert-FileMissing $old 'the old installer is deleted'
        Assert-FileMissing $cache 'the cache blob is deleted'
        Assert-FileExists $fresh 'the fresh installer is kept'
        Assert-FileExists $other 'a file no pattern names is kept'
        Assert-Contains $r.Log "deleted $old (3.0 MB)" 'the deletion is logged with its size'
        Assert-Contains $r.Log 'app junk: freed 5.0 MB (3 of 3 files)' 'the freed total counts extra matches'
    } finally { Remove-TestDir $lad }
}

# The refusals hold for owner patterns too: a locked file is a warn line, a
# directory match is skipped silently and anything reached through a junction
# is skipped with a warn.
function Test-AppJunkExtraPatternKeepsTheRefusals {
    $lad = New-TestDir 'winclean-lad'
    $outside = New-TestDir 'winclean-outside'
    $locked = New-JunkFile $lad 'Acme\Logs\big.log'
    $inside = New-JunkFile $lad 'Acme\Logs\archive.log\keep.txt'
    [IO.Directory]::SetLastWriteTime((Join-Path $lad 'Acme\Logs\archive.log'), (Get-Date).AddDays(-30))
    $behind = New-JunkFile $outside 'Logs\moved.log'
    try {
        New-Item -ItemType Junction -Path (Join-Path $lad 'Moved') -Target $outside | Out-Null
        $r = Invoke-WinCleanScenario -TempDir (Join-Path $lad 'no-such-dir') -LocalAppData $lad `
            -Extra @('*\Logs\*.log') -Locked '*\Acme\Logs\big.log'

        Assert-Null $r.Error 'refusals do not abort the run'
        Assert-Eq 0 $r.Removed.Count 'nothing was removed'
        Assert-FileExists $locked 'the locked file survives'
        Assert-FileExists $inside 'the directory match and its content survive'
        Assert-FileExists $behind 'the file behind the junction survives'
        Assert-Contains $r.Log "[warn] $locked : not deleted (locked or in use)" 'the locked file is a warn line'
        Assert-NotContains $r.Log 'archive.log' 'the directory match is skipped silently'
        Assert-Contains $r.Log "[warn] skipped $(Join-Path $lad 'Moved\Logs\moved.log'): reached through a junction or symlink" 'the junction-reached match is a warn line'
        Assert-Contains $r.Log 'app junk: freed 0.0 MB (0 of 1 files)' 'nothing is counted as freed'
        Assert-Eq 1 $r.Recycled 'the run still goes on to the recycle bin'
    } finally { Remove-TestDir $lad; Remove-TestDir $outside }
}

# Only `*` and `?` are wildcards in a pattern segment. PS 5.1 -like also reads
# `[...]` as a character class and throws on a lone `[`, which surfaced only
# at match time, after TEMP was already emptied. Brackets are literal, so a
# bracketed folder name is matched as written and an open `[` never throws.
function Test-AppJunkBracketsInAPatternAreLiteral {
    $lad = New-TestDir 'winclean-lad'
    $open = New-JunkFile $lad 'Vendor[\a.dmp'
    $pair = New-JunkFile $lad 'Foo[1]\a.dmp'
    $notClass = New-JunkFile $lad 'Foo1\a.dmp'
    try {
        $r = Invoke-WinCleanScenario -TempDir (Join-Path $lad 'no-such-dir') -LocalAppData $lad `
            -Extra @('Vendor[\*.dmp', 'Foo[1]\*.dmp')

        Assert-Null $r.Error 'an open bracket in a pattern does not throw'
        Assert-FileMissing $open 'Vendor[\*.dmp matches a real Vendor[ folder'
        Assert-FileMissing $pair 'Foo[1]\*.dmp matches the folder named Foo[1]'
        Assert-FileExists $notClass 'Foo[1] is not a character class matching Foo1'
        Assert-Contains $r.Log 'app junk: freed 2.0 MB (2 of 2 files)' 'both bracketed matches are counted'
    } finally { Remove-TestDir $lad }
}

# --- NVIDIA App driver download cache in %ProgramData% -----------------------
$script:NvidiaRel = 'NVIDIA Corporation\NVIDIA App\UpdateFramework\ota-artifacts'

# A sandbox ProgramData holding an NVIDIA cache tree: an old installer, the
# files unpacked from it a few levels deep, and a driver downloaded yesterday.
function New-NvidiaSandbox {
    $pd = New-TestDir 'winclean-pd'
    $cache = Join-Path $pd $script:NvidiaRel
    [pscustomobject]@{
        Root      = $pd
        Cache     = $cache
        Installer = New-JunkFile $cache 'grd\581.57\581.57-desktop.exe' -Bytes 2MB
        Unpacked  = New-JunkFile $cache 'grd\581.57\unpacked\Display.Driver\nvlddmkm.sys' -Bytes 1MB
        Fresh     = New-JunkFile $cache 'grd\590.10\590.10-desktop.exe' -Bytes 1MB -AgeDays 1
    }
}

function Test-NvidiaCacheOldFilesAreDeletedFreshKeptFoldersLeft {
    $n = New-NvidiaSandbox
    try {
        $r = Invoke-WinCleanScenario -TempDir (Join-Path $n.Root 'no-such-dir') -LocalAppData (Join-Path $n.Root 'no-lad') -ProgramData $n.Root

        Assert-Null $r.Error 'a real run does not throw'
        Assert-FileMissing $n.Installer 'an old driver installer is deleted'
        Assert-FileMissing $n.Unpacked 'an old file several levels deep is deleted'
        Assert-FileExists $n.Fresh 'a driver downloaded yesterday is kept'
        Assert-True (Test-Path -LiteralPath (Join-Path $n.Cache 'grd\581.57\unpacked\Display.Driver') -PathType Container) 'the emptied folders are left in place'
        Assert-Eq 2 $r.Removed.Count 'only the two old files went through Remove-Item'
        Assert-Contains $r.Log "deleted $($n.Installer) (2.0 MB)" 'each deletion is logged with its size'
        Assert-Contains $r.Log 'NVIDIA driver cache: freed 3.0 MB (2 of 2 files)' 'the NVIDIA total has its own line'
        Assert-NotContains $r.Log 'app junk: freed 3.0 MB' 'the NVIDIA bytes are not counted as app junk'
        Assert-Eq 1 $r.Recycled 'the run still goes on to the recycle bin'
    } finally { Remove-TestDir $n.Root }
}

function Test-NvidiaCacheDryRunListsOldFilesAndTotalDeletesNothing {
    $n = New-NvidiaSandbox
    try {
        $r = Invoke-WinCleanScenario -TempDir (Join-Path $n.Root 'no-such-dir') -LocalAppData (Join-Path $n.Root 'no-lad') -ProgramData $n.Root -DryRun

        Assert-Null $r.Error '-DryRun does not throw'
        Assert-Eq 0 $r.Removed.Count '-DryRun deletes nothing'
        foreach ($f in $n.Installer, $n.Unpacked, $n.Fresh) { Assert-FileExists $f "still there: $f" }
        Assert-Contains $r.Log "DRY would delete $($n.Installer) (2.0 MB)" 'the old installer is listed with its size'
        Assert-Contains $r.Log "DRY would delete $($n.Unpacked) (1.0 MB)" 'a deep unpacked file is listed with its size'
        Assert-NotContains $r.Log '590.10' 'the fresh driver is not listed'
        Assert-Contains $r.Log 'DRY NVIDIA driver cache would free: 3.0 MB (2 files)' 'the NVIDIA total is its own estimate line'
    } finally { Remove-TestDir $n.Root }
}

# Remove-Item runs with -ErrorAction SilentlyContinue: a file NVIDIA App holds
# open is a warn line and its bytes are not freed.
function Test-NvidiaCacheLockedFileIsAWarnAndNotCountedAsFreed {
    $n = New-NvidiaSandbox
    try {
        $r = Invoke-WinCleanScenario -TempDir (Join-Path $n.Root 'no-such-dir') -LocalAppData (Join-Path $n.Root 'no-lad') -ProgramData $n.Root -Locked '*\581.57-desktop.exe'

        Assert-Null $r.Error 'a locked file does not abort the run'
        Assert-FileExists $n.Installer 'the locked installer survives'
        Assert-FileMissing $n.Unpacked 'the other old file is still deleted'
        Assert-Contains $r.Log "[warn] $($n.Installer) : not deleted (locked or in use)" 'the locked file is a warn line'
        Assert-Contains $r.Log 'NVIDIA driver cache: freed 1.0 MB (1 of 2 files)' 'the 2 MB still on disk is not counted as freed'
        Assert-Eq 1 $r.Recycled 'the run still goes on to the recycle bin'
    } finally { Remove-TestDir $n.Root }
}

# A folder in the cache linked to another drive: the file behind it lies
# outside the cache, so it is reported, never deleted. A junction back to the
# cache itself must not make the recursive walk loop.
function Test-NvidiaCacheFileBehindAJunctionIsSkippedWithAWarn {
    $n = New-NvidiaSandbox
    $outside = New-TestDir 'winclean-outside'
    $behind = New-JunkFile $outside 'driver.exe'
    try {
        New-Item -ItemType Junction -Path (Join-Path $n.Cache 'grd\moved') -Target $outside | Out-Null
        New-Item -ItemType Junction -Path (Join-Path $n.Cache 'loop') -Target $n.Cache | Out-Null
        $seen = Join-Path $n.Cache 'grd\moved\driver.exe'

        $r = Invoke-WinCleanScenario -TempDir (Join-Path $n.Root 'no-such-dir') -LocalAppData (Join-Path $n.Root 'no-lad') -ProgramData $n.Root

        Assert-Null $r.Error 'a junction in the cache does not throw'
        Assert-FileExists $behind 'the file behind the junction survives'
        Assert-True (Test-Path -LiteralPath (Join-Path $n.Cache 'loop')) 'the looping junction survives'
        Assert-NotContains $r.Log 'loop\loop\' 'a link met behind a link is not entered, so the loop is walked once'
        Assert-Contains $r.Log "[warn] skipped ${seen}: reached through a junction or symlink" 'the skip is a warn line naming the path'
        Assert-FileMissing $n.Installer 'files outside the junction are still deleted'
        Assert-Contains $r.Log 'NVIDIA driver cache: freed 3.0 MB (2 of 2 files)' 'nothing behind a junction is counted'
    } finally { Remove-TestDir $n.Root; Remove-TestDir $outside }
}

# Files unpacked from a fresh driver package keep their old build
# timestamps (seen live: installer 10.12, Display.Driver files dated
# 28-29.11). Age is the package folder's newest file, by CreationTime or
# LastWriteTime, so a package in use loses nothing; an old package goes whole.
# Packages sit under each top folder (grd\<version>, crd\<hash>) and under a
# grouping folder whose name has no digit (crd\post-processing\<hash>). Loose
# files keep their own age.
function Test-NvidiaCacheAgeIsJudgedPerPackageFolder {
    $pd = New-TestDir 'winclean-pd'
    $cache = Join-Path $pd $script:NvidiaRel
    try {
        $freshExe = New-JunkFile $cache 'grd\590.10\590.10-desktop.exe' -AgeDays 1
        $freshOld = New-JunkFile $cache 'grd\590.10\unpacked\Display.Driver\nvlddmkm.sys' -AgeDays 30
        $unpackedOnly = New-JunkFile $cache 'crd\a1b2c3\Display.Driver\nvapi.dll' -AgeDays 30 -CreatedDaysAgo 2
        $unpackedSibling = New-JunkFile $cache 'crd\a1b2c3\setup.cfg' -AgeDays 30
        $ppFresh = New-JunkFile $cache 'crd\post-processing\d4e5f6\new.bin' -AgeDays 1
        $ppFreshOld = New-JunkFile $cache 'crd\post-processing\d4e5f6\deep\old.bin' -AgeDays 30
        $ppOld = New-JunkFile $cache 'crd\post-processing\0a0b0c\old.bin' -AgeDays 30
        $oldPkg = New-JunkFile $cache 'grd\581.57\unpacked\x.dll' -AgeDays 30
        $looseOld = New-JunkFile $cache 'manifest-old.json' -AgeDays 30
        $looseFresh = New-JunkFile $cache 'manifest-new.json' -AgeDays 30 -CreatedDaysAgo 1

        $r = Invoke-WinCleanScenario -TempDir (Join-Path $pd 'no-such-dir') -LocalAppData (Join-Path $pd 'no-lad') -ProgramData $pd

        Assert-Null $r.Error 'a real run does not throw'
        Assert-FileExists $freshOld 'an old-dated file in a package with a fresh installer is kept'
        Assert-FileExists $freshExe 'the fresh installer is kept'
        Assert-FileExists $unpackedOnly 'a file created recently but dated old is fresh'
        Assert-FileExists $unpackedSibling 'its package siblings are kept with it'
        Assert-FileExists $ppFresh 'a fresh post-processing package is kept'
        Assert-FileExists $ppFreshOld 'an old file in a fresh post-processing package is kept'
        Assert-FileMissing $ppOld 'an old post-processing package is deleted'
        Assert-FileMissing $oldPkg 'an old package is deleted'
        Assert-FileMissing $looseOld 'an old loose file in the cache root is deleted'
        Assert-FileExists $looseFresh 'a loose file created recently is kept'
        Assert-Contains $r.Log 'NVIDIA driver cache: freed 3.0 MB (3 of 3 files)' 'only the three aged files are counted'
    } finally { Remove-TestDir $pd }
}

# The public repo runs on boxes without NVIDIA App: no folder, no line.
function Test-NvidiaCacheMissingFolderIsSilent {
    $pd = New-TestDir 'winclean-pd'
    try {
        $r = Invoke-WinCleanScenario -TempDir (Join-Path $pd 'no-such-dir') -LocalAppData (Join-Path $pd 'no-lad') -ProgramData $pd
        Assert-Null $r.Error 'a missing NVIDIA folder is not an error'
        Assert-NotContains $r.Log 'NVIDIA' 'no NVIDIA line at all'
        Assert-NotContains $r.Log '[warn]' 'no warning'
        $r = Invoke-WinCleanScenario -TempDir (Join-Path $pd 'no-such-dir') -LocalAppData (Join-Path $pd 'no-lad') -ProgramData $pd -DryRun
        Assert-NotContains $r.Log 'NVIDIA' '-DryRun prints no NVIDIA line either'
    } finally { Remove-TestDir $pd }
}

# --- -Dism: component store cleanup --------------------------------------------
# Runs Invoke-WinCleanScenario with the fake dism.exe first on PATH, scripted
# by $Lines; .Calls is the argv of every dism.exe run, one per line. $Temp
# holds two files, so .TempCleared tells whether the TEMP step ran.
# The fake is also first on PATH, so a call that resolved dism.exe through
# PATH would reach it too; $DismExe (default: the fake's full path) is what
# production is told to run.
function Invoke-DismScenario {
    param([string[]]$Lines = @(), [switch]$NoDism, [switch]$DryRun, [switch]$RebootPending, [double[]]$FreeSpace = @(),
        [string]$DismExe = (Join-Path $script:DismFake 'dism.exe'))
    $t = New-CleanSandbox -Files 2 -Prefix 'd'
    $lad = New-TestDir 'winclean-lad'
    $prevDism = $script:DismExe
    $script:DismExe = $DismExe
    try {
        $r = Invoke-WithFakeExe -Dir $script:DismFake -Name 'dism.exe' -Lines $Lines -Script {
            Invoke-WinCleanScenario -TempDir $t -LocalAppData $lad -Dism:(-not $NoDism) -DryRun:$DryRun `
                -RebootPending:$RebootPending -FreeSpace $FreeSpace
        }
        $r | Add-Member -NotePropertyName Calls -NotePropertyValue (Get-FakeExeCalls $script:DismFake)
        $r | Add-Member -NotePropertyName TempCleared -NotePropertyValue ((Get-ChildItem -LiteralPath $t -Force).Count -eq 0)
        $r
    } finally { $script:DismExe = $prevDism; Remove-TestDir $t; Remove-TestDir $lad }
}

# dism.exe is run by its full System32 path, never looked up on PATH, where
# a planted dism.exe in an earlier PATH dir would run elevated.
function Test-DismDefaultPathIsSystem32 {
    Assert-Eq "$env:SystemRoot\System32\dism.exe" $script:DefaultDismExe 'production runs dism.exe from System32'
}

function Test-DismMissingAtItsPathFailsAndPathIsNotSearched {
    $missing = Join-Path $script:DismFake 'no-such\dism.exe'
    $r = Invoke-DismScenario -Lines (Get-DismAnalysisLines 'Yes') -DismExe $missing
    Assert-Contains $r.Error "dism.exe not found at $missing" 'a missing dism.exe is a clear error naming the path'
    Assert-Eq '' $r.Calls 'the dism.exe on PATH was never run'
    Assert-True $r.TempCleared 'TEMP was still cleared first'
}

function Test-DismRebootPendingRefusesAndNeverCallsDism {
    $r = Invoke-DismScenario -Lines (Get-DismAnalysisLines 'Yes') -RebootPending
    Assert-Match $r.Error 'reboot pending' 'a pending reboot fails the command'
    Assert-Contains $r.Error 'reboot first' 'the reason says to reboot first'
    Assert-Eq '' $r.Calls 'dism.exe was never started'
    Assert-True $r.TempCleared 'TEMP was still cleared before the refusal'
    Assert-Eq 1 $r.Recycled 'the recycle bin was still emptied before the refusal'
}

function Test-DismNotRecommendedRunsTheAnalysisOnly {
    $r = Invoke-DismScenario -Lines (Get-DismAnalysisLines 'No')
    Assert-Null $r.Error 'a store that needs no cleanup is not a failure'
    Assert-Contains $r.Calls '/AnalyzeComponentStore' 'the analysis ran'
    Assert-NotContains $r.Calls '/StartComponentCleanup' 'the cleanup did not run'
    Assert-Contains $r.Log 'cleanup recommended: No' 'the verdict is logged'
    Assert-Contains $r.Log 'actual size 16.59 GB' 'the store size is logged'
    Assert-Contains $r.Log 'backups and disabled features 8.49 GB' 'the backups figure is logged'
    Assert-Contains $r.Log 'reclaimable packages 7' 'the reclaimable package count is logged'
    Assert-Contains $r.Log 'component store cleanup not recommended, skipped' 'the skip is logged'
}

function Test-DismRecommendedAnalyzesThenCleansWithoutResetBase {
    # winclean before/after, then the DISM step's own before/after.
    $r = Invoke-DismScenario -Lines (Get-DismAnalysisLines 'Yes') -FreeSpace @(10, 11, 11, 16.25)
    Assert-Null $r.Error 'a successful cleanup does not throw'
    $calls = @($r.Calls -split "`n")
    Assert-Eq 2 $calls.Count 'dism.exe ran twice'
    Assert-Eq '/English /Online /Cleanup-Image /AnalyzeComponentStore' $calls[0] 'the analysis ran first, in English'
    Assert-Eq '/English /Online /Cleanup-Image /StartComponentCleanup' $calls[1] 'then the cleanup, in English'
    Assert-NotContains $r.Calls 'ResetBase' '/ResetBase is never passed'
    Assert-Contains $r.Log 'C: free after: 11 GB (gained 1 GB)' 'the quick steps keep their own gain'
    Assert-Contains $r.Log 'component store cleanup: C: free before 11 GB, after 16.25 GB (gained 5.25 GB)' 'the DISM gain is measured on its own'
}

function Test-DismUnparseableAnalysisSkipsTheCleanupWithAWarn {
    $r = Invoke-DismScenario -Lines @('out:Komponentenspeicherbereinigung empfohlen : Ja', 'out:Der Vorgang wurde erfolgreich beendet.')
    Assert-Null $r.Error 'an unknown verdict does not fail the command'
    Assert-NotContains $r.Calls '/StartComponentCleanup' 'the cleanup did not run'
    Assert-Contains $r.Log '[warn] component store cleanup recommendation unknown' 'the unknown verdict is a warn line'
}

# The fake is a real native process: under 'Stop', an unguarded `2>&1` on it
# throws NativeCommandError at the first stderr line, before the exit code is read.
function Test-DismAnalysisFailureFailsTheCommandWithItsExitCode {
    Assert-Eq 'Stop' $ErrorActionPreference 'this case runs under Stop'
    $r = Invoke-DismScenario -Lines @('out:Deployment Image Servicing and Management tool', 'err:Error: 1726', 'err:The remote procedure call failed.', 'exit:1726')
    Assert-Match $r.Error 'exited 1726' 'the failure names the exit code'
    Assert-NotContains $r.Error 'NativeCommandError' 'stderr did not abort the run before the exit code was read'
    Assert-NotContains $r.Calls '/StartComponentCleanup' 'no cleanup after a failed analysis'
    Assert-True $r.TempCleared 'TEMP stayed cleared'
    Assert-Eq 1 $r.Recycled 'the recycle bin result stands'
    Assert-Contains $r.Log 'C: free after:' 'the quick steps logged their outcome first'
}

function Test-DismCleanupFailureFailsTheCommandWithItsExitCode {
    $lines = @(Get-DismAnalysisLines 'Yes') + @('[/StartComponentCleanup]err:Error: 0x800f0806', '[/StartComponentCleanup]exit:-2146498554')
    $r = Invoke-DismScenario -Lines $lines
    Assert-Contains $r.Calls '/StartComponentCleanup' 'the cleanup was attempted'
    Assert-Match $r.Error 'exited -2146498554' 'the failure names the exit code'
    Assert-True $r.TempCleared 'TEMP stayed cleared'
    Assert-Eq 1 $r.Recycled 'the recycle bin stayed emptied'
    Assert-Match $r.Log 'app junk: freed' 'the app junk outcome is still logged'
    Assert-Match $r.Log 'C: free after: .* GB \(gained' 'the winclean C: gain is still logged'
}

# 3010 is ERROR_SUCCESS_REBOOT_REQUIRED: the cleanup worked and a reboot
# finishes it. Success with a warn, and the measured gain still logged.
function Test-DismCleanupNeedingARebootIsSuccessWithAWarn {
    $lines = @(Get-DismAnalysisLines 'Yes') + @('[/StartComponentCleanup]out:The operation completed successfully.', '[/StartComponentCleanup]exit:3010')
    $r = Invoke-DismScenario -Lines $lines -FreeSpace @(10, 11, 11, 14.5)
    Assert-Null $r.Error 'exit 3010 does not fail the command'
    Assert-Contains $r.Log '[warn] dism exited 3010: a reboot is needed to finish' 'the reboot is a warn line'
    Assert-Contains $r.Log 'component store cleanup: C: free before 11 GB, after 14.5 GB (gained 3.5 GB)' 'the measured gain is still logged'
}

function Test-DismDryRunRunsTheAnalysisOnly {
    $r = Invoke-DismScenario -Lines (Get-DismAnalysisLines 'Yes') -DryRun
    Assert-Null $r.Error 'a dry run does not throw'
    Assert-Contains $r.Calls '/AnalyzeComponentStore' 'the read-only analysis ran'
    Assert-NotContains $r.Calls '/StartComponentCleanup' 'the cleanup did not run'
    Assert-Contains $r.Log 'DRY would run dism /StartComponentCleanup' 'the dry run says what it would do'
}

function Test-DismDryRunWithRebootPendingSaysTheRunWouldBeRefused {
    $r = Invoke-DismScenario -Lines (Get-DismAnalysisLines 'Yes') -DryRun -RebootPending
    Assert-Null $r.Error 'a dry run does not throw'
    Assert-Eq '' $r.Calls 'dism.exe was never started'
    Assert-Contains $r.Log 'DRY a real run would be refused: Windows has a reboot pending' 'the dry run says the real run would be refused'
}

function Test-PlainWinCleanNeverRunsDism {
    $r = Invoke-DismScenario -Lines (Get-DismAnalysisLines 'Yes') -NoDism
    Assert-Null $r.Error 'plain winclean does not throw'
    Assert-Eq '' $r.Calls 'dism.exe was never started'
    Assert-NotContains $r.Log 'component store' 'no DISM line in the log'
}

Test-DestructiveCmdletsAreShadowed
Test-DryRunDeletesNothing
Test-JunctionInTempIsRemovedAsALinkNotFollowed
Test-BothTempTargetsAreClearedAndBinEmptied
Test-LockedEntryIsReportedNotSwallowed
Test-IdenticalTargetsAreDeduplicated
Test-MissingTargetsAreSkipped
Test-FailedRecycleBinIsAWarningNotEmptied
Test-AlreadyEmptyRecycleBinIsNotAWarning
Test-EveryRecycleBinErrorIsClassified
Test-AllAlreadyEmptyErrorsAreNotAWarning
Test-BracketedTempIsClearedLiterallyNotItsWildcardSibling
Test-AppJunkDryRunListsEachMatchWithSizeAndDeletesNothing
Test-AppJunkRealRunDeletesEveryMatch
Test-AppJunkLockedFileIsAWarnAndNotCountedAsFreed
Test-AppJunkNewerThanAgeIsKeptAndNotListed
Test-AppJunkBehindAJunctionIsSkippedWithAWarn
Test-AppJunkDirectoryOrJunctionMatchIsNeverDeleted
Test-AppJunkUnderABracketedLocalAppDataIsMatchedLiterally
Test-AppJunkExtraPatternIsListedAndDeletedLikeTheBuiltIns
Test-AppJunkExtraPatternKeepsTheRefusals
Test-AppJunkBracketsInAPatternAreLiteral
Test-NvidiaCacheOldFilesAreDeletedFreshKeptFoldersLeft
Test-NvidiaCacheDryRunListsOldFilesAndTotalDeletesNothing
Test-NvidiaCacheLockedFileIsAWarnAndNotCountedAsFreed
Test-NvidiaCacheFileBehindAJunctionIsSkippedWithAWarn
Test-NvidiaCacheMissingFolderIsSilent
Test-NvidiaCacheAgeIsJudgedPerPackageFolder
if ($script:DismFake) {
    Test-DismRebootPendingRefusesAndNeverCallsDism
    Test-DismNotRecommendedRunsTheAnalysisOnly
    Test-DismRecommendedAnalyzesThenCleansWithoutResetBase
    Test-DismUnparseableAnalysisSkipsTheCleanupWithAWarn
    Test-DismAnalysisFailureFailsTheCommandWithItsExitCode
    Test-DismCleanupFailureFailsTheCommandWithItsExitCode
    Test-DismCleanupNeedingARebootIsSuccessWithAWarn
    Test-DismDryRunRunsTheAnalysisOnly
    Test-DismDryRunWithRebootPendingSaysTheRunWouldBeRefused
    Test-PlainWinCleanNeverRunsDism
    Test-DismDefaultPathIsSystem32
    Test-DismMissingAtItsPathFailsAndPathIsNotSearched
    Remove-TestDir $script:DismFake
}

Write-AssertSummary
