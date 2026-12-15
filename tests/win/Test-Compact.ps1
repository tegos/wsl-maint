# win\Compact.ps1 -- Wait-WslStopped, Get-WslVhdxPaths, Invoke-MaintCompact.
#
# LOGIC-ONLY COVERAGE. wsl.exe is a shadowed PowerShell function here, so these
# tests prove Wait-WslStopped's decisions (what counts as "stopped", what
# counts as inconclusive, when it throws) and NOT how the real wsl.exe binary
# behaves on the wire -- see the header of Run.ps1.
#
# Nothing here can touch the real VM or a real VHDX: wsl.exe, Invoke-Wsl,
# Optimize-VHD and Get-WslVhdxPaths are all shadowed, and the only files
# involved are dummies created under the temp dir by this file.

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here 'Assert.ps1')
. (Join-Path (Split-Path -Parent (Split-Path -Parent $here)) 'win\Common.ps1')
. (Join-Path (Split-Path -Parent (Split-Path -Parent $here)) 'win\Compact.ps1')

# File-wide: Invoke-MaintCompact reads the distro from config, and the
# operator's real maint.conf must never decide what a test compacts.
function Get-MaintConfig { @{ Distro = 'Ubuntu'; BackupRoot = $null; Keep = 3 } }
# Common.ps1 is loaded for Get-DistroVhdxPath and Invoke-WslNoThrow (which
# Wait-WslStopped polls through; it reaches the per-test wsl.exe function).
# Its real Invoke-Wsl and Write-MaintLog must never run from here (a shutdown,
# a write to the repo's logs\): a test that forgets to shadow them fails
# loudly instead.
function Invoke-Wsl { param($Arguments) throw 'TEST GUARD: the real Invoke-Wsl must never be reached' }
function Write-MaintLog { param($Level = 'info', $Message) throw 'TEST GUARD: the real Write-MaintLog must never be reached' }
# No registered distros: the real HKCU Lxss key is never read, and the disk
# lookup falls back to the Packages glob under the temp LOCALAPPDATA below.
# The registry path itself is covered in Test-Common.ps1.
function Get-LxssDistroEntries { @() }
# The Docker trim checks the process list for Docker Desktop. The real list
# (Docker running on this box or not) must never decide a test.
function Get-Process { [CmdletBinding()] param([string[]]$Name) throw 'TEST GUARD: the real Get-Process must never be reached' }

$script:Polls = 0

# --- The Critical regression -------------------------------------------------
# A wsl.exe that fails with a non-zero exit and empty stdout must NOT read as
# "nothing running". Before the fix this returned in ~1ms with no throw, and
# Invoke-MaintCompact went on to Optimize-VHD a possibly-live disk.
function Test-NonZeroExitWithEmptyStdoutIsNotStopped {
    function wsl.exe {
        [CmdletBinding()] param([Parameter(ValueFromRemainingArguments = $true)]$WslArgs)
        $script:Polls++
        $global:LASTEXITCODE = 1
        @()
    }
    $script:Polls = 0
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $err = $null
    try { Wait-WslStopped -TimeoutSeconds 2 -PollSeconds 1 } catch { $err = $_ }
    $sw.Stop()

    Assert-NotNull $err 'exit 1 + empty stdout must not be read as stopped'
    Assert-Contains "$err" 'exited 1' 'throw names the failing poll exit code'
    Assert-Contains "$err" 'could not be trusted' 'throw says the reading was inconclusive'
    # Assert-True, not Assert-NotContains: a bare NotContains here also passes
    # when $err is $null or empty, i.e. exactly when the throw above went
    # missing. Requiring a non-empty message first makes this fail on that too.
    Assert-True ((("$err").Length -gt 0) -and (-not ("$err").Contains('still running:'))) 'inconclusive is reported as inconclusive, not as a running-distro list'
    Assert-True ($script:Polls -ge 2) "it kept polling instead of giving up (polls=$($script:Polls))"
    Assert-True ($sw.ElapsedMilliseconds -ge 1000) "it did not return instantly (elapsed=$($sw.ElapsedMilliseconds)ms)"
}

function Test-GenuinelyStoppedReturnsPromptly {
    function wsl.exe {
        [CmdletBinding()] param([Parameter(ValueFromRemainingArguments = $true)]$WslArgs)
        $script:Polls++
        $global:LASTEXITCODE = 0
        @()
    }
    $script:Polls = 0
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $err = $null
    try { Wait-WslStopped -TimeoutSeconds 60 -PollSeconds 2 } catch { $err = $_ }
    $sw.Stop()

    Assert-Null $err 'exit 0 + empty listing returns without throwing'
    # Poll count, not wall-clock: a single poll IS the promptness claim, and it
    # cannot go flaky on a loaded box the way an elapsed-time bound can. The
    # opposite direction (did NOT return instantly) is still asserted on time
    # in Test-NonZeroExitWithEmptyStdoutIsNotStopped, where a fast return is
    # exactly the bug and no counter can stand in for it.
    Assert-Eq 1 $script:Polls 'it stopped after the first conclusive poll'
}

