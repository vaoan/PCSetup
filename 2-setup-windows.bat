@echo off
if /I "%PCSETUP_CI%"=="1" goto :after_admin_check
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
>>"%SCRIPT%" echo # "scoop prefix" resolves the 'current' junction, which a failed install does not have.
>>"%SCRIPT%" echo function Test-ScoopApp([string]$package) {
>>"%SCRIPT%" echo     $prefix = ^& scoop prefix $package 2^>$null 6^>$null
>>"%SCRIPT%" echo     return ($LASTEXITCODE -eq 0 -and $prefix -and (Test-Path $prefix))
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo function Install-ScoopApp([string]$package, [string]$displayName = $package) {
>>"%SCRIPT%" echo     Refresh-SetupEnvironment
>>"%SCRIPT%" echo     if (Test-ScoopApp $package) { Write-Host "$displayName already installed, skipping..." -ForegroundColor Yellow; return }
>>"%SCRIPT%" echo     Write-Host "Installing $displayName via Scoop..." -ForegroundColor Cyan
>>"%SCRIPT%" echo     # scoop install self-heals a previous failed install (it purges and retries).
>>"%SCRIPT%" echo     try { ^& scoop install $package } catch { Write-Host "$displayName install error: $($_.Exception.Message)" -ForegroundColor Yellow }
>>"%SCRIPT%" echo     if (Test-ScoopApp $package) { Write-Host "$displayName installed." -ForegroundColor Green }
>>"%SCRIPT%" echo     else { Write-Host "$displayName FAILED to install." -ForegroundColor Red; Add-Failure $displayName }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo function Test-WingetApp([string]$id) {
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
>>"%SCRIPT%" echo function Install-WingetApp([string]$id, [string]$displayName = $id, [string]$source, [string]$requiresGpu, [bool]$optional = $false, [string]$scope) {
>>"%SCRIPT%" echo     if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { Write-Host "winget missing; cannot install $displayName." -ForegroundColor Red; Add-Failure $displayName; return }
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
>>"%SCRIPT%" echo function Install-DirectMsi([string]$name, [string]$url, [string]$installedPath) {
>>"%SCRIPT%" echo     if (Test-Path $installedPath) { Write-Host "$name already installed, skipping..." -ForegroundColor Yellow; return }
>>"%SCRIPT%" echo     Write-Host "Installing $name..." -ForegroundColor Cyan
>>"%SCRIPT%" echo     try {
>>"%SCRIPT%" echo         $tmp = $env:TEMP + '\' + ($name -replace '\W', '') + 'Setup.msi'
>>"%SCRIPT%" echo         if (Test-Path $tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
>>"%SCRIPT%" echo         curl.exe -L --progress-bar -o $tmp $url
>>"%SCRIPT%" echo         $null = Invoke-CommandWithStatus -Label "Installing $name (msi)" -FilePath msiexec.exe -ArgumentList "/i", $tmp, "/qn", "/norestart" -WatchProcess msiexec -WatchService msiserver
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
>>"%SCRIPT%" echo # Everything with a real installer is installed with it (winget table below). Scoop's GUI manifests
>>"%SCRIPT%" echo # are portable: they unpack a zip, or open the vendor's setup with 7-Zip ("setup.exe#/dl.7z") without
>>"%SCRIPT%" echo # running it, so the app had no right-click menu, no file associations, no Apps entry and existed for
>>"%SCRIPT%" echo # one account only - WinRAR looked "not installed" for exactly that reason. Only two stay on Scoop:
>>"%SCRIPT%" echo # OnTopReplica, which only ships a zip (no release since 2018), and the Nerd Font, whose Scoop manifest
>>"%SCRIPT%" echo # runs a real font install and is newer than winget's.
>>"%SCRIPT%" echo # winamp was removed from every Scoop bucket upstream. discord is a direct download below (see there).
>>"%SCRIPT%" echo Install-ScoopApp 'ontopreplica' 'OnTopReplica'
>>"%SCRIPT%" echo Install-ScoopApp 'JetBrainsMono-NF' 'JetBrainsMono Nerd Font'
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Add an app by adding a row. Source is only needed for msstore-only packages. Scope = 'machine' where
>>"%SCRIPT%" echo # the package offers both, so it is installed once for every account. Scoop = the old portable Scoop
>>"%SCRIPT%" echo # package this row replaces; it is removed once the installed one is verified (persist data kept).
>>"%SCRIPT%" echo # Spotify comes from the Store: its own installer refuses to run elevated.
>>"%SCRIPT%" echo $wingetApps = @(
>>"%SCRIPT%" echo     @{ Id = 'Google.Chrome';                   Name = 'Google Chrome';  Scoop = 'googlechrome' },
>>"%SCRIPT%" echo     @{ Id = 'RARLab.WinRAR';                   Name = 'WinRAR';         Scoop = 'winrar' },
>>"%SCRIPT%" echo     @{ Id = '7zip.7zip';                       Name = '7-Zip' },
>>"%SCRIPT%" echo     @{ Id = 'VideoLAN.VLC';                    Name = 'VLC';            Scoop = 'vlc' },
>>"%SCRIPT%" echo     @{ Id = '9NCBCSZSJRSB';                    Name = 'Spotify';        Scoop = 'spotify'; Source = 'msstore' },
>>"%SCRIPT%" echo     @{ Id = 'HandBrake.HandBrake';             Name = 'HandBrake';      Scoop = 'handbrake' },
>>"%SCRIPT%" echo     @{ Id = 'ShareX.ShareX';                   Name = 'ShareX';         Scoop = 'sharex' },
>>"%SCRIPT%" echo     @{ Id = 'Notepad++.Notepad++';             Name = 'Notepad++';      Scoop = 'notepadplusplus' },
>>"%SCRIPT%" echo     @{ Id = 'Telegram.TelegramDesktop';        Name = 'Telegram';       Scoop = 'telegram' },
>>"%SCRIPT%" echo     @{ Id = 'qBittorrent.qBittorrent';         Name = 'qBittorrent';    Scoop = 'qbittorrent' },
>>"%SCRIPT%" echo     @{ Id = 'Cloudflare.cloudflared';          Name = 'cloudflared';    Scoop = 'cloudflared' },
>>"%SCRIPT%" echo     @{ Id = 'Mozilla.Firefox';                 Name = 'Firefox';        Scoop = 'firefox' },
>>"%SCRIPT%" echo     @{ Id = 'PuTTY.PuTTY';                     Name = 'PuTTY';          Scoop = 'putty' },
>>"%SCRIPT%" echo     @{ Id = 'WinSCP.WinSCP';                   Name = 'WinSCP';         Scoop = 'winscp' },
>>"%SCRIPT%" echo     @{ Id = 'BleachBit.BleachBit';             Name = 'BleachBit';      Scoop = 'bleachbit' },
>>"%SCRIPT%" echo     @{ Id = 'AntibodySoftware.WizTree';        Name = 'WizTree';        Scoop = 'wiztree' },
>>"%SCRIPT%" echo     @{ Id = 'File-New-Project.EarTrumpet';     Name = 'EarTrumpet';     Scoop = 'eartrumpet' },
>>"%SCRIPT%" echo     @{ Id = 'Atlassian.Sourcetree';            Name = 'Sourcetree';     Scoop = 'sourcetree' },
>>"%SCRIPT%" echo     @{ Id = 'Microsoft.VisualStudioCode';      Name = 'VS Code';        Scoop = 'vscode'; Scope = 'machine' },
>>"%SCRIPT%" echo     @{ Id = 'GitHub.GitHubDesktop';            Name = 'GitHub Desktop'; Scoop = 'github' },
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
>>"%SCRIPT%" echo     @{ Id = 'Anthropic.Claude';                Name = 'Claude Desktop' },
>>"%SCRIPT%" echo     @{ Id = 'Amazon.Kiro';                     Name = 'Kiro' },
>>"%SCRIPT%" echo     @{ Id = 'Rufus.Rufus';                     Name = 'Rufus' },
>>"%SCRIPT%" echo     @{ Id = 'Microsoft.PowerShell';            Name = 'PowerShell 7' },
>>"%SCRIPT%" echo     @{ Id = 'Microsoft.DotNet.SDK.10';         Name = '.NET 10 SDK' },
>>"%SCRIPT%" echo     @{ Id = 'wez.wezterm';                     Name = 'WezTerm' },
>>"%SCRIPT%" echo     @{ Id = 'Docker.DockerDesktop';            Name = 'Docker Desktop' },
>>"%SCRIPT%" echo     @{ Id = 'PatchMyPC.PatchMyPC';             Name = 'Patch My PC' },
>>"%SCRIPT%" echo     @{ Id = 'IObit.DriverBooster';             Name = 'Driver Booster' },
>>"%SCRIPT%" echo     @{ Id = 'XP8CLZL93F5Z4P';                  Name = 'NVIDIA App'; Source = 'msstore'; RequiresGpu = 'NVIDIA'; Optional = $true }
>>"%SCRIPT%" echo )
>>"%SCRIPT%" echo foreach ($entry in $wingetApps) { Install-WingetApp $entry.Id $entry.Name $entry.Source $entry.RequiresGpu ([bool]$entry.Optional) $entry.Scope }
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
>>"%SCRIPT%" echo # Pins, Desktop and Start shortcuts (Chrome web apps too) still aiming at a removed Scoop copy are
>>"%SCRIPT%" echo # repointed in place to the installed app, so the taskbar icon is not left broken. Warns only.
>>"%SCRIPT%" echo $null = Repair-ScoopShortcuts
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Clink: the installer puts it in Program Files without touching PATH. Inject into cmd.exe unless an
>>"%SCRIPT%" echo # AutoRun (machine or user) already loads it, then read back.
>>"%SCRIPT%" echo function Get-ClinkAutoRun {
>>"%SCRIPT%" echo     foreach ($hive in [Microsoft.Win32.Registry]::LocalMachine, [Microsoft.Win32.Registry]::CurrentUser) {
>>"%SCRIPT%" echo         $k = $hive.OpenSubKey('Software\Microsoft\Command Processor')
>>"%SCRIPT%" echo         if ($k) { $v = [string]$k.GetValue('AutoRun'); $k.Close(); if ($v -match 'clink') { return $v } }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     return $null
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo $clinkExe = @("${env:ProgramFiles(x86)}\clink\clink_x64.exe", "$env:ProgramFiles\clink\clink_x64.exe") ^| Where-Object { Test-Path $_ } ^| Select-Object -First 1
>>"%SCRIPT%" echo if (Get-ClinkAutoRun) { Write-Host "Clink autorun already enabled." -ForegroundColor Yellow }
>>"%SCRIPT%" echo elseif ($clinkExe) {
>>"%SCRIPT%" echo     Write-Host "Enabling Clink autorun for cmd.exe..." -ForegroundColor Cyan
>>"%SCRIPT%" echo     ^& $clinkExe autorun install ^| Out-Null
>>"%SCRIPT%" echo     if (Get-ClinkAutoRun) { Write-Host "Clink autorun enabled." -ForegroundColor Green } else { Write-Host "Clink autorun FAILED." -ForegroundColor Red; Add-Failure 'Clink autorun' }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo else { Write-Host "Clink not found; skipping autorun." -ForegroundColor Yellow }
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
>>"%SCRIPT%" echo # Driver Booster's installer registers elevated logon tasks (scheduler, auto-update, "SkipUAC")
>>"%SCRIPT%" echo # and launches the app. Strip every IObit autostart, task, service and background process; the
>>"%SCRIPT%" echo # app itself stays and runs normally when opened. Idempotent; exit 1 if anything survived.
>>"%SCRIPT%" echo ^& "%~dp0sources\remove-driver-booster-autostart.ps1"
>>"%SCRIPT%" echo if ($LASTEXITCODE -ne 0) { Add-Failure 'Driver Booster autostart cleanup' }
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
>>"%SCRIPT%" echo # CPU maximum processor state 90 on AC and battery, every power plan: at 100 the laptop overheated,
>>"%SCRIPT%" echo # froze (2026-11-20). GPU Fixes\Ajustes.ps1 caps clocks in MHz on top of this; the lower limit wins.
>>"%SCRIPT%" echo # Verified per plan, by the last two hex values of /query (current AC, DC): the labels around them
>>"%SCRIPT%" echo # are localized, so matching "AC Power Setting Index" failed on any non-English Windows.
>>"%SCRIPT%" echo $cpuBad = @()
>>"%SCRIPT%" echo foreach ($s in @(powercfg /list ^| Select-String -Pattern '[0-9a-f-]{36}' ^| ForEach-Object { $_.Matches[0].Value })) {
>>"%SCRIPT%" echo     powercfg /setacvalueindex $s SUB_PROCESSOR PROCTHROTTLEMAX 90
>>"%SCRIPT%" echo     powercfg /setdcvalueindex $s SUB_PROCESSOR PROCTHROTTLEMAX 90
>>"%SCRIPT%" echo     $hex = @([regex]::Matches(((powercfg /query $s SUB_PROCESSOR PROCTHROTTLEMAX) -join ' '), '0x[0-9a-fA-F]+') ^| ForEach-Object { [Convert]::ToInt32($_.Value, 16) })
>>"%SCRIPT%" echo     if ($hex.Count -lt 2 -or $hex[-2] -ne 90 -or $hex[-1] -ne 90) { $cpuBad += $s }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo powercfg /setactive SCHEME_CURRENT
>>"%SCRIPT%" echo if ($cpuBad.Count -gt 0) { Write-Host "CPU maximum 90 percent did not stick in: $($cpuBad -join ', ')" -ForegroundColor Red; Add-Failure 'CPU maximum processor state 90' } else { Write-Host "CPU maximum processor state: 90 percent in every power plan." -ForegroundColor Green }
>>"%SCRIPT%" echo # WSL2 (Docker Desktop included) takes up to half the RAM without a .wslconfig: 8 GB here. Its vmmem
>>"%SCRIPT%" echo # held 4.3 GB while FFXIV ran the 16 GB laptop out of memory (2026-11-20). Capped at 4 GB; an
>>"%SCRIPT%" echo # existing .wslconfig is the user's and is left alone. Applies at the next WSL start.
>>"%SCRIPT%" echo $wslCfg = Join-Path $env:USERPROFILE '.wslconfig'
>>"%SCRIPT%" echo if (-not (Test-Path -LiteralPath $wslCfg)) { Set-Content -LiteralPath $wslCfg -Value '[wsl2]','memory=4GB' -Encoding ASCII }
>>"%SCRIPT%" echo if (Select-String -LiteralPath $wslCfg -Pattern 'memory\s*=' -Quiet) { Write-Host "WSL memory cap: set in $wslCfg" -ForegroundColor Green } else { Write-Host "WSL memory cap: $wslCfg exists without a memory= line, left as is." -ForegroundColor Yellow }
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
>>"%SCRIPT%" echo Install-DirectMsi "Chrome Remote Desktop" "https://dl.google.com/dl/edgedl/chrome-remote-desktop/chromeremotedesktophost.msi" "${env:ProgramFiles(x86)}\Google\Chrome Remote Desktop"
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
>>"%SCRIPT%" echo         $asset = $release.assets ^| Where-Object { $_.name -match '^^DokanSetup_.*_x64\.msi$' } ^| Select-Object -First 1
>>"%SCRIPT%" echo         if ($asset) {
>>"%SCRIPT%" echo             $dokanMsi = "$env:TEMP\DokanSetup.msi"
>>"%SCRIPT%" echo             ^& curl.exe -fL -o $dokanMsi $asset.browser_download_url --silent --show-error
>>"%SCRIPT%" echo             $null = Invoke-CommandWithStatus -Label "Installing Dokan (msi)" -FilePath msiexec.exe -ArgumentList "/i", $dokanMsi, "/qn", "/norestart" -WatchProcess msiexec -WatchService msiserver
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
>>"%SCRIPT%" echo         if ($item.Length -lt 50000000) { return $false }
>>"%SCRIPT%" echo         $header = [System.IO.File]::ReadAllBytes($path)[0..1]
>>"%SCRIPT%" echo         if (($header[0] -ne 77) -or ($header[1] -ne 90)) { return $false }
>>"%SCRIPT%" echo         return ((Get-AuthenticodeSignature $path).Status -eq "Valid")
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
>>"%SCRIPT%" echo             $absolute = ([regex]::Matches($icePage, 'https://cdn\.icedrive\.net/static/apps/win/IcedriveSetup-v[\d.]+\.exe') ^| ForEach-Object { $_.Value }) ^| Select-Object -Unique
>>"%SCRIPT%" echo             if ($absolute) { $candidateUrls += $absolute }
>>"%SCRIPT%" echo             $relative = ([regex]::Matches($icePage, 'value="(win/IcedriveSetup-v[\d.]+\.exe)"') ^| ForEach-Object { $_.Groups[1].Value }) ^| Select-Object -Unique
>>"%SCRIPT%" echo             if ($relative) { $candidateUrls += ($relative ^| ForEach-Object { "https://cdn.icedrive.net/static/apps/$_" }) }
>>"%SCRIPT%" echo         } catch { }
>>"%SCRIPT%" echo         $candidateUrls += @("https://cdn.icedrive.net/static/apps/win/IcedriveSetup-v3.56.exe", "https://cdn.icedrive.net/static/apps/win/IcedriveSetup-v3.55.exe")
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
>>"%SCRIPT%" echo if (-not (Test-Path "$env:USERPROFILE\.wezterm.lua")) {
>>"%SCRIPT%" echo     $luaB64 = 'bG9jYWwgd2V6dGVybSA9IHJlcXVpcmUgJ3dlenRlcm0nCmxvY2FsIGNvbmZpZyA9IHdlenRlcm0uY29uZmlnX2J1aWxkZXIoKQoKY29uZmlnLnRlcm0gPSAneHRlcm0tMjU2Y29sb3InCmNvbmZpZy5zY3JvbGxiYWNrX2xpbmVzID0gMTAwMDAKCi0tIFVzZSBXZXpUZXJtJ3MgYnVuZGxlZCBKZXRCcmFpbnMgTW9ubyAobm8gTmVyZCBGb250IGluc3RhbGwgcmVxdWlyZWQpCi0tIFN3aXRjaCB0byAnSmV0QnJhaW5zTW9ubyBOZXJkIEZvbnQnIGFmdGVyIHJ1bm5pbmcgY2hvY28gaW5zdGFsbCBuZXJkLWZvbnRzLWpldGJyYWluc21vbm8KY29uZmlnLmZvbnQgPSB3ZXp0ZXJtLmZvbnQoJ0pldEJyYWlucyBNb25vJykKY29uZmlnLmZvbnRfc2l6ZSA9IDEyLjAKCmNvbmZpZy5jb2xvcl9zY2hlbWUgPSAnQ2F0cHB1Y2NpbiBNb2NoYScKY29uZmlnLndpbmRvd19iYWNrZ3JvdW5kX29wYWNpdHkgPSAwLjk1CmNvbmZpZy50ZXh0X2JhY2tncm91bmRfb3BhY2l0eSA9IDEuMApjb25maWcud2luZG93X2RlY29yYXRpb25zID0gJ1JFU0laRScKCmNvbmZpZy5hdWRpYmxlX2JlbGwgPSAnRGlzYWJsZWQnCmNvbmZpZy52aXN1YWxfYmVsbCA9IHsKICBmYWRlX2luX2R1cmF0aW9uX21zID0gNzUsCiAgZmFkZV9vdXRfZHVyYXRpb25fbXMgPSA3NSwKICB0YXJnZXQgPSAnQ3Vyc29yQ29sb3InLAp9CgotLSBEZWZhdWx0IHRvIFBTNyBpZiBpbnN0YWxsZWQsIGZhbGwgYmFjayB0byBQUzUKbG9jYWwgcHdzaCA9ICdDOlxcUHJvZ3JhbSBGaWxlc1xcUG93ZXJTaGVsbFxcN1xccHdzaC5leGUnCmxvY2FsIGRlZmF1bHRfc2hlbGwKbG9jYWwgZiA9IGlvLm9wZW4ocHdzaCwgJ3InKQppZiBmIHRoZW4KICBmOmNsb3NlKCkKICBkZWZhdWx0X3NoZWxsID0geyBwd3NoLCAnLU5vTG9nbycgfQplbHNlCiAgZGVmYXVsdF9zaGVsbCA9IHsgJ3Bvd2Vyc2hlbGwuZXhlJywgJy1Ob0xvZ28nIH0KZW5kCmNvbmZpZy5kZWZhdWx0X3Byb2cgPSBkZWZhdWx0X3NoZWxsCgpjb25maWcubGF1bmNoX21lbnUgPSB7CiAgeyBsYWJlbCA9ICdQb3dlclNoZWxsIDcnLCAgYXJncyA9IHsgcHdzaCwgJy1Ob0xvZ28nIH0gfSwKICB7IGxhYmVsID0gJ1Bvd2VyU2hlbGwgNScsICBhcmdzID0geyAncG93ZXJzaGVsbC5leGUnLCAnLU5vTG9nbycgfSB9LAogIHsgbGFiZWwgPSAnQ01EJywgICAgICAgICAgIGFyZ3MgPSB7ICdjbWQuZXhlJyB9IH0sCiAgeyBsYWJlbCA9ICdHaXQgQmFzaCcsICAgICAgYXJncyA9IHsgJ0M6XFxQcm9ncmFtIEZpbGVzXFxHaXRcXGJpblxcYmFzaC5leGUnLCAnLWknLCAnLWwnIH0gfSwKICB7IGxhYmVsID0gJ1dTTCcsICAgICAgICAgICBhcmdzID0geyAnd3NsLmV4ZScgfSB9LAp9Cgpjb25maWcua2V5cyA9IHsKICB7IGtleSA9ICd0JywgbW9kcyA9ICdDVFJMfFNISUZUJywgYWN0aW9uID0gd2V6dGVybS5hY3Rpb24uU3Bhd25UYWIgJ0N1cnJlbnRQYW5lRG9tYWluJyB9LAogIHsga2V5ID0gJ3cnLCBtb2RzID0gJ0NUUkx8U0hJRlQnLCBhY3Rpb24gPSB3ZXp0ZXJtLmFjdGlvbi5DbG9zZUN1cnJlbnRUYWIgeyBjb25maXJtID0gZmFsc2UgfSB9LAogIHsga2V5ID0gJ2QnLCBtb2RzID0gJ0NUUkx8U0hJRlQnLCBhY3Rpb24gPSB3ZXp0ZXJtLmFjdGlvbi5TcGxpdEhvcml6b250YWwgeyBkb21haW4gPSAnQ3VycmVudFBhbmVEb21haW4nIH0gfSwKICB7IGtleSA9ICdlJywgbW9kcyA9ICdDVFJMfFNISUZUJywgYWN0aW9uID0gd2V6dGVybS5hY3Rpb24uU3BsaXRWZXJ0aWNhbCAgIHsgZG9tYWluID0gJ0N1cnJlbnRQYW5lRG9tYWluJyB9IH0sCiAgeyBrZXkgPSAnTGVmdEFycm93JywgIG1vZHMgPSAnQ1RSTHxTSElGVCcsIGFjdGlvbiA9IHdlenRlcm0uYWN0aW9uLkFjdGl2YXRlUGFuZURpcmVjdGlvbiAnTGVmdCcgfSwKICB7IGtleSA9ICdSaWdodEFycm93JywgbW9kcyA9ICdDVFJMfFNISUZUJywgYWN0aW9uID0gd2V6dGVybS5hY3Rpb24uQWN0aXZhdGVQYW5lRGlyZWN0aW9uICdSaWdodCcgfSwKICB7IGtleSA9ICdVcEFycm93JywgICAgbW9kcyA9ICdDVFJMfFNISUZUJywgYWN0aW9uID0gd2V6dGVybS5hY3Rpb24uQWN0aXZhdGVQYW5lRGlyZWN0aW9uICdVcCcgfSwKICB7IGtleSA9ICdEb3duQXJyb3cnLCAgbW9kcyA9ICdDVFJMfFNISUZUJywgYWN0aW9uID0gd2V6dGVybS5hY3Rpb24uQWN0aXZhdGVQYW5lRGlyZWN0aW9uICdEb3duJyB9LAp9CgpyZXR1cm4gY29uZmln'
>>"%SCRIPT%" echo     $luaContent = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($luaB64))
>>"%SCRIPT%" echo     try { [System.IO.File]::WriteAllText("$env:USERPROFILE\.wezterm.lua", $luaContent, [System.Text.Encoding]::UTF8) } catch { Write-Host ".wezterm.lua: $($_.Exception.Message)" -ForegroundColor Yellow }
>>"%SCRIPT%" echo     if ((Test-Path -LiteralPath "$env:USERPROFILE\.wezterm.lua") -and ((Get-Item -LiteralPath "$env:USERPROFILE\.wezterm.lua").Length -gt 0)) { Write-Host ".wezterm.lua written to $env:USERPROFILE" -ForegroundColor Green }
>>"%SCRIPT%" echo     else { Write-Host ".wezterm.lua was not written." -ForegroundColor Red; Add-Failure '.wezterm.lua' }
>>"%SCRIPT%" echo } else { Write-Host ".wezterm.lua already exists, skipping..." -ForegroundColor Yellow }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host "Configuring PowerShell profile for WezTerm notifications..." -ForegroundColor Cyan
>>"%SCRIPT%" echo # Both profiles: this script runs in 5.1 ($PROFILE = Documents\WindowsPowerShell\...), but WezTerm
>>"%SCRIPT%" echo # opens pwsh 7 by default, which reads Documents\PowerShell\... - only the 5.1 one used to get the
>>"%SCRIPT%" echo # block, so the bell never rang in the default shell. (In pwsh the WinRT toast type is not
>>"%SCRIPT%" echo # available; the block's try/catch skips it and the bell, which makes WezTerm flash, still rings.)
>>"%SCRIPT%" echo $docsRoot = [Environment]::GetFolderPath('MyDocuments')
>>"%SCRIPT%" echo foreach ($profilePath in @((Join-Path $docsRoot 'WindowsPowerShell\Microsoft.PowerShell_profile.ps1'), (Join-Path $docsRoot 'PowerShell\Microsoft.PowerShell_profile.ps1'))) {
>>"%SCRIPT%" echo $PROFILE = $profilePath
>>"%SCRIPT%" echo if (-not (Test-Path $PROFILE)) { New-Item -Path $PROFILE -ItemType File -Force ^| Out-Null }
>>"%SCRIPT%" echo $profileContent = Get-Content $PROFILE -Raw -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo if ($profileContent -notmatch '# WezTerm bell notification') {
>>"%SCRIPT%" echo     $profB64 = 'CiMgV2V6VGVybSBiZWxsIG5vdGlmaWNhdGlvbgokZ2xvYmFsOl9XZXpQcm9tcHRUaW1lciA9ICRudWxsCiRnbG9iYWw6X1dlek9yaWdQcm9tcHQgPSBHZXQtSXRlbSBmdW5jdGlvbjpwcm9tcHQgLUVycm9yQWN0aW9uIFNpbGVudGx5Q29udGludWUKCiRmdW5jdGlvbjpwcm9tcHQgPSB7CiAgICAkbGFzdEV4aXQgPSAkTEFTVEVYSVRDT0RFCiAgICBpZiAoJGdsb2JhbDpfV2V6UHJvbXB0VGltZXIgLW5lICRudWxsKSB7CiAgICAgICAgJGVsYXBzZWQgPSAoR2V0LURhdGUpIC0gJGdsb2JhbDpfV2V6UHJvbXB0VGltZXIKICAgICAgICBpZiAoJGVsYXBzZWQuVG90YWxTZWNvbmRzIC1nZSAxMCkgewogICAgICAgICAgICBbQ29uc29sZV06OldyaXRlKCJgYSIpCiAgICAgICAgICAgICR4bWwgPSAkbnVsbAogICAgICAgICAgICAkdG9hc3QgPSAkbnVsbAogICAgICAgICAgICB0cnkgewogICAgICAgICAgICAgICAgJGFwcElkID0gJ3sxQUMxNEU3Ny0wMkU3LTRFNUQtQjc0NC0yRUIxQUU1MTk4Qjd9XFdpbmRvd3NQb3dlclNoZWxsXHYxLjBccG93ZXJzaGVsbC5leGUnCiAgICAgICAgICAgICAgICAkc3RhdHVzID0gaWYgKCRsYXN0RXhpdCAtZXEgMCkgeyAnZmluaXNoZWQnIH0gZWxzZSB7ICJmYWlsZWQgKGV4aXQgJGxhc3RFeGl0KSIgfQogICAgICAgICAgICAgICAgJG1zZyA9ICJDb21tYW5kICRzdGF0dXMgYWZ0ZXIgJChbaW50XSRlbGFwc2VkLlRvdGFsU2Vjb25kcylzIgogICAgICAgICAgICAgICAgJHhtbCA9IFtXaW5kb3dzLkRhdGEuWG1sLkRvbS5YbWxEb2N1bWVudCwgV2luZG93cy5EYXRhLlhtbC5Eb20sIENvbnRlbnRUeXBlPVdpbmRvd3NSdW50aW1lXTo6bmV3KCkKICAgICAgICAgICAgICAgICR4bWwuTG9hZFhtbCgiPHRvYXN0Pjx2aXN1YWw+PGJpbmRpbmcgdGVtcGxhdGU9J1RvYXN0VGV4dDAxJz48dGV4dCBpZD0nMSc+JG1zZzwvdGV4dD48L2JpbmRpbmc+PC92aXN1YWw+PC90b2FzdD4iKQogICAgICAgICAgICAgICAgJHRvYXN0ID0gW1dpbmRvd3MuVUkuTm90aWZpY2F0aW9ucy5Ub2FzdE5vdGlmaWNhdGlvbiwgV2luZG93cy5VSS5Ob3RpZmljYXRpb25zLCBDb250ZW50VHlwZT1XaW5kb3dzUnVudGltZV06Om5ldygkeG1sKQogICAgICAgICAgICAgICAgW1dpbmRvd3MuVUkuTm90aWZpY2F0aW9ucy5Ub2FzdE5vdGlmaWNhdGlvbk1hbmFnZXIsIFdpbmRvd3MuVUkuTm90aWZpY2F0aW9ucywgQ29udGVudFR5cGU9V2luZG93c1J1bnRpbWVdOjpDcmVhdGVUb2FzdE5vdGlmaWVyKCRhcHBJZCkuU2hvdygkdG9hc3QpCiAgICAgICAgICAgIH0gY2F0Y2ggewogICAgICAgICAgICAgICAgdHJ5IHsKICAgICAgICAgICAgICAgICAgICBpZiAoJHRvYXN0KSB7CiAgICAgICAgICAgICAgICAgICAgICAgICRhcHBJZDIgPSAnTWljcm9zb2Z0LldpbmRvd3NUZXJtaW5hbF84d2VreWIzZDhiYndlIUFwcCcKICAgICAgICAgICAgICAgICAgICAgICAgW1dpbmRvd3MuVUkuTm90aWZpY2F0aW9ucy5Ub2FzdE5vdGlmaWNhdGlvbk1hbmFnZXIsIFdpbmRvd3MuVUkuTm90aWZpY2F0aW9ucywgQ29udGVudFR5cGU9V2luZG93c1J1bnRpbWVdOjpDcmVhdGVUb2FzdE5vdGlmaWVyKCRhcHBJZDIpLlNob3coJHRvYXN0KQogICAgICAgICAgICAgICAgICAgIH0KICAgICAgICAgICAgICAgIH0gY2F0Y2ggeyB9CiAgICAgICAgICAgIH0KICAgICAgICB9CiAgICB9CiAgICAkZ2xvYmFsOl9XZXpQcm9tcHRUaW1lciA9IEdldC1EYXRlCiAgICAkZ2xvYmFsOkxBU1RFWElUQ09ERSA9ICRsYXN0RXhpdAogICAgaWYgKCRnbG9iYWw6X1dlek9yaWdQcm9tcHQpIHsgJiAkZ2xvYmFsOl9XZXpPcmlnUHJvbXB0IH0gZWxzZSB7ICJQUyAkKCRleGVjdXRpb25Db250ZXh0LlNlc3Npb25TdGF0ZS5QYXRoLkN1cnJlbnRMb2NhdGlvbikkKCc+JyAqICgkbmVzdGVkUHJvbXB0TGV2ZWwgKyAxKSkgIiB9Cn0='
>>"%SCRIPT%" echo     $profBlock = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($profB64))
>>"%SCRIPT%" echo     Add-Content -Path $PROFILE -Value $profBlock -Encoding UTF8
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo if ((Get-Content $PROFILE -Raw -ErrorAction SilentlyContinue) -match '# WezTerm bell notification') { Write-Host "WezTerm notification block in $PROFILE" -ForegroundColor Green }
>>"%SCRIPT%" echo else { Write-Host "WezTerm notification block is NOT in $PROFILE" -ForegroundColor Red; Add-Failure "PowerShell profile $PROFILE" }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Resolved, not hardcoded: winget's package folder name carries a source suffix that can change.
>>"%SCRIPT%" echo $rufusExe = Get-ChildItem -Path (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages\Rufus.Rufus_*\rufus*.exe') -ErrorAction SilentlyContinue ^| Select-Object -First 1 -ExpandProperty FullName
>>"%SCRIPT%" echo if ($rufusExe) {
>>"%SCRIPT%" echo     $rufusShortcut = Join-Path ([Environment]::GetFolderPath('Desktop')) "Rufus.lnk"
>>"%SCRIPT%" echo     $wshShell = New-Object -ComObject WScript.Shell
>>"%SCRIPT%" echo     $shortcut = $wshShell.CreateShortcut($rufusShortcut)
>>"%SCRIPT%" echo     $shortcut.TargetPath = $rufusExe
>>"%SCRIPT%" echo     $shortcut.WorkingDirectory = Split-Path $rufusExe
>>"%SCRIPT%" echo     $shortcut.IconLocation = "$rufusExe,0"
>>"%SCRIPT%" echo     $shortcut.Save()
>>"%SCRIPT%" echo     if (Test-Path -LiteralPath $rufusShortcut) { Write-Host "Rufus desktop shortcut created." -ForegroundColor Green } else { Write-Host "Rufus desktop shortcut was not created." -ForegroundColor Red; Add-Failure 'Rufus desktop shortcut' }
>>"%SCRIPT%" echo } elseif (Test-WingetApp 'Rufus.Rufus') { Write-Host "Rufus is installed but rufus*.exe was not found in the winget package folder." -ForegroundColor Red; Add-Failure 'Rufus desktop shortcut' }
>>"%SCRIPT%" echo else { Write-Host "Rufus is not installed (see the winget failures above); no shortcut." -ForegroundColor Yellow }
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
>>"%SCRIPT%" echo     try { irm https://claude.ai/install.ps1 ^| iex } catch { Write-Host "Claude Code install error: $($_.Exception.Message)" -ForegroundColor Yellow }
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
>>"%SCRIPT%" echo # WSL and the Ubuntu distro belong to 0-init-prereqs.bat (installed and verified there). This
>>"%SCRIPT%" echo # script used to run its own unchecked `wsl --install` too; it only checks now.
>>"%SCRIPT%" echo $wslReady = $false
>>"%SCRIPT%" echo $wslSkipReason = $null
>>"%SCRIPT%" echo $linuxDistros = @()
>>"%SCRIPT%" echo if (Get-Command wsl -ErrorAction SilentlyContinue) {
>>"%SCRIPT%" echo     try {
>>"%SCRIPT%" echo         $wslDistros = ^& wsl -l -q 2^>$null
>>"%SCRIPT%" echo         $linuxDistros = @($wslDistros ^| ForEach-Object { ($_.ToString() -replace '\x00', '').Trim() } ^| Where-Object { $_ -and $_ -notmatch '^^docker-desktop(-data)?$' })
>>"%SCRIPT%" echo         if ($linuxDistros.Count -gt 0) { $wslReady = $true } else { $wslSkipReason = "No Linux WSL distro is installed yet" }
>>"%SCRIPT%" echo     } catch { $wslSkipReason = "WSL check failed: $($_.Exception.Message)" }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo if ($wslReady) {
>>"%SCRIPT%" echo     $wslDistro = $linuxDistros ^| Select-Object -First 1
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
>>"%SCRIPT%" echo     else { Write-Host "$wslSkipReason - run 0-init-prereqs.bat first; Claude Code in WSL was NOT installed." -ForegroundColor Red; Add-Failure 'Claude Code (WSL): no Linux distro - run 0-init-prereqs.bat' }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host ""
>>"%SCRIPT%" echo if ($failures.Count -gt 0) {
>>"%SCRIPT%" echo     Write-Host "Windows setup finished with failures: $($failures -join ', ')" -ForegroundColor Red
>>"%SCRIPT%" echo     Write-Host "Re-run this script to retry them." -ForegroundColor Yellow
>>"%SCRIPT%" echo     exit 1
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo Write-Host "All done! Restart your computer if WSL was just installed." -ForegroundColor Green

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
