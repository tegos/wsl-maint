# wsl-maint

Terms for how the cleaner decides what to delete and how it reports what it freed.

## Language

- **Rule**: one line of `rules.conf`: a path, a policy, its argument, and whether `clean` runs it unasked (`auto`).
- **Policy**: how a rule picks its targets under the path: `purge`, `age`, `keep-newest`, `pw-orphan`, `vacuum`.
- **Size**: disk usage of a path, the blocks it occupies on disk, not its apparent length. A sparse file counts only its allocated blocks; a tree of tiny files counts a whole block per file. Estimate, freed, `audit` SIZE and the saved `size.*` baselines are all sizes in this sense.
- **Estimate**: bytes a rule would free, measured before anything is deleted. A target a process holds open is left out, as clean keeps it. What `audit` and `clean --dry-run` report. A rule whose targets could not be enumerated has no estimate: `audit` shows `?`, not 0, leaves it out of a TOTAL marked partial and exits 1.
- **Freed**: bytes a rule actually reclaimed, measured after it ran. Never an estimate; a refused or half-deleted target counts only what left the disk.
- **Rule run**: one rule planned (targets enumerated and sized once) and then applied, yielding both its estimate and what it freed.
- **App junk**: files apps leave under `%LOCALAPPDATA%` and recreate when needed (crash dumps, cached updater installers). `winclean` deletes the ones matching its patterns and untouched for `winclean_age` days; files only, never through a junction.
- **NVIDIA driver cache**: `%ProgramData%\NVIDIA Corporation\NVIDIA App\UpdateFramework\ota-artifacts`, where NVIDIA App keeps downloaded driver installers and the files unpacked from them. A built-in `winclean` target with the same rules as **App junk** (files only, never through a junction), walked to any depth, except that the age gate applies per driver package folder, by the newest CreationTime or LastWriteTime of any file in it, so a package goes whole or not at all; a loose file in the cache root is judged by its own newest of the two (App junk uses LastWriteTime only, because unpacked driver files keep old build timestamps); its freed bytes have their own log line.
- **Docker trim**: the step of `compact` before `wsl --shutdown` that attaches `docker_data.vhdx` to the WSL VM, runs `fstrim` on it as root from the configured distro and detaches it, so `Optimize-VHD` can return the blocks Docker freed. Skipped when Docker Desktop runs. fstrim's figure is logged but never counted as freed; Docker's freed is still the vhdx size before minus after `Optimize-VHD`.
- **Component store cleanup**: `winclean -Dism` only. DISM's `/StartComponentCleanup` on the Windows component store (WinSxS), run when DISM's own analysis recommends it and never while a reboot is pending. Never `/ResetBase`. Its gain is C: free space measured before and after the step, not DISM's figure.