function Test-StillRunningKeepsPollingThenThrows {
    function wsl.exe {
        [CmdletBinding()] param([Parameter(ValueFromRemainingArguments = $true)]$WslArgs)
        $script:Polls++
        $global:LASTEXITCODE = 0
        @('Ubuntu')
    }
    $script:Polls = 0
    $err = $null
    try { Wait-WslStopped -TimeoutSeconds 2 -PollSeconds 1 } catch { $err = $_ }

    Assert-NotNull $err 'a still-running distro must end in a throw, not a proceed'
    Assert-Contains "$err" 'still running: Ubuntu' 'throw names what is still running'
    Assert-True ($script:Polls -ge 2) "it polled more than once (polls=$($script:Polls))"
}

# wsl.exe stdout is UTF-16LE and PowerShell does not decode it, so a real
# listing arrives as characters interleaved with literal nulls. Emptiness is
# decided structurally after stripping them -- never by matching message text.
function Test-NullInterleavedNameStillCountsAsRunning {
    function wsl.exe {
        [CmdletBinding()] param([Parameter(ValueFromRemainingArguments = $true)]$WslArgs)
        $script:Polls++
        $global:LASTEXITCODE = 0
        @(("U`0b`0u`0n`0t`0u`0"))
    }
    $script:Polls = 0
    $err = $null
    try { Wait-WslStopped -TimeoutSeconds 2 -PollSeconds 1 } catch { $err = $_ }

    Assert-NotNull $err 'a null-interleaved distro name is still a running distro'
    Assert-Contains "$err" 'still running: Ubuntu' 'nulls are stripped before reporting'
}

function Test-BlankAndNullOnlyOutputCountsAsStopped {
    function wsl.exe {
        [CmdletBinding()] param([Parameter(ValueFromRemainingArguments = $true)]$WslArgs)
        $script:Polls++
        $global:LASTEXITCODE = 0
        @('', "`0`0", '   ')
    }
    $script:Polls = 0
    $err = $null
    try { Wait-WslStopped -TimeoutSeconds 60 -PollSeconds 2 } catch { $err = $_ }

    Assert-Null $err 'blank/null-only lines are structurally empty, i.e. stopped'
    Assert-Eq 1 $script:Polls 'one poll was enough'
}

function Test-NonZeroExitWithContentIsAlsoInconclusive {
    function wsl.exe {
        [CmdletBinding()] param([Parameter(ValueFromRemainingArguments = $true)]$WslArgs)
        $script:Polls++
        $global:LASTEXITCODE = 4
        @('Ubuntu')
    }
    $script:Polls = 0
    $err = $null
    try { Wait-WslStopped -TimeoutSeconds 2 -PollSeconds 1 } catch { $err = $_ }

    Assert-NotNull $err 'non-zero exit with content still ends in a throw'
    Assert-Contains "$err" 'exited 4' 'the inconclusive-exit message wins over the running list'
}

# A transient failure must not be fatal on its own: the loop retries, and a
# later conclusive poll resolves it.
function Test-TransientFailureThenStoppedResolves {
    function wsl.exe {
        [CmdletBinding()] param([Parameter(ValueFromRemainingArguments = $true)]$WslArgs)
        $script:Polls++
        if ($script:Polls -eq 1) { $global:LASTEXITCODE = 1; return @('garbage') }
        $global:LASTEXITCODE = 0
        @()
    }
    $script:Polls = 0
    $err = $null
    try { Wait-WslStopped -TimeoutSeconds 30 -PollSeconds 1 } catch { $err = $_ }

    Assert-Null $err 'a transient poll failure followed by a clean poll must not throw'
    Assert-Eq 2 $script:Polls 'it retried exactly once before succeeding'
}

# --- Get-WslVhdxPaths --------------------------------------------------------
function Test-GetWslVhdxPathsFindsBothDisks {
    $root = New-TestDir 'compact-paths'
    try {
        $ub = Join-Path $root 'Packages\CanonicalGroupLimited.Ubuntu_x\LocalState'
        $dk = Join-Path $root 'Docker\wsl\disk'
        New-Item -ItemType Directory -Path $ub -Force | Out-Null
        New-Item -ItemType Directory -Path $dk -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $ub 'ext4.vhdx') -Value 'x'
        Set-Content -LiteralPath (Join-Path $dk 'docker_data.vhdx') -Value 'x'

        $old = $env:LOCALAPPDATA
        $env:LOCALAPPDATA = $root
        try { $found = @(Get-WslVhdxPaths -Distro Ubuntu) } finally { $env:LOCALAPPDATA = $old }

        Assert-Eq 2 $found.Count 'both VHDX files are discovered'
        Assert-Eq 'Ubuntu' $found[0].Name 'Ubuntu is listed first'
        Assert-Eq 'Docker' $found[1].Name 'Docker is listed second'
        Assert-Contains $found[0].Path 'LocalState\ext4.vhdx' 'Ubuntu path points at ext4.vhdx'
    } finally { Remove-TestDir $root }
}

function Test-GetWslVhdxPathsSkipsMissingDocker {
    $root = New-TestDir 'compact-paths'
    try {
        $ub = Join-Path $root 'Packages\CanonicalGroupLimited.Ubuntu_x\LocalState'
        New-Item -ItemType Directory -Path $ub -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $ub 'ext4.vhdx') -Value 'x'

        $old = $env:LOCALAPPDATA
        $env:LOCALAPPDATA = $root
        try { $found = @(Get-WslVhdxPaths -Distro Ubuntu) } finally { $env:LOCALAPPDATA = $old }

        Assert-Eq 1 $found.Count 'a missing docker_data.vhdx is skipped, not invented'
        Assert-Eq 'Ubuntu' $found[0].Name 'only Ubuntu remains'
    } finally { Remove-TestDir $root }
}

