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

setlocal

:: Windows Defender is not installed in Server Core, so Add-MpPreference/Get-MpPreference do
:: not exist and every exclusion below would fail.
if "%PCSETUP_CI%"=="1" (
    echo SKIP: CI mode - skipping Defender exclusions
    exit /b 0
)

:: Add-MpPreference/Get-MpPreference (Defender) live in a module. Inheriting PowerShell 7's PSModulePath makes Windows PowerShell refuse to load
:: them, so every exclusion here would silently do nothing.
set "PSModulePath="

set "SCRIPT=%TEMP%\temp-exclusions.ps1"
if exist "%SCRIPT%" del "%SCRIPT%" >nul

>"%SCRIPT%" echo if (Test-Path -LiteralPath "%~dp0sources\start-log.ps1") { . "%~dp0sources\start-log.ps1" }
>>"%SCRIPT%" echo # PATH as a fresh logon sees it (run-all.bat's one cmd process predates step 0's installs).
>>"%SCRIPT%" echo $env:Path = (@([Environment]::GetEnvironmentVariable('Path', 'Machine'), [Environment]::GetEnvironmentVariable('Path', 'User'), $env:Path) -join ';')
>>"%SCRIPT%" echo [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072
>>"%SCRIPT%" echo $failures = New-Object System.Collections.ArrayList
>>"%SCRIPT%" echo function Add-Failure([string]$name) { if (-not $failures.Contains($name)) { $null = $failures.Add($name) } }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host "Adding Windows Security exclusions..." -ForegroundColor Cyan
>>"%SCRIPT%" echo if (-not (Get-Command Add-MpPreference -ErrorAction SilentlyContinue)) {
>>"%SCRIPT%" echo     Write-Host "Defender cmdlets unavailable (Defender module failed to load or is disabled)." -ForegroundColor Red
>>"%SCRIPT%" echo     exit 1
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # The stock locations, plus the ones this setup actually uses - resolved, because on 2026-11-30
>>"%SCRIPT%" echo # neither the Dalamud that loads nor the game had an exclusion: Me's XIVLauncher runs with
>>"%SCRIPT%" echo # --roamingPath Documents\Juegos\FFXIV\Profiles\Me\XIVLauncher (optional\restore-ffxiv-profiles puts it
>>"%SCRIPT%" echo # there), and the game lived in a Steam library on Z:, not in Program Files.
>>"%SCRIPT%" echo $exclusions = @(
>>"%SCRIPT%" echo     "$env:APPDATA\XIVLauncher",
>>"%SCRIPT%" echo     "$env:APPDATA\XIVLauncher\addon",
>>"%SCRIPT%" echo     "$env:APPDATA\XIVLauncher\runtime",
>>"%SCRIPT%" echo     "$env:LOCALAPPDATA\XIVLauncher",
>>"%SCRIPT%" echo     "${env:ProgramFiles(x86)}\SquareEnix\FINAL FANTASY XIV - A Realm Reborn",
>>"%SCRIPT%" echo     "$env:ProgramFiles\WezTerm"
>>"%SCRIPT%" echo )
>>"%SCRIPT%" echo # Every profile's roaming XIVLauncher (Dalamud, its hooks and plugins) sits under this folder.
>>"%SCRIPT%" echo # Its location is fixed by optional\restore-ffxiv-profiles.bat, usually run AFTER this, so the folder
>>"%SCRIPT%" echo # is excluded whether or not it exists yet (Defender accepts that).
>>"%SCRIPT%" echo $profilesRoot = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'Juegos\FFXIV\Profiles'
>>"%SCRIPT%" echo $exclusions += $profilesRoot
>>"%SCRIPT%" echo # The game: wherever each profile's launcher config says it is...
>>"%SCRIPT%" echo foreach ($cfg in @(Get-ChildItem -Path (Join-Path $profilesRoot '*\XIVLauncher\launcherConfigV3.json') -ErrorAction SilentlyContinue)) {
>>"%SCRIPT%" echo     try { $gp = [string](Get-Content -LiteralPath $cfg.FullName -Raw ^| ConvertFrom-Json).GamePath } catch { $gp = '' }
>>"%SCRIPT%" echo     if ($gp -and (Test-Path -LiteralPath $gp)) { $exclusions += (Get-Item -LiteralPath $gp).FullName }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo # ...and the Steam edition in any Steam library (libraryfolders.vdf lists them). Steam is resolved the way
>>"%SCRIPT%" echo # Valve records it: this account's SteamPath (HKCU, only once Steam has run for it), the installer's
>>"%SCRIPT%" echo # InstallPath (HKLM, every account - on this PC HKCU SteamPath was EMPTY and HKLM held
>>"%SCRIPT%" echo # C:\Program Files (x86)\Steam, so neither the exclusion nor the library scan happened), then the default.
>>"%SCRIPT%" echo # Valve stores SteamPath as "c:/program files (x86)/steam"; 5.1's -LiteralPath rejects the forward slashes.
>>"%SCRIPT%" echo $steamCandidates = @(
>>"%SCRIPT%" echo     ([string](Get-ItemProperty -Path 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue).SteamPath -replace '/', '\'),
>>"%SCRIPT%" echo     ([string](Get-ItemProperty -Path 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam' -ErrorAction SilentlyContinue).InstallPath -replace '/', '\'),
>>"%SCRIPT%" echo     "${env:ProgramFiles(x86)}\Steam"
>>"%SCRIPT%" echo )
>>"%SCRIPT%" echo $steamRoot = $steamCandidates ^| Where-Object { $_ -and (Test-Path -LiteralPath (Join-Path $_ 'steam.exe')) } ^| Select-Object -First 1
>>"%SCRIPT%" echo if ($steamRoot) { $steamRoot = (Get-Item -LiteralPath $steamRoot).FullName }
>>"%SCRIPT%" echo $vdf = if ($steamRoot) { Join-Path $steamRoot 'steamapps\libraryfolders.vdf' } else { $null }
>>"%SCRIPT%" echo if ($vdf -and (Test-Path -LiteralPath $vdf)) {
>>"%SCRIPT%" echo     foreach ($m in [regex]::Matches((Get-Content -LiteralPath $vdf -Raw), '"path"\s+"([^"]+)"')) {
>>"%SCRIPT%" echo         $game = Join-Path ($m.Groups[1].Value -replace '\\\\', '\') 'steamapps\common\FINAL FANTASY XIV Online'
>>"%SCRIPT%" echo         if (Test-Path -LiteralPath $game) { $exclusions += (Get-Item -LiteralPath $game).FullName }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo # The Steam the client actually runs from (resolved above). Steam and WezTerm come from their real
>>"%SCRIPT%" echo # installers now (scripts 6 and 2), so there is no Scoop copy to exclude any more. A hand-installed Steam
>>"%SCRIPT%" echo # in Program Files (x86) got no exclusion at all while an empty Scoop copy did (2026-11-19).
>>"%SCRIPT%" echo if ($steamRoot) { $exclusions += $steamRoot }
>>"%SCRIPT%" echo # Drop exclusions this script added earlier for Scoop copies that no longer exist (Steam, WezTerm).
>>"%SCRIPT%" echo foreach ($old in @((Get-MpPreference).ExclusionPath)) {
>>"%SCRIPT%" echo     if ($old -and $old -match '\\scoop\\apps\\(steam^|wezterm)\\' -and -not (Test-Path -LiteralPath $old)) {
>>"%SCRIPT%" echo         Write-Host "Removing stale exclusion: $old" -ForegroundColor Yellow
>>"%SCRIPT%" echo         try { Remove-MpPreference -ExclusionPath $old -ErrorAction Stop } catch { Write-Host "  error: $($_.Exception.Message)" -ForegroundColor Yellow }
>>"%SCRIPT%" echo         if (@((Get-MpPreference).ExclusionPath) -contains $old) { Write-Host "  still excluded: $old" -ForegroundColor Red; Add-Failure "remove stale exclusion: $old" }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo $existing = @((Get-MpPreference).ExclusionPath)
>>"%SCRIPT%" echo foreach ($path in ($exclusions ^| Select-Object -Unique)) {
>>"%SCRIPT%" echo     if ($existing -contains $path) { Write-Host "Already excluded: $path" -ForegroundColor Yellow; continue }
>>"%SCRIPT%" echo     Write-Host "Excluding: $path" -ForegroundColor Cyan
>>"%SCRIPT%" echo     try { Add-MpPreference -ExclusionPath $path -ErrorAction Stop } catch { Write-Host "  error: $($_.Exception.Message)" -ForegroundColor Yellow }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Re-read from Defender rather than trusting Add-MpPreference to have worked.
>>"%SCRIPT%" echo $now = @((Get-MpPreference).ExclusionPath)
>>"%SCRIPT%" echo foreach ($path in ($exclusions ^| Select-Object -Unique)) {
>>"%SCRIPT%" echo     if ($now -notcontains $path) { Write-Host "FAILED to exclude: $path" -ForegroundColor Red; Add-Failure "exclusion: $path" }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo Write-Host "$($now.Count) exclusion paths registered with Defender." -ForegroundColor Green
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Smart App Control blocks Dalamud/Reloaded.Hooks DLLs with "can't confirm publisher".
>>"%SCRIPT%" echo # 0 = Off, 1 = Evaluation, 2 = On. Once SAC is On, Windows only allows Off via a
>>"%SCRIPT%" echo # clean install - the registry write succeeds but is reverted, so verify and say so.
>>"%SCRIPT%" echo $sacKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\CI\Policy'
>>"%SCRIPT%" echo $sacBefore = (Get-ItemProperty $sacKey -Name VerifiedAndReputablePolicyState -ErrorAction SilentlyContinue).VerifiedAndReputablePolicyState
>>"%SCRIPT%" echo if ($null -eq $sacBefore) { Write-Host "Smart App Control not present on this system; skipping." -ForegroundColor Yellow }
>>"%SCRIPT%" echo elseif ($sacBefore -eq 0) { Write-Host "Smart App Control already off." -ForegroundColor Yellow }
>>"%SCRIPT%" echo else {
>>"%SCRIPT%" echo     Write-Host "Turning Smart App Control off (was state $sacBefore)..." -ForegroundColor Cyan
>>"%SCRIPT%" echo     try { Set-ItemProperty -Path $sacKey -Name VerifiedAndReputablePolicyState -Value 0 -Type DWord -Force -ErrorAction Stop } catch { Write-Host "  error: $($_.Exception.Message)" -ForegroundColor Yellow }
>>"%SCRIPT%" echo     $sacAfter = (Get-ItemProperty $sacKey -Name VerifiedAndReputablePolicyState -ErrorAction SilentlyContinue).VerifiedAndReputablePolicyState
>>"%SCRIPT%" echo     if ($sacAfter -eq 0) { Write-Host "Smart App Control off (restart required to take effect)." -ForegroundColor Green }
>>"%SCRIPT%" echo     else { Write-Host "Smart App Control is still state $sacAfter. Windows only allows On -> Off via a clean install." -ForegroundColor Red; Add-Failure 'Smart App Control disable' }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host "Checking Google Chrome is the default browser..." -ForegroundColor Cyan
>>"%SCRIPT%" echo function Get-HttpDefaultProgId {
>>"%SCRIPT%" echo     return (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\Shell\Associations\UrlAssociations\http\UserChoice' -Name ProgId -ErrorAction SilentlyContinue).ProgId
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo if ((Get-HttpDefaultProgId) -eq 'ChromeHTML') { Write-Host "Chrome is already the default handler, skipping." -ForegroundColor Yellow }
>>"%SCRIPT%" echo elseif (-not (Get-Command chrome -ErrorAction SilentlyContinue) -and -not (Test-Path "$env:ProgramFiles\Google\Chrome\Application\chrome.exe") -and -not (Test-Path "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe")) {
>>"%SCRIPT%" echo     # Chrome is 2-setup-windows.bat's job; this script does not install it, it says so.
>>"%SCRIPT%" echo     Write-Host "Chrome is not installed - run 2-setup-windows.bat; default-app associations NOT set." -ForegroundColor Red
>>"%SCRIPT%" echo     Add-Failure 'Chrome default apps (Chrome missing - run 2-setup-windows.bat)'
>>"%SCRIPT%" echo } else {
>>"%SCRIPT%" echo     # Nothing is downloaded to try it any more (the third-party SFTA.ps1 was fetched and run here). Windows 11
>>"%SCRIPT%" echo     # hash-protects the UserChoice keys and blocked every write ("Write Reg Protocol UserChoice FAILED"),
>>"%SCRIPT%" echo     # elevated and de-elevated, so no script can set the default browser - only Settings can. Deliberately a
>>"%SCRIPT%" echo     # warning, not a failure: it would make this script exit 1 forever and mask real failures.
>>"%SCRIPT%" echo     Write-Host "NOTE: Chrome is not the default browser (currently '$(Get-HttpDefaultProgId)'); Windows lets only Settings change it." -ForegroundColor Yellow
>>"%SCRIPT%" echo     Write-Host "      Set it by hand: Settings > Apps > Default apps > Google Chrome > Set default." -ForegroundColor Yellow
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host ""
>>"%SCRIPT%" echo if ($failures.Count -gt 0) {
>>"%SCRIPT%" echo     Write-Host "Exclusions setup finished with failures: $($failures -join ', ')" -ForegroundColor Red
>>"%SCRIPT%" echo     exit 1
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo Write-Host "Done! Restart is required for Smart App Control changes to take effect." -ForegroundColor Green

:: Test hook: write the PowerShell file and stop (parsed under Windows PowerShell 5.1 by
:: tests\root-scripts.tests.ps1 without changing anything on the machine).
if /I "%PCSETUP_GENERATE_ONLY%"=="1" (
    echo Generated %SCRIPT%
    endlocal & exit /b 0
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%"
set "EX_EXIT=%errorlevel%"
if %EX_EXIT% neq 0 (
    echo.
    echo Exclusions setup finished with exit code %EX_EXIT%.
    echo Generated script: %SCRIPT%
) else (
    del "%SCRIPT%" >nul 2>&1
)
endlocal & exit /b %EX_EXIT%
