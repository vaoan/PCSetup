@echo off
if /I "%PCSETUP_GENERATE_ONLY%"=="1" goto :after_admin_check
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
>>"%SCRIPT%" echo # Invoke-UserUninstall: removes a per-user copy with this elevated process's own rights (no UAC prompt).
>>"%SCRIPT%" echo . "%~dp0sources\winget-scope.ps1"
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host "Installing game-related applications..." -ForegroundColor Cyan
>>"%SCRIPT%" echo Write-Host ""
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Scoop is only used here to find (and retire) old portable copies, so it is optional.
>>"%SCRIPT%" echo function Test-ScoopApp([string]$package) {
>>"%SCRIPT%" echo     # The 'current' junction, as a folder: "scoop prefix" prints "Could not find app path" for an
>>"%SCRIPT%" echo     # app that is not there, and the run log's transcript records it however it is redirected.
>>"%SCRIPT%" echo     $roots = @($env:SCOOP, (Join-Path $env:USERPROFILE 'scoop'), $env:SCOOP_GLOBAL, (Join-Path $env:ProgramData 'scoop')) ^| Where-Object { $_ }
>>"%SCRIPT%" echo     foreach ($root in $roots) { if (Test-Path -LiteralPath (Join-Path $root "apps\$package\current")) { return $true } }
>>"%SCRIPT%" echo     return $false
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
>>"%SCRIPT%" echo # Game platforms come from their real installers (winget), for every account. The Scoop "games"
>>"%SCRIPT%" echo # bucket versions were portable: SteamSetup.exe and the Epic MSI opened with 7-Zip and never run,
>>"%SCRIPT%" echo # Prism as its portable zip - no Apps entry, no file/URL associations, no Epic services, one
>>"%SCRIPT%" echo # account only. Java is installed by 0-init-prereqs.bat.
>>"%SCRIPT%" echo $gameApps = @(
>>"%SCRIPT%" echo     @{ Id = 'Valve.Steam';                 Name = 'Steam';               Scoop = 'steam' },
>>"%SCRIPT%" echo     @{ Id = 'EpicGames.EpicGamesLauncher'; Name = 'Epic Games Launcher'; Scoop = 'epic-games-launcher' },
>>"%SCRIPT%" echo     @{ Id = 'PrismLauncher.PrismLauncher'; Name = 'Prism Launcher';      Scoop = 'prismlauncher' }
>>"%SCRIPT%" echo )
>>"%SCRIPT%" echo # Prism Launcher stays per-user (%%LOCALAPPDATA%%\Programs\PrismLauncher): its winget manifest has no
>>"%SCRIPT%" echo # machine-scope installer ("winget show --id PrismLauncher.PrismLauncher --scope machine" = "No
>>"%SCRIPT%" echo # applicable installer found", checked 2026-12-01). Same for XIVLauncher below (Squirrel, per-user only).
>>"%SCRIPT%" echo foreach ($entry in $gameApps) { Install-WingetApp $entry.Id $entry.Name }
>>"%SCRIPT%" echo # Scripts 8 and 10 find Steam through HKLM\SOFTWARE\WOW6432Node\Valve\Steam InstallPath, so that is
>>"%SCRIPT%" echo # what this script promises: the key exists and steam.exe is really there.
>>"%SCRIPT%" echo $steamDir = (Get-ItemProperty -Path 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam' -Name InstallPath -ErrorAction SilentlyContinue).InstallPath
>>"%SCRIPT%" echo if ($steamDir -and (Test-Path -LiteralPath (Join-Path $steamDir 'steam.exe'))) { Write-Host "Steam verified: $steamDir\steam.exe (HKLM InstallPath)" -ForegroundColor Green }
>>"%SCRIPT%" echo else { Write-Host "Steam FAILED: HKLM\SOFTWARE\WOW6432Node\Valve\Steam InstallPath does not lead to steam.exe ('$steamDir'); scripts 8 and 10 rely on it." -ForegroundColor Red; $null = $failures.Add('Steam (HKLM InstallPath)') }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Retire the old portable Scoop copies once the installed version verified (persist data kept:
>>"%SCRIPT%" echo # "scoop uninstall" without -p). Games in a Steam library on another drive are untouched; add the
>>"%SCRIPT%" echo # library once in Steam ^> Settings ^> Storage if it was only known to the Scoop copy.
>>"%SCRIPT%" echo . "%~dp0sources\remove-scoop-copy.ps1"
>>"%SCRIPT%" echo foreach ($entry in $gameApps) {
>>"%SCRIPT%" echo     if (-not (Test-ScoopApp $entry.Scoop)) { continue }
>>"%SCRIPT%" echo     if (-not (Test-WingetApp $entry.Id)) { Write-Host "Keeping the Scoop copy of $($entry.Name): the installed version is missing." -ForegroundColor Yellow; continue }
>>"%SCRIPT%" echo     if (-not (Remove-ScoopCopy -Package $entry.Scoop -Name $entry.Name)) { $null = $failures.Add("$($entry.Name) (old Scoop copy)") }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo # Repoint pins and shortcuts left aiming at a removed Scoop copy (warns only).
>>"%SCRIPT%" echo $null = Repair-ScoopShortcuts
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # CurseForge: for every account (winget --scope machine; the manifest has a machine installer). Its
>>"%SCRIPT%" echo # default is a per-user electron-builder install in %%LOCALAPPDATA%%\Programs\CurseForge, which winget
>>"%SCRIPT%" echo # also calls "installed", so detection is by scope: the HKLM uninstall entry and its exe. A per-user
>>"%SCRIPT%" echo # copy is uninstalled first (winget would otherwise treat the machine install as already done);
>>"%SCRIPT%" echo # its settings in %%APPDATA%%\CurseForge stay.
>>"%SCRIPT%" echo function Get-CurseForgeExe([ValidateSet('Machine', 'User')][string]$Scope) {
>>"%SCRIPT%" echo     $keys = if ($Scope -eq 'Machine') { @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*') } else { @('HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*') }
>>"%SCRIPT%" echo     $dirs = @()
>>"%SCRIPT%" echo     foreach ($e in @(Get-ItemProperty -Path $keys -ErrorAction SilentlyContinue ^| Where-Object { $_.DisplayName -like 'CurseForge*' })) {
>>"%SCRIPT%" echo         if ($e.InstallLocation) { $dirs += $e.InstallLocation.Trim('"') }
>>"%SCRIPT%" echo         $u = [string]$e.UninstallString
>>"%SCRIPT%" echo         if ($u.StartsWith('"') -and $u.IndexOf('"', 1) -gt 1) { $dirs += (Split-Path -Parent $u.Substring(1, $u.IndexOf('"', 1) - 1)) }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     $dirs += $(if ($Scope -eq 'Machine') { "$env:ProgramFiles\CurseForge" } else { "$env:LOCALAPPDATA\Programs\CurseForge" })
>>"%SCRIPT%" echo     foreach ($d in $dirs) { $exe = Join-Path $d 'CurseForge.exe'; if (Test-Path -LiteralPath $exe) { return $exe } }
>>"%SCRIPT%" echo     return $null
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo function Remove-CurseForgeUserCopy {
>>"%SCRIPT%" echo     $userExe = Get-CurseForgeExe -Scope User
>>"%SCRIPT%" echo     if (-not $userExe) { return $true }
>>"%SCRIPT%" echo     $userDir = Split-Path -Parent $userExe
>>"%SCRIPT%" echo     Write-Host "Removing the per-user CurseForge in $userDir (settings in %%APPDATA%%\CurseForge are kept)..." -ForegroundColor Cyan
>>"%SCRIPT%" echo     # Only processes running from that folder are closed.
>>"%SCRIPT%" echo     Get-Process -ErrorAction SilentlyContinue ^| Where-Object { $_.Path -and $_.Path.StartsWith($userDir + '\', [StringComparison]::OrdinalIgnoreCase) } ^| Stop-Process -Force -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo     Start-Sleep -Seconds 2
>>"%SCRIPT%" echo     # Not "winget uninstall --scope user": winget refuses it elevated, and run unelevated an
>>"%SCRIPT%" echo     # uninstaller can raise a UAC prompt. The app's own silent uninstaller, started from here.
>>"%SCRIPT%" echo     foreach ($e in @(Get-UserUninstallEntries -DisplayName 'CurseForge')) { $null = Invoke-UserUninstall $e }
>>"%SCRIPT%" echo     return (Wait-InstalledCheck { -not (Get-CurseForgeExe -Scope User) } 60)
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo if (Get-CurseForgeExe -Scope Machine) { Write-Host "CurseForge already installed for all users ($(Get-CurseForgeExe -Scope Machine)), skipping..." -ForegroundColor Yellow }
>>"%SCRIPT%" echo elseif (-not $wingetReady) { Write-Host "CurseForge FAILED: winget is missing." -ForegroundColor Red; $null = $failures.Add('CurseForge') }
>>"%SCRIPT%" echo elseif (-not (Remove-CurseForgeUserCopy)) { Write-Host "CurseForge FAILED: the per-user copy could not be removed, so the all-users install was not attempted." -ForegroundColor Red; $null = $failures.Add('CurseForge (per-user copy)') }
>>"%SCRIPT%" echo else {
>>"%SCRIPT%" echo     Write-Host "Installing CurseForge for all users via winget..." -ForegroundColor Cyan
>>"%SCRIPT%" echo     $null = Invoke-CommandWithStatus -Label "Installing CurseForge (winget, all users)" -FilePath winget.exe -ArgumentList "install", "--id", "Overwolf.CurseForge", "-e", "--scope", "machine", "--silent", "--accept-package-agreements", "--accept-source-agreements", "--disable-interactivity"
>>"%SCRIPT%" echo     if (Wait-InstalledCheck { [bool](Get-CurseForgeExe -Scope Machine) }) { Write-Host "CurseForge installed for all users: $(Get-CurseForgeExe -Scope Machine)" -ForegroundColor Green }
>>"%SCRIPT%" echo     else { Write-Host "CurseForge FAILED to install for all users." -ForegroundColor Red; $null = $failures.Add('CurseForge') }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo # A per-user copy next to a verified all-users one (installed by hand later) is retired too.
>>"%SCRIPT%" echo if ((Get-CurseForgeExe -Scope Machine) -and (Get-CurseForgeExe -Scope User)) { if (-not (Remove-CurseForgeUserCopy)) { Write-Host "The per-user CurseForge could not be removed." -ForegroundColor Red; $null = $failures.Add('CurseForge (per-user copy)') } }
>>"%SCRIPT%" echo # XIVLauncher stays per-user (Squirrel in %%LOCALAPPDATA%%\XIVLauncher): no machine-scope installer exists.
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
>>"%SCRIPT%" echo # FFXIV TexTools (Modding Tool) - not on any package manager. Install_TexTools.exe (a release asset
>>"%SCRIPT%" echo # again since v3.1.1.7) installs for every account into Program Files\FFXIV TexTools\FFXIV_TexTools.
>>"%SCRIPT%" echo # The release zip is a portable per-user copy and is NOT a fallback any more: a release without the
>>"%SCRIPT%" echo # installer, or an installer that does not verify, is a recorded failure. A zip copy left in
>>"%SCRIPT%" echo # %%LOCALAPPDATA%%\TexTools by older runs does not count as installed (it is named, not deleted).
>>"%SCRIPT%" echo $ttPortable = "$env:LOCALAPPDATA\TexTools"
>>"%SCRIPT%" echo function Get-TexToolsExe {
>>"%SCRIPT%" echo     $dirs = @("$env:ProgramFiles\FFXIV TexTools\FFXIV_TexTools")
>>"%SCRIPT%" echo     foreach ($k in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*') {
>>"%SCRIPT%" echo         foreach ($e in @(Get-ItemProperty -Path $k -ErrorAction SilentlyContinue ^| Where-Object { $_.DisplayName -like '*TexTools*' -and $_.InstallLocation })) { $loc = $e.InstallLocation.Trim('"'); $dirs += $loc; $dirs += (Join-Path $loc 'FFXIV_TexTools') }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     foreach ($d in $dirs) { $exe = Join-Path $d 'FFXIV_TexTools.exe'; if (Test-Path -LiteralPath $exe) { return $exe } }
>>"%SCRIPT%" echo     return $null
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo if (Get-TexToolsExe) { Write-Host "TexTools already installed ($(Get-TexToolsExe)), skipping..." -ForegroundColor Yellow }
>>"%SCRIPT%" echo else {
>>"%SCRIPT%" echo     Write-Host "Installing TexTools..." -ForegroundColor Cyan
>>"%SCRIPT%" echo     $ttFile = Join-Path $env:TEMP 'Install_TexTools.exe'
>>"%SCRIPT%" echo     try {
>>"%SCRIPT%" echo         $ttRel = Invoke-RestMethod "https://api.github.com/repos/TexTools/FFXIV_TexTools_UI/releases/latest" -Headers @{ "User-Agent" = "PCSetup" }
>>"%SCRIPT%" echo         $ttInst = @($ttRel.assets ^| Where-Object { $_.name -like 'Install_TexTools*.exe' }) ^| Select-Object -First 1
>>"%SCRIPT%" echo         if (-not $ttInst) { throw "release $($ttRel.tag_name) has no Install_TexTools.exe (the portable zip is not used)" }
>>"%SCRIPT%" echo         Remove-Item -LiteralPath $ttFile -Force -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo         curl.exe -L --fail --retry 3 --progress-bar -o $ttFile $ttInst.browser_download_url
>>"%SCRIPT%" echo         if (-not (Test-Path -LiteralPath $ttFile)) { throw "the download failed (curl exit $LASTEXITCODE)" }
>>"%SCRIPT%" echo         # Verify before running it elevated. The TexTools binaries are signed with a self-signed
>>"%SCRIPT%" echo         # certificate (CN=FFXIV_Textools; Windows says UnknownError, checked 2026-12-01 on the installed
>>"%SCRIPT%" echo         # copy), so a trusted Authenticode signature cannot be required. A Valid one is accepted; otherwise
>>"%SCRIPT%" echo         # the file must match the SHA-256 digest and size GitHub publishes for the release asset.
>>"%SCRIPT%" echo         $ttSig = Get-AuthenticodeSignature -LiteralPath $ttFile
>>"%SCRIPT%" echo         if ($ttSig.Status -eq 'Valid') { Write-Host "  installer signature valid: $($ttSig.SignerCertificate.Subject)" -ForegroundColor DarkGray }
>>"%SCRIPT%" echo         else {
>>"%SCRIPT%" echo             $ttDigest = [string]$ttInst.digest
>>"%SCRIPT%" echo             if (-not $ttDigest.StartsWith('sha256:') -or $ttDigest.Length -ne 71) { throw "the installer has no trusted signature ($($ttSig.Status)) and GitHub publishes no SHA-256 digest for it; not run" }
>>"%SCRIPT%" echo             $ttLen = (Get-Item -LiteralPath $ttFile).Length
>>"%SCRIPT%" echo             if ($ttLen -ne [int64]$ttInst.size) { throw "the installer is $ttLen bytes, the release says $($ttInst.size); not run" }
>>"%SCRIPT%" echo             $ttHash = (Get-FileHash -LiteralPath $ttFile -Algorithm SHA256).Hash
>>"%SCRIPT%" echo             if ($ttHash -ine $ttDigest.Substring(7)) { throw "the installer does not match the release digest ($ttHash); not run" }
>>"%SCRIPT%" echo             Write-Host "  installer matches the release's SHA-256 digest (no trusted signature: $($ttSig.Status))" -ForegroundColor DarkGray
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo         $null = Invoke-CommandWithStatus -Label "Installing TexTools" -FilePath $ttFile -ArgumentList "/S"
>>"%SCRIPT%" echo     } catch { Write-Host "TexTools: $($_.Exception.Message)" -ForegroundColor Red }
>>"%SCRIPT%" echo     finally { Remove-Item -LiteralPath $ttFile -Force -ErrorAction SilentlyContinue }
>>"%SCRIPT%" echo     if (Wait-InstalledCheck { [bool](Get-TexToolsExe) } 30) { Write-Host "TexTools installed: $(Get-TexToolsExe)" -ForegroundColor Green }
>>"%SCRIPT%" echo     else { Write-Host "TexTools FAILED to install." -ForegroundColor Red; $null = $failures.Add("TexTools") }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo if (Test-Path -LiteralPath (Join-Path $ttPortable 'FFXIV_TexTools.exe')) { Write-Host "Note: an old portable TexTools copy is still in $ttPortable (not used, not deleted); remove it once the installed one works." -ForegroundColor Yellow }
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
>>"%SCRIPT%" echo         Remove-Item -LiteralPath $ffFile -Force -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo         curl.exe -L --fail --retry 3 --progress-bar -o $ffFile $ffAsset.browser_download_url
>>"%SCRIPT%" echo         if (-not (Test-Path -LiteralPath $ffFile)) { throw "the download failed (curl exit $LASTEXITCODE)" }
>>"%SCRIPT%" echo         # Signed by the publisher (Irksome and Strange, LLC - checked 2026-12-01 on the installed copy):
>>"%SCRIPT%" echo         # anything else is not run.
>>"%SCRIPT%" echo         $ffSig = Get-AuthenticodeSignature -LiteralPath $ffFile
>>"%SCRIPT%" echo         if ($ffSig.Status -ne 'Valid' -or [string]$ffSig.SignerCertificate.Subject -notlike '*Irksome and Strange*') { throw "the installer is not signed by Irksome and Strange, LLC ($($ffSig.Status), $($ffSig.SignerCertificate.Subject)); not run" }
>>"%SCRIPT%" echo         # Per-user on purpose (the one exception to all-users here): the electron-builder installer
>>"%SCRIPT%" echo         # offers no machine-wide mode and updates itself in %%LOCALAPPDATA%%\Programs\FF Logs Uploader.
>>"%SCRIPT%" echo         $null = Invoke-CommandWithStatus -Label "Installing FFLogs Uploader" -FilePath $ffFile -ArgumentList "/S"
>>"%SCRIPT%" echo     } catch { Write-Host "FFLogs: $($_.Exception.Message)" -ForegroundColor Red }
>>"%SCRIPT%" echo     finally { Remove-Item -LiteralPath "$env:TEMP\FFLogs-Setup.exe" -Force -ErrorAction SilentlyContinue }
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

:: Test hook: write the PowerShell file and stop (parsed under Windows PowerShell 5.1 by
:: tests\root-scripts.tests.ps1 without changing anything on the machine).
if /I "%PCSETUP_GENERATE_ONLY%"=="1" (
    echo Generated %SCRIPT%
    endlocal & exit /b 0
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%"
set "GAMES_EXIT=%errorlevel%"
del "%SCRIPT%" >nul 2>&1
ENDLOCAL & exit /b %GAMES_EXIT%