function Test-GetWslVhdxPathsEmptyWhenNothingInstalled {
    $root = New-TestDir 'compact-paths'
    try {
        $old = $env:LOCALAPPDATA
        $env:LOCALAPPDATA = $root
        try { $found = @(Get-WslVhdxPaths -Distro Ubuntu) } finally { $env:LOCALAPPDATA = $old }
        Assert-Eq 0 $found.Count 'no disks found on a bare profile'
    } finally { Remove-TestDir $root }
}

# Two Ubuntu packages with a disk each: which one is "Ubuntu" is not decidable
# from the wildcard, so it throws and lists both rather than compacting
# whichever the enumeration returned first.
function Test-GetWslVhdxPathsThrowsOnTwoUbuntuDisks {
    $root = New-TestDir 'compact-paths'
    try {
        foreach ($pkg in @('CanonicalGroupLimited.Ubuntu_x', 'CanonicalGroupLimited.Ubuntu22.04LTS_x')) {
            $d = Join-Path $root "Packages\$pkg\LocalState"
            New-Item -ItemType Directory -Path $d -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $d 'ext4.vhdx') -Value 'x'
        }

        $old = $env:LOCALAPPDATA
        $env:LOCALAPPDATA = $root
        $err = $null
        try { Get-WslVhdxPaths -Distro Ubuntu | Out-Null } catch { $err = "$_" } finally { $env:LOCALAPPDATA = $old }

        Assert-NotNull $err 'two Ubuntu disks refuse to guess'
        Assert-Contains "$err" 'Ubuntu_x' 'the first package is listed'
        Assert-Contains "$err" 'Ubuntu22.04LTS_x' 'the second package is listed'
    } finally { Remove-TestDir $root }
}

# An Ubuntu package with no disk (installed, never launched) is not a candidate.
function Test-GetWslVhdxPathsIgnoresUbuntuPackageWithoutDisk {
    $root = New-TestDir 'compact-paths'
    try {
        $ub = Join-Path $root 'Packages\CanonicalGroupLimited.Ubuntu_x\LocalState'
        New-Item -ItemType Directory -Path $ub -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $ub 'ext4.vhdx') -Value 'x'
        New-Item -ItemType Directory -Path (Join-Path $root 'Packages\CanonicalGroupLimited.Ubuntu22.04LTS_x\LocalState') -Force | Out-Null

        $old = $env:LOCALAPPDATA
        $env:LOCALAPPDATA = $root
        try { $found = @(Get-WslVhdxPaths -Distro Ubuntu) } finally { $env:LOCALAPPDATA = $old }

        Assert-Eq 1 $found.Count 'only the package with a disk counts'
        Assert-Contains $found[0].Path 'Ubuntu_x' 'and it is the one with the disk'
    } finally { Remove-TestDir $root }
}

# The configured distro picks the package: on a box with both Debian and
# Ubuntu installed, distro Debian compacts Debian's disk and names it so.
function Test-GetWslVhdxPathsFollowsTheConfiguredDistro {
    $root = New-TestDir 'compact-paths'
    try {
        foreach ($pkg in @('TheDebianProject.DebianGNULinux_x', 'CanonicalGroupLimited.Ubuntu_x')) {
            $d = Join-Path $root "Packages\$pkg\LocalState"
            New-Item -ItemType Directory -Path $d -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $d 'ext4.vhdx') -Value 'x'
        }
        $old = $env:LOCALAPPDATA
        $env:LOCALAPPDATA = $root
        try { $found = @(Get-WslVhdxPaths -Distro 'Debian') } finally { $env:LOCALAPPDATA = $old }

        Assert-Eq 1 $found.Count 'only the configured distro''s disk'
        Assert-Eq 'Debian' $found[0].Name 'it is named after the configured distro'
        Assert-Contains $found[0].Path 'DebianGNULinux_x' 'and it is the Debian package''s disk'
    } finally { Remove-TestDir $root }
}

# A distro whose package cannot be found by name is said out loud, not
# skipped silently while only Docker gets compacted.
function Test-CompactWarnsWhenTheDistroDiskIsNotFound {
    $root = New-TestDir 'compact-nodisk'
    try {
        $vhd = Join-Path $root 'docker_data.vhdx'
        Set-Content -LiteralPath $vhd -Value 'x'
        $script:Log = @()
        function Get-MaintConfig { @{ Distro = 'Arch'; BackupRoot = $null; Keep = 3 } }
        function Write-MaintLog { param($Level = 'info', $Message) $script:Log += "[$Level] $Message" }
        function Get-WslVhdxPaths { param($Distro) @([pscustomobject]@{ Name = 'Docker'; Path = $vhd }) }
        function Format-Gb { param([long]$Bytes) "$Bytes B" }
        function Optimize-VHD { [CmdletBinding()] param($Path, $Mode) }
        Invoke-MaintCompact -DryRun
        Assert-Contains ($script:Log -join "`n") '[warn] no disk found for distro Arch' 'the missing distro disk is reported'
    } finally { Remove-TestDir $root }
}

