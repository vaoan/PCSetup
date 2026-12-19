@echo off
if /I "%PCSETUP_CI%"=="1" goto :after_admin_check
:: Test hook: PCSETUP_GENERATE_ONLY=1 writes %TEMP%\temp-setup.ps1 and stops - nothing installed.
if /I "%PCSETUP_GENERATE_ONLY%"=="1" goto :after_admin_check
:: Self-elevate script if not running as admin
powershell -NoProfile -ExecutionPolicy Bypass -Command "$p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent()); if ($p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { exit 0 } else { exit 1 }" >nul 2>&1
if %errorLevel% neq 0 (
    powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process '%~f0' -Verb RunAs"
    exit /b
)
:after_admin_check

SETLOCAL

:: Server Core has no winget (App Installer is not present and cannot be added), no Appx
:: surface worth speaking of, and no WSL - so the winget table, the direct-download GUI
:: installers and the WSL/Claude Code section cannot run in a container at all. The Scoop
:: table would technically install, but it is ~25 desktop apps and several GB per build.
if "%PCSETUP_CI%"=="1" (
    echo SKIP: CI mode - skipping Windows application setup
    exit /b 0
)

:: Windows PowerShell must not inherit PowerShell 7's PSModulePath. If it does, it finds the
:: Core-only Microsoft.PowerShell.Utility/Security first and refuses to load them - Get-FileHash
:: disappears and every Scoop install then dies with "URL ... is not valid".
set "PSModulePath="

SET SCRIPT=%TEMP%\temp-setup.ps1
if exist "%SCRIPT%" del "%SCRIPT%" >nul

