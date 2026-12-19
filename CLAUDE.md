# Project Instructions

## Pushing from a machine with no GitHub login

When `gh auth status` says not logged in (every freshly formatted PC), push with the `GH_TOKEN`
line of `Z:\secrets.txt`. **Never print, echo, log or write the token anywhere** (no
`Get-Content` of the file, no token in a command line, URL, remote, git config or commit). Read
it straight into the process environment, use it, and remove it:

```powershell
$env:GH_TOKEN = ((Get-Content -LiteralPath 'Z:\secrets.txt' | Where-Object { $_ -match '^\s*GH_TOKEN\s*=' } | Select-Object -First 1) -replace '^\s*GH_TOKEN\s*=\s*','').Trim().Trim('"')
try { git -c credential.helper= -c "credential.helper=!gh auth git-credential" push origin HEAD:main }
finally { Remove-Item Env:GH_TOKEN -ErrorAction SilentlyContinue }
```

To see what `secrets.txt` holds, list key **names** only, never values.

## Script Requirements

When creating or editing any script file (`.bat`, `.cmd`, `.ps1`), ALWAYS include auto-elevation to Administrator at the top.

### For .bat and .cmd files:
```batch
@echo off
:: Auto-elevate to Administrator
net session >nul 2>&1
if %errorlevel% neq 0 (
    powershell -Command "Start-Process '%~f0' -Verb RunAs"
    exit /b
)
```

### For .ps1 files:
```powershell
# Auto-elevate to Administrator
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Start-Process PowerShell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`"" -Verb RunAs
    exit
}
```

## Checklist
- [x] Every script must auto-elevate to admin
- [x] Scripts must be unattended (no pauses) - they should close automatically when finished
- [x] Install with winget (machine scope wherever the package has a machine installer), Scoop
  `install -g` only for tools that have no installer, and npm for the CLIs. Chocolatey is not
  used any more (2026-12-01). Install for every account, never into one user's profile, unless
  the app has no machine installer (then it is named as a per-user exception)
- [x] **`.v` is auto-updated** by the pre-commit git hook (`.githooks\pre-commit`). The hook only
  runs once `core.hooksPath = .githooks` is set, and no clone carries that setting. So `.v` stood
  still from 2026-10-18 to 2026-11-29, unnoticed. Step 0 (`Enable-PCSetupGitHooks`, for the
  checkout it runs from and `Documents\PCSetup`) and `tests\run-tests.ps1` (for its own checkout)
  now set it. A fresh clone that has run neither still needs
  `git config core.hooksPath .githooks` once.

## Script Conventions (all `.bat` setup scripts)

Every numbered script (plus `optional/setup-work.bat`) follows the same shape. When editing or
adding one, keep all five:

1. **`set "PSModulePath="` inside `setlocal`, before invoking `powershell`.** The `.bat` files spawn
   `powershell.exe`, which inherits the caller's environment — and WezTerm's default shell is PS7.
   Windows PowerShell then finds the Core-only `Microsoft.PowerShell.Utility`/`.Security`/`.Archive`
   under the PS7 module dirs *first* and refuses to load them, so `Get-FileHash`,
   `Set-ExecutionPolicy`, `Invoke-WebRequest`, `Expand-Archive`, `Add-MpPreference` and
   `Get-AppxPackage` all vanish. Symptom: the script only fails when launched from a pwsh terminal.
2. **Redirection first on every generated line: `>>"%SCRIPT%" echo ...`.** Written the other way
   round, a line ending in a *standalone* digit is parsed as a file-handle redirect — that silently
   ate `$maxAttempts = 3` in `3-setup-node.bat`. Only a standalone digit triggers it (`-bor 3072>>`
   is fine because `2` follows `7`, not a space).
3. **Check → act → verify → record.** Ask the package manager whether the thing is installed, act
   only if not, then *re-check* rather than trusting an exit code. Failures go into a `$failures`
   list and the script exits non-zero listing them.
4. **Never `throw` past a single item.** One failed download must not abort the rest of the script.
5. **Resolve paths, don't hardcode them.** Git, Steam and friends moved into Scoop and back out
   to `C:\Program Files\...`; resolve through the registry or the package manager, then the
   default folder.
6. **`.bat`/`.cmd` files must be CRLF; `.sh` must be LF.** Both directions are pinned in
   `.gitattributes`, because `* text=auto` alone leaves it to whatever `core.autocrlf` a fresh
   clone happens to have. An LF `.bat` fails with `The system cannot find the batch label
   specified` — `goto` stops working while ordinary lines still run, so it looks like a logic bug
   rather than an encoding one. Eleven tracked `.bat` files were LF before this was pinned. Editors
   and tools that write LF (including agents) reintroduce it silently: check with
   `git ls-files '*.bat' | ...` or just look for lone `\n`.
7. **Every choice is a menu at the start; after it, the script runs alone (2026-12-02, the owner's
   rule, for every new script and any option added to an old one).** Ask everything up front,
   then do the work without asking again. In practice:
   - **One menu phase, first.** It comes right after elevation and the log start, before any
     install, download or change. Nothing after it may ask: no `Read-Host`, `pause`, `set /p`,
     confirmation, message box, or "press a key". Questions that depend on what the script finds
     (drives, installed copies, existing files) are answered in that same phase, after a
     read-only scan. Their answers are never asked half way through the work.
   - **Use the shared menus.** Use `Show-Checklist` from `sources\console-menu.ps1` for
     multi-select, and the arrow menu pattern from `sources\profile-folders-menu.ps1` for a single
     choice. Both are timed: 15 s, the first key switches to 60 s. When the timer runs out, the
     **default** is taken, never the highlighted item. Print the plan (what will happen with the
     current choices) above the menu, as step 5 does.
   - **Every option has a default that is safe unattended,** so a run nobody watches still
     finishes. Without an interactive console (`Test-InteractiveConsole` false: CI, PowerShell
     Direct, redirected input) or with `PCSETUP_NO_MENU=1`, the defaults are taken without
     waiting.
   - **Every option also has a parameter or environment variable** that skips its menu.
     `run-all`, the tests and other scripts set the choice this way.
   - Secrets and credentials are never asked for in a menu. They come from `.secrets`. A missing
     one is a failure that names the key.

   - **In `run-all` every menu comes before the first script.** A script with a menu carries the
     marker line `:: pcsetup-asks-first`. `run-all.bat` first calls each marked script with
     `PCSETUP_ASK_ONLY=1`. The script shows only its menu, appends its answers as
     `PCSETUP_<NAME>=value` to `%PCSETUP_CHOICES%`, and returns without changing anything.
     `run-all` then loads those lines (only `PCSETUP_` keys) into the environment, logs them, and
     runs everything. Each script finds its answer and asks nothing. An unmarked script is never
     called in that phase, because it would ignore the flag and do its work. Current answers:
     `PCSETUP_OWNERSHIP_DRIVES` (`D:,E:` or `NONE`, step 0.1) and `PCSETUP_PROFILE_ACTION`
     (`MOVE`/`SKIP`) + `PCSETUP_PROFILE_DRIVE` (step 5). Run alone, a script still shows its menu
     itself. Tested in `setup.tests.ps1` (`run-all`) with fake scripts.

   Steps 0.1 and 5 are the reference implementations. An installer that pops its own question
   mid-run (Mudfish's driver step) does not belong in an unattended script; it goes to
   `optional\setup-optional-software.bat`.

### Ownership and self-verification (2026-11-30, the owner's rule)

Every file is independent: it runs on its own, does **one** job, and verifies that what it
installed or configured really ended up right, so later files can trust it. Concretely:
- **One owner per thing.** Nothing is installed or configured by two files. If a script needs
  something another script owns, it **checks** for it and fails with a pointer to that script. It
  does not install it "just in case".

  | Thing | Owner |
  |---|---|
  | winget (App Installer), Git, gh (MSI), 7-Zip (MSI, also Scoop's extractor), Scoop + the `extras`/`versions`/`java`/`nerd-fonts` buckets, the machine PATH order, Python, VC++ (Microsoft's installers), .NET 8/9 runtimes, Java, nvm-windows 2.x + Node.js (per user) + the machine npm prefix `C:\ProgramData\npm`, WSL + Ubuntu + `.wslconfig`, power settings + the 90 % CPU cap (laptops only), the ACL of `C:\ProgramData\PCSetup` | step 0 |
  | ownership of every drive except Windows' | 0.1 |
  | cloudflared (winget MSI), the GUI apps, Docker Desktop | 2 |
  | the npm CLIs (codex, copilot, pnpm) | 3 |
  | the game launchers and tools (Steam, Epic, Prism, CurseForge, PURPLE, XIVLauncher, TexTools, FFLogs; no Scoop `games` bucket any more) | 6 |
  | execution policy (LocalMachine + CurrentUser) | 4 |
  | `PCSETUP_DOCUMENTS` (on every run, moved or not) and the private ACL of the relocated profile | 5 |
  | the Windows AI options (`$Win11DebloatAiOptions`) | 99; 11 leaves them out of its defaults |
  | the ACL of `C:\PCSetup-logs` | `sources\start-log.ps1` (and its inline copy in `remote-call.ps1`) |
  | fetching the repo and running `run-all.bat` | `remote-call.ps1`, with no CI install path |

  Chocolatey belongs to nobody: it is neither installed nor used since 2026-12-01, and step 0
  retires it when an older run left it (see `0-init-prereqs.bat`). Node comes from nvm again since
  2026-12-02 (see the nvm notes under step 0).
- **A failure is anything not in the state the script promised.** A yellow "skipping" that leaves
  something uninstalled is a failure that names the way out. The few deliberate exceptions are:
  - a pending reboot;
  - Chrome as default browser (Windows blocks it);
  - AdGuard's network driver (only its own window can change it);
  - .NET 3.5 (nothing depends on it);
  - plugins no repo lists.
- **A check that could not run is a failure, not a pass.** This covers a Driver Booster scan that
  could not query tasks or WMI, unreadable winget or npm output, and Appx enumeration that
  is unavailable.
- **Collect helper results with `@(...)`; helpers return unrolled.** See `sources\win11debloat.ps1`.
- **Every account, no portables (2026-12-01, the owner's rule).** A tool is installed once for
  the whole PC (winget `--scope machine`, an MSIX provisioned for all users, `scoop install -g`),
  and a per-user copy left by an older run is migrated: closed, uninstalled from the user scope,
  installed machine-wide, verified. A same-package MSIX is provisioned rather than uninstalled,
  because uninstalling it deletes the app's data. The per-user exceptions are the apps with no
  machine installer at all: Telegram, 2FAGuard (only a portable zip), Stremio (per-user Nullsoft installer), Spotify (Store),
  Prism Launcher, XIVLauncher, FFLogs, Re:MakePlace and the Unlock PDF shortcuts (the jar lives
  in the private Documents). Each one is named where it is installed. **Node.js is one too since
  2026-12-02**: it comes from nvm-windows 2.x, whose free build installs only per user (see step 0).
- **No UAC prompt once the run has started (2026-12-01, the owner's rule).** The run elevates
  once, at the start; every install and uninstall after that uses those rights. Never drop to an
  unelevated process to install or remove something: the first version of the per-user migration
  ran `winget uninstall --scope user` unelevated (through a `RunLevel Limited` task, because winget
  refuses it elevated with "The package installed for user scope cannot be uninstalled when
  running with administrator privileges") and WinSCP's uninstaller then asked for admin rights -
  a prompt nobody answers in an unattended run. A per-user copy is now removed by
  `Invoke-UserUninstall` (`sources\winget-scope.ps1`): the app's own silent uninstaller from its
  HKCU entry (`QuietUninstallString`; Inno `/VERYSILENT /SUPPRESSMSGBOXES /NORESTART`, Squirrel
  `--uninstall -s`, NSIS `/S`, MSI `msiexec /x /qn`; a winget portable is just files), started
  from the elevated process, which still runs as this account and so removes this account's copy.
  An uninstaller with no known silent form is not started, and when winget's (possibly cut) name
  matches more than one uninstall entry by prefix, none is touched - an app nobody asked to
  migrate must not be removed. Scripts 2, 6 and `setup-work` use it;
  `setup.tests.ps1` ("no UAC prompt once the run has started") fails on a `RunLevel Limited` task
  or a `winget uninstall --scope user` anywhere outside the tests.
- **Folders that hold logs, installers or what is on every PATH are not writable by other
  accounts.** `C:\` and `C:\ProgramData` give Users or Authenticated Users write/modify on every
  new folder, so `C:\PCSetup-logs` and `C:\ProgramData\PCSetup` are Administrators + SYSTEM only,
  `C:\ProgramData\npm` adds Users read/execute, and the relocated profile (script 5) and
  `C:\MINION` (restore-ffxiv) are SYSTEM + Administrators + the owner. Each is read back with
  `Get-Acl`, by SID, never by localized name.

The audit that produced these fixes covered every numbered script, `run-all`, `remote-call`,
`update-all` and the `sources\` they call. They were verified by parsing every generated script
under 5.1 and by a full `run-all.bat` on this machine.

### CMD escaping inside generated lines — the rules that actually apply

These bit repeatedly and are not intuitive:

| Situation | Behaviour |
|---|---|
| `^` before `&` `|` `<` `>` **outside** double quotes | escape is consumed → literal character. Correct. |
| `^` **inside** double quotes | *not* consumed — `"Settings ^> Apps"` prints a literal caret, and `"... ^&^& ..."` stores literal carets |
| `>` `&` inside double quotes | already literal; no escape needed |
| `%` | always needs `%%` (`%%V` to emit `%V`) |
| `\|` of a regex alternation in a PowerShell **single**-quoted string (`'a\|b'`) | CMD does not know PowerShell quotes: outside double quotes it is a pipe. `'No installed package\|No available upgrade'` split the line and CMD ran `No` (2026-11-30, `update-all.bat`). Needs `^\|` |
| standalone digit before `>`/`>>` | parsed as a file handle |

Quote **parity** decides which case applies, and it differs line by line — the same `^&^&` came
through intact in one command string and as literal carets in the next. When a value must contain
`&` or `"`, build it in PowerShell (`([char]38).ToString() * 2`, `([char]34).ToString()`) so no
special character ever reaches CMD's parser.

> **Registry values must not be written from the batch layer.** In `9-context-menu-take-ownership.bat`
> the `&&` in the Take Ownership command fell outside the quotes at CMD level, so the line was split
> and `reg.exe` stored a **truncated** command — Take Ownership ran `takeown` and never `icacls`,
> leaving permissions half-applied. Verified against the live registry: the installed values
> contained no `icacls` at all. `reg.exe` called from PowerShell is no better (it drops empty-string
> args, so `/d ""` for `HasLUAShield` fails with "Invalid syntax", and it mangles embedded quotes),
> and the PowerShell registry provider treats the file-class key named `*` as a wildcard and hangs
> enumerating HKCR. Use the .NET API — `[Microsoft.Win32.Registry]::ClassesRoot.CreateSubKey(...)`
> and `.SetValue(...)` take the string verbatim with no parser in between.

> **The generated script runs under Windows PowerShell 5.1, so test it there — not in pwsh.**
> `Group-Object -Property Name` over an array of **hashtables** returns one group per distinct name
> in PowerShell 7, but a **single** group in 5.1 (it does not resolve hashtable keys as properties).
> In `5-move-profile-folders.bat` that meant the move loop processed only Desktop while the registry
> below repointed all 11 folders — files left behind on the old drive with nothing pointing at them.
> It looks correct when checked by hand in pwsh. Dedupe with an explicit `$seen = @{}` set instead.

### Per-script notes from the audit

- **`4-fix-execution-policy.bat`** — **`Set-ExecutionPolicy` throws `Security error.` while still
  writing the value.** Observed on this machine during a full `run-all.bat` run: the script caught
  the exception, `exit 1`, and was reported as a failure — yet `HKCU\...\PowerShell\1\ShellIds`
  held `RemoteSigned` immediately afterwards. The `catch` now logs and **falls through to the
  verification** instead of trusting the exception, which is the same check-act-*verify* rule the
  rest of the repo follows. Reproduce by setting the 5.1 CurrentUser scope to `Bypass` and running
  the script; it throws every time and still exits 0 now.
  Also note **Windows PowerShell and PowerShell 7 keep separate CurrentUser policies** — 5.1 uses
  `HKCU:\Software\Microsoft\PowerShell\1\ShellIds\Microsoft.PowerShell`, PS7 does not (that key is
  absent for it) and reports its own value. Setting the policy from a pwsh prompt changes a scope
  this script never reads, so "verifying" that way proves nothing. Use
  `powershell -NoProfile -Command "Get-ExecutionPolicy -Scope CurrentUser"`.
- **`4-fix-execution-policy.bat`** — sets **LocalMachine and CurrentUser** to `RemoteSigned`
  (2026-12-01; CurrentUser alone left every other account on the default). LocalMachine is what a
  new account starts with; CurrentUser is kept so an older per-user value (`Bypass` on this PC)
  cannot hold this account back. Each scope is verified, and the script reports the **effective**
  policy, since a Group Policy scope outranks both and the write can succeed while the effective
  policy stays Restricted. It is the **only** script that sets the execution policy. Until
  2026-11-30 `2-setup-windows.bat` also set CurrentUser and LocalMachine to `Bypass`, unchecked,
  so two scripts disagreed about one setting. That was removed under the one-owner rule (see
  "Ownership and self-verification" below).
- **`7-context-menu-terminal-install.bat`** — Git Bash and WezTerm paths are resolved at runtime
  (the `git` on PATH, then Program Files; no Scoop lookup since both come from installers,
  2026-12-01). Git's own non-admin `git_shell` / `git_gui` entries are checked absent and removed
  if present: step 0 installs Git without them, an older install has them. Entries are read back
  after writing.
- **`8-fix-steam-icons.bat`** — was a single opaque `-EncodedCommand` base64 blob; now generated as
  readable PowerShell. Steam is resolved the way Valve records it: `HKCU\Software\Valve\Steam`
  `SteamPath` (only once Steam has run for that account), then `HKLM\SOFTWARE\WOW6432Node\Valve\Steam`
  `InstallPath`, then `Program Files (x86)\Steam`. On this PC HKCU was empty and only HKLM knew
  Steam. No Steam is a failure that points to script 6 (except in CI, where 6 does not run).
  Explorer is only restarted if an icon actually changed.
- **`10-setup-exclusions.bat`** — the default-browser step only checks now. It used to download
  the third-party `SFTA.ps1` (PS-SFTA) and run it elevated (2026-12-01: removed), but Windows 11
  hash-protects the `UserChoice` keys and blocked every write both elevated and de-elevated
  (`Write Reg Protocol UserChoice FAILED`), so running someone else's script bought nothing. It is
  a **warning, not a failure**: only Settings can set it. Steam is resolved like script 8, and the
  Scoop `steam`/`wezterm` exclusions are gone with those Scoop copies.
- **`11-setup-win11debloat.bat`** / **`99-remove-windows-ai.bat`** — the remote script is downloaded
  to a file and size-checked before running, instead of piping `irm` straight into a scriptblock
  (which would execute a captive-portal page or a 404 body). Both count the target packages before
  and after and report what survived.
- **`1-delete-node-modules.bat`** — reports found/deleted/failed and GB reclaimed, and verifies each
  folder is actually gone; `-ErrorAction SilentlyContinue` used to hide locked folders entirely.
  Also prunes the **pnpm store** and clears the **pnpm metadata cache** afterwards, both counted
  into the reclaimed total. This matters: pnpm keeps packages in a content-addressable store
  *outside* `node_modules` (the `node_modules/.pnpm` folders are only hardlinks into it), so
  deleting `node_modules` alone reclaims almost nothing on a pnpm machine. The store path comes from
  `pnpm store path` rather than being assumed — on this machine it is `Z:\.pnpm-store\v11`, not
  under `%LOCALAPPDATA%`. `pnpm store prune` is used rather than deleting the store directory: it
  only drops packages no longer referenced by any project. Note prune also reports "Removed all
  cached metadata files", so the metadata-cache step is usually a no-op backstop for older pnpm.
  `pnpm config get cacheDir` prints the literal string `undefined` when unset, which is treated as
  unset rather than as a relative path.

## Naming Convention

All scripts use **kebab-case** naming: `[N-]action-target.ext`

- Numbered prefix (`1-`, `2-`, etc.) indicates execution order after fresh Windows install
- Utility scripts have no number prefix (run as needed)

## Quick Install

One-liner that works on a fresh Windows machine before any setup is run:

```powershell
irm i.ffxiv.be | iex
```

`irm` (Invoke-RestMethod) returns the script as a plain string, which `iex` executes directly. Do NOT use `iwr` (Invoke-WebRequest) — it returns a WebResponseObject that breaks `iex` in PS5.1.

The URL is served by a Cloudflare Worker (`cloudflared/install-worker/`) that proxies `remote-call.ps1` from GitHub raw. Free tier (100k req/day). To deploy the worker one-time: `cd cloudflared/install-worker && wrangler deploy`.

## Run All Scripts

### remote-call.ps1
Downloads the repo ZIP into memory, materializes the top-level `.bat`, `.config`, and `.v` files **plus `sources\*.ps1` / `sources\*.reg`** into a temporary folder under `%TEMP%`, writes a source manifest there, executes `run-all.bat` from that isolated temp workspace, and cleans up afterward. Use this when you want the latest remote setup flow without depending on the current local repo folder.

> **The archive's top-level folder is read from the zip, never string-built — a branch name with a
> `/` broke it.** GitHub replaces every `/` in a branch name with `-` in the archive root, so
> `fix/console-origin-self-healing` extracts to `PCSetup-fix-console-origin-self-healing`. The old
> `$repoRootName = "PCSetup-$Branch"` produced `PCSetup-fix/console-origin-self-healing`, which
> matched **zero** entries — the download succeeded, the workspace was materialized **empty**, and
> the run died much later at `run-all.bat was not found in the remote archive`. That reads as a
> broken download and sends you looking at the network, not at a branch name. Measured against the
> live zip: 0 entries matched by the old root, 157 by the resolved one; `main` is unchanged at 156
> either way. `remote-call.ps1` now also fails immediately if the allowlist materializes **no**
> files, so the error names the real problem instead of surfacing four steps later.

> **`remote-call.ps1` must stay ASCII with NO BOM — it is the one file delivered by `irm | iex`.**
> `Invoke-RestMethod` decodes the body as UTF-8 and keeps a BOM as a leading U+FEFF character,
> and `iex` then fails on the first statement (`p aram : The term ' param' is not recognized`)
> while the rest of the script still runs with `$Branch` unset. This shipped on 2026-09-18: a
> patch script read the file with `utf-8-sig` and wrote it back with `utf-8-sig`, which *adds*
> a BOM to a file that never had one; it looked fine locally because the Cloudflare worker's
> cached copy was still the old bytes, and only the VM's fresh fetch got the BOM. The general
> "ASCII or BOM" rule in `recovery.tests.ps1` allows a BOM, so a second test there pins this
> file to no-BOM specifically. Every other `.ps1` may carry one; this one may not.

> **Anything a numbered script reads at runtime must be on the allowlist**, or the temp workspace
> is missing it and the script fails in a way that looks like a broken download. `sources\` is
> there because `0-init-prereqs.bat` runs `sources\init-prereqs.ps1`. Add a new folder by adding it
> to `$allowedSubdirectories` (one level deep only — deeper paths and anything containing `..` are
> still rejected).

### run-all.bat
Runs every numbered setup script (`0-*` through `99-*`) from its own folder, in numeric order.
It elevates, enumerates, runs each script, records failures, prints a summary, and exits non-zero
if anything failed. **That is all it does.**

**It does not download, update or stage anything.** Bootstrapping a fresh machine is
`remote-call.ps1`'s job (`irm i.ffxiv.be | iex`), which materializes the repo into a temp workspace
and then calls this file. Run with no numbered scripts present and it prints that one-liner and
exits 1 rather than fetching a ZIP over the top of the folder it is sitting in.

> **Why the self-update and staging were removed.** Two jobs in one file meant two ways to fail:
> the version check used `-ne`, not the documented `-gt`, so running it from the repo with a local
> `.v` *newer* than GitHub's re-downloaded `main` **over your working copy**; and staging to
> `%TEMP%\PCSetup-run-<guid>` copied an allowlist of files, so anything a script read at runtime
> had to be added to that list or the script failed as if the download were broken (`sources\`
> already cost one round of this). `remote-call.ps1` still has an allowlist, but it only has to be
> right in one place now.

> **The enumeration filters on a leading digit, and that filter is load-bearing.** `*-*.bat` on its
> own also matches `run-all.bat` (which then calls *itself*, recursively) and `test-local.bat`
> (which launches the Docker suite in the middle of a setup run). Worse, both sorted to the
> **front**: `[int]'run'` throws inside the `Sort-Object` scriptblock, and `Sort-Object` emits the
> item anyway rather than dropping it, so the error is only a red herring in the log. The guard is
> `Where-Object { [char]::IsDigit($_.BaseName[0]) }` — deliberately not a `'^\d+-'` regex, because
> a caret inside a `for /f` backtick block is eaten by CMD as an escape character before PowerShell
> ever sees it.

> **The sort key is `[double]`, not `[int]` (2026-12-01), because of `0.1-ownerships.bat`.**
> `[int]'0.1'` is 0, a tie with step 0 that `Sort-Object` may break either way; `[double]` puts
> 0.1 between 0 and 1. Asserted in `setup.tests.ps1` (`0.1-ownerships`).

> **At the end it reports step 0.1's background job** (`sources\ownership-drives.ps1 -Mode
> Report`): still running is a note (the job keeps going after the run), done is fine, failed or
> killed adds `0.1-ownerships.bat` to the failure list. Step 0.1 itself returns at once, so this
> is the only place its result can show up.

> **It must clear `PSModulePath`, like every other `.bat` here.** The enumeration itself uses
> `Where-Object` and `Sort-Object` from the Core-only-shadowed `Microsoft.PowerShell.Utility`. With
> a PS7 `PSModulePath` inherited from WezTerm, the enumeration returns nothing and **not one script
> runs** — with no error, just a clean-looking summary of zero scripts.

> **Never `setlocal enabledelayedexpansion` here.** `call` hands that state to the numbered
> scripts, and `5-move-profile-folders.bat` alone contains 13 literal `!` characters that delayed
> expansion would silently eat. Exit codes are captured in the `:run_one` subroutine instead —
> `set "RC=%errorlevel%"` on its own line, because `%errorlevel%` *inside* the following `if` block
> expands when the block is parsed and reports a stale code. That was a live bug: every failure
> printed the same wrong number.

> **The summary lists wall-clock time per script and a total.** Each `:run_one` stamps `%TIME%`
> before and after the `call` and `:elapsed` turns the pair into seconds: the leading space
> before 10:00 becomes a zero via `: =0`, `.` and `,` are both accepted as the decimal separator
> (locale), each field is read as `1xx-100` so `08`/`09` are not parsed as octal by `set /a`, and a
> run that crosses midnight gets a day added back. The failure list carries the duration too
> (`3-setup-node.bat - exit 1 after 4m 07s`). Tested by running the runner against two fake
> numbered scripts in a temp folder (`setup.tests.ps1`, `run-all` block). This exists so the
> next slow step is found by reading, not guessing — the status line shows time *within* a step,
> this shows time *per* step.

> **Scripts are called by absolute path (`call "%ROOT%%SCRIPT%"`), with the cwd restored first.**
> A bare `call %SCRIPT%` needs CMD to search the current directory, which it refuses to do when
> `NoDefaultCurrentDirectoryInExePath=1` — every script then fails with `is not recognized` and the
> run accomplishes nothing while looking busy. Restoring the cwd also covers a script that `cd`s
> away without a `setlocal` to unwind it.

### Run log: `C:\PCSetup-logs\`

Every run leaves `C:\PCSetup-logs\run-<yyyyMMdd-HHmmss>.log` (transcript of `remote-call.ps1`,
`run-all.bat`'s per-script start/finish/exit lines and summary, and every numbered script's
output) plus `run-<stamp>-commands.log` (full stdout/stderr of each native tool run behind the
status line: winget, DISM, msiexec, wsl, npm, installers). **Read these first when a run went
wrong.** Added 2026-11-19 after a machine came out of four runs half-configured and the only
evidence was the PowerShell event log.

- `PCSETUP_LOG` carries the path: `remote-call.ps1` sets it, `run-all.bat` sets it if unset, and a
  numbered script run on its own gets `<script>-<stamp>.log`.
- Each generated script's **first line** dot-sources `sources\start-log.ps1` (Start-Transcript
  -Append); `init-prereqs.ps1` does the same before anything else. Asserted in `setup.tests.ps1`
  ("run log and resume"). Add the same line to any new numbered script.
- The tool output goes to a **separate** `-commands.log` because the transcript holds the main
  file open in that process (`Write-CommandLog` in `status-line.ps1`).
- `remote-call.ps1` stops its own transcript before launching `run-all.bat` so the children can
  append, and restarts it afterwards for the final result.
- **`C:\PCSetup-logs` is Administrators + SYSTEM only** (2026-12-01). The logs hold everything the
  setup printed (account names, paths, tool output), and `C:\` gives Authenticated Users Modify on
  every new folder. `start-log.ps1` checks the ACL on every start and repairs it (inheritance from
  `C:\` cut; the existing files inherit the new ACL); `remote-call.ps1` carries an inline copy
  because `sources\` is not on disk yet when it starts its transcript. Every setup script runs
  elevated, so it can always write there.
- Step 0.1's background worker writes `<run log>-ownership.log`.
- **The log must not hold false errors** (2026-12-01, a clean run-all whose log still read as
  failing). Windows PowerShell 5.1's transcript writes `TerminatingError(): "System error."` for an
  `exit` inside a block of a script whose transcript `start-log.ps1` started (the step 5 menu, which
  now ends with `return`), and it records Scoop's `Could not find app path for '<app>'` however
  `scoop prefix` is redirected (`2>$null 6>$null`, `*>$null`: all tried). Scoop detection is
  therefore a check of the app's `current` folder in the account's or the global Scoop
  (`Test-ScoopAppFolder` / `Test-ScoopApp`), never `scoop prefix`. Both are asserted in
  `setup.tests.ps1` ("run log stays free of false errors").

### Resume after the WSL reboot

A fresh machine needs a reboot after step 0 enables the WSL features; until then step 0 skips
the Ubuntu registration and script 2 skips Claude Code in WSL. On 2026-11-17/18 the setup ran
**four times without a reboot in between**, so Ubuntu was never installed and nothing said why.
Step 0 now writes `%ProgramData%\PCSetup\reboot-required.flag` (and clears it at the start of every
run); `remote-call.ps1` sees it, registers the scheduled task `PCSetup-resume` (trigger: at
logon of the current user, `-RunLevel Highest`, action `irm i.ffxiv.be | iex` as
`-EncodedCommand`) and reboots by itself with `shutdown /r /t 60` (cancel: `shutdown /a`;
`PCSETUP_NO_REBOOT=1` or CI skip the reboot). Before that reboot it waits for step 0.1's
background ownership job (`ownership-drives.ps1 -Mode Wait`), which a reboot would cut off half
way. The task removes itself at the start of the next
run. Capped at 2 resumes (`resume-count`) so a machine that can never start WSL does not
reboot-loop.

**The online command must run unattended** (user requirement, 2026-11-19). That is why the
resume is a Highest-privilege logon task and not HKCU `RunOnce` + `Start-Process -Verb RunAs`:
that older version sat at a UAC prompt after the reboot until someone clicked it. The only
thing left that needs a person is signing in after the reboot when the account has a password.
Never add a `pause`, `Read-Host`, `set /p` or a confirmation to anything the online run reaches.
The only exceptions are the timed menus of step 0.1 (drive checklist) and step 5 (plan), which
fall through to the default (see `0.1-ownerships.bat` and `5-move-profile-folders.bat`).
Not elevated under `irm | iex`, `$PSCommandPath` is empty, so the self-elevation at the top
re-fetches `irm i.ffxiv.be | iex` via `-EncodedCommand` (one UAC prompt, at the start only).

**Releasing an update:** update `.v` (the pre-commit hook does this) and push. `remote-call.ps1`
always fetches the current `main`, so there is no version negotiation left to get wrong.

### cloudflared/sync-secrets.bat
Pulls secrets from GitHub repository secrets to a local `.secrets` file (gitignored). Reads a decryption passphrase from `%USERPROFILE%\.pcsetup-sync-passphrase`, triggers `.github/workflows/sync-secrets.yml` via `gh workflow run`, waits for the workflow to complete, downloads the AES-256-CBC encrypted artifact, decrypts it with `openssl.exe` (bundled with Git for Windows), and writes `.secrets`.

**Prerequisites:** `gh auth login` must have been run. Git for Windows must be installed. `%USERPROFILE%\.pcsetup-sync-passphrase` must exist (see `.secrets.example` first-time setup instructions).

> **The dispatch ref must exist on origin.** `workflow_dispatch` reads the workflow file from the
> *remote* ref, so `--ref <current branch>` fails with "Workflow does not exist" on any branch that
> has not been pushed — which is every branch on a freshly formatted machine. The script now falls
> back to the repo default branch and warns if the local `sync-secrets.yml` differs from it (an
> unpushed edit to the secret list would otherwise silently not take effect). `git ls-remote --heads`
> exits **0 with no output** when the branch is absent, so the check tests the output, not
> `$LASTEXITCODE`.

> **Lost the passphrase? Rotate it, don't hunt for it.** `SYNC_PASSPHRASE` only encrypts the
> artifact in flight — nothing at rest is encrypted with it. Generate a new one into
> `%USERPROFILE%\.pcsetup-sync-passphrase` and `gh secret set SYNC_PASSPHRASE`; the next sync just
> works. Syncing is also non-destructive by construction: every key the workflow emits comes from
> GitHub, so a stale local `.secrets` gains keys and loses none — verify by diffing key names and
> value lengths against a backup rather than by eyeballing the file.

To add a new secret:
1. Add it in GitHub → Settings → Secrets and variables → Actions
2. Add it to the `env:` block and `run:` output section in `.github/workflows/sync-secrets.yml`
3. Add a placeholder line to `.secrets.example`

## Testing

**Every folder has its own Pester file (2026-12-02, the owner's "tests de todo" audit):**

| File | Covers |
|---|---|
| `tests\setup.tests.ps1` | cross-cutting setup contracts (the first and largest suite) |
| `tests\root-scripts.tests.ps1` | every top-level `.bat`/`.ps1`: structure, generated scripts parsed under 5.1 and compared line by line with their echo lines, launchers on stub sources |
| `tests\sources.tests.ps1` | every `sources\*.ps1`: parses under 5.1, safe to dot-source, unit tests of the helpers |
| `tests\cloudflared.tests.ps1` | every file in `cloudflared\`: 5.1 parse, `node --check`, `bash -n`, helpers with the Cloudflare API mocked |
| `tests\optional.tests.ps1` | `optional\` and `uninstall\` |
| `tests\gpu-fixes.tests.ps1` | `GPU Fixes\` (structure and pure logic only; the scripts change clocks and drivers) |
| `tests\spotify-discord.tests.ps1` | `spotify-discord\`, plus `node --test` in `spotify-discord\tests\` |

Every bug fixed in that audit has a test that was run against the old code and failed there.
The rules for writing these tests:
- **No test may change the machine or a live service.** Tests run generated scripts with
  `PCSETUP_GENERATE_ONLY=1`, pure functions extracted by AST, and temp folders. The one test that
  writes to Cloudflare Access ("public installable endpoints pass full verifier": it opens the six
  apps for the route check, then restores the gate) runs only with `PCSETUP_TEST_LIVE_ACCESS=1`.
  `verify-console.ps1` runs that same leg, so it is not read-only either.
- **Proving a test fails "on the old code" must not run the old script.** An old `.bat` may not
  have the `PCSETUP_GENERATE_ONLY` hook yet, and then it does its real work. In the audit, the
  old `uninstall\context-menu-*.bat` ran under an elevated session and removed scripts 7 and 9's
  context-menu entries; they were restored by re-running 7 and 9. Check the old text, or run the
  old copy only where the hook already existed.
- **Never name a variable `$p` in a script that calls `Invoke-Pester` in-process.** Pester 6
  overwrites it. In the audit, a restore loop that used `$p` wrote a repo file over Pester's own
  `Pester.ScriptScope.ps1`, which then had to be reinstalled from the Gallery.

### Flow 1 — Windows setup (Docker)

Runs the full install inside a Windows Server Core container and verifies all packages with Pester. Requires Docker Desktop in Windows containers mode.

```batch
test-local.bat            # test against main branch
test-local.bat my-branch  # test against a specific branch
```

**Automated:** `.github/workflows/container-test.yml` runs the same `docker build` on every push to
`main`, every PR, and on demand (`gh workflow run container-test.yml -f branch=<name>`). Locally
this needs Docker Desktop in Windows-containers mode, which is exactly why it went unrun for so
long — and why `remote-call.ps1` could return before executing a single setup script without
anyone noticing.

> **`runs-on: windows-2022` is load-bearing.** The image is `servercore:ltsc2022`, and a Windows
> container needs a host kernel of the same build — on `windows-2025` it will not start unless the
> image is retagged to match.

> **No `--progress=plain` in the workflow, unlike `test-local.bat`.** That is a BuildKit flag, and
> **BuildKit does not support Windows containers** — the runner's classic builder rejects it with
> `unknown flag: --progress` before pulling anything, which is exactly how the very first CI run
> failed. Docker Desktop accepts it locally only because its CLI routes `docker build` through
> buildx. The classic builder streams full step output anyway.

> **The container installs from GitHub, not from the checkout.** `Dockerfile.test` fetches
> `https://i.ffxiv.be/?branch=<branch>`, so it tests the branch **as pushed**; `actions/checkout`
> only supplies the build context and the `tests/` copy. A pull request from a fork would 404
> inside the container, so the job skips those rather than failing misleadingly. It also means a
> local commit proves nothing until it is pushed.

