# AGENTS.md

Instructions and conventions for AI coding agents working in **DupeLocatR**.

## Required Post-Change Workflow

Whenever you finish making changes in this repository:

1. **Verify**:
   - Run a PowerShell 5.1 AST parse check on `DupeLocatr.ps1`:
     ```powershell
     $e=$null; $t=$null
     [System.Management.Automation.Language.Parser]::ParseFile(".\DupeLocatr.ps1", [ref]$t, [ref]$e) | Out-Null
     if ($e.Count -gt 0) { $e; exit 1 }
     ```
   - Smoke-test `dlr` (including piped/non-interactive execution and drive-root/trailing-slash paths).
2. **Update local Scoop install** so the global `dlr` command immediately runs the latest local scripts:
   ```powershell
   $scoopCurrent = Join-Path $env:USERPROFILE "scoop\apps\dupelocatr\current"
   if (Test-Path -LiteralPath $scoopCurrent) {
       Copy-Item -LiteralPath ".\DupeLocatr.ps1" -Destination (Join-Path $scoopCurrent "DupeLocatr.ps1") -Force
       Copy-Item -LiteralPath ".\dlr.cmd"        -Destination (Join-Path $scoopCurrent "dlr.cmd")        -Force
   }
   ```
   - Do **not** edit `scoop/dupelocatr.json` or publish a GitHub release unless explicitly requested.
3. **Commit locally to git** with a clean **1–2 line commit message** (e.g. `feat: ...`, `fix: ...`, `docs: ...`, `chore: ...`):
   - Stage only relevant tracked/new repo files (never commit test logs, `.zip` builds, `.dupelocatr.*`, or `encounted_duplicates/`).
   - Do **not** `git push` unless the user explicitly asks to push or publish a release.

## Repository Overview

- `DupeLocatr.ps1` — Main Windows PowerShell 5.1 duplicate finder (3-stage pipeline: size grouping -> tiered 64 KB sampling -> full MD5/SHA256 hash).
- `dlr.cmd` — CLI shim installed on `PATH` by Scoop/winget (`dlr [folder] | help`).
- `Run_DupeLocatr.bat` — Double-click Windows launcher.
- `make-release-zip.ps1` — Packages `DupeLocatr.ps1` + `dlr.cmd` into `DupeLocatR-<version>.zip` and outputs SHA-256.
- `scoop/dupelocatr.json` & `winget/manifests/...` — Distribution manifests pointing to tagged GitHub releases.

## Technical Notes & Pitfalls

- **PowerShell 5.1 compatibility**: Scripts run on `powershell.exe` (Windows PowerShell 5.1). Do not use PowerShell 7+ syntax (`??`, `?:`, `&&`, `ConvertFrom-Json -AsHashtable`).
- **PS 5.1 1-element array unwrapping**: Returning a 1-element array or using `$x = if (...) { @() } else { @($r) }` unwraps to a scalar `[PSCustomObject]` (whose `.Count` is `$null`). Always normalize with `if ($null -eq $x) { $x = @() } else { $x = @($x) }`.
- **Batch trailing-backslash escaping**: Drive roots (`D:\`) and paths ending with `\` escape the closing quote (`"D:\"` -> `D:"`) under `CommandLineToArgvW`. Both `dlr.cmd` and `Run_DupeLocatr.bat` collapse repeated trailing backslashes and escape a trailing `\` as `\\` before passing `-Path "%TARGET%"`.
- **No `Write-Progress` / no per-file runspaces**: `Write-Progress` overwrites the ASCII banner and adds overhead; use `Write-InlineProgress` / `Complete-InlineProgress`. `Invoke-DlrParallelStage` uses `<= MaxThreads` persistent runspace workers draining a `ConcurrentQueue` (never spawn one `[powershell]` instance per file).
- **Hidden config & resume cache**: Per-folder progress is stored in `.dupelocatr.json` (folder states) and `.dupelocatr.cache` (TSV hash/sample cache), both marked `Hidden`. Always strip `Hidden` before overwriting on Windows (`Write-HiddenUtf8Lines` / `Save-DlrCache`).
- **Redirected console safety**: Guard `[Console]::ReadKey`, `[Console]::CursorVisible`, `[Console]::WindowWidth`, and `\r` progress output behind `[Console]::IsInputRedirected` / `[Console]::IsOutputRedirected` checks so piped/automated tests still work cleanly.