# --- Invoke-MaintCompact -----------------------------------------------------
# Every destructive dependency is shadowed twice over: Invoke-Wsl is replaced,
# AND wsl.exe underneath it is replaced, so even a failed shadow cannot reach a
# real `wsl --shutdown`.
function Test-DryRunNeverShutsDownOrOptimizes {
    $root = New-TestDir 'compact-dry'
    try {
        $vhd = Join-Path $root 'ext4.vhdx'
        Set-Content -LiteralPath $vhd -Value 'x'
        $script:Log = @()
        $script:Side = @()

        function wsl.exe { [CmdletBinding()] param([Parameter(ValueFromRemainingArguments = $true)]$WslArgs) $script:Side += 'wsl.exe'; $global:LASTEXITCODE = 0 }
        function Invoke-Wsl { param($Arguments) $script:Side += 'Invoke-Wsl' }
        function Wait-WslStopped { param($TimeoutSeconds, $PollSeconds) $script:Side += 'Wait-WslStopped' }
        function Optimize-VHD { [CmdletBinding()] param($Path, $Mode) $script:Side += 'Optimize-VHD' }
        function Write-MaintLog { param($Level = 'info', $Message) $script:Log += "[$Level] $Message" }
        function Get-WslVhdxPaths { @([pscustomobject]@{ Name = 'Ubuntu'; Path = $vhd }) }
        function Format-Gb { param([long]$Bytes) "$Bytes B" }
        function Get-FreeSpaceGb { param($DriveLetter) 100 }

        Invoke-MaintCompact -DryRun

        Assert-Eq 0 @($script:Side).Count "-DryRun performed no side effects (saw: $($script:Side -join ','))"
        Assert-Contains ($script:Log -join "`n") 'DRY would run wsl --shutdown' '-DryRun says what it would have done'
        Assert-Contains ($script:Log -join "`n") 'found Ubuntu' 'targets are still enumerated and logged'
    } finally { Remove-TestDir $root }
}

function Test-MissingOptimizeVhdThrowsBeforeAnything {
    $script:Side = @()
    function wsl.exe { [CmdletBinding()] param([Parameter(ValueFromRemainingArguments = $true)]$WslArgs) $script:Side += 'wsl.exe'; $global:LASTEXITCODE = 0 }
    function Invoke-Wsl { param($Arguments) $script:Side += 'Invoke-Wsl' }
    function Get-Command { param($Name, $ErrorAction) $null }
    function Get-WslVhdxPaths { $script:Side += 'Get-WslVhdxPaths'; @() }

    $err = $null
    try { Invoke-MaintCompact } catch { $err = $_ }
    Assert-NotNull $err 'a box without the Hyper-V module refuses to compact'
    Assert-Contains "$err" 'Optimize-VHD is unavailable' 'the reason is named'
    Assert-Eq 0 @($script:Side).Count 'it bailed before enumerating or shutting anything down'
}

# One VHDX failing must not silently disappear into a clean summary, and must
# not stop the other VHDX from being compacted.
function Test-PartialOptimizeFailureCompactsRestThenThrows {
    $root = New-TestDir 'compact-partial'
    try {
        $a = Join-Path $root 'ext4.vhdx'
        $b = Join-Path $root 'docker_data.vhdx'
        Set-Content -LiteralPath $a -Value 'aaaa'
        Set-Content -LiteralPath $b -Value 'bbbb'
        $script:Log = @()
        $script:Optimized = @()
        $script:WslCalls = @()

        # The Docker trim before the shutdown calls wsl.exe directly (through
        # Invoke-WslNoThrow), so the tripwire is on the shutdown only.
        function wsl.exe { [CmdletBinding()] param([Parameter(ValueFromRemainingArguments = $true)]$WslArgs) $script:WslCalls += ('RAW-WSL:' + ($WslArgs -join ' ')); $global:LASTEXITCODE = 0 }
        function Invoke-Wsl { param($Arguments) $script:WslCalls += ($Arguments -join ' ') }
        function Get-Process { [CmdletBinding()] param([string[]]$Name) }
        function Wait-WslStopped { param($TimeoutSeconds, $PollSeconds) $script:WslCalls += 'wait' }
        function Optimize-VHD {
            [CmdletBinding()] param($Path, $Mode)
            $script:Optimized += $Path
            if ($Path -like '*docker_data.vhdx') { throw 'The process cannot access the file' }
        }
        function Write-MaintLog { param($Level = 'info', $Message) $script:Log += "[$Level] $Message" }
        function Format-Gb { param([long]$Bytes) "$Bytes B" }
        function Get-WslVhdxPaths {
            @([pscustomobject]@{ Name = 'Ubuntu'; Path = $a }, [pscustomobject]@{ Name = 'Docker'; Path = $b })
        }
        function Get-FreeSpaceGb { param($DriveLetter) 123.45 }

        $err = $null
        try { Invoke-MaintCompact } catch { $err = $_ }
        $log = $script:Log -join "`n"

        Assert-NotNull $err 'a failed Optimize-VHD surfaces as a throw'
        Assert-Contains "$err" 'failed for: Docker' 'the throw names the VHDX that failed'
        Assert-Eq 2 @($script:Optimized).Count 'the healthy VHDX was still compacted after the failure'
        Assert-Contains $log '[warn] Docker: Optimize-VHD failed' 'the failure is logged as a warning'
        Assert-Contains $log 'total reclaimed' 'the summary still runs'
        Assert-NotContains ($script:WslCalls -join ' ') 'RAW-WSL:--shutdown' 'the shutdown never went to wsl.exe directly'
        Assert-Contains ($script:WslCalls -join ' ') '--shutdown' 'the shutdown went through the shadowed Invoke-Wsl'
    } finally { Remove-TestDir $root }
}