The `PCSETUP_CI=1` env var is set inside the container. `remote-call.ps1` does exactly what it does
on a real machine, which is to run `run-all.bat`. Step 0 installs the toolchain there too, so
**every numbered script executes**. The only CI decision left in `remote-call.ps1` is not to
reboot. Six scripts skip their own body on that flag because Server Core physically cannot run
them:

| Skipped in CI | Why |
|---|---|
| `2-setup-windows.bat` | no winget (App Installer is absent and cannot be added), no WSL; the Scoop table alone is ~25 desktop apps per build |
| `5-move-profile-folders.bat` | no user profile to relocate |
| `6-setup-games.bat` | game launchers don't install headless |
| `10-setup-exclusions.bat` | Defender isn't installed, so `Add-MpPreference` doesn't exist |
| `11-setup-win11debloat.bat` | none of the consumer Appx packages are present |
| `99-remove-windows-ai.bat` | no Copilot/Recall to remove |

Scripts **0, 0.1, 1, 3, 4, 7, 8 and 9 run for real**, and `container.tests.ps1` asserts their
effects (Node through nvm, the machine npm prefix and the CLIs in it, both execution policy
scopes, long paths, no Chocolatey, no Node MSI) rather than merely that the files exist. Step 0.1 finds
no drive but C: there, and script 8 treats a missing Steam as expected only under `PCSETUP_CI`.
Without winget, step 0 takes its fallbacks, each first-party and verified: signature-checked
MinGit, then Scoop's Git; Microsoft's
`vc_redist` permalinks checked by signature. Outside CI the same fallbacks are recorded failures. Node needs no fallback: nvm's own signed setup
comes from GitHub, not winget.

> **The CI branch used to `return` before running anything.** `remote-call.ps1` had
> `if ($env:PCSETUP_CI -eq '1') { ...bootstrap... } else { run-all.bat }` — so in the container it
> installed Chocolatey, git, python, gh and nvm and then **stopped**. Pester asserted against a
> machine that had never run a single setup script, which is why "Scoop installed" was red and why
> none of the `run-all.bat` defects (empty `PSModulePath`, stale `%errorlevel%`, always exiting 0)
> were ever caught here. The bootstrap is a prerequisite for the run, not a substitute for it.
>
> **And then the bootstrap itself was removed (2026-11-30): `remote-call.ps1` has no CI branch.**
> It still installed Chocolatey git/python/gh/nvm and a pinned Node 22.19.0 before `run-all.bat`.
> That is step 0's job, and step 0 already did it in the container (exit 0, 3m07s). So the CI
> machine had two nvms (choco + scoop) and two Nodes, which is not the machine being tested. The
> branch also had failure points of its own: a Chocolatey feed 503/504 killed a build there before
> any setup script ran. Do not add a CI-only install path back. If the container needs something,
> step 0 needs it too.

> **Keep the CI guards asserted.** `container.tests.ps1` checks that each of the six still contains
> its `PCSETUP_CI` skip block. Delete one by accident and the container build starts failing for
> reasons that say nothing about the code being tested.

> **Data-driven `It`s need `BeforeDiscovery` + `-ForEach`, never a `foreach` loop.** Pester
> generates `It` blocks during **discovery** and runs their bodies later, in the **run** phase — a
> loop variable from discovery no longer exists by then. Written as
> `foreach ($name in $list) { It "$name ..." { ...$name... } }`, all six guard tests were generated
> with the right names and then failed identically with
> `Could not find a part of the path 'C:\workspace\'`: `$name` was empty inside the body, so
> `"..\$name"` collapsed to the repo root. It looks like a path bug and is a scoping bug. Same
> discovery-vs-run trap as the `-Skip:` note under Flow 3.

> **Assert against the package manager that actually installs the app.** The WinRAR/VLC/Streamlabs
> checks hardcoded Chocolatey-era `C:\Program Files\...` paths and were never updated when the repo
> moved to Scoop, so they were permanently red — which is exactly why VLC being genuinely
> uninstalled went unnoticed. They then used `Test-ScoopPackageInstalled`; since those apps moved
> to real installers (2026-12-01) they check the installed path or `winget list` instead, and the
> WinRAR test also requires its Explorer context-menu handler, which is what was missing.

### Flow 2 — Console service verifier

Run after `cloudflared\start-console.bat` to verify all local services are healthy without opening Cloudflare tunnels:

```powershell
cloudflared\verify-console.ps1
```

Checks port connectivity, HTTP 200 responses, and WSL systemd service status. Exits 0 if all pass, 1 if any fail.

### Flow 2b — Full install in a Windows 11 VM (nothing skipped)

```powershell
tests\vm\run-vm-test.ps1              # first run: installs Windows, ~20 min, then checkpoints
tests\vm\run-vm-test.ps1 -Revert      # every later run: reverts to the checkpoint, skips the install
tests\vm\run-vm-test.ps1 -BuildIsoOnly  # just build the answer ISO (debugging this script)
```

The Docker suite can only ever cover part of the repo. This covers **all 14 numbered scripts**
(0.1 included), because a
real Windows 11 desktop has the four things Server Core does not: winget, the consumer Appx
packages, Defender, and WSL. `PCSETUP_CI` is deliberately **not** set in the guest, so scripts 2,
5, 6, 10, 11 and 99 run their real bodies — the container guards are inert outside the container.

- Generation 2 VM with **vTPM and Secure Boot**, so Windows 11's requirements are met rather than
  bypassed. A bypassed install is not the machine this repo targets.
- `autounattend.xml` is burned into a **56 KB second ISO** rather than repacked into the 8 GB
  Windows ISO, so editing the answer file costs nothing.
- The guest is driven over **PowerShell Direct** (`Invoke-Command -VMName`), which runs over VMBus
  — no guest IP, firewall rule or WinRM setup, and it works before the network is up.
- The install itself is `irm i.ffxiv.be | iex`, i.e. the documented fresh-machine path. **It pulls
  the branch from GitHub, so unpushed local commits are not what gets tested.**
- The result table reads the installed paths (Git, gh, 7-Zip, Node under the User `NVM_HOME`), the machine
  `NPM_CONFIG_PREFIX`, both execution policy scopes and step 0.1's `status.json` state; there is no
  `choco` row any more.

> **`param()` must come before the auto-elevation block here.** PowerShell requires `param()` to be
> the first statement in a file, so the elevate-first form used by every other `.ps1` in this repo
> is a parse error in a script that takes parameters. The block sits after `param()` and forwards
> `$PSBoundParameters` so the elevated copy runs the same command.

> **`CreateResultImage()` returns a COM `IStream` PowerShell cannot read.** It arrives as
> `System.__ComObject`, and calling `.Read()` fails with *"does not contain a method named 'Read'"*.
> The copy goes through a small `Add-Type` helper that casts to `ComTypes.IStream`;
> `Marshal.ReadInt32` supplies the bytes-read out-parameter so no `/unsafe` compile is needed.

### Flow 3 — Recovery contract tests

```powershell
tests\run-tests.ps1 -Path tests\recovery.tests.ps1
```

The post-format recovery scripts **cannot be executed in a test** — they create Cloudflare
tunnels and DNS records, register scheduled tasks and install MSIs. So this suite asserts the
invariants instead. Every check corresponds to a defect that actually shipped:

| Check | Bug it would have caught |
|---|---|
| Tunnel names exist in the account | recovery hunted for `dev-tunnel`; the tunnel is `dev-console`, so provisioning silently skipped |
| Web origin port agrees everywhere | `7542` in two files, `9000` in two others |
| Hostname vars are zone roots | `$webHostname = "www.ffxiv.be"` composed into `www.www.ffxiv.be` |
| No retired domain in executable lines | `Dockerfile.test` still fetched `i.ffxivbe.org` — missed by an extension-filtered sweep, so this check reads extensionless files too |
| Deployed copies are drift-checked | launcher PWA assets were deployed but unverified, serving a stale icon |
| Referenced scripts exist | deleting a script left callers pointing at nothing |
| Every tunnelled hostname is Access-gated | a hostname with DNS + ingress but no Access app is public |

Needs `CLOUDFLARE_ACCOUNT_API_TOKEN` in `.secrets` for the two live-contract checks; they skip
without it. All other checks are offline.

> **Every `.ps1` must be ASCII-only or carry a UTF-8 BOM, and this is asserted.** Windows
> PowerShell 5.1 decodes a BOM-less file as **ANSI (CP1252)**, not UTF-8. A UTF-8 em-dash
> (`E2 80 94`) then arrives as three CP1252 characters ending in `0x94` — a literal **double
> quote**. Inside a double-quoted string that closes the string early and the file stops parsing.
> Three scripts were un-parseable this way: `allowlist-current-ip.ps1`, `transfer-ffxiv-be.ps1`
> and `spotify-discord\login-spotify.ps1`. Files holding the same character survived **only**
> because theirs sat in a comment, which makes this a landmine rather than a stable state — 16
> files had non-ASCII bytes and no BOM. The failure is **invisible in pwsh**, which assumes UTF-8
> either way, so it only shows up where the scripts actually run.

> **The parse test scans the whole repo, not one folder.** Scoped to `cloudflared/`, it never
> looked at `spotify-discord\login-spotify.ps1` — which was broken for as long as the encoding bug
> existed.

> **Gotcha:** the `-Skip:` condition is evaluated at Pester **discovery** time, before `BeforeAll`
> runs. A flag set inside `BeforeAll` is still `$null` then, so the gated tests skip silently and
> the run still looks green. The token probe therefore sits at script scope, not in `BeforeAll`.

> **Verify the tests, not just the code.** These were validated by reintroducing each of the five
> real bugs one at a time and confirming the matching test failed, then reverting. A suite that
> has only ever been green is not evidence of anything.

## Setup Scripts (Run in Order)

