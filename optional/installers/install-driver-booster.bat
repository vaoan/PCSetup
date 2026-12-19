@echo off
:: install-driver-booster.bat
:: Installs IObit Driver Booster for every Windows account on this PC (winget, silent), then
:: removes the tasks, services and autostarts its installer adds. Optional: the setup does not
:: install it. Unattended; the window closes by itself. uninstall\driver-booster.bat removes it.
::
:: One file per installer: the PowerShell under the #PCSETUP-POWERSHELL line is written to
:: %TEMP% and run from there. PCSETUP_GENERATE_ONLY=1 writes it and stops (tests).
if "%PCSETUP_GENERATE_ONLY%"=="1" goto :after_admin_check
:: Auto-elevate to Administrator
net session >nul 2>&1
if %errorlevel% neq 0 (
    if "%~1"=="" (
        powershell -Command "Start-Process '%~f0' -Verb RunAs"
    ) else (
        powershell -Command "Start-Process '%~f0' -ArgumentList '%*' -Verb RunAs"
    )
    exit /b
)
:after_admin_check

setlocal
:: Windows PowerShell must not inherit PowerShell 7's PSModulePath (see CLAUDE.md, convention 1).
set "PSModulePath="
title Install Driver Booster
set "PCSETUP_SELF=%~f0"
set "PCSETUP_INSTALLER_DIR=%~dp0"
set "PCSETUP_PS1=%TEMP%\pcsetup-install-driver-booster.ps1"
powershell -NoProfile -ExecutionPolicy Bypass -Command "$l = [IO.File]::ReadAllLines($env:PCSETUP_SELF); $i = [Array]::IndexOf($l, '#PCSETUP-POWERSHELL'); if ($i -lt 0) { exit 3 }; [IO.File]::WriteAllLines($env:PCSETUP_PS1, [string[]]$l[($i + 1)..($l.Length - 1)])"
if errorlevel 1 (
    echo Could not write %PCSETUP_PS1%
    endlocal
    exit /b 3
)
if "%PCSETUP_GENERATE_ONLY%"=="1" (
    endlocal
    exit /b 0
)
powershell -NoProfile -ExecutionPolicy Bypass -File "%PCSETUP_PS1%" %*
set "RC=%errorlevel%"
del "%PCSETUP_PS1%" >nul 2>&1
endlocal & exit /b %RC%

#PCSETUP-POWERSHELL
# install-driver-booster (the PowerShell half of install-driver-booster.bat)
# Installs IObit Driver Booster for every Windows account on this PC, newest version, unattended,
# and then removes everything it starts on its own.
#
# Optional on purpose: the setup stopped installing it on 2026-12-01 and nothing else here does.
# uninstall\driver-booster.bat removes it completely again.
#
# Source: winget (IObit.DriverBooster, IObit's own Inno setup from cdn.iobit.com, hash-checked by
# winget, run silently). It installs into Program Files (x86)\IObit\Driver Booster with an HKLM
# uninstall entry, so it is there for every account. winget belongs to step 0: a winget that does
# not run is a failure that points there.
#
# What the installer adds by itself, and this script takes away again: elevated logon tasks
# ("Driver Booster Scheduler", "Update", "SkipUAC (<user>)"), services, Run values, Startup
# shortcuts and the background processes. sources\remove-driver-booster-autostart.ps1 does that
# (matched by the \IObit\ install path, not by task names, which change between versions). The app
# stays and opens from its shortcut, with a UAC prompt. An update of Driver Booster puts the tasks
# back: run this file again afterwards, it only cleans up when the program is already installed.
#
# Check -> act -> verify -> record. Exit 0 = installed, signed by IObit, nothing left autostarting.

$ErrorActionPreference = 'Continue'
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host 'Run install-driver-booster.bat: it elevates to Administrator by itself.' -ForegroundColor Red
    exit 1
}
$installerDir = $env:PCSETUP_INSTALLER_DIR
$failures = New-Object System.Collections.ArrayList
$notes = New-Object System.Collections.ArrayList

$logDir = Join-Path $env:LOCALAPPDATA 'PCSetup'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
try { Start-Transcript -Path (Join-Path $logDir 'install-driver-booster.log') -Append | Out-Null } catch { }

# One-line live status for the installer (shared with the numbered scripts).
. (Join-Path $installerDir '..\..\sources\status-line.ps1')
$null = Disable-ConsoleQuickEdit

try { $host.UI.RawUI.WindowTitle = 'Install Driver Booster' } catch { }
Write-Host 'Installing Driver Booster for all users...' -ForegroundColor Cyan
Write-Host ''

$wingetId = 'IObit.DriverBooster'
$autostartHelper = Join-Path $installerDir '..\..\sources\remove-driver-booster-autostart.ps1'

