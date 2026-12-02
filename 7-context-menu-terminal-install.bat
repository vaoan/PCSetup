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
set "PSModulePath="

set "SCRIPT=%TEMP%\temp-ctxmenu.ps1"
if exist "%SCRIPT%" del "%SCRIPT%" >nul

>"%SCRIPT%" echo if (Test-Path -LiteralPath "%~dp0sources\start-log.ps1") { . "%~dp0sources\start-log.ps1" }
>>"%SCRIPT%" echo # PATH as a fresh logon sees it: run-all.bat runs every script in ONE cmd process whose PATH
>>"%SCRIPT%" echo # predates step 0, so what step 0 installed (Scoop and its git) was invisible here - CI failed
>>"%SCRIPT%" echo # on "git-bash.exe not found" right after the duplicate Program Files git went away (2026-11-30).
>>"%SCRIPT%" echo $env:Path = (@([Environment]::GetEnvironmentVariable('Path', 'Machine'), [Environment]::GetEnvironmentVariable('Path', 'User'), $env:Path) -join ';')
>>"%SCRIPT%" echo $failures = New-Object System.Collections.ArrayList
>>"%SCRIPT%" echo function Add-Failure([string]$name) { if (-not $failures.Contains($name)) { $null = $failures.Add($name) } }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # HKCR is not a PowerShell drive by default.
>>"%SCRIPT%" echo if (-not (Get-PSDrive -Name HKCR -ErrorAction SilentlyContinue)) {
>>"%SCRIPT%" echo     New-PSDrive -Name HKCR -PSProvider Registry -Root HKEY_CLASSES_ROOT -Scope Script ^| Out-Null
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo function Set-ShellEntry([string]$root, [string]$key, [string]$label, [string]$icon, [string]$command) {
>>"%SCRIPT%" echo     $base = "HKCR:\$root\shell\$key"
>>"%SCRIPT%" echo     try {
>>"%SCRIPT%" echo         New-Item -Path $base -Force -ErrorAction Stop ^| Out-Null
>>"%SCRIPT%" echo         New-Item -Path "$base\command" -Force -ErrorAction Stop ^| Out-Null
>>"%SCRIPT%" echo         Set-ItemProperty -Path $base -Name '(default)' -Value $label -ErrorAction Stop
>>"%SCRIPT%" echo         if ($icon) { Set-ItemProperty -Path $base -Name 'Icon' -Value $icon -ErrorAction Stop }
>>"%SCRIPT%" echo         Set-ItemProperty -Path "$base\command" -Name '(default)' -Value $command -ErrorAction Stop
>>"%SCRIPT%" echo     } catch { Write-Host "  $root\$key : $($_.Exception.Message)" -ForegroundColor Yellow; Add-Failure "$root\$key"; return }
>>"%SCRIPT%" echo     # Verify by reading back, not by trusting the write.
>>"%SCRIPT%" echo     $back = (Get-ItemProperty -Path "$base\command" -Name '(default)' -ErrorAction SilentlyContinue).'(default)'
>>"%SCRIPT%" echo     if ($back -ne $command) { Write-Host "  $root\$key did not persist" -ForegroundColor Red; Add-Failure "$root\$key" }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo function Remove-ShellEntry([string]$root, [string]$key) {
>>"%SCRIPT%" echo     $base = "HKCR:\$root\shell\$key"
>>"%SCRIPT%" echo     if (Test-Path $base) { Remove-Item $base -Recurse -Force -ErrorAction SilentlyContinue }
>>"%SCRIPT%" echo     if (Test-Path $base) { Write-Host "  $root\$key could not be removed" -ForegroundColor Red; Add-Failure "remove $root\$key" }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo $roots = @('Directory\Background', 'Directory', 'Drive')
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host "Enabling classic context menu (always show full menu)..." -ForegroundColor Cyan
>>"%SCRIPT%" echo $classicKey = 'HKCU:\Software\Classes\CLSID\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}\InprocServer32'
>>"%SCRIPT%" echo try { New-Item -Path $classicKey -Force -ErrorAction Stop ^| Out-Null; Set-ItemProperty -Path $classicKey -Name '(default)' -Value '' -Force -ErrorAction Stop } catch { Write-Host "Classic context menu: $($_.Exception.Message)" -ForegroundColor Yellow }
>>"%SCRIPT%" echo # The empty (default) VALUE is what switches the full menu on; the key alone does nothing.
>>"%SCRIPT%" echo $classicValue = (Get-ItemProperty -Path $classicKey -Name '(default)' -ErrorAction SilentlyContinue)
>>"%SCRIPT%" echo if ($null -eq $classicValue -or $classicValue.'(default)' -ne '') { Write-Host "Classic context menu value is not set." -ForegroundColor Red; Add-Failure 'classic context menu' }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host "Adding 'Open in Terminal as Administrator'..." -ForegroundColor Cyan
:: %%V (not %V) so CMD emits a literal %V for Explorer to substitute. Inside a PowerShell
:: single-quoted string a double quote needs no escaping, so "" here really is two of them.
>>"%SCRIPT%" echo $cmdCommand = 'powershell -WindowStyle Hidden -Command "Start-Process cmd -ArgumentList ''/k cd /d ""%%V""'' -Verb RunAs"'
>>"%SCRIPT%" echo foreach ($r in $roots) { Set-ShellEntry $r 'OpenTerminalAdmin' 'Open in Terminal as Administrator' 'cmd.exe' $cmdCommand }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host "Adding 'Open in PowerShell as Administrator'..." -ForegroundColor Cyan
>>"%SCRIPT%" echo $psCommand = 'powershell -WindowStyle Hidden -Command "Start-Process powershell -ArgumentList ''-NoExit -Command cd ''''""%%V""'''''' -Verb RunAs"'
>>"%SCRIPT%" echo foreach ($r in $roots) { Set-ShellEntry $r 'OpenPowerShellAdmin' 'Open in PowerShell as Administrator' 'powershell.exe' $psCommand }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Git comes from its real installer (step 0, Program Files, for every account); the Scoop copy is
>>"%SCRIPT%" echo # retired there, so it is no longer looked up here. Resolved from the git on PATH first (any custom
>>"%SCRIPT%" echo # install folder), then the Program Files folders. No Git = the entry is not added, and a failure.
>>"%SCRIPT%" echo $gitBash = $null
>>"%SCRIPT%" echo $gitCandidates = New-Object System.Collections.ArrayList
>>"%SCRIPT%" echo $gitCmd = Get-Command git.exe -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo if ($gitCmd) { $null = $gitCandidates.Add((Join-Path (Split-Path (Split-Path $gitCmd.Source -Parent) -Parent) 'git-bash.exe')) }
>>"%SCRIPT%" echo $null = $gitCandidates.Add("$env:ProgramFiles\Git\git-bash.exe")
>>"%SCRIPT%" echo $null = $gitCandidates.Add("${env:ProgramFiles(x86)}\Git\git-bash.exe")
>>"%SCRIPT%" echo $gitBash = $gitCandidates ^| Where-Object { $_ -and (Test-Path $_) } ^| Select-Object -First 1
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Git's own non-admin "Git Bash Here" (git_shell) and "Git GUI Here" (git_gui) entries. Step 0 installs Git
>>"%SCRIPT%" echo # without those components, so on a fresh machine they are absent and this is a check; an older install
>>"%SCRIPT%" echo # (or one made by hand) has them, and they are removed so only the admin entry below remains.
>>"%SCRIPT%" echo Write-Host "Checking the default 'Git Bash Here' / 'Git GUI Here' entries are absent..." -ForegroundColor Cyan
>>"%SCRIPT%" echo foreach ($r in 'Directory\Background', 'Directory') { foreach ($gitKey in 'git_shell', 'git_gui') { Remove-ShellEntry $r $gitKey } }
>>"%SCRIPT%" echo if ($gitBash) {
>>"%SCRIPT%" echo     Write-Host "Adding 'Open Git Bash here as Administrator' -> $gitBash" -ForegroundColor Cyan
>>"%SCRIPT%" echo     $gitCommand = 'powershell -WindowStyle Hidden -Command "Start-Process ''' + $gitBash + ''' -ArgumentList ''--cd=""%%V""'' -Verb RunAs"'
>>"%SCRIPT%" echo     foreach ($r in $roots) { Set-ShellEntry $r 'OpenGitBashAdmin' 'Open Git Bash here as Administrator' $gitBash $gitCommand }
>>"%SCRIPT%" echo } else {
>>"%SCRIPT%" echo     # Git is 0-init-prereqs.bat's job; this script does not install it, it says so.
>>"%SCRIPT%" echo     Write-Host "git-bash.exe not found - run 0-init-prereqs.bat; the Git Bash entry was NOT added." -ForegroundColor Red
>>"%SCRIPT%" echo     Add-Failure 'Git Bash entry (git-bash.exe missing - run 0-init-prereqs.bat)'
>>"%SCRIPT%" echo     foreach ($r in $roots) { Remove-ShellEntry $r 'OpenGitBashAdmin' }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # WezTerm comes from its installer (2-setup-windows.bat, winget, Program Files); no Scoop lookup.
>>"%SCRIPT%" echo $wezTerm = @("$env:ProgramFiles\WezTerm\wezterm-gui.exe", "${env:ProgramFiles(x86)}\WezTerm\wezterm-gui.exe") ^| Where-Object { Test-Path $_ } ^| Select-Object -First 1
>>"%SCRIPT%" echo Write-Host "Removing WezTerm installer default (non-admin) entries..." -ForegroundColor Cyan
>>"%SCRIPT%" echo foreach ($r in $roots) { Remove-ShellEntry $r 'Open WezTerm here' }
>>"%SCRIPT%" echo if ($wezTerm) {
>>"%SCRIPT%" echo     Write-Host "Adding 'Open in WezTerm as Administrator' -> $wezTerm" -ForegroundColor Cyan
>>"%SCRIPT%" echo     # One argument string with the folder in double quotes (\" in the outer command line). Start-Process
>>"%SCRIPT%" echo     # joins -ArgumentList with plain spaces and quotes nothing, so the old ''--cwd'',''%%V'' reached
>>"%SCRIPT%" echo     # WezTerm as "--cwd C:\a b": any folder with a space opened WezTerm in the wrong place and ran "b".
>>"%SCRIPT%" echo     # A trailing backslash (a drive root, D:\) is doubled so it cannot escape the closing quote.
>>"%SCRIPT%" echo     $wezCommand = 'powershell -WindowStyle Hidden -Command "Start-Process ''' + $wezTerm + ''' -ArgumentList (''start --no-auto-connect --cwd \"'' + (''%%V'' -replace ''\\$'', ''\\'') + ''\"'') -Verb RunAs"'
>>"%SCRIPT%" echo     foreach ($r in $roots) { Set-ShellEntry $r 'OpenWezTermAdmin' 'Open in WezTerm as Administrator' $wezTerm $wezCommand }
>>"%SCRIPT%" echo } else {
>>"%SCRIPT%" echo     # WezTerm is 2-setup-windows.bat's job. In the CI container script 2 does not run (no winget on
>>"%SCRIPT%" echo     # Server Core), so there it is expected to be absent; anywhere else it is a failure.
>>"%SCRIPT%" echo     if ($env:PCSETUP_CI -eq '1') { Write-Host "wezterm-gui.exe not found (CI: script 2 does not run here); no WezTerm entry." -ForegroundColor Yellow }
>>"%SCRIPT%" echo     else { Write-Host "wezterm-gui.exe not found - run 2-setup-windows.bat; the WezTerm entry was NOT added." -ForegroundColor Red; Add-Failure 'WezTerm entry (WezTerm missing - run 2-setup-windows.bat)' }
>>"%SCRIPT%" echo     foreach ($r in $roots) { Remove-ShellEntry $r 'OpenWezTermAdmin' }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host "Restarting Explorer..." -ForegroundColor Cyan
>>"%SCRIPT%" echo Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo Start-Sleep -Seconds ^2
>>"%SCRIPT%" echo if (-not (Get-Process explorer -ErrorAction SilentlyContinue) -and (Test-Path "$env:SystemRoot\explorer.exe")) { Start-Process explorer.exe }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host ""
>>"%SCRIPT%" echo if ($failures.Count -gt 0) {
>>"%SCRIPT%" echo     Write-Host "Context menu setup finished with failures: $($failures -join ', ')" -ForegroundColor Red
>>"%SCRIPT%" echo     exit 1
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo Write-Host "Done!" -ForegroundColor Green

:: Test hook: write the PowerShell file and stop (parsed under Windows PowerShell 5.1 by
:: tests\root-scripts.tests.ps1 without changing anything on the machine).
if /I "%PCSETUP_GENERATE_ONLY%"=="1" (
    echo Generated %SCRIPT%
    endlocal & exit /b 0
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%"
set "CM_EXIT=%errorlevel%"
if %CM_EXIT% neq 0 (
    echo.
    echo Context menu setup finished with exit code %CM_EXIT%.
    echo Generated script: %SCRIPT%
) else (
    del "%SCRIPT%" >nul 2>&1
)
endlocal & exit /b %CM_EXIT%