### 0-init-prereqs.bat
Runs `sources\init-prereqs.ps1`. Turns on **dark mode with a Windows Spotlight wallpaper** and
**best-performance, never-sleep power** first, then lays down the toolchain every
later script assumes, every piece for all accounts and verified by running it (`Get-ToolVersion`:
`git`, `gh`, `7z`, `python`, `java`, `node`, `npm`): **winget** (made to run), **Git** (installer,
before anything needs it), Scoop + buckets, **gh** and **7-Zip** (MSIs), Python and Temurin JDK
17/8 (installers), the **VC++** runtimes (Microsoft's installers), **.NET 8/9** desktop runtimes,
**nvm-windows + Node.js** (per user) + the machine npm prefix, the 90 % CPU cap (laptops), and the WSL2
prerequisites with the `.wslconfig` memory cap. **No Chocolatey** since 2026-12-01: it is retired
when an older run left it (`Remove-UnusedChocolatey` removes a Chocolatey that holds no package but
itself - folder, PATH entry, `Chocolatey*` variables - and names the packages of one that still
holds some instead of orphaning them). Done on this PC 2026-12-01.

> **Installers for every account, nothing portable that has an installer (2026-12-01).**
> `Install-InstalledOrScoop` installs `GitHub.cli`, `7zip.7zip`, `Python.Python.3.15`,
> `EclipseAdoptium.Temurin.17.JDK` and `.8.JDK` with `--scope machine`, verifies the file in
> Program Files, and only then retires the old Scoop copy (`Remove-ScoopCopy`). Without winget
> (the CI container) or when the installer does not verify, it falls back to the Scoop package
> **and** records a failure, so step 0 never ends with less than it had. Outside CI a missing
> winget is a failure too; it used to fall through to Scoop without a word.
> What stays on Scoop on purpose: tools with no installer (`scoop install -g`, see script 2) and
> Scoop's own helpers innounp/dark. Details that matter:
> - **winget is checked first and must run** (`Test-WingetRuns`: `winget --version` exits 0 with
>   `v1.x`; the App Installer alias can exist with a broken package behind it). If it does not,
>   `Ensure-Winget` registers the App Installer already on disk
>   (`Add-AppxPackage -RegisterByFamilyName Microsoft.DesktopAppInstaller_8wekyb3d8bbwe`, no Store
>   UI) and waits up to 30 s. Still not running = a failure; every installer then falls back or
>   fails, and says so. `$script:WingetReady` gates every winget-backed install.
> - **Git (`Git.Git`, machine scope) is installed right after winget, before Scoop exists**,
>   because Scoop is all git operations (see the bootstrap note below). Its options:
>   `/o:UseCredentialManager=Disabled` (an `install.iss` option the installer also remembers for
>   upgrades; any system `credential.helper` is then removed and read back - the default would be
>   `manager`, and the old Scoop Git's `helper-selector` opened the CredentialHelperSelector
>   window; keys come from `.secrets`, never a store) and `/COMPONENTS=gitlfs,assoc,assoc_sh,scalar`.
>   The default components also include `ext\shellhere` / `ext\guihere`, Git's own Explorer "Git
>   Bash here" / "Git GUI here" entries, which script 7 removes in favour of its admin entry - so
>   every Git upgrade put them back and the two scripts fought. Inno remembers the selection for
>   later upgrades, winget's included. `Repair-GitComponents` reinstalls an existing Git once
>   (`winget --force`, same version) when its uninstall entry still lists those components.
> - **gh is the `GitHub.cli` MSI** (Program Files\GitHub CLI on the machine PATH); the portable gh
>   bootstrap and the Scoop gh are gone.
> - **7-Zip is the `7zip.7zip` MSI and also Scoop's extractor.** The MSI does not put itself on
>   PATH, so `Program Files\7-Zip` is appended to the machine PATH and `7z` must resolve there; then
>   `scoop config use_external_7zip true` is set and read back, and only then is Scoop's own `7zip`
>   retired, so Scoop is never without an extractor. Script 2's 7-Zip row is gone (one owner).
> - **VC++ 2015-2022 x64 + x86 from Microsoft's installers** (`Microsoft.VCRedist.2015+.*`),
>   verified in `HKLM\SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\<arch>` `Installed=1` (the
>   32-bit registry view for x86). Scoop's `vcredist-aio` (a third-party repack) is retired; its
>   manifest has no uninstaller, so the runtimes it once installed stay registered. Without winget
>   the `aka.ms/vs/17/release/vc_redist.<arch>.exe` permalinks are used, signature-checked.
> - **.NET desktop runtimes 8 and 9 only**, verified with `dotnet --list-runtimes`. 6 is out of
>   support (owner's call, 2026-12-01): no longer installed, and one left by an older run is
>   uninstalled through winget (machine scope, so it works from the elevated script, no prompt) and
>   checked gone from `dotnet --list-runtimes`. Full Hyper-V is no longer enabled either (WSL2 needs
>   only VirtualMachinePlatform), but where it is on it stays on: Docker's Windows-containers mode,
>   which `test-local.bat` needs, runs on it.
> - **Temurin's MSI installs into a versioned folder** (`jdk-8.0.514.1-hotspot`) that changes on
>   every update, so nothing points at it. Java 8 stays the default `java` and `JAVA_HOME`, as it
>   was with Scoop (installed last, first on PATH): its MSI gets `FeatureJavaHome` +
>   `FeatureEnvironment`, so the MSI itself moves both on upgrade. Java 17 gets `FeatureMain`
>   only; a second `java` on PATH could swap order on an upgrade. `unlock-pdf` builds with 17
>   from its folder and its shortcuts target `%JAVA_HOME%\bin\javaw.exe` **unexpanded** (a .lnk
>   keeps an env-var target and expands it at launch; checked).
> - **Python 3.15 is a pinned line.** winget upgrades within 3.15; 3.16 is a new package id.
>   The Scoop Python had only `pip` installed and no venv on this PC pointed at it.
> - **Node.js comes from nvm-windows 2.x, per user, in link mode (2026-12-02, the owner's call:
>   "debe venir de nvm").** From 2026-12-01 to 12-02 it was the `OpenJS.NodeJS.LTS` MSI in Program
>   Files. Why per user: the free ("Community") 2.x build installs only into
>   `%LOCALAPPDATA%\Author Software\nvm`; its release notes send machine-wide installs to the paid
>   "Certified Builds". 1.2.2, the last release with a machine root (`C:\ProgramData\nvm`) and a
>   symlink (`C:\nvm4w\nodejs`), has had no release since January 2025, so it was not used.
>   - **Install:** `Install-NvmDirect` takes the latest stable release's `nvm-<version>-<arch>-setup.exe`.
>     1.x's `nvm-setup.exe` asset no longer exists. The setup must be signed by Author Software Inc.,
>     and it runs `/VERYSILENT` with no `/DIR`. Started elevated, it still installs for this account,
>     and it writes the User `NVM_HOME` and two User PATH entries: the nvm folder and its `.nodejs`.
>     `Set-NvmUserEnvironment` checks all three on every run.
>   - **An official Node.js MSI is adopted, and whatever runs it is stopped first.** In a silent
>     install the setup copies the MSI's Node and the `%APPDATA%\npm` globals into nvm, then
>     uninstalls the MSI (`/OFFICIALNODE=adopt`, passed explicitly). If that uninstall fails, the
>     setup stops with a non-zero exit and rolls back. The first `irm` run on a second PC
>     (2026-12-02) hit exactly that: the MSI from the day before was still there, and step 0 failed
>     after 52 s with no nvm. A `node.exe` running from `Program Files\nodejs` (Claude Code's MCP
>     servers, the console relays) blocks the uninstall. `Stop-OfficialNodeProcesses` stops those
>     processes before the setup and names them in the log (the owner's call); their apps start
>     them again on nvm's Node. This PC never showed the problem because the MSI's files were
>     already gone. The setup's own log goes to `%ProgramData%\PCSetup\cache\nvm-setup.log`, and
>     its last 25 lines are printed when it fails (look for `NVM41xx` codes).
>   - **Link mode:** `<nvm>\.nodejs` is a junction to `.link\nodejs`, which is a junction to
>     `installs\v<version>`. So the real `node.exe` and `npm.cmd` are on PATH. Shim mode
>     (`.shim\*.exe`, Zig shims) is what broke npm under Scoop's nvm 2.0 (see the history note
>     below). If the junction is missing, `nvm use link` is run.
>   - **Version:** the version the PC already had becomes the default: nvm's own, else the old
>     MSI's, else the 1.x draft's. A fresh machine gets `lts`. Verified by running node and npm
>     from `.nodejs` and by `nvm default`.
>   - **Consequences:**
>     - Another account has no Node until it runs nvm's setup itself, so the CLIs in
>       `C:\ProgramData\npm` do not run for it.
>     - `update-all.bat` no longer upgrades Node: winget does not own it. `nvm upgrade` updates nvm
>       itself; a newer Node is `nvm install <version>` + `nvm use <version>`.
>     - Console scripts (`start-console.ps1`, `console-health.ps1`, whose S4U task may not see the
>       User PATH) fall back to `<User NVM_HOME>\.nodejs\node.exe`.
> - **npm's global prefix is `C:\ProgramData\npm` for every account.** By default `npm -g` goes to
>   `%APPDATA%\npm` of whoever runs it, so the CLIs script 3 installed elevated existed for one
>   account only. `Set-NpmGlobalPrefix` sets machine `NPM_CONFIG_PREFIX` (env beats every npmrc but
>   the command line; a different per-user value is removed), gives the folder Administrators +
>   SYSTEM full control and Users read/execute only (a CLI on everyone's PATH must not be writable
>   by any of them), puts it on the machine PATH, and verifies with `npm config get prefix`.
> - **The older Node layouts are retired after nvm's Node verified.** The order is install, then
>   prefix, then retire, so a failed install never leaves the machine with no Node.
>   - `Remove-NodeMsi`: the `OpenJS.NodeJS.LTS` MSI. If its folder is already gone but it is still
>     registered (this PC, 2026-12-02), it is removed with `msiexec /x`.
>   - `Remove-NvmLeftovers`:
>     - Scoop's `nvm` and its `scoop\persist\nvm`.
>     - The machine-wide 1.x draft: `C:\ProgramData\nvm`, `C:\nvm4w\nodejs`, the machine
>       `NVM_HOME`/`NVM_SYMLINK`, and their PATH entries, literal or `%NVM_...%`. The `%NVM_...%`
>       entries are matched as written, because expanded they would name the per-user nvm that
>       stays.
>     - PATH entries into `%APPDATA%\npm`.
>     - HKCU "Node.js ... via nvm-windows" uninstall entries whose folder is gone.
>     - Scoop's nvm uninstaller deletes `NVM_HOME` whatever it points at, so the user environment
>       is re-asserted at the end.
>   - A folder that a running `node.exe` still uses (console relays, Claude Code's MCP servers) is
>     kept with a note, because killing live services is not step 0's call. Restart them and rerun
>     step 0. Removing it by hand as a non-admin fails with "access denied": that is the folder's
>     admins-only ACL, not a lock.
> - **The machine PATH is repaired every run** (`Repair-ScoopMachinePath`). The user's own
>   `%USERPROFILE%\scoop\shims` had been put on the MACHINE PATH, first, ahead of `system32`, so every
>   account resolved tools from one profile and could shadow Windows' own executables. It is
>   removed there (Scoop keeps it on that user's PATH); Scoop's global shims
>   (`C:\ProgramData\scoop\shims`) go after Windows' folders. PATH is edited through the .NET
>   registry API (`Get-PathParts`/`Set-PathParts`/`Set-PathEntryAfter`/`Remove-PathEntries`) with
>   `DoNotExpandEnvironmentNames`, so `REG_EXPAND_SZ` and `%VAR%` entries survive, and the change is
>   broadcast (`WM_SETTINGCHANGE "Environment"`).
> - **`C:\ProgramData\PCSetup` is Administrators + SYSTEM only** (`Set-DirectoryAcl`, read back with
>   `Get-Acl`). It holds the reboot flag, the resume counter, downloaded installers and the portable
>   git that may go on PATH, and `C:\ProgramData` gives Users create/write on new folders.
> - **The MinGit fallback is signature-checked** (`Test-TrustedSignature`: valid Authenticode,
>   signer `Johannes Schindelin`, read from this PC's Git 2026-12-01). A copy that fails - truncated,
>   tampered, or planted before the ACL was tightened - is deleted and downloaded again. Once an
>   installed Git exists the portable one is removed (`Remove-BootstrapCopy`).
> - **The CPU cap (`PROCTHROTTLEMAX` 90 on AC and DC in every plan) and the WSL memory cap
>   (`.wslconfig` `memory=4GB`, only when there is no `.wslconfig`) moved here from script 2**:
>   step 0 owns power and WSL. See the 2026-11-20 diagnosis under script 2.
> - Script 7's "Git Bash here as Administrator" entries held the Scoop path; script 7 resolves Git
>   at run time and must run after step 0 (run-all does). The WezTerm "Git Bash" profile always
>   pointed at `Program Files\Git` and only started working with this change.
> - **`Start-Process` quotes nothing.** It joins `-ArgumentList` with plain spaces, so
>   `--custom 'PrependPath=1 Include_launcher=1'` reached winget as two arguments and the first
>   real run reported the Python installer as failed (Scoop fallback, exit 1) while a hand-typed
>   command worked. `Install-WingetPackage` now quotes extra arguments that contain whitespace;
>   verified by calling the real function under 5.1 (winget downloaded and ran the installer).
> - Git, Python and Java were migrated on this PC 2026-12-01 by running step 0 twice: a fresh shell
>   resolves `git`, `python`, `py` and `java` (8) to Program Files; Unlock PDF's shortcuts were
>   repointed. gh, 7-Zip and VC++ were added the same day and take effect on the next step 0 run.
> - Like the rest of step 0 since then, a failed install is recorded in `$script:Failures`
>   and the script goes on (no `throw`); without Scoop the fallback is skipped and that is the failure.

> **Dark mode works on unactivated Windows, and it is the first thing the script does.**
> Activation only greys out Settings > Personalization; the page itself just writes
> `AppsUseLightTheme` and `SystemUsesLightTheme` under
> `HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize`. `Set-DarkMode` applies
> `%SystemRoot%\Resources\Themes\dark.theme` so the whole desktop flips at once (taskbar, Start,
> Explorer, accent, wallpaper), then writes both values with the .NET registry API, broadcasts
> `WM_SETTINGCHANGE "ImmersiveColorSet"`, and **reads the values back** — a failure lands in
> `$script:Failures` and the script exits 1 at the end, but the toolchain still installs. It is
> skipped when both values already say dark, because `dark.theme` carries its own wallpaper and
> re-applying it would replace whatever was picked since. Skipped in CI (no theme engine on
> Server Core). The activation lock itself is **not** a registry setting — the step removes the
> known policy locks (`NoChangingWallPaper`, `NoThemesTab`, `NoChangingColor`, ...) if any exist,
> but the Settings page stays greyed out until Windows is activated; dark mode is on regardless.
>
> **The wallpaper is Windows Spotlight (it changes to a new photo by itself), and one policy
> silently blocked it.** Added 2026-11-29 on the user's ask. The theme applied is not `dark.theme`
> itself but `%LOCALAPPDATA%\PCSetup\dark-spotlight.theme`, generated from it with
> `WindowsSpotlight=1` added under `[Control Panel\Desktop]`. The stock `spotlight.theme` is Light,
> so it is not used. On this PC the theme applied and `CurrentTheme` changed, yet
> `HKCU\...\DesktopSpotlight\Settings` stayed `EnabledState=0`, `SpotlightDisabledReason=0x66`, even
> with the stock file. The cause was `HKLM\Software\Policies\Microsoft\Windows\CloudContent\DisableCloudOptimizedContent=1`
> (from nothing in this repo). With it removed, the same call switched Spotlight on at once. It is
> now one of the policy locks `Set-DarkMode` removes, together with Win11Debloat's per-user
> `DisableSpotlightCollectionOnDesktop`. `DisableWindowsConsumerFeatures` does not block Spotlight
> and stays. The skip condition is now "dark **and** Spotlight on". A Spotlight that will not switch
> on is a warning, not a failure. Two traps: the theme engine copies a theme from outside
> `%SystemRoot%` into `%LOCALAPPDATA%\Microsoft\Windows\Themes` and names the copy
> `dark-spotlight (2).theme` when one exists, so `CurrentTheme` is matched by name prefix, not by
> path. And Spotlight only switches on a moment after the theme lands, so it is polled for 15 s.
>
> **Power: best performance, never sleep, the screen still turns off** (`Set-PerformancePowerNoSleep`,
> 2026-11-29, so the PC can be left to work unattended). The screen turns off after 10 min plugged
> in and 5 min on battery. Sleep and hibernate are set to never on both. The critical-battery
> action is left alone. On a **Modern Standby** machine (`GetPwrCapabilities` AoAc, which is this
> laptop) Windows allows only the Balanced plan: `powercfg /duplicatescheme` of High performance
> succeeds and `/setactive` accepts it, but `/list` still hides it and the Settings Power mode
> slider disappears. So there it keeps Balanced and sets **Power mode = Best performance** (overlay
> `ded574b5-...`) through `PowerSetActiveOverlayScheme`, which is what Settings calls. That API sets
> only the **current** power source. The stored `ActiveOverlay{Ac,Dc}PowerScheme` values cannot be
> written instead, because Administrators only get ReadKey on that key. So the other source is
> reported as a yellow note. Elsewhere it activates the High performance plan (`SCHEME_MIN`,
> duplicated if missing). Every value is read back. `/query` is parsed by its last two hex values,
> because the labels are localized. On a laptop the 90 % CPU cap still applies on top. Verified under
> 5.1 on this laptop, on battery.
>
> **File Explorer opens on This PC, not Home** (`Set-ExplorerOpensThisPC`, 2026-12-01, the owner's
> ask), right after dark mode. It is Folder Options > "Open File Explorer to", stored per account
> as `HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced` `LaunchTo` (DWORD: 1 = This
> PC, 2 = Home, 3 = Downloads); written with the .NET registry API and read back, a mismatch is a
> step 0 failure. Explorer reads it for each new window, so nothing is restarted. Skipped in CI.
>
> **A "Sound" shortcut goes on the desktop** (`Add-SoundDesktopShortcut`, 2026-11-29). It opens the
> classic Sound dialog (playback and recording devices). It is the user's own `Sound.lnk`, embedded
> byte for byte as base64. That file was dragged out of Control Panel, so it is not a file
> shortcut: 146 bytes, no target path, only a shell ID list (Control Panel → Sound
> `{F2DDFC82-...}`). It names no user, drive or path, so the same bytes work on any machine. A
> `control mmsys.cpl` shortcut would behave the same but would not be the same file. An existing
> `Sound.lnk` is left alone. Verified by deleting the real one and letting the function recreate
> it: the hash was identical and `Shell.Application` resolves it to "Sound". Script 5 moves it
> with the rest of the Desktop.
>
> **The `.theme` file is applied through COM, not by opening it.** `Start-Process dark.theme`,
> `explorer.exe dark.theme` and the handler behind them
> (`rundll32 themecpl.dll,OpenThemeAction`) all exit 0 after ~100 ms on this build (26200,
> themecpl 26100.8117) **without applying anything** — verified from an elevated shell, from
> Explorer and from an interactive scheduled task, with a logged exit code each time. The
> coclass that handler is supposed to drive, "Windows Theme Manager 2 API"
> (`{9324DA94-50EC-4A14-A770-E90CA03E7C8F}`, `themeui.dll`), works when called directly:
> `IThemeManager2` (`{C1E8C83E-845D-4D95-81DB-E283FDFFC000}`) `Init(0)` then
> `AddAndSelectTheme(0, path, 0, 0)` switches `CurrentTheme` and the wallpaper in ~300 ms and
> opens no Settings window, so nothing has to be closed to keep the run unattended. The
> interface is undocumented; the vtable in the script is the ThemeTool/SecureUxTheme layout and
> every slot before `AddAndSelectTheme` has to stay put. The registry write still runs
> afterwards, so a session with no desktop (PowerShell Direct in the VM test) ends up dark too.
>
> **Every long native command runs behind one live status line (`sources\status-line.ps1`), and
> the DISM ones are verified afterwards.** Seen in the VirtualBox run: `Enabling feature(s) 37.8%`
> sat still for minutes. That is DISM fetching the .NET 3.5 payload from Windows Update (a fresh
> install has none locally), and DISM's own bar cannot tell that from a hang; `Start-Process
> -Wait` on `wsl --install` or an installer showed nothing at all. (The screenshot's real freeze
> was something else: the console title read *Select Administrator: Windows PowerShell* — a click
> inside the window had started a QuickEdit selection, and conhost blocks every write until
> Esc/Enter ends it. Nothing the script does can be seen while that is on.)
> `Invoke-CommandWithStatus` captures the tool's stdout/stderr to temp files and redraws a single
> line in place every 500 ms, cut to the window width, so a 20-minute step still costs one row:
> `Enabling .NET Framework 3.5 [#######-------------]  37.8% / | 4m 12s | net 2.4 MB/s (61 MB) | cpu 43% | CBS.log +18.3 MB | DISM Package Manager: ...`
> Most important first, because the tail is what a narrow window cuts: the tool's own percentage
> (DISM keeps printing its bar when redirected, verified; installers print none), a **spinner that
> ticks every redraw** so the line moves even when every number is flat, elapsed time, **network
> receive rate + total since the step began** (the one thing that moves while DISM sits at 37.8 %
> or `wsl --install` downloads), **CPU of the launched process plus `-WatchProcess` names plus
> the `svchost` processes hosting `-WatchService` names** (`TiWorker`/`TrustedInstaller` and the
> `wuauserv`/`DoSvc`/`BITS` services for DISM, `msiexec` + `msiserver` for an MSI — the download
> half of a feature enable runs inside those services, and without them the line showed
> `cpu 0%` while the payload streamed in; service → PID comes from `Win32_Service`, sampled once
> a second), `CBS.log` growth, and the last
> real message in `dism.log` (CSI lines, PID/TID and `- CClass::Method` suffixes and the bare
> `DISM.EXE:` footer are skipped). Nothing is drawn for the first second, so quick queries
> (`wsl -l -q`) stay silent. Redirected output (CI) gets a plain line only when the whole
> percentage changes or every 30 s.
>
> **(History) nvm 2.0's shim mode is why Node moved to its installer on 2026-12-01, and why it is
> back on nvm in link mode, not shim mode, since 2026-12-02.** The scoop `main` bucket moved `nvm` to
> 2.0.0 in September 2026. v2 runs in *shim mode*: Zig-built `node.exe`/`npm.exe`/`pnpm.exe` shims
> in `scoop\persist\nvm\.nodejs` on PATH, the real `npm.cmd` in a version folder that is not, and
> `npm prefix -g` = that version folder, so `npm install -g` put the CLIs where no new terminal
> could see them. Every caller needed a workaround (`npm`, never `npm.cmd`; script 3 prepending the
> prefix to the User PATH), and on Server Core nvm could not sign its scripts, so npm did not run
> at all. With link mode and the machine prefix none of that is left; `npm` (not `npm.cmd`)
> stays the rule in every call site anyway.
>
> **Delivery Optimization is switched to HTTP-only (policy `DODownloadMode=0`) before the first
> download.** Every store-backed download here goes through DO — the Ubuntu distro from
> `wsl --install`, msstore winget packages such as the NVIDIA App, Windows Update payloads — and
> in the default "LAN" mode DO looks for peers before each one, which on a NAT VM or a home
> network finds nothing and only delays the start. The policy value outranks the Settings toggle,
> is machine-wide and just means "no peer sharing", so it is left in place. Check → act → verify
> (read back, `DoSvc` restarted so it applies now, `Get-DOConfig` reports `CdnOnly`); a refused
> write is a warning, not a failure. Verified on this host and reverted afterwards.
>
> **QuickEdit is switched off for the console at the start of the run, so a click cannot pause
> it.** With QuickEdit on (the conhost default), one click inside the window starts a text
> selection and conhost blocks every write until Esc/Enter — the title reads *Select
> Administrator: Windows PowerShell* and the run looks frozen. It happened twice in the
> VirtualBox test runs. `remote-call.ps1` clears `ENABLE_QUICK_EDIT_MODE` (0x40) on
> `STD_INPUT_HANDLE` before the download (inline, since `status-line.ps1` is not on disk yet)
> and step 0 does it again through `Disable-ConsoleQuickEdit`. The console is shared by every
> script `run-all.bat` calls, so once per window is enough; nothing is persisted and other
> windows keep their setting. Verified in a spawned console: forced on, switched off, read back.
>
> **A feature the edition does not have is "not available", not "failed".** On Windows 11 Home
> `Microsoft-Hyper-V-All` does not exist: `Get-WindowsOptionalFeature` returns nothing for it and
> DISM exits `-2146498548` (`0x800F080C`, unknown feature). The WSL loop used to print *Failed
> to enable ... Enable it manually, reboot, then rerun* — advice nobody can follow on Home.
> `Test-WindowsFeatureAvailable` now gates every enable, `Enable-WindowsFeature` returns
> `NotAvailable` with the edition name, and the loop continues without setting the reboot flag.
> Seen on the VirtualBox test VM, whose unattended install used image index 1 = Home.
>
> **Full Hyper-V (`Microsoft-Hyper-V-All`) is not enabled any more (2026-12-01).** WSL2 runs on
> `VirtualMachinePlatform` (+ `HypervisorPlatform`, kept because it was enabled before and costs
> nothing), Home does not have Hyper-V at all, and Docker Desktop enables what it needs itself. A
> machine that already has it keeps it; nothing here disables a feature. `Ensure-HypervisorBoot`
> (`bcdedit hypervisorlaunchtype auto`) now runs on every pass, not only after reading
> "virtualization is not enabled" in wsl.exe's text, and a value it had to change asks for a reboot.
>
> **Whether WSL is installed is decided by the WSL package, never by wsl.exe's text**
> (`Test-WslInstalled`: `Program Files\WSL\wsl.exe`, or a `wsl.exe` that answers `--version` with
> exit 0). The old checks matched `not installed` in `wsl --status`, which is localized and so
> silently wrong on a non-English Windows.
>
> **.NET 3.5 is enabled in the background: started right after the DO tuning, collected just
> before the WSL features.** `Start-WindowsFeatureEnable` launches DISM through
> `Start-CommandCapture` (the status helper split into start + `Wait-CommandWithStatus`) and
> returns a handle; git, Scoop, gh, 7-Zip, Python, the redistributables, the .NET runtimes, Java
> and Node all install while DISM sits in the Windows Update queue. `Enable-WindowsFeature
> -Started` then collects it: if DISM is still running the same one-line status attaches to it
> and *that* is where the wait shows (`... is still enabling in the background (running for
> 212s); waiting for it...`); if it already finished, only the result is verified. The collect
> point is fixed by one rule — it must precede the next DISM call (the WSL features), because
> two CBS operations cannot run at once. A media attempt that fails still falls through to a
> foreground WU attempt. If step 0 dies before the collect, the orphaned DISM simply finishes on
> its own and the next run sees "already enabled".
>
> **.NET 3.5 is enabled from install media when any is reachable.** The 37.8 % stall is DISM
> asking Windows Update for the 68 MB payload, and on a fresh install that request queues behind
> WU's first-boot scan and Delivery Optimization's peer lookup (which finds nothing on a NAT VM).
> `Find-FeaturePayloadSource` looks on every ready drive for `sources\sxs\*netfx3*.cab` — the
> ISO still attached to a VM, the USB stick still in a real machine — and `Enable-WindowsFeature
> -Source` passes it as `/Source:<sxs> /LimitAccess`, so Windows Update is never contacted and
> the step finishes in well under a minute. A media attempt that does not verify (wrong build on
> the media, unreadable drive) falls through to the plain WU attempt before anything is reported
> as failed. The VirtualBox test VM (`Win`) therefore keeps `Z:\Downloads\Win11_25H2_English_x64_v2.iso`
> attached on SATA port 2 with the boot order set to disk first, so the ISO never boots; it also
> runs 4 CPUs / 8 GB, because on the 2-CPU / 4 GB default TiWorker shared two cores with WU's
> first-boot scan and every servicing step crawled. The media's build must match the guest
> (`10.0.26200` here); a Windows 10 ISO's payload is refused with 0x800f081f and the fallback runs.
>
> **The WSL installer and the Ubuntu image are prefetched into `%ProgramData%\PCSetup\cache`.**
> Both start downloading in the background right after the .NET 3.5 job (curl, resumable with
> `-C -`, status line attachable) and only when needed: the WSL MSI when `wsl --status` says not
> installed, the image when `Ubuntu-24.04` is not registered. Sources are first-party only — the
> MSI is the `wsl.<ver>.x64.msi` asset of the latest `microsoft/WSL` GitHub release (the same
> file winget installs, ~260 MB) and the image is Canonical's
> `ubuntu-noble-wsl-amd64-wsl.rootfs.tar.gz` from `cloud-images.ubuntu.com` (~360 MB). Before
> use the MSI must carry a valid Microsoft Authenticode signature and the image must match
> Canonical's freshly fetched `SHA256SUMS`; a file that fails is deleted and the online path
> (winget / `wsl --install -d`) runs as before. The WSL section then installs from cache with
> `msiexec /i /quiet /norestart` and registers with `wsl --install --from-file <image> --name
> Ubuntu-24.04 --no-launch` (WSL 2.4.4+, older falls back), which skips the Store and Delivery
> Optimization entirely — the step becomes extraction time only. Because the features force a
> reboot on a fresh install, the WSL section returns early on run 1; any download still running
> at the end of the script is **finished before exit** so run 2 finds both files cached and
> waits for nothing. Tested without the network through `file://` URLs (curl handles them).
>
> **In the VirtualBox test VM WSL2 cannot start at all**, whatever the speed: nested VT-x is
> off and cannot be turned on while the host runs Hyper-V (VirtualBox is on Hyper-V's platform
> layer there). Everything before the WSL section is a valid test in that VM; WSL itself needs
> real hardware or a Hyper-V VM.
>
> **The distro fallback chain stops at the first `HCS_E_HYPERV_NOT_INSTALLED` / `0x80370102`.**
> Seen in that VM on 2026-09-18: the cached-image registration failed with
> `Wsl/Service/RegisterDistro/CreateVm/HCS/HCS_E_HYPERV_NOT_INSTALLED`, and `Install-WslDistro`
> then ran `wsl --install` (2m50s, 395 MB), the legacy syntax (4m14s, 389 MB), the winget
> Ubuntu app (1m47s, 358 MB) and `ubuntu2404 install --root` (`0x80370102`) — nine more
> minutes and ~1.1 GB to fail four more times with the same cause, because every method needs
> the same VM. `Get-WslVmBlocker` classifies each attempt's output; on a match the chain
> returns at once with a message naming the cause per machine type (SVM/VT-x off in the
> firmware, nested virtualization off for a Hyper-V guest, impossible in VirtualBox on a
> Hyper-V host, or reboot pending). It matches the error names, **not** the words "Virtual
> Machine Platform", which `wsl --install` also prints while enabling the feature. A WMI
> pre-check cannot do this job: this Hyper-V host and the VirtualBox guest both report
> `HypervisorPresent=True` and `VMMonitorModeExtensions=False`, so only wsl.exe's own error
> tells them apart. **Since 2026-11-30 a WSL that does not end up installed is a failure of step 0
> (exit 1), unless a reboot is pending.** That covers a feature that failed to enable, a missing
> `wsl.exe` with no reboot pending, and `Ubuntu-24.04` not registered at the end. With a reboot
> pending, the flag makes remote-call reboot and resume, so that is not a failure. Before this it
> was yellow text, and step 0 exited 0 on machines with no Ubuntu. Script 2 then fails its WSL
> section with a pointer to step 0, unless the reboot flag is present. A VM that cannot start WSL2
> at all therefore reports step 0 as failed, which is the truth about that machine.
> `Install-WslDistro` also stopped returning `$true` for "Ubuntu app installed but not
> registered".
>
> **winget prints nothing while captured, so every winget install runs behind the line too.**
> winget draws its progress bar only on a console it owns; with stdout redirected it emits
> just "Found ...", "Downloading https://...", "Successfully verified installer hash",
> "Starting package install..." — verified with `winget download` captured to a file. The
> `Microsoft.WSL` package (hundreds of MB) therefore looked hung for minutes in the VM. Step 0's
> `Install-WingetPackage`, script 2's `Install-WingetApp` + the Dokan fallback and script 6's
> `Install-WingetApp` all go through `Invoke-CommandWithStatus` now, with
> `--disable-interactivity` so a captured winget can never sit on a prompt, watching `msiexec`
> + `msiserver`. For tools without a percentage the line carries **the tool's last stdout line**
> (`Get-LastOutputLine`) in the slot DISM uses for its log message, so the phase is visible:
> `Installing Windows Subsystem for Linux (winget) / | 1m 40s | net 9.8 MB/s (412 MB) | cpu 3% | Downloading https://github.com/microsoft/WSL/releases/download/2.6.1/wsl.2.6.1.0.x64.msi`.
>
> Where it is used: step 0's `Enable-WindowsFeature` (NetFx3 + the three WSL features: check →
> act → verify with `Get-WindowsOptionalFeature`, never the exit code) and `Invoke-ProcessCapture`
> (`wsl --install`, the Ubuntu registration — same return contract as before, with a `-Label`);
> the generated scripts of **2** (the direct EXEs, Dokan, IceDrive), **3** (each `npm install -g`, whose output is now captured — the last 5 lines are
> printed on a failed attempt) and **6** (TexTools, FFLogs) dot-source the same file with
> `. "%~dp0sources\status-line.ps1"`, which is why it lives under `sources\` — already on
> `remote-call.ps1`'s allowlist, so the temp workspace has it. Traps inside: `.ExitCode` is
> `$null` after the process exits unless `.Handle` was touched first (DISM's 3010 would be lost);
> the temp stdout file must be opened with `FileShare.ReadWrite` while the tool holds it;
> `Start-Process` rejects an empty string inside `-ArgumentList`, so blanks are filtered; `wsl.exe`
> writes UTF-16, so NULs are stripped from the captured output. Verified in a real console via a
> buffer dump (one line remains where the bar ran) and with a fake tool that prints percentages
> and exits 7. NetFx3 stays a **warning** when it cannot be enabled — nothing later depends on it
> and a machine without Windows Update access should not fail step 0 over an optional runtime.
>
> Gotcha met while testing: flipping the two values by hand makes Windows **rewrite
> `%LOCALAPPDATA%\Microsoft\Windows\Themes\Custom.theme`** with `SystemMode=Light`, and
> re-applying that file (as the same-path current theme) is a no-op — so "restore the previous
> theme" after a light/dark round-trip does not bring dark back on its own. The setup script
> never restores anything, so this only matters for tests that toggle the values.

> **git is installed before Scoop exists, and the order is the whole point.** Scoop cannot function
> without git — `scoop update` and every `scoop bucket add` are git operations. The original order
> ran `scoop update` and only *then* installed git *through Scoop*, so on a genuinely fresh machine
> the run died at `Scoop update failed` before ever reaching the line that would have fixed it.
> Until 2026-12-01 MinGit and gh were extracted from release zips into
> `%ProgramData%\PCSetup\bootstrap` first. Now the real Git installer runs right after winget, and
> MinGit is only the fallback where winget cannot run (the CI container), signature-checked; gh is
> no longer bootstrapped at all (its MSI comes later, nothing before it needs gh).

> **Bootstrap PATH entries are appended last, never prepended.** An installed `git` has to win
> over the portable copy. `Refresh-SetupEnvironment` rebuilds `$env:Path` from scratch on every
> call (machine PATH, then user PATH, then a few known folders such as nvm's folder, its `.nodejs` and
> `C:\ProgramData\npm` that a fresh install has not broadcast yet), so it re-appends
> `$script:BootstrapPaths` at the end — drop that and the fallback disappears from PATH mid-run,
> taking `scoop bucket add` with it.

> The bootstrap deliberately uses `[Net.WebClient]` + `[IO.Compression.ZipFile]` instead of
> `Invoke-WebRequest` + `Expand-Archive`. Those cmdlets live in `Microsoft.PowerShell.Utility` /
> `.Archive`, which an inherited PS7 `PSModulePath` can make unloadable — the same failure this
> script already works around with `Ensure-GetFileHashCommand`, and which `0-init-prereqs.bat` now
> prevents outright with `set "PSModulePath="`.

### 0.1-ownerships.bat
Takes ownership of **every drive except the Windows one** (owner's ask, 2026-12-01): the account
running the setup becomes owner of every file and folder, and `OWNER RIGHTS` (`*S-1-3-4`) gets full
control - the same as script 9's "Take Ownership" entry (`takeown /f <path>` +
`icacls <path> /grant *S-1-3-4:F`). After a format the data drives still carry the old
installation's SIDs, so nothing on them can be changed without this. The menu, worker and report
are `sources\ownership-drives.ps1` (`-Mode Menu|Worker|Report|Wait`) plus the shared checklist in
`sources\console-menu.ps1` (`Show-Checklist`, `Test-InteractiveConsole`); the takeown/icacls work
itself, the exclusions and the refusal of Windows folders are `sources\take-ownership.ps1`, which
script 9's folder and drive entries run too.

- **Menu.** It prints the drives (letter, label, type, used/size) and a timed checklist, like
  step 5: 15 s, the first key switches to 60 s, Space toggles a drive, Enter chooses, and there is a
  *Skip* action. **When the countdown runs out, it starts with whatever is checked at that moment,
  never with what is highlighted.** The default is every fixed NTFS/ReFS drive except Windows and
  except the drives already done; removable drives are listed unchecked. "Already done" is keyed by
  volume GUID in `%ProgramData%\PCSetup\ownership\done.json`, so it follows the disk, not the
  letter. **The Windows drive is never offered and the worker refuses it**: taking ownership of it
  breaks Windows. Without an interactive console (CI, PowerShell Direct, `PCSETUP_NO_MENU=1`) it
  goes ahead with the default.
- **Worker.** Started as a hidden `powershell.exe` at below-normal priority, with
  `%SystemRoot%` as working directory (`remote-call.ps1` deletes its temp workspace when the run
  ends, and a process sitting in it would keep the folder). The step returns at once and the setup
  goes on installing. Status goes to `%ProgramData%\PCSetup\ownership\status.json` (state, PID +
  start ticks, counts, current folder, failures), the log to `<run log>-ownership.log`. At the end
  each drive is verified: the root and every top-level item must be owned by the running user's SID.
- **Report / Wait.** `run-all.bat` runs `-Mode Report` at the end (running = note, done = fine,
  failed or killed = failure). `remote-call.ps1` runs `-Mode Wait` before its automatic reboot,
  with `PSModulePath` removed for that child: from an elevated PowerShell 7, Windows PowerShell
  inherited PS7's module path, lost `ConvertFrom-Json`, read no status, said "never started" and
  let the reboot cut the worker off. A run that offers no drive writes a "skipped" status, so a
  stale "failed" for a drive that is gone does not fail every later run.
- **Launcher traps (found in review, 2026-12-01).** `$p.Handle` is read right after
  `Start-Process -PassThru`, or `.ExitCode` is `$null` once the worker exits and a worker done in
  under 2 s read as failed. The launcher writes its "running" status only if the worker has not
  already written its own, so a fast worker's "done" is not overwritten. `[IO.File]::Replace`
  takes `[NullString]::Value`, not `$null` (PowerShell passes `""`, "The path is not of a legal
  form" - the status file was never updated in the first live run).

> **Links are never followed, and the recursive tools cannot be trusted with that.** Verified
> 2026-12-01: `takeown /r` and `icacls /t` both walk **into** junctions and symbolic links, `/l`
> included. One junction on D: pointing at `C:\Windows` would hand Windows to the user. So the tree
> is walked first (`sources\link-safe-tree.ps1`, shared with script 5's permission reset;
> `\\?\` paths, `EnumerateFileSystemInfos`, no link following) and the recursive
> pair runs only on subtrees that contain no reparse point and nothing excluded. A folder that does
> contain one gets the non-recursive form on itself and on `dir\*` (checked: that changes the link,
> not its target), and recursion continues below it by hand. A folder admins cannot even list is
> taken first, then listed again. `takeown` does not accept `\\?\` paths, so they are stripped for
> the tools; `/d` takes the localized "yes" letter.
>
> **Folders Windows owns on purpose are left alone**: `System Volume Information`, `$RECYCLE.BIN`,
> `WindowsApps`, `ModifiableWindowsApps`, `WpSystem` (Store apps installed on that drive break if
> they change hands), `$WinREAgent`, `Config.Msi` anywhere; `Recovery`, `XboxGames`,
> `pagefile.sys`, `swapfile.sys`, `hiberfil.sys` and `DumpStack.log*` at the root.
>
> Tested: the tree walk on a scratch tree (a junction's target outside stayed owned by SYSTEM, the
> excluded folder was untouched, an admin-unlistable folder was taken), and the checklist timeout
> in a real console. `setup.tests.ps1` (`0.1-ownerships`) repeats the junction case under Windows
> PowerShell 5.1 when elevated, checks the Windows drive is never offered, the exclusion lists,
> that only link-free subtrees get the recursive call, and the `[double]` sort in `run-all.bat`.
>
> **Script 9's drive "Take Ownership" entry has the same junction risk and is left as it is.** It
> runs the plain recursive pair from Explorer, so on a drive holding a junction into `C:\` it
> follows it. Use step 0.1 for whole drives.

### 1-delete-node-modules.bat
Recursively finds and deletes all `node_modules` folders on all fixed hard drives. Useful for reclaiming disk space.

### 2-setup-windows.bat
Main Windows application setup. **Scoop, 7-Zip, Python, Git, gh, VC++ redistributables, the .NET
runtimes, Node, the CPU cap and `.wslconfig` come from `0-init-prereqs.bat`**, not from here. This
script installs the applications (cloudflared included: the `cloudflared\` scripts only check for
it), deploys the WezTerm config + PowerShell profile block, and sets up Claude Code in Windows and
WSL. `PCSETUP_GENERATE_ONLY=1` writes `%TEMP%\temp-setup.ps1` and stops (parsed under 5.1 by
`setup.tests.ps1`).

Apps are declared in the `$wingetApps` table (a row is `Id`, `Name`, and optional `Source` for
msstore-only packages, `Scope = 'machine'`, `Appx` for an MSIX, `Scoop` for the old copy it
replaces). Every entry is verified after install and anything that failed is listed at the end,
with the script exiting non-zero.

**winget (real installers):** Chrome, WinRAR, VLC, Spotify (msstore), HandBrake, ShareX, Notepad++, Telegram, qBittorrent, cloudflared, Firefox, PuTTY, WinSCP, BleachBit, WizTree, EarTrumpet (MSIX; HKCU Run entry through its package app ID), Sourcetree, VS Code, GitHub Desktop, OnlyOffice, Streamlabs Desktop, Clink (autorun for all users), Bulk Crap Uninstaller, K-Lite Codec Pack Mega, pCloud Drive, Remote Desktop Manager, AdGuard, ProtonVPN, DirectX Runtime, Winamp, 2FAGuard, Stremio (+ its addons, see below), Claude Desktop, Kiro, Rufus, PowerShell 7, Chrome Remote Desktop host, .NET 10 SDK, WezTerm, Docker Desktop, Patch My PC, NVIDIA App (msstore)
**Scoop, all users (`scoop install -g`, only what has no installer):** OnTopReplica (zip-only, no release since 2018), JetBrainsMono Nerd Font (verified in `HKLM\...\Fonts` and `C:\Windows\Fonts`)

> **Every account, not just the one running the setup (2026-12-01).** Rows with
> `Scope = 'machine'` - ShareX, WinSCP, BleachBit, EarTrumpet, Sourcetree, VS Code, GitHub Desktop,
> Claude Desktop, Kiro, Rufus, PowerShell 7, Chrome Remote Desktop - go through
> `Install-WingetMachineApp` (`sources\winget-scope.ps1`) and are verified with
> `winget list --scope machine` (or the provisioned MSIX). A per-user copy from an older run is
> migrated: its processes closed, its own silent uninstaller run from the elevated script
> (`Invoke-UserUninstall`, see "No UAC prompt" above), the machine install, verified. Done on
> this PC on 2026-12-01 for all seven, with no prompt.
> Claude Desktop, EarTrumpet and PowerShell 7 are MSIX: the package is **provisioned** for all
> accounts (`Add-AppxProvisionedPackage`) and the same package already installed for this account
> is **not** uninstalled, because that deletes the app's data. Telegram and 2FAGuard stay per-user:
> their only "machine" option is a portable zip. Rufus is a winget portable (a bare exe) in machine
> scope (`Program Files\WinGet\Packages`, a `rufus.exe` link in `Program Files\WinGet\Links`), so
> `sources\rufus.ps1` resolves it and script 2 writes the all-users Start menu shortcut;
> `optional\open-rufus-latest.bat` opens that copy. Chrome Remote Desktop used to be a direct MSI
> download (`Install-DirectMsi`, removed); it is the winget row `Google.ChromeRemoteDesktopHost`
> now. Clink's autorun is installed with `--allusers` and the old HKCU entry removed. The Scoop
> apps are installed `-g` (`Install-ScoopGlobalApp` in `sources\remove-scoop-copy.ps1`), and the
> per-user copy is retired once the global one verified.
>
> **The WezTerm config now finds pwsh at run time and uses the Nerd Font with a fallback.** The
> shipped `.wezterm.lua` hardcoded `C:\Program Files\PowerShell\7\pwsh.exe`, which the MSIX
> PowerShell does not have, so WezTerm silently opened 5.1. `find_pwsh()` globs Program Files and
> `%LOCALAPPDATA%\Microsoft\WindowsApps` (the MSIX alias is a reparse point `io.open` cannot read;
> `wezterm.glob` sees it). The font is `font_with_fallback({ 'JetBrainsMono Nerd Font', 'JetBrains
> Mono' })`. An existing file is still the user's, but exactly those two blocks as this script
> once wrote them are replaced, after a `.before-pcsetup-<stamp>` backup; a hand-edited file is
> left alone with a note.
>
> **IceDrive and Dokan signatures are checked against the real publishers:** IceDrive's installer
> must be Authenticode-valid and signed by `O=Ice Privacy LTD`; the Dokan MSI fallback is
> `Dokan_x64.msi` (the 2.x asset name; the old `DokanSetup_..._x64.msi` pattern matched nothing)
> signed by `CN=LEOSAC`. Claude Code's Windows `install.ps1` is downloaded to a file and checked
> before it runs (never `irm | iex`), and Claude Code in WSL targets `Ubuntu-24.04` by name.

> **GUI apps come from their real installers, never from Scoop (2026-12-01).** Scoop's GUI
> manifests are portable: a zip, or the vendor's setup opened with 7-Zip (`setup.exe#/dl.7z`) and
> **never run**. WinRAR "was not installed" after a full run because of it: `WinRAR.exe` existed
> under `scoop\apps`, but there was no right-click menu (`*\shellex\ContextMenuHandlers\WinRAR`),
> `.rar` stayed on Windows' own handler, there was no Apps entry, and the copy existed for one
> account. The manifest's own note said "Set up context menu within settings window". The same was
> true for every app in the old Scoop table (Chrome, Firefox, qBittorrent and Streamlabs were opened
> with 7-Zip; the rest were portable zips), and for Steam/Epic/Prism in script 6. A row in
> `$wingetApps` can carry `Scoop = '<package>'`: after the winget loop, `sources\remove-scoop-copy.ps1`
> removes that Scoop copy **only if the installed one verified**. It closes only processes running
> from that app's Scoop folder and runs `scoop uninstall` **without `-p`**, so `scoop\persist` is
> kept. Checked before the switch on this PC: every persist folder held stock files only, Chrome's
> profile lives in `%LOCALAPPDATA%\Google\Chrome\User Data` either way, and the Scoop Steam was
> the unrun 7 MB setup. **Spotify comes from the Store** (`9NCBCSZSJRSB`), because its own
> installer refuses to run elevated. Git, gh, 7-Zip, Python, Java and Node moved to installers in
> step 0 too (see `0-init-prereqs.bat`); the installed 7-Zip is also Scoop's extractor now.
>
> **Retiring a Scoop copy broke every shortcut that pointed into it, Scoop's own excepted.** After
> the switch, Chrome's taskbar pin was a blank icon: `scoop uninstall` deletes its `Scoop Apps`
> Start folder, but the taskbar pin, the Chrome web-app shortcuts (WhatsApp Web, SSH Console,
> Chrome Remote Desktop: `chrome_proxy.exe --app-id=...`), the Desktop profile shortcut and the
> user-level Firefox/Epic entries still aimed at `scoop\apps\<app>\current\...`. 14 on this PC.
> `Repair-ScoopShortcuts` (same file, called after every retirement loop) repoints any `.lnk`
> whose target is missing and under `scoop\apps` to the same file name in the installed copy
> (found through App Paths and the all-users Start shortcuts). It edits the file **in place**,
> because pins are bound to that exact file; arguments and the web apps' AppUserModelID survive
> (checked). Not found = nothing deleted; in script 2 every shortcut left unrepaired is a failure
> (`Repair-ScoopShortcuts` returns the count; scripts 6 and setup-work only report it). Re-take
> `setup-start-menu.bat backup` afterwards: the committed `start-menu-shortcuts\` copies still hold
> the Scoop paths.
>
> **The real WinRAR installer still left no right-click menu here, because script 7 forces the
> classic menu.** WinRAR 7 registers its commands only in Windows 11's new menu (the sparse package
> `WinRAR.ShellExtension`) and leaves `HKCU\Software\WinRAR\Setup\LegacyMenu = 0`, so its classic
> handler (`{B41DB860-64E4-11D2-9906-E49FADC173CA}`, `RarExt.dll`, registered by the installer) is
> not under any `ContextMenuHandlers` key. Script 2 adds it under `HKLM\SOFTWARE\Classes` (`*` and
> `Folder` context menu, `Directory`/`Drive`/`Folder` drag-drop) and sets `LegacyMenu = 1`.
> Verified with `Shell.Application` verbs on a file: no WinRAR entries before, "Add to archive..."
> and the rest after. **Those verbs do not list cascaded submenus**: with WinRAR's default cascaded
> menu (and 7-Zip's), the entries are absent from `Verbs()` even when they work, so test with
> `CascadedMenu = 0` and put it back.

> **Driver Booster is no longer installed (2026-12-01, the owner's call).** It was a winget row
> here, followed by `sources\remove-driver-booster-autostart.ps1` (its installer registers three
> elevated logon tasks, one of them *SkipUAC*, and `update-all.bat` re-ran the cleanup after every
> upgrade). Both are gone; `uninstall\driver-booster.bat` removes it completely and still uses that
> helper, whose decoy test in `setup.tests.ps1` stays.

> **Docker Desktop is here so `test-local.bat` can actually be run.** Without it the container
> test only ever runs in GitHub Actions, which is how the fresh-install path went unexercised long
> enough for `remote-call.ps1` to skip every setup script unnoticed. It installs like any other
> row in `$wingetApps` — `Install-WingetApp` skips it if `Test-WingetApp` already finds it, and
> verifies with `winget list` afterwards rather than trusting winget's exit code.
>
> Two manual steps remain after install, neither scriptable from here: Docker needs a reboot (it
> enables the Containers and Hyper-V features), and it starts in **Linux** container mode. The
> Windows Server Core image needs Windows containers —
> `& "$env:ProgramFiles\Docker\Docker\DockerCli.exe" -SwitchDaemon` with Docker running, or
> right-click the tray icon → *Switch to Windows containers*.
> **The CPU cap is for laptops only since 2026-12-18 (the owner's call).** The desktop (Ryzen 9
> 9950X3D) ran at about 60 C and the cap only slowed it down. `Test-IsLaptop` asks for
> `PCSystemType` 2 or a portable chassis type, never for a battery: a desktop on a USB UPS has one.
> On a desktop step 0 puts an old 90 back to 100 and leaves any other value alone. A PC type that
> cannot be read is a failure and changes nothing.
>
> **Laptop limits after the 2026-11-20 FFXIV crashes: CPU max 90 %, WSL capped at 4 GB.** Since
> 2026-12-01 step 0 owns both (`Set-CpuMaxProcessorState`, `Set-WslMemoryCap`): `PROCTHROTTLEMAX`
> 90 on AC and DC in every power plan (at 100 % the i9-14900HX overheated), read back per plan,
> and `%USERPROFILE%\.wslconfig` with `memory=4GB` only when no `.wslconfig` exists. Diagnosis,
> for next time: the "laptop shut off" was **commit exhaustion, not a power-off** - no Kernel-Power
> 41; the Resource-Exhaustion operational log (id 1003) shows commit charge 42.55 of 42.64 GB,
> `dwm.exe` crashed with `0xc00001ad` (black screen) and Windows was thrashing 26 GB of page file.
> The trigger was vnavmesh building the navmesh for the zone the character was logged out in
> (`e3f1`, Yanxia): `[vnavmesh] ... OutOfMemoryException` in `dalamud.log`, never cached, so every
> login restarted it. `AutoLoadNavmesh` was set to `false` in Me's `pluginConfigs\vnavmesh.json`.
> Read `dalamud.log` by counting lines per `[Plugin]` per minute; the multi-MB size is Dalamud's
> `TROUBLESHOOTING:` blob repeated per plugin load, not an error.

> **Stremio and its addons (2026-12-12, the owner's ask).** Stremio is the winget row
> `Stremio.Stremio` (4.x; per-user exception: its Nullsoft installer only installs into
> `%LOCALAPPDATA%\Programs\LNV\Stremio-4`, HKCU uninstall entry). After the winget loop, script 2
> runs `sources\stremio-addons.ps1` as a child process (own log `<run log>-stremio-addons.log`); a
> non-zero exit is the failure `Stremio addons`. The addons are one table in that file
> (`Get-StremioAddonList`: WatchHub, OpenSubtitles v3, Torrentio). Add one by adding a row with
> its manifest URL. `-ReportOnly` lists what is missing and changes nothing.
> - **Where addons live:** the web app's localStorage (`addons`, `addonsLastModified`), a LevelDB
>   in the QtWebEngine profile, so nothing writes it from outside. The helper starts `stremio.exe`
>   with `QTWEBENGINE_REMOTE_DEBUGGING=<free port>` (Qt's own switch, loopback only) and calls the
>   app's own service over the DevTools protocol: `API.addons.save()` / `.load()` /
>   `API.pushAddonCollection()`. The WebSocket client is .NET's, so it needs no node.
> - **Account or not (the owner's choice):** with nobody signed in (a fresh PC) the addons are
>   local to this Windows account. With an account signed in, `pushAddonCollection` also uploads
>   the collection, so the addons reach the other devices. Then the account's collection is pulled
>   first, and nothing is pushed when that pull fails: a stale local list must not overwrite a
>   newer one from another device.
> - **Verify:** after adding, Stremio is closed through its own `quit` event, started again, and
>   the list is read back from the new process. Every run opens Stremio (a minimized window is requested) for ~7 s to
>   read the list (12 s when it adds); a Stremio that was open is closed first and reopened
>   through `explorer.exe`, unelevated.
> - **Traps met building it (each has a test in `sources.tests.ps1`):**
>   - Stremio prints its player's and server's log on stdout. Inherited, it filled the caller's
>     output and held its pipe open; the helper redirects both streams and drops them.
>   - After `quit` the DevTools reply never comes, and under 5.1 `ReceiveAsync(...).Result` on
>     that dead connection never returned, cancellation token or not: the helper hung with
>     Stremio already closed. Every wait is `Task.Wait(ms)` now, the quit call does not wait for
>     an answer, and the socket is aborted instead of closed.
>   - `stremio.exe` runs elevated from a folder the user can write, so it must be signed by
>     `O=Smart Code OOD` or it is not started.
>   - **The Pirate Bay+ was asked for and is not in the table:** `thepiratebay-plus.strem.fun` no
>     longer resolves and Stremio's catalog does not list it. A dead row fails every run. The
>     catalog (`api.strem.io/addonscollection.json`) has no install counts, so "most popular" is
>     a fixed list.
> - It needs a desktop session and the network (the web app loads from `app.strem.io`). Without
>   them (PowerShell Direct in the VM test) the page never opens and that is a failure after 90 s.
> - Tested on this PC 2026-12-12 with an account signed in: Torrentio added, verified after the
>   restart, a second run found everything installed (exit 0). The path with no account is
>   covered only by the node test with a fake page, and the call from an elevated script 2 was
>   not run (the functions were run unelevated).

> **AdGuard must use the SockFilter network driver, and only a person can choose it (2026-12-18).**
> With the default WFP driver (`adgnetworkwfpdrv.sys`) Silver Palace froze for 100-400 ms many
> times a minute: CPU traces showed the game's network thread inside that driver during the freezes.
> The worst 50 s with AdGuard had 68 freezes over 100 ms, 100 s without it had none, and 100 s on
> SockFilter had three of about 185 ms (their cause was not checked). The 2026-12-17 blue screen
> (`0xD1`, P1=8 P2=2 P3=0) matches AdguardForWindows issue #6296, filed against the same driver.
> AdGuard 8.0.5604 has no documented switch, policy or file for the driver, and its settings
> database looks encrypted. So `sources\adguard-driver.ps1` only **checks** the running driver and
> prints a "TO DO BY HAND" note, at the end of script 2 and again at the end of `run-all`. It is a
> note, not a failure, like Chrome as default browser. The 90 % CPU cap was tested the same night
> and was not the cause.

**Direct download:** Discord, Discord Canary (both through `sources\repair-discord.ps1`, see below), IceDrive (+ Dokan)

> **IceDrive goes in before Dokan, and its installer is never run twice.** IceDrive bundles its own
> (older) Dokan driver and copies `dokan2.sys` with the shell copy UI, so when script 2 installed
> the newest Dokan *first* the IceDrive installer stopped on a **Confirm File Replace** dialog
> ("target file exists and is newer") even with `/S /NORESTART` — a blocked unattended run. Now
> IceDrive installs first (nothing to replace on a fresh machine) and `Ensure-DokanInstalled` runs
> afterwards only if Dokan is still missing; the old "repair Dokan then re-run the IceDrive
> installer" retry is gone because the second pass is exactly what prompts. The one case that
> cannot be made silent — a Dokan driver already present from something else, IceDrive not — is
> skipped with a pointer to `optional/setup-optional-software.bat`, which has an interactive
> IceDrive install for it. The post-install check polls (`Wait-InstalledCheck`) like the others.

> **Mudfish is not installed here any more.** Its installer stops on a question about its network
> driver that no silent switch answers (`/S` is honoured for the rest; the driver step is not),
> which blocked the whole unattended run in the VM. It moved to `optional/setup-optional-software.bat`,
> where installers are allowed to ask. Nothing in the numbered scripts may show a dialog.
**Other:** Claude Code (Windows and inside WSL), WSL itself

> **`claude --yolo` = `claude --dangerously-skip-permissions`, Windows and WSL.** Right after
> Claude Code is installed, `sources\install-claude-yolo.ps1` writes
> `%USERPROFILE%\.local\claude-wrap\claude.cmd` (swaps `--yolo`, then runs the untouched
> `.local\bin\claude.exe`) and puts that folder **first** in the User PATH; with `-WslDistro` it
> appends a `claude()` bash function to `~/.bashrc` between `# >>> PCSetup claude --yolo >>>`
> markers. Both are verified (resolves to the wrapper and prints the version / `type claude`
> shows the swap) and idempotent. It is a separate file because the wrapper is all `%VAR%`
> expansions that CMD would eat. Because the wrapper is also named `claude`, the "already
> installed" check tests `claude.exe` by path, not `Get-Command claude`.
>
> **The WSL `~/.local/bin` PATH line never reached `~/.bashrc`.** The inline
> `bash -c "... 'export PATH=\"\`$HOME...\"' >> ~/.bashrc"` closed the PowerShell string at `\"`
> (PowerShell does not treat `\` as an escape), so the install printed success and `claude` was
> "command not found" in WSL. The snippet is now base64 (`echo <b64> | base64 -d | bash`), runs on
> every pass rather than only after a fresh install, and is verified with `bash -ic "command -v claude"`.

> **Never `scoop uninstall steam` next to a real Steam.** The `games/steam` manifest's uninstaller
> is Steam's own `uninstall.exe /S`, which follows the **registry** InstallPath: removing an empty
> Scoop duplicate on 2026-11-19 uninstalled the real Steam in Program Files (x86) with its games.
> Script 6 no longer creates the duplicate; if one exists, delete only the Scoop app folder and
> shims by hand.

> **Installers that hand off to an updater are not registered the instant they return.** Discord
> and Claude Desktop are Squirrel-style setups: the setup exits, `Update.exe` finishes the job.
> winget printed *Successfully installed*, the check taken right after printed *FAILED to
> install*, and the app was fully there seconds later (verified in the VM: `winget list` found
> Discord, ARP entry present). Every post-install check in scripts 2 and 6 now polls for up to
> 90 s (`Wait-InstalledCheck`) before calling anything a failure. Inside the echo lines that is
> `if (^& $check)` — an unescaped `&` made CMD split the line and the generated function read
> `if ($`, a parse error that shipped for one round; the test pins the caret.

> **Discord and Discord Canary are installed by `sources\repair-discord.ps1`, no longer with `-s`
> (2026-11-30, the owner's report that "Discord usually ends up badly installed").** The `-s`
> install described below lays the files down but **never registers the host in `installer.db`**.
> That is exactly the `InconsistentInstallerState` crash in the repair-discord section. So script 2
> kept producing installs that only `optional\repair-discord.bat`, run by hand, fixed. Script 2 now
> runs the helper per channel (`-Channel stable` / `canary`, `-SkipLaunchWhenHealthy`) as a child
> process with its own log (`<run log>-discord-<channel>.log`), and records a failure for a
> channel that does not end up healthy. The helper behaves like this:
> - **Missing install** ("Update.exe is missing"): installs in normal mode, with the signature
>   checked, started unelevated through `explorer.exe`, then verifies the registration.
> - **Broken install:** repairs it the same way.
> - **Healthy install:** only checks it and does not open Discord.
> - **After a repair:** opens Discord and watches it for 30 s.
>
> Verified on this PC: both channels healthy, both checked in about 1 s each, nothing opened, exit
> 0. The paragraph below is kept for the winget and URL findings, which still hold.
>
> **(History) Discord and Discord Canary were direct downloads run with `-s`, not winget packages.** winget's
> manifests for both carry **no** switches: the maintainers removed `--silent` (winget-pkgs
> #77956, "no longer plays nicely"), so winget runs `DiscordSetup.exe` with no arguments — the
> installer UI shows and Discord is launched at the end, and launched from an elevated setup that
> comes with a **UAC prompt**, which is the opposite of unattended. Discord's own `-s` does what we
> need, verified in the VM on Canary: installs in ~13 s, writes the Start-menu/desktop shortcuts
> and the uninstall entry, **launches nothing**, and the app runs normally on its first start —
> that is when its updater creates `installer.db` and pulls the current build, i.e. the "first-run
> initialisation" winget was worried about simply happens at first launch. Chocolatey has used
> `-s` for years. No process is killed anywhere; the fix is to never open the app.
> **URL trap:** `https://discord.com/api/download?platform=win` (and `/download/canary`) redirects
> to the **x86** build even with `&arch=x64` appended — the old Canary line installed 32-bit
> 1.0.328 on a 64-bit machine. Only
> `https://discord.com/api/downloads/distributions/app/installers/latest?channel=<stable|canary>&platform=win&arch=x64`
> honours the architecture (that is the URL winget's manifest resolves to). The old Canary line
> also passed `/S`, which this installer ignores, so Canary never installed at all. Because winget
> still recognises the installed apps and would "upgrade" them interactively, both IDs sit in
> `update-all.bat`'s `$wingetSkip` table; Discord updates itself.

> **A failed Scoop install is sticky, and detection must not use `scoop list`.** Scoop keeps a
> failed app in `scoop list` forever with an empty `Version` and `Info='Install failed'`, so the old
> `$installed -match "(?m)^\s*$package\s+"` check matched it and printed *"already installed,
> skipping"* on every subsequent run. **VLC sat uninstalled for weeks because of this** — the one
> app that had failed was the one app the script would never retry. Detection is now
> `scoop prefix <app>`, which resolves the `current` junction that a failed install does not have;
> `scoop install` then purges the broken copy and retries on its own.

> **A direct-installer failure must not `throw`.** `Install-DirectExe` (and the `Install-DirectMsi` of the time) and the
> Mudfish/IceDrive blocks used to throw on failure, which aborted the entire script — one bad
> download meant *everything after it* (2FAGuard, Claude Desktop, Kiro, Rufus, PowerShell 7,
> WezTerm, the config deployment, Claude Code and the whole WSL section) silently never ran. They
> now record the failure and continue.

> **Never trust winget's exit code.** It returns nonzero for benign states such as "no applicable
> upgrade found", so `return ($LASTEXITCODE -eq 0)` reported false failures. Installs are confirmed
> with `winget list --id <id> -e` instead.

> **The NVIDIA App row is hardware-gated and optional.** A winget row can carry
> `RequiresGpu = 'NVIDIA'` (matched against `Win32_VideoController` names) and `Optional = $true`.
> Without an NVIDIA GPU the install is skipped with a note instead of attempted (the VirtualBox
> VM has a "VirtualBox Graphics Adapter"); with one, a failed install is a yellow "optional,
> continuing" rather than a recorded failure. Everything else in the table is still a failure
> when it does not verify.

> **Two entries were dead and failing silently:** `winamp` was removed from every Scoop bucket
> upstream (now installed as `Winamp.Winamp` via winget), and `Nvidia.NVIDIAApp` has never been a
> valid winget ID — the NVIDIA App is msstore-only, so it uses `XP8CLZL93F5Z4P` with
> `--source msstore`.

Also deploys `%USERPROFILE%\.wezterm.lua` (GPU-accelerated config with Catppuccin Mocha theme, multi-shell profiles, Ctrl+Shift keybindings for tabs/panes) and appends a WezTerm bell-notification block to `$PROFILE` (fires a Windows toast + tab flash when a command takes ≥ 10 seconds).

> **The block never reached an empty profile, and on this PC the 5.1 profile was a folder.**
> Found 2026-12-01: `Get-Content -Raw` of an empty file returns nothing, and "nothing `-notmatch`
> x" is false in 5.1, so the append was skipped while the check after it reported the failure. The
> content is now cast to `[string]`. Separately, `Documents\WindowsPowerShell\Microsoft.PowerShell_profile.ps1`
> was an empty **folder** (since 2026-02-25, origin unknown); an empty folder there is replaced by
> the file, a non-empty one is a failure that says so.
>
> **And once it was written, the block froze every PowerShell (2026-12-01).** It saved the old
> prompt with `Get-Item function:prompt`, which returns the **live** FunctionInfo; the next line
> (`$function:prompt = {...}`) rewrote that same object, so `& $global:_WezOrigPrompt` called the
> new prompt itself until the call stack overflowed. Each prompt took ~20 s of CPU in 5.1, so
> PowerShell, the "Open in PowerShell as Administrator" entry and WezTerm (which opens pwsh with the
> same block) all looked like they never started. The block now saves `$function:prompt` (the
> ScriptBlock, an immutable copy), is wrapped in `# >>> PCSetup WezTerm bell notification >>>`
> markers with a load-once guard, and the old block is removed verbatim from existing profiles
> (backup `.before-pcsetup-<stamp>`; an edited copy of it is a failure). The result is verified by
> loading the profile in a fresh 5.1 and calling `prompt` twice: no answer within 15 s is the failure
> `PowerShell profile <path> (prompt hangs)`. `setup.tests.ps1` runs the block in 5.1 and pwsh, loaded
> twice, and fails if the prompt takes 3 s.

### 3-setup-node.bat
Installs the npm-based CLI tools for every account. **Node.js (nvm, per user), npm and the machine npm prefix
`C:\ProgramData\npm` belong to `0-init-prereqs.bat`**, not here: this script checks that `node` and
`npm` run, that `npm config get prefix` is `C:\ProgramData\npm` and that the prefix is on the
machine PATH, and exits 1 with a pointer to step 0 otherwise. Each package is retried up to 4
times and verified by **running** `<prefix>\<command>.cmd --version` (a shim that exists is not a
CLI that works); the script exits non-zero listing anything that failed. It no longer touches
PATH. `PCSETUP_GENERATE_ONLY=1` writes the PowerShell file and stops (parsed under 5.1 by the tests).

**Installed packages:** OpenAI Codex CLI (`@openai/codex`), GitHub Copilot CLI (`@github/copilot`),
pnpm (Node 25+ no longer ships corepack; `verify-public-routes.ps1` and `1-delete-node-modules.bat`
use it, and only check for it)

Packages are declared in one `$npmPackages` table — add a CLI by adding a row (`Package`, `Name`,
`Command`). The installed-check lives *inside* `Install-NpmGlobalPackage`, mirroring
`Install-ScoopPackage` in `sources\init-prereqs.ps1`, so every row is guaranteed to end up
installed or reported as a failure; no call site can quietly opt a package out.

> **There is deliberately no gh-copilot extension step, and it cannot be added back.** The
> `github/gh-copilot` repo was archived in October 2025, and modern `gh` ships a built-in
> `gh copilot` command — so `gh extension install github/gh-copilot` now aborts with
> `"copilot" matches the name of a built-in command or alias` (exit 1) no matter how the machine is
> authenticated. `gh copilot` shells out to the standalone Copilot CLI that this script installs,
> so the capability is fully covered. The old branch could only ever fail or be skipped.

> **Redirection goes first on every generated line: `>>"%SCRIPT%" echo ...`.** Written the other
> way round, a line ending in a **standalone digit** is read by CMD as a file-handle redirect.
> `echo     $maxAttempts = 3>>"%SCRIPT%"` meant "append handle 3 to the file" — the `3` was eaten
> and `$maxAttempts = ` went to the console instead of the script. `$maxAttempts` was then `$null`,
> `1 -le $null` is false, so the retry loop **never ran a single attempt**: neither CLI was ever
> installed, every run printed `installation failed after  attempts` (note the missing number), and
> the script still exited 0. Only a *standalone* digit triggers this — the neighbouring
> `-bor 3072>>"%SCRIPT%"` is fine because `2` is preceded by `7`, not a space.

> **(History) The nvm 2.x shim fallback is gone (2026-12-01).** On Server Core nvm 2.x in shim mode
> could not verify the scripts it signs (`unable to read delegated script identity`), so every npm
> call failed and script 3 ran `npm-cli.js` through the real `node.exe` (`Get-NvmVersionDir`) and
> prepended nvm's version folder to the User PATH. Node is back on nvm since 2026-12-02 but in
> **link mode** (real `node.exe`/`npm.cmd` on the User PATH) with the machine prefix, so none of
> that is needed. If the container ever shows the shim error again, check `nvm env` says `link`.
>
> **Script 3 no longer needs `gh` at all**, now that the extension step is gone — it only reports
> that `gh copilot` is built in. Nothing here depends on `gh auth login` having been run.

### 4-fix-execution-policy.bat
Sets the Windows PowerShell execution policy to `RemoteSigned` for **LocalMachine** (every
account) and **CurrentUser**, verifies each scope, and reports the effective policy, so scripts like
Claude Code run in PowerShell. See the per-script notes above for the `Security error.` throw and
for why it must be checked under 5.1. `PCSETUP_GENERATE_ONLY=1` writes the file and stops.

### 5-move-profile-folders.bat
Relocates Windows user profile folders (Desktop, Documents, Music, Pictures, Videos, etc.) to a different drive (default: Z:). Updates registry entries and optionally moves existing files. Run early before accumulating files. Note: Downloads folder is handled separately in `optional/move-downloads-folder.bat`.

> **It shows the plan and gives 15 s to change it; no key = the default** (2026-11-29, user's
> ask). Before the drive check, the `.bat` runs `sources\profile-folders-menu.ps1`. That script
> prints, folder by folder, where each one is now, where it will go and how: *already there*,
> *created empty*, *registry only*, *renamed in place* or *moved with robocopy*. It also prints the
> drive's free space and what follows (registry, `PCSETUP_DOCUMENTS`, Explorer restart, Downloads
> untouched, nothing deleted). Under the plan sits an **arrow-key menu** drawn in place:
> *Continue*, *Choose another drive* and *Skip*, with the default highlighted and a 15 s countdown.
> Up/Down move the highlight, Enter takes it, and 1-9 pick directly. The first key switches the
> countdown to 60 s. *Choose another drive* opens a submenu of the fixed and removable drives plus
> *Back*; the system drive is labelled "back to the Windows default". Picking a drive redraws the
> plan and returns to the main menu. **When a countdown runs out, the default is taken, never the
> highlighted item**: *Continue* in the main menu, *Back* in the submenu. The first version took the
> highlight, so highlighting "Choose another drive" and walking away opened the submenu instead of
> going ahead. The countdown line says what happens at 0 s.
> The choice comes back as `ACTION=`/`TARGET_DRIVE=` lines in a temp file, read like
> `profile-folders.config`. A missing default drive makes the default **SKIP**, and the menu can
> still pick another drive. The menu does not wait at all without an interactive console (input
> redirected, PowerShell Direct in the VM test) or with `PCSETUP_NO_MENU=1`. `PCSETUP_GENERATE_ONLY`
> and a copy of the `.bat` without `sources\` skip the menu. **This is the one deliberate exception
> to "never a pause in the online run"**: it is bounded by timers and falls through to the default.
> It was tested in a real console by injecting keys into that console's own input buffer
> (`WriteConsoleInput`, never into the foreground window), and the screen buffer was read
> afterwards. Six cases: no key; skip; another drive; drive submenu then Back; a key and walk away;
> into the drive submenu and walk away. `setup.tests.ps1` runs the `.bat` against a stub menu (SKIP, and a chosen
> drive overriding the config), runs the real menu without a console, and checks that its folder
> list matches the `.bat`'s table.
>
> **The target folder is the user running the setup — never hardcode a name in
> `profile-folders.config`.** It said `TARGET_PROFILE_FOLDER=Heiner`, which overrides the
> script's `%USERNAME%` default, so on a machine whose account is `PC-COSITO` (2026-11-17) every
> profile folder was repointed to `Z:\Users\Heiner\...` and its files moved there. It is `AUTO` now
> (asserted in `setup.tests.ps1`). Re-running the script repairs a machine in that state: the
> move reads the *current* location from the registry, so it carries the files from the wrongly
> named base to `Z:\Users\<user>` and repoints the registry. Do it with nothing open inside
> Documents (a repo checkout there is moved too).

> **Optional by construction: if the target drive is not present, the script skips with exit 0.**
> The check is `if not exist "%TARGET_DRIVE%\"` in the batch layer, before the PowerShell file
> is generated, so a machine without a `Z:` keeps its profile on the system drive and `run-all.bat`
> counts the script as a success. Before this, a missing drive was the worst possible outcome:
> every folder creation failed, the registry was **still** repointed at `Z:\Users\<name>\...`, and
> only then did it exit 1 - Desktop and Documents were left aimed at a drive that did not exist.
> The generated script now also aborts (exit 1, message `registry left untouched`) when any target
> folder could not be created, so a present-but-unwritable target never reaches the registry step
> either. Both paths were verified by running the real script: against an absent drive letter and
> against a base path that was a file, with `User Shell Folders` byte-identical afterwards.
> `PCSETUP_GENERATE_ONLY=1` is the same test hook `update-all.bat` has; `setup.tests.ps1` uses it
> to run a copy from a temp folder with its own `profile-folders.config` without relocating anything.

> **The relocated profile is private, like `C:\Users\<name>` (2026-12-01).** On a second drive the
> base (`Z:\Users\<user>`) inherited the drive root's ACL - `Z:\` gives Authenticated Users Modify
> and Users Read - so every other account on the PC could open this account's Desktop and
> Documents. On every real run (move or registry-only, after the moves) the base gets a protected
> ACL with only SYSTEM, Administrators and this account's SID, full control, inherited by
> everything below; Windows then re-computes the inherited entries of every file (the same walk as
> Explorer's Security tab, which takes a while on a large profile). Explicit broad entries
> (Everyone, Authenticated Users, Users, Interactive, ...) on the eleven profile folders themselves
> are removed. **Then every item below the base is reset to inherit only those three entries**
> (`icacls /reset`): explicit entries deeper down survive a new DACL on the base, and on this PC
> five SIDs of earlier Windows installs sat on ~15,700 files (none is an account here, but each
> would be on the PC that SID came from if the disk moved). The reset goes through
> `sources\link-safe-tree.ps1`, the walk step 0.1 uses, because `icacls /t` follows junctions too
> and one pointing at `C:\Windows` would reset Windows; the base itself is skipped. Measured here:
> a one-off run over the 230,000-item profile after the first privatization (that first run had
> only re-applied inheritance, in 23 s).
> It checks first and acts only when needed, reads it back, and a mismatch is the failure
> `private <base>`. SIDs, never names (they are localized). Back on the system drive the base is the
> real profile folder, whose ACL is Windows' own and is not touched. The plan menu says so.

### 6-setup-games.bat
Game-related applications setup. Installs gaming platforms, launchers, and tools. Every item is
verified after install (`winget list`, the uninstall entry, a signature, or a known install path)
rather than trusted to have worked, and the script exits non-zero listing whatever failed.

**Installed packages:** Steam (`Valve.Steam`), Epic Games Launcher (`EpicGames.EpicGamesLauncher`), Prism Launcher (`PrismLauncher.PrismLauncher`), CurseForge and PURPLE (NCSOFT, `NCSoft.Purple`) via winget, XIVLauncher (Custom FFXIV Launcher), TexTools (FFXIV Modding Tool), FFLogs Uploader. Java (Temurin 17/8) is **not** here; step 0 owns it.

> **All users where an all-users installer exists (2026-12-01).** CurseForge goes in with
> `--scope machine` (`Program Files\CurseForge`); its default is a per-user electron-builder install
> in `%LOCALAPPDATA%\Programs\CurseForge`, which winget also calls "installed", so detection is by
> scope (the HKLM uninstall entry and its exe), and a per-user copy is removed first (its settings in
> `%APPDATA%\CurseForge` stay). **Per-user exceptions**, each with no machine installer: Prism
> Launcher (`winget show --scope machine` = "No applicable installer found", checked 2026-12-01),
> XIVLauncher (Squirrel) and FFLogs. Steam is verified through
> `HKLM\SOFTWARE\WOW6432Node\Valve\Steam` `InstallPath` -> `steam.exe`, because that is how
> scripts 8 and 10 find it.

> **Steam, Epic and Prism moved from the Scoop `games` bucket to their installers (2026-12-01).**
> Those manifests were portable (SteamSetup.exe and the Epic MSI opened with 7-Zip, Prism's
> portable zip): no Apps entry, no `steam://` handler, no Epic services, one account. The old
> Scoop copies are retired with `sources\remove-scoop-copy.ps1` after the winget install verifies.
> A Steam library on another drive is not touched; if only the Scoop copy knew it, add it once in
> Steam > Settings > Storage. Steam is now in `Program Files (x86)\Steam`, which scripts 8 and 10
> already resolve.

> **Never let Windows PowerShell inherit PowerShell 7's `PSModulePath`.** The `.bat` files spawn
> `powershell.exe`, which inherits the caller's environment — and WezTerm's default shell is PS7.
> PS5 then finds the Core-only `Microsoft.PowerShell.Utility`/`.Security` under the PS7 module dirs
> *first* and refuses to load them, so `Get-FileHash` and `Set-ExecutionPolicy` vanish. Every Scoop
> install then dies with the deeply unhelpful `URL <...> is not valid` (that is Scoop failing to
> hash the download), and the script still reports success. `set "PSModulePath="` before the
> `powershell` call makes it rebuild the correct default. Symptom to watch for: installs fail only
> when the script is launched from a pwsh terminal, and work when launched from Explorer or cmd.

> **PURPLE (NCSOFT) installs through winget but is verified by file, not by `winget list`.**
> `NCSoft.Purple` is a Nullsoft installer, so `--silent` passes `/S`: measured on 2026-10-06 it
> installs in ~45 s with no dialog and launches nothing. But the uninstall entry it writes
> (`HKLM\...\WOW6432Node\...\Uninstall\Purple_plaync`) has **no `DisplayVersion`**, so winget never
> correlates it — `winget list --id NCSoft.Purple -e` says "No installed package found" right after
> a successful install, and `Install-WingetApp` would wait 90 s, record a failure and reinstall on
> every run. The script checks for `PurpleLauncher.exe` instead, in that entry's `InstallLocation`
> (falling back to `Program Files (x86)\NC\Purple`). Verified under 5.1 on the CMD-generated file:
> skip when present; uninstall (`Uninstall.exe /S`) → install → verified; then skip again. The same
> blind spot means `update-all.bat`'s winget step never sees it — the launcher updates itself.

> **A Steam installed by hand is not duplicated.** On 2026-11-18 a Steam installed in Program
> Files (x86) before the setup got an empty Scoop copy beside it, which scripts 8 and 10 then
> resolved first (`scoop prefix`), so the Defender exclusion went to the empty one. Steam now
> comes from `Valve.Steam`, and `winget list` recognises a hand-installed Steam by its uninstall
> entry, so it is skipped rather than installed twice; script 10 excludes the Steam Valve registers.

> **TexTools comes only from `Install_TexTools.exe`, verified before it runs elevated.** It
> shipped zip-only from v3.1.1.3b; the installer is back since v3.1.1.7 (`/S`, every account, into
> `Program Files\FFXIV TexTools\FFXIV_TexTools\`). The zip fallback into `%LOCALAPPDATA%\TexTools`
> was removed on 2026-12-01: it was a portable per-user copy. A release without the installer is a
> failure, and a portable copy left by older runs does not count as installed (it is named, not
> deleted). The TexTools binaries are signed with a self-signed certificate, so the installer
> must either carry a trusted signature or match the SHA-256 `digest` GitHub publishes for the
> release asset. `Get-TexToolsExe` checks Program Files and the uninstall entry's
> `InstallLocation`. The old code piped an empty URL into curl and then tried to run a file that
> was never downloaded.

> **FFLogs installs to `%LOCALAPPDATA%\Programs\FF Logs Uploader`** — not `\FFLogs` or
> `\Programs\fflogs`. Checking only those two meant the 178 MB installer was re-downloaded and
> re-run on every single invocation. Per-user by necessity (its installer has no machine mode).
> The installer must be Authenticode-valid and signed by *Irksome and Strange, LLC* (read from the
> installed copy, 2026-12-01) before it runs.

### 7-context-menu-terminal-install.bat
Enables the classic Windows context menu (always shows full menu instead of Windows 11's simplified version) and adds "Open in Terminal as Administrator", "Open in PowerShell as Administrator", "Open Git Bash here as Administrator", and "Open in WezTerm as Administrator" to the context menu for directories, directory backgrounds, and drives. Also removes the default non-admin "Open WezTerm here" entries added by WezTerm's own installer and Git's own "Git Bash Here" / "Git GUI Here" (`git_shell` / `git_gui`; step 0 installs Git without them, so on a fresh machine this is a check), so only the admin entries appear.

### 8-fix-steam-icons.bat
Fixes broken Steam game shortcut icons on the desktop. Scans for Steam URL shortcuts, downloads missing icons from Steam CDN, and clears the Windows icon cache. Run after Steam games are installed and shortcuts created. No Steam (HKCU `SteamPath`, HKLM `InstallPath`, `Program Files (x86)\Steam`) is a failure pointing to script 6, except in CI.

### 9-context-menu-take-ownership.bat
Enables Windows long paths support and adds "Take Ownership" to the context menu for files, folders, and drives. Useful for fixing permission issues on files/folders you can't access.

> **The folder and drive entries never follow a link (2026-12-01).** They used to run `takeown /r`
> + `icacls /t`, which both walk into junctions and symbolic links (`/l` included): Take Ownership
> on a folder or drive holding a junction into `C:\Windows` took Windows. They now run
> `sources\take-ownership.ps1` - the same file step 0.1 uses, over `link-safe-tree.ps1` - with the
> same exclusions, and it refuses the Windows drive and the Windows folder outright (the
> `AppliesTo` filters only hide the entry). The file entry is unchanged: a file has nothing to walk.
>
> - **Where it runs from.** The repo may run from `remote-call.ps1`'s temp workspace, which is
>   deleted afterwards, so script 9 copies `take-ownership.ps1` + `link-safe-tree.ps1` to
>   `%ProgramData%\PCSetup\take-ownership` and checks the hashes. The entries run that copy
>   **elevated**, so the folder must be writable by administrators only: script 9 checks that
>   (step 0 owns the `PCSetup` ACL) and installs no folder/drive entry otherwise.
> - **Commands.** File and folder: `powershell.exe ... -WindowStyle Hidden -File "<copy>" -Path
>   "%1 "`, unelevated; the script elevates itself (one UAC prompt, which the user asked for by
>   clicking). The older form put `%1` inside a single-quoted `-ArgumentList`, so any path with an
>   apostrophe (`D:\Heiner's stuff`) broke the command and nothing happened, silently - fixed and
>   tested 2026-12-01. Because the first instance is unelevated, the copy folder grants Users
>   read + execute (never write; `Test-AdminOnlyWrite` checks it). Drive: the `runas` verb elevates
>   by itself, so the same `-File "<copy>" -Path "%1 "` without the hop. The trailing space inside
>   the quotes stops a drive root's `Z:\` from escaping the closing quote; the script trims it. The
>   window shows the progress and closes 5 s after success, 30 s after a problem.
> - **Root-only exclusions apply at a drive's root only.** `Recovery`, `XboxGames` and the page
>   files are skipped at `D:\`, not at the top of an ordinary folder that was right-clicked (the
>   first version skipped a `D:\Backups\Recovery` and still said "Done.").
> - **A second pass over what failed.** A long walk can lose items under it - step 5 moves the
>   profile folders onto the drive step 0.1 is walking. Failed paths are tried once more at the end;
>   one that no longer exists is not a problem, and step 0.1's final owner check re-takes a
>   top-level item created after the walk passed (step 5's `Z:\Users\<name>`) before failing it.
> - **Gotchas met testing it.** Launched from a PowerShell 7 window, Windows PowerShell inherits
>   PS7's `PSModulePath` and has no `Get-Acl`, so the owner check uses
>   `[IO.Directory]::GetAccessControl`. `takeown` refuses a `subst` drive ("insecure file
>   systems"), so the drive entry was tested on a 64 MB NTFS VHDX made with diskpart: the drive and
>   its files changed hands, a junction's target outside stayed owned by SYSTEM, exit 0.
>   `uninstall\context-menu-take-ownership.bat` removes the copy with the keys.

### 10-setup-exclusions.bat
Adds Windows Security (Defender) folder exclusions to prevent false positives and DLL blocking for trusted applications. Run after installing applications that need exclusions.

**Exclusions added:**
- the stock XIVLauncher/Dalamud folders (`%APPDATA%\XIVLauncher` + addon/runtime, `%LOCALAPPDATA%\XIVLauncher`);
- **`Documents\Juegos\FFXIV\Profiles`**, which holds every profile's roaming XIVLauncher, Me's Dalamud included;
- the game folder from each profile's `launcherConfigV3.json` `GamePath`, and from every Steam library in `libraryfolders.vdf`;
- the stock Square Enix folder;
- WezTerm;
- the real Steam (HKCU `SteamPath`, then HKLM `InstallPath`, then `Program Files (x86)\Steam`;
  on this PC only HKLM knew it, so until 2026-12-01 neither Steam nor its libraries were excluded).
  Old exclusions for removed Scoop copies of Steam and WezTerm are dropped.

> **Until 2026-11-30 neither the Dalamud that loads nor the game had an exclusion.** The list was
> hardcoded, even though its comment said the paths were resolved. Me's XIVLauncher runs with
> `--roamingPath Documents\Juegos\FFXIV\Profiles\Me\XIVLauncher`, and the game sat in
> `Z:\SteamLibrary\steamapps\common\FINAL FANTASY XIV Online`. Script 10 usually runs **before**
> `optional\restore-ffxiv-profiles.bat` restores the profiles, so the Profiles folder is excluded whether it exists yet or not; Defender
> accepts that. A missing Chrome is now a failure that points to script 2, not a silent skip.

### WezTerm configuration

WezTerm is installed by `2-setup-windows.bat` via winget to `%PROGRAMFILES%\WezTerm\` (system-wide, since setup runs as admin). Its config lives at `%USERPROFILE%\.wezterm.lua` and is deployed by the same script when the file does not exist; an existing file only gets the two blocks below replaced when they are still exactly what the script once wrote (backup first).

**Font:** `font_with_fallback({ 'JetBrainsMono Nerd Font', 'JetBrains Mono' })`: the Nerd Font script 2 installs for all users (`scoop install -g JetBrainsMono-NF`), and WezTerm's bundled JetBrains Mono while it is not there.

**Default shell:** `find_pwsh()` looks for `pwsh.exe` in `C:\Program Files\PowerShell\7` and in `%LOCALAPPDATA%\Microsoft\WindowsApps` (the MSIX PowerShell 7 that winget installs only has its App Execution Alias there); falls back to `powershell.exe` (PS5) if neither exists.

**Profiles available** (launch menu via `Ctrl+Shift+L` or right-click the `+` button):
- PowerShell 7 (if installed, otherwise PS5 is used as default)
- PowerShell 5
- CMD
- Git Bash
- WSL

**Key bindings:**

| Shortcut | Action |
|---|---|
| `Ctrl+Shift+T` | New tab |
| `Ctrl+Shift+W` | Close tab |
| `Ctrl+Shift+D` | Split pane horizontal |
| `Ctrl+Shift+E` | Split pane vertical |
| `Ctrl+Shift+Arrow` | Navigate between panes |

**Notifications:** The PowerShell `$PROFILE` is modified by `2-setup-windows.bat` to ring the terminal bell and show a Windows toast notification whenever a command takes ≥ 10 seconds to complete. WezTerm flashes the tab bar in response to the bell. To modify the threshold, edit `$PROFILE` and change `10` in `$elapsed.TotalSeconds -ge 10`.

To manually edit the WezTerm config: `code $env:USERPROFILE\.wezterm.lua` or ask Claude Code to modify it.

### 11-setup-win11debloat.bat
Runs Win11Debloat in unattended mode to apply default tweaks and remove common optional apps (OneDrive, Phone Link, Camera, Photos, Media Player, Remote Desktop, Whiteboard). It also runs OneDrive's built-in uninstaller, removes its startup entry, disables reinstallation via policy, and deletes leftover local OneDrive folders.

> **Win11Debloat is fetched and run by `sources\win11debloat.ps1`, not by `irm debloat.raphi.re`**
> (2026-11-29, shared with script 99). That URL serves the launcher `Get.ps1`, and in an unattended
> run it had three problems:
> - On a failed GitHub download or a checksum mismatch it waits on `Read-Host "Press enter to exit..."`, which stops the whole online run.
> - It `Clear-Host`s our console.
> - It starts Win11Debloat in a **second window**, so nothing it did reached `C:\PCSetup-logs`. Its own transcript is in `%LOCALAPPDATA%\Win11Debloat\Logs`.
>
> `Get-Win11Debloat` downloads the latest release's `Win11Debloat.zip`, checks it against that
> release's `SHA256SUMS`, and extracts it once per tag to `%TEMP%\PCSetup-Win11Debloat\<tag>`. It
> tries 3 times and then returns `$null`; it never prompts. `Invoke-Win11Debloat` runs
> `Win11Debloat.ps1 -Silent` in this console behind the status line. `Clear-Host` is stubbed out
> through a `global:` function, which wins because Clear-Host is a plain function in 5.1. The
> output goes to the commands log, and the `> step` lines plus anything error-shaped are echoed.
> **Win11Debloat exits 0 whatever happens**, so `Test-Win11DebloatFeature` checks each requested
> option against the `.reg` file Win11Debloat imports for it (`Config\Features.json` maps
> option → `Regfiles\<file>`; options outside `MinVersion`/`MaxVersion` are skipped, as upstream
> skips them). Script 11 checks every `-RunDefaults` option from `DefaultSettings.json` (16 on
> 2026.10.30) and fails on any mismatch. Measured on this PC: 0 mismatches after a run, all 3
> found for options never applied, 58 s instead of 95 s. Gotcha: the helpers return arrays
> unrolled and callers collect with `@(...)`. The first draft returned `, $array`, and wrapped in
> `@()` that is ONE element holding the whole array, so `.Count` said 1 for 3. The defaults leave
> Spotlight alone; `DisableDesktopSpotlight` is not one of them.
>
> **The app list is a second Win11Debloat call, never on the `-RunDefaults` call.** With
> `-RunDefaults`, Win11Debloat's `Show-CliDefaultModeOptions` does `Add-Parameter 'Apps'
> 'Default'`, which *replaces* any `-Apps` value — so `-RunDefaults -RemoveApps -Apps <ours>`
> silently removed only Win11Debloat's default list, and Photos, Camera, Media Player and Phone
> Link survived four runs on 2026-11-18. Now: `-RunDefaults -Silent`, then
> `-RemoveApps -Apps <ours> -Silent` (non-control params go straight to `Invoke-AllChanges`), then
> a `Remove-AppxPackage -AllUsers` / `Remove-AppxProvisionedPackage` backstop.
> **Win11Debloat's default app list is never passed as `-Apps Default` (2026-12-01).** That list
> (`Config\Apps.json`, `SelectedByDefault`) includes `SpotifyAB.SpotifyMusic`, the Store Spotify
> that script 2 installs, so script 11 uninstalled it right after script 2 put it there.
> `Get-Win11DebloatDefaultApps` returns the default ids minus `$Win11DebloatKeepApps`
> (`sources\win11debloat.ps1`), and script 11 passes those explicitly. Add a row there whenever a
> script installs a Store app that is on that list.
> The Run-key cleanup also matches by **value**: a new account gets `OneDriveSetup =
> OneDriveSetup.exe /thfirstsetup`, which reinstalls OneDrive at the next sign-in, and only the
> value *named* `OneDrive` used to be removed.
>
> **The defaults reach accounts created later too (2026-12-01).** Most options are per-user
> registry values, so they applied only to the account running the setup. A second Win11Debloat
> pass with `-Sysprep` writes the same options into the Default user profile
> (`C:\Users\Default\NTUSER.DAT`, the template every new account is copied from): Win11Debloat
> loads it as `HKEY_USERS\Default` and imports `Regfiles\Sysprep\<file>`.
> `Get-Win11DebloatSysprepFeature` picks the options that have a Sysprep file, and
> `Test-Win11DebloatDefaultUserFeature` verifies them by loading the hive itself as
> `HKU\PCSetupDefault` (`reg load`, checked, `reg unload` in a `finally`; while it is loaded
> Windows cannot create a new profile from it). A mismatch fails the script; an unload that does
> not work is reported with the command to run by hand. Script 99 does the same for its AI options.

### 99-remove-windows-ai.bat
Removes Windows AI features (Copilot, Recall, Click to Do, Paint/Notepad/Edge AI, the AI service
autostart) through Win11Debloat's AI options, then removes the Copilot/AIX Appx packages
(installed and provisioned) directly and verifies the count.

> **It no longer uses zoicware's RemoveWindowsAI, and must not again.** On 2026-11-19 the script
> died with a 404: the `zoicware/RemoveWindowsAI` repo **and the `zoicware` account** had been
> deleted. A deleted GitHub account name can be registered by anyone, so keeping that raw URL
> would run whatever a stranger publishes there, elevated, on every install. The remaining
> "RemoveWindowsAI" repos are anonymous copies with a star or two - not used either.
> `setup.tests.ps1` fails if a `githubusercontent.com/zoicware` URL comes back.

> **The AI settings are verified, not just the packages** (2026-11-29). 99 used to count only the 4
> Copilot/AIX Appx packages, so Recall, Click to Do, the AI service and the Paint/Notepad/Edge
> switches (all policies) could fail to apply and the script still said done. It now runs
> Win11Debloat through `sources\win11debloat.ps1` (no launcher; see script 11) and checks all 7
> options with `Test-Win11DebloatFeature`, then runs the `-Sysprep` pass for new accounts and
> checks it in the Default user's hive (see script 11). Any mismatch, a failed download, or a
> package that survives exits 1 and names it.
>
> **Script 11's package check returned `$null` once there was nothing left to remove.**
> `return @(...)` unrolls an empty array to `$null`, which the caller took for "Get-AppxPackage
> unavailable" and exited 1 - so every run *after* a successful debloat failed. It is
> `return ,@(...)` now.

## Updating everything afterwards: `update-all.bat`

Utility script (no number prefix, run whenever). One double-click updates everything the numbered
scripts installed, **through the package manager that installed it**, then runs Patch My PC as a
sweep for the direct-download apps no manager owns (Discord Canary, Mudfish, IceDrive). Patch My PC itself is installed by `2-setup-windows.bat` (`PatchMyPC.PatchMyPC`, MSI, lands
in `%ProgramFiles%\Patch My PC\Patch My PC Home Updater\`). Order and verification:

| Step | Act | Verify (what counts as a failure) |
|---|---|---|
| Scoop | `scoop update`, then `scoop update *` and `scoop update * --global` (the all-users `-g` apps: OnTopReplica, the Nerd Font, TwitchDownloaderCLI) | `scoop status` rows that still have a Latest Version. Held packages are ignored; "Manifest removed" rows are reported as notes, not failures |
| winget | parse `winget upgrade`, then `winget upgrade --id <id> -e --silent` **per ID** | re-parse the list; anything still there and not in the skip table |
| npm | `npm install -g <pkg>@latest` per outdated package, only when `npm config get prefix` is the machine prefix `C:\ProgramData\npm` (another prefix would update, or miss, a different set) | `npm outdated -g --json` entries whose current differs from latest |
| Patch My PC | `PatchMyPC-HomeUpdater.exe /s` (silent, no GUI, exits when done) | non-zero exit code |

The window closes on its own, so the run is logged to `C:\PCSetup-logs\update-all-<stamp>.log`
through `sources\start-log.ps1`, like every setup script. It used to keep its own transcript in
`%LOCALAPPDATA%\PCSetup\update-all.log`. Exit code is non-zero if anything is still
outdated afterwards; a Scoop app that is running will show up there, since Scoop refuses to replace
a running app.

> **Since 2026-11-30 a step that could not look is a failure, not "up to date".** These used to be
> notes, and the script exited 0:
> - a missing Scoop, winget, npm or Patch My PC (each now names the script that installs it), or an npm prefix other than `C:\ProgramData\npm`;
> - `winget upgrade` output with no `Name Id Version` table and no "no upgrade" message (another
>   display language, or a winget error);
> - `npm outdated -g --json` output that is not JSON.
>
> Patch My PC is still checked by its exit code only. It updates whatever it recognises, so there is
> no list to re-check, and it can also touch apps winget owns. It is the deliberate sweep for apps
> no manager owns.

> **Not `winget upgrade --all`, on purpose.** The list is parsed and each app is upgraded by ID so
> the `$wingetSkip` table is honoured. It holds `Microsoft.WSL`: upgrading WSL restarts the VM,
> which kills every WSL-hosted console service (code-server, ttyd, ungit, dashboard, sshd) mid-run.
> The Spotify bridge is **not** affected: it runs on the VPS, not in local WSL (see the Spotify
> section). Add a row to skip anything else. Patch My PC does not know about WSL, so the sweep
> cannot reintroduce it.

> **There is no Chocolatey step any more (2026-12-01).** The setup neither installs nor uses
> Chocolatey; everything it held comes from winget (machine scope) or Scoop. Step 0 removes a
> Chocolatey that holds nothing; one still installed therefore holds packages nobody updates, and
> update-all reports that as a failure instead of exiting 0 over stale software.

> **npm is `install -g <pkg>@latest` per package, not `npm update -g`.** `update -g` stays inside the
> semver range recorded at install time, so a new major of Codex or Copilot CLI would never arrive.

> **Two CMD escaping bugs shipped in the first draft, and both were invisible to a parse check.**
> (1) `^|` inside a double-quoted `Write-Host "...$(($x ^| ForEach-Object ...))"` stored a literal
> caret: the joins are now done on their own line and only the variable goes into the string.
> (2) `^` regex anchors in single quotes (`'^\s*$'`, `'^-{5,}'`, `'^Name\s+Id'`) were eaten by CMD, so
> the blank-line check became `'\s*$'`, matched **every** line, and the winget loop broke out at
> the first data row: the script saw 0 upgrades while winget listed 21. The parser now uses
> `StartsWith`/`IsNullOrWhiteSpace` instead of anchors, is a pure function
> (`ConvertFrom-WingetTable`), and `setup.tests.ps1` extracts it **from the generated file** and
> runs it against a captured table, so what is tested is what CMD actually wrote.

> **Collect the outdated lists with `@(...)` and only then pipe them - never pipe the helper
> function itself.** Both bugs shipped in the first real run and both are the same PowerShell 5.1
> trap. `Get-WingetOutdated | Where-Object { ... }` handed Where-Object the whole ArrayList as
> **one** object: `$_.Id` member-enumerated into an array, the skip table never matched, and the
> summary printed the merged nonsense `Winamp Windows Subsystem for Linux (Winamp.Winamp
> Microsoft.WSL) still outdated`. `$before = Get-ScoopOutdated` with a single outdated app came
> back as a bare PSCustomObject whose `.Count` is empty in 5.1, so it printed `Scoop: updated 0
> of .`. Neither is visible in pwsh, and the parser test could not see either because the parser
> was right - the *call sites* were wrong. `setup.tests.ps1` now walks the generated file's AST and
> fails if either helper feeds a pipeline or is assigned without `@()`.

> **Winamp shows as outdated forever, on purpose.** winget compares the installed `5.92.0` with the
> available `5.92.0.10042` and reports it every run even right after a successful install. That is
> a winget version-string quirk, not a failed upgrade, and it is deliberately **not** in the skip
> table: the install still runs, and the summary line is accepted noise. The same goes for a Scoop
> app that is open (OnTopReplica, typically, now that the GUI apps left Scoop) - it lands in the
> failure list because Scoop refuses to replace a running app, and the fix is to close it, not to
> change the script.

> **Test hook: `PCSETUP_GENERATE_ONLY=1`** makes the `.bat` skip elevation, write the PowerShell file
> to `%TEMP%\temp-update-all.ps1` and stop. The tests use it to parse the output under Windows
> PowerShell 5.1 and to exercise the parser without upgrading anything on the test machine.

## Optional Scripts (`optional/`)

### optional/setup-work.bat
Work environment setup. Installs work-related applications with their real installers via winget,
**for every account** (2026-12-01): Slack (MSIX, provisioned), AWS CLI, Linear, Figma and Windsurf
in machine scope, a per-user copy migrated the way script 2 does it, every install polled with
`Wait-InstalledCheck` and verified. Slack and the AWS CLI moved off Scoop the same day; old Scoop
copies are retired as in script 2. It follows the numbered-script conventions (start-log, status
line, `PSModulePath`, CRLF, `PCSETUP_GENERATE_ONLY`).

**Installed packages:** Slack, AWS CLI, Linear, Figma, Windsurf. **Docker Desktop is only
checked** (script 2 owns it); missing is a failure that points there.

### optional/move-downloads-folder.bat
Relocates the Windows Downloads folder to a different drive (default: Z:). Separated from the main profile folders script for users who prefer Downloads on the system drive.

### optional/setup-start-menu.bat
Backup and restore tool for Windows 11 Start Menu pinned apps layout, backed by `start-menu-backup.bin`
in the same folder. Takes `backup` or `restore` as an argument so it can run unattended (the repo's
no-pauses rule); with no argument it falls back to the interactive prompt. Both directions verify by
file size — a 0-byte backup is refused rather than silently restoring an empty Start Menu.

> **A double-click never ran it until 2026-09-29.** The elevation line passed `-ArgumentList '%1'`,
> which is an empty string when there is no argument, and `Start-Process` rejects that ("The argument
> is null or empty") — so launched unelevated without `backup`/`restore`, the window closed and
> nothing happened. The argument is now forwarded only when there is one. That is also why the
> committed `.bin` was two months stale (27,660 bytes from 2026-07-31 against a live 39,020): the
> backup had not actually been re-taken since. **Run `setup-start-menu.bat backup` before any
> format** and commit the `.bin`; Win11Debloat's `-RunDefaults` (script 11) does not clear Start
> pins, so the restore can run any time after setup.
>
> **And the restore itself never worked either: it lost a race with Windows.** It stopped
> `StartMenuExperienceHost`, slept 2 s and then copied the backup — but Windows relaunches the host
> within a second, and the running host re-saves its in-memory layout over `start2.bin`, so the
> restored file was overwritten with the very pins it was meant to replace. Restoring a backup that
> matched the live pins "passed" for exactly that reason. Proven on 2026-09-29 by clearing all pins
> (Win11Debloat's empty `Assets/Start/start2.bin`) and restoring: the old order left the menu
> unchanged, write-first-then-stop emptied it, and the fixed restore brought every pin back
> (user-confirmed). The host also **re-encodes the file on every start** — same pins, different
> bytes (and a different size for a different layout) — so a hash comparison after a restart proves
> nothing; the size check runs before the restart.
>
> **And after a format, every pinned shortcut was still lost, because `start2.bin` alone is not the
> layout.** Pinning a shortcut from outside Start (all the FFXIV profile launchers, pinned from Z:)
> makes Windows write its **own copy** into `%APPDATA%\Microsoft\Windows\Start Menu\Programs`, and the
> pin is bound to **that exact file**: its `Microsoft.AutoGenerated.{GUID}` app ID is not derived
> from target + arguments alone. Measured on 2026-09-30 with a real pin and a layout reload each
> time: `.lnk` missing → pin gone; a fresh copy of the Z: original at the same path (same target,
> same args) → **pin gone** (different ID); the byte-identical Windows-made file put back → pin
> back with its original ID. That folder is on C:, so the format took every such file while the
> `.bin` restored perfectly. `backup` now also saves the `Programs` shortcuts byte-for-byte to
> `optional/start-menu-shortcuts/` (not `Startup`, which would change sign-in autostarts), and
> `restore` puts them back **before** loading the layout: identical files are left alone, a
> differing file of the same name (an installer's or Scoop's) is overwritten because it would not
> match the pin, and a shortcut whose target is gone is skipped. The pins in the backup taken
> before this fix cannot be recovered - their files are gone - so they were re-pinned once and
> backed up again. Gotcha while diagnosing: the Start items for such shortcuts show neither *Pin to
> Start* nor *Unpin from Start* until one is pinned, so counting pins by that verb undercounts, and
> the Apps folder merges shortcuts with the same target into one entry, which made the IDs look
> target-derived.

### optional/download-video.bat
One clipboard-driven downloader for **Twitch VODs, YouTube videos, Instagram reels/posts, X
(Twitter) posts and TikTok videos** (TikTok added 2026-10-01)
(it replaced three per-site scripts on 2026-09-14). Double-click with a link in the clipboard; the
`.bat` only elevates, clears `PSModulePath`, and runs `download-video.ps1`, which detects the site
from the URL, installs only the tools that site needs, **for every account** (2026-12-01: yt-dlp,
ffmpeg/ffprobe (`Gyan.FFmpeg`), deno and gallery-dl with `winget --scope machine`, which puts their
commands in `Program Files\WinGet\Links` on the machine PATH; TwitchDownloaderCLI, which has no
winget package, with `scoop install -g`). `Resolve-Tool` finds the all-users copy (a per-user Scoop
shim does not count), installs it when missing, verifies it by running its version command, and
retires an old per-user Scoop copy. It no longer bootstraps Scoop or git: winget and Scoop come from
step 0, and a missing one is a failure that says so. It downloads
into `[Environment]::GetFolderPath('MyVideos')` (Pictures for Instagram photo posts), shows the
tool's live progress, opens Explorer on the finished file and closes after 8 s; failures end in a
message box. Output names are `<date> <channel> - <title> [<id>] [<quality>].mp4` for Twitch/YouTube (`[1080p60]`,
built from height and rounded fps, not from Twitch's `1080p60 (source)` label) and
`<date> <handle> - <text> [<id>].mp4` for Instagram and X (a multi-video X post gets ` (n of N)`).
Downloads are kept exactly as the site served them — no AV1 step (removed 2026-10-18 on the
user's ask; `-NoCompress` and `-TwitchCompressMaxHours` went with it). Compression only runs on
purpose, through `-CompressFile` / `-CompressFolder` / `-CompressDownloads` (see "AV1 compression").
Manual runs accept `-Url`,
`-MaxHeight` (Twitch/YouTube/X/TikTok resolution cap; default 0 = no cap, highest quality available), `-Gpu` (AV1 with NVENC instead of SVT-AV1 on the CPU: ~2.5× faster,
~30 % bigger at the same score), `-MinVmaf <n>` (the score an encode must keep, default 95), `-CompressFile <path>`
(AV1-compress an existing file in place and stop), `-Ending` (test aid: Twitch `20s`, YouTube seconds —
YouTube re-encodes the section) and `-NoMessageBox` (console-only failures so tests cannot block).

| Site | Tools | Selection | Speed |
|---|---|---|---|
| Twitch | `twitchdownloader-cli`, `ffmpeg` | highest m3u8 variant by resolution then fps (`-q NAME`); `-MaxHeight N` caps it | 24 threads: 10 → 32 Mbit/s, 24 → 176, 40+ slower; 72-min VOD in 56 s |
| YouTube | `yt-dlp`, `deno` (JS runtime yt-dlp 2026.x needs), `ffmpeg` | `-f 'bv*+ba/b' -S "res,fps,vcodec:h264,acodec:m4a,ext:mp4"` (`res:N` with `-MaxHeight`) — highest resolution wins, h264 only breaks ties at equal resolution so a VP9/AV1-only 1440p/4K is still taken; a 720p-and-below video gets h264, which the stock player can play | `-N 16`: 154 Mbit/s; 10-min 720p60 in ~5 s + merge |
| Instagram | `yt-dlp`, `gallery-dl`, `ffmpeg` | best quality (reels are VP9-only DASH, no h264 exists); photo posts/carousels fall to gallery-dl into **Pictures** as `<name> (n of N).<ext>` | `-N 8` |
| X | `yt-dlp`, `ffmpeg` | yt-dlp with the cookie chain (same `-S` as YouTube, `res:N` with `-MaxHeight`); when X hides the post from guests, the best mp4 the embed services list (`Select-TweetFormat`: largest at or under `-MaxHeight`, else the smallest) | `-N 8`; a 17 MB 720p post in 2-3 s either way |
| TikTok | `yt-dlp`, `ffmpeg` | yt-dlp's TikTok extractor (no-watermark formats, same `-S` as YouTube); cookie chain from `Get-LoginSources` (`*tiktok.com_cookies*.txt` → `%APPDATA%\PCSetup\tiktok-cookies.txt`) only matters for age-restricted videos. Share links (`vm.`/`vt.tiktok.com`, `/t/`) are routed with `Kind = short` and the real id comes from yt-dlp. Photo posts are refused with a message: yt-dlp has no extractor for them. TikTok's edge drops yt-dlp's TLS handshake on ~2 of 10 calls (`curl: (35)`), so network-shaped errors are retried 3× before they count | `-N 8`; a 10 s 720p clip in 3 s |

**Background job.** The work never runs in the window you see. The launcher starts a hidden,
detached copy of the script (`-Worker`) at **below-normal priority** — ffmpeg and the downloaders
inherit it, so a 90-minute encode does not chug the PC — with its stdout redirected to
`%LOCALAPPDATA%\PCSetup\download-video\job.log`, a `job.json` (PID, process start ticks,
description) and a `job.status` file the worker rewrites atomically (temp + rename, ≤ 5×/s) with
the status pair; the visible window is only a **viewer** that tails the log and redraws the pair.
Closing the window changes nothing; run the launcher again and it **re-attaches** to the running
job. **One job at a time:** a second launch while one runs shows the running one and says the new
link was *not* started. `X` in the viewer cancels (`taskkill /T /F` on the worker; the original
file is untouched, the next run deletes the `.av1-tmp`). `-Inline` is the old in-window behaviour,
used by the tests. Colour survives the log through one-letter markers (`K|text` → green, `S|`
cyan, `I|` gray, `W|` yellow, `F|` red, `D|` green) that the viewer strips; `Fail`/`Finish` mark
their lines so the viewer's exit code follows the worker's, and a worker that vanishes without a
`D|`/`F|` line (killed, reboot) is reported as "stopped before finishing", exit 1, rather than
closing as if it had succeeded. `job.err` catches PowerShell's own errors (a crash of the worker,
never a tool failure) and is printed in red at the end. A stale `job.json` is recognised by the
PID being gone *or* belonging to a newer process (start ticks differ).

> **Log lines are printed after the status they belong to, on purpose.** The worker writes a
> stage's final status (flagged `end`, unthrottled) and only then the result lines; the viewer
> applies the status before it prints new log lines and once more if lines arrived, so the
> finished 100 % pair is fixed in place and the result prints *under* it. Without that the first
> re-attach test showed DONE above a 97 % bar — the throttled final update and the log had raced.

> **Verified by driving real windows**, not by reading redirected output: a harness runs the
> launcher in a fresh console and dumps `GetBufferContents` afterwards. Covered: a compress job
> end to end, a Twitch download + encode, closing the viewer at 7 s and re-attaching with a
> different link (worker survived at `BelowNormal`, "NOT started" shown, result rendered under
> the final pair), and a tree kill mid-encode (ffmpeg gone, "stopped before finishing", exit 1,
> original intact). The cancel copy is mode-aware (`Get-CancelHint`): "Press X in this window"
> for a job, "Closing this window cancels" inline — "closing keeps the original" was wrong once
> nothing ran in the window any more.

**Versions on disk.** "Already downloaded" means *at this quality*. Before downloading, every
`.mp4` in the target folder whose name carries the same `[<id>]` is probed with ffprobe (height,
fps, duration). A file that matches the requested quality and is at least 95 % of the expected
length is the same version: it is renamed to the tagged spec name if needed (legacy untagged files,
old titles) and the run stops as before. Anything else is kept: a different quality is renamed to
its real tag (`... [id] [720p25].mp4`) and the requested quality downloads next to it; a partial
file at the exact spec name is overwritten (yt-dlp gets `--force-overwrites`, because by default it
skips an existing file and reports success); an unreadable file is ignored. `-Ending` runs disable
the length check. Motivating case: the Rick Astley 4K remaster sat in Videos at 720p25 and every
request for it was answered with "already downloaded".

**"Compress all videos here".** Two launchers, because Windows will not give one file both an
icon and knowledge of its own folder. `Ensure-Shortcuts` puts in Videos and in Downloads:
- `Compress all videos here.lnk` — the icon'd one (`compress-video.ico`, the same Aero glass orb
  as the download icon in a blue→teal→green sweep with two arrows squeezing a bar; regenerate
  with `sources\make-compress-video-icon.ps1`). Its "Start in" and argument are pinned to that
  folder, so it only ever compresses the folder it was made for. A `.lnk` cannot do better:
  tested through Explorer on 2026-09-23, a shortcut with a blank "Start in" runs in its
  **target's** folder (`C:\Windows\System32` for `cmd.exe`), never its own.
- `Compress all videos here (copy into any folder).bat` — a copy of `optional/compress-here.bat`
  with the path to `optional\` filled in (`__PCSETUP_OPTIONAL__` in the template; refreshed when
  the template changes). Copy it into any folder and double-click: `%~dp0` is the folder it sits
  in, which it hands to `compress-folder.bat`. A `.bat` gets no icon of its own on Windows.
> **Both icons are written natively, and that is why they stopped looking "scaled up".** The first
> `.ico` files stored every size as a PNG-compressed entry. Explorer honours a PNG entry only at
> 256 px; below that many shell paths ignore it and resample the 256 one, which is soft — and
> the sizes Explorer asks for were missing anyway (96 for "Large icons" at 100 %, 72/144 at
> 150 %, 60/120 at 125 %). `sources\icon-writer.ps1` (dot-sourced by both `make-*-icon.ps1`)
> renders each size through the generator's own `Render` and stores everything below 256 as a
> plain 32-bit DIB with its AND mask (`ConvertTo-IconDib`), 256 as PNG, for 15 sizes from 16 to
> 256. The test opens both files and checks entry types and sizes. Gotcha met writing the mask:
> `[int]($x / 8)` in PowerShell rounds half to even (15/8 → 2), which indexed past the row — it is
> `$x -shr 3`. After regenerating, `ie4uinit.exe -show` makes Explorer drop its icon cache.

> **Tested for real on 2026-09-23** (user's ask: "no mock videos"), in a test folder under Videos
> with a 3-minute stream-copied excerpt of the 5.5 h Baalorlord VOD, a real lean X clip, a real
> variable-frame-rate clip, a real `.mov` and a real AV1 file, launched through the copied `.bat`
> the way a double-click does. Result: the excerpt went 133 → 28 MB at whole-file VMAF 96.1 with
> the stamp appended *after* Twitch's own three-line comment; the three others were refused and
> stamped (`.mov` included) with their modification times untouched; the AV1 file was skipped. A
> second run through the shortcut's exact command skipped all five in one second. Two lessons:
> the crf search on a short 1080p60 clip cost 11 of the 15 minutes (six 15 s windows = half of a
> 3-minute file per probe, with four game clients open), and launching a shortcut through
> Explorer from an elevated session pops a UAC prompt because Explorer runs it unelevated — the
> launcher's own elevation block, not a bug, but do not drive it from a script that way.

Both run the same job as `compress-folder.bat`. The `.bat` strips the trailing backslash from
`%~dp0` before passing it (`"Z:\folder\"` would escape its own closing quote on the PowerShell
side) and is exercised in `setup.tests.ps1` from a folder with spaces and brackets against a fake
`compress-folder.bat` that records the argument. Added 2026-09-23 on the user's request.

**Stamps: the verdict lives in the file, no cache.** Every file `Compress-Video` finishes with
carries the outcome in its standard `comment` tag (Explorer: Properties → Details → Comments):
`PCSetup: AV1 crf 41, VMAF 96.1 at target 95, SVT-AV1 preset 4 (CPU), 2026-09-23` on an encode of
ours, `PCSetup: kept, cannot get smaller at VMAF 95 (crf 29 = 116% at 93.7), 2026-09-23` on a file
it refused on quality or size. A re-run of a folder reads the tag with ffprobe and skips both kinds
in a second instead of re-probing every file for a minute; `-Recheck` ignores the stamps, and a
"kept" stamp only counts while its target is ≥ the current `-MinVmaf`, so lowering the bar tests
the file again. The site's own comment is kept in front (`<theirs> | PCSetup: …`) and a newer
stamp replaces an older one. Writing the stamp on a *kept* file is a stream copy of the container
(`Set-VideoStamp`: `-map 0 -c copy`, nothing re-encoded, mp4/m4v/mov only), verified — same codec
and tag, length within 0.5 s, size within 2 %, stamp readable — before it replaces the file, with
the file's creation and modification times put back so the folder looks untouched. An encode gets
its stamp the same way after the quality check, so the tag carries the *checked* score, not the
sample estimate. Verified on synthetic clips: encode stamped and skipped on the second run, lean
clip stamped as kept with its dates intact and skipped, `-Recheck` re-tested it. An ffmpeg or
ffprobe failure is deliberately not stamped — only a verdict on size or quality is final.

**Launchers.** The script recreates `Download Video.lnk` in `%APPDATA%\Microsoft\Windows\Start
Menu\Programs` and in the Videos folder whenever either is missing, target `cmd.exe /c "<bat>"`
(same shape as the FFXIV profile launcher `Me.lnk`, which is what makes Windows offer **Pin to
Start**), icon `download-video.ico`. It also deletes the three old per-site shortcuts. Pinning itself
cannot be scripted on Windows 11; it is a one-time right-click → Pin to Start.

**Instagram login.** Instagram serves almost nothing anonymously, and on this PC no tool can read
Chrome or Edge cookies: Chrome holds `Network\Cookies` with an exclusive lock while it runs (yt-dlp
issue 7271, gallery-dl "Permission denied"), and Edge/Chrome 127+ use app-bound encryption DPAPI
cannot open (yt-dlp issue 10927). Firefox cookies are readable but the user does not use Firefox.
Supported path: a one-time export with the Chrome extension **Get cookies.txt LOCALLY** —
`Get-LoginSources` (shared with X) adopts the newest `*instagram.com_cookies*.txt` from the Downloads
folder (resolved from the `User Shell Folders` registry key, since Downloads is relocated) whose
content really carries an `instagram.com` cookie line into `%APPDATA%\PCSetup\instagram-cookies.txt`
and tries, in order: that file, Firefox cookies, none. Login-shaped failures end in a message box
with the three-step setup. Verified with the user's export: a reel downloaded and merged in 3 s.
YouTube has its own fallback: on "Sign in to confirm you're not a bot" it retries with
`--cookies-from-browser` firefox → chrome → edge.

**X (Twitter).** Added 2026-09-20 for `x.com/mlmgay86/status/2100353858320859279`. X shows guests
most videos, but a post the poster flagged as sensitive is hidden from them: X's guest GraphQL
returns the tweet with no media, and yt-dlp (2026.08.19, current at the time) reports `No video
could be found in this tweet` — the same message as for a genuinely video-less post, so it cannot
tell the two apart. Two ways in, in this order:

1. **yt-dlp with the cookie chain** from `Get-LoginSources`: the export named `x.com_cookies.txt`
   (older ones say `twitter.com`) adopted into `%APPDATA%\PCSetup\x-cookies.txt`, then Firefox,
   then none. Only a file whose content holds an `x.com`/`twitter.com` cookie line is adopted, so
   the generic `cookies.txt` in Downloads is ignored. A multi-video post comes back as a yt-dlp
   playlist and is downloaded one entry at a time with `--playlist-items`.
2. **The public embed services**, when yt-dlp found nothing: `api.fxtwitter.com/status/<id>`
   (3 attempts) then `api.vxtwitter.com/i/status/<id>` (2), a second apart — both accept a
   user-less URL. They list the `video.twimg.com` mp4s per resolution with bitrates, and those
   CDN files are public, so this needs no login and no extension; the chosen URL is handed to
   yt-dlp so the progress bar keeps working. `ConvertFrom-TweetApi` normalises both shapes and is
   unit-tested on trimmed live responses. fxtwitter answered `{"code":404,"tweet":null}` on 2 of
   ~10 tries from some edge nodes for the same post others served, hence the retries; an unknown
   id gets an HTML page, so a body that does not start with `{` is treated as no answer.

Verified on the post above, both paths, same day: logged-in yt-dlp fetched 17.1 MB at 720p30 in
3 s; with both cookie files hidden the fallback fetched the byte-identical CDN file in 2 s.
Failure copy when neither works is the same three-step cookie export as Instagram, for x.com.

> **The first live run built zero downloads from a perfectly good post and crashed at
> `Show-Existing` with an empty path.** Cause: `$entries = if ($isList) { @($info.entries) } else
> { @($info) }`. The if-expression flows through the pipeline, a one-element array unrolls to the
> bare object, and `.Count` on a `PSCustomObject` is empty in Windows PowerShell 5.1 — invisible in
> pwsh. Same trap as the `update-all` `@()` rule; the Twitch quality pick had the identical
> shape (masked because the result was piped). All three are now `$x = @(...); if (...) { $x =
> @(...) }`, and `setup.tests.ps1` (`download-video`) walks the AST and fails on any assignment
> whose right side is an `if` containing `@(` — proven by planting one and watching it fail.

**Disk space (Twitch).** A 5 h 10 m VOD at 720p60 needs ~8 GB; Z: had 3.4 GB free, the CLI
downloaded all 1861 parts into `%TEMP%\TwitchDownloader\<id>_<ticks>` (on C:), then ffmpeg's finalize
onto Z: failed — and the CLI **never removes or reuses that folder**, so two retries left 15 GB of
dead `.ts` parts. The script reads `BANDWIDTH=` from the picked `#EXT-X-STREAM-INF` line and refuses
up front when `bandwidth / 8 × length × 1.15` exceeds free space on the Videos drive or the temp
drive, naming both numbers, and deletes every `<id>_<ticks>` folder before and after each run. `Z:`
holds the profile folders and is often near full (`$RECYCLE.BIN` alone was 25 GB).

**AV1 compression (on purpose only).** Until 2026-10-18 every download was re-encoded
automatically; now `Compress-Video` runs only from `-CompressFile`, `compress-video.bat`,
`compress-folder.bat` and the "Compress all videos here" launchers, and `setup.tests.ps1` fails if
a site handler calls it again. It re-encodes to 10-bit AV1, same name, same `[1080p60]` tag, audio
copied, **at the smallest size that still measures VMAF ≥ 95 against the source** (`-MinVmaf`,
95 = "no visible difference"). A file that is already AV1 is left alone (a third generation is
never "without losing quality").

> **The crf is searched per file, not fixed — because a fixed one was both too big and, unnoticed,
> below the quality it promised.** Until 2026-09-22 the step encoded everything at NVENC cq 36 (or
> SVT-AV1 crf 35) and accepted the result on codec, tag, length and "smaller" alone; no quality
> was ever measured on a real file. That is fine for a generous source (a Twitch VOD at ~6 Mbit/s
> comes out at half the size above VMAF 96) and wrong for a clip the site already squeezed: on 30 s
> of three h264 files the first Downloads batch had kept, NVENC cq 36 came out at **102 %, 105 %
> and 137 %** of the source at VMAF **94.5, 92.8 and 92.1** — larger *and* under the bar. The
> encode-then-compare-sizes approach could only ever refuse; it could not tell that no crf reaches
> 95 below the source size, which for these clips is the truth (1922×962 30 fps at 2.4 Mbit/s: SVT-AV1
> preset 4 needs crf 25 for VMAF 95.4 and that is 100 % of the source; 1280×720 at 0.9 Mbit/s: crf 25
> is 102 % at 93.1). `Compress-Video` now works like `ab-av1`: `Get-SampleWindows` picks windows
> spread over the file, `Find-QualityCrf` searches the crf on them (each probe an encode + a
> `libvmaf` score per window), and the highest crf that still meets
> the target *plus a point of margin* encodes the whole file. Two early outs save the full encode:
> a failing crf whose samples are already ≥ 97 % of the source (every lower crf is bigger still —
> that is what the three clips above hit on their first probe, in ~30 s per file), and a chosen crf
> whose predicted size (`Get-PredictedBytes`, audio taken out before scaling since it is copied) is
> ≥ 97 %. The finished file is then scored again on a *second* set of windows that sit between the
> search windows (`-Verify`); an encode under the target is re-encoded **once** at a lower crf (two
> points per point short) and then discarded like any other failed check. That retry exists because
> the first success-path test proved samples can flatter a file: two windows on a 150 s clip
> averaged 95.9 at crf 31 while the whole file scored 93.0 (one window was a near-static 98.2) —
> hence also the denser sampling on short files. The helpers are pure and unit-tested with a fake
> encoder in `setup.tests.ps1` (`download-video`), including the "stop at the first probe" case.
>
> **The search used to cost more than the encode, so on 2026-10-12 it was cut down.** Baseline on
> a 3-minute 720p25 h264 clip: 153 s in all, **110 s of it searching** (five probes, each encoding
> six 15 s windows = half the clip), i.e. the clip was encoded about three times before the real
> encode started — while a 6-hour VOD got the same six windows, 0.4 % of it, which is exactly where
> samples flatter a file and the retry costs a second multi-hour encode. Now:
> - **Windows:** at least six, one per 10 minutes on a long file, at most 20, and never more than
>   20 % of the file per probe — shorter windows (down to 5 s) rather than fewer, since spread
>   matters more than length. 3 min: 6 × 6 s; 10 min: 6 × 15 s; 5h45: 20 × 15 s (1.4 %).
> - **Search:** each probe aims where the line through the points seen so far crosses the target
>   (0.4 VMAF per crf until there are two points, from the measured curve), rounded down and kept
>   inside the pass/fail bracket; the probe after the first pass lands on the crf above it and
>   closes the search. 3–4 probes instead of 5–6, still ending on the exact highest passing crf
>   (tested on a straight and a curved fake, and on a noisy point).
> - **Preset 5** instead of 4 (below).
>
> Same clip afterwards: **81 s, search 42 s**, crf 29 instead of 30 (57 % instead of 55 % of the
> size: the shorter windows read crf 30 as 95.98 against the 96 the samples need), whole-file VMAF
> 96.4 both times. A 48 s phone clip that cannot shrink was refused in 15 s instead of 46 s.
> **`libvmaf`'s `n_subsample` was tried and rejected:** the same encode scored 96.37 on every
> frame, 96.60 on every 2nd and 96.73 on every 4th — always higher, so it would pass encodes
> that miss the target. `setup.tests.ps1` fails if it comes back.

Encoder: **SVT-AV1 preset 5 on the CPU** by default (preset 4 until 2026-10-12: on 3 min of
720p25 at crf 30, preset 5 took 17.1 s against 22.0 s, came out 0.7 % bigger and scored 96.33
against 96.37 — on a multi-hour VOD that is an hour saved for under 1 %), NVENC AV1 with `-Gpu`. Measured 2026-09-22
on 30 s of the three kept clips, ffmpeg 9.0.1 (gyan full build: libsvtav1 4.2.0, av1_nvenc,
libvvenc, libvmaf), Ryzen 9 9950X3D + RTX 5080, driver 616.92, VMAF `vmaf_v0.6.1` against the
h264 source:

| Encode (clip 1: 1922×962 30 fps, 2.4 Mbit/s h264) | Size | Speed | VMAF |
|---|---|---|---|
| SVT-AV1 preset 4 crf 25 / 28 / 30 / 32 / 35 | 100 / 80 / 72 / 62 / 50 % | ~80 fps | 95.4 / 94.4 / 93.7 / 92.7 / 91.3 |
| SVT-AV1 preset 6 crf 28 / 35 | 83 / 51 % | ~100 fps | 94.1 / 90.7 |
| SVT-AV1 preset 2 crf 30 / 40 | 76 / 37 % | ~24 fps | 94.7 / 89.8 |
| NVENC p7 hq cq 30 / 33 / 36 / 40 | 176 / 133 / 102 / 70 % | ~210 fps | 97.0 / 95.9 / 94.5 / 91.7 |
| NVENC `-tune uhq -lookahead_level 3` (± `-tf_level 4`) cq 40 | 52 % | ~120 fps | 90.7 (byte-identical with and without tf) |
| H.266 `libvvenc` medium qp 34 (clip 2, 720p) | 38 % | ~10 fps | 87.2 — vs SVT-AV1 p4 crf 40: 39 % at 87.5 |

So at the same VMAF SVT-AV1 preset 4 is ~30 % smaller than NVENC (cq 40 = 70 % at 91.7 vs crf 35 =
50 % at 91.3), preset 4 gains ~1 % over preset 6 for ~20 % more time, preset 2 gains nothing more
at a third of the speed, NVENC's Blackwell extras change nothing on AV1, and VVC — the newest
codec the build has — matches SVT-AV1 at a tenth of the speed with no player on Windows. Speed on
this machine: SVT-AV1 preset 4 ~80 fps at 1080p / ~140 at 720p, NVENC ~215 / ~375. The worker
runs at below-normal priority, so all cores busy still leaves the PC usable; `-Gpu` is for when
the hours matter more than the bytes (a 6 h VOD: ~5 h on the CPU, ~1.7 h on the GPU; note NVENC
shares the GPU with a running game — with FFXIV at 99 % an encode managed 5 fps instead of ~220).
Both are a second lossy generation chosen to stay above the visibility threshold, not lossless —
say so if asked. `av1_nvenc` is probed with 10 synthetic frames first and falls back to the CPU
when it fails: **it needs a driver at least as new as the nvenc API the ffmpeg build targets**
(596.21 failed with ffmpeg 9.0.1's API 13.1, 616.92 works). Windows plays the result in the stock
player because `Microsoft.AV1VideoExtension` is installed.

> **`libvmaf` cannot be given a Windows path.** The drive colon is the filter-option separator and
> neither `\:` nor `\\:` survives the two rounds of filtergraph parsing (`No option name near
> '/Users/...'`), so `Measure-Vmaf` runs ffmpeg from `%TEMP%` with a bare file name for
> `log_path` and reads `pooled_metrics.vmaf.mean` from the JSON. Both sides go through
> `format=yuv420p10le` first so an 8-bit source and a 10-bit encode compare on equal terms. The
> search's dozens of short ffmpeg passes share one status pair (`Invoke-Streaming -Pair`, made by
> `New-StatusPairIfConsole`), so they redraw two lines instead of leaving two behind each.
>
> **And it pairs frames by timestamp, which is wrong for a variable-frame-rate clip.** Four of the
> Downloads files are VFR (an X post at a nominal 60 fps averaging 43). On one of them the first
> batch run refused at "115 % and VMAF 80.9"; reproduced on a 15 s window, the *same* encode scored
> **73.5** with `setpts=PTS-STARTPTS` on both sides and **93.0** with `settb=AVTB,setpts=N/<fps>/TB`
> on both — the frame counts matched (631), only the pairing differed. `Measure-Vmaf` uses the
> by-order form, with the file's fps only so ffmpeg's `time=` still reads as a percentage, and the
> test counts both `settb` clauses. A CFR file scores identically either way.
>
> **And the check on the finished file scores the whole file when it is 30 min or shorter.** The
> windowed check seeks the source *and* the encode to the same second, and on an X clip with a
> start offset and jittery timestamps (start 0.083, pts 0.083 → 0.211 → 0.128 → 0.086…) the two
> seeks landed on different frames: the finished encode "scored" 37.9 (lowest window 25.4) while
> the search samples at the same crf, all cut from the one source file, scored 96.0 — the retry at
> crf 20 then failed on size and the file was kept, so nothing was lost but time. Scoring from
> frame 0 needs no seek, and the whole-file mean is the definitive number anyway; only a file
> longer than that keeps the between-windows check (`Get-SampleWindows -Verify -WholeFileMax`),
> and those are Twitch VODs, constant-rate footage that seeks true.
>
> **They did not seek true either: the check windows are now matched by frame index.** First run
> with the 2026-10-12 search, on a 5h45 1080p60 VOD: crf 37 scored 96.0 on the 20 search samples,
> the finished encode "scored" **77.2** on the 20 check windows (lowest 58.4, single frames at 0),
> and the retry re-encoded the whole VOD at crf 20 — 19 GB from 15, so the file was kept after
> ~5 h of encoding. Cause: the source has one duplicated pts (9.967 s) and the encoder output
> carries every frame **1/60 s later** than the source — same 1,243,069 frames, same order (read
> from the packet index of both files). `-ss <same second>` therefore landed one frame apart and
> libvmaf compared each frame with its neighbour; on one window the offsets −1/+1/+2 read
> 64/**98**/73. `Get-FrameTimes` reads every frame's pts from the packet index (~25 s per file
> for 1.24 M frames, no decoding) and `Get-MatchedStart` seeks each file to half a frame before
> the frame with the same index. On the kept crf 20 file that moved the check from 77 to **97.7**
> (all 20 windows 97.0–98.3). Different frame counts fall back to the same-second seek with a
> warning. Two windows re-encoded alone at crf 37 scored the same 96.4 as in context, which is
> what ruled out real quality loss before the cause was found.

Check → search → act → verify → swap: the encode goes to `<file>.av1-tmp` (not `.mp4`, so a crash
leaves nothing the version scan mistakes for a download), is probed for codec `av1`, the same
height/fps tag, ≥ 99 % of the source length and a smaller size, scored on the verification windows,
and only then replaces the original — original renamed to `.h264-old` first, encode renamed in,
old deleted, so there is never a moment with no good file. Any failure is a **warning that keeps
the source file**, never a failed download.
Verified by breaking it: a file truncated to 40 % encoded to 24 s of 60 and was rejected on length
with the original intact. The step also runs when re-running a link on an earlier h264 download
(`Resolve-ExistingVersions -BeforeShowExisting`), so an old file is shrunk instead of just "already
downloaded"; `-CompressFile` does the same for any h264 file by hand, e.g. a VOD downloaded before
this existed. **`optional/compress-video.bat`** is the launcher for that: drop a video onto it, run
it with the path as the argument, or copy the path (Explorer: Shift+right-click → *Copy as path*)
and double-click it — `download-video.ps1` treats a file path in the clipboard (quotes stripped,
must exist, not a URL) as "compress this", so `download-video.bat` does the same. Its elevation
block forwards the dropped path through `-ArgumentList '\"%~1\"'`, verified with a bracketed path
containing spaces. **`optional/compress-folder.bat`** does it for every video directly inside a
folder (added 2026-09-20 for the 100 clips, 11 GB, sitting in Downloads): double-click for the
Downloads folder (`-CompressDownloads`, resolved from `User Shell Folders` since Downloads lives on
Z:), or drop a folder on it (`-CompressFolder`). It is one background job like a download — hidden
below-normal worker, the window is a viewer, X cancels, re-running re-attaches — and
`Invoke-CompressFolder` feeds `Get-CompressCandidates` (`.mp4/.m4v/.mov/.mkv/.webm` at the top level
only, largest first, encode leftovers excluded) through the same `Compress-Video`, so every file is
verified before it replaces its original and a file that would not shrink is kept and listed in the
summary. The encode is always an mp4 container, so a `.mov`/`.mkv`/`.webm` source lands as the
`.mp4` next to it and the original goes only after verification (`Get-Av1TargetPath`; an existing
`.mp4` of that name means the file is skipped rather than overwritten). Largest-first has one
trap, seen on the very first file of the real run: the 5 GB, 1h05m 1440p clip needed ~4 GB of
headroom (`Get-EncodeHeadroom`, 80 % of the source, the same rule `Compress-Video` applies) while
Z: had 3.8 GB free, so it was skipped before a single byte had been reclaimed. A file the drive
cannot hold yet is now **deferred to a second pass** at the end of the run, after the other
encodes have freed their share; only a file that still does not fit then is kept. That first run
encoded at ~250 fps on NVENC with FFXIV open, so the 5 fps seen earlier was the game's heavier
moments, not a fixed cost.

> **That first batch was reported as "stuck" nine hours after it had finished.** The viewer
> window's title read `Select 27% Encoding - Download Video`: a click inside it had started a
> QuickEdit text selection, and conhost blocks every write until Esc/Enter, so the display froze
> at 27 % of file 2 while the detached worker went on to the end (`DONE` in `job.log` at 04:19,
> `job.json` gone, no worker process). Same failure step 0 already guards against;
> `download-video.ps1` now carries the same `Disable-ConsoleQuickEdit` and calls it in every
> visible window (viewer and `-Inline`), never in the hidden worker. If a viewer ever looks frozen
> again, read the title first, then the job log.
>
> **And that frozen window blocked every new job.** `Start-BackgroundJob` began by deleting the
> previous `job.log`; the stale viewer still had it open, `Remove-Item` threw under
> `$ErrorActionPreference = 'Stop'`, and the launcher died with its window closing at once - the
> single-file compress of the 5 GB clip "did nothing" for exactly this reason. The log, error and
> status files are now **named per job** (`job-<stamp>.log/.err/.status`, paths recorded in
> `job.json`; the worker gets its stamp through `PCSETUP_JOB_STAMP`, a re-attached viewer reads the
> paths from `job.json`), older files are removed best-effort, and the viewer opens the log with
> `FileShare.Delete`. Verified by holding the previous log open from another process and starting
> a job: it started, ran and finished while the old handle stayed open.
>
> **What the batch actually did: 20 of 100 compressed, 1.63 GB saved, 79 kept because the AV1
> encode came out larger** (532 MB from 490 MB, 287 from 189, ...). Most clips saved from X and
> Instagram are already leaner than NVENC AV1 at cq 36 produces, and the "must be smaller" check
> did its job - at the cost of ~40 of the 47 minutes. The 5 GB file was the one skipped for
> space; `compress-video.bat` with just that file (or a second `compress-folder.bat` run, now that
> the deferral exists) finishes it — it did, on 2026-09-20: 2070 MB from 5051 MB in 38 min on NVENC.
> The 79 were the reason for the per-file crf search above: with it, a clip that cannot shrink
> is refused after one or two 15 s probes (~30 s) instead of a full encode, and the ones that can
> are encoded at the crf that actually meets the target rather than a guess. **Run with the search
> on 2026-09-22 (55 min): 6 of the 79 could be shrunk at VMAF ≥ 95** (67–97 % of their size, ~25 MB
> in all; Downloads went from 6.66 to 6.64 GB), 57 were refused on the first or second probe, 14
> on predicted size, 2 on the finished encode. Those clips are already leaner than AV1 can match
> at that score — the honest answer to "compress them further without losing quality" is that it
> is not possible for them; `-MinVmaf 93` would shrink many, and that *is* visible loss.
>
> Space: the encode sits next to the original until verified, so the step needs ~80 %
of the source free and skips itself (warning) otherwise; the download's own space check only warns
about it. SVT-AV1 prints a 20-line config banner through its own logger regardless of `-loglevel`;
`SVT_LOG=2` silences it. `-nostdin` keeps ffmpeg from eating keystrokes through the pipe.

**Progress bar.** `Invoke-Streaming` folds the tools' progress into one status line redrawn in place:
`Encoding [####----------------]  12.0% | ETA 1h 05m | 0:40:27/5:37:06 | 208 fps 3.5x | 721 MB out | 12m 11s elapsed`.
ETA comes right after the percentage because the line is cut at the window width and that is
the part nobody wants cut; the bar is 20 wide and durations drop their seconds past an hour so a
5-hour VOD's line still fits 120 columns. ffmpeg's ETA is `(total - done) / speed`; every other
stage gets one from its own pace (`elapsed × (100 − pct) / pct`, once past 1 % and 3 s — a stage
label change restarts that clock). A stage with no percentage shows a spinner (`Fetching Video Info
[1/4] /`) so it still visibly moves, and the window title mirrors `12% Encoding - Download Video`
for the taskbar. `Compress-Video` also prints the frame count and the expected time from the
measured fps up front, so a multi-hour encode does not look stuck before the first percent.
Under the status line sits a second owned line, the tool's own latest output verbatim
(`19:09:14 ffmpeg | frame= 3600 fps=153 q=79.0 Lsize= 26245KiB time=00:01:00.01 ...`, in dark
gray, whitespace squeezed). Both are redrawn in place with `[Console]::SetCursorPosition` — the
pair is reserved with two newlines the first time so any scrolling happens then, not while
writing at fixed rows — and nothing the tool prints scrolls the window any more: every
non-progress line replaces the techy line, except lines that look like errors
(`error|fail|warn|denied|cannot|...`), which are printed above the pair so the next raw line
cannot erase them. A host whose cursor cannot be moved falls back to the old single `\r` line.
Verified in a real console through a harness that runs the script and then dumps
`GetBufferContents`: exactly two lines, bar then raw, followed by the result.
**The pair leaves the window alone while it is scrolled or resized** (2026-10-12, reported during a
5 h encode): conhost moves the view back to the cursor on every write, so five redraws a second
made scrolling up impossible. Now nothing is drawn while the pair's rows are out of view, and the
next draw after scrolling back catches up. A width change (conhost re-wraps the buffer, breaking
the padded rows) starts the pair afresh below the cursor. Tested in a spawned conhost: scrolled to
row 10 and drawn five times, the view stayed at 10 (the old code snapped it back to 172). The tools refresh with `\r`,
but through PowerShell's pipe every refresh arrives as its own line, so the window used to scroll
hundreds of `[download]` / `[STATUS]` lines. Recognised shapes were captured from the real tools
under 5.1: TwitchDownloaderCLI `[STATUS] - Downloading 45% [2/4]` (some stages carry no `%`),
yt-dlp `[download]  43.7% of 11.28MiB at ... ETA 00:25` and its final `100% of X in 00:00:19 at ...`,
ffmpeg `frame=... fps=... size=... time=... speed=...` during `-Ending` cuts and the AV1 step (with
`-TotalSeconds` the time becomes a percentage and an ETA).
yt-dlp sometimes glues a message onto a progress
line with no line break (`ETA 00:25[download] Got error: ...`), so every field stops at `[` and the
remainder is printed as its own line. Non-progress lines print above the bar. When output is
redirected (tests) the bar is a plain line emitted only when the whole percentage or stage changes.

Gotchas that bit while building it:
- A phone video's stream carries side data (the rotation matrix), so ffprobe's csv row ends in an
  empty field: `h264,1080,30/1,`. `Get-VideoSpec` anchored on `\s*$` and reported "ffprobe cannot
  read the file" for every such clip (found 2026-10-12 on an `Img NNNN.mp4`); it accepts the comma now.
- Output names carry `[id]`, so every path check uses `-LiteralPath` — `Test-Path` treats brackets as
  wildcards and reported a finished file as missing.
- `2>&1` on a native command under `$ErrorActionPreference = 'Stop'` is fatal: any stderr line
  becomes a terminating `NativeCommandError`. External calls go through `Invoke-Native` /
  `Get-NativeOutput` / `Invoke-Streaming`, which flip the preference to `Continue`. `Invoke-Streaming`
  must `Write-Host` the lines and `return` only `$LASTEXITCODE` — returning the lines too made
  `$exit` an array and the "exited with code" warning printed the whole progress log.
- yt-dlp's `-o` template must end in `%(ext)s` or it appends its own extension; the final path is
  computed as `<base>.mp4` and verified by size.
- (History) Until 2026-12-01 the script installed Scoop itself (get.scoop.sh to a file,
  `-RunAsAdmin`, a half-finished `%USERPROFILE%\scoop` moved to `scoop.broken-<timestamp>`) and git,
  per user. That is step 0's job now, and the tools are all-users.
- `PCSETUP_DOCUMENTS` belongs to script 5: the launcher sets it only when it is absent, and warns
  (using the full path in the shortcuts meanwhile) when it points somewhere else.

### optional/setup-optional-software.bat
Additional software that may need a person (ASUS DriverHub, HYTE Nexus, **Mudfish**, IceDrive -
installers here may prompt). Since 2026-12-01 it follows the conventions too: `PSModulePath`
cleared, every item verified after its installer, failures collected and the script exits 1
listing them. IceDrive is only offered when a Dokan driver is already present (the case script 2
cannot do silently).

### Undocumented optional scripts
These exist in `optional/` and are **not** covered by the audit above — they still have the original
no-verification shape:

| File | Purpose |
|---|---|
| `optional/shallow-clone-ffxiv-profiles.bat` | Kept as a shortcut to `restore-ffxiv-profiles.bat -Only Profiles` (2026-12-02). It used to empty the destination before cloning, with no backup; the restore never deletes |

### optional/restore-ffxiv-profiles.bat (FFXIV after a format)
**Optional, run by hand. It is not part of `run-all.bat`.** Until 2026-11-30 it was also step 12
of the online run, `12-restore-ffxiv-profiles.bat`. It was removed at the owner's call ("that is
not generic for any PC"): it restores this owner's FFXIV setup, which no other machine needs. Run
it after the setup, once script 5 has put Documents in place. The `-SkipWhenNoToken` switch
existed only for the automatic step and is gone too; run by hand, a missing `GH_TOKEN` is an
error. It runs `sources/restore-ffxiv-profiles.ps1`, which clones the private backups with `GH_TOKEN` from
`<drive>:\secrets.txt` (or `.secrets`), never printing it (inline credential helper, env var only
in-process, removed in `finally`). Destinations come from the repos' own clone scripts:

| Repo | Destination |
|---|---|
| `vaoan/Profiles` | `<Documents>\Juegos\FFXIV\Profiles` |
| `vaoan/XIVLauncher` (~5 GB) | `<Documents>\Juegos\FFXIV\Profiles\Me\XIVLauncher` (Me's `--roamingPath`, not `%APPDATA%`) |
| `vaoan/XIVProfiles` | `<Documents>\Juegos\FFXIV\XIVProfiles` (its `PROFILES_DIR=../Profiles`) |
| `vaoan/FFXIVConfig` (~2 GB) | `<Documents>\My Games\FINAL FANTASY XIV - A Realm Reborn` |
| `vaoan/MINION` (~13 GB) | `C:\MINION` |
| `vaoan/ffxiv-secrets` | `<Documents>\Juegos\FFXIV\Secrets` (per-account keys + the plugin repo list) |

**Then the Dalamud plugin repos (phase `plugins`, `-Only plugins` alone):** `Secrets\sync-secrets.mjs`
(node + gh from steps 2-3; PATH is refreshed first) rebuilds `Juegos\FFXIV\.secrets` from that repo's
GitHub secrets through an encrypted one-day workflow artifact. `Secrets\repos.json` lists each plugin
repo, its folder under `Juegos\FFXIV` (all under `Plugins\<repo>` since 2026-11-20) and its key
(`Forks` -> `GH_TOKEN_FORKS`, `Own` -> `GH_TOKEN_OWN`, `None` -> a public reference repo such as the
upstream clone ForkWatch diffs against; optional `branch`).
Each is cloned **in full** (worked on, pushed from), or fast-forwarded, and tied to its key with
`Secrets\Set-RepoKey.ps1` (output discarded: it names the account and e-mail). Then every JSON string
holding `<old Documents>\Juegos\FFXIV\` in Me's `dalamudConfig.json` and `pluginConfigs\ForkWatch.json`
is re-pointed at this account's Documents - not only `DevPluginLoadLocations[].Path` but also the
`DevPluginSettings` entries, which are **keyed by the DLL path** (miss them and each dev plugin loses
its settings), and ForkWatch's `RepoPath`s. Submodules (ECommons, PunishLib, the own shared libraries)
are initialised recursively with the same key - a plain clone left them empty and every plugin
failed with CS0246. Building them needs the .NET 10 SDK (step 2 installs `Microsoft.DotNet.SDK.10`)
and the plugin repos' `build.ps1` find Dalamud at `..\..\Profiles\Me\XIVLauncher\addon\Hooks\dev`.

**Then Me's installed (non-dev) plugins** (`Restore-DalamudPlugins`): `installedPlugins\` is not in the
XIVLauncher backup, so after the 2026-11-20 format Me had none of its ~150 plugins. The list comes from
Dalamud's collections (`DefaultProfile` + `SavedProfiles`, each plugin with its `WorkingPluginId`); each is
installed as Dalamud does it - the zip in `installedPlugins\<Name>\<version>\` plus a `<Name>.json`
LocalPluginManifest (`InstalledFromUrl` = `OFFICIAL` or the repo URL, the collection's `WorkingPluginId`,
`Testing` when opted in and the testing build is newer). Official repo first, then the enabled third-party
repos. Missing or refused plugins are reported, not fatal (2026-11-20: 7 in no repo any more, 4 refused
with 500 by the official server). `ConvertFrom-RepoJson` exists because 5.1 rejects repo lists Dalamud
reads (BOM, trailing commas, others -> PowerShell 7), and 5.1 returns a non-text response as `byte[]`.

**Forks keep the layout their `README-FORK.md` and ForkWatch expect:** `origin` = the original repository,
`fork` = ours (the branch tracks and pushes `fork`). A `repos.json` entry with `upstream` gets that after the
clone (rename origin -> fork, add origin, fetch); a plain clone left origin = ours, so ForkWatch compared
against our stale copy and ICE failed with "origin/Main-Branch is not in the repository". A folder counts as
the clone when ANY remote is the entry's URL.

> Testing a restore by moving a repo out: never across drives (Z: -> C:). `Move-Item` is then copy + delete,
> fails on git's read-only objects half way, and leaves a half-empty folder the restore then moves aside.

The dead Dalamud repos (accounts deleted on GitHub) were removed from Me's `ThirdRepoList`, and the
private plugin repo is read from its secret gist (the raw repo URL 404s: the repo is private). A dev plugin DLL that is still missing is filled from the
prebuilt `Juegos\FFXIV\[Plugins\]<repo>\plugins\<Name>\latest.zip`.

> **Never write the plugin account or repo names in this public repo.** They live only in the
> private `repos.json`; a test fails on any `github.com/<owner>/` other than `vaoan` in the restore.
> `Set-RepoKey.ps1` had to be fixed for PowerShell 5.1 (2026-11-20): 5.1 drops a bare `''` argument
> to git and does not escape embedded `"`, so the empty helper reset and the helper itself failed
> with "wrong number of arguments" after the old helper had already been unset.

Never deletes: an existing clone of the same repo is fast-forwarded (an interrupted one - `.git`
with the right origin but no `HEAD` - is resumed with fetch + checkout, no `-f`), a missing/empty
folder is cloned, and a non-empty foreign folder is **moved** to `<dest>.before-restore-<stamp>`
first (2026-11-19: the game's boot updater had already put `FFXIV_BOOT.cfg` and `downloads\` in
the FFXIVConfig folder). `-Only <names>` restores a subset.

> **What counts as a failure (2026-11-30):**
> - a plugin repo that does not answer;
> - a plugin download that fails, or a package without `<Name>.dll`;
> - a dev plugin DLL still missing after the prebuilt-zip extract, or with no zip at all ("build it from its repo");
> - a fork whose remotes are not `origin` = upstream and `fork` = ours after the rename;
> - a failed upstream fetch;
> - `Set-RepoKey.ps1` failing. Its output is still discarded because it names the account, but
>   its result is now checked. "OK, tied to key" used to print regardless.
> - node or gh missing (they come from step 0);
> - `PCSETUP_DOCUMENTS` not pointing at this Documents.
>
> A plugin that **no** repo lists any more stays a note, because nothing can install it.
> `PCSETUP_DOCUMENTS` belongs to script 5, which sets it on every run, including a skip or a
> missing drive. This script only checks it, and still restores the repos when it is wrong. The
> script self-elevates (it creates `C:\MINION`) and forwards its parameters. The `.bat` catches a
> PowerShell-level failure of the helper, so it can no longer exit with the last git command's 0.

> **What it restores stays private (2026-12-01).** `C:\MINION` sits at the drive root, where `C:\`
> gives Authenticated Users Modify and Users Read, so every account could read and change it. It
> gets the same protected ACL script 5 gives the profile (`Set-PrivateFolder`: SYSTEM,
> Administrators, this account's SID, full control, nothing inherited from `C:\`), read back; not
> private is a failure. Destinations under Documents must instead **inherit** from the private
> Documents (`Confirm-InheritsPrivacy`): a protected ACL is switched back to inheriting and explicit
> broad entries are removed; broad entries that come from Documents itself are script 5's to fix,
> so they are a failure that points there.

> **git runs with `http.version=HTTP/1.1`.** Over HTTP/2 the XIVLauncher clone crawled at
> 6-13 KiB/s for 20 minutes while the line did ~25 MB/s to GitHub releases; the same clone over
> HTTP/1.1 ran at ~9 MiB/s. Shallow, all five repos are ~11 GB on disk and took ~10 minutes.

### Shortcuts hold no account name: `%PCSETUP_DOCUMENTS%`
After the 2026-11-19 format under account PC-COSITO, **every FFXIV profile launcher (`Me.lnk`,
`xivboy*.lnk`), `XIVProfiles.lnk`, `Download Video` and `Unlock PDF` did nothing**: they ran
`cmd /c "Z:\Users\Heiner\Documents\...\Launcher.bat"`, a path that no longer existed, and the
window closed before showing anything. They now run `cmd /c "%PCSETUP_DOCUMENTS%\...\Launcher.bat"`;
cmd expands the variable at click time. `PCSETUP_DOCUMENTS` is a **User** environment variable with
the real Documents path, set by script 5 (and by every generator, if missing). Explorer picks up a
new User variable immediately (tested by launching through Explorer). Generators:
`Profiles\New-ProfileShortcut.ps1` (called by each profile's `CreateStartMenuShortcut.bat`, which
XIVProfiles copies from `Me`), `XIVProfiles\New-PortableShortcut.ps1`, `optional/download-video.ps1`,
`optional/unlock-pdf.ps1`.

> **Delete the `.lnk` before creating it.** Re-saving an existing shortcut through WScript keeps
> its link-tracking blocks, which still carry the old absolute path (and the old user name).
>
> **A Start pin cannot be carried over to a changed `.lnk`.** Editing a pinned Windows-made copy in
> `Start Menu\Programs` in place drops the pin, and putting the byte-identical original back does
> NOT bring it back (the host already removed it from its layout) - measured 2026-11-19, which cost
> the `xivboy0` pin. So moving to portable shortcuts means re-pinning once, then
> `optional/setup-start-menu.bat backup`. From then on the backed-up bytes are account-independent
> and restore on any machine.
>
> **Pinning cannot be scripted.** The file's `Pin to Start` verb invoked through
> `Shell.Application` returns `E_ACCESSDENIED` (only Explorer itself may pin), the Apps-folder item
> has no pin verb until it is pinned, and driving Explorer's context menu by UI Automation was not
> reliable (focus lock, virtualized list, the Win11 menu not exposing the item) - tried 2026-11-19
> and abandoned rather than send keystrokes that could land in the user's foreground app. A person
> re-pins; the backup makes it a one-time job.
>
> **`restore` now saves the live layout first** (`start2.bin` + the `Programs` shortcuts, to
> `%LOCALAPPDATA%\PCSetup\start-menu-before-restore\<stamp>`), before any shortcut is replaced. On
> 2026-11-19 a restore of the October `.bin` replaced the newer layout (15 FFXIV pins) with an older
> one (2 of them) and nothing was left to return to. Pins whose `.lnk` still points at
> `Z:\Users\Heiner\...` work through the junctions `Z:\Users\Heiner\Documents\Juegos` and
> `...\PCSetup\optional` (to `Z:\Users\PC-COSITO\Documents\...`) until they are re-pinned on the
> portable shortcuts and `backup` is taken.
| `optional/open-rufus-latest.bat` | Opens the Rufus script 2 installs for every account (`sources\rufus.ps1 -Open`); it no longer downloads its own copy into `%LOCALAPPDATA%\PCSetupCache\Rufus` (that folder is removed on the first run) |

### optional/installers/ - one installer per program, on demand

**One `.bat` per program** (`install-<program>.bat`, 2026-12-17, the owner's ask; until then each
was a `.bat` + `.ps1` pair), for things that are not part of the numbered setup but should install
the same way: newest version available, **auto-elevated, for every Windows account**, unattended,
check -> act -> verify -> record, exit non-zero on failure. Same conventions as the numbered scripts
(CRLF, `set "PSModulePath="`, ASCII, nothing hardcoded that the program's own records can tell).

- **Shape of the file.** The CMD part is ~40 lines; the PowerShell follows the line
  `#PCSETUP-POWERSHELL`, verbatim (no `echo` lines, so no CMD escaping). The `.bat` writes that
  text to `%TEMP%\pcsetup-install-<program>.ps1`, runs it with its arguments and deletes it.
  CMD stops reading at `exit /b`, so it never sees the PowerShell.
- **The PowerShell cannot use `$PSScriptRoot` or `$PSCommandPath`** (it runs from `%TEMP%`). The
  `.bat` hands it its own folder in `PCSETUP_INSTALLER_DIR`; `sources\status-line.ps1` is found
  from there. Elevation is the `.bat`'s job; the PowerShell only refuses to run unelevated.
- `PCSETUP_GENERATE_ONLY=1` writes the `.ps1` and stops. `setup.tests.ps1` (`optional installers`)
  checks every `.bat` in the folder: CRLF, elevation, `PSModulePath`, argument forwarding, no
  `.ps1` beside it, and that the text it writes equals its own tail and parses under 5.1.
- Add a program by adding one `.bat` with the same head; the generic tests pick it up.

#### install-driver-booster.bat

IObit Driver Booster, optional (the setup stopped installing it on 2026-12-01). winget
`IObit.DriverBooster --silent` (IObit's Inno setup, into `Program Files (x86)\IObit`, HKLM entry,
so every account has it), verified by its uninstall entry and `DriverBooster.exe` signed by IObit.
Then `sources\remove-driver-booster-autostart.ps1` removes the logon tasks, services and
autostarts the installer adds; that runs on every pass, because an update puts them back.
`uninstall\driver-booster.bat` removes it completely. **Written 2026-12-17 and not run for real**:
only generated and parsed under 5.1.
#### install-league-of-legends.bat

Riot Client + League of Legends from Riot's own `installer/current/live.<region>.exe` (default
`-Region LA1`), Authenticode-checked (signer *Riot Games*), run with `--skip-to-install
--disable-auto-launch`. Not winget: its manifests pin a SHA256 on Riot's "current" URL, which goes
stale every time Riot republishes the bootstrapper. Measured 2026-11-30: 73 MB installer, ~30 s.

- **The game download cannot be unattended.** The installer installs Riot Client, registers League
  (`%ProgramData%\Riot Games\Metadata\league_of_legends.live`) and stops at Riot Client's **login
  screen**; the ~20 GB of game files download only after a sign-in. The script therefore ends
  there, successfully, and says so.
- **Riot Client is reopened unelevated.** The installer leaves it open *elevated* (it inherits the
  script's admin token), and a game started from there would run as administrator. The script
  closes that instance and reopens it through `explorer.exe` with the all-users shortcut
  (verified: integrity level Medium, parent `explorer.exe`). A Riot Client that was already open
  before the run is never closed.
- **Never pass `--install-path`.** Riot uses it as the folder for *both* Riot Client and League:
  `--install-path="C:\Riot Games\League of Legends"` produced `...\League of Legends\Riot Client`
  and a League uninstall entry pointing at `...\League of Legends\League of Legends`. Without it
  the layout is the standard `C:\Riot Games\Riot Client` + `C:\Riot Games\League of Legends`. The
  test fails if the switch comes back.
- **All users:** everything lives under `C:\Riot Games` and `%ProgramData%\Riot Games`; Riot's
  installer already grants `BUILTIN\Users` Modify there and writes the shortcuts to the Public
  Desktop and the all-users Start menu (`Riot Games\`). The script verifies both and only fixes
  what is missing. Paths are read from `RiotClientInstalls.json` and the product settings
  (`product_install_root` is `C:/Riot Games`; the game goes in `League of Legends` under it). The
  uninstall entry lands in HKCU of the installing account only.
- **Staying current:** a re-run skips the installer when Riot Client and League are registered;
  Riot Client patches itself and the game on every start. Riot Vanguard (required anti-cheat) is
  installed by Riot Client with the game and needs a reboot.
- Logs: `%LOCALAPPDATA%\PCSetup\install-league-of-legends.log` and Riot's own under
  `%LOCALAPPDATA%\PCSetup\riot-installer\`.

#### install-itch.bat

The itch.io app, **one copy in `%ProgramFiles%\itch` for every account**, from the URL behind
itch.io's own download button (`itch.io/app/download?platform=windows` ->
`broth.itch.zone/install-itch/windows-amd64/LATEST/...`), Authenticode-checked (signer *itch
corp.*). A re-run calls the installed `itch-setup.exe --upgrade --silent`, which fetches a newer
build if there is one and launches nothing; since 2026-12-01 that installed copy's signature is
checked first (`Test-ItchSigned`), because it runs elevated from a folder `BUILTIN\Users` can
modify (see below). Measured 2026-11-30 (itch-setup 1.31.0, itch 26.22.0):
17 MB installer, ~11 s.

- **itch-setup is a per-user installer, made shared with `--install-dir`.** By default it goes to
  `%LOCALAPPDATA%\itch`, and on every start it finds its folder through
  `HKCU\...\Uninstall\itch` ("Registry base dir"), falling back to the per-user default. Another
  account has no such key, so a plain `itch-setup --prefer-launch` there would install a second
  copy into that profile. The all-users shortcuts (all-users Start menu + Public Desktop) and the
  `itch:`/`itchio:` link handlers therefore all pass `--install-dir`; its log confirms the
  command line wins ("Install dir from command line"). The installer's own per-user Desktop and
  `Itch Corp\` Start-menu shortcuts are removed so this account does not see two.
- **Link handlers machine-wide.** itch-setup registers `itch:`/`itchio:` (the website's "Install
  with the itch app" links) in HKCU of the installing account only; the script adds them to
  `HKLM\SOFTWARE\Classes` with the .NET registry API (the value holds quotes and `%1`).
- **`BUILTIN\Users` get Modify on the folder**, because itch updates itself into it; without that
  only an admin could update. The trade-off is the same as `C:\Riot Games`: any local account can
  change those files.
- **Opened unelevated.** The installer launches itch at the end with the script's admin token; the
  script closes the processes running from the shared folder and reopens itch through
  `explorer.exe` (verified: every itch process Medium, the renderer sandbox Low, none High). A
  re-run with itch already open leaves it alone (same PIDs).
- Each account keeps its own login and library under `%APPDATA%\itch`. If this account had an
  older per-user copy, the script says so: its HKCU entry would win for this account.
- Tested on this PC: fresh install through the `.bat`, then a second run (up to date, nothing
  touched). Not tested by signing in as a second account; that relies on `--install-dir`.
  Log: `%LOCALAPPDATA%\PCSetup\install-itch.log`, itch-setup's own `%TEMP%\itch-setup-log.txt`.

#### install-silver-palace.bat

The Silver Palace PC launcher (Elementa), from the URL behind "Official PC Download" on
`silverpalace.elementagames.com` (`hestore.elementagames.com/api/he/download?appId=sdk_launchen_prod...`
-> `SilverPalace_<version>.exe`), Authenticode-checked (signer *ELEMENTA GAMES PTE. LTD.*). No
winget package, no Steam release. Measured 2026-12-13 (installer 1.2.8.2345): 233 MB, ~2 min
with the clicks.

- **It is the one installer here that is not unattended, and it cannot be.** The installer is
  Elementa's own Qt program with no silent switch (its strings hold no command-line option). A
  person ticks the Terms of Service box and presses *Quick Install*; the script prints those
  steps, waits for the window (30 min at most) and does everything else alone. Accepting the
  terms is the person's, so nothing clicks for them.
- **Where it goes:** Quick Install picks the drive itself (`D:\SilverPalaceLauncherGlobal` on
  this PC, not Program Files). It registers `HKLM\...\Uninstall\SilverPalaceLauncherGlobal`
  (`DisplayName` "Silver Palace", publisher Happyelements), gives Everyone full control of the
  folder, and writes a Public Desktop shortcut. Detection reads that entry, never a fixed path.
- **Shortcuts target `<dir>\Launcher.exe`, never the versioned folder.** The real launcher is
  `<dir>\<version>\SilverPalaceLauncherGlobal.exe`, and it updates itself into a new version
  folder. The first draft found that exe by a recursive search and pointed the shortcut there.
  The installer's Start menu folder is for this account only, so the script writes
  `Silver Palace.lnk` (`Launcher.exe --from-startmenu`) into the all-users Start menu and
  removes this account's duplicate (its "Uninstall Silver Palace" shortcut stays).
- **The launcher always runs elevated** (`requireAdministrator` in its manifest; UAC on every
  start). So, unlike Riot and itch, it is not closed and reopened "unelevated": that only added a
  second UAC prompt. The script does not open it at all; *Finish and Open* is the person's choice.
- **The game** (Elementa recommends 115 GB free) downloads inside the launcher after a sign-in.
  The script notes when the launcher's drive has less than that.
- A re-run with the launcher installed skips the installer (the launcher updates itself) and only
  verifies. Log: `%LOCALAPPDATA%\PCSetup\install-silver-palace.log`.
- Tested on this PC: a real install through the `.bat`, then a second run (already installed).

### optional/setup-makeplace-ffxiv.bat
Downloads and installs Re:MakePlace (community-maintained fork) directly from GitHub. Re:MakePlace is a standalone FFXIV housing layout preview/editor tool that lets you design and share housing layouts. Installs to `Documents\ReMakePlace`: it has no installer and writes into its own folder, so it is a per-user copy, kept in the private Documents. Launches the app after installation.

Since 2026-12-01: **7-Zip is only checked** (`Program Files\7-Zip\7z.exe`, step 0 owns it; missing is a failure that points there - it used to download its own). The `.7z` asset is verified by size and, when GitHub publishes one, its SHA-256 `digest`; it is extracted into `ReMakePlace.new`, `MakePlace.exe` is verified there, and only then is the old folder swapped out via `ReMakePlace.old`, so a failed update never leaves no app. Every failure exits non-zero. `PCSETUP_GENERATE_ONLY=1` writes the PowerShell file and stops.

**Installed packages:** Re:MakePlace (from GitHub)

### optional/unlock-pdf.bat
**Unlock PDF** - a small Java window (added 2026-09-30): drop PDFs or folders in; **every row has its
own Password cell and its own `PDF` and `Pictures` buttons**. `PDF` -> `<name> (unlocked).pdf`;
`Pictures` -> folder `<name> (pages)\<name> - page 001.png` (PNG or JPG, 100-300 dpi, rendered by
PDFBox's `PDFRenderer`, zero-padded so they sort). Below the list: a **password for all files**
(used where a row's cell is empty; the row's own wins) and **All -> unlocked PDF / All -> pictures**,
which skip rows that already have that output. Dropping only *checks* each file (needs a password /
restrictions only / not protected - the last greys out its PDF button, pictures still work); nothing
is produced until a button is pressed. One background worker, in click order. Nothing is
overwritten (`(unlocked 2)`, `(pages 2)`), originals never touched, picture format remembered
(`java.util.prefs`). Pictures are rendered before the copy is saved, because saving with security
removed changes the document. The flow (shared vs own password, wrong password then fixed, batch
skipping finished rows) was driven through a never-shown window from a same-package harness, which
is why `run`/`runAll`/`model`/`sharedPassword` are package-private.

- **The app is `optional/unlock-pdf/dist/unlock-pdf.jar`**, committed and self-contained (Apache
  PDFBox 3.0.8 inside), so it runs on any OS with Java 8+: `java -jar unlock-pdf.jar`. The user asked
  for something reusable on other systems, which is why it is Java and not PowerShell, a .NET exe,
  or qpdf (native per OS). `--cli` mode for scripts/tests takes the password from
  `UNLOCK_PDF_PASSWORD`, never from the command line. Details for other machines:
  `optional/unlock-pdf/README.md`.
- **`optional/unlock-pdf.bat` is the Windows setup**, run once: builds the jar when it is missing or
  older than `src/` (`unlock-pdf/build.ps1`), writes "Unlock PDF" shortcuts (gold padlock,
  `imageres.dll,54`) on the Desktop and in Start pointing at `%JAVA_HOME%\bin\javaw.exe`
  (unexpanded; the machine `JAVA_HOME` is Temurin 8, which step 0 installs for every account), and
  opens the app. PDFs dropped on the shortcut land in the list. The shortcuts stay per-user by
  design: the jar lives in the private Documents. No Scoop JDK and no "any javaw on PATH" fallback
  any more (2026-12-01): a missing machine `JAVA_HOME` is step 0's to fix. `build.ps1` finds JDK 17
  through `HKLM\SOFTWARE\Eclipse Adoptium\JDK\17.*\hotspot\MSI` `Path`, then the versioned Program
  Files folder; no JDK 17 = fail pointing to step 0.
- **The app must never run elevated.** Windows blocks drag-and-drop from Explorer into an elevated
  window (UIPI), and every script here elevates - so the setup opens the app through `explorer.exe`
  with a shortcut, which starts it at normal integrity. Tested: `Start-Process explorer.exe`, never
  `Start-Process $javaw`.
- **Build:** the four jars (pdfbox, pdfbox-io, fontbox 3.0.8, commons-logging 1.4.0 - the version
  pdfbox-parent pins) come from Maven Central into `%LOCALAPPDATA%\PCSetup\unlock-pdf-lib`, each
  checked against Maven's published `.sha1`; `javac --release 8` (JDK 17); the fat jar is written with `System.IO.Compression` (manifest first, signature files and
  `module-info.class` dropped); and the new jar must run `--cli` before it replaces the old one.
- **Verified** on Java 8 and Java 17 with PDFs made by qpdf (right / wrong / missing password,
  restriction-only, unprotected, a non-ASCII password, a whole folder), every output re-checked with
  `qpdf --is-encrypted`; `setup.tests.ps1` (`unlock-pdf`) repeats the real unlock when java and qpdf
  are present. The window itself was checked by eye - rows, colours, the drawn padlock icon.

> **It replaced a first version the same day** that prompted for the password in a console and ran
> qpdf. Kept here because the trap is general: .NET Framework builds a child's stdin writer from
> `[Console]::InputEncoding`, which on this PC is UTF-8 **with** a BOM, and appends `EF BB BF` when
> the writer closes - so anything piped to a native tool from Windows PowerShell 5.1 that way gets
> three extra bytes (every password came out "invalid"; the identical code worked in pwsh). Set a
> BOM-less `UTF8Encoding($false)` before `Process.Start`, and use `Write`, not `WriteLine`.

### optional/repair-discord.bat
Repairs a Discord install that **opens and closes itself** or dies at first launch with
**"A fatal Javascript error occured"**. Double-click it; arguments pass through to
`sources\repair-discord.ps1` (`-Channel canary|ptb`, `-Reinstall`, `-NoLaunch`,
`-SkipLaunchWhenHealthy`). It moved to `sources\` on 2026-11-30, because `2-setup-windows.bat` now
installs both channels through it. **`optional/repair-discord-canary.bat`** is the same repair
pinned to Canary (`-Channel canary`), so a double-click is enough. A Canary folder holding only
`Update.exe` and a `.dead` marker (Squirrel's "uninstalled" flag, seen 2026-10-18) is caught by the
missing `app-*` folder / `installer.db` checks and reinstalled. Output goes to `C:\PCSetup-logs`
like every script (it was `%LOCALAPPDATA%\PCSetup\repair-discord.log`). Both failures were seen on
this PC on 2026-09-18 and
**a plain reinstall fixes neither**:

| Symptom | Cause | Repair (only when the symptom is present) |
|---|---|---|
| Main window appears, app quits 1-3 s later, no crash report | `USE_PINNED_UPDATE_MANIFEST: true` (+ `SKIP_HOST_UPDATE`) in `%APPDATA%\discord\settings.json`, left by Discord's own x86-to-x64 migration, while `pinned_update.json` no longer exists. Discord's bundle reads that file when the key is set and calls `fatal()` on ENOENT: message box, `app.quit()`. Sentry breadcrumbs (`%APPDATA%\discord\sentry\scope_v3.json`) show `fatal: Error: ENOENT ... pinned_update.json`. | Drop both keys (backup written next to the file). A pin whose file exists is valid and is left alone. |
| First launch: `InconsistentInstallerState: Attempt to install host that is currently running` | `DiscordSetup.exe -s` (what `2-setup-windows.bat` uses) lays down the files but never registers the host in `installer.db`. The first launch builds an empty 12 KB database, asks for the latest build and, when that equals the installed one, refuses to install over itself. It worked in the VM only because Canary had a newer build to update to. | Reinstall from the official x64 installer in **normal** mode (signature checked first; it registers the host and launches the app itself). Triggered when `Update.exe`, the `app-*` folder or `installer.db` is missing, or the database is under 64 KB; `-Reinstall` forces it. |

The installer download is retried (5 attempts, curl `--retry-all-errors`): on 2026-09-30 a single
`curl: (6) Could not resolve host: discord.com` during a network blip made the whole repair fail,
and the identical download worked minutes later.

Afterwards the app is launched (or the running one adopted) and **watched for 30 s**; a `before-quit`
in the crashlog inside that window is a failure that names the logs to read. Exit 0 = healthy.
If the first watch sees it gone, it is relaunched **once** and watched again; only a second quit is
a failure. The first start after a reinstall downloads the modules and quits itself to load them —
on Canary on 2026-09-30 it restarted once, then quit for good mid-install, and a repaired install
was reported as "quit within 30 s". A plain second launch stayed up. The real failure modes above
quit on every launch, so the relaunch cannot mask them.

> **Discord must not run elevated** (drag-and-drop and the overlay break), and this script is
> elevated like every other one here. The installer and the app are therefore started through
> `explorer.exe "<path>"`, which launches them at the desktop's normal integrity level. It cannot
> pass arguments, which is also why the reinstall runs the installer in normal mode rather than
> with a switch.

> **`settings.json` is rewritten without a BOM.** Discord reads it with Node's `fs` + `JSON.parse`,
> which rejects a leading U+FEFF; Windows PowerShell's `Set-Content -Encoding UTF8` would add one and
> Discord would fail to parse its own settings. `[IO.File]::WriteAllText` with `UTF8Encoding($false)`.

Tested in `setup.tests.ps1` (`repair-discord`): the key removal, the backup, the no-BOM write, the
"valid pin left alone" case and the idempotent second run, all against a fake profile with
`APPDATA`/`LOCALAPPDATA` redirected and `-NoLaunch`, executed under Windows PowerShell 5.1. The
reinstall path was verified by hand with `-Reinstall` on the real install.

## Uninstall Scripts (`uninstall/`)

### uninstall/context-menu-terminal.bat
Removes the context menu entries added by `7-context-menu-terminal-install.bat`.

### uninstall/context-menu-take-ownership.bat
Removes the "Take Ownership" context menu entries added by `9-context-menu-take-ownership.bat`.

### uninstall/driver-booster.bat
Removes IObit Driver Booster completely, for every account (2026-12-01, the owner's ask: "no dejar
nada"). One self-contained `.bat` like the other uninstall scripts: it writes its PowerShell to
`%TEMP%\temp-uninstall-driver-booster.ps1` (`>>"%SCRIPT%" echo` lines) and runs it.
`driver-booster.bat -ReportOnly` lists what it would remove and changes nothing;
`PCSETUP_GENERATE_ONLY=1` only writes the file (the tests parse it under 5.1). It:
- stops IObit processes, tasks, services, drivers and autostarts through
  `sources\remove-driver-booster-autostart.ps1`, before and after the uninstaller;
- runs the program's own Inno uninstaller `/VERYSILENT /SUPPRESSMSGBOXES /NORESTART` and waits
  for the uninstall entry to go (Inno's first process can return before the `_iu*.tmp` copy is done);
- removes what it leaves: `Program Files (x86)\IObit`, `ProgramData\IObit` (with `Aegis`,
  `IObitRtt`, the `.ini` files), each profile's `AppData\Roaming|Local|LocalLow\IObit` and
  `Temp\iobit-*`, `HKLM\SOFTWARE[\WOW6432Node]\IObit`, each account's `Software\IObit` (signed-out
  accounts through `reg load` of their `NTUSER.DAT`, unloaded in a `finally`), the Start menu
  folder, the Public and per-account Desktop shortcuts, App Paths and firewall rules into `\IObit\`;
- the shared IObit parents go only when no other IObit product is installed for any account;
- re-scans everything and exits 1 naming what is left.

Nothing in the setup installs it any more: script 2's row and `update-all.bat`'s IObit cleanup
were removed the same day.

> **Shortcuts are read as bytes, never through `WScript.Shell`.** Resolving a `.lnk` through the
> shell can call into Windows Installer for an advertised shortcut, and an MSI repair runs Restart
> Manager, which closes every program using that product's files. On 2026-12-01, the second it
> took the first version to finish (it resolved every Start-menu and Desktop shortcut), an MSI
> reconfigure of AdGuard started; Restart Manager closed FFXIV and the terminal. The link is not
> proven, since AdGuard's shortcut is not advertised and Windows logged no missing-component
> event, but nothing here needs the shell to read a target, so it no longer uses it.
> `setup.tests.ps1` fails if `WScript.Shell`/`CreateShortcut` comes back.

## Web Console

Four hostnames served through a single Cloudflare Zero Trust tunnel, all requiring Cloudflare Access authentication.

### Hostnames

| Hostname | Purpose |
|---|---|
| `tools.ffxiv.be` | Dashboard — links to all dev tools |
| `console.ffxiv.be` | SSH web client (sshwifty) with 16 quick-connect presets |
| `dev.ffxiv.be` | Direct SSH to WSL (for native SSH clients) |
| `code.ffxiv.be` | VS Code in the browser (code-server) |
| `ttyd.ffxiv.be` | Phone-friendly terminal — landing page with Persistent/Fresh buttons |
| `git.ffxiv.be` | Ungit — visual web Git UI, shows all repos under `/mnt/z/Github` |

### Architecture

```
Browser (Cloudflare Access auth)
  → Cloudflare tunnel
      tools.ffxiv.be → Windows:7686
        → netsh portproxy (Windows:7686 → WSL IP:7686)
          → WSL dashboard.js (Node.js, static HTML landing page)

      console.ffxiv.be → Windows:7681
        → console-proxy.js (injects quick-connect panel)
          → sshwifty_windows_amd64.exe (Windows:7682, SSH client UI)
            → netsh portproxy (Windows:2222 → WSL IP:22)
              → WSL sshd (authorized_keys forced commands → tmux/bash)

      dev.ffxiv.be → ssh://Windows:22
        → netsh portproxy (Windows:22 → WSL IP:22)
          → WSL sshd

      code.ffxiv.be → Windows:8080
        → netsh portproxy (Windows:8080 → WSL IP:8080)
          → WSL code-server (systemd: code-server@root)

      ttyd.ffxiv.be → Windows:7683
        → netsh portproxy (Windows:7683 → WSL IP:7683)
          → WSL ttyd-proxy.js (Node.js landing page)
              /persistent → WSL ttyd-persistent (7684) → tmux session 'phone'
              /fresh      → WSL ttyd-fresh (7685)      → bash -l

      git.ffxiv.be → Windows:7687
        → netsh portproxy (Windows:7687 → WSL IP:7687)
          → WSL git-proxy.js (Node.js repo list landing page, port 7687)
              / → repo list (scans /mnt/z/Github for .git dirs)
              /* → WSL ungit (port 7688, git graph viewer)
```

### First-time setup (after a fresh Windows install)

One double-click: **`cloudflared\setup-cloudflare.bat`**. It is the whole Cloudflare setup - the
console *and* the two direct tunnels - see "Post-Format Recovery" below for what it runs. There is
no browser login any more: `cert.pem` comes from `FFXIVBE_PEM_B64` in `.secrets`, and `.secrets` is
synced from GitHub only when it is missing.

### Daily use

All console + tunnel services come up automatically at logon/boot — you should **not** need to run anything by hand after a reboot. The `web-console`, `UpdateWSLPortProxy`, and `WSLKeepAlive` scheduled tasks run at logon/startup. `start-console.bat` is only for a manual refresh (e.g. after editing a service).

> **Tunnels survive the reboot network race (important):** cloudflared runs a startup precheck and **exits** (does not retry) if the Cloudflare edge isn't reachable yet — which at boot it often isn't, because ProtonVPN/DNS is still coming up. That's why the tunnels used to be dead after every reboot even though the scheduled tasks reported `0x0`. All three tunnels (`web-console` → dev-console, `ffxivbe-tunnel`, `ssh-tunnel`) now launch cloudflared through `tunnel-supervisor.ps1`, which **waits** for `region*.v2.argotunnel.com:7844` to be reachable before starting cloudflared and **relaunches** it if it ever exits. The two direct-tunnel tasks now run the supervisor as their own long-lived process (State shows `Running`) with `ExecutionTimeLimit 0` — do **not** remove that, or the task's 3-day default would kill the tunnel. Supervisor activity is logged to `~/.cloudflared\<name>-supervisor.log`.

> **`WSLKeepAlive` task (important):** WSL2 shuts the VM down when no session is held open. When that happens, code-server (`code.ffxiv.be`) and the other WSL-backed services die, and on restart WSL can grab a new IP that the Windows TCP relays no longer point at — so console hostnames start returning 502. The `WSLKeepAlive` scheduled task runs `wsl -d Ubuntu-24.04 --user root -- sleep infinity` at logon/startup to hold the VM open. If `code.ffxiv.be` is down, first check `Get-ScheduledTask WSLKeepAlive` is `Running` and that `wsl --list --running` shows the distro; if not, run `Start-ScheduledTask WSLKeepAlive` then `cloudflared\start-console.bat`.

> **WSL networking mode:** this machine runs WSL2 in the default **NAT** mode (checked
> 2026-09-15: `wslinfo --networking-mode` = `nat`, no `%USERPROFILE%\.wslconfig`), so the
> Windows `tcp-relay.js`/`ssh-proxy.js` relays **are** in use and cloudflared reaches WSL
> through them. `start-console.ps1` auto-detects the mode (`wslinfo --networking-mode`): if
> `.wslconfig` ever sets `networkingMode=mirrored` + `hostAddressLoopback=true`, it skips the
> relays, reaches WSL services on `127.0.0.1`, and moves WSL sshd to **2222** (Windows OpenSSH
> keeps 22). Mirrored mode was only ever a prerequisite of the local Spotify bridge, and the
> script that wrote it (`spotify-discord\setup-wsl-mirrored.ps1`) was removed with it.

### Zero Trust Access gating

Every console hostname (`console`, `dev`, `code`, `ttyd`, `tools`, `git`) sits behind a
Cloudflare Zero Trust **Access application**. Without one, the tunnel + DNS alone would
expose the hostname to the whole internet — so gating is provisioned as part of setup, not
by hand in the dashboard.

Gating uses **two reusable (account-level) policies**, defined once and attached to all six
apps by ID (not duplicated inline per app):

| Reusable policy | Decision | Effect |
|---|---|---|
| `PCSetup - Owner email allow` | `allow` | Requires Cloudflare Access login as an allowed email (`heinerangarita@gmail.com`, `pagose876@hotmail.com`) — edit the `-Emails` list in `setup-access-apps.ps1` to add/remove |
| `PCSetup - This-PC IP bypass` | `bypass` | This PC's public IP skips the login prompt entirely |

Each app references `[bypass (precedence 1), allow (precedence 2)]` and gets
`session_duration = 8760h` (**1 year** — the "maximum but not annoying" login lifetime;
effective re-auth is `min(app session, org-global session)`, and the org-global is set to
the same value). So: at home you're never prompted (IP bypass); from a phone/other network
you log in with your email roughly once a year.

- **Provision / repair:** `cloudflared\setup-access-apps.ps1` — idempotent; (re)creates the
  reusable policies, ensures all six apps reference them, sets the session duration, and
  migrates any old per-app inline policies to the reusable model. Run automatically by
  `setup-console-windows.ps1` (step 3b) right after DNS routes.
- **IP changed?** `cloudflared\allowlist-current-ip.ps1` rewrites the one bypass policy with
  this PC's current public IP (all apps update at once). `-IpCidr a,b` to set explicitly,
  `-DryRun` to preview.
- **Testing:** `verify-public-routes.ps1` turns gating **off** (points every app at a temp
  everyone-bypass reusable policy), runs the Playwright route check, then turns it back **on**
  (re-points apps at the canonical reusable gate and deletes the temp policy). It never deletes
  the shared reusable policies, and restore is crash-safe (re-points by policy name, so a
  half-finished prior run self-heals on the next run).

### Console scripts

| File | Purpose |
|---|---|
| `cloudflared/start-console.bat` | One-click launcher (calls `start-console.ps1`) |
| `cloudflared/start-console.ps1` | Refreshes portproxies, restarts all services + launches cloudflared via `tunnel-supervisor.ps1` |
| `cloudflared/tunnel-supervisor.ps1` | Self-healing cloudflared wrapper — waits for the Cloudflare edge to be reachable (`region*.v2.argotunnel.com:7844`) before launching cloudflared, and relaunches it if it exits. Makes tunnels survive the reboot network race (see note below). Used by all 3 tunnels (`web-console`, `ffxivbe-tunnel`, `ssh-tunnel`). |
| `cloudflared/verify-console.ps1` | Verifies all console services are healthy (ports, HTTP 200, WSL systemd) — run after start-console.bat |
| `cloudflared/console-health.ps1` | **Self-healing watchdog for the origin side.** Checks every origin component and restarts *only* what is dead. `-ReportOnly` to list healing opportunities without touching anything, `-Install` to register the `ConsoleHealth` task (every 5 min), `-Uninstall` to remove it. Never touches tmux and never recycles a live process. See "Self-healing" below. |
| `cloudflared/setup-access-apps.ps1` | Provisions Zero Trust Access gating: reusable email-allow + this-PC IP-bypass policies attached to all 6 console apps, `8760h` (1yr) session. Idempotent; migrates old inline policies. Requires `CLOUDFLARE_ACCOUNT_API_TOKEN`. |
| `cloudflared/allowlist-current-ip.ps1` | Rewrites the `PCSetup - This-PC IP bypass` reusable policy with this PC's current public IP (so home skips the login prompt). `-IpCidr` / `-DryRun` supported. |
| `cloudflared/set-access-sessions.ps1` | Sets `session_duration` on every Zero Trust Access app + the org-global timeout (default `8760h` ≈ 1 year). Requires `CLOUDFLARE_ACCOUNT_API_TOKEN` in `.secrets`. |
| `cloudflared/setup-console-windows.ps1` | First-time Windows setup: provisions tunnel + DNS, gates hostnames via `setup-access-apps.ps1`, writes configs, creates scheduled tasks |
| `cloudflared/setup-console-wsl.sh` | First-time WSL setup: sshd, authorized_keys, code-server, ttyd services |
| `cloudflared/restore-code-server-icons.sh` | Repaints code-server's icons with the classic pink VS Code logo. **Re-run after every code-server upgrade** — see below. |
| `cloudflared/console-proxy.js` | Node.js proxy (Windows 7681→7682) that injects the quick-connect panel + PWA manifest, serves the PWA assets, and patches an **Enter** key into SSHwifty's special-keys menu (see below) |
| `cloudflared/console-launcher.js` | Quick-connect panel UI injected into sshwifty's HTML |
| `cloudflared/console-pwa-manifest.webmanifest` | PWA manifest ("SSH Console") served at `/console-pwa-manifest.webmanifest` |
| `cloudflared/console-pwa-sw.js` | Minimal pass-through service worker (satisfies Chrome's installability requirement; no caching) |
| `cloudflared/console-pwa-icon-192.png` / `console-pwa-icon-512.png` | App icons (dark tile, green `>_` glyph) |
| `cloudflared/console-pwa-installtest.mjs` | Headless-Chrome installability test (Playwright + CDP); exit 0 = install icon will appear. See PWA gotchas below |
| `cloudflared/ttyd-proxy.js` | Node.js landing page + proxy (WSL 7683→7684/7685) for ttyd.ffxiv.be |
| `cloudflared/dashboard.js` | Node.js static server (WSL 7686) for tools.ffxiv.be |
| `cloudflared/git-proxy.js` | Node.js repo list landing page + proxy (WSL 7687→7688) for git.ffxiv.be |
| `cloudflared/sync-secrets.bat` | Syncs secrets from GitHub → local `.secrets` file |
| `cloudflared/sync-secrets.ps1` | Secrets sync implementation |
| `cloudflared/uninstall-console.ps1` | Full teardown: kills services, removes tasks/portproxies/files, deletes Cloudflare DNS + tunnel |
| `cloudflared/uninstall-console.bat` | Admin wrapper for uninstall-console.ps1 |

### Self-healing (`console-health.ps1`)

**The tunnel has been supervised since `tunnel-supervisor.ps1` landed. The origin side was not** —
and that asymmetry is what actually takes the console down.

`start-console.ps1` launches `console-proxy.js`, sshwifty and the TCP relays with `Start-Process`
and then exits. Nothing watches them. When one dies it stays dead until somebody manually runs
`start-console.bat`, while cloudflared keeps cheerfully reconnecting to the edge and every request
502s on "connection refused".

> **Worked example — the 2026-08-18 outage.** `console.ffxiv.be` returned **502 Bad Gateway**, and
> the obvious theory ("the internet dropped and the tunnel is stuck") was **wrong in every part**.
> The tunnel was healthy the whole time: it lost the edge at `05:24:59` and re-registered at
> `05:25:12`, 13 seconds later, exactly as designed. What was actually dead was
> **`console-proxy.js` on 127.0.0.1:7681**, which had died at **04:08** — *before* the network blip,
> so the blip was a red herring. `cloudflared-dev.log` said so in plain text for four hours:
> `dial tcp 127.0.0.1:7681: connectex: No connection could be made`.
>
> It was not one process either. Every Node process started by the last `start-console.ps1` run was
> gone — the launcher proxy **and** all four TCP relays **and** the SSH relay — leaving only
> sshwifty (7682) and cloudflared. So `tools`/`git`/`code`/`ttyd` were down with it, and once the
> web UI was back sshwifty reported
> `dial tcp 127.0.0.1:2222: connectex: ... actively refused` because the SSH relay was still
> missing. `verify-console.ps1` scored **22 of 53 checks failed**; the six ports 2222, 7681, 7683,
> 7686, 7687 and 8080 were all "Not listening" while every WSL systemd unit was `active`. The whole
> failure was the Windows origin layer, and nothing in the system was watching it.

**Fix the outage / heal on demand:**

```powershell
cloudflared\console-health.ps1 -ReportOnly   # what is broken? changes nothing
cloudflared\console-health.ps1               # start whatever is down
cloudflared\console-health.ps1 -Install      # run it every 5 min, unattended
```

It checks, and repairs, in this order: the WSL VM + `WSLKeepAlive`; the WSL systemd units; the SSH
relay (2222) and the four TCP relays (8080/7683/7686/7687); sshwifty (7682); `console-proxy.js`
(7681); and the cloudflared supervisor. Log: `~\.cloudflared\console-health.log`.

> **Use this instead of `start-console.bat` when the console is merely degraded.**
> `start-console.bat` is a full restart: it runs **`tmux kill-session -t console`** and recycles
> sshwifty and cloudflared. If you are reaching for it because one hostname 502s, you are about to
> destroy live session state to fix a dead relay. `console-health.ps1` starts only what is missing.

> **Safety contract — the whole reason this is safe to run every 5 minutes.** It never issues a
> tmux command of any kind. It never restarts a process that is alive (sshwifty holds live SSH
> sessions, so it is only ever *started* when genuinely down). Inside WSL it only ever runs
> `systemctl start`, never `restart`, so running units keep whatever is attached to them. A repair
> here is always "start something missing", never "recycle something working".

> **A listening port is not a healthy service, and checking only ports misses the most common
> failure.** WSL takes a **new IP** every time the VM restarts, and a relay left aiming at the old
> one keeps its socket open while every connection times out — `Get-NetTCPConnection` says
> `LISTEN`, `curl` says `000`. That is the documented "code.ffxiv.be 502 after WSL restarted" bug.
> So the watchdog compares each relay's `--target-host` against the current WSL IP and restarts it
> on drift, and probes 7681 over HTTP (with `Host: console.ffxiv.be`, since sshwifty 403s any other
> Host) to catch a wedged proxy that holds the port while answering nothing.

> **The task is registered `S4U`, and that is deliberate.** `-WindowStyle Hidden` on the PowerShell
> action is **not** sufficient: with `LogonType InteractiveToken` the task runs in the desktop
> session and Task Scheduler still flashes a console window for a fraction of a second on every
> fire — every 5 minutes, forever. S4U ("run whether the user is logged on or not", no stored
> password) runs it in **session 0**, where nothing is ever drawn. It keeps the user identity so
> `$env:USERPROFILE` still resolves, and the relays it starts bind loopback, which is machine-wide
> rather than per-session, so cloudflared still reaches them. Registration falls back to
> `InteractiveToken` if S4U is refused, and says so.

> **Running it by hand from a pipe looks like a hang; it isn't.** The script finishes in ~5s, but a
> long-lived service it starts inherits the console handle, so `.\console-health.ps1 | grep ...`
> sits there until that service exits. Confirm completion from the tail of
> `console-health.log` ("check end"), or redirect to a file instead of piping. `-ReportOnly` starts
> nothing and so always returns immediately.

> **Verified by breaking it, not by watching it pass.** A watchdog that has only ever seen a
> healthy machine is worth nothing. Each behaviour was proven by reintroducing the fault: killing
> relay 7686 (detected, and `-ReportOnly` provably left it down); starting 7686 aimed at a bogus
> `172.30.99.99` (port said `LISTEN`, traffic said `HTTP 000`, the watchdog reported *"relaying to
> a stale WSL IP"*); and killing relay 7687 then firing the **scheduled task** — healed
> unattended in ~9s, `LastTaskResult 0`, with sshwifty and cloudflared still on their original PIDs
> and the tmux server untouched.

> **The special-keys menu gains an Enter key here, not in SSHwifty.** SSHwifty's on-screen
> special-keys menu (click the session tab) ships *Misc Keys* as Escape / Tab / Insert / Delete
> and no Enter, which makes it useless on a phone for anything needing a newline. That list is
> baked into a **minified asset bundle**, not the HTML, so `console-proxy.js` buffers
> `*/javascript` responses, finds the `Tab` entry and clones it as `Enter` (keyCode/which 13)
> immediately after. The clone is derived from the matched Tab object rather than written as a
> literal, so it keeps the bundle's minifier style (`!1` vs `false`) and survives an upgrade that
> reshapes it; if the regex stops matching, the bundle passes through untouched and the menu is
> merely missing Enter again, never broken.
>
> **The patched bundle must be served `no-cache`.** The asset filename is content-hashed
> **upstream** and does *not* change when we patch it, so SSHwifty's own
> `cache-control: max-age=5184000` would pin the unpatched copy in every browser for 60 days.
> The proxy overrides the header and drops the etag — but a browser that cached the file
> *before* this landed still needs one hard refresh (Ctrl+Shift+R).

### Installable app (PWA)

`console.ffxiv.be` is installable as a Chrome/Edge app ("SSH Console"). Open it in
Chrome → address-bar **Install** icon (or ⋮ → *Cast, save, and share* → *Install page as app*);
on Android/iOS use *Add to Home screen*. It then launches in its own standalone window.

`console-proxy.js` provides everything for this — no changes to sshwifty:
- **Serves** `/console-pwa-manifest.webmanifest`, `/console-pwa-sw.js`, and the two icons
  directly (intercepted before forwarding to sshwifty).
- **Injects** `<link rel="manifest">` + a service-worker registration into every HTML page,
  and **strips sshwifty's own** `<link rel="manifest">` (browsers honour the *first* manifest
  link, so ours must replace it) and renames its `application-name` / `apple-mobile-web-app-title`
  to "SSH Console".

> **Gotcha 1 — manifest must be in `<head>`:** the `<link rel="manifest">` is injected into
> `<head>`, **not** before `</body>`. Chrome silently ignores a body-placed manifest link
> (`getAppManifest` returns nothing → no install icon), regardless of auth. This was the actual
> blocker. Scripts (SW registration, launcher) can stay in `<body>`.
>
> **Gotcha 2 — Cloudflare Access + PWA:** the manifest link **must** also carry
> `crossorigin="use-credentials"`. Chrome fetches the manifest (and its icons) *without*
> credentials by default, so Cloudflare Access 302-redirects those requests to its login page,
> the manifest fails to parse, and **no install icon appears** even though the page itself loads
> fine. `use-credentials` makes the fetches send the `CF_Authorization` cookie. (The service
> worker script fetch already defaults to same-origin credentials, so it needs no change.)
>
> **Verify with:** `node cloudflared\console-pwa-installtest.mjs` — drives headless Chrome
> against the local proxy (via a `Host: console.ffxiv.be` shim, since sshwifty 403s other
> Hosts) and asserts Chrome's own installability signals. Exit 0 = the install icon will appear.
> `--headed` to watch it; `<url> --cf-cookie <JWT>` to test the real public hostname through Access.

The service worker (`console-pwa-sw.js`) does **no caching** — it's a transparent pass-through
whose only purpose is to satisfy Chrome's installability requirement (a registered SW with a
`fetch` handler). sshwifty is a live SSH session, so nothing is cached offline. HTTPS (the
install prerequisite) is provided by the Cloudflare tunnel. To edit the app name/colors, change
`console-pwa-manifest.webmanifest`; to change the icon, regenerate the two PNGs. Deploy by
re-running `start-console.bat` (restarts the proxy).

### WSL services

| Service | Port | Description |
|---|---|---|
| `ssh` | 22 | OpenSSH server |
| `dashboard` | 7686 | Dev Tools dashboard (tools.ffxiv.be) |
| `code-server@root` | 8080 | VS Code server |
| `ttyd-proxy` | 7683 | Landing page + router for ttyd.ffxiv.be |
| `ttyd-persistent` | 7684 | ttyd → `tmux new-session -A -s phone` |
| `ttyd-fresh` | 7685 | ttyd → `bash -l` |
| `git-proxy` | 7687 | Repo list landing page + proxy to ungit (git.ffxiv.be) |
| `ungit` | 7688 | Ungit git graph viewer (internal, behind git-proxy) |
| `wetty` | 7681 | Fallback web terminal (unused by default) |

> **Upgrading code-server silently reverts its custom icon.** The official
> `code-server.dev/install.sh` replaces all of `/usr/lib/code-server`, including
> `src/browser/media`, so the pink VS Code logo goes back to stock every time. After any
> upgrade:
>
> ```powershell
> wsl -d Ubuntu-24.04 --user root -- bash /mnt/z/Users/Heiner/Documents/PCSetup/cloudflared/restore-code-server-icons.sh
> wsl -d Ubuntu-24.04 --user root -- systemctl restart code-server@root
> ```
>
> Verify with `grep 9C0054 /usr/lib/code-server/src/browser/media/favicon.svg` — stock icons
> contain none of `#9C0054` / `#CC007A` / `#FF1493`. Note dpkg preserves upstream mtimes, so a
> recent-looking timestamp on those files means *the package built then*, not that your
> customization survived.

> **The Node proxies run from copies, not from this repo.** `setup-console-wsl.sh` copies
> `dashboard.js`, `git-proxy.js`, and `ttyd-proxy.js` to `/usr/local/bin/`, and systemd runs them
> from there. Editing them here and restarting the service does **nothing** — that is how the
> tools dashboard kept serving dead `*.ffxivbe.org` links for days after the hostname migration.
> `start-console.ps1` now re-copies all three on every run, so the repo is the source of truth;
> to check by hand, compare `wsl -d Ubuntu-24.04 --user root -- stat -c %y /usr/local/bin/dashboard.js`
> against the repo file's timestamp.
>
> When scripting that copy, loop in PowerShell and call `wsl -- cp` directly. Wrapping it as
> ``bash -c "for f in ...; do cp ... `$f ...; done"`` looks correct but the loop variable does not
> survive `wsl.exe` argument passing — the copy silently no-ops and the stale file keeps serving.
> Equally, from Git Bash a bare `/usr/local/bin/...` path gets rewritten to
> `C:/Program Files/Git/usr/local/...`; set `MSYS_NO_PATHCONV=1` or the check reads a nonexistent
> file and reports a falsely clean result.

### Cloudflare tunnel

Tunnel name: `dev-console` — ID: `9aa4a452-a07e-413a-9d1d-0915d170bb7a`

> The ID above was stale for a while (`9c355567-…`) — the tunnel had been recreated without the
> docs following. Trust `~/.cloudflared\dev-config.yml` and `cloudflared tunnel list` over this
> line; DNS CNAMEs built against a dead tunnel ID fail in a way that looks like a routing bug.

### Secrets required

| Secret | Description | How to encode |
|---|---|---|
| `SSHWIFTY_CONF_B64` | `sshwifty.conf.json` (contains embedded SSH private keys) | `[Convert]::ToBase64String([IO.File]::ReadAllBytes("$env:USERPROFILE\Documents\Cloudflare\sshwifty\sshwifty.conf.json")) \| clip` |

Cloudflare tunnel credentials are **not stored in secrets** — `cloudflared/setup-console-windows.ps1` creates a fresh tunnel automatically using `cert.pem` from `cloudflared tunnel login`.

### SSH presets (authorized_keys forced commands)

Each preset uses a unique ED25519 key embedded in `sshwifty.conf.json`. The forced command determines the session type:

| Preset | tmux session | Directory |
|---|---|---|
| WSL Persistent | `console` | `~` |
| WSL Fresh | *(plain bash)* | `~` |
| Libra Persistent | `libra` | `/mnt/z/Github/libra` |
| Libra Fresh | *(plain bash)* | `/mnt/z/Github/libra` |
| Eclipse-con Persistent | `eclipse-con` | `/mnt/z/Github/eclipse-con` |
| Eclipse-con Fresh | *(plain bash)* | `/mnt/z/Github/eclipse-con` |
| Puck Persistent | `puck` | `/mnt/z/Github/puck` |
| Puck Fresh | *(plain bash)* | `/mnt/z/Github/puck` |
| PCSetup Persistent | `pcsetup` | `/mnt/z/Users/Heiner/Documents/PCSetup` |
| PCSetup Fresh | *(plain bash)* | `/mnt/z/Users/Heiner/Documents/PCSetup` |
| FFXIV Profiles Persistent | `ffxiv-profiles` | `/mnt/z/Users/Heiner/Documents/Juegos/FFXIV/Profiles` |
| FFXIV Profiles Fresh | *(plain bash)* | `/mnt/z/Users/Heiner/Documents/Juegos/FFXIV/Profiles` |

Persistent = `tmux new-session -A` (attach or create). Fresh = `exec bash -l` (new shell every time).

## Cloudflare SSH & Remote Access

Two tunnels that run as Windows scheduled tasks, separate from the web console.

### Tunnels

| Tunnel | Hostname | Purpose |
|--------|----------|---------|
| `ffxivbe-tunnel` | www.ffxiv.be, chat.ffxiv.be | Web services proxy (reverse proxy on :7542) |
| `ssh-tunnel` | pc.ffxiv.be | SSH remote access from Mac |

Tunnel IDs (persist in Cloudflare, survive PC formats):
- `ffxivbe-tunnel`: `c552cb9c-62bd-4c8b-9ec6-16627b1b8af3`
- `ssh-tunnel`: `8dffdb51-77cc-43ca-8dc8-8a0c720607a5`

#### ffxivbe-tunnel hostnames

All main app routes go through a local reverse proxy on port 7542. The PC setup does not manage local Supabase services.

| Hostname | Backend |
|---|---|
| `www.ffxiv.be` | `localhost:7542` |
| `chat.ffxiv.be` | `localhost:7543` → `chat-proxy.js` → `localhost:3000` (ChatAnywhere plugin, inside the game) |

Config lives at `cloudflared/.cloudflared/config.yml` in this repo and is deployed to `C:\Users\Heiner\.cloudflared\config.yml` by `install-tunnel.ps1`.

> **The ingress in that file is ignored: `ffxivbe-tunnel` is remotely managed.** Its ingress
> lives in the Cloudflare dashboard (Zero Trust → Networks → Tunnels), and cloudflared applies
> *that* — the log says `Updated to new configuration ... version=N` at every start, and the API
> reports `source: cloudflare`. Found out the hard way on 2026-09-15: the local file said 7543,
> the restarted tunnel still sent `chat.ffxiv.be` to 3000. Change the ingress with
> `PUT /accounts/<acct>/cfd_tunnel/c552cb9c-…/configurations` (token
> `CLOUDFLARE_ACCOUNT_API_TOKEN`, account `d34896e6a0f8b2fba5e03dec659eac50`) or in the
> dashboard; cloudflared hot-reloads it within seconds, no restart. The local file still matters
> for `tunnel`, `credentials-file` and `protocol`, and it is kept in step with the remote ingress so
> the contract test in `tests\recovery.tests.ps1` has something to check — it is documentation,
> not configuration. `dev-console` (`dev-config.yml`) is the opposite: locally managed.

> **`chat.ffxiv.be` is not a web app. It is the ChatAnywhere Dalamud plugin's web UI, served
> from inside `ffxiv_dx11.exe` (the "Me" XIVLauncher profile) on port 3000**, so it is only up
> while that game client is running. Its embedded server (WatsonWebserver.Lite over CavemanTcp)
> ends **every** connection with a TCP **RST** instead of a FIN, confirmed with pktmon on
> 2026-09-15 — and Windows discards unread receive-buffer data on RST. cloudflared reads the
> origin at the pace the Cloudflare edge accepts, so the 462 KB JS bundle arrived truncated
> **6 times in 10** (curl exit 92), while a reader that drains at loopback speed got it intact.
> `cloudflared/chat-proxy.js` (127.0.0.1:7543) is that reader: it buffers each origin response,
> checks it is complete, retries idempotent requests up to 3 times (never POST — a chat message
> must not be sent twice), and pipes `/sse` through untouched. Measured against the real origin:
> Node on Windows gets 36/40 intact per attempt, so three attempts leave ~0.1 % per bundle load;
> Node inside WSL gets 40/40 because Linux keeps queued data on RST — if 0.1 % ever matters,
> moving the proxy into WSL behind a `tcp-relay.js` is the next step. It is launched by
> `start-console.ps1`, healed by `console-health.ps1` (which probes `/.chat-proxy/health`, not
> `/`, so a closed game does not read as a wedged proxy), drift-checked by `verify-console.ps1`,
> and tested by `node --test cloudflared\chat-proxy.test.mjs`.
>
> **AdGuard was the first, larger cause of the 502s the same day.** AdGuard 8 filters every
> non-browser app's plain-HTTP traffic, loopback included, and inserted its own proxy between
> cloudflared and port 3000 (the response body carried `local.adguard.org` scripts tagged
> `app=cloudflared.exe`). That proxy throttled the bundle to ~65 KB per 100 s and reset half the
> connections. **Both `cloudflared.exe` and `node.exe` are excluded** in AdGuard → App management
> ("Route traffic through AdGuard" off); an AdGuard update that resets that list brings the 502s
> back, and the tell is AdGuard markup in a `curl http://127.0.0.1:3000/` body. AdGuard 8's UI is
> Sciter (invisible to UI Automation) and its settings DB is encrypted, so the exclusion is a
> manual toggle, not a script.

### Post-Format Recovery

**One entry point: `cloudflared\setup-cloudflare.bat`.** Run it after a fresh Windows install
(after `0-init-prereqs.bat`, so WSL and Ubuntu exist), and run it again to repair anything - every
step checks before it acts. In order:

| Step | Runs | Verified by |
|---|---|---|
| 1 Secrets | `sync-secrets.ps1`, only if `CLOUDFLARE_ACCOUNT_API_TOKEN` / `FFXIVBE_PEM_B64` / `SSHWIFTY_CONF_B64` are missing | the three keys present |
| 2 cloudflared | **checked, never installed**: `2-setup-windows.bat` owns it (winget `Cloudflare.cloudflared`, the official signed MSI) | `C:\Program Files (x86)\cloudflared\cloudflared.exe --version` runs; missing = failure pointing to script 2 |
| 3 web tunnel | `install-tunnel.ps1` | task `ffxivbe-tunnel` Running |
| 4 SSH tunnel | `install-ssh-tunnel.ps1 -MacPublicKey <key>`, the key read at run time from `MAC_SSH_PUBLIC_KEY` in `.secrets`, else the one already in `administrators_authorized_keys` (never written in the script: its comment names the owner) | task `ssh-tunnel` Running, `sshd` Running |
| 5 WSL | **checked, never installed** (step 0 owns WSL + Ubuntu) | `wsl -d Ubuntu-24.04 -- echo ok`; not usable with step 0's reboot flag = resume after the reboot, without it = failure pointing to step 0 |
| 6 console, WSL | `setup-console-wsl.sh` as root | exit code |
| 7 console, Windows | `setup-console-windows.ps1 -SkipVerification`, then `console-health.ps1 -Install` | tasks `web-console`, `UpdateWSLPortProxy`, `WSLKeepAlive`, `ConsoleHealth` exist |
| 8 verify | `verify-console.ps1` | exit 0; report `%USERPROFILE%\.cloudflared\reports\latest.md` |

Failures are collected and listed at the end (exit 1); nothing pauses. Log:
`%LOCALAPPDATA%\PCSetup\setup-cloudflare.log`. If the distro does not start **and step 0 left its
reboot flag** (`%ProgramData%\PCSetup\reboot-required.flag`) it writes an HKCU `RunOnce` entry for
itself and exits 2 with "REBOOT NOW": the next sign-in finishes the console, so it is still one
thing to run. Without the flag a distro that does not start is step 0's to fix, and a failure here.
Since 2026-12-01 neither cloudflared nor WSL is installed by these scripts (one owner per thing);
`install-tunnel.ps1` and `install-ssh-tunnel.ps1` check cloudflared the same way.

> **It replaced `install-all.bat`/`.ps1` and `post-format-recovery.ps1` (2026-09-30), on the user's
> ask for one install instead of several.** Those two had drifted into a worse copy of the pieces:
> `post-format-recovery.ps1` re-implemented the web and SSH tunnel installs itself, registering
> tasks that launched cloudflared through a `.vbs` **without** `tunnel-supervisor.ps1` - exactly
> the setup that dies in the reboot network race documented above - and paused on `ReadKey`.
> `install-tunnel.ps1` and `install-ssh-tunnel.ps1` already did it right, so the orchestrator
> calls them instead of copying them. `setup.tests.ps1` fails if either old file comes back.
> The building blocks can still be run alone, but the docs no longer offer them as installs.
>
> **Every building block runs in its own `powershell.exe`**, so a block's own `exit` cannot end the
> orchestrator, and its exit code is re-checked against the real state (task running, service
> running) rather than trusted. `$ErrorActionPreference` is `Continue` in the orchestrator for the
> 5.1 reason in the Script Conventions: under `Stop`, a stderr line from `wsl`/`cloudflared`/`curl`
> is a terminating error.
>
> **What six real runs on 2026-09-30 found** (the first live use; each is fixed and most are tested):
> - **Never read a building block's output through a pipe.** `setup-console-windows.ps1` starts
>   long-lived services (sshwifty, node proxies, cloudflared) that inherit its stdout; with
>   `| Out-Host` - or `$rc = & ...` inside a function, which captures too - the orchestrator waited
>   for EOF, i.e. until those services exit, and hung for good after step 7. Each block now writes
>   to its own file under `%LOCALAPPDATA%\PCSetup\setup-cloudflare-parts\` (unique per run, since a
>   service keeps it open) which is tailed live into the window and the transcript.
> - **QuickEdit froze run 3** at step 3: a click in the window, title `Select Administrator: ...`,
>   every write blocked. The orchestrator now switches QuickEdit off for its console at start.
> - **The Cloudflare API times out now and then** (`Client.Timeout exceeded while awaiting
>   headers`) - a different hostname each run, the rest fine. `Invoke-CloudflaredDnsRoute`
>   retries each route up to 4 times, and steps 3/4 retry their installer once.
> - **Re-running piled up tunnel connectors.** `Unregister-ScheduledTask` does not stop the running
>   instance, so every `install-tunnel.ps1` / `install-ssh-tunnel.ps1` run added a supervisor and a
>   cloudflared (4 + 3 after five runs). `Stop-SupervisedTunnel` (in `shared-cloudflare-auth.ps1`)
>   stops the task, then the supervisors, then their cloudflared - supervisors first, or they
>   relaunch it. After the fix: exactly one supervisor and one cloudflared per tunnel.
> - **`setup-console-windows.ps1 -SkipVerification` still ran `verify-console.ps1`**, so every
>   setup verified twice (the public leg flips Access off and on each time). It now leaves
>   verification to the caller.
> - **pnpm on PATH is not pnpm that runs:** nvm 2.x's `pnpm.exe` shim answered `CommandNotFound`
>   until pnpm was installed into the active Node version, which failed the public check.
>   `verify-public-routes.ps1` runs `pnpm --version`; since 2026-12-01 it no longer installs pnpm
>   itself (script 3 owns it) and fails with a pointer to scripts 0 and 3 instead.
> - **`www.ffxiv.be` 502 is reported as a warning, not a failure**, when it and its local origin are
>   the only failed checks: the 7542 web app is not installed by this repo. Anything else failing
>   still fails the run.

> **`install-ssh-tunnel.ps1` aborted at step 2 of 6 on any machine without OpenSSH, and said the
> opposite of what happened.** It ran `Add-WindowsCapability` and then tested `$LASTEXITCODE`. That
> is a **cmdlet, not a native executable**, so it never sets `$LASTEXITCODE` — the check read
> whatever the last native command (`cloudflared version`, in step 1) had left behind and printed
> `X Failed to install OpenSSH Server` while the capability had installed perfectly. Steps 3–6
> never ran, so the tunnel, its credentials and the `ssh-tunnel` scheduled task were never created.
> This is the check-act-**verify** rule again: it now re-queries `Get-WindowsCapability` and
> asserts `State -eq 'Installed'`. The `Start-Service sshd` below it had the same flaw, announcing
> "OK SSH service running" unconditionally — including while sshd was still `Stopped`.

> **A 530 and a 502 on `www`/`chat` mean different things.** 530 is the tunnel being down;
> 502 is the tunnel up and the **local app** not running. This repo does not manage the web stack,
> so restoring `ffxivbe-tunnel` moves those hostnames from 530 to 502 and no further — bring up
> 7542 yourself for a 200 on `www`. For `chat`, a 502 with the game closed is expected; with
> the game open, check `chat-proxy.js` on 7543 (`console-health.ps1 -ReportOnly`) before
> the plugin.

> **Note on cloudflared installation:** `2-setup-windows.bat` installs the official signed MSI (winget `Cloudflare.cloudflared`, `C:\Program Files (x86)\cloudflared\`); the `cloudflared\` scripts only check for it. Do NOT install it any other way (Chocolatey, Scoop) — Smart App Control blocks unsigned executables, and the tunnels run the MSI path.

> **Browser-based MCPs don't work in remote sessions** (Playwright, Chrome DevTools require a local display). All other Claude Code functionality works fine.

> **Removed:** the MSYS2/tmux persistent Claude session feature (`claude-session` / `snd-session`
> scheduled tasks, `install-claude-session.ps1`, `claude-aliases.sh`, `start-claude-session.sh`,
> `toggle-claude-session.bat`). MSYS2 is not used on this machine. Persistent terminals now come
> from the web console instead — `ttyd.ffxiv.be` (tmux session `phone`) and the `console.ffxiv.be`
> quick-connect presets, both of which run tmux **inside WSL**, not MSYS2.

### Windows Scheduled Tasks

| Task Name | Trigger | Purpose |
|-----------|---------|---------|
| `ffxivbe-tunnel` | At logon | Web tunnel to www.ffxiv.be |
| `ssh-tunnel` | At logon | SSH tunnel to pc.ffxiv.be |

### Mac SSH Config

```bash
brew install cloudflared

# Add to ~/.ssh/config
Host windows-remote
    HostName pc.ffxiv.be
    User Heiner
    ProxyCommand cloudflared access tcp --hostname %h --listener -
```

Mac SSH public key (already in authorized_keys):
```
ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIM8m6E4YRx8s+55ZLd198jlsppY/w8MIcKtnymXLSYho heinerangarita@Heiners-MacBook-Air.local
```

### Cloudflare Dashboard (Already Configured — Persists)

Already set up, survives PC formats:
1. DNS CNAMEs pointing to tunnel IDs
2. Zero Trust route for SSH tunnel (`pc.ffxiv.be` → ssh://localhost:22)
3. WAF bypass rule for `pc.ffxiv.be`

### cloudflared/ Scripts

| File | Purpose |
|---|---|
| `cloudflared/setup-cloudflare.bat` / `.ps1` | **The** Cloudflare install - the only entry point. Runs everything below in order and verifies it |
| `cloudflared/install-tunnel.ps1` | Web tunnel installer (standalone). Registers the `ffxivbe-tunnel` task to run `tunnel-supervisor.ps1` (waits for edge + self-heals; survives the reboot network race). |
| `cloudflared/install-ssh-tunnel.ps1` | SSH tunnel + OpenSSH installer. Registers the `ssh-tunnel` task to run `tunnel-supervisor.ps1` (waits for edge + self-heals). Pass `-MacPublicKey 'ssh-ed25519 ...'` or step 6 skips and Mac SSH is denied. |
| `cloudflared/tunnel-supervisor.ps1` | Self-healing cloudflared wrapper shared by all 3 tunnels — see the Web Console section. |
| `cloudflared/install-scheduled-tasks.ps1` | Reinstall scheduled tasks only |
| `cloudflared/toggle-tunnel.bat` | Start/stop web tunnel |
| `cloudflared/toggle-ssh-tunnel.bat` | Start/stop SSH tunnel |
| `cloudflared/manage-tunnel.ps1` | Status checker for web tunnel |
| `cloudflared/uninstall-tunnel.ps1` | Stops task, kills processes, leaves config/DNS intact |
| `cloudflared/create-shortcuts.ps1` | Creates desktop shortcuts |
| `cloudflared/.cloudflared/config.yml` | ffxivbe-tunnel routing config |
| `cloudflared/chat-proxy.js` | Buffering proxy 127.0.0.1:7543 → ChatAnywhere plugin 3000 for `chat.ffxiv.be` (the plugin RSTs every connection; see the `ffxivbe-tunnel hostnames` note). Tests: `cloudflared/chat-proxy.test.mjs` |
| `cloudflared/transfer-ffxiv-be.ps1` | Transfers `ffxiv.be` to DNSimple and delegates DNS to Cloudflare. Dry-runs by default; needs `-AuthCode <code> -Execute` to actually buy. Requires `DNSIMPLE_API_TOKEN`. See "Domain: ffxiv.be" below. |

### Domain: ffxiv.be

`ffxiv.be` is the intended primary domain, replacing `ffxivbe.org`. Two constraints shape how
it is wired, and both were dead ends before landing on the current setup:

- **Cloudflare Registrar does not support `.be`.** Some ccTLDs are supported (`.co`, `.uk`,
  `.us`, `.ca`, `.nz`, `.mx`) but not Belgium — so the registration must permanently live at a
  third-party registrar. Only DNS moves to Cloudflare.
- **Rebrandly-purchased domains cannot have their nameservers changed.** They are hard-wired to
  link shortening, per Rebrandly's own docs. Transferring out is the only escape, which is why
  the DNS Belgium transfer code matters rather than being something to invalidate.

Resulting split: **DNSimple holds the registration** (~$14.80/yr, chosen because its Registrar
API can drive the transfer, delegation, and auto-renew programmatically), **Cloudflare hosts the
zone** and everything operational — DNS, Workers, tunnels, Access, SSL, WAF.

Cloudflare zone: `94976213dc6ffb09e95facdea6176622` · nameservers `kellen.ns.cloudflare.com`,
`paislee.ns.cloudflare.com`.

Transfer completed 2026-07-31. `.be` transfers are **instant** once the auth code validates —
no multi-day wait — and the term resets to one year from completion rather than adding to the
previous expiry.

> **DNSimple API gotcha:** `.be` requires the auth code **twice** — once as `auth_code` and again
> as an extended attribute named `auth`. Without the second, the transfer endpoint returns
> `{"message":"Invalid extended attributes","errors":{"auth":["it's required"]}}`. DNSimple's own
> `GET /v2/tlds/be/extended_attributes` returns `[]` and their docs don't mention it.
> `transfer-ffxiv-be.ps1` sends both.

#### Link shortener (replaced Rebrandly)

Rebrandly is retired. Its 10 short links were exported to
`cloudflared/rebrandly-links-export.{json,csv}` and now run on a Cloudflare Worker.

| File | Purpose |
|---|---|
| `cloudflared/ffxiv-be-shortener.js` | The Worker. Slugs live in the `LINKS` map — few enough that KV would be more moving parts than it's worth. |
| `cloudflared/deploy-shortener.ps1` | Uploads the Worker, then smoke-tests every slug against live `https://ffxiv.be` (`-BaseUrl` to override, `-SkipVerify` to skip). |
| `cloudflared/rebrandly-links-export.{json,csv}` | The original Rebrandly export, kept as the migration record. |

**To add or change a link:** edit the `LINKS` map in `ffxiv-be-shortener.js`, then run
`cloudflared\deploy-shortener.ps1`. It verifies all slugs and exits non-zero if any fail.

Redirects are **302**, matching Rebrandly — a 301 gets cached hard by browsers and would make a
destination change effectively unfixable. Lookups fall back to case-insensitive (`/enl1` finds
`ENL1`), and query strings pass through to the destination.

> **Deploys take up to ~60s to reach every edge PoP.** A slug 404ing seconds after upload is
> propagation, not a bad map — `deploy-shortener.ps1` retries rather than reporting a false
> failure. Verify with `curl.exe`, not `Invoke-WebRequest`: in PS7 `-MaximumRedirection 0` throws
> on a 3xx instead of returning it, so every working redirect reads as a failure.

> **The `workers.dev` preview URL is deliberately disabled** so `ffxiv.be` is the only public
> entry point. Re-enabling it would give the shortener a second address serving the same
> redirects. This is also why verification targets the live hostname — it exercises DNS and the
> Worker route as well as the script.

### Troubleshooting

```powershell
# Tunnel not connecting — check task status
Get-ScheduledTask -TaskName "ssh-tunnel" | Select State
Get-ScheduledTask -TaskName "ffxivbe-tunnel" | Select State

# SSH "Permission denied" — re-add SSH key
$key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIM8m6E4YRx8s+55ZLd198jlsppY/w8MIcKtnymXLSYho heinerangarita@Heiners-MacBook-Air.local"
Set-Content -Path "C:\ProgramData\ssh\administrators_authorized_keys" -Value $key
icacls "C:\ProgramData\ssh\administrators_authorized_keys" /inheritance:r /grant 'Administrators:F' /grant 'SYSTEM:F'
Restart-Service sshd


# Cloudflared missing or blocked by Smart App Control (an unsigned copy from elsewhere)
# → the official MSI, the way 2-setup-windows.bat installs it:
winget install --id Cloudflare.cloudflared -e --silent --accept-package-agreements --accept-source-agreements
& 'C:\Program Files (x86)\cloudflared\cloudflared.exe' --version
```

## Spotify → Discord Bridge (`spotify-discord/`)

Makes a Discord bot act as a **Spotify Connect speaker**. Pick **Discord** from
the Connect/devices menu in any Spotify app (phone/PC/web) and audio plays into a
Discord voice channel. Playback is controlled from Spotify; the bot is just the
output device. Requires **Spotify Premium**.

```
Spotify app → go-librespot (Connect device, OAuth login) → /tmp/spotify-discord.fifo
  → bot.js → ffmpeg (44.1→48 kHz) → @discordjs/voice → Discord voice channel
```

> **It runs on the RackNerd VPS, not on this PC.** Install, login, updates and the
> `.secrets` entries it needs are in `spotify-discord/cloud/README.md`. Nothing on this
> machine — WSL restarts, `update-all.bat`, `start-console.bat` — can interrupt it. The bridge
> is often in live use; before restarting anything **on the VPS**, check
> `curl -s 127.0.0.1:3678/status` for `"stopped":false`.

> **Read `spotify-discord/CLAUDE.md` before changing anything in that folder.** Known failure
> modes are catalogued with stable `SD-0NN` ids in `spotify-discord/FAILURES.md`, most are repaired
> unattended on the VPS by `spotify-discord/cloud/golibrespot-heal.sh` (every 2 min from
> `golibrespot-watchdog.timer`), and `tests\spotify-discord.tests.ps1` enforces that every fix gets
> a registry entry and every "auto-healed" claim has a detector in the healer.

> **The local WSL variant was removed on 2026-09-15.** It was `setup-spotify-discord.bat`,
> `setup-spotify-discord-wsl.sh`, `install-scheduled-task.ps1`, `login-spotify.ps1/.sh` and
> `setup-wsl-mirrored.ps1`. Verified before deleting: local WSL had no `go-librespot` /
> `spotify-discord-bot` units, no `/opt/spotify-discord`, `/etc/spotify-discord.env` or
> `~/.config/go-librespot`, and no `SpotifyDiscordBridge` task existed. It had never been
> re-installed after the VPS went live, yet its docs kept getting cited as a reason not to touch
> local WSL (that is how the first `update-all.bat` skip reason got it wrong). If it is ever
> wanted again it is in git history before that date. Only one bot may run per token.

> **The critical fix: `@discordjs/voice` ≥ 0.19 (voice gateway v8).** Older 0.18
> uses v4, which Discord now rejects (voice ws opens, gets Hello, then closes →
> "operation was aborted", `net-state 1 → 6`, never reaches UDP). Networking mode
> was a red herring *for voice* — the outdated library was the real blocker.

> **It also plays YouTube (added 2026-10-06).** `/play` takes YouTube links, playlists and
> `yt: <search>` into the same queue. Those tracks go yt-dlp → ffmpeg → the same voice player,
> with go-librespot paused meanwhile (`spotify-discord/youtube.js`). YouTube refuses the VPS's
> datacenter IP without a signed-in cookies.txt. Measured: 1 of 5 videos without cookies, 8 of 8
> with them; no player client or PO-token provider helped. When the bot reports expired cookies,
> re-export with **Get cookies.txt LOCALLY** and run
> `spotify-discord\cloud\set-youtube-cookies.ps1 -SetSecret -DeleteSource` (SD-015).
> `YOUTUBE_COOKIES_B64` is the secret; a daily `yt-dlp-update.timer` keeps yt-dlp current.

Slash commands: `/play` (song, Spotify or YouTube link, `yt:` search), `/join`, `/leave`,
`/reconnect`, `/status`.
Logs (on the VPS): `journalctl -u go-librespot -u spotify-discord-bot -f`.
Full details + gotchas in `spotify-discord/README.md`.

| File | Purpose |
|---|---|
| `spotify-discord/bot.js`, `dj.js`, `accounts.js` | discord.js bot: reads pipe, joins voice, streams |
| `spotify-discord/youtube.js` | YouTube source (yt-dlp resolve + `yt-dlp -o - \| ffmpeg` stream) |
| `spotify-discord/cloud/set-youtube-cookies.ps1` | Install / refresh the YouTube cookies on the VPS and the secret |
| `spotify-discord/config.yml` | go-librespot config (pipe output + OAuth, callback_port 8898) |
| `spotify-discord/package.json` | Node deps (`@discordjs/voice` ≥ 0.19) |
| `spotify-discord/.env.example` | Reference for `/etc/spotify-discord.env` on the VPS |
| `spotify-discord/cloud/setup-cloud.sh` | One-command VPS installer; pulls the files above from GitHub `main` |
| `spotify-discord/cloud/login-spotify-cloud.sh` | One-time Spotify OAuth over an SSH tunnel |
| `spotify-discord/cloud/vps-ssh.ps1` | Connect to / deploy on the VPS (key-based SSH only since 2026-09-27) |
| `spotify-discord/cloud/golibrespot-heal.sh` | VPS watchdog: detects the known failure modes and escalates restart → binary upgrade → rollback |
| `spotify-discord/CLAUDE.md`, `FAILURES.md` | Folder rules and the `SD-0NN` failure registry |
| `tests/spotify-discord.tests.ps1` | Enforces the registry, TSDoc on every top-level function, and healer coverage |

## Source Files (`sources/`)

Backup registry files that can be imported directly if the batch scripts don't work.

### sources/Add_Take_Ownership_to_context_menu.reg
Original Take Ownership registry file. Double-click to import if `9-context-menu-take-ownership.bat` fails.

### sources/Longpath.reg
Enables Windows long paths support. Already handled by `9-context-menu-take-ownership.bat`.
