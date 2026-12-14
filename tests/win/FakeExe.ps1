# A REAL native stand-in for wsl.exe (or, with -Name, any other exe such as
# dism.exe). Dot-sourced by
# test files; not a Test-*.ps1, so Run.ps1 does not pick it up on its own.
#
# Why this exists: a shadowed `function wsl.exe` is not a native process, so
# its output never goes through PowerShell 5.1's native stderr wrapping (see
# the header of Run.ps1). The exe built here IS a native process, so a test
# that runs code against it under $ErrorActionPreference = 'Stop' sees the
# real NativeCommandError hazard. It is compiled at test time with the
# in-box Add-Type, so there is no binary in the repo and no new dependency.
#
# The exe is scripted through two environment variables, read on every run:
#   FAKE_EXE_SCRIPT  path to a file of lines, replayed in order:
#                      out:<text>   -> one stdout line
#                      err:<text>   -> one stderr line
#                      exit:<n>     -> the process exit code (default 0)
#                    Any of these may carry a [<text>] prefix, which keeps the
#                    line only for a run whose argv contains <text>
#                    (case-insensitive), so one script can answer two calls
#                    differently: [/StartComponentCleanup]exit:5.
#   FAKE_EXE_MARKER  path of a file the exe appends its argv to, one line per
#                    run. A test asserts on it to prove the fake ran, not the
#                    real binary further down PATH.
#
# IMPORTANT for callers: do not define a `function wsl.exe` in the scope that
# runs against the fake. A Function outranks an Application in command
# resolution and would hide the exe, silently turning a real-process test
# back into a shadowed one. Invoke-WithFakeExe refuses to run the script
# block unless wsl.exe resolves into the fake's dir, so that mistake (or a
# PATH that still picks the real wsl.exe) throws instead of passing.

$script:FakeExeSource = @'
using System;
using System.IO;
public static class FakeExe {
    public static int Main(string[] args) {
        string marker = Environment.GetEnvironmentVariable("FAKE_EXE_MARKER");
        if (!String.IsNullOrEmpty(marker)) {
            File.AppendAllText(marker, String.Join(" ", args) + Environment.NewLine);
        }
        int code = 0;
        string script = Environment.GetEnvironmentVariable("FAKE_EXE_SCRIPT");
        if (String.IsNullOrEmpty(script) || !File.Exists(script)) { return code; }
        string argv = String.Join(" ", args);
        foreach (string raw in File.ReadAllLines(script)) {
            string line = raw;
            if (line.StartsWith("[")) {
                int close = line.IndexOf(']');
                if (close < 0 || argv.IndexOf(line.Substring(1, close - 1), StringComparison.OrdinalIgnoreCase) < 0) { continue; }
                line = line.Substring(close + 1);
            }
            if (line.StartsWith("out:")) { Console.Out.WriteLine(line.Substring(4)); Console.Out.Flush(); }
            else if (line.StartsWith("err:")) { Console.Error.WriteLine(line.Substring(4)); Console.Error.Flush(); }
            else if (line.StartsWith("exit:")) { code = Int32.Parse(line.Substring(5)); }
        }
        return code;
    }
}
'@

# Compiles the fake into a fresh temp dir as $Name (wsl.exe unless the caller
# picks another exe name), runs it once, and
# returns the dir. Throws if the in-box compiler is unavailable, or if the
# compiled exe is not allowed to start (Smart App Control / WDAC blocks a
# fresh unsigned exe: "An Application Control policy has blocked this file"),
# after removing the dir; callers turn that into a skip, not a failure.
# Without the probe a blocked fake read as every native test failing.
function New-FakeNativeExe {
    param([string]$Name = 'wsl.exe')
    $dir = New-TestDir 'fake-exe'
    $exe = Join-Path $dir $Name
    $prevScript = $env:FAKE_EXE_SCRIPT
    $prevMarker = $env:FAKE_EXE_MARKER
    try {
        Add-Type -TypeDefinition $script:FakeExeSource -OutputAssembly $exe -OutputType ConsoleApplication
        $env:FAKE_EXE_SCRIPT = ''
        $env:FAKE_EXE_MARKER = ''
        & $exe | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "the fake exe exited $LASTEXITCODE on its probe run" }
    } catch {
        Remove-TestDir $dir
        throw
    } finally {
        $env:FAKE_EXE_SCRIPT = $prevScript
        $env:FAKE_EXE_MARKER = $prevMarker
    }
    $dir
}

function Get-FakeExeMarkerPath {
    param([Parameter(Mandatory)][string]$Dir)
    Join-Path $Dir 'marker.txt'
}

# Runs $Script with $Dir first on PATH and the fake scripted by $Lines.
# Throws a TEST GUARD before running $Script if $Name (wsl.exe by default)
# does not resolve into $Dir. PATH and both env vars are restored in
# finally, so a throwing assertion cannot leak the fake into the next test.
# Returns whatever $Script returns.
function Invoke-WithFakeExe {
    param(
        [Parameter(Mandatory)][string]$Dir,
        [string[]]$Lines = @(),
        [Parameter(Mandatory)][scriptblock]$Script,
        [string]$Name = 'wsl.exe'
    )
    $prevPath = $env:PATH
    $prevScript = $env:FAKE_EXE_SCRIPT
    $prevMarker = $env:FAKE_EXE_MARKER
    $scriptFile = Join-Path $Dir 'script.txt'
    $markerFile = Get-FakeExeMarkerPath $Dir
    try {
        Set-Content -LiteralPath $scriptFile -Value $Lines
        if (Test-Path -LiteralPath $markerFile) { Microsoft.PowerShell.Management\Remove-Item -LiteralPath $markerFile -Force }
        $env:FAKE_EXE_SCRIPT = $scriptFile
        $env:FAKE_EXE_MARKER = $markerFile
        $env:PATH = "$Dir;$prevPath"
        $source = (Get-Command $Name).Source
        if (-not "$source".StartsWith($Dir, [StringComparison]::OrdinalIgnoreCase)) {
            throw "TEST GUARD: $Name resolved to '$source', not the fake in $Dir; refusing to run"
        }
        & $Script
    } finally {
        $env:PATH = $prevPath
        $env:FAKE_EXE_SCRIPT = $prevScript
        $env:FAKE_EXE_MARKER = $prevMarker
    }
}

# The argv lines the fake recorded during the last Invoke-WithFakeExe, or an
# empty string if it never ran.
function Get-FakeExeCalls {
    param([Parameter(Mandatory)][string]$Dir)
    $markerFile = Get-FakeExeMarkerPath $Dir
    if (Test-Path -LiteralPath $markerFile) { (Get-Content -LiteralPath $markerFile) -join "`n" } else { '' }
}