# A profile dir with brackets puts them in LOCALAPPDATA and so in every vhdx
# path. Read as wildcards they match nothing, and both disks went missing.
function Test-BracketedLocalAppDataFindsAndSizesBothDisks {
    $root = New-TestDir 'compact-brackets'
    try {
        $lad = [IO.Directory]::CreateDirectory((Join-Path $root 'lad [x]')).FullName
        $ub = [IO.Directory]::CreateDirectory((Join-Path $lad 'Packages\CanonicalGroupLimited.Ubuntu_x\LocalState')).FullName
        $dk = [IO.Directory]::CreateDirectory((Join-Path $lad 'Docker\wsl\disk')).FullName
        Set-Content -LiteralPath (Join-Path $ub 'ext4.vhdx') -Value 'x'
        Set-Content -LiteralPath (Join-Path $dk 'docker_data.vhdx') -Value 'x'
        # `lad x` is what `lad [x]` matches as a wildcard. Its disk has another
        # size, so reading it instead of the real one shows in the log. (With
        # no such sibling, -Path falls back to the literal path and hides it.)
        $decoy = [IO.Directory]::CreateDirectory((Join-Path $root 'lad x\Docker\wsl\disk')).FullName
        Set-Content -LiteralPath (Join-Path $decoy 'docker_data.vhdx') -Value ('d' * 50)
        $size = (Get-Item -LiteralPath (Join-Path $dk 'docker_data.vhdx')).Length

        $old = $env:LOCALAPPDATA
        $env:LOCALAPPDATA = $lad
        try { $found = @(Get-WslVhdxPaths -Distro Ubuntu) } finally { $env:LOCALAPPDATA = $old }
        Assert-Eq 2 $found.Count 'both disks under a bracketed LOCALAPPDATA are found'

        $script:Log = @()
        function Write-MaintLog { param($Level = 'info', $Message) $script:Log += "[$Level] $Message" }
        function Optimize-VHD { [CmdletBinding()] param($Path, $Mode) }
        function Format-Gb { param([long]$Bytes) "$Bytes B" }
        # Fed directly, so the sizing check does not depend on discovery above.
        $script:BracketDisks = @([pscustomobject]@{ Name = 'Ubuntu'; Path = (Join-Path $ub 'ext4.vhdx') },
                                 [pscustomobject]@{ Name = 'Docker'; Path = (Join-Path $dk 'docker_data.vhdx') })
        function Get-WslVhdxPaths { $script:BracketDisks }
        $err = $null
        try { Invoke-MaintCompact -DryRun } catch { $err = "$_" }
        Assert-Null $err 'sizing a bracketed vhdx path does not throw'
        Assert-Contains ($script:Log -join "`n") ("docker_data.vhdx ($size B)") 'the bracketed Docker disk is sized, not the wildcard sibling'
    } finally { Remove-TestDir $root }
}