:: Redirection goes FIRST on every line so a trailing standalone digit can never be parsed as a
:: file-handle redirect (that silently ate `$maxAttempts = 3` in 3-setup-node.bat).
>"%SCRIPT%" echo if (Test-Path -LiteralPath "%~dp0sources\start-log.ps1") { . "%~dp0sources\start-log.ps1" }
>>"%SCRIPT%" echo [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072
>>"%SCRIPT%" echo $failures = New-Object System.Collections.ArrayList
>>"%SCRIPT%" echo # One-line live status for long native commands (installers, npm). Shared with
>>"%SCRIPT%" echo # sources\init-prereqs.ps1 - see sources\status-line.ps1.
>>"%SCRIPT%" echo . "%~dp0sources\status-line.ps1"
>>"%SCRIPT%" echo # Machine-wide winget installs and the per-user -^> all-users migration (Install-WingetMachineApp).
>>"%SCRIPT%" echo . "%~dp0sources\winget-scope.ps1"
>>"%SCRIPT%" echo function Add-Failure([string]$name) { if (-not $failures.Contains($name)) { $null = $failures.Add($name) } }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # No Set-ExecutionPolicy here: the policy belongs to 4-fix-execution-policy.bat (RemoteSigned,
>>"%SCRIPT%" echo # verified). This script used to set CurrentUser and LocalMachine to Bypass unchecked, so two
>>"%SCRIPT%" echo # scripts disagreed about one setting. Its own child scripts run with -ExecutionPolicy Bypass.
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo function Refresh-SetupEnvironment {
>>"%SCRIPT%" echo     $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
>>"%SCRIPT%" echo     $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
>>"%SCRIPT%" echo     $extra = @("$env:USERPROFILE\scoop\shims", "$env:ProgramData\scoop\shims")
>>"%SCRIPT%" echo     $env:Path = (@($machinePath, $userPath) + $extra ^| Where-Object { -not [string]::IsNullOrWhiteSpace($_) } ^| Select-Object -Unique) -join ';'
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Detection is by "scoop prefix", NOT by matching the text of "scoop list".
>>"%SCRIPT%" echo # A failed install STAYS in "scoop list" forever with an empty Version and
>>"%SCRIPT%" echo # Info='Install failed', so the old regex matched it and reported "already installed,
>>"%SCRIPT%" echo # skipping" on every subsequent run - vlc was stuck uninstalled for exactly this reason.
>>"%SCRIPT%" echo # The 'current' junction (this account's or the global Scoop) is what "scoop prefix" resolves, and a
>>"%SCRIPT%" echo # failed install does not have it. Checked as a folder: "scoop prefix" prints "Could not find app path"
>>"%SCRIPT%" echo # for every app that is not there, and the run log's transcript records it however it is redirected.
>>"%SCRIPT%" echo function Test-ScoopApp([string]$package) {
>>"%SCRIPT%" echo     $roots = @($env:SCOOP, (Join-Path $env:USERPROFILE 'scoop'), $env:SCOOP_GLOBAL, (Join-Path $env:ProgramData 'scoop')) ^| Where-Object { $_ }
>>"%SCRIPT%" echo     foreach ($root in $roots) { if (Test-Path -LiteralPath (Join-Path $root "apps\$package\current")) { return $true } }
>>"%SCRIPT%" echo     return $false
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # The few Scoop apps here are installed GLOBALLY ("scoop install -g": %%ProgramData%%\scoop, shims on the
>>"%SCRIPT%" echo # machine PATH, shortcuts in the all-users Start menu, fonts in C:\Windows\Fonts), so every account has
>>"%SCRIPT%" echo # them; the old per-user copy is retired once the global one verified. See sources\remove-scoop-copy.ps1.
>>"%SCRIPT%" echo function Install-ScoopApp([string]$package, [string]$displayName = $package, [scriptblock]$verify = { param($dir) $true }) {
>>"%SCRIPT%" echo     Refresh-SetupEnvironment
>>"%SCRIPT%" echo     if (-not (Install-ScoopGlobalApp -Package $package -Name $displayName -Verify $verify)) { Add-Failure "$displayName (all users)" }
>>"%SCRIPT%" echo     Refresh-SetupEnvironment
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo function Test-WingetApp([string]$id) {
>>"%SCRIPT%" echo     # Without winget, "winget list" throws CommandNotFound and leaves $LASTEXITCODE at the previous
>>"%SCRIPT%" echo     # native call (usually 0), so every app read as installed - and the retire loop below then
>>"%SCRIPT%" echo     # removed the old Scoop copy of apps whose installed version did not exist (script 6 had the guard).
>>"%SCRIPT%" echo     if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { return $false }
>>"%SCRIPT%" echo     ^& winget list --id $id -e --accept-source-agreements ^> $null 2^>^&1
>>"%SCRIPT%" echo     return ($LASTEXITCODE -eq 0)
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Squirrel-style installers (Discord) hand off to an updater and return before the app is
>>"%SCRIPT%" echo # registered, so a check taken the instant the installer exits says FAILED for an app that is
>>"%SCRIPT%" echo # installed a few seconds later. Every post-install check polls for up to 90 s instead.
>>"%SCRIPT%" echo function Wait-InstalledCheck([scriptblock]$check, [int]$seconds = 90) {
>>"%SCRIPT%" echo     $deadline = (Get-Date).AddSeconds($seconds)
>>"%SCRIPT%" echo     $started = Get-Date
>>"%SCRIPT%" echo     while ($true) {
>>"%SCRIPT%" echo         if (^& $check) {
>>"%SCRIPT%" echo             $waited = [int]((Get-Date) - $started).TotalSeconds
>>"%SCRIPT%" echo             if ($waited -ge 5) { Write-Host "  (registered $waited s after the installer returned)" -ForegroundColor DarkGray }
>>"%SCRIPT%" echo             return $true
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo         if ((Get-Date) -gt $deadline) { return $false }
>>"%SCRIPT%" echo         Start-Sleep -Seconds 5
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Some apps only make sense with specific hardware (the NVIDIA App on an NVIDIA GPU). A row can name
>>"%SCRIPT%" echo # the GPU vendor it requires; without that hardware the install is skipped, and with it a failed
>>"%SCRIPT%" echo # install is a warning rather than a failed script when the row is marked Optional.
>>"%SCRIPT%" echo function Test-GpuVendor([string]$vendor) {
>>"%SCRIPT%" echo     $gpus = @(Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue ^| ForEach-Object { $_.Name })
>>"%SCRIPT%" echo     return [bool]($gpus ^| Where-Object { $_ -match $vendor })
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo function Install-WingetApp([string]$id, [string]$displayName = $id, [string]$source, [string]$requiresGpu, [bool]$optional = $false, [string]$scope, [string]$appx) {
>>"%SCRIPT%" echo     if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { Write-Host "winget missing; cannot install $displayName." -ForegroundColor Red; Add-Failure $displayName; return }
>>"%SCRIPT%" echo     # Scope = 'machine': installed for every account and verified with "winget list --scope machine" (or, for
>>"%SCRIPT%" echo     # an MSIX row, as a provisioned package). A per-user copy is NOT "already installed": it is migrated -
>>"%SCRIPT%" echo     # uninstalled from this account, then installed machine-wide (sources\winget-scope.ps1).
>>"%SCRIPT%" echo     if ($scope -eq 'machine') {
>>"%SCRIPT%" echo         if (-not (Install-WingetMachineApp -Id $id -Name $displayName -Source $source -Appx $appx)) { Add-Failure "$displayName (all users)" }
>>"%SCRIPT%" echo         return
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     if (Test-WingetApp $id) { Write-Host "$displayName already installed, skipping..." -ForegroundColor Yellow; return }
>>"%SCRIPT%" echo     if ($requiresGpu -and -not (Test-GpuVendor $requiresGpu)) { Write-Host "$displayName skipped: no $requiresGpu GPU in this machine." -ForegroundColor Yellow; return }
>>"%SCRIPT%" echo     Write-Host "Installing $displayName via winget..." -ForegroundColor Cyan
>>"%SCRIPT%" echo     # Never trust winget's exit code: it returns nonzero for "no applicable upgrade"
>>"%SCRIPT%" echo     # and other benign states. Verify with winget list instead.
>>"%SCRIPT%" echo     $wingetArgs = @('install', '--id', $id, '-e', '--accept-source-agreements', '--accept-package-agreements', '--silent', '--disable-interactivity')
>>"%SCRIPT%" echo     if ($source) { $wingetArgs += @('--source', $source) }
>>"%SCRIPT%" echo     if ($scope) { $wingetArgs += @('--scope', $scope) }
>>"%SCRIPT%" echo     # winget prints nothing while captured, so the status line (net rate, installer cpu, its last line) is the only movement.
>>"%SCRIPT%" echo     try { $null = Invoke-CommandWithStatus -Label "Installing $displayName (winget)" -FilePath winget.exe -ArgumentList $wingetArgs -WatchProcess msiexec -WatchService msiserver } catch { Write-Host "$displayName install error: $($_.Exception.Message)" -ForegroundColor Yellow }
>>"%SCRIPT%" echo     if (Wait-InstalledCheck { Test-WingetApp $id }) { Write-Host "$displayName installed." -ForegroundColor Green }
>>"%SCRIPT%" echo     elseif ($optional) { Write-Host "$displayName did not install; optional, continuing." -ForegroundColor Yellow }
>>"%SCRIPT%" echo     else { Write-Host "$displayName FAILED to install." -ForegroundColor Red; Add-Failure $displayName }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Direct installers record a failure and let the run continue. They used to "throw",
>>"%SCRIPT%" echo # which aborted the whole script - one bad download meant every app after it (including
>>"%SCRIPT%" echo # Claude Code and the WSL setup) was never installed at all.
>>"%SCRIPT%" echo function Install-DirectExe([string]$name, [string]$url, [string]$silentArgs, [string]$installedPath) {
>>"%SCRIPT%" echo     if (Test-Path $installedPath) { Write-Host "$name already installed, skipping..." -ForegroundColor Yellow; return }
>>"%SCRIPT%" echo     Write-Host "Installing $name..." -ForegroundColor Cyan
>>"%SCRIPT%" echo     try {
>>"%SCRIPT%" echo         $tmp = $env:TEMP + '\' + ($name -replace '\W', '') + 'Setup.exe'
>>"%SCRIPT%" echo         if (Test-Path $tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
>>"%SCRIPT%" echo         curl.exe -L --progress-bar -o $tmp $url
>>"%SCRIPT%" echo         $null = Invoke-CommandWithStatus -Label "Installing $name" -FilePath $tmp -ArgumentList $silentArgs
>>"%SCRIPT%" echo     } catch { Write-Host "$name install error: $($_.Exception.Message)" -ForegroundColor Yellow }
>>"%SCRIPT%" echo     if (Wait-InstalledCheck { Test-Path $installedPath }) { Write-Host "$name installed." -ForegroundColor Green }
>>"%SCRIPT%" echo     else { Write-Host "$name FAILED to install." -ForegroundColor Red; Add-Failure $name }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host "Starting Windows setup..." -ForegroundColor Cyan
>>"%SCRIPT%" echo Refresh-SetupEnvironment
>>"%SCRIPT%" echo if (-not (Get-Command scoop -ErrorAction SilentlyContinue)) {
>>"%SCRIPT%" echo     Write-Host "Scoop is missing. Run 0-init-prereqs.bat first." -ForegroundColor Red
>>"%SCRIPT%" echo     exit 1
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo # The buckets belong to 0-init-prereqs.bat, which adds and verifies them; this script only checks.
>>"%SCRIPT%" echo $bucketNames = @(^& scoop bucket list 2^>$null ^| ForEach-Object { $_.Name })
>>"%SCRIPT%" echo foreach ($bucket in 'extras', 'versions', 'nerd-fonts') { if ($bucketNames -notcontains $bucket) { Write-Host "Scoop bucket $bucket is missing - run 0-init-prereqs.bat first." -ForegroundColor Red; Add-Failure "Scoop bucket $bucket (run 0-init-prereqs.bat)" } }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Add an app by adding a row. Source is only needed for msstore-only packages. Scope = 'machine' where
>>"%SCRIPT%" echo # the package has a real all-users installer, so it is installed once for every account; an existing
>>"%SCRIPT%" echo # per-user copy is migrated (see Install-WingetApp). Appx = the MSIX package's name pattern for rows whose
>>"%SCRIPT%" echo # machine installer is MSIX (provisioned for every account). No Scope where the only "machine" option
>>"%SCRIPT%" echo # is a portable zip (Telegram, 2FAGuard) or none exists (Spotify is Store, per account). Scoop = the old
>>"%SCRIPT%" echo # portable Scoop package this row replaces; removed once the installed one is verified (persist kept).
>>"%SCRIPT%" echo # Spotify comes from the Store: its own installer refuses to run elevated. 7-Zip belongs to step 0.
>>"%SCRIPT%" echo # cloudflared is owned HERE (the cloudflared\ scripts only check for it).
>>"%SCRIPT%" echo $wingetApps = @(
>>"%SCRIPT%" echo     @{ Id = 'Google.Chrome';                   Name = 'Google Chrome';  Scoop = 'googlechrome' },
>>"%SCRIPT%" echo     @{ Id = 'RARLab.WinRAR';                   Name = 'WinRAR';         Scoop = 'winrar' },
>>"%SCRIPT%" echo     @{ Id = 'VideoLAN.VLC';                    Name = 'VLC';            Scoop = 'vlc' },
>>"%SCRIPT%" echo     @{ Id = '9NCBCSZSJRSB';                    Name = 'Spotify';        Scoop = 'spotify'; Source = 'msstore' },
>>"%SCRIPT%" echo     @{ Id = 'HandBrake.HandBrake';             Name = 'HandBrake';      Scoop = 'handbrake' },
>>"%SCRIPT%" echo     @{ Id = 'ShareX.ShareX';                   Name = 'ShareX';         Scoop = 'sharex'; Scope = 'machine' },
>>"%SCRIPT%" echo     @{ Id = 'Notepad++.Notepad++';             Name = 'Notepad++';      Scoop = 'notepadplusplus' },
>>"%SCRIPT%" echo     @{ Id = 'Telegram.TelegramDesktop';        Name = 'Telegram';       Scoop = 'telegram' },
>>"%SCRIPT%" echo     @{ Id = 'qBittorrent.qBittorrent';         Name = 'qBittorrent';    Scoop = 'qbittorrent' },
>>"%SCRIPT%" echo     @{ Id = 'Cloudflare.cloudflared';          Name = 'cloudflared';    Scoop = 'cloudflared' },
>>"%SCRIPT%" echo     @{ Id = 'Mozilla.Firefox';                 Name = 'Firefox';        Scoop = 'firefox' },
>>"%SCRIPT%" echo     @{ Id = 'PuTTY.PuTTY';                     Name = 'PuTTY';          Scoop = 'putty' },
>>"%SCRIPT%" echo     @{ Id = 'WinSCP.WinSCP';                   Name = 'WinSCP';         Scoop = 'winscp'; Scope = 'machine' },
>>"%SCRIPT%" echo     @{ Id = 'BleachBit.BleachBit';             Name = 'BleachBit';      Scoop = 'bleachbit'; Scope = 'machine' },
>>"%SCRIPT%" echo     @{ Id = 'AntibodySoftware.WizTree';        Name = 'WizTree';        Scoop = 'wiztree' },
>>"%SCRIPT%" echo     @{ Id = 'File-New-Project.EarTrumpet';     Name = 'EarTrumpet';     Scoop = 'eartrumpet'; Scope = 'machine'; Appx = '*EarTrumpet*' },
>>"%SCRIPT%" echo     @{ Id = 'Atlassian.Sourcetree';            Name = 'Sourcetree';     Scoop = 'sourcetree'; Scope = 'machine' },
>>"%SCRIPT%" echo     @{ Id = 'Microsoft.VisualStudioCode';      Name = 'VS Code';        Scoop = 'vscode'; Scope = 'machine' },
>>"%SCRIPT%" echo     @{ Id = 'GitHub.GitHubDesktop';            Name = 'GitHub Desktop'; Scoop = 'github'; Scope = 'machine' },
>>"%SCRIPT%" echo     @{ Id = 'ONLYOFFICE.DesktopEditors';       Name = 'OnlyOffice';     Scoop = 'onlyoffice-desktopeditors' },
>>"%SCRIPT%" echo     @{ Id = 'Streamlabs.Streamlabs';           Name = 'Streamlabs Desktop'; Scoop = 'streamlabs-obs' },
>>"%SCRIPT%" echo     @{ Id = 'chrisant996.Clink';               Name = 'Clink';          Scoop = 'clink' },
>>"%SCRIPT%" echo     @{ Id = 'Klocman.BulkCrapUninstaller';     Name = 'Bulk Crap Uninstaller'; Scoop = 'bulk-crap-uninstaller' },
>>"%SCRIPT%" echo     @{ Id = 'CodecGuide.K-LiteCodecPack.Mega'; Name = 'K-Lite Codec Pack Mega' },
>>"%SCRIPT%" echo     @{ Id = 'pCloudAG.pCloudDrive';            Name = 'pCloud Drive' },
>>"%SCRIPT%" echo     @{ Id = 'Devolutions.RemoteDesktopManager'; Name = 'Remote Desktop Manager' },
>>"%SCRIPT%" echo     @{ Id = 'AdGuard.AdGuard';                 Name = 'AdGuard' },
>>"%SCRIPT%" echo     @{ Id = 'Proton.ProtonVPN';                Name = 'ProtonVPN' },
>>"%SCRIPT%" echo     @{ Id = 'Microsoft.DirectX';               Name = 'DirectX Runtime' },
>>"%SCRIPT%" echo     @{ Id = 'Winamp.Winamp';                   Name = 'Winamp' },
>>"%SCRIPT%" echo     @{ Id = 'timokoessler.2FAGuard';           Name = '2FAGuard' },
>>"%SCRIPT%" echo     @{ Id = 'Stremio.Stremio';                 Name = 'Stremio' },
>>"%SCRIPT%" echo     @{ Id = 'Anthropic.Claude';                Name = 'Claude Desktop'; Scope = 'machine'; Appx = '*Claude*' },
>>"%SCRIPT%" echo     @{ Id = 'Amazon.Kiro';                     Name = 'Kiro';           Scope = 'machine' },
>>"%SCRIPT%" echo     @{ Id = 'Rufus.Rufus';                     Name = 'Rufus';          Scope = 'machine' },
>>"%SCRIPT%" echo     @{ Id = 'Microsoft.PowerShell';            Name = 'PowerShell 7';   Scope = 'machine'; Appx = 'Microsoft.PowerShell' },
>>"%SCRIPT%" echo     @{ Id = 'Google.ChromeRemoteDesktopHost';  Name = 'Chrome Remote Desktop'; Scope = 'machine' },
>>"%SCRIPT%" echo     @{ Id = 'Microsoft.DotNet.SDK.10';         Name = '.NET 10 SDK' },
>>"%SCRIPT%" echo     @{ Id = 'wez.wezterm';                     Name = 'WezTerm' },
>>"%SCRIPT%" echo     @{ Id = 'Docker.DockerDesktop';            Name = 'Docker Desktop' },
>>"%SCRIPT%" echo     @{ Id = 'PatchMyPC.PatchMyPC';             Name = 'Patch My PC' },
>>"%SCRIPT%" echo     @{ Id = 'XP8CLZL93F5Z4P';                  Name = 'NVIDIA App'; Source = 'msstore'; RequiresGpu = 'NVIDIA'; Optional = $true }
>>"%SCRIPT%" echo )
>>"%SCRIPT%" echo foreach ($entry in $wingetApps) { Install-WingetApp $entry.Id $entry.Name $entry.Source $entry.RequiresGpu ([bool]$entry.Optional) $entry.Scope $entry.Appx }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # WinRAR 7 puts its commands only in Windows 11's NEW context menu (a sparse package,
>>"%SCRIPT%" echo # WinRAR.ShellExtension) and leaves its classic handler unregistered (HKCU\Software\WinRAR\Setup
>>"%SCRIPT%" echo # LegacyMenu=0). 7-context-menu-terminal-install.bat forces the CLASSIC menu, so right-click showed
>>"%SCRIPT%" echo # no WinRAR at all. Register the classic handler machine-wide (every account), set LegacyMenu=1 so
>>"%SCRIPT%" echo # WinRAR's own settings agree, and read back. The handler CLSID itself is registered by the installer.
>>"%SCRIPT%" echo $rarClsid = '{B41DB860-64E4-11D2-9906-E49FADC173CA}'
>>"%SCRIPT%" echo if (Test-Path (Join-Path $env:ProgramFiles 'WinRAR\RarExt.dll')) {
>>"%SCRIPT%" echo     $rarKeys = @('SOFTWARE\Classes\*\shellex\ContextMenuHandlers\WinRAR', 'SOFTWARE\Classes\Folder\shellex\ContextMenuHandlers\WinRAR', 'SOFTWARE\Classes\Directory\shellex\DragDropHandlers\WinRAR', 'SOFTWARE\Classes\Drive\shellex\DragDropHandlers\WinRAR', 'SOFTWARE\Classes\Folder\shellex\DragDropHandlers\WinRAR')
>>"%SCRIPT%" echo     $rarOk = $true
>>"%SCRIPT%" echo     foreach ($p in $rarKeys) {
>>"%SCRIPT%" echo         $k = [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey($p)
>>"%SCRIPT%" echo         if ([string]$k.GetValue('') -ne $rarClsid) { $k.SetValue('', $rarClsid) }
>>"%SCRIPT%" echo         if ([string]$k.GetValue('') -ne $rarClsid) { $rarOk = $false }
>>"%SCRIPT%" echo         $k.Close()
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     $k = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Software\WinRAR\Setup')
>>"%SCRIPT%" echo     $k.SetValue('LegacyMenu', 1, [Microsoft.Win32.RegistryValueKind]::DWord)
>>"%SCRIPT%" echo     if ([int]$k.GetValue('LegacyMenu') -ne 1) { $rarOk = $false }
>>"%SCRIPT%" echo     $k.Close()
>>"%SCRIPT%" echo     if ($rarOk) { Write-Host "WinRAR right-click menu registered (classic menu, all accounts)." -ForegroundColor Green }
>>"%SCRIPT%" echo     else { Write-Host "WinRAR right-click menu FAILED to register." -ForegroundColor Red; Add-Failure 'WinRAR context menu' }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Retire the portable Scoop copies, only for apps whose installed version verified. Check, act, verify.
>>"%SCRIPT%" echo . "%~dp0sources\remove-scoop-copy.ps1"
>>"%SCRIPT%" echo foreach ($entry in $wingetApps) {
>>"%SCRIPT%" echo     if (-not $entry.Scoop -or -not (Test-ScoopApp $entry.Scoop)) { continue }
>>"%SCRIPT%" echo     if (-not (Test-WingetApp $entry.Id)) { Write-Host "Keeping the Scoop copy of $($entry.Name): the installed version is missing." -ForegroundColor Yellow; continue }
>>"%SCRIPT%" echo     if (-not (Remove-ScoopCopy -Package $entry.Scoop -Name $entry.Name)) { Add-Failure "$($entry.Name) (old Scoop copy)" }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # What has no real installer stays on Scoop, installed GLOBALLY for every account: OnTopReplica only ships a
>>"%SCRIPT%" echo # zip (no release since 2018), and the Nerd Font's manifest runs a real font install (with -g: the files go
>>"%SCRIPT%" echo # to C:\Windows\Fonts and are registered under HKLM). Each is verified by its real result, then the old
>>"%SCRIPT%" echo # per-user copy is retired. A font in use cannot be removed: close the apps using it and re-run.
>>"%SCRIPT%" echo # winamp was removed from every Scoop bucket upstream. discord is handled below (repair-discord.ps1).
>>"%SCRIPT%" echo function Test-NerdFontForAllUsers([string]$dir) {
>>"%SCRIPT%" echo     $fontFiles = @(Get-ChildItem -LiteralPath $dir -Filter '*NerdFont-*' -File -ErrorAction SilentlyContinue)
>>"%SCRIPT%" echo     if ($fontFiles.Count -eq 0) { return $false }
>>"%SCRIPT%" echo     $fk = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts')
>>"%SCRIPT%" echo     if (-not $fk) { return $false }
>>"%SCRIPT%" echo     $ok = $true
>>"%SCRIPT%" echo     foreach ($ff in $fontFiles) {
>>"%SCRIPT%" echo         $fv = [string]$fk.GetValue($ff.BaseName + ' (TrueType)')
>>"%SCRIPT%" echo         if (-not $fv -or -not (Test-Path -LiteralPath (Join-Path $env:windir ('Fonts\' + $fv)))) { $ok = $false; break }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     $fk.Close()
>>"%SCRIPT%" echo     return $ok
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo Install-ScoopApp 'JetBrainsMono-NF' 'JetBrainsMono Nerd Font' { param($dir) Test-NerdFontForAllUsers $dir }
>>"%SCRIPT%" echo Install-ScoopApp 'ontopreplica' 'OnTopReplica' { param($dir) Test-Path -LiteralPath (Join-Path $dir 'OnTopReplica.exe') }
>>"%SCRIPT%" echo # A global Scoop install puts its shortcut in the all-users Start menu (Scoop Apps); checked, made if missing.
>>"%SCRIPT%" echo $otrDir = Get-ScoopAppDir -Package 'ontopreplica' -Global
>>"%SCRIPT%" echo if ($otrDir) {
>>"%SCRIPT%" echo     $otrLnk = Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\Scoop Apps\OnTopReplica.lnk'
>>"%SCRIPT%" echo     $otrExe = Join-Path $otrDir 'OnTopReplica.exe'
>>"%SCRIPT%" echo     $wsh = New-Object -ComObject WScript.Shell
>>"%SCRIPT%" echo     if (-not (Test-Path -LiteralPath $otrLnk) -or $wsh.CreateShortcut($otrLnk).TargetPath -ne $otrExe) {
>>"%SCRIPT%" echo         $null = New-Item -ItemType Directory -Path (Split-Path -Parent $otrLnk) -Force
>>"%SCRIPT%" echo         $sc = $wsh.CreateShortcut($otrLnk); $sc.TargetPath = $otrExe; $sc.WorkingDirectory = $otrDir; $sc.Save()
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     if ((Test-Path -LiteralPath $otrLnk) -and $wsh.CreateShortcut($otrLnk).TargetPath -eq $otrExe) { Write-Host "OnTopReplica is in the Start menu of every account." -ForegroundColor Green }
>>"%SCRIPT%" echo     else { Write-Host "OnTopReplica all-users Start menu shortcut FAILED." -ForegroundColor Red; Add-Failure 'OnTopReplica Start menu shortcut (all users)' }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Pins, Desktop and Start shortcuts (Chrome web apps too) still aiming at a removed Scoop copy are
>>"%SCRIPT%" echo # repointed in place to the installed app, so the taskbar icon is not left broken. One it cannot
>>"%SCRIPT%" echo # repoint is a failure (it is a broken icon the user sees); the helper names each one above.
>>"%SCRIPT%" echo $shortcutsLeft = [int](@(Repair-ScoopShortcuts)[-1])
>>"%SCRIPT%" echo if ($shortcutsLeft -gt 0) { Add-Failure "$shortcutsLeft shortcut(s) still point at a removed Scoop copy (listed above)" }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Clink: the installer puts it in Program Files without touching PATH, and sets cmd.exe's AutoRun for the
>>"%SCRIPT%" echo # installing account only (HKCU). It is enabled for ALL accounts instead ("clink autorun --allusers
>>"%SCRIPT%" echo # install", HKLM), keeping the arguments the per-user AutoRun had (the installer's "--profile ~\clink":
>>"%SCRIPT%" echo # ~ is each account's own home). cmd.exe runs the machine AutoRun AND the user's, so the per-user Clink
>>"%SCRIPT%" echo # command is then removed ("clink autorun uninstall" removes only Clink's own command from HKCU; anything
>>"%SCRIPT%" echo # else in that value stays) - otherwise Clink would be injected twice. Check, act, read back.
>>"%SCRIPT%" echo function Get-ClinkAutoRun([Microsoft.Win32.RegistryKey]$hive) {
>>"%SCRIPT%" echo     $k = $hive.OpenSubKey('Software\Microsoft\Command Processor')
>>"%SCRIPT%" echo     if ($k) { $v = [string]$k.GetValue('AutoRun'); $k.Close(); if ($v -match 'clink') { return $v } }
>>"%SCRIPT%" echo     return $null
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo $clinkExe = @("${env:ProgramFiles(x86)}\clink\clink_x64.exe", "$env:ProgramFiles\clink\clink_x64.exe") ^| Where-Object { Test-Path $_ } ^| Select-Object -First 1
>>"%SCRIPT%" echo if (-not $clinkExe) { Write-Host "Clink not found (see the winget failures above); autorun not set." -ForegroundColor Yellow }
>>"%SCRIPT%" echo else {
>>"%SCRIPT%" echo     $clinkMachine = Get-ClinkAutoRun ([Microsoft.Win32.Registry]::LocalMachine)
>>"%SCRIPT%" echo     $clinkUser = Get-ClinkAutoRun ([Microsoft.Win32.Registry]::CurrentUser)
>>"%SCRIPT%" echo     if ($clinkMachine) { Write-Host "Clink autorun already enabled for all users." -ForegroundColor Yellow }
>>"%SCRIPT%" echo     else {
>>"%SCRIPT%" echo         Write-Host "Enabling Clink autorun for cmd.exe, all users..." -ForegroundColor Cyan
>>"%SCRIPT%" echo         $clinkArgs = @()
>>"%SCRIPT%" echo         if ($clinkUser -and $clinkUser -match 'inject\s+--autorun\s*(.*)$') { $clinkArgs = @(($Matches[1].Trim() -split '\s+') ^| Where-Object { $_ } ^| ForEach-Object { $_.Trim([char]34) }) }
>>"%SCRIPT%" echo         $autorunArgs = @('autorun', '--allusers', 'install')
>>"%SCRIPT%" echo         if ($clinkArgs.Count -gt 0) { $autorunArgs += '--'; $autorunArgs += $clinkArgs }
>>"%SCRIPT%" echo         ^& $clinkExe @autorunArgs ^| Out-Null
>>"%SCRIPT%" echo         $clinkMachine = Get-ClinkAutoRun ([Microsoft.Win32.Registry]::LocalMachine)
>>"%SCRIPT%" echo         if ($clinkMachine) { Write-Host "Clink autorun enabled for all users: $clinkMachine" -ForegroundColor Green } else { Write-Host "Clink autorun (all users) FAILED." -ForegroundColor Red; Add-Failure 'Clink autorun (all users)' }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     if ($clinkMachine -and $clinkUser) {
>>"%SCRIPT%" echo         ^& $clinkExe autorun uninstall ^| Out-Null
>>"%SCRIPT%" echo         if (Get-ClinkAutoRun ([Microsoft.Win32.Registry]::CurrentUser)) { Write-Host "The per-user Clink autorun could not be removed (Clink would load twice)." -ForegroundColor Red; Add-Failure 'Clink per-user autorun removal' }
>>"%SCRIPT%" echo         else { Write-Host "Per-user Clink autorun removed (the all-users one replaces it)." -ForegroundColor Green }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # EarTrumpet is an MSIX package now. Its startup task only switches on after the app's first run, so
>>"%SCRIPT%" echo # a fresh install would have no tray mixer after reboot. The Run value starts it through its package
>>"%SCRIPT%" echo # app ID (the install folder is versioned and changes on every update). Check, act, read back.
>>"%SCRIPT%" echo $earPkg = Get-AppxPackage -Name '*EarTrumpet*' -ErrorAction SilentlyContinue ^| Select-Object -First 1
>>"%SCRIPT%" echo $runPath = 'Software\Microsoft\Windows\CurrentVersion\Run'
>>"%SCRIPT%" echo if ($earPkg) {
>>"%SCRIPT%" echo     $earAppId = ((Get-AppxPackageManifest $earPkg).Package.Applications.Application ^| Select-Object -First 1).Id
>>"%SCRIPT%" echo     $earValue = 'explorer.exe shell:AppsFolder\' + $earPkg.PackageFamilyName + '!' + $earAppId
>>"%SCRIPT%" echo     $rk = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($runPath)
>>"%SCRIPT%" echo     if ([string]$rk.GetValue('EarTrumpet') -ne $earValue) { $rk.SetValue('EarTrumpet', $earValue) }
>>"%SCRIPT%" echo     if ([string]$rk.GetValue('EarTrumpet') -eq $earValue) { Write-Host "EarTrumpet starts at logon." -ForegroundColor Green }
>>"%SCRIPT%" echo     else { Write-Host "EarTrumpet autostart FAILED." -ForegroundColor Red; Add-Failure 'EarTrumpet autostart' }
>>"%SCRIPT%" echo     $rk.Close()
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo else { Write-Host "EarTrumpet not installed; skipping autostart." -ForegroundColor Yellow }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Docker Desktop's installer puts it in HKCU Run, and its WSL VM then holds ~4 GB from logon. On
>>"%SCRIPT%" echo # 2026-11-20 that plus FFXIV's 13 GB ran the 16 GB PC out of virtual memory: the game stuttered
>>"%SCRIPT%" echo # and closed. Docker stays installed and starts when opened.
>>"%SCRIPT%" echo $runKeyPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
>>"%SCRIPT%" echo Remove-ItemProperty -Path $runKeyPath -Name 'Docker Desktop' -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo if ($null -ne (Get-ItemProperty -Path $runKeyPath -Name 'Docker Desktop' -ErrorAction SilentlyContinue)) { Write-Host "Docker Desktop still starts at logon." -ForegroundColor Red; Add-Failure 'Docker Desktop autostart removal' }
>>"%SCRIPT%" echo # Page file managed by Windows: it grows instead of a game being killed when memory runs out
>>"%SCRIPT%" echo # (the fixed 16-24 GB one hit its commit limit that night). Takes effect after a reboot.
>>"%SCRIPT%" echo # -ErrorAction Stop: Set-CimInstance errors are non-terminating and used to skip the catch.
>>"%SCRIPT%" echo try { $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop; if (-not $cs.AutomaticManagedPagefile) { Set-CimInstance -InputObject $cs -Property @{ AutomaticManagedPagefile = $true } -ErrorAction Stop } } catch { Write-Host "Page file setting: $($_.Exception.Message)" -ForegroundColor Yellow }
>>"%SCRIPT%" echo if ((Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).AutomaticManagedPagefile) { Write-Host "Page file: managed by Windows (applies after a reboot)." -ForegroundColor Green } else { Write-Host "Page file is still not managed by Windows." -ForegroundColor Red; Add-Failure 'system-managed page file' }
>>"%SCRIPT%" echo # The CPU cap (90 percent, laptops only) and the WSL memory cap (.wslconfig) moved to step 0
>>"%SCRIPT%" echo # (0-init-prereqs.bat), which owns power settings and WSL. One owner per thing.
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Discord and Discord Canary: direct downloads run with Discord's own -s switch. winget cannot do
>>"%SCRIPT%" echo # this - its manifests carry no switches (the maintainers removed --silent), so winget shows the
>>"%SCRIPT%" echo # installer UI and launches Discord at the end, with a UAC prompt from an elevated setup. -s was
>>"%SCRIPT%" echo # verified in the VM: installs in ~13 s, creates shortcuts + the uninstall entry, launches nothing,
>>"%SCRIPT%" echo # and the app runs on first start (its updater builds installer.db and fetches the current build
>>"%SCRIPT%" echo # then). Only the distributions endpoint honours the architecture: api/download?platform=win
>>"%SCRIPT%" echo # serves the x86 build even with arch=x64 (the old Canary line installed 32-bit 1.0.328). The old
>>"%SCRIPT%" echo # /S was a switch this installer ignores, so Canary never installed at all. Both IDs are in
>>"%SCRIPT%" echo # update-all.bat's winget skip table because winget would "upgrade" them interactively.
>>"%SCRIPT%" echo # 2026-11-30: no more -s here. Discord and Canary are installed AND verified by
>>"%SCRIPT%" echo # sources\repair-discord.ps1, the one owner of a healthy Discord. The -s install laid the files
>>"%SCRIPT%" echo # down without registering the host in installer.db, so Discord usually came out broken
>>"%SCRIPT%" echo # (InconsistentInstallerState at first launch) and needed optional\repair-discord.bat by hand.
>>"%SCRIPT%" echo # The helper installs a missing channel in normal mode (signature checked, started unelevated
>>"%SCRIPT%" echo # through explorer so it does not run as admin), repairs a broken one, and leaves a healthy
>>"%SCRIPT%" echo # one alone; -SkipLaunchWhenHealthy opens Discord for its 30 s self-quit watch only after a
>>"%SCRIPT%" echo # repair. It runs as a child process with its own log so its exit code is its own.
>>"%SCRIPT%" echo foreach ($discord in @(@{ Channel = 'stable'; Name = 'Discord' }, @{ Channel = 'canary'; Name = 'Discord Canary' })) {
>>"%SCRIPT%" echo     Write-Host "Installing/checking $($discord.Name)..." -ForegroundColor Cyan
>>"%SCRIPT%" echo     $runLog = $env:PCSETUP_LOG
>>"%SCRIPT%" echo     if ($runLog) { $env:PCSETUP_LOG = Join-Path (Split-Path -Parent $runLog) ([IO.Path]::GetFileNameWithoutExtension($runLog) + "-discord-$($discord.Channel).log") }
>>"%SCRIPT%" echo     ^& powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0sources\repair-discord.ps1" -Channel $discord.Channel -SkipLaunchWhenHealthy 2^>^&1 ^| ForEach-Object { Write-Host "  $_" }
>>"%SCRIPT%" echo     $discordExit = $LASTEXITCODE
>>"%SCRIPT%" echo     $env:PCSETUP_LOG = $runLog
>>"%SCRIPT%" echo     if ($discordExit -eq 0) { Write-Host "$($discord.Name) is installed and healthy." -ForegroundColor Green }
>>"%SCRIPT%" echo     else { Write-Host "$($discord.Name) is NOT healthy (repair-discord exit $discordExit; see above)." -ForegroundColor Red; Add-Failure $discord.Name }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo # Stremio's addons (2026-12-12): the winget row above installs Stremio (per-user: its Nullsoft
>>"%SCRIPT%" echo # installer has no all-users mode), sources\stremio-addons.ps1 adds the addons of its table and
>>"%SCRIPT%" echo # verifies them after a restart of the app. It opens Stremio for a few seconds to read its
>>"%SCRIPT%" echo # addons and closes it again. Child process with its own log, like Discord.
>>"%SCRIPT%" echo if (Test-WingetApp 'Stremio.Stremio') {
>>"%SCRIPT%" echo     Write-Host "Installing/checking Stremio's addons..." -ForegroundColor Cyan
>>"%SCRIPT%" echo     $runLog = $env:PCSETUP_LOG
>>"%SCRIPT%" echo     if ($runLog) { $env:PCSETUP_LOG = Join-Path (Split-Path -Parent $runLog) ([IO.Path]::GetFileNameWithoutExtension($runLog) + "-stremio-addons.log") }
>>"%SCRIPT%" echo     ^& powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0sources\stremio-addons.ps1" 2^>^&1 ^| ForEach-Object { Write-Host "  $_" }
>>"%SCRIPT%" echo     $stremioExit = $LASTEXITCODE
>>"%SCRIPT%" echo     $env:PCSETUP_LOG = $runLog
>>"%SCRIPT%" echo     if ($stremioExit -eq 0) { Write-Host "Stremio's addons are installed." -ForegroundColor Green }
>>"%SCRIPT%" echo     else { Write-Host "Stremio's addons are NOT all installed (stremio-addons exit $stremioExit; see above)." -ForegroundColor Red; Add-Failure 'Stremio addons' }
>>"%SCRIPT%" echo } else { Write-Host "Stremio is not installed, so its addons are skipped (the Stremio row above already failed)." -ForegroundColor Yellow }
>>"%SCRIPT%" echo # Chrome Remote Desktop's host is the winget row Google.ChromeRemoteDesktopHost (machine MSI, the same
>>"%SCRIPT%" echo # file Google serves) - it used to be a direct download here, unchecked beyond the folder existing.
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Mudfish is NOT installed here: its installer stops on a driver-installation question that no
>>"%SCRIPT%" echo # silent switch answers, which blocked the whole unattended run. It lives in
>>"%SCRIPT%" echo # optional\setup-optional-software.bat, where installers are allowed to ask.
>>"%SCRIPT%" echo function Test-DokanInstalled {
>>"%SCRIPT%" echo     if (@("C:\Windows\System32\dokan2.dll", "C:\Windows\SysWOW64\dokan2.dll") ^| Where-Object { Test-Path $_ }) { return $true }
>>"%SCRIPT%" echo     return (Test-Path "C:\Program Files\Dokan")
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo function Ensure-DokanInstalled {
>>"%SCRIPT%" echo     if (Test-DokanInstalled) { return $true }
>>"%SCRIPT%" echo     Write-Host "Installing Dokan Library (required by IceDrive)..." -ForegroundColor Cyan
>>"%SCRIPT%" echo     try { $null = Invoke-CommandWithStatus -Label "Installing Dokan (winget)" -FilePath winget.exe -ArgumentList "install", "--id", "dokan-dev.Dokany", "-e", "--accept-source-agreements", "--accept-package-agreements", "--silent", "--disable-interactivity" -WatchProcess msiexec -WatchService msiserver } catch { }
>>"%SCRIPT%" echo     if (Test-DokanInstalled) { return $true }
>>"%SCRIPT%" echo     try {
>>"%SCRIPT%" echo         $release = Invoke-RestMethod "https://api.github.com/repos/dokan-dev/dokany/releases/latest" -Headers @{ 'User-Agent' = 'PCSetup' }
>>"%SCRIPT%" echo         # The asset is Dokan_x64.msi since 2.x; the old pattern (DokanSetup_..._x64.msi) matched nothing.
>>"%SCRIPT%" echo         $asset = $release.assets ^| Where-Object { $_.name -match '^^Dokan(Setup_.*)?_x64\.msi$' } ^| Select-Object -First 1
>>"%SCRIPT%" echo         if ($asset) {
>>"%SCRIPT%" echo             $dokanMsi = "$env:TEMP\DokanSetup.msi"
>>"%SCRIPT%" echo             if (Test-Path -LiteralPath $dokanMsi) { Remove-Item -LiteralPath $dokanMsi -Force -ErrorAction SilentlyContinue }
>>"%SCRIPT%" echo             ^& curl.exe -fL -o $dokanMsi $asset.browser_download_url --silent --show-error
>>"%SCRIPT%" echo             # A kernel driver: its MSI only runs when Authenticode-valid AND signed by Dokan's publisher (LEOSAC,
>>"%SCRIPT%" echo             # checked 2026-12-01 on v2.3.1.1000) - "Valid" alone accepts any signed file.
>>"%SCRIPT%" echo             $dokanSig = if (Test-Path -LiteralPath $dokanMsi) { Get-AuthenticodeSignature -LiteralPath $dokanMsi } else { $null }
>>"%SCRIPT%" echo             if ($dokanSig -and $dokanSig.Status -eq 'Valid' -and $dokanSig.SignerCertificate.Subject -match 'CN=LEOSAC') {
>>"%SCRIPT%" echo                 $null = Invoke-CommandWithStatus -Label "Installing Dokan (msi)" -FilePath msiexec.exe -ArgumentList "/i", $dokanMsi, "/qn", "/norestart" -WatchProcess msiexec -WatchService msiserver
>>"%SCRIPT%" echo             } elseif ($dokanSig) { Write-Host "Dokan MSI not run: signature $($dokanSig.Status), signer $($dokanSig.SignerCertificate.Subject)" -ForegroundColor Red }
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo     } catch { }
>>"%SCRIPT%" echo     if (Test-DokanInstalled) { return $true }
>>"%SCRIPT%" echo     $svcState = (sc.exe query dokan2 2^>$null ^| Out-String)
>>"%SCRIPT%" echo     if ($svcState -match "STOP_PENDING") { throw "Dokan driver is pending removal/update. Restart Windows, then re-run this setup script." }
>>"%SCRIPT%" echo     throw "Unable to install Dokan Library automatically."
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo function Test-IceDriveInstalled {
>>"%SCRIPT%" echo     return ((Test-Path "$env:ProgramFiles\Icedrive\Icedrive.exe") -or (Test-Path "${env:ProgramFiles(x86)}\Icedrive\Icedrive.exe") -or (Test-Path "$env:LOCALAPPDATA\Programs\Icedrive\Icedrive.exe"))
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo function Test-IceDriveInstaller([string]$path) {
>>"%SCRIPT%" echo     if (-not (Test-Path $path)) { return $false }
>>"%SCRIPT%" echo     try {
>>"%SCRIPT%" echo         $item = Get-Item $path -ErrorAction Stop
>>"%SCRIPT%" echo         # v4.0.3 (2026-12-01) is 29 MB; the v3 installers were over 50 MB.
>>"%SCRIPT%" echo         if ($item.Length -lt 20000000) { return $false }
>>"%SCRIPT%" echo         $header = [System.IO.File]::ReadAllBytes($path)[0..1]
>>"%SCRIPT%" echo         if (($header[0] -ne 77) -or ($header[1] -ne 90)) { return $false }
>>"%SCRIPT%" echo         # Valid AND signed by IceDrive's publisher (Ice Privacy LTD, the signer of the installer and of the
>>"%SCRIPT%" echo         # installed Icedrive.exe, checked 2026-12-01). "Valid" alone accepts anything signed by anyone.
>>"%SCRIPT%" echo         $iceSig = Get-AuthenticodeSignature -LiteralPath $path
>>"%SCRIPT%" echo         if ($iceSig.Status -ne 'Valid' -or $iceSig.SignerCertificate.Subject -notmatch 'O=Ice Privacy LTD') { Write-Host "  IceDrive installer rejected: signature $($iceSig.Status), signer $($iceSig.SignerCertificate.Subject)" -ForegroundColor Yellow; return $false }
>>"%SCRIPT%" echo         return $true
>>"%SCRIPT%" echo     } catch { return $false }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo # IceDrive bundles its own (older) Dokan driver and copies it with the shell copy UI, so if a newer
>>"%SCRIPT%" echo # dokan2.sys is already in System32\DRIVERS the installer stops on a "Confirm File Replace" dialog
>>"%SCRIPT%" echo # even with /S - that is what happened when Dokan was installed first. Order is therefore IceDrive
>>"%SCRIPT%" echo # first (nothing to replace on a fresh machine), Dokan repaired afterwards only if still missing.
>>"%SCRIPT%" echo # A machine that already has a Dokan driver from something else is the one case that cannot be
>>"%SCRIPT%" echo # made silent, so it is skipped with a pointer to the optional script rather than prompting.
>>"%SCRIPT%" echo if (Test-IceDriveInstalled) {
>>"%SCRIPT%" echo     Write-Host "IceDrive already installed, skipping..." -ForegroundColor Yellow
>>"%SCRIPT%" echo     if (-not (Test-DokanInstalled)) { try { Ensure-DokanInstalled ^| Out-Null } catch { Write-Host "Dokan repair failed: $($_.Exception.Message)" -ForegroundColor Red; Add-Failure 'Dokan (IceDrive driver)' } }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo elseif (Test-DokanInstalled) {
>>"%SCRIPT%" echo     # Not installed is not installed: a failure, so the summary says so, with the way out.
>>"%SCRIPT%" echo     Write-Host "IceDrive NOT installed: a Dokan driver is already present, and the IceDrive installer stops on a Confirm File Replace dialog for dokan2.sys even with /S. Install it from optional\setup-optional-software.bat." -ForegroundColor Red
>>"%SCRIPT%" echo     Add-Failure 'IceDrive (Dokan already present - use optional\setup-optional-software.bat)'
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo else {
>>"%SCRIPT%" echo     try {
>>"%SCRIPT%" echo         Write-Host "Installing IceDrive..." -ForegroundColor Cyan
>>"%SCRIPT%" echo         $iceInstaller = "$env:TEMP\IcedriveSetup.exe"
>>"%SCRIPT%" echo         $iceReferrer = "https://icedrive.net/apps/desktop-laptop"
>>"%SCRIPT%" echo         $ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64)"
>>"%SCRIPT%" echo         if (Test-Path $iceInstaller) { Remove-Item $iceInstaller -Force -ErrorAction SilentlyContinue }
>>"%SCRIPT%" echo         $candidateUrls = @()
>>"%SCRIPT%" echo         try {
>>"%SCRIPT%" echo             $icePage = ^& curl.exe -fsSL -A $ua $iceReferrer
>>"%SCRIPT%" echo             # v3 was IcedriveSetup-v3.56.exe, v4 is Icedrive_4.0.3_Windows_Setup.exe (2026-12-01): match both.
>>"%SCRIPT%" echo             $absolute = ([regex]::Matches($icePage, 'https://cdn\.icedrive\.net/static/apps/win/Icedrive[\w.-]+\.exe') ^| ForEach-Object { $_.Value }) ^| Select-Object -Unique
>>"%SCRIPT%" echo             if ($absolute) { $candidateUrls += $absolute }
>>"%SCRIPT%" echo             $relative = ([regex]::Matches($icePage, 'value="(win/Icedrive[\w.-]+\.exe)"') ^| ForEach-Object { $_.Groups[1].Value }) ^| Select-Object -Unique
>>"%SCRIPT%" echo             if ($relative) { $candidateUrls += ($relative ^| ForEach-Object { "https://cdn.icedrive.net/static/apps/$_" }) }
>>"%SCRIPT%" echo         } catch { }
>>"%SCRIPT%" echo         $candidateUrls += @("https://cdn.icedrive.net/static/apps/win/Icedrive_4.0.3_Windows_Setup.exe")
>>"%SCRIPT%" echo         $candidateUrls = $candidateUrls ^| Select-Object -Unique
>>"%SCRIPT%" echo         $ok = $false
>>"%SCRIPT%" echo         foreach ($candidate in $candidateUrls) {
>>"%SCRIPT%" echo             Write-Host "Downloading IceDrive installer from $candidate" -ForegroundColor Cyan
>>"%SCRIPT%" echo             try { ^& curl.exe -fL -A $ua -e $iceReferrer -o $iceInstaller $candidate --silent --show-error } catch { }
>>"%SCRIPT%" echo             if (Test-IceDriveInstaller $iceInstaller) { $ok = $true; break }
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo         if (-not $ok) { throw "IceDrive installer download failed validation." }
>>"%SCRIPT%" echo         $null = Invoke-CommandWithStatus -Label "Installing IceDrive" -FilePath $iceInstaller -ArgumentList "/S /NORESTART"
>>"%SCRIPT%" echo         if (-not (Test-DokanInstalled)) {
>>"%SCRIPT%" echo             # The installer is never re-run here: a second pass would hit the file-replace dialog.
>>"%SCRIPT%" echo             Write-Host "Dokan missing after IceDrive install; installing it separately..." -ForegroundColor Yellow
>>"%SCRIPT%" echo             Ensure-DokanInstalled ^| Out-Null
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo         if (-not (Wait-InstalledCheck { Test-IceDriveInstalled })) { throw "IceDrive installation finished but executable was not found." }
>>"%SCRIPT%" echo         if (-not (Test-DokanInstalled)) { throw "Dokan is still missing after automatic remediation." }
>>"%SCRIPT%" echo         Write-Host "IceDrive installed." -ForegroundColor Green
>>"%SCRIPT%" echo     } catch { Write-Host "IceDrive FAILED: $($_.Exception.Message)" -ForegroundColor Red; Add-Failure 'IceDrive' }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host "Deploying .wezterm.lua config..." -ForegroundColor Cyan
>>"%SCRIPT%" echo $weztermLua = Join-Path $env:USERPROFILE '.wezterm.lua'
>>"%SCRIPT%" echo if (-not (Test-Path -LiteralPath $weztermLua)) {
>>"%SCRIPT%" echo     $luaB64 = 'bG9jYWwgd2V6dGVybSA9IHJlcXVpcmUgJ3dlenRlcm0nCmxvY2FsIGNvbmZpZyA9IHdlenRlcm0uY29uZmlnX2J1aWxkZXIoKQoKY29uZmlnLnRlcm0gPSAneHRlcm0tMjU2Y29sb3InCmNvbmZpZy5zY3JvbGxiYWNrX2xpbmVzID0gMTAwMDAKCi0tIEpldEJyYWluc01vbm8gTmVyZCBGb250IChpbnN0YWxsZWQgZm9yIGFsbCB1c2VycyBieSAyLXNldHVwLXdpbmRvd3MuYmF0KSwgZmFsbGluZyBiYWNrIHRvIHRoZQotLSBKZXRCcmFpbnMgTW9ubyBidW5kbGVkIHdpdGggV2V6VGVybSB3aGlsZSB0aGUgTmVyZCBGb250IGlzIG5vdCBpbnN0YWxsZWQuCmNvbmZpZy5mb250ID0gd2V6dGVybS5mb250X3dpdGhfZmFsbGJhY2soeyAnSmV0QnJhaW5zTW9ubyBOZXJkIEZvbnQnLCAnSmV0QnJhaW5zIE1vbm8nIH0pCmNvbmZpZy5mb250X3NpemUgPSAxMi4wCgpjb25maWcuY29sb3Jfc2NoZW1lID0gJ0NhdHBwdWNjaW4gTW9jaGEnCmNvbmZpZy53aW5kb3dfYmFja2dyb3VuZF9vcGFjaXR5ID0gMC45NQpjb25maWcudGV4dF9iYWNrZ3JvdW5kX29wYWNpdHkgPSAxLjAKY29uZmlnLndpbmRvd19kZWNvcmF0aW9ucyA9ICdSRVNJWkUnCgpjb25maWcuYXVkaWJsZV9iZWxsID0gJ0Rpc2FibGVkJwpjb25maWcudmlzdWFsX2JlbGwgPSB7CiAgZmFkZV9pbl9kdXJhdGlvbl9tcyA9IDc1LAogIGZhZGVfb3V0X2R1cmF0aW9uX21zID0gNzUsCiAgdGFyZ2V0ID0gJ0N1cnNvckNvbG9yJywKfQoKLS0gRGVmYXVsdCB0byBQb3dlclNoZWxsIDcgaWYgaW5zdGFsbGVkLCBmYWxsIGJhY2sgdG8gV2luZG93cyBQb3dlclNoZWxsIDUuMS4gVGhlIE1TSSBwdXRzIHB3c2ggaW4KLS0gUHJvZ3JhbSBGaWxlczsgdGhlIE1TSVggKHdpbmdldCdzIE1pY3Jvc29mdC5Qb3dlclNoZWxsKSBvbmx5IGhhcyBpdHMgQXBwIEV4ZWN1dGlvbiBBbGlhcyBpbgotLSAlTE9DQUxBUFBEQVRBJVxNaWNyb3NvZnRcV2luZG93c0FwcHMsIGEgcmVwYXJzZSBwb2ludCBpby5vcGVuIGNhbm5vdCByZWFkLiB3ZXp0ZXJtLmdsb2IgbGlzdHMKLS0gdGhlIGZvbGRlciBpbnN0ZWFkLCB3aGljaCBzZWVzIGJvdGggKCdwd3NoLmV4W2VdJyBmb3JjZXMgdGhlIGxpc3RpbmcpLgpsb2NhbCBmdW5jdGlvbiBmaW5kX3B3c2goKQogIGxvY2FsIGNhbmRpZGF0ZXMgPSB7ICdDOi9Qcm9ncmFtIEZpbGVzL1Bvd2VyU2hlbGwvNy9wd3NoLmV4W2VdJyB9CiAgbG9jYWwgbG9jYWxhcHBkYXRhID0gb3MuZ2V0ZW52KCdMT0NBTEFQUERBVEEnKQogIGlmIGxvY2FsYXBwZGF0YSB0aGVuCiAgICB0YWJsZS5pbnNlcnQoY2FuZGlkYXRlcywgKGxvY2FsYXBwZGF0YTpnc3ViKCdcXCcsICcvJykpIC4uICcvTWljcm9zb2Z0L1dpbmRvd3NBcHBzL3B3c2guZXhbZV0nKQogIGVuZAogIGZvciBfLCBwYXR0ZXJuIGluIGlwYWlycyhjYW5kaWRhdGVzKSBkbwogICAgbG9jYWwgb2ssIGZvdW5kID0gcGNhbGwod2V6dGVybS5nbG9iLCBwYXR0ZXJuKQogICAgaWYgb2sgYW5kIGZvdW5kIGFuZCAjZm91bmQgPiAwIHRoZW4gcmV0dXJuIChmb3VuZFsxXTpnc3ViKCcvJywgJ1xcJykpIGVuZAogIGVuZAogIHJldHVybiBuaWwKZW5kCmxvY2FsIHB3c2hfZm91bmQgPSBmaW5kX3B3c2goKQpsb2NhbCBwd3NoID0gcHdzaF9mb3VuZCBvciAncHdzaC5leGUnCmxvY2FsIGRlZmF1bHRfc2hlbGwKaWYgcHdzaF9mb3VuZCB0aGVuCiAgZGVmYXVsdF9zaGVsbCA9IHsgcHdzaCwgJy1Ob0xvZ28nIH0KZWxzZQogIGRlZmF1bHRfc2hlbGwgPSB7ICdwb3dlcnNoZWxsLmV4ZScsICctTm9Mb2dvJyB9CmVuZApjb25maWcuZGVmYXVsdF9wcm9nID0gZGVmYXVsdF9zaGVsbAoKY29uZmlnLmxhdW5jaF9tZW51ID0gewogIHsgbGFiZWwgPSAnUG93ZXJTaGVsbCA3JywgIGFyZ3MgPSB7IHB3c2gsICctTm9Mb2dvJyB9IH0sCiAgeyBsYWJlbCA9ICdQb3dlclNoZWxsIDUnLCAgYXJncyA9IHsgJ3Bvd2Vyc2hlbGwuZXhlJywgJy1Ob0xvZ28nIH0gfSwKICB7IGxhYmVsID0gJ0NNRCcsICAgICAgICAgICBhcmdzID0geyAnY21kLmV4ZScgfSB9LAogIHsgbGFiZWwgPSAnR2l0IEJhc2gnLCAgICAgIGFyZ3MgPSB7ICdDOlxcUHJvZ3JhbSBGaWxlc1xcR2l0XFxiaW5cXGJhc2guZXhlJywgJy1pJywgJy1sJyB9IH0sCiAgeyBsYWJlbCA9ICdXU0wnLCAgICAgICAgICAgYXJncyA9IHsgJ3dzbC5leGUnIH0gfSwKfQoKY29uZmlnLmtleXMgPSB7CiAgeyBrZXkgPSAndCcsIG1vZHMgPSAnQ1RSTHxTSElGVCcsIGFjdGlvbiA9IHdlenRlcm0uYWN0aW9uLlNwYXduVGFiICdDdXJyZW50UGFuZURvbWFpbicgfSwKICB7IGtleSA9ICd3JywgbW9kcyA9ICdDVFJMfFNISUZUJywgYWN0aW9uID0gd2V6dGVybS5hY3Rpb24uQ2xvc2VDdXJyZW50VGFiIHsgY29uZmlybSA9IGZhbHNlIH0gfSwKICB7IGtleSA9ICdkJywgbW9kcyA9ICdDVFJMfFNISUZUJywgYWN0aW9uID0gd2V6dGVybS5hY3Rpb24uU3BsaXRIb3Jpem9udGFsIHsgZG9tYWluID0gJ0N1cnJlbnRQYW5lRG9tYWluJyB9IH0sCiAgeyBrZXkgPSAnZScsIG1vZHMgPSAnQ1RSTHxTSElGVCcsIGFjdGlvbiA9IHdlenRlcm0uYWN0aW9uLlNwbGl0VmVydGljYWwgICB7IGRvbWFpbiA9ICdDdXJyZW50UGFuZURvbWFpbicgfSB9LAogIHsga2V5ID0gJ0xlZnRBcnJvdycsICBtb2RzID0gJ0NUUkx8U0hJRlQnLCBhY3Rpb24gPSB3ZXp0ZXJtLmFjdGlvbi5BY3RpdmF0ZVBhbmVEaXJlY3Rpb24gJ0xlZnQnIH0sCiAgeyBrZXkgPSAnUmlnaHRBcnJvdycsIG1vZHMgPSAnQ1RSTHxTSElGVCcsIGFjdGlvbiA9IHdlenRlcm0uYWN0aW9uLkFjdGl2YXRlUGFuZURpcmVjdGlvbiAnUmlnaHQnIH0sCiAgeyBrZXkgPSAnVXBBcnJvdycsICAgIG1vZHMgPSAnQ1RSTHxTSElGVCcsIGFjdGlvbiA9IHdlenRlcm0uYWN0aW9uLkFjdGl2YXRlUGFuZURpcmVjdGlvbiAnVXAnIH0sCiAgeyBrZXkgPSAnRG93bkFycm93JywgIG1vZHMgPSAnQ1RSTHxTSElGVCcsIGFjdGlvbiA9IHdlenRlcm0uYWN0aW9uLkFjdGl2YXRlUGFuZURpcmVjdGlvbiAnRG93bicgfSwKfQoKcmV0dXJuIGNvbmZpZw=='
>>"%SCRIPT%" echo     $luaContent = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($luaB64))
>>"%SCRIPT%" echo     try { [System.IO.File]::WriteAllText($weztermLua, $luaContent, [System.Text.Encoding]::UTF8) } catch { Write-Host ".wezterm.lua: $($_.Exception.Message)" -ForegroundColor Yellow }
>>"%SCRIPT%" echo     if ((Test-Path -LiteralPath $weztermLua) -and ((Get-Item -LiteralPath $weztermLua).Length -gt 0)) { Write-Host ".wezterm.lua written to $env:USERPROFILE" -ForegroundColor Green }
>>"%SCRIPT%" echo     else { Write-Host ".wezterm.lua was not written." -ForegroundColor Red; Add-Failure '.wezterm.lua' }
>>"%SCRIPT%" echo } else {
>>"%SCRIPT%" echo     # The file is only written when absent, so a copy written before 2026-12-01 keeps two stale blocks: the
>>"%SCRIPT%" echo     # PowerShell 7 lookup hardcoded C:\Program Files\PowerShell\7\pwsh.exe, which the MSIX PowerShell does not
>>"%SCRIPT%" echo     # have (WezTerm silently opened PS 5.1), and the font was the bundled one only. Exactly those blocks, as
>>"%SCRIPT%" echo     # this script wrote them, are replaced after a backup. A file edited by hand is its owner's: left alone.
>>"%SCRIPT%" echo     $luaRepairs = @(
>>"%SCRIPT%" echo         @{ Name = 'PowerShell 7 lookup'; Old = 'LS0gRGVmYXVsdCB0byBQUzcgaWYgaW5zdGFsbGVkLCBmYWxsIGJhY2sgdG8gUFM1CmxvY2FsIHB3c2ggPSAnQzpcXFByb2dyYW0gRmlsZXNcXFBvd2VyU2hlbGxcXDdcXHB3c2guZXhlJwpsb2NhbCBkZWZhdWx0X3NoZWxsCmxvY2FsIGYgPSBpby5vcGVuKHB3c2gsICdyJykKaWYgZiB0aGVuCiAgZjpjbG9zZSgpCiAgZGVmYXVsdF9zaGVsbCA9IHsgcHdzaCwgJy1Ob0xvZ28nIH0KZWxzZQogIGRlZmF1bHRfc2hlbGwgPSB7ICdwb3dlcnNoZWxsLmV4ZScsICctTm9Mb2dvJyB9CmVuZA=='; New = 'LS0gRGVmYXVsdCB0byBQb3dlclNoZWxsIDcgaWYgaW5zdGFsbGVkLCBmYWxsIGJhY2sgdG8gV2luZG93cyBQb3dlclNoZWxsIDUuMS4gVGhlIE1TSSBwdXRzIHB3c2ggaW4KLS0gUHJvZ3JhbSBGaWxlczsgdGhlIE1TSVggKHdpbmdldCdzIE1pY3Jvc29mdC5Qb3dlclNoZWxsKSBvbmx5IGhhcyBpdHMgQXBwIEV4ZWN1dGlvbiBBbGlhcyBpbgotLSAlTE9DQUxBUFBEQVRBJVxNaWNyb3NvZnRcV2luZG93c0FwcHMsIGEgcmVwYXJzZSBwb2ludCBpby5vcGVuIGNhbm5vdCByZWFkLiB3ZXp0ZXJtLmdsb2IgbGlzdHMKLS0gdGhlIGZvbGRlciBpbnN0ZWFkLCB3aGljaCBzZWVzIGJvdGggKCdwd3NoLmV4W2VdJyBmb3JjZXMgdGhlIGxpc3RpbmcpLgpsb2NhbCBmdW5jdGlvbiBmaW5kX3B3c2goKQogIGxvY2FsIGNhbmRpZGF0ZXMgPSB7ICdDOi9Qcm9ncmFtIEZpbGVzL1Bvd2VyU2hlbGwvNy9wd3NoLmV4W2VdJyB9CiAgbG9jYWwgbG9jYWxhcHBkYXRhID0gb3MuZ2V0ZW52KCdMT0NBTEFQUERBVEEnKQogIGlmIGxvY2FsYXBwZGF0YSB0aGVuCiAgICB0YWJsZS5pbnNlcnQoY2FuZGlkYXRlcywgKGxvY2FsYXBwZGF0YTpnc3ViKCdcXCcsICcvJykpIC4uICcvTWljcm9zb2Z0L1dpbmRvd3NBcHBzL3B3c2guZXhbZV0nKQogIGVuZAogIGZvciBfLCBwYXR0ZXJuIGluIGlwYWlycyhjYW5kaWRhdGVzKSBkbwogICAgbG9jYWwgb2ssIGZvdW5kID0gcGNhbGwod2V6dGVybS5nbG9iLCBwYXR0ZXJuKQogICAgaWYgb2sgYW5kIGZvdW5kIGFuZCAjZm91bmQgPiAwIHRoZW4gcmV0dXJuIChmb3VuZFsxXTpnc3ViKCcvJywgJ1xcJykpIGVuZAogIGVuZAogIHJldHVybiBuaWwKZW5kCmxvY2FsIHB3c2hfZm91bmQgPSBmaW5kX3B3c2goKQpsb2NhbCBwd3NoID0gcHdzaF9mb3VuZCBvciAncHdzaC5leGUnCmxvY2FsIGRlZmF1bHRfc2hlbGwKaWYgcHdzaF9mb3VuZCB0aGVuCiAgZGVmYXVsdF9zaGVsbCA9IHsgcHdzaCwgJy1Ob0xvZ28nIH0KZWxzZQogIGRlZmF1bHRfc2hlbGwgPSB7ICdwb3dlcnNoZWxsLmV4ZScsICctTm9Mb2dvJyB9CmVuZA==' },
>>"%SCRIPT%" echo         @{ Name = 'Nerd Font with fallback'; Old = 'LS0gVXNlIFdlelRlcm0ncyBidW5kbGVkIEpldEJyYWlucyBNb25vIChubyBOZXJkIEZvbnQgaW5zdGFsbCByZXF1aXJlZCkKLS0gU3dpdGNoIHRvICdKZXRCcmFpbnNNb25vIE5lcmQgRm9udCcgYWZ0ZXIgcnVubmluZyBjaG9jbyBpbnN0YWxsIG5lcmQtZm9udHMtamV0YnJhaW5zbW9ubwpjb25maWcuZm9udCA9IHdlenRlcm0uZm9udCgnSmV0QnJhaW5zIE1vbm8nKQ=='; New = 'LS0gSmV0QnJhaW5zTW9ubyBOZXJkIEZvbnQgKGluc3RhbGxlZCBmb3IgYWxsIHVzZXJzIGJ5IDItc2V0dXAtd2luZG93cy5iYXQpLCBmYWxsaW5nIGJhY2sgdG8gdGhlCi0tIEpldEJyYWlucyBNb25vIGJ1bmRsZWQgd2l0aCBXZXpUZXJtIHdoaWxlIHRoZSBOZXJkIEZvbnQgaXMgbm90IGluc3RhbGxlZC4KY29uZmlnLmZvbnQgPSB3ZXp0ZXJtLmZvbnRfd2l0aF9mYWxsYmFjayh7ICdKZXRCcmFpbnNNb25vIE5lcmQgRm9udCcsICdKZXRCcmFpbnMgTW9ubycgfSk=' }
>>"%SCRIPT%" echo     )
>>"%SCRIPT%" echo     $luaText = [IO.File]::ReadAllText($weztermLua)
>>"%SCRIPT%" echo     $luaNew = $luaText
>>"%SCRIPT%" echo     $luaFixed = @()
>>"%SCRIPT%" echo     foreach ($r in $luaRepairs) {
>>"%SCRIPT%" echo         $old = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($r.Old))
>>"%SCRIPT%" echo         $new = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($r.New))
>>"%SCRIPT%" echo         if (-not $luaNew.Contains($old)) { $old = $old.Replace("`n", "`r`n"); $new = $new.Replace("`n", "`r`n") }
>>"%SCRIPT%" echo         if ($luaNew.Contains($old)) { $luaNew = $luaNew.Replace($old, $new); $luaFixed += $r.Name }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     if ($luaFixed.Count -gt 0) {
>>"%SCRIPT%" echo         $luaBytes = [IO.File]::ReadAllBytes($weztermLua)
>>"%SCRIPT%" echo         $luaBom = ($luaBytes.Length -ge 3 -and $luaBytes[0] -eq 0xEF -and $luaBytes[1] -eq 0xBB -and $luaBytes[2] -eq 0xBF)
>>"%SCRIPT%" echo         $luaBackup = $weztermLua + '.before-pcsetup-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
>>"%SCRIPT%" echo         try { Copy-Item -LiteralPath $weztermLua -Destination $luaBackup -Force -ErrorAction Stop; [IO.File]::WriteAllText($weztermLua, $luaNew, (New-Object System.Text.UTF8Encoding($luaBom))) } catch { Write-Host ".wezterm.lua repair: $($_.Exception.Message)" -ForegroundColor Yellow }
>>"%SCRIPT%" echo         if ((Test-Path -LiteralPath $luaBackup) -and ([IO.File]::ReadAllText($weztermLua) -ceq $luaNew)) { Write-Host ".wezterm.lua repaired ($($luaFixed -join ', ')); the previous file is $luaBackup" -ForegroundColor Green }
>>"%SCRIPT%" echo         else { Write-Host ".wezterm.lua repair FAILED (backup: $luaBackup)." -ForegroundColor Red; Add-Failure '.wezterm.lua repair' }
>>"%SCRIPT%" echo     } else { Write-Host ".wezterm.lua already exists, skipping..." -ForegroundColor Yellow }
>>"%SCRIPT%" echo     if ([IO.File]::ReadAllText($weztermLua) -match 'Program Files\\\\PowerShell\\\\7\\\\pwsh\.exe') { Write-Host "NOTE: $weztermLua still hardcodes C:\Program Files\PowerShell\7\pwsh.exe (edited by hand, so left alone). The MSIX PowerShell is not there, so WezTerm opens Windows PowerShell 5.1; copy the find_pwsh() block of a fresh deploy." -ForegroundColor Yellow }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host "Configuring PowerShell profile for WezTerm notifications..." -ForegroundColor Cyan
>>"%SCRIPT%" echo # Both profiles: this script runs in 5.1 ($PROFILE = Documents\WindowsPowerShell\...), but WezTerm
>>"%SCRIPT%" echo # opens pwsh 7 by default, which reads Documents\PowerShell\... - only the 5.1 one used to get the
>>"%SCRIPT%" echo # block, so the bell never rang in the default shell. (In pwsh the WinRT toast type is not
>>"%SCRIPT%" echo # available; the block's try/catch skips it and the bell, which makes WezTerm flash, still rings.)
>>"%SCRIPT%" echo $docsRoot = [Environment]::GetFolderPath('MyDocuments')
>>"%SCRIPT%" echo foreach ($profilePath in @((Join-Path $docsRoot 'WindowsPowerShell\Microsoft.PowerShell_profile.ps1'), (Join-Path $docsRoot 'PowerShell\Microsoft.PowerShell_profile.ps1'))) {
>>"%SCRIPT%" echo $PROFILE = $profilePath
>>"%SCRIPT%" echo # On this PC the 5.1 profile path was an empty FOLDER (since 2026-02-25, origin unknown), so the
>>"%SCRIPT%" echo # block could never be written. An empty folder is replaced by the file; a non-empty one is left
>>"%SCRIPT%" echo # alone and reported.
>>"%SCRIPT%" echo if (Test-Path -LiteralPath $PROFILE -PathType Container) {
>>"%SCRIPT%" echo     if (@(Get-ChildItem -LiteralPath $PROFILE -Force -ErrorAction SilentlyContinue).Count -eq 0) { Remove-Item -LiteralPath $PROFILE -Force -ErrorAction SilentlyContinue; Write-Host "Replaced the empty folder $PROFILE with the profile file." -ForegroundColor DarkGray }
>>"%SCRIPT%" echo     else { Write-Host "$PROFILE is a folder with files in it, not a profile file - move it away and re-run." -ForegroundColor Red; Add-Failure "PowerShell profile $PROFILE is a folder"; continue }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo if (-not (Test-Path $PROFILE)) { New-Item -Path $PROFILE -ItemType File -Force ^| Out-Null }
>>"%SCRIPT%" echo # [string]: an EMPTY profile makes Get-Content return nothing, and "nothing -notmatch x" is false,
>>"%SCRIPT%" echo # so the block was never written to an empty profile (both profiles on this PC, 2026-12-01).
>>"%SCRIPT%" echo $profileContent = [string](Get-Content -LiteralPath $PROFILE -Raw -ErrorAction SilentlyContinue)
>>"%SCRIPT%" echo $profNorm = "$profileContent".Replace("`r`n", "`n")
>>"%SCRIPT%" echo # The block written until 2026-12-01 saved Get-Item function:prompt - the LIVE function object, which
>>"%SCRIPT%" echo # the next line rewrote - so its "original prompt" was itself and every prompt recursed until the call
>>"%SCRIPT%" echo # stack overflowed (~20 s per prompt in 5.1): PowerShell, its admin entry and WezTerm (pwsh) looked like
>>"%SCRIPT%" echo # they never started. The marker check alone kept that block forever, so it is removed here, verbatim.
>>"%SCRIPT%" echo $profOldB64 = 'CiMgV2V6VGVybSBiZWxsIG5vdGlmaWNhdGlvbgokZ2xvYmFsOl9XZXpQcm9tcHRUaW1lciA9ICRudWxsCiRnbG9iYWw6X1dlek9yaWdQcm9tcHQgPSBHZXQtSXRlbSBmdW5jdGlvbjpwcm9tcHQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKCiRmdW5jdGlvbjpwcm9tcHQgPSB7CiAgICAkbGFzdEV4aXQgPSAkTEFTVEVYSVRDT0RFCiAgICBpZiAoJGdsb2JhbDpfV2V6UHJvbXB0VGltZXIgLW5lICRudWxsKSB7CiAgICAgICAgJGVsYXBzZWQgPSAoR2V0LURhdGUpIC0gJGdsb2JhbDpfV2V6UHJvbXB0VGltZXIKICAgICAgICBpZiAoJGVsYXBzZWQuVG90YWxTZWNvbmRzIC1nZSAxMCkgewogICAgICAgICAgICBbQ29uc29sZV06OldyaXRlKCJgYSIpCiAgICAgICAgICAgICR4bWwgPSAkbnVsbAogICAgICAgICAgICAkdG9hc3QgPSAkbnVsbAogICAgICAgICAgICB0cnkgewogICAgICAgICAgICAgICAgJGFwcElkID0gJ3sxQUMxNEU3Ny0wMkU3LTRFNUQtQjc0NC0yRUIxQUU1MTk4Qjd9XFdpbmRvd3NQb3dlclNoZWxsXHYxLjBccG93ZXJzaGVsbC5leGUnCiAgICAgICAgICAgICAgICAkc3RhdHVzID0gaWYgKCRsYXN0RXhpdCAtZXEgMCkgeyAnZmluaXNoZWQnIH0gZWxzZSB7ICJmYWlsZWQgKGV4aXQgJGxhc3RFeGl0KSIgfQogICAgICAgICAgICAgICAgJG1zZyA9ICJDb21tYW5kICRzdGF0dXMgYWZ0ZXIgJChbaW50XSRlbGFwc2VkLlRvdGFsU2Vjb25kcylzIgogICAgICAgICAgICAgICAgJHhtbCA9IFtXaW5kb3dzLkRhdGEuWG1sLkRvbS5YbWxEb2N1bWVudCwgV2luZG93cy5EYXRhLlhtbC5Eb20sIENvbnRlbnRUeXBlPVdpbmRvd3NSdW50aW1lXTo6bmV3KCkKICAgICAgICAgICAgICAgICR4bWwuTG9hZFhtbCgiPHRvYXN0Pjx2aXN1YWw+PGJpbmRpbmcgdGVtcGxhdGU9J1RvYXN0VGV4dDAxJz48dGV4dCBpZD0nMSc+JG1zZzwvdGV4dD48L2JpbmRpbmc+PC92aXN1YWw+PC90b2FzdD4iKQogICAgICAgICAgICAgICAgJHRvYXN0ID0gW1dpbmRvd3MuVUkuTm90aWZpY2F0aW9ucy5Ub2FzdE5vdGlmaWNhdGlvbiwgV2luZG93cy5VSS5Ob3RpZmljYXRpb25zLCBDb250ZW50VHlwZT1XaW5kb3dzUnVudGltZV06Om5ldygkeG1sKQogICAgICAgICAgICAgICAgW1dpbmRvd3MuVUkuTm90aWZpY2F0aW9ucy5Ub2FzdE5vdGlmaWNhdGlvbk1hbmFnZXIsIFdpbmRvd3MuVUkuTm90aWZpY2F0aW9ucywgQ29udGVudFR5cGU9V2luZG93c1J1bnRpbWVdOjpDcmVhdGVUb2FzdE5vdGlmaWVyKCRhcHBJZCkuU2hvdygkdG9hc3QpCiAgICAgICAgICAgIH0gY2F0Y2ggewogICAgICAgICAgICAgICAgdHJ5IHsKICAgICAgICAgICAgICAgICAgICBpZiAoJHRvYXN0KSB7CiAgICAgICAgICAgICAgICAgICAgICAgICRhcHBJZDIgPSAnTWljcm9zb2Z0LldpbmRvd3NUZXJtaW5hbF84d2VreWIzZDhiYndlIUFwcCcKICAgICAgICAgICAgICAgICAgICAgICAgW1dpbmRvd3MuVUkuTm90aWZpY2F0aW9ucy5Ub2FzdE5vdGlmaWNhdGlvbk1hbmFnZXIsIFdpbmRvd3MuVUkuTm90aWZpY2F0aW9ucywgQ29udGVudFR5cGU9V2luZG93c1J1bnRpbWVdOjpDcmVhdGVUb2FzdE5vdGlmaWVyKCRhcHBJZDIpLlNob3coJHRvYXN0KQogICAgICAgICAgICAgICAgICAgIH0KICAgICAgICAgICAgICAgIH0gY2F0Y2ggeyB9CiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICB9CiAgICAkZ2xvYmFsOl9XZXpQcm9tcHRUaW1lciA9IEdldC1EYXRlCiAgICAkZ2xvYmFsOkxBU1RFWElUQ09ERSA9ICRsYXN0RXhpdAogICAgaWYgKCRnbG9iYWw6X1dlek9yaWdQcm9tcHQpIHsgJiAkZ2xvYmFsOl9XZXpPcmlnUHJvbXB0IH0gZWxzZSB7ICJQUyAkKCRleGVjdXRpb25Db250ZXh0LlNlc3Npb25TdGF0ZS5QYXRoLkN1cnJlbnRMb2NhdGlvbikkKCc+JyAqICgkbmVzdGVkUHJvbXB0TGV2ZWwgKyAxKSkgIiB9Cn0='
>>"%SCRIPT%" echo $profOld = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($profOldB64)).TrimEnd("`n")
>>"%SCRIPT%" echo if ($profNorm.Contains($profOld)) {
>>"%SCRIPT%" echo     $profBackup = $PROFILE + '.before-pcsetup-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
>>"%SCRIPT%" echo     try {
>>"%SCRIPT%" echo         Copy-Item -LiteralPath $PROFILE -Destination $profBackup -Force -ErrorAction Stop
>>"%SCRIPT%" echo         $profNorm = $profNorm.Replace($profOld, '')
>>"%SCRIPT%" echo         [IO.File]::WriteAllText($PROFILE, $profNorm.Replace("`n", "`r`n"), (New-Object System.Text.UTF8Encoding($true)))
>>"%SCRIPT%" echo         Write-Host "Removed the old self-recursive WezTerm prompt block from $PROFILE (backup: $profBackup)." -ForegroundColor Green
>>"%SCRIPT%" echo     } catch { Write-Host "Could not remove the old WezTerm prompt block from $PROFILE : $($_.Exception.Message)" -ForegroundColor Red }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo if ($profNorm.Contains("`n# WezTerm bell notification`n") -or $profNorm.StartsWith("# WezTerm bell notification`n")) {
>>"%SCRIPT%" echo     Write-Host "$PROFILE still has an edited copy of the old WezTerm prompt block (it calls itself and hangs every prompt) - delete it and re-run." -ForegroundColor Red; Add-Failure "PowerShell profile $PROFILE (old prompt block)"
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo if (-not $profNorm.Contains('PCSetup WezTerm bell notification')) {
>>"%SCRIPT%" echo     $profB64 = 'CiMgPj4+IFBDU2V0dXAgV2V6VGVybSBiZWxsIG5vdGlmaWNhdGlvbiA+Pj4KIyBSaW5ncyB0aGUgYmVsbCAoV2V6VGVybSBmbGFzaGVzIHRoZSB0YWIpIGFuZCBzaG93cyBhIHRvYXN0IHdoZW4gYSBjb21tYW5kIHRvb2sgMTAgcyBvciBtb3JlLgojIFdyaXR0ZW4gYnkgMi1zZXR1cC13aW5kb3dzLmJhdC4gVGhlIGd1YXJkIGtlZXBzIGEgc2Vjb25kIGxvYWQgZnJvbSB3cmFwcGluZyB0aGUgcHJvbXB0IHR3aWNlLgppZiAoLW5vdCAkZ2xvYmFsOl9XZXpCZWxsSW5zdGFsbGVkKSB7CiAgICAkZ2xvYmFsOl9XZXpCZWxsSW5zdGFsbGVkID0gJHRydWUKICAgICRnbG9iYWw6X1dlelByb21wdFRpbWVyID0gJG51bGwKICAgICMgVGhlIFNjcmlwdEJsb2NrLCBuZXZlciBHZXQtSXRlbSBmdW5jdGlvbjpwcm9tcHQ6IHRoYXQgcmV0dXJucyB0aGUgbGl2ZSBGdW5jdGlvbkluZm8sIHdoaWNoIHRoZQogICAgIyBhc3NpZ25tZW50IGJlbG93IHJld3JpdGVzLCBzbyB0aGUgIm9yaWdpbmFsIiBwcm9tcHQgd2FzIHRoaXMgb25lIGFuZCBjYWxsZWQgaXRzZWxmIHVudGlsIHRoZQogICAgIyBjYWxsIHN0YWNrIG92ZXJmbG93ZWQgLSBldmVyeSBwcm9tcHQgdG9vayB+MjAgcyBhbmQgUG93ZXJTaGVsbCBsb29rZWQgbGlrZSBpdCBuZXZlciBzdGFydGVkLgogICAgJGdsb2JhbDpfV2V6T3JpZ1Byb21wdCA9ICRmdW5jdGlvbjpwcm9tcHQKICAgICRmdW5jdGlvbjpwcm9tcHQgPSB7CiAgICAgICAgJGxhc3RFeGl0ID0gJExBU1RFWElUQ09ERQogICAgICAgIGlmICgkbnVsbCAtbmUgJGdsb2JhbDpfV2V6UHJvbXB0VGltZXIpIHsKICAgICAgICAgICAgJGVsYXBzZWQgPSAoR2V0LURhdGUpIC0gJGdsb2JhbDpfV2V6UHJvbXB0VGltZXIKICAgICAgICAgICAgaWYgKCRlbGFwc2VkLlRvdGFsU2Vjb25kcyAtZ2UgMTApIHsKICAgICAgICAgICAgICAgIFtDb25zb2xlXTo6V3JpdGUoImBhIikKICAgICAgICAgICAgICAgIHRyeSB7CiAgICAgICAgICAgICAgICAgICAgJGFwcElkID0gJ3sxQUMxNEU3Ny0wMkU3LTRFNUQtQjc0NC0yRUIxQUU1MTk4Qjd9XFdpbmRvd3NQb3dlclNoZWxsXHYxLjBccG93ZXJzaGVsbC5leGUnCiAgICAgICAgICAgICAgICAgICAgJHN0YXR1cyA9IGlmICgkbGFzdEV4aXQgLWVxIDApIHsgJ2ZpbmlzaGVkJyB9IGVsc2UgeyAiZmFpbGVkIChleGl0ICRsYXN0RXhpdCkiIH0KICAgICAgICAgICAgICAgICAgICAkbXNnID0gIkNvbW1hbmQgJHN0YXR1cyBhZnRlciAkKFtpbnRdJGVsYXBzZWQuVG90YWxTZWNvbmRzKXMiCiAgICAgICAgICAgICAgICAgICAgJHhtbCA9IFtXaW5kb3dzLkRhdGEuWG1sLkRvbS5YbWxEb2N1bWVudCwgV2luZG93cy5EYXRhLlhtbC5Eb20sIENvbnRlbnRUeXBlPVdpbmRvd3NSdW50aW1lXTo6bmV3KCkKICAgICAgICAgICAgICAgICAgICAkeG1sLkxvYWRYbWwoIjx0b2FzdD48dmlzdWFsPjxiaW5kaW5nIHRlbXBsYXRlPSdUb2FzdFRleHQwMSc+PHRleHQgaWQ9JzEnPiRtc2c8L3RleHQ+PC9iaW5kaW5nPjwvdmlzdWFsPjwvdG9hc3Q+IikKICAgICAgICAgICAgICAgICAgICAkdG9hc3QgPSBbV2luZG93cy5VSS5Ob3RpZmljYXRpb25zLlRvYXN0Tm90aWZpY2F0aW9uLCBXaW5kb3dzLlVJLk5vdGlmaWNhdGlvbnMsIENvbnRlbnRUeXBlPVdpbmRvd3NSdW50aW1lXTo6bmV3KCR4bWwpCiAgICAgICAgICAgICAgICAgICAgW1dpbmRvd3MuVUkuTm90aWZpY2F0aW9ucy5Ub2FzdE5vdGlmaWNhdGlvbk1hbmFnZXIsIFdpbmRvd3MuVUkuTm90aWZpY2F0aW9ucywgQ29udGVudFR5cGU9V2luZG93c1J1bnRpbWVdOjpDcmVhdGVUb2FzdE5vdGlmaWVyKCRhcHBJZCkuU2hvdygkdG9hc3QpCiAgICAgICAgICAgICAgICB9IGNhdGNoIHsgfQogICAgICAgICAgICB9CiAgICAgICAgfQogICAgICAgICRnbG9iYWw6X1dlelByb21wdFRpbWVyID0gR2V0LURhdGUKICAgICAgICAkZ2xvYmFsOkxBU1RFWElUQ09ERSA9ICRsYXN0RXhpdAogICAgICAgIGlmICgkZ2xvYmFsOl9XZXpPcmlnUHJvbXB0IC1hbmQgJGdsb2JhbDpfV2V6T3JpZ1Byb21wdCAtbmUgJGZ1bmN0aW9uOnByb21wdCkgeyAmICRnbG9iYWw6X1dlek9yaWdQcm9tcHQgfQogICAgICAgIGVsc2UgeyAiUFMgJCgkZXhlY3V0aW9uQ29udGV4dC5TZXNzaW9uU3RhdGUuUGF0aC5DdXJyZW50TG9jYXRpb24pJCgnPicgKiAoJG5lc3RlZFByb21wdExldmVsICsgMSkpICIgfQogICAgfQp9CiMgPDw8IFBDU2V0dXAgV2V6VGVybSBiZWxsIG5vdGlmaWNhdGlvbiA8PDwK'
>>"%SCRIPT%" echo     $profBlock = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($profB64))
>>"%SCRIPT%" echo     try { Add-Content -LiteralPath $PROFILE -Value $profBlock -Encoding UTF8 -ErrorAction Stop } catch { Write-Host "Could not write $PROFILE : $($_.Exception.Message)" -ForegroundColor Red }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo # Verify by running it: load the profile in a fresh 5.1 and call the prompt twice. A prompt that calls
>>"%SCRIPT%" echo # itself takes ~20 s and never prints the marker; a working one answers in well under a second.
>>"%SCRIPT%" echo $probe = '. ''{0}''; $null = prompt; $null = prompt; ''PROMPT-OK''' -f $PROFILE.Replace("'", "''")
>>"%SCRIPT%" echo $psi = New-Object System.Diagnostics.ProcessStartInfo 'powershell.exe', ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' + [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($probe)))
>>"%SCRIPT%" echo $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.CreateNoWindow = $true
>>"%SCRIPT%" echo $probeProc = [System.Diagnostics.Process]::Start($psi); $probeErr = $probeProc.StandardError.ReadToEndAsync(); $probeOut = $probeProc.StandardOutput.ReadToEndAsync()
>>"%SCRIPT%" echo if (-not $probeProc.WaitForExit(15000)) { try { $probeProc.Kill() } catch { } }
>>"%SCRIPT%" echo $promptOk = $probeProc.HasExited -and ([string]$probeOut.Result).Contains('PROMPT-OK')
>>"%SCRIPT%" echo if (([string](Get-Content -LiteralPath $PROFILE -Raw -ErrorAction SilentlyContinue)).Contains('PCSetup WezTerm bell notification')) {
>>"%SCRIPT%" echo     if ($promptOk) { Write-Host "WezTerm notification block in $PROFILE, prompt answers." -ForegroundColor Green }
>>"%SCRIPT%" echo     else { Write-Host "$PROFILE loads, but its prompt did not answer within 15 s - PowerShell would look frozen. Check the profile." -ForegroundColor Red; Add-Failure "PowerShell profile $PROFILE (prompt hangs)" }
>>"%SCRIPT%" echo } else { Write-Host "WezTerm notification block is NOT in $PROFILE" -ForegroundColor Red; Add-Failure "PowerShell profile $PROFILE" }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Rufus is a winget "portable" (a bare exe) installed with --scope machine: %%ProgramFiles%%\WinGet\Packages\
>>"%SCRIPT%" echo # Rufus.Rufus_^<source^>\, plus a rufus.exe link in %%ProgramFiles%%\WinGet\Links on the machine PATH. A portable
>>"%SCRIPT%" echo # gets no Start-menu entry, so one is made in the ALL-USERS Start menu (it used to be this account's
>>"%SCRIPT%" echo # Desktop, pointing into the per-user copy that the migration removes). Resolved by sources\rufus.ps1.
>>"%SCRIPT%" echo . "%~dp0sources\rufus.ps1"
>>"%SCRIPT%" echo $rufusExe = Get-RufusExe
>>"%SCRIPT%" echo $rufusShortcut = Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\Rufus.lnk'
>>"%SCRIPT%" echo $wshShell = New-Object -ComObject WScript.Shell
>>"%SCRIPT%" echo # The old Desktop shortcut aimed at the per-user copy; it is removed only when it still does.
>>"%SCRIPT%" echo $oldRufusLnk = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Rufus.lnk'
>>"%SCRIPT%" echo if ((Test-Path -LiteralPath $oldRufusLnk) -and ($wshShell.CreateShortcut($oldRufusLnk).TargetPath -like (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages\Rufus.Rufus_*'))) {
>>"%SCRIPT%" echo     Remove-Item -LiteralPath $oldRufusLnk -Force -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo     if (Test-Path -LiteralPath $oldRufusLnk) { Write-Host "The old per-user Rufus desktop shortcut could not be removed." -ForegroundColor Red; Add-Failure 'old Rufus desktop shortcut' }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo if ($rufusExe -and $rufusExe.StartsWith($env:ProgramFiles + '\', [StringComparison]::OrdinalIgnoreCase)) {
>>"%SCRIPT%" echo     if (-not (Test-Path -LiteralPath $rufusShortcut) -or $wshShell.CreateShortcut($rufusShortcut).TargetPath -ne $rufusExe) {
>>"%SCRIPT%" echo         $shortcut = $wshShell.CreateShortcut($rufusShortcut)
>>"%SCRIPT%" echo         $shortcut.TargetPath = $rufusExe
>>"%SCRIPT%" echo         $shortcut.WorkingDirectory = Split-Path $rufusExe
>>"%SCRIPT%" echo         $shortcut.IconLocation = "$rufusExe,0"
>>"%SCRIPT%" echo         $shortcut.Save()
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     if ((Test-Path -LiteralPath $rufusShortcut) -and $wshShell.CreateShortcut($rufusShortcut).TargetPath -eq $rufusExe) { Write-Host "Rufus is in the Start menu of every account ($rufusExe)." -ForegroundColor Green }
>>"%SCRIPT%" echo     else { Write-Host "Rufus all-users Start menu shortcut was not created." -ForegroundColor Red; Add-Failure 'Rufus Start menu shortcut (all users)' }
>>"%SCRIPT%" echo } elseif (Test-WingetScope -Id 'Rufus.Rufus' -Scope 'machine') { Write-Host "Rufus is installed for all users but rufus*.exe was not found under $env:ProgramFiles\WinGet\Packages." -ForegroundColor Red; Add-Failure 'Rufus Start menu shortcut (all users)' }
>>"%SCRIPT%" echo else { Write-Host "Rufus is not installed for all users (see the winget failures above); no shortcut." -ForegroundColor Yellow }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo $userPath = [Environment]::GetEnvironmentVariable('PATH', 'User')
>>"%SCRIPT%" echo if (-not ($userPath -split ';' ^| Where-Object { $_ -eq "$env:USERPROFILE\.local\bin" })) {
>>"%SCRIPT%" echo     [Environment]::SetEnvironmentVariable('PATH', $userPath + ";$env:USERPROFILE\.local\bin", 'User')
>>"%SCRIPT%" echo     $env:PATH = $env:PATH + ";$env:USERPROFILE\.local\bin"
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo if (-not ([Environment]::GetEnvironmentVariable('PATH', 'User') -split ';' ^| Where-Object { $_ -eq "$env:USERPROFILE\.local\bin" })) { Write-Host ".local\bin is not on the User PATH." -ForegroundColor Red; Add-Failure '.local\bin on PATH' }
>>"%SCRIPT%" echo # Tested by file, not Get-Command: the --yolo wrapper below is also called `claude`.
>>"%SCRIPT%" echo $claudeExe = "$env:USERPROFILE\.local\bin\claude.exe"
>>"%SCRIPT%" echo if (Test-Path -LiteralPath $claudeExe) { Write-Host "Claude Code already installed, skipping..." -ForegroundColor Yellow }
>>"%SCRIPT%" echo else {
>>"%SCRIPT%" echo     Write-Host "Installing Claude Code..." -ForegroundColor Cyan
>>"%SCRIPT%" echo     # Per-user by design (Anthropic offers no all-users install; it lives in .local\bin and updates itself).
>>"%SCRIPT%" echo     # The installer is downloaded to a file and checked before it runs - the Win11Debloat rule. Piped
>>"%SCRIPT%" echo     # "irm | iex" would execute a captive-portal page or an error body, and the installer's own "exit 1"
>>"%SCRIPT%" echo     # would have ended THIS script. It runs as a child process with its output shown.
>>"%SCRIPT%" echo     $claudeInstaller = Join-Path $env:TEMP 'pcsetup-claude-install.ps1'
>>"%SCRIPT%" echo     try {
>>"%SCRIPT%" echo         if (Test-Path -LiteralPath $claudeInstaller) { Remove-Item -LiteralPath $claudeInstaller -Force -ErrorAction SilentlyContinue }
>>"%SCRIPT%" echo         ^& curl.exe -fsSL --retry 3 -o $claudeInstaller https://claude.ai/install.ps1
>>"%SCRIPT%" echo         $claudeText = if (Test-Path -LiteralPath $claudeInstaller) { [IO.File]::ReadAllText($claudeInstaller) } else { '' }
>>"%SCRIPT%" echo         $claudeTokens = $null; $claudeParseErrors = $null
>>"%SCRIPT%" echo         $null = [Management.Automation.Language.Parser]::ParseInput($claudeText, [ref]$claudeTokens, [ref]$claudeParseErrors)
>>"%SCRIPT%" echo         if ($claudeText.Length -lt 1000 -or $claudeText -notmatch 'downloads\.claude\.ai' -or $claudeText -match '\x3Chtml' -or ($claudeParseErrors -and $claudeParseErrors.Count -gt 0)) {
>>"%SCRIPT%" echo             Write-Host "The download of https://claude.ai/install.ps1 is not the Claude Code installer ($($claudeText.Length) bytes); NOT run." -ForegroundColor Red
>>"%SCRIPT%" echo         } else {
>>"%SCRIPT%" echo             ^& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $claudeInstaller 2^>^&1 ^| ForEach-Object { Write-Host "  $_" }
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo     } catch { Write-Host "Claude Code install error: $($_.Exception.Message)" -ForegroundColor Yellow }
>>"%SCRIPT%" echo     Remove-Item -LiteralPath $claudeInstaller -Force -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo     $env:PATH = $env:PATH + ";$env:USERPROFILE\.local\bin"
>>"%SCRIPT%" echo     if (Test-Path -LiteralPath $claudeExe) { Write-Host "Claude Code installed." -ForegroundColor Green }
>>"%SCRIPT%" echo     else { Write-Host "Claude Code FAILED to install." -ForegroundColor Red; Add-Failure 'Claude Code' }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo # `claude --yolo` = --dangerously-skip-permissions (wrapper first on PATH; see the helper).
>>"%SCRIPT%" echo if (Test-Path -LiteralPath $claudeExe) {
>>"%SCRIPT%" echo     ^& "%~dp0sources\install-claude-yolo.ps1"
>>"%SCRIPT%" echo     if ($LASTEXITCODE -ne 0) { Add-Failure 'claude --yolo (Windows)' }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # WSL and the Ubuntu-24.04 distro belong to 0-init-prereqs.bat (installed and verified there). This
>>"%SCRIPT%" echo # script used to run its own unchecked `wsl --install` too; it only checks now. Claude Code goes into
>>"%SCRIPT%" echo # THAT distro, by name - not "the first one listed", which could be any other distro on the machine.
>>"%SCRIPT%" echo $wslDistro = 'Ubuntu-24.04'
>>"%SCRIPT%" echo $wslReady = $false
>>"%SCRIPT%" echo $wslSkipReason = $null
>>"%SCRIPT%" echo if (Get-Command wsl -ErrorAction SilentlyContinue) {
>>"%SCRIPT%" echo     try {
>>"%SCRIPT%" echo         $wslDistros = @(^& wsl -l -q 2^>$null ^| ForEach-Object { ($_.ToString() -replace '\x00', '').Trim() } ^| Where-Object { $_ })
>>"%SCRIPT%" echo         if ($wslDistros -contains $wslDistro) { $wslReady = $true } else { $wslSkipReason = "WSL distro $wslDistro is not registered" }
>>"%SCRIPT%" echo     } catch { $wslSkipReason = "WSL check failed: $($_.Exception.Message)" }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo if ($wslReady) {
>>"%SCRIPT%" echo     ^& wsl -d $wslDistro -e bash -lc "[ -x ~/.local/bin/claude ]"
>>"%SCRIPT%" echo     if ($LASTEXITCODE -eq 0) { Write-Host "Claude Code already installed in WSL, skipping..." -ForegroundColor Yellow }
>>"%SCRIPT%" echo     else {
>>"%SCRIPT%" echo         Write-Host "Installing Claude Code in WSL..." -ForegroundColor Cyan
>>"%SCRIPT%" echo         ^& wsl -d $wslDistro -e bash -c "curl -fsSL https://claude.ai/install.sh | bash"
>>"%SCRIPT%" echo         ^& wsl -d $wslDistro -e bash -lc "[ -x ~/.local/bin/claude ]"
>>"%SCRIPT%" echo         if ($LASTEXITCODE -eq 0) { Write-Host "Claude Code installed in WSL." -ForegroundColor Green }
>>"%SCRIPT%" echo         else { Write-Host "Claude Code in WSL FAILED to install." -ForegroundColor Red; Add-Failure 'Claude Code (WSL)' }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     # ~/.local/bin on PATH in ~/.bashrc, every run (idempotent). The snippet is base64 because no
>>"%SCRIPT%" echo     # quoting survives CMD echo + PowerShell 5.1 native-arg passing + bash: the old inline version
>>"%SCRIPT%" echo     # closed the PowerShell string at \" and wrote nothing, so `claude` was not found in WSL
>>"%SCRIPT%" echo     # (2026-11-19). Decoded:
>>"%SCRIPT%" echo     #   grep -qs '.local/bin' ~/.bashrc ^|^| echo 'export PATH="$HOME/.local/bin:$PATH"' ^>^> ~/.bashrc
>>"%SCRIPT%" echo     ^& wsl -d $wslDistro -e bash -c "echo Z3JlcCAtcXMgJy5sb2NhbC9iaW4nIH4vLmJhc2hyYyB8fCBlY2hvICdleHBvcnQgUEFUSD0iJEhPTUUvLmxvY2FsL2JpbjokUEFUSCInID4+IH4vLmJhc2hyYw== | base64 -d | bash"
>>"%SCRIPT%" echo     ^& wsl -d $wslDistro -e bash -ic "command -v claude" ^> $null 2^>^&1
>>"%SCRIPT%" echo     if ($LASTEXITCODE -ne 0) { Write-Host "claude is not on PATH in an interactive WSL shell." -ForegroundColor Red; Add-Failure 'Claude Code (WSL PATH)' }
>>"%SCRIPT%" echo     ^& "%~dp0sources\install-claude-yolo.ps1" -WslDistro $wslDistro
>>"%SCRIPT%" echo     if ($LASTEXITCODE -ne 0) { Add-Failure 'claude --yolo (WSL)' }
>>"%SCRIPT%" echo } else {
>>"%SCRIPT%" echo     if (-not $wslSkipReason) { $wslSkipReason = 'WSL is not installed' }
>>"%SCRIPT%" echo     # A pending reboot is the one legitimate reason (step 0 set the flag; the run resumes after it).
>>"%SCRIPT%" echo     # Anything else means Claude Code in WSL was not installed: a failure, pointing at step 0.
>>"%SCRIPT%" echo     if (Test-Path -LiteralPath (Join-Path $env:ProgramData 'PCSetup\reboot-required.flag')) { Write-Host "$wslSkipReason - a reboot is pending; Claude Code in WSL is installed when the setup resumes." -ForegroundColor Yellow }
>>"%SCRIPT%" echo     else { Write-Host "$wslSkipReason - run 0-init-prereqs.bat first; Claude Code in WSL was NOT installed." -ForegroundColor Red; Add-Failure "Claude Code (WSL): $wslDistro missing - run 0-init-prereqs.bat" }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host ""
>>"%SCRIPT%" echo # AdGuard's network driver can only be chosen in its own window: check it, say what to do.
>>"%SCRIPT%" echo . "%~dp0sources\adguard-driver.ps1"
>>"%SCRIPT%" echo Show-AdGuardDriverNote

>>"%SCRIPT%" echo if ($failures.Count -gt 0) {
>>"%SCRIPT%" echo     Write-Host "Windows setup finished with failures: $($failures -join ', ')" -ForegroundColor Red
>>"%SCRIPT%" echo     Write-Host "Re-run this script to retry them." -ForegroundColor Yellow
>>"%SCRIPT%" echo     exit 1
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo Write-Host "All done! Restart your computer if WSL was just installed." -ForegroundColor Green

if /I "%PCSETUP_GENERATE_ONLY%"=="1" (
    echo Generated %SCRIPT%
    endlocal & exit /b 0
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%"
set "WIN_EXIT=%errorlevel%"
if %WIN_EXIT% neq 0 (
    echo.
    echo Setup finished with exit code %WIN_EXIT%.
    echo Generated script: %SCRIPT%
) else (
    del "%SCRIPT%" >nul 2>&1
)
ENDLOCAL & exit /b %WIN_EXIT%
