# Compact: shut WSL down and reclaim VHDX slack. Dot-sourced by maint.ps1.
#
# Every step through the "found <name>: <path> (<size>)" logging is read-only
# (Get-ChildItem/Test-Path/Get-Item.Length). The -DryRun gate sits immediately
# before the first side-effecting call (the Docker trim's wsl --mount, else
# wsl --shutdown); nothing before that gate touches the VM or the VHDX.

function Get-WslVhdxPaths {
    # The distro disk comes from Get-DistroVhdxPath (Common.ps1), which throws
    # on two matches; none found is reported by Invoke-MaintCompact.
    param([Parameter(Mandatory)][string]$Distro)
    $paths = @()

    $disk = Get-DistroVhdxPath -Distro $Distro -Purpose 'compact'
    if ($disk) { $paths += [pscustomobject]@{ Name = $Distro; Path = $disk } }

    $docker = Join-Path $env:LOCALAPPDATA 'Docker\wsl\disk\docker_data.vhdx'
    if (Test-Path -LiteralPath $docker) { $paths += [pscustomobject]@{ Name = 'Docker'; Path = $docker } }

    $paths
}

function Wait-WslStopped {
    # No fixed `Start-Sleep -Seconds 5` after `wsl --shutdown`: exit 0 from --shutdown
    # means the shutdown was initiated, not that the VM's handle on the VHDX
    # was released; on a large disk or a loaded machine 5s is not a bound on
    # anything. Poll `wsl -l --running -q` instead until it reports nothing.
    #
    # -q ("only show distribution names") skips both the header and the
    # localised "no running distributions" message, so there is no message
    # text to match in any language. wsl.exe's stdout is UTF-16LE and
    # PowerShell's external-process capture does not decode it, so each raw
    # line arrives as characters interleaved with literal null bytes (e.g.
    # "Ubuntu" -> "U`0b`0u`0n`0t`0u`0"). Emptiness is decided structurally:
    # strip the null bytes, trim, drop blank lines, and check the count of
    # what is left - never by matching any particular string.
    param(
        # 2s poll: frequent enough to not add noticeable latency, not so tight
        # it spams wsl.exe. 60s timeout: a normal `wsl --shutdown` completes in
        # a few seconds even with a large VHDX, since it is the VM stopping,
        # not the disk being copied; 60s is a generous multiple of that, so a
        # trip here means WSL is genuinely stuck, not just "still working".
        [int]$TimeoutSeconds = 60,
        [double]$PollSeconds = 2
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $running = @('(not yet polled)')
    $pollExit = $null
    while ((Get-Date) -lt $deadline) {
        # Invoke-WslNoThrow, not a bare call: under 'Stop', PS 5.1 turns a
        # redirected stderr line into a terminating error even with 2>$null.
        $raw = Invoke-WslNoThrow @('-l', '--running', '-q') 2>$null
        $pollExit = $LASTEXITCODE
        $running = @($raw | ForEach-Object { $_ -replace "`0", '' } | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
        # A non-zero exit means this reading is inconclusive, not "nothing
        # running": wsl.exe can fail (a transient LxssManager hiccup, an RPC
        # error) with empty stdout, which would look identical to a genuinely
        # empty listing if the exit code were ignored. Only exit 0 with a
        # structurally empty listing counts as confirmed-stopped; anything
        # else - including exit 0 with content, and any non-zero exit
        # regardless of content - falls through to another poll, and
        # eventually to the timeout below if it never resolves.
        if ($pollExit -eq 0 -and $running.Count -eq 0) { return }
        Start-Sleep -Seconds $PollSeconds
    }
    if ($pollExit -ne 0) {
        throw ("Timed out after ${TimeoutSeconds}s waiting for WSL to fully shut down: the last poll (wsl -l --running -q) exited $pollExit, so its result could not be trusted. Not compacting.")
    }
    throw ("Timed out after ${TimeoutSeconds}s waiting for WSL to fully shut down (still running: " + ($running -join ', ') + "). Not compacting.")
}

# Fixed name, so the trim targets a known path (/mnt/wsl/<name>) and a leftover
# attach from a crashed run is recognisable in `mount` or `lsblk`.
$script:DockerTrimName = 'wsl-maint-docker'

function Invoke-DockerTrim {
    # Returns { Failure; DetachFailed }. Failure is $null when the disk was
    # trimmed, else a one-line reason, already logged as a warning.
    # DetachFailed: the disk may still be attached; the caller retries the
    # detach after the shutdown. Never throws for a wsl.exe failure: the
    # caller goes on to compact and fails the run at the end.
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Distro
    )
    # Guard: the disk must not be mounted twice. Docker Desktop's process is
    # what the user quits; the docker-desktop distro is what holds the disk
    # and can outlive the window for a few seconds. Never stopped for them.
    $refusal = $null
    if (@(Get-Process -Name 'Docker Desktop' -ErrorAction SilentlyContinue).Count -gt 0) {
        $refusal = 'Docker Desktop is running (process); quit Docker Desktop and run compact again'
    } else {
        # Read structurally, as Wait-WslStopped does (Pitfall 6).
        $raw = @(Invoke-WslNoThrow @('-l', '--running', '-q') 2>$null)
        $code = $LASTEXITCODE
        $running = @($raw | ForEach-Object { ("$_" -replace "`0", '').Trim() } | Where-Object { $_ -ne '' })
        if ($code -ne 0) {
            $refusal = "could not list running distros (wsl -l --running -q exited $code), so docker-desktop may hold the disk"
        } elseif ($running -contains 'docker-desktop') {
            $refusal = 'Docker Desktop is running (docker-desktop distro); quit Docker Desktop and run compact again'
        }
    }
    if ($refusal) {
        Write-MaintLog -Level warn -Message ("Docker trim skipped: " + $refusal)
        return [pscustomobject]@{ Failure = $refusal; DetachFailed = $false }
    }

    # Whole disk, no --partition: Docker's disk is a bare ext4 without a
    # partition table. Mounting runs ext4 journal recovery if Docker died
    # uncleanly, as Docker itself would on its next start.
    $out = @(Invoke-WslNoThrow @('--mount', '--vhd', $Path, '--name', $script:DockerTrimName) 2>&1)
    $code = $LASTEXITCODE
    if ($code -ne 0) {
        $text = ConvertTo-WslText $out
        # Inbox WSL before the Store package rejects the flag outright. The
        # match is on the English text; any other language falls through to
        # the plain failure below, which is skipped and reported the same way.
        if ($text -match 'Invalid command line argument:\s*--(mount|vhd)') {
            Write-MaintLog -Level warn -Message ("Docker trim skipped: this WSL has no wsl --mount --vhd; run wsl --update (" + $text + ")")
            return [pscustomobject]@{ Failure = 'this WSL has no wsl --mount --vhd (run wsl --update)'; DetachFailed = $false }
        }
        $reason = "wsl --mount exited $code" + $(if ($text) { ": $text" } else { '' })
        Write-MaintLog -Level warn -Message ("Docker trim failed: " + $reason)
        return [pscustomobject]@{ Failure = $reason; DetachFailed = $false }
    }
    $reason = $null
    $detachFailed = $false
    try {
        $out = @(Invoke-WslNoThrow @('-d', $Distro, '-u', 'root', '--', 'fstrim', '-v', "/mnt/wsl/$script:DockerTrimName") 2>&1)
        $code = $LASTEXITCODE
        $text = ConvertTo-WslText $out
        if ($code -ne 0) {
            $reason = "fstrim exited $code" + $(if ($text) { ": $text" } else { '' })
        } else {
            $figure = $text
            # "/mnt/wsl/<name>: 12.1 GiB (12991036416 bytes) trimmed". Anchored
            # on the mount path, as stderr lines can be mixed in by 2>&1.
            if ($text -match ([regex]::Escape("/mnt/wsl/$($script:DockerTrimName):") + '\s*(.+?)\s*\(\d+ bytes\) trimmed')) { $figure = $Matches[1] }
            # fstrim's own report: on a first trim it counts all free space, so
            # it says nothing about what leaves C:. "freed" after Optimize-VHD does.
            Write-MaintLog -Message ("Docker: fstrim reported " + $figure + " discarded (not space returned; see freed below)")
        }
    } catch {
        $reason = "fstrim did not run: $_"
    } finally {
        # Detach whatever the trim did. Whether `wsl --shutdown` drops a
        # `wsl --mount` attach (or WSL restores it on the next VM start) is
        # unverified, so a failed detach is retried by the caller after the
        # shutdown, never left to it.
        $detach = Invoke-DockerDetach -Path $Path
        if ($detach) {
            $detachFailed = $true
            Write-MaintLog -Level warn -Message ("Docker disk detach failed: " + $detach + "; retrying after the shutdown")
        }
    }
    if ($reason) { Write-MaintLog -Level warn -Message ("Docker trim failed: " + $reason) }
    [pscustomobject]@{ Failure = $reason; DetachFailed = $detachFailed }
}

function Invoke-DockerDetach {
    # `wsl --unmount <vhdx>`. Returns $null on success, else the reason.
    param([Parameter(Mandatory)][string]$Path)
    $out = @(Invoke-WslNoThrow @('--unmount', $Path) 2>&1)
    $code = $LASTEXITCODE
    if ($code -eq 0) { return $null }
    $text = ConvertTo-WslText $out
    "wsl --unmount exited $code" + $(if ($text) { ": $text" } else { '' })
}

function ConvertTo-WslText {
    # wsl.exe's own messages are UTF-16LE read as interleaved NULs (Pitfall 6);
    # a Linux tool's output through it is not. Strip NULs either way and join
    # the non-blank lines into one log-friendly line.
    param($Lines)
    (@($Lines | ForEach-Object { ("$_" -replace "`0", '').Trim() } | Where-Object { $_ -ne '' }) -join ' ')
}

function Stop-WslForCompact {
    Write-MaintLog -Message 'shutting WSL down'
    Invoke-Wsl @('--shutdown')
    Write-MaintLog -Message 'waiting for WSL to release its VHDX handles'
    Wait-WslStopped
    Write-MaintLog -Message 'WSL fully stopped'
}

function Invoke-MaintCompact {
    param([switch]$DryRun)

    if (-not (Get-Command Optimize-VHD -ErrorAction SilentlyContinue)) {
        throw "Optimize-VHD is unavailable. Enable the Hyper-V PowerShell module."
    }

    $distro = (Get-MaintConfig).Distro
    $targets = Get-WslVhdxPaths -Distro $distro
    if (-not $targets) { throw "No WSL VHDX files found." }
    if (-not @($targets | Where-Object { $_.Name -eq $distro })) {
        Write-MaintLog -Level warn -Message "no disk found for distro $distro (WSL registry or %LOCALAPPDATA%\Packages); only the disks listed below are compacted"
    }

    foreach ($t in $targets) {
        Write-MaintLog -Message ("found " + $t.Name + ": " + $t.Path + " (" + (Format-Gb (Get-Item -LiteralPath $t.Path).Length) + ")")
    }

    $docker = @($targets | Where-Object { $_.Name -eq 'Docker' })

    if ($DryRun) {
        if ($docker) {
            $dp = $docker[0].Path
            Write-MaintLog -Message ("DRY would attach docker_data.vhdx at /mnt/wsl/$script:DockerTrimName (wsl --mount --vhd $dp --name $script:DockerTrimName), unless Docker Desktop is running")
            Write-MaintLog -Message ("DRY would run fstrim -v /mnt/wsl/$script:DockerTrimName as root in $distro")
            Write-MaintLog -Message ("DRY would detach docker_data.vhdx (wsl --unmount $dp)")
        }
        Write-MaintLog -Message 'DRY would run wsl --shutdown then Optimize-VHD on the above'
        return
    }

    # Docker trim: Docker's disk mounts without discard, so its freed blocks
    # stay allocated until something trims them; Optimize-VHD alone returned
    # 0.03 GB of 13 on 2026-12-15. Attached and detached before the shutdown.
    $trimFailure = $null
    $trim = $null
    if ($docker) {
        $trim = Invoke-DockerTrim -Path $docker[0].Path -Distro $distro
        $trimFailure = $trim.Failure
    }

    Stop-WslForCompact

    # A detach that failed before the shutdown is retried once now. The retry
    # starts the VM again, so it is shut down again either way. If the retry
    # fails too, Docker's disk may still be attached (or be re-attached on
    # the next VM start): it is not compacted, and the user is told to
    # detach it before Docker Desktop mounts it a second time.
    $stillAttached = $null
    if ($trim -and $trim.DetachFailed) {
        $dp = $docker[0].Path
        $retry = Invoke-DockerDetach -Path $dp
        if ($retry) {
            $stillAttached = $dp
            Write-MaintLog -Level warn -Message ("docker_data.vhdx may still be attached to WSL. Run: wsl --unmount " + $dp + " before starting Docker Desktop (retry: " + $retry + ")")
        } else {
            Write-MaintLog -Message 'Docker disk detached on retry'
        }
        Stop-WslForCompact
    }

    $totalFreed = 0
    $failed = @()
    foreach ($t in $targets) {
        if ($stillAttached -and $t.Name -eq 'Docker') {
            Write-MaintLog -Level warn -Message 'Docker: not compacted, its disk may still be attached to WSL'
            continue
        }
        $before = (Get-Item -LiteralPath $t.Path).Length
        try {
            Optimize-VHD -Path $t.Path -Mode Full -ErrorAction Stop
        } catch {
            # Do not let this failure hide inside a clean-looking summary: record
            # it and keep going so the other VHDX still gets compacted, but the
            # function throws at the end so the caller's exit code reflects it.
            Write-MaintLog -Level warn -Message ($t.Name + ": Optimize-VHD failed: " + $_)
            $failed += $t.Name
            continue
        }
        $after = (Get-Item -LiteralPath $t.Path).Length
        $freed = $before - $after
        $totalFreed += $freed
        Write-MaintLog -Message ($t.Name + ": " + (Format-Gb $before) + " -> " + (Format-Gb $after) + " (freed " + (Format-Gb $freed) + ")")
    }

    Write-MaintLog -Message ("total reclaimed on C: " + (Format-Gb $totalFreed))
    Write-MaintLog -Message ("C: free now " + (Get-FreeSpaceGb -DriveLetter 'C') + " GB")

    # One throw naming every failure, the trim apart from Optimize-VHD: a run
    # that left Docker's disk untrimmed returned less than it could.
    $problems = @()
    if ($trimFailure) {
        $problems += ("Docker trim failed: " + $trimFailure + ". Docker's disk was compacted without a trim, so space Docker freed but never trimmed is still inside it; run compact again to return it.")
    }
    if ($stillAttached) {
        $problems += ("Docker disk may still be attached to WSL and was not compacted: run wsl --unmount " + $stillAttached + " before starting Docker Desktop.")
    }
    if ($failed.Count -gt 0) {
        $problems += ("Optimize-VHD failed for: " + ($failed -join ', ') + ". WSL was already shut down; the listed VHDX(es) were not compacted.")
    }
    if ($problems.Count -gt 0) { throw ($problems -join ' ') }
}