# --- Docker trim -------------------------------------------------------------
# Compact attaches docker_data.vhdx to the WSL VM, runs fstrim on it from the
# configured distro and detaches it, all before wsl --shutdown. LOGIC-ONLY like
# the rest of this file: wsl.exe is a shadow, and the real binary's stream
# behaviour is covered by Invoke-WslNoThrow's native tests.
#
# One fake wsl.exe for every trim test. It knows exactly the argument shapes
# compact sends, records each as a short token in call order, and exits 1 on
# any other shape (recorded as UNKNOWN), so a wrong flag fails the test
# instead of passing by a too-permissive shadow (REVIEW.md, Tests).
$script:TrimName = 'wsl-maint-docker'
function Invoke-TrimScenario {
    param(
        [hashtable]$Fake = @{},
        [switch]$NoDocker,
        [switch]$DryRun,
        [string[]]$Processes = @()
    )
    $root = New-TestDir 'compact-trim'
    try {
        $ub = Join-Path $root 'ext4.vhdx'
        $dk = Join-Path $root 'docker_data.vhdx'
        Set-Content -LiteralPath $ub -Value 'aaaa'
        Set-Content -LiteralPath $dk -Value 'bbbbbbbbbb'
        $script:F = @{
            Docker      = $dk
            Running     = @(); ListExit = 0
            MountExit   = 0; MountOut   = @()
            TrimExit    = 0; TrimOut    = @("/mnt/wsl/$($script:TrimName): 12.1 GiB (12991036416 bytes) trimmed")
            UnmountExit = 0; UnmountOut = @()
        }
        foreach ($k in $Fake.Keys) { $script:F[$k] = $Fake[$k] }
        $script:Calls = @()
        $script:Log = @()
        $script:Procs = $Processes
        $script:Targets = @([pscustomobject]@{ Name = 'Ubuntu'; Path = $ub })
        if (-not $NoDocker) { $script:Targets += [pscustomobject]@{ Name = 'Docker'; Path = $dk } }

        function wsl.exe {
            [CmdletBinding()] param([Parameter(ValueFromRemainingArguments = $true)]$WslArgs)
            $a = @($WslArgs | ForEach-Object { "$_" })
            $s = $a -join ' '
            $f = $script:F
            if ($s -eq '-l --running -q') {
                $script:Calls += 'list'; $global:LASTEXITCODE = $f.ListExit; return $f.Running
            }
            if ($a.Count -eq 5 -and $a[0] -eq '--mount' -and $a[1] -eq '--vhd' -and $a[2] -ceq $f.Docker -and $a[3] -eq '--name' -and $a[4] -ceq $script:TrimName) {
                $script:Calls += 'mount'; $global:LASTEXITCODE = $f.MountExit; return $f.MountOut
            }
            if ($s -ceq "-d Ubuntu -u root -- fstrim -v /mnt/wsl/$($script:TrimName)") {
                $script:Calls += 'fstrim'
                if ($f.TrimThrow) { throw 'The term ''wsl.exe'' is not recognized' }
                $global:LASTEXITCODE = $f.TrimExit; return $f.TrimOut
            }
            if ($a.Count -eq 2 -and $a[0] -eq '--unmount' -and $a[1] -ceq $f.Docker) {
                # UnmountExit may be a list: one exit code per detach attempt.
                $i = @($script:Calls | Where-Object { $_ -eq 'unmount' }).Count
                $codes = @($f.UnmountExit)
                $script:Calls += 'unmount'
                $global:LASTEXITCODE = $codes[[Math]::Min($i, $codes.Count - 1)]
                if ($LASTEXITCODE -ne 0) { return $f.UnmountOut }
                return
            }
            if ($s -eq '--shutdown') {
                $script:Calls += 'shutdown'; $f.Running = @(); $f.ListExit = 0; $global:LASTEXITCODE = 0; return
            }
            $script:Calls += "UNKNOWN($s)"; $global:LASTEXITCODE = 1
        }
        # Invoke-Wsl as the real one behaves (log, call, throw on non-zero),
        # but ending in the fake above, so the shutdown lands in the same
        # ordered call list as the trim.
        function Invoke-Wsl {
            param($Arguments)
            $script:Log += "[info] wsl " + ($Arguments -join ' ')
            wsl.exe @Arguments
            if ($LASTEXITCODE -ne 0) { throw ("wsl exited " + $LASTEXITCODE + ": wsl " + ($Arguments -join ' ')) }
        }
        function Get-Process {
            [CmdletBinding()] param([string[]]$Name)
            foreach ($n in $Name) { if ($script:Procs -contains $n) { [pscustomobject]@{ ProcessName = $n } } }
        }
        function Optimize-VHD {
            [CmdletBinding()] param($Path, $Mode)
            $script:Calls += ('optimize ' + (Split-Path -Leaf $Path))
            # Docker's disk shrinks from 12 to 3 bytes: the one measured gain.
            if ($Path -like '*docker_data.vhdx') { Set-Content -LiteralPath $Path -Value 'b' }
        }
        function Write-MaintLog { param($Level = 'info', $Message) $script:Log += "[$Level] $Message" }
        function Get-WslVhdxPaths { param($Distro) $script:Targets }
        function Format-Gb { param([long]$Bytes) "$Bytes B" }
        function Get-FreeSpaceGb { param($DriveLetter) 100 }

        $err = $null
        try { Invoke-MaintCompact -DryRun:$DryRun } catch { $err = "$_" }
        [pscustomobject]@{ Calls = ($script:Calls -join ','); Log = ($script:Log -join "`n"); Err = $err }
    } finally { Remove-TestDir $root }
}

# (a) attach, trim, detach, then the old path: shutdown, poll, optimize both.
function Test-CompactTrimsDockerDiskBeforeShutdown {
    $r = Invoke-TrimScenario
    Assert-Null $r.Err 'a clean trim and compact does not throw'
    Assert-Eq 'list,mount,fstrim,unmount,shutdown,list,optimize ext4.vhdx,optimize docker_data.vhdx' $r.Calls 'call order: guard, attach, trim, detach, shutdown, poll, optimize x2'
    Assert-Contains $r.Log '[info] Docker: fstrim reported 12.1 GiB discarded (not space returned; see freed below)' 'the log names fstrim''s figure'
}

# (b) fstrim fails: the disk is still detached, both disks still compacted,
# and the run ends in a throw that names the trim, apart from Optimize-VHD.
function Test-FailedTrimStillDetachesAndCompactsBoth {
    $r = Invoke-TrimScenario -Fake @{ TrimExit = 1; TrimOut = @('fstrim: /mnt/wsl/wsl-maint-docker: the discard operation is not supported') }
    Assert-Eq 'list,mount,fstrim,unmount,shutdown,list,optimize ext4.vhdx,optimize docker_data.vhdx' $r.Calls 'detach, shutdown and both optimizes still run'
    Assert-NotNull $r.Err 'a failed trim reaches the exit code'
    Assert-Contains "$($r.Err)" 'Docker trim failed' 'the throw names the trim'
    Assert-NotContains "$($r.Err)" 'Optimize-VHD failed' 'and does not blame Optimize-VHD'
    Assert-Contains $r.Log '[warn] Docker trim failed: fstrim exited 1' 'the failure is a warning with the exit code'
    Assert-NotContains $r.Log 'Docker: fstrim reported' 'no success line on a failed trim'
    Assert-Contains $r.Log 'total reclaimed on C: 9 B' 'the compact still ran and measured'
}

