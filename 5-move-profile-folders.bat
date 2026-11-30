@echo off
if /I "%PCSETUP_CI%"=="1" goto :after_admin_check
:: Test hook: PCSETUP_GENERATE_ONLY=1 skips elevation, writes the PowerShell file and stops
:: before running it, so tests can exercise the drive check and parse the output without
:: relocating anything on the test machine (same hook as update-all.bat).
if /I "%PCSETUP_GENERATE_ONLY%"=="1" goto :after_admin_check
:: Auto-elevate to Administrator
powershell -NoProfile -ExecutionPolicy Bypass -Command "$p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent()); if ($p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { exit 0 } else { exit 1 }" >nul 2>&1
if %errorlevel% neq 0 (
    powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process '%~f0' -Verb RunAs"
    exit /b
)
:after_admin_check
setlocal EnableExtensions EnableDelayedExpansion

if "%PCSETUP_CI%"=="1" (
    echo SKIP: CI mode - skipping profile folder move
    exit /b 0
)

set "PSModulePath="

:: ============================================
:: CONFIGURATION
:: Loaded from profile-folders.config (next to this script)
:: ============================================
set "TARGET_DRIVE=Z:"
set "TARGET_PROFILE_FOLDER=%USERNAME%"
:: Set to 1 to move existing files, 0 to just change registry
set "MOVE_FILES=1"

set "CONFIG_FILE=%~dp0profile-folders.config"
if exist "%CONFIG_FILE%" (
    for /f "usebackq tokens=1,* delims==" %%A in ("%CONFIG_FILE%") do (
        set "CFG_KEY=%%~A"
        set "CFG_VALUE=%%~B"
        if /I "!CFG_KEY!"=="TARGET_DRIVE" set "TARGET_DRIVE=!CFG_VALUE!"
        if /I "!CFG_KEY!"=="TARGET_PROFILE_FOLDER" set "TARGET_PROFILE_FOLDER=!CFG_VALUE!"
        if /I "!CFG_KEY!"=="MOVE_FILES" set "MOVE_FILES=!CFG_VALUE!"
    )
)

if "%TARGET_DRIVE%"=="" set "TARGET_DRIVE=Z:"
if "%TARGET_PROFILE_FOLDER%"=="" set "TARGET_PROFILE_FOLDER=%USERNAME%"
if /I "%TARGET_PROFILE_FOLDER%"=="AUTO" set "TARGET_PROFILE_FOLDER=%USERNAME%"
if "%MOVE_FILES%"=="" set "MOVE_FILES=1"
if not "%TARGET_DRIVE:~-1%"==":" set "TARGET_DRIVE=%TARGET_DRIVE%:"

:: Show exactly what is about to happen and give 15 s to change it: a key opens a menu (go
:: ahead / another drive / skip), no key = the default plan, so the run stays unattended.
:: Without an interactive console the menu does not wait at all. GENERATE_ONLY (tests) and a
:: copy of this file without sources\ skip it and use the config as before.
set "PF_ACTION="
set "PF_MENU=%~dp0sources\profile-folders-menu.ps1"
set "PF_CHOICE=%TEMP%\pcsetup-profile-folders-choice.txt"
if /I not "%PCSETUP_GENERATE_ONLY%"=="1" if exist "%PF_MENU%" (
    if exist "%PF_CHOICE%" del "%PF_CHOICE%" >nul
    powershell -NoProfile -ExecutionPolicy Bypass -File "%PF_MENU%" -DefaultDrive "%TARGET_DRIVE%" -ProfileFolder "%TARGET_PROFILE_FOLDER%" -MoveFiles "%MOVE_FILES%" -ResultFile "%PF_CHOICE%"
    if exist "%PF_CHOICE%" for /f "usebackq tokens=1,* delims==" %%A in ("%PF_CHOICE%") do (
        if /I "%%~A"=="ACTION" set "PF_ACTION=%%~B"
        if /I "%%~A"=="TARGET_DRIVE" set "TARGET_DRIVE=%%~B"
    )
    if exist "%PF_CHOICE%" del "%PF_CHOICE%" >nul
)
if /I "!PF_ACTION!"=="SKIP" (
    echo SKIP: profile folder relocation skipped - folders stay where they are.
    call :set_docs_var
    exit /b !errorlevel!
)
set "PCSETUP_TARGET_BASE=%TARGET_DRIVE%\Users\%TARGET_PROFILE_FOLDER%"
set "PCSETUP_MOVE_FILES=%MOVE_FILES%"
:: ============================================

