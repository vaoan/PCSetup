@echo off
if /I "%PCSETUP_CI%"=="1" goto :after_admin_check
:: Auto-elevate to Administrator
powershell -NoProfile -ExecutionPolicy Bypass -Command "$p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent()); if ($p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { exit 0 } else { exit 1 }" >nul 2>&1
if %errorlevel% neq 0 (
    powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process '%~f0' -Verb RunAs"
    exit /b
)
:after_admin_check

SETLOCAL

if "%PCSETUP_CI%"=="1" (
    echo SKIP: CI mode - skipping games setup
    exit /b 0
)

:: Windows PowerShell must not inherit PowerShell 7's PSModulePath. If it does, it finds
:: the Core-only copies of Microsoft.PowerShell.Utility/Security first and refuses to load
:: them, so Get-FileHash disappears and every Scoop install dies with "URL ... is not valid".
:: Clearing it here (inside SETLOCAL) makes powershell.exe rebuild its own default.
set "PSModulePath="

SET SCRIPT=%TEMP%\temp-games-setup.ps1
if exist "%SCRIPT%" del "%SCRIPT%" >nul

>"%SCRIPT%" echo if (Test-Path -LiteralPath "%~dp0sources\start-log.ps1") { . "%~dp0sources\start-log.ps1" }
>>"%SCRIPT%" echo # PATH as a fresh logon sees it (run-all.bat's one cmd process predates step 0's installs).
>>"%SCRIPT%" echo $env:Path = (@([Environment]::GetEnvironmentVariable('Path', 'Machine'), [Environment]::GetEnvironmentVariable('Path', 'User'), $env:Path) -join ';')
>>"%SCRIPT%" echo [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
>>"%SCRIPT%" echo $failures = New-Object System.Collections.ArrayList
>>"%SCRIPT%" echo # One-line live status for long native commands (installers, npm). Shared with
>>"%SCRIPT%" echo # sources\init-prereqs.ps1 - see sources\status-line.ps1.
>>"%SCRIPT%" echo . "%~dp0sources\status-line.ps1"
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host "Installing game-related applications..." -ForegroundColor Cyan
>>"%SCRIPT%" echo Write-Host ""
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo if (-not (Get-Command scoop -ErrorAction SilentlyContinue)) {
>>"%SCRIPT%" echo     Write-Host "Scoop is missing. Run 0-init-prereqs.bat first." -ForegroundColor Red
>>"%SCRIPT%" echo     exit 1
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Exact install test. Parsing "scoop list" text needs a regex whose ^^ anchor does not
>>"%SCRIPT%" echo # survive being echoed out of a batch file; "scoop prefix" just exits non-zero instead.
>>"%SCRIPT%" echo function Test-ScoopApp([string]$package) {
>>"%SCRIPT%" echo     # 6^> too: Scoop reports "Could not find app path" via Write-Host, so 2^> alone
>>"%SCRIPT%" echo     # leaves a scary-looking line on the console for every not-yet-installed app.
>>"%SCRIPT%" echo     $prefix = ^& scoop prefix $package 2^>$null 6^>$null
>>"%SCRIPT%" echo     return ($LASTEXITCODE -eq 0 -and $prefix -and (Test-Path $prefix))
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo function Add-ScoopBucket([string]$bucket) {
>>"%SCRIPT%" echo     $names = @(^& scoop bucket list 2^>$null ^| ForEach-Object { $_.Name })
>>"%SCRIPT%" echo     if ($names -contains $bucket) { return $true }
>>"%SCRIPT%" echo     Write-Host "Adding Scoop bucket: $bucket" -ForegroundColor Cyan
>>"%SCRIPT%" echo     ^& scoop bucket add $bucket
>>"%SCRIPT%" echo     # Verify by listing again: a failed add used to show up only as three install failures later.
>>"%SCRIPT%" echo     if (@(^& scoop bucket list 2^>$null ^| ForEach-Object { $_.Name }) -contains $bucket) { return $true }
>>"%SCRIPT%" echo     Write-Host "Scoop bucket $bucket is not listed after 'scoop bucket add'." -ForegroundColor Red
>>"%SCRIPT%" echo     $null = $failures.Add("Scoop bucket $bucket")
>>"%SCRIPT%" echo     return $false
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo function Install-ScoopApp([string]$package, [string]$displayName, [string]$bucket) {
>>"%SCRIPT%" echo     if (Test-ScoopApp $package) { Write-Host "$displayName already installed, skipping..." -ForegroundColor Yellow; return }
>>"%SCRIPT%" echo     Write-Host "Installing $displayName via Scoop..." -ForegroundColor Cyan
>>"%SCRIPT%" echo     $spec = if ($bucket) { "$bucket/$package" } else { $package }
>>"%SCRIPT%" echo     try { ^& scoop install $spec } catch { Write-Host "$displayName install error: $($_.Exception.Message)" -ForegroundColor Yellow }
>>"%SCRIPT%" echo     if (Test-ScoopApp $package) { Write-Host "$displayName installed." -ForegroundColor Green }
>>"%SCRIPT%" echo     else { Write-Host "$displayName FAILED to install." -ForegroundColor Red; $null = $failures.Add($displayName) }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Without winget, `winget list` throws CommandNotFound and leaves $LASTEXITCODE at the previous
>>"%SCRIPT%" echo # native call (scoop prefix, 0), so missing apps read as "already installed". Check winget first.
>>"%SCRIPT%" echo $wingetReady = [bool](Get-Command winget -ErrorAction SilentlyContinue)
>>"%SCRIPT%" echo if (-not $wingetReady) { Write-Host "winget is missing (App Installer); the winget apps below cannot be installed." -ForegroundColor Red }
>>"%SCRIPT%" echo function Test-WingetApp([string]$id) {
>>"%SCRIPT%" echo     if (-not $wingetReady) { return $false }
>>"%SCRIPT%" echo     ^& winget list --id $id -e --accept-source-agreements ^> $null 2^>^&1
>>"%SCRIPT%" echo     return ($LASTEXITCODE -eq 0)
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Same grace period as 2-setup-windows.bat: an installer that hands off to an updater is not
>>"%SCRIPT%" echo # registered the instant it returns.
>>"%SCRIPT%" echo function Wait-InstalledCheck([scriptblock]$check, [int]$seconds = 90) {
>>"%SCRIPT%" echo     $deadline = (Get-Date).AddSeconds($seconds)
>>"%SCRIPT%" echo     while ($true) {
>>"%SCRIPT%" echo         if (^& $check) { return $true }
>>"%SCRIPT%" echo         if ((Get-Date) -gt $deadline) { return $false }
>>"%SCRIPT%" echo         Start-Sleep -Seconds 5
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo function Install-WingetApp([string]$id, [string]$displayName) {
>>"%SCRIPT%" echo     if (-not $wingetReady) { Write-Host "$displayName FAILED: winget is missing." -ForegroundColor Red; $null = $failures.Add($displayName); return }
>>"%SCRIPT%" echo     if (Test-WingetApp $id) { Write-Host "$displayName already installed, skipping..." -ForegroundColor Yellow; return }
>>"%SCRIPT%" echo     Write-Host "Installing $displayName via winget..." -ForegroundColor Cyan
>>"%SCRIPT%" echo     $null = Invoke-CommandWithStatus -Label "Installing $displayName (winget)" -FilePath winget.exe -ArgumentList "install", "--id", $id, "-e", "--silent", "--accept-package-agreements", "--accept-source-agreements", "--disable-interactivity" -WatchProcess msiexec -WatchService msiserver
>>"%SCRIPT%" echo     if (Wait-InstalledCheck { Test-WingetApp $id }) { Write-Host "$displayName installed." -ForegroundColor Green }
>>"%SCRIPT%" echo     else { Write-Host "$displayName FAILED to install." -ForegroundColor Red; $null = $failures.Add($displayName) }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # steam/epic-games-launcher/prismlauncher live in the "games" bucket, which
>>"%SCRIPT%" echo # 0-init-prereqs.bat does not add. Without it Scoop cannot resolve them at all.
>>"%SCRIPT%" echo $null = Add-ScoopBucket "games"
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Install game platforms via Scoop. Java is installed by 0-init-prereqs.bat.
>>"%SCRIPT%" echo # Bucket-qualified: "steam" also exists in the versions bucket, and an ambiguous
>>"%SCRIPT%" echo # name makes Scoop pick whichever bucket sorts first.
>>"%SCRIPT%" echo # A Steam installed by hand (the normal case: it is the first thing people download) must win.
>>"%SCRIPT%" echo # Installing the Scoop copy next to it left two Steams on 2026-11-18 - the registered one in
>>"%SCRIPT%" echo # Program Files (x86), with the games, and an empty one under scoop that scripts 8 and 10
>>"%SCRIPT%" echo # then resolved first, so the Defender exclusion and the icon fix went to the wrong folder.
>>"%SCRIPT%" echo $steamOther = @("${env:ProgramFiles(x86)}\Steam\steam.exe", "$env:ProgramFiles\Steam\steam.exe", ([string](Get-ItemProperty -Path 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue).SteamExe -replace '/', '\')) ^| Where-Object { $_ -and $_ -notmatch '\\scoop\\' -and (Test-Path -LiteralPath $_) } ^| Select-Object -First 1
>>"%SCRIPT%" echo if ($steamOther -and -not (Test-ScoopApp "steam")) { Write-Host "Steam already installed at $steamOther, not adding a Scoop copy." -ForegroundColor Yellow }
>>"%SCRIPT%" echo else { Install-ScoopApp "steam" "Steam" "games" }
>>"%SCRIPT%" echo Install-ScoopApp "epic-games-launcher" "Epic Games Launcher" "games"
>>"%SCRIPT%" echo Install-ScoopApp "prismlauncher" "Prism Launcher" "games"
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Install-WingetApp "Overwolf.CurseForge" "CurseForge"
>>"%SCRIPT%" echo Install-WingetApp "goatcorp.XIVLauncher" "XIVLauncher"
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # NCSOFT's PURPLE launcher (purple.plaync.com/download). Installed by winget (Nullsoft, so
>>"%SCRIPT%" echo # --silent passes /S; no dialog, nothing launched) but NOT verified by it: the uninstall
>>"%SCRIPT%" echo # entry it writes (Purple_plaync) has no DisplayVersion, so "winget list --id NCSoft.Purple"
>>"%SCRIPT%" echo # never finds it and Install-WingetApp would report a good install as failed every run.
>>"%SCRIPT%" echo function Get-PurpleLauncher {
>>"%SCRIPT%" echo     $dirs = @()
>>"%SCRIPT%" echo     $loc = (Get-ItemProperty -Path 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\Purple_plaync' -ErrorAction SilentlyContinue).InstallLocation
>>"%SCRIPT%" echo     if ($loc) { $dirs += $loc }
>>"%SCRIPT%" echo     $dirs += "${env:ProgramFiles(x86)}\NC\Purple"
>>"%SCRIPT%" echo     foreach ($d in $dirs) { $exe = Join-Path $d 'PurpleLauncher.exe'; if (Test-Path -LiteralPath $exe) { return $exe } }
>>"%SCRIPT%" echo     return $null
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo if (Get-PurpleLauncher) { Write-Host "PURPLE (NCSOFT) already installed, skipping..." -ForegroundColor Yellow }
>>"%SCRIPT%" echo elseif (-not $wingetReady) { Write-Host "PURPLE (NCSOFT) FAILED: winget is missing." -ForegroundColor Red; $null = $failures.Add("PURPLE (NCSOFT)") }
>>"%SCRIPT%" echo else {
>>"%SCRIPT%" echo     Write-Host "Installing PURPLE (NCSOFT) via winget..." -ForegroundColor Cyan
>>"%SCRIPT%" echo     $null = Invoke-CommandWithStatus -Label "Installing PURPLE (winget)" -FilePath winget.exe -ArgumentList "install", "--id", "NCSoft.Purple", "-e", "--silent", "--accept-package-agreements", "--accept-source-agreements", "--disable-interactivity"
>>"%SCRIPT%" echo     if (Wait-InstalledCheck { [bool](Get-PurpleLauncher) }) { Write-Host "PURPLE (NCSOFT) installed." -ForegroundColor Green }
>>"%SCRIPT%" echo     else { Write-Host "PURPLE (NCSOFT) FAILED to install." -ForegroundColor Red; $null = $failures.Add("PURPLE (NCSOFT)") }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # FFXIV TexTools (Modding Tool) - not on any package manager
>>"%SCRIPT%" echo $ttPath = "$env:LOCALAPPDATA\TexTools"
>>"%SCRIPT%" echo # Install_TexTools.exe (back as a release asset since v3.1.1.7) installs to
>>"%SCRIPT%" echo # "C:\Program Files\FFXIV TexTools\FFXIV_TexTools\", not to the zip folder below. Checking only
>>"%SCRIPT%" echo # the zip folder reported a good install as FAILED and reinstalled it on every run.
>>"%SCRIPT%" echo function Get-TexToolsExe {
>>"%SCRIPT%" echo     $dirs = @($ttPath, "$env:ProgramFiles\FFXIV TexTools\FFXIV_TexTools")
>>"%SCRIPT%" echo     foreach ($k in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*') {
>>"%SCRIPT%" echo         foreach ($e in @(Get-ItemProperty -Path $k -ErrorAction SilentlyContinue ^| Where-Object { $_.DisplayName -like '*TexTools*' -and $_.InstallLocation })) { $loc = $e.InstallLocation.Trim('"'); $dirs += $loc; $dirs += (Join-Path $loc 'FFXIV_TexTools') }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     foreach ($d in $dirs) { $exe = Join-Path $d 'FFXIV_TexTools.exe'; if (Test-Path -LiteralPath $exe) { return $exe } }
>>"%SCRIPT%" echo     return $null
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo if (Get-TexToolsExe) { Write-Host "TexTools already installed ($(Get-TexToolsExe)), skipping..." -ForegroundColor Yellow }
>>"%SCRIPT%" echo else {
>>"%SCRIPT%" echo     Write-Host "Installing TexTools..." -ForegroundColor Cyan
>>"%SCRIPT%" echo     try {
>>"%SCRIPT%" echo         $ttRel = Invoke-RestMethod "https://api.github.com/repos/TexTools/FFXIV_TexTools_UI/releases/latest" -Headers @{ "User-Agent" = "PCSetup" }
>>"%SCRIPT%" echo         # Releases since v3.1.1.3b ship the portable zip only - the installer asset is gone,
>>"%SCRIPT%" echo         # so fall back to extracting the zip (it has no top-level folder) rather than
>>"%SCRIPT%" echo         # handing curl an empty URL.
>>"%SCRIPT%" echo         $ttInst = $ttRel.assets ^| Where-Object { $_.name -like "Install_TexTools*.exe" } ^| Select-Object -First 1
>>"%SCRIPT%" echo         if ($ttInst) {
>>"%SCRIPT%" echo             $ttFile = "$env:TEMP\Install_TexTools.exe"
>>"%SCRIPT%" echo             curl.exe -L --progress-bar -o $ttFile $ttInst.browser_download_url
>>"%SCRIPT%" echo             $null = Invoke-CommandWithStatus -Label "Installing TexTools" -FilePath $ttFile -ArgumentList "/S"
>>"%SCRIPT%" echo         } else {
>>"%SCRIPT%" echo             $ttZipAsset = $ttRel.assets ^| Where-Object { $_.name -like "*.zip" } ^| Select-Object -First 1
>>"%SCRIPT%" echo             if (-not $ttZipAsset) { throw "No TexTools installer or zip asset in release $($ttRel.tag_name)" }
>>"%SCRIPT%" echo             $ttZip = "$env:TEMP\FFXIV_TexTools.zip"
>>"%SCRIPT%" echo             curl.exe -L --progress-bar -o $ttZip $ttZipAsset.browser_download_url
>>"%SCRIPT%" echo             New-Item -ItemType Directory -Path $ttPath -Force ^| Out-Null
>>"%SCRIPT%" echo             Expand-Archive -Path $ttZip -DestinationPath $ttPath -Force
>>"%SCRIPT%" echo             Remove-Item $ttZip -Force -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo     } catch { Write-Host "TexTools install error: $($_.Exception.Message)" -ForegroundColor Yellow }
>>"%SCRIPT%" echo     if (Wait-InstalledCheck { [bool](Get-TexToolsExe) } 30) { Write-Host "TexTools installed: $(Get-TexToolsExe)" -ForegroundColor Green }
>>"%SCRIPT%" echo     else { Write-Host "TexTools FAILED to install." -ForegroundColor Red; $null = $failures.Add("TexTools") }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # FFLogs Uploader - not on any package manager. Its electron-builder installer lands in
>>"%SCRIPT%" echo # "Programs\FF Logs Uploader"; checking only the old paths re-downloaded 178 MB every run.
>>"%SCRIPT%" echo # Checked by the executable, not the folder: an empty or half-written folder counted as installed
>>"%SCRIPT%" echo # and was never retried. "FF Logs Uploader.exe" is what the installer writes (seen 2026-11-30).
>>"%SCRIPT%" echo function Get-FFLogsExe {
>>"%SCRIPT%" echo     foreach ($d in @("$env:LOCALAPPDATA\Programs\FF Logs Uploader", "$env:LOCALAPPDATA\Programs\fflogs", "$env:LOCALAPPDATA\FFLogs")) {
>>"%SCRIPT%" echo         $exe = Get-ChildItem -LiteralPath $d -Filter '*.exe' -ErrorAction SilentlyContinue ^| Where-Object { $_.Name -notlike 'Uninstall*' } ^| Select-Object -First 1
>>"%SCRIPT%" echo         if ($exe) { return $exe.FullName }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     return $null
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo if (Get-FFLogsExe) { Write-Host "FFLogs already installed, skipping..." -ForegroundColor Yellow }
>>"%SCRIPT%" echo else {
>>"%SCRIPT%" echo     Write-Host "Installing FFLogs Uploader..." -ForegroundColor Cyan
>>"%SCRIPT%" echo     try {
>>"%SCRIPT%" echo         $ffRel = Invoke-RestMethod "https://api.github.com/repos/RPGLogs/Uploaders-fflogs/releases/latest" -Headers @{ "User-Agent" = "PCSetup" }
>>"%SCRIPT%" echo         $ffAsset = $ffRel.assets ^| Where-Object { $_.name -like "*.exe" } ^| Select-Object -First 1
>>"%SCRIPT%" echo         if (-not $ffAsset) { throw "No FFLogs installer asset in release $($ffRel.tag_name)" }
>>"%SCRIPT%" echo         $ffFile = "$env:TEMP\FFLogs-Setup.exe"
>>"%SCRIPT%" echo         curl.exe -L --progress-bar -o $ffFile $ffAsset.browser_download_url
>>"%SCRIPT%" echo         $null = Invoke-CommandWithStatus -Label "Installing FFLogs Uploader" -FilePath $ffFile -ArgumentList "/S"
>>"%SCRIPT%" echo     } catch { Write-Host "FFLogs install error: $($_.Exception.Message)" -ForegroundColor Yellow }
>>"%SCRIPT%" echo     if (Wait-InstalledCheck { [bool](Get-FFLogsExe) } 60) { Write-Host "FFLogs Uploader installed: $(Get-FFLogsExe)" -ForegroundColor Green }
>>"%SCRIPT%" echo     else { Write-Host "FFLogs Uploader FAILED to install." -ForegroundColor Red; $null = $failures.Add("FFLogs Uploader") }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host ""
>>"%SCRIPT%" echo if ($failures.Count -gt 0) {
>>"%SCRIPT%" echo     Write-Host "Game setup finished with failures: $($failures -join ', ')" -ForegroundColor Red
>>"%SCRIPT%" echo     exit 1
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo Write-Host "Game setup complete!" -ForegroundColor Green

powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%"
set "GAMES_EXIT=%errorlevel%"
del "%SCRIPT%" >nul 2>&1
ENDLOCAL & exit /b %GAMES_EXIT%