# (c) the attach fails: nothing to trim or detach, both disks compacted, and
# the run still fails at the end. wsl.exe's own message is UTF-16LE, so the
# fake returns it NUL-interleaved and the log must show it readable.
function Test-FailedAttachSkipsTrimAndCompactsBoth {
    $msg = ('The process cannot access the file because it is being used by another process.'.ToCharArray() | ForEach-Object { "$_`0" }) -join ''
    $r = Invoke-TrimScenario -Fake @{ MountExit = -1; MountOut = @($msg) }
    Assert-Eq 'list,mount,shutdown,list,optimize ext4.vhdx,optimize docker_data.vhdx' $r.Calls 'no fstrim or detach after a failed attach; both optimizes run'
    Assert-Contains "$($r.Err)" 'Docker trim failed' 'the throw names the trim'
    Assert-Contains $r.Log '[warn] Docker trim failed: wsl --mount exited -1: The process cannot access the file' 'the warning carries wsl''s message, NULs stripped'
    Assert-Contains $r.Log 'total reclaimed on C: 9 B' 'the compact still ran'
}

# (14) An inbox WSL too old for `wsl --mount --vhd` rejects the flag. That is
# a skip with a hint to update WSL, still a failure for the exit code.
function Test-WslWithoutMountVhdWarnsAndCompactsBoth {
    $r = Invoke-TrimScenario -Fake @{ MountExit = -1; MountOut = @('Invalid command line argument: --vhd', 'Usage: wsl.exe [Argument] [Options...] [CommandLine]') }
    Assert-Eq 'list,mount,shutdown,list,optimize ext4.vhdx,optimize docker_data.vhdx' $r.Calls 'skip the trim, compact both'
    Assert-Contains $r.Log '[warn] Docker trim skipped: this WSL has no wsl --mount --vhd' 'the old WSL is named as the reason'
    Assert-Contains $r.Log 'wsl --update' 'and the way out'
    Assert-Contains "$($r.Err)" 'Docker trim' 'still a failure for the exit code'
}

# (g) the detach fails after a good trim. Whether `wsl --shutdown` drops a
# `wsl --mount` attach is not relied on: the detach is retried once after the
# shutdown. Retry works: shut down again (the retry started the VM), then
# compact both disks; the run is clean, as everything it promised happened.
function Test-FailedDetachIsRetriedAfterShutdown {
    $r = Invoke-TrimScenario -Fake @{ UnmountExit = @(1, 0); UnmountOut = @('Wsl/Service/DetachDisk/E_FAIL') }
    Assert-Eq 'list,mount,fstrim,unmount,shutdown,list,unmount,shutdown,list,optimize ext4.vhdx,optimize docker_data.vhdx' $r.Calls 'retry the detach after the shutdown, shut down again, then optimize both'
    Assert-Contains $r.Log '[warn] Docker disk detach failed: wsl --unmount exited 1: Wsl/Service/DetachDisk/E_FAIL; retrying after the shutdown' 'the first failure is a warning'
    Assert-Contains $r.Log '[info] Docker disk detached on retry' 'the retry is logged'
    Assert-Null $r.Err 'a detach that worked on retry is not a failure'
}

# Retry fails too: the Docker disk may still be attached, so it is not
# compacted, the user is told to detach it before starting Docker, and the
# run fails. The distro disk is still compacted after another shutdown.
function Test-FailedDetachRetryFailsSkipsDockerCompact {
    $r = Invoke-TrimScenario -Fake @{ UnmountExit = @(1, 1); UnmountOut = @('Wsl/Service/DetachDisk/E_FAIL') }
    Assert-Eq 'list,mount,fstrim,unmount,shutdown,list,unmount,shutdown,list,optimize ext4.vhdx' $r.Calls 'no Optimize-VHD on a disk that may still be attached'
    Assert-Contains $r.Log ('[warn] docker_data.vhdx may still be attached to WSL. Run: wsl --unmount ' + $script:F.Docker + ' before starting Docker Desktop') 'a loud warning with the exact command'
    Assert-Contains $r.Log '[warn] Docker: not compacted' 'the skip is said'
    Assert-Contains "$($r.Err)" 'Docker disk may still be attached' 'it reaches the exit code'
    Assert-Contains "$($r.Err)" ('wsl --unmount ' + $script:F.Docker) 'with the command to run'
}

# A trim call that throws instead of exiting non-zero: the detach is in a
# finally, and the throw becomes a recorded failure, not an aborted compact.
function Test-ThrowingTrimStillDetachesAndCompactsBoth {
    $r = Invoke-TrimScenario -Fake @{ TrimThrow = $true }
    Assert-Eq 'list,mount,fstrim,unmount,shutdown,list,optimize ext4.vhdx,optimize docker_data.vhdx' $r.Calls 'detach, shutdown and both optimizes after a throwing trim'
    Assert-Contains "$($r.Err)" 'Docker trim failed: fstrim did not run' 'the throw is reported as a trim failure'
}