:: The relocation is optional by construction: a machine without the target drive keeps its
:: profile on the system drive. Without this check every folder creation failed AND the
:: registry was still repointed at the missing drive, so Desktop and Documents pointed at
:: nothing. Checked here, before the PowerShell file exists, so nothing downstream can run.
if not exist "%TARGET_DRIVE%\" (
    echo SKIP: target drive %TARGET_DRIVE% is not present on this machine.
    echo       Profile folders stay where they are. Attach the drive, or change TARGET_DRIVE
    echo       in profile-folders.config, and re-run 5-move-profile-folders.bat to relocate them.
    call :set_docs_var
    exit /b !errorlevel!
)

set "SCRIPT=%TEMP%\temp-move-profile.ps1"
if exist "%SCRIPT%" del "%SCRIPT%" >nul

>"%SCRIPT%" echo if (Test-Path -LiteralPath "%~dp0sources\start-log.ps1") { . "%~dp0sources\start-log.ps1" }
>>"%SCRIPT%" echo $base = $env:PCSETUP_TARGET_BASE
>>"%SCRIPT%" echo $moveFiles = ($env:PCSETUP_MOVE_FILES -eq '1')
>>"%SCRIPT%" echo $failures = New-Object System.Collections.ArrayList
>>"%SCRIPT%" echo function Add-Failure([string]$name) { if (-not $failures.Contains($name)) { $null = $failures.Add($name) } }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host "=============================================" -ForegroundColor Cyan
>>"%SCRIPT%" echo Write-Host "  Windows Profile Folders Relocation Script" -ForegroundColor Cyan
>>"%SCRIPT%" echo Write-Host "=============================================" -ForegroundColor Cyan
>>"%SCRIPT%" echo Write-Host "Target location  : $base"
>>"%SCRIPT%" echo Write-Host "Move existing    : $moveFiles"
>>"%SCRIPT%" echo Write-Host ""
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Name = folder name under $base; User/Legacy = registry value names.
>>"%SCRIPT%" echo # Legacy '' means the folder has no entry in the old "Shell Folders" key.
>>"%SCRIPT%" echo $folders = @(
>>"%SCRIPT%" echo     @{ Name = 'Desktop';     User = 'Desktop';                                 Legacy = 'Desktop' },
>>"%SCRIPT%" echo     @{ Name = 'Documents';   User = 'Personal';                                Legacy = 'Personal' },
>>"%SCRIPT%" echo     @{ Name = 'Documents';   User = '{F42EE2D3-909F-4907-8871-4C22FC0BF756}';  Legacy = '' },
>>"%SCRIPT%" echo     @{ Name = 'Music';       User = 'My Music';                                Legacy = 'My Music' },
>>"%SCRIPT%" echo     @{ Name = 'Pictures';    User = 'My Pictures';                             Legacy = 'My Pictures' },
>>"%SCRIPT%" echo     @{ Name = 'Videos';      User = 'My Video';                                Legacy = 'My Video' },
>>"%SCRIPT%" echo     @{ Name = '3D Objects';  User = '{31C0DD25-9439-4F12-BF41-7FF4EDA38722}';  Legacy = '' },
>>"%SCRIPT%" echo     @{ Name = 'Favorites';   User = 'Favorites';                               Legacy = 'Favorites' },
>>"%SCRIPT%" echo     @{ Name = 'Contacts';    User = '{56784854-C6CB-462B-8169-88E350ACB882}';  Legacy = '' },
>>"%SCRIPT%" echo     @{ Name = 'Links';       User = '{BFB9D5E0-C6A9-404C-B2B2-AE6DB6AF4968}';  Legacy = '' },
>>"%SCRIPT%" echo     @{ Name = 'Saved Games'; User = '{4C5C32FF-BB9D-43B0-B5B4-2D72E54EAAA4}';  Legacy = '' },
>>"%SCRIPT%" echo     @{ Name = 'Searches';    User = '{7D1D3A04-DEBB-4115-95CF-2F29DA2920DA}';  Legacy = '' }
>>"%SCRIPT%" echo )
>>"%SCRIPT%" echo $userKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders'
>>"%SCRIPT%" echo $legacyKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Shell Folders'
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host "Creating target folders..." -ForegroundColor Cyan
>>"%SCRIPT%" echo foreach ($name in ($folders ^| ForEach-Object { $_.Name } ^| Select-Object -Unique)) {
>>"%SCRIPT%" echo     $dst = Join-Path $base $name
>>"%SCRIPT%" echo     if (-not (Test-Path $dst)) { New-Item -ItemType Directory -Path $dst -Force ^| Out-Null }
>>"%SCRIPT%" echo     if (-not (Test-Path $dst)) { Write-Host "  cannot create $dst" -ForegroundColor Red; Add-Failure "create $name" }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo # Stop here rather than repoint the registry at folders that do not exist. Moving on used
>>"%SCRIPT%" echo # to leave every shell folder aimed at a path nothing could reach, and only then exit 1.
>>"%SCRIPT%" echo if ($failures.Count -gt 0) {
>>"%SCRIPT%" echo     Write-Host "Could not create the target folders under $base - registry left untouched: $($failures -join ', ')" -ForegroundColor Red
>>"%SCRIPT%" echo     Write-Host "Nothing was moved and nothing was repointed. Fix the target and re-run." -ForegroundColor Yellow
>>"%SCRIPT%" echo     exit 1
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo if ($moveFiles) {
>>"%SCRIPT%" echo     Write-Host ""
>>"%SCRIPT%" echo     Write-Host "Moving existing files (this may take a while)..." -ForegroundColor Cyan
>>"%SCRIPT%" echo     # Dedupe by folder name with an explicit set. "Group-Object Name" cannot be used:
>>"%SCRIPT%" echo     # in Windows PowerShell 5.1 it does not resolve hashtable keys as properties, so all
>>"%SCRIPT%" echo     # 12 rows collapse into ONE group and only Desktop gets moved - while the registry
>>"%SCRIPT%" echo     # below still repoints all 11 folders. PowerShell 7 groups correctly, so this looks
>>"%SCRIPT%" echo     # fine when tested by hand in pwsh and silently loses files under the 5.1 the .bat runs.
>>"%SCRIPT%" echo     $seen = @{}
>>"%SCRIPT%" echo     foreach ($f in $folders) {
>>"%SCRIPT%" echo         if ($seen.ContainsKey($f.Name)) { continue }
>>"%SCRIPT%" echo         $seen[$f.Name] = $true
>>"%SCRIPT%" echo         $dst = Join-Path $base $f.Name
>>"%SCRIPT%" echo         # Read the CURRENT location from the registry, expanding %USERPROFILE% etc.
>>"%SCRIPT%" echo         $raw = (Get-ItemProperty -Path $userKey -Name $f.User -ErrorAction SilentlyContinue).($f.User)
>>"%SCRIPT%" echo         $src = if ($raw) { [Environment]::ExpandEnvironmentVariables($raw) } else { Join-Path $env:USERPROFILE $f.Name }
>>"%SCRIPT%" echo         if ($src -eq $dst) { Write-Host "  $($f.Name): already at target, skipping" -ForegroundColor Yellow; continue }
>>"%SCRIPT%" echo         if (-not (Test-Path $src)) { Write-Host "  $($f.Name): source not found ($src), skipping" -ForegroundColor Yellow; continue }
>>"%SCRIPT%" echo         Write-Host "  $($f.Name): $src -> $dst" -ForegroundColor Cyan
>>"%SCRIPT%" echo         # MOVE, never delete. Same drive and an empty destination (the folder created above): rename
>>"%SCRIPT%" echo         # the whole folder - instant, nothing copied, nothing removed. That is the repair case of a
>>"%SCRIPT%" echo         # base with the wrong user name (Z:\Users\Heiner -^> Z:\Users\PC-COSITO, 2026-11-19).
>>"%SCRIPT%" echo         $sameDrive = ([IO.Path]::GetPathRoot($src) -eq [IO.Path]::GetPathRoot($dst))
>>"%SCRIPT%" echo         $dstEmpty = -not (Get-ChildItem -LiteralPath $dst -Force -ErrorAction SilentlyContinue ^| Select-Object -First 1)
>>"%SCRIPT%" echo         $renamed = $false
>>"%SCRIPT%" echo         if ($sameDrive -and $dstEmpty) {
>>"%SCRIPT%" echo             try {
>>"%SCRIPT%" echo                 [IO.Directory]::Delete($dst, $false)
>>"%SCRIPT%" echo                 [IO.Directory]::Move($src, $dst)
>>"%SCRIPT%" echo                 $renamed = $true
>>"%SCRIPT%" echo                 Write-Host "    moved (renamed in place)" -ForegroundColor Green
>>"%SCRIPT%" echo             } catch {
>>"%SCRIPT%" echo                 Write-Host "    rename not possible ($($_.Exception.Message)); moving file by file instead" -ForegroundColor Yellow
>>"%SCRIPT%" echo                 if (-not (Test-Path -LiteralPath $dst)) { $null = New-Item -ItemType Directory -Path $dst -Force }
>>"%SCRIPT%" echo             }
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo         if (-not $renamed) {
>>"%SCRIPT%" echo             # /MOVE = copy, then remove each SOURCE file only once its copy is verified written.
>>"%SCRIPT%" echo             # /XJ is required: Documents holds the hidden legacy junctions "My Music", "My Pictures"
>>"%SCRIPT%" echo             # and "My Videos" (-^> ..\Music etc). Without /XJ robocopy follows them, so moving
>>"%SCRIPT%" echo             # Documents MOVED the real Pictures\Screenshots and Videos\Captures into real folders
>>"%SCRIPT%" echo             # Documents\My Pictures etc - Music/Pictures/Videos showed up inside Documents.
>>"%SCRIPT%" echo             $rcOut = @(^& robocopy.exe $src $dst /E /MOVE /XJ /R:1 /W:1 /NP /NFL /NDL /NJH)
>>"%SCRIPT%" echo             $rcExit = $LASTEXITCODE
>>"%SCRIPT%" echo             $rcOut ^| Where-Object { $_.Trim() } ^| Select-Object -Last 6 ^| ForEach-Object { Write-Host "    $_" }
>>"%SCRIPT%" echo             # robocopy exit codes: 0-7 are success//informational, 8+ are real failures. Whatever
>>"%SCRIPT%" echo             # could not be moved (open, access denied) stays where it was - never deleted.
>>"%SCRIPT%" echo             if ($rcExit -ge 8) {
>>"%SCRIPT%" echo                 Write-Host "    robocopy reported failures (exit $rcExit); those files stay in $src." -ForegroundColor Red
>>"%SCRIPT%" echo                 Add-Failure "move $($f.Name)"
>>"%SCRIPT%" echo             }
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo         $left = @(Get-ChildItem -LiteralPath $src -Recurse -Force -File -ErrorAction SilentlyContinue)
>>"%SCRIPT%" echo         # A failure, not a note: the registry below points the folder at $dst, so these files are
>>"%SCRIPT%" echo         # left where the shell no longer looks (and a re-run reads the NEW location as the source).
>>"%SCRIPT%" echo         if ($left.Count -gt 0) { Write-Host "    $($left.Count) file(s) still in $src (kept, not deleted) - close what holds them and move them to $dst" -ForegroundColor Red; $left ^| Select-Object -First 10 ^| ForEach-Object { Write-Host "      $($_.FullName)" }; Add-Failure "files left in $src" }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host ""
>>"%SCRIPT%" echo Write-Host "Updating registry..." -ForegroundColor Cyan
>>"%SCRIPT%" echo foreach ($f in $folders) {
>>"%SCRIPT%" echo     $dst = Join-Path $base $f.Name
>>"%SCRIPT%" echo     try { New-ItemProperty -Path $userKey -Name $f.User -Value $dst -PropertyType ExpandString -Force -ErrorAction Stop ^| Out-Null }
>>"%SCRIPT%" echo     catch { Write-Host "  $($f.User): $($_.Exception.Message)" -ForegroundColor Yellow }
>>"%SCRIPT%" echo     $back = (Get-ItemProperty -Path $userKey -Name $f.User -ErrorAction SilentlyContinue).($f.User)
>>"%SCRIPT%" echo     if ($back -ne $dst) { Write-Host "  $($f.User) did not persist" -ForegroundColor Red; Add-Failure "reg $($f.User)" }
>>"%SCRIPT%" echo     if ($f.Legacy) {
>>"%SCRIPT%" echo         try { New-ItemProperty -Path $legacyKey -Name $f.Legacy -Value $dst -PropertyType String -Force -ErrorAction Stop ^| Out-Null } catch { Write-Host "  legacy $($f.Legacy): $($_.Exception.Message)" -ForegroundColor Yellow }
>>"%SCRIPT%" echo         # Old apps still read "Shell Folders"; a stale value there sends them to the old place.
>>"%SCRIPT%" echo         $legacyBack = (Get-ItemProperty -Path $legacyKey -Name $f.Legacy -ErrorAction SilentlyContinue).($f.Legacy)
>>"%SCRIPT%" echo         if ($legacyBack -ne $dst) { Write-Host "  legacy $($f.Legacy) did not persist" -ForegroundColor Red; Add-Failure "reg legacy $($f.Legacy)" }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo # Shortcuts made by this repo and by the FFXIV profiles anchor on %%PCSETUP_DOCUMENTS%% instead of
>>"%SCRIPT%" echo # an absolute path, so they hold no account name: the old Z:\Users\Heiner\... launchers (and
>>"%SCRIPT%" echo # their Start pins) did nothing under account PC-COSITO. cmd expands it at click time.
>>"%SCRIPT%" echo $docsDst = Join-Path $base 'Documents'
>>"%SCRIPT%" echo [Environment]::SetEnvironmentVariable('PCSETUP_DOCUMENTS', $docsDst, 'User')
>>"%SCRIPT%" echo if ([Environment]::GetEnvironmentVariable('PCSETUP_DOCUMENTS', 'User') -ne $docsDst) { Write-Host "  PCSETUP_DOCUMENTS did not persist" -ForegroundColor Red; Add-Failure "env PCSETUP_DOCUMENTS" }
>>"%SCRIPT%" echo else { Write-Host "  PCSETUP_DOCUMENTS = $docsDst" }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host ""
>>"%SCRIPT%" echo Write-Host "New locations:" -ForegroundColor Green
>>"%SCRIPT%" echo foreach ($name in ($folders ^| ForEach-Object { $_.Name } ^| Select-Object -Unique)) { Write-Host ("  {0,-12} {1}" -f $name, (Join-Path $base $name)) }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host ""
>>"%SCRIPT%" echo if ($failures.Count -gt 0) {
>>"%SCRIPT%" echo     Write-Host "Profile relocation finished with failures: $($failures -join ', ')" -ForegroundColor Red
>>"%SCRIPT%" echo     Write-Host "Close any app holding those files (or log out/in) and re-run." -ForegroundColor Yellow
>>"%SCRIPT%" echo     exit 1
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host "Restarting Explorer to apply changes..." -ForegroundColor Cyan
>>"%SCRIPT%" echo Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo Start-Sleep -Seconds ^2
>>"%SCRIPT%" echo if (-not (Get-Process explorer -ErrorAction SilentlyContinue) -and (Test-Path "$env:SystemRoot\explorer.exe")) { Start-Process explorer.exe }
>>"%SCRIPT%" echo Write-Host "Done! If some apps still show old paths, restart them or log out/in." -ForegroundColor Green

if /I "%PCSETUP_GENERATE_ONLY%"=="1" (
    echo Generated: %SCRIPT%
    exit /b 0
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%"
set "PF_EXIT=%errorlevel%"
if %PF_EXIT% neq 0 (
    echo.
    echo Profile folder relocation finished with exit code %PF_EXIT%.
    echo Generated script: %SCRIPT%
) else (
    del "%SCRIPT%" >nul 2>&1
)
endlocal & exit /b %PF_EXIT%

:: PCSETUP_DOCUMENTS belongs to this script on EVERY run, moved or not: the FFXIV launchers and
:: the repo's shortcuts run "%PCSETUP_DOCUMENTS%\...", so a machine that skips the move (no Z:,
:: or Skip in the menu) still needs it pointing at its Documents. Read back; exit 1 if it did not
:: stick. GENERATE_ONLY (tests) leaves the user's environment alone.
:set_docs_var
if /I "%PCSETUP_GENERATE_ONLY%"=="1" exit /b 0
powershell -NoProfile -ExecutionPolicy Bypass -Command "$d = [Environment]::GetFolderPath('MyDocuments').TrimEnd('\'); [Environment]::SetEnvironmentVariable('PCSETUP_DOCUMENTS', $d, 'User'); if ([Environment]::GetEnvironmentVariable('PCSETUP_DOCUMENTS', 'User') -ne $d) { Write-Host 'PCSETUP_DOCUMENTS did not persist' -ForegroundColor Red; exit 1 }; Write-Host ('PCSETUP_DOCUMENTS = ' + $d)"
exit /b %errorlevel%
