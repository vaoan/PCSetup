@echo off
if /I "%PCSETUP_CI%"=="1" goto :after_admin_check
:: Test hook (same as 5-move-profile-folders.bat / update-all.bat): write the PowerShell file and stop.
if /I "%PCSETUP_GENERATE_ONLY%"=="1" goto :after_admin_check
:: Auto-elevate to Administrator
powershell -NoProfile -ExecutionPolicy Bypass -Command "$p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent()); if ($p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { exit 0 } else { exit 1 }" >nul 2>&1
if %errorlevel% neq 0 (
    powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process '%~f0' -Verb RunAs"
    exit /b
)
:after_admin_check

setlocal
set "PSModulePath="

set "SCRIPT=%TEMP%\temp-work-setup.ps1"
if exist "%SCRIPT%" del "%SCRIPT%" >nul

>"%SCRIPT%" echo if (Test-Path -LiteralPath "%~dp0..\sources\start-log.ps1") { . "%~dp0..\sources\start-log.ps1" }
>>"%SCRIPT%" echo # PATH as a fresh logon sees it (winget, scoop installed by step 0 after this window opened).
>>"%SCRIPT%" echo $env:Path = (@([Environment]::GetEnvironmentVariable('Path', 'Machine'), [Environment]::GetEnvironmentVariable('Path', 'User'), $env:Path) -join ';')
>>"%SCRIPT%" echo [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072
>>"%SCRIPT%" echo $failures = New-Object System.Collections.ArrayList
>>"%SCRIPT%" echo function Add-Failure([string]$name) { if (-not $failures.Contains($name)) { $null = $failures.Add($name) } }
>>"%SCRIPT%" echo # One-line live status for the installers (shared with the numbered scripts).
>>"%SCRIPT%" echo . "%~dp0..\sources\status-line.ps1"
>>"%SCRIPT%" echo # Invoke-UserUninstall: removes a per-user copy with this elevated process's own rights (no UAC prompt).
>>"%SCRIPT%" echo . "%~dp0..\sources\winget-scope.ps1"
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host "=== Work Apps Setup ===" -ForegroundColor Cyan
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Without winget, "winget list" throws CommandNotFound and leaves $LASTEXITCODE at the previous
>>"%SCRIPT%" echo # native call, so missing apps would read as installed. Checked once, up front.
>>"%SCRIPT%" echo $wingetReady = [bool](Get-Command winget -ErrorAction SilentlyContinue)
>>"%SCRIPT%" echo if (-not $wingetReady) { Write-Host "winget is missing (App Installer); nothing below can be installed." -ForegroundColor Red }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Same grace period as scripts 2 and 6: an installer that hands off to an updater is not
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
>>"%SCRIPT%" echo # Scope-aware detection from the uninstall entries, not "winget list": winget calls a per-user
>>"%SCRIPT%" echo # copy "installed" too, and then never installs the all-users one. HKLM (both views) = for every
>>"%SCRIPT%" echo # account, HKCU = this account only.
>>"%SCRIPT%" echo function Get-ArpEntry([string]$match, [ValidateSet('Machine', 'User')][string]$scope) {
>>"%SCRIPT%" echo     $keys = if ($scope -eq 'Machine') { @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*') } else { @('HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*') }
>>"%SCRIPT%" echo     @(Get-ItemProperty -Path $keys -ErrorAction SilentlyContinue ^| Where-Object { $_.DisplayName -like $match })
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo function Test-MachineCopy($entry) {
>>"%SCRIPT%" echo     if ($entry.Machine) { return [bool](^& $entry.Machine) }
>>"%SCRIPT%" echo     return (@(Get-ArpEntry $entry.Match 'Machine').Count -gt 0)
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo function Test-UserCopy($entry) { return (@(Get-ArpEntry $entry.Match 'User').Count -gt 0) }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Retires this account's own copy: closes only the processes running from its folder, then
>>"%SCRIPT%" echo # "winget uninstall --scope user", then the entry's own quiet uninstaller if winget left it.
>>"%SCRIPT%" echo # The app's settings (AppData) are not deleted by either. $true when no per-user copy is left.
>>"%SCRIPT%" echo function Remove-UserCopy($entry) {
>>"%SCRIPT%" echo     if (-not (Test-UserCopy $entry)) { return $true }
>>"%SCRIPT%" echo     Write-Host "Removing the per-user $($entry.Name) (this account only; settings are kept)..." -ForegroundColor Cyan
>>"%SCRIPT%" echo     foreach ($e in @(Get-ArpEntry $entry.Match 'User')) {
>>"%SCRIPT%" echo         $dir = [string]$e.InstallLocation
>>"%SCRIPT%" echo         $dir = $dir.Trim().Trim('"').TrimEnd('\')
>>"%SCRIPT%" echo         if ($dir -and (Test-Path -LiteralPath $dir)) { Get-Process -ErrorAction SilentlyContinue ^| Where-Object { $_.Path -and $_.Path.StartsWith($dir + '\', [StringComparison]::OrdinalIgnoreCase) } ^| Stop-Process -Force -ErrorAction SilentlyContinue }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     Start-Sleep -Seconds 2
>>"%SCRIPT%" echo     # Not "winget uninstall --scope user": winget refuses it elevated, and run unelevated an
>>"%SCRIPT%" echo     # uninstaller can raise a UAC prompt. The app's own silent uninstaller, started from here.
>>"%SCRIPT%" echo     foreach ($e in @(Get-ArpEntry $entry.Match 'User')) { $null = Invoke-UserUninstall $e }
>>"%SCRIPT%" echo     return (Wait-InstalledCheck { -not (Test-UserCopy $entry) } 60)
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Check (all-users copy present?) -^> act (retire the per-user copy, install --scope machine) -^>
>>"%SCRIPT%" echo # verify (the all-users uninstall entry, polled) -^> record. A per-user copy next to a verified
>>"%SCRIPT%" echo # all-users one is retired too, so each account sees one app.
>>"%SCRIPT%" echo function Install-MachineApp($entry) {
>>"%SCRIPT%" echo     if (-not $wingetReady) { Write-Host "$($entry.Name) FAILED: winget is missing." -ForegroundColor Red; Add-Failure $entry.Name; return }
>>"%SCRIPT%" echo     if (Test-MachineCopy $entry) { Write-Host "$($entry.Name) already installed for all users, skipping..." -ForegroundColor Yellow }
>>"%SCRIPT%" echo     elseif (-not (Remove-UserCopy $entry)) { Write-Host "$($entry.Name) FAILED: the per-user copy could not be removed, so the all-users install was not attempted." -ForegroundColor Red; Add-Failure "$($entry.Name) (per-user copy)"; return }
>>"%SCRIPT%" echo     else {
>>"%SCRIPT%" echo         Write-Host "Installing $($entry.Name) for all users via winget..." -ForegroundColor Cyan
>>"%SCRIPT%" echo         # -e (exact id) matters: without it winget can match a different package entirely.
>>"%SCRIPT%" echo         $null = Invoke-CommandWithStatus -Label "Installing $($entry.Name) (winget, all users)" -FilePath winget.exe -ArgumentList "install", "--id", $entry.Id, "-e", "--scope", "machine", "--silent", "--accept-package-agreements", "--accept-source-agreements", "--disable-interactivity" -WatchProcess msiexec -WatchService msiserver
>>"%SCRIPT%" echo         if (Wait-InstalledCheck { Test-MachineCopy $entry }) { Write-Host "$($entry.Name) installed for all users." -ForegroundColor Green }
>>"%SCRIPT%" echo         else { Write-Host "$($entry.Name) FAILED to install for all users." -ForegroundColor Red; Add-Failure $entry.Name; return }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     if ((Test-MachineCopy $entry) -and (Test-UserCopy $entry)) { if (-not (Remove-UserCopy $entry)) { Write-Host "The per-user $($entry.Name) could not be removed." -ForegroundColor Red; Add-Failure "$($entry.Name) (per-user copy)" } }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Real installers, for every account (winget --scope machine; each id was checked with
>>"%SCRIPT%" echo # "winget show --id X -e --scope machine" on 2026-12-01). Match = the uninstall entry's DisplayName.
>>"%SCRIPT%" echo # Slack's all-users package is an MSIX that winget provisions, so it has no uninstall entry: it is
>>"%SCRIPT%" echo # recognised as a provisioned package. Figma's is an MSI. Scoop = the old portable package,
>>"%SCRIPT%" echo # retired below once the installed one verified.
>>"%SCRIPT%" echo $wingetApps = @(
>>"%SCRIPT%" echo     @{ Id = 'SlackTechnologies.Slack'; Name = 'Slack';    Match = 'Slack*';    Scoop = 'slack'; Machine = { [bool](Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue ^| Where-Object { $_.DisplayName -like '*Slack*' }) } },
>>"%SCRIPT%" echo     @{ Id = 'Amazon.AWSCLI';           Name = 'AWS CLI';  Match = 'AWS Command Line Interface*'; Scoop = 'aws' },
>>"%SCRIPT%" echo     @{ Id = 'LinearOrbit.Linear';      Name = 'Linear';   Match = 'Linear*' },
>>"%SCRIPT%" echo     @{ Id = 'Figma.Figma';             Name = 'Figma';    Match = 'Figma*' },
>>"%SCRIPT%" echo     @{ Id = 'Codeium.Windsurf';        Name = 'Windsurf'; Match = 'Windsurf*' }
>>"%SCRIPT%" echo )
>>"%SCRIPT%" echo foreach ($entry in $wingetApps) { Install-MachineApp $entry }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Docker Desktop belongs to 2-setup-windows.bat (one owner per thing): checked, never installed here.
>>"%SCRIPT%" echo if (Test-Path -LiteralPath "$env:ProgramFiles\Docker\Docker\Docker Desktop.exe") { Write-Host "Docker Desktop is installed (by 2-setup-windows.bat)." -ForegroundColor Green }
>>"%SCRIPT%" echo else { Write-Host "Docker Desktop is missing: it is installed by 2-setup-windows.bat - run that script." -ForegroundColor Red; Add-Failure 'Docker Desktop (run 2-setup-windows.bat)' }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Scoop is only used to find (and retire) old portable copies, so it is optional here.
>>"%SCRIPT%" echo function Test-ScoopApp([string]$package) {
>>"%SCRIPT%" echo     # The 'current' junction, not "scoop list" (a failed install stays listed with Info='Install
>>"%SCRIPT%" echo     # failed') and not "scoop prefix" (it prints "Could not find app path" into the run log).
>>"%SCRIPT%" echo     $roots = @($env:SCOOP, (Join-Path $env:USERPROFILE 'scoop'), $env:SCOOP_GLOBAL, (Join-Path $env:ProgramData 'scoop')) ^| Where-Object { $_ }
>>"%SCRIPT%" echo     foreach ($root in $roots) { if (Test-Path -LiteralPath (Join-Path $root "apps\$package\current")) { return $true } }
>>"%SCRIPT%" echo     return $false
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo . "%~dp0..\sources\remove-scoop-copy.ps1"
>>"%SCRIPT%" echo foreach ($entry in $wingetApps) {
>>"%SCRIPT%" echo     if (-not $entry.Scoop -or -not (Test-ScoopApp $entry.Scoop)) { continue }
>>"%SCRIPT%" echo     if (-not (Test-MachineCopy $entry)) { Write-Host "Keeping the Scoop copy of $($entry.Name): the installed version is missing." -ForegroundColor Yellow; continue }
>>"%SCRIPT%" echo     if (-not (Remove-ScoopCopy -Package $entry.Scoop -Name $entry.Name)) { Add-Failure "$($entry.Name) (old Scoop copy)" }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo # Repoint pins and shortcuts left aiming at a removed Scoop copy (warns only).
>>"%SCRIPT%" echo $null = Repair-ScoopShortcuts
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host ""
>>"%SCRIPT%" echo if ($failures.Count -gt 0) {
>>"%SCRIPT%" echo     Write-Host "=== Setup finished with failures: $($failures -join ', ') ===" -ForegroundColor Red
>>"%SCRIPT%" echo     exit 1
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo Write-Host "=== Setup Complete ===" -ForegroundColor Green

if /I "%PCSETUP_GENERATE_ONLY%"=="1" (
    echo Generated: %SCRIPT%
    exit /b 0
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%"
set "WK_EXIT=%errorlevel%"
if %WK_EXIT% neq 0 (
    echo.
    echo Work setup finished with exit code %WK_EXIT%.
    echo Generated script: %SCRIPT%
) else (
    del "%SCRIPT%" >nul 2>&1
)
endlocal & exit /b %WK_EXIT%