# (d) docker-desktop in `wsl -l --running -q` (UTF-16LE, so NUL-interleaved):
# the disk is mounted there, never attach it a second time.
function Test-RunningDockerDistroRefusesTheAttach {
    $nul = ('docker-desktop'.ToCharArray() | ForEach-Object { "$_`0" }) -join ''
    $r = Invoke-TrimScenario -Fake @{ Running = @(("U`0b`0u`0n`0t`0u`0"), $nul) }
    Assert-Eq 'list,shutdown,list,optimize ext4.vhdx,optimize docker_data.vhdx' $r.Calls 'no attach while docker-desktop runs; compact goes on'
    Assert-Contains $r.Log '[warn] Docker trim skipped: Docker Desktop is running (docker-desktop distro); quit Docker Desktop' 'the warning says what to do'
    Assert-Contains "$($r.Err)" 'Docker trim failed' 'a refused trim reaches the exit code'
}

function Test-RunningDockerDesktopRefusesTheAttach {
    $r = Invoke-TrimScenario -Processes @('Docker Desktop')
    Assert-NotContains $r.Calls 'mount' 'no attach while the Docker Desktop process runs'
    Assert-Contains $r.Log '[warn] Docker trim skipped: Docker Desktop is running (process); quit Docker Desktop' 'the warning says what to do'
    Assert-Contains "$($r.Err)" 'Docker trim failed' 'a refused trim reaches the exit code'
}

# A failed `wsl -l --running -q` says nothing about docker-desktop: an
# unknown is never read as "not running" (as in Wait-WslStopped).
function Test-UnreadableRunningListRefusesTheAttach {
    $r = Invoke-TrimScenario -Fake @{ ListExit = 1 }
    Assert-NotContains $r.Calls 'mount' 'no attach when the running list cannot be read'
    Assert-Contains $r.Log '[warn] Docker trim skipped: could not list running distros (wsl -l --running -q exited 1)' 'the unknown is named'
    Assert-Contains "$($r.Err)" 'Docker trim failed' 'and reaches the exit code'
}

# (e) a box without Docker Desktop: no attach, no new warning, clean exit.
function Test-NoDockerDiskMeansNoTrimAndNoWarning {
    $r = Invoke-TrimScenario -NoDocker
    Assert-Eq 'shutdown,list,optimize ext4.vhdx' $r.Calls 'no guard listing, attach or trim without docker_data.vhdx'
    Assert-NotContains $r.Log '[warn]' 'no warning'
    Assert-Null $r.Err 'a clean run'
}

# (f) -DryRun names the three trim actions and does none of them.
function Test-DryRunOnlyNamesTheTrim {
    $r = Invoke-TrimScenario -DryRun
    Assert-Eq '' $r.Calls 'no wsl.exe or Optimize-VHD call at all'
    Assert-Contains $r.Log ('DRY would attach ' + 'docker_data.vhdx') 'attach is named'
    Assert-Contains $r.Log "DRY would run fstrim -v /mnt/wsl/$($script:TrimName) as root in Ubuntu" 'trim is named'
    Assert-Contains $r.Log 'DRY would detach docker_data.vhdx' 'detach is named'
    Assert-Null $r.Err 'a dry run does not throw'
}

# (h) "total reclaimed" is the measured file size change (9 B here), never
# fstrim's 12.1 GiB, which counts all free space on a first trim.
function Test-TotalReclaimedIgnoresFstrimFigure {
    $r = Invoke-TrimScenario
    Assert-Contains $r.Log '[info] Docker: 12 B -> 3 B (freed 9 B)' 'Docker''s freed is the measured size change'
    Assert-Contains $r.Log '[info] total reclaimed on C: 9 B' 'the total is the measured sum only'
}

Test-NonZeroExitWithEmptyStdoutIsNotStopped
Test-GenuinelyStoppedReturnsPromptly
Test-StillRunningKeepsPollingThenThrows
Test-NullInterleavedNameStillCountsAsRunning
Test-BlankAndNullOnlyOutputCountsAsStopped
Test-NonZeroExitWithContentIsAlsoInconclusive
Test-TransientFailureThenStoppedResolves
Test-GetWslVhdxPathsFindsBothDisks
Test-GetWslVhdxPathsSkipsMissingDocker
Test-GetWslVhdxPathsEmptyWhenNothingInstalled
Test-GetWslVhdxPathsThrowsOnTwoUbuntuDisks
Test-GetWslVhdxPathsIgnoresUbuntuPackageWithoutDisk
Test-GetWslVhdxPathsFollowsTheConfiguredDistro
Test-CompactWarnsWhenTheDistroDiskIsNotFound
Test-DryRunNeverShutsDownOrOptimizes
Test-MissingOptimizeVhdThrowsBeforeAnything
Test-PartialOptimizeFailureCompactsRestThenThrows
Test-BracketedLocalAppDataFindsAndSizesBothDisks
Test-CompactTrimsDockerDiskBeforeShutdown
Test-FailedTrimStillDetachesAndCompactsBoth
Test-FailedAttachSkipsTrimAndCompactsBoth
Test-WslWithoutMountVhdWarnsAndCompactsBoth
Test-FailedDetachIsRetriedAfterShutdown
Test-FailedDetachRetryFailsSkipsDockerCompact
Test-ThrowingTrimStillDetachesAndCompactsBoth
Test-RunningDockerDistroRefusesTheAttach
Test-RunningDockerDesktopRefusesTheAttach
Test-UnreadableRunningListRefusesTheAttach
Test-NoDockerDiskMeansNoTrimAndNoWarning
Test-DryRunOnlyNamesTheTrim
Test-TotalReclaimedIgnoresFstrimFigure

Write-AssertSummary