# ---------------------------------------------------------------------------------------------
# Detection: the program's own uninstall entry (machine-wide, both registry views), never a path.
# ---------------------------------------------------------------------------------------------
function Get-DriverBoosterInstall {
    $roots = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
    )
    foreach ($root in $roots) {
        foreach ($key in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            $entry = Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction SilentlyContinue
            if (-not $entry -or [string]$entry.DisplayName -notmatch '^Driver Booster') { continue }
            # The program sits in a versioned folder under InstallLocation (...\Driver Booster\14.1.0),
            # which the entry names only in DisplayIcon. The first version looked for the exe in
            # InstallLocation itself and called a finished install failed (2026-12-17).
            $dir = ([string]$entry.InstallLocation).Trim('"').TrimEnd('\')
            $candidates = @(([string]$entry.DisplayIcon -replace ',\s*-?\d+$', '').Trim('"'))
            if ($dir) {
                $candidates += Join-Path $dir 'DriverBooster.exe'
                $candidates += @(Get-ChildItem -LiteralPath $dir -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending | ForEach-Object { Join-Path $_.FullName 'DriverBooster.exe' })
            }
            $exe = $candidates | Where-Object { $_ -and $_ -like '*\DriverBooster.exe' -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
            if (-not $exe) { continue }
            $dir = Split-Path -Parent $exe
            return [pscustomobject]@{ Name = [string]$entry.DisplayName; Version = [string]$entry.DisplayVersion; Dir = $dir; Exe = $exe }
        }
    }
    return $null
}

function Test-IObitSigned([string]$path) {
    $sig = Get-AuthenticodeSignature -LiteralPath $path
    # The certificate's organisation is written "lObit Co., Ltd" - a lower-case L, not a capital i
    # (read from 14.1.0 as winget installed it from cdn.iobit.com, 2026-12-17). Both spellings pass.
    return ($sig.Status -eq 'Valid' -and $sig.SignerCertificate -and $sig.SignerCertificate.Subject -cmatch 'O="?[Il]Obit Co')
}

function Test-WingetRuns {
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { return $false }
    # Not "| Select-Object -First 1": that stops winget's pipeline and 5.1 then reports exit -1.
    $lines = @(& winget --version 2>$null)
    return ($LASTEXITCODE -eq 0 -and [string]$lines[0] -match '^v\d')
}

# ---------------------------------------------------------------------------------------------
# Install (only when it is not there). An installed copy is left at its version: Driver Booster
# offers its own updates when it is opened.
# ---------------------------------------------------------------------------------------------
$found = Get-DriverBoosterInstall
if ($found) {
    Write-Host "$($found.Name) $($found.Version) already installed, skipping the installer." -ForegroundColor Yellow
}
elseif (-not (Test-WingetRuns)) {
    Write-Host 'winget does not run. Step 0 (0-init-prereqs.bat) owns it: run that first.' -ForegroundColor Red
    $null = $failures.Add('winget (run 0-init-prereqs.bat)')
}
else {
    # IObit's setup starts its own AutoUpdate.exe when the files are in place and waits for it. On
    # 2026-12-17 that updater never returned and the "silent" install sat there for good (0 % CPU,
    # no window). A hidden watcher gives an updater started from an \IObit\ folder 60 s and then
    # stops it; the setup goes on by itself. It ends with this script, or after 20 minutes.
    $watcherCode = @"
`$end = (Get-Date).AddMinutes(20)
while ((Get-Date) -lt `$end -and (Get-Process -Id $PID -ErrorAction SilentlyContinue)) {
    Start-Sleep -Seconds 5
    foreach (`$u in @(Get-Process -Name AutoUpdate -ErrorAction SilentlyContinue)) {
        if (`$u.Path -like '*\IObit\*' -and `$u.StartTime -lt (Get-Date).AddSeconds(-60)) { Stop-Process -Id `$u.Id -Force -ErrorAction SilentlyContinue }
    }
}
"@
    $watcher = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -WindowStyle Hidden -PassThru `
        -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($watcherCode)))    $res = Invoke-CommandWithStatus -Label 'Installing Driver Booster (winget)' -FilePath 'winget' `
        -ArgumentList 'install', '--id', $wingetId, '-e', '--silent', '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity' `
        -WatchProcess 'driver_booster_setup', 'DriverBooster'
    Write-Host ("winget exited with code {0} after {1:0}s." -f $res.ExitCode, $res.Elapsed.TotalSeconds) -ForegroundColor DarkGray
    # winget's exit code is not trusted; Inno's first process can also return before the files land.
    $deadline = (Get-Date).AddSeconds(90)
    while (-not (Get-DriverBoosterInstall) -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 3 }
    if ($watcher) { Stop-Process -Id $watcher.Id -Force -ErrorAction SilentlyContinue }
    $found = Get-DriverBoosterInstall
    if (-not $found -and $res.Output) { @($res.Output -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 5) | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray } }
}

# ---------------------------------------------------------------------------------------------
# Verify the program, then strip what it starts on its own (also on a re-run after an update).
# ---------------------------------------------------------------------------------------------
if (-not $found) {
    if ($failures.Count -eq 0) { Write-Host 'Driver Booster FAILED to install.' -ForegroundColor Red; $null = $failures.Add('Driver Booster') }
}
else {
    if (Test-IObitSigned $found.Exe) { Write-Host "$($found.Name) $($found.Version): $($found.Exe)" -ForegroundColor Green }
    else { Write-Host "$($found.Exe) is not signed by IObit." -ForegroundColor Red; $null = $failures.Add('Driver Booster signature') }

    if (-not (Test-Path -LiteralPath $autostartHelper)) {
        Write-Host "Missing $autostartHelper - its tasks and services are still there." -ForegroundColor Red
        $null = $failures.Add('Driver Booster autostart cleanup (helper missing)')
    }
    else {
        Write-Host ''
        Write-Host 'Removing what Driver Booster starts on its own (tasks, services, autostarts)...' -ForegroundColor Cyan
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $autostartHelper
        if ($LASTEXITCODE -ne 0) { $null = $failures.Add('Driver Booster autostart cleanup') }
    }
    $null = $notes.Add('It opens from its Start menu shortcut, with a UAC prompt. After it updates itself, run this file again to remove its tasks.')
    $null = $notes.Add('To remove it completely: uninstall\driver-booster.bat')
}

Write-Host ''
foreach ($n in $notes) { Write-Host "NOTE: $n" -ForegroundColor Yellow }
try { Stop-Transcript | Out-Null } catch { }
if ($failures.Count -gt 0) {
    Write-Host "Driver Booster setup finished with failures: $($failures -join ', ')" -ForegroundColor Red
    exit 1
}
Write-Host 'Driver Booster setup complete!' -ForegroundColor Green
exit 0
