@echo off
:: install-itch.bat
:: Installs the itch.io app once for every Windows account on this PC (%ProgramFiles%\itch), from
:: itch.io's current installer, or updates it to the latest version when it is already there.
:: Unattended; the window closes by itself. Arguments: -NoLaunch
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
title Install itch
set "PCSETUP_SELF=%~f0"
set "PCSETUP_INSTALLER_DIR=%~dp0"
set "PCSETUP_PS1=%TEMP%\pcsetup-install-itch.ps1"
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
# install-itch.ps1
# Installs the itch.io app ONCE for every Windows account on this PC, at the newest version, from
# itch.io's own installer. The PowerShell half of install-itch.bat; runs unattended and closes when done.
#
# Source: the URL behind itch.io/app's download button (https://itch.io/app/download?platform=windows
# -> broth.itch.zone/install-itch/windows-amd64/LATEST/...), so it is always the current build;
# checked by its Authenticode signature (itch corp.) before it runs. winget's ItchIo.Itch is a
# per-user install pinned to one build hash, so it is not used.
#
# All users - how itch-setup behaves (measured 2026-11-30, itch-setup 1.31.0, itch 26.22.0):
#   - It is a per-user installer: by default it installs into %LOCALAPPDATA%\itch, and every later
#     start looks the folder up in HKCU\...\Uninstall\itch. It does accept --install-dir, so the
#     app goes to %ProgramFiles%\itch here, shared by every account.
#   - Another account has no HKCU entry, so a plain "itch-setup --prefer-launch" would install a
#     second copy into ITS profile. The all-users shortcuts therefore pass --install-dir too.
#   - itch updates itself into its install folder, so BUILTIN\Users get Modify on it - any account
#     can then update it unelevated.
#   - The itch:/itchio: links ("Install with the itch app" on the website) are registered for the
#     installing account only; they are added machine-wide (HKLM\SOFTWARE\Classes) here.
#   - The installer launches itch at the end, ELEVATED (it inherits this script's token). That
#     instance is closed and itch is reopened through explorer.exe at normal integrity, so games it
#     starts do not run as administrator.
#   - Each account keeps its own login, settings and library (%APPDATA%\itch).
#
# Check -> act -> verify -> record. Exit 0 = installed, current, and usable by every account.
#
# Parameters:
#   -NoLaunch  do not open itch at the end

param(
    [switch]$NoLaunch
)

# Elevation is the .bat's job (it runs this text from a temporary file).
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host 'Run install-itch.bat: it elevates to Administrator by itself.' -ForegroundColor Red
    exit 1
}
$installerDir = $env:PCSETUP_INSTALLER_DIR

$ErrorActionPreference = 'Continue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$failures = New-Object System.Collections.ArrayList
$notes = New-Object System.Collections.ArrayList

$logDir = Join-Path $env:LOCALAPPDATA 'PCSetup'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
try { Start-Transcript -Path (Join-Path $logDir 'install-itch.log') -Append | Out-Null } catch { }

# One-line live status for the installer (shared with the numbered scripts).
. (Join-Path $installerDir '..\..\sources\status-line.ps1')
$null = Disable-ConsoleQuickEdit

try { $host.UI.RawUI.WindowTitle = 'Install itch' } catch { }
Write-Host "Installing the itch.io app for all users..." -ForegroundColor Cyan
Write-Host ""

$installDir  = Join-Path $env:ProgramFiles 'itch'
$setupExe    = Join-Path $installDir 'itch-setup.exe'
$downloadUrl = 'https://itch.io/app/download?platform=windows'
$launchArgs  = "--prefer-launch --appname itch --install-dir=`"$installDir`""
$usersSid    = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-545')   # BUILTIN\Users, any language

# ---------------------------------------------------------------------------------------------
# Detection: itch-setup's own state file names the current version; its folder must hold itch.exe.
# ---------------------------------------------------------------------------------------------
function Get-ItchVersion {
    $state = Join-Path $installDir 'state.json'
    if (-not (Test-Path -LiteralPath $state)) { return $null }
    try { $cur = (Get-Content -LiteralPath $state -Raw | ConvertFrom-Json).current } catch { return $null }
    if ($cur -and (Test-Path -LiteralPath (Join-Path $installDir "app-$cur\itch.exe"))) { return $cur }
    return $null
}

function Test-ItchSigned([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return $false }
    $sig = Get-AuthenticodeSignature -LiteralPath $path
    return ($sig.Status -eq 'Valid' -and $sig.SignerCertificate -and $sig.SignerCertificate.Subject -match 'itch corp')
}

function Stop-ItchFromHere {
    # Only itch processes running out of the shared folder; another account's or a per-user copy
    # elsewhere is not touched.
    Get-Process -Name 'itch' -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -and $_.Path.StartsWith($installDir, [StringComparison]::OrdinalIgnoreCase) } |
        Stop-Process -Force -ErrorAction SilentlyContinue
}

$wasRunning = [bool](Get-Process -Name 'itch' -ErrorAction SilentlyContinue)
$ranInstaller = $false
$before = Get-ItchVersion

# ---------------------------------------------------------------------------------------------
# Install, or bring an existing install to the latest version.
# ---------------------------------------------------------------------------------------------
if (-not $before) {
    $dlDir = Join-Path $env:TEMP ("pcsetup-itch-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dlDir -Force | Out-Null
    $setup = Join-Path $dlDir 'itch-setup.exe'
    Write-Host "Downloading the current itch installer..." -ForegroundColor Cyan
    & curl.exe -L --fail --retry 5 --retry-all-errors --retry-delay 3 --progress-bar -o $setup $downloadUrl
    $ok = ($LASTEXITCODE -eq 0) -and (Test-Path -LiteralPath $setup) -and ((Get-Item -LiteralPath $setup).Length -gt 1MB)
    if (-not $ok) { Write-Host "Installer download FAILED (curl exit $LASTEXITCODE)." -ForegroundColor Red }
    elseif (-not (Test-ItchSigned $setup)) {
        # A captive portal or error page would also "download"; only itch corp.'s signed binary runs.
        Write-Host "Installer signature check FAILED - not running it." -ForegroundColor Red
        $ok = $false
    }
    else { Write-Host ("Installer signed by itch corp. ({0:0} MB)." -f ((Get-Item -LiteralPath $setup).Length / 1MB)) -ForegroundColor Green }

    if ($ok) {
        $res = Invoke-CommandWithStatus -Label 'Installing itch' -FilePath $setup `
            -ArgumentList '--silent', '--appname', 'itch', "--install-dir=`"$installDir`"" -WatchProcess 'itch'
        Write-Host ("itch-setup exited with code {0} after {1:0}s." -f $res.ExitCode, $res.Elapsed.TotalSeconds) -ForegroundColor DarkGray
        $ranInstaller = $true
        # It launches the app elevated right before exiting; give that a moment to appear, then close it.
        Start-Sleep -Seconds 3
        Stop-ItchFromHere
    }
    Remove-Item -LiteralPath $dlDir -Recurse -Force -ErrorAction SilentlyContinue
}
else {
    Write-Host "itch $before is already installed in $installDir - checking for a newer version..." -ForegroundColor Yellow
    # $installDir is writable by every local account (BUILTIN\Users Modify, below), so the
    # itch-setup.exe in it could have been swapped by any of them. This script runs it ELEVATED, so
    # it must still be itch corp.'s signed binary - otherwise it is not run at all.
    if (-not (Test-ItchSigned $setupExe)) {
        $sig = Get-AuthenticodeSignature -LiteralPath $setupExe -ErrorAction SilentlyContinue
        Write-Host "$setupExe is NOT signed by itch corp. ($($sig.Status), $($sig.SignerCertificate.Subject)) - not running it." -ForegroundColor Red
        Write-Host "  Something replaced it. Reinstall itch: uninstall it, then run this script again." -ForegroundColor Red
        $null = $failures.Add('itch-setup.exe signature')
    }
    else {
        # --upgrade fetches the latest build if there is one and launches nothing (verified).
        $res = Invoke-CommandWithStatus -Label 'Updating itch' -FilePath $setupExe `
            -ArgumentList '--upgrade', '--silent', '--appname', 'itch', "--install-dir=`"$installDir`""
        $text = "$($res.Output)`n$($res.Error)"
        if ($text -match "up-to-date") { Write-Host "itch is up to date ($before)." -ForegroundColor Green }
        else { Write-Host "itch-setup --upgrade exited with code $($res.ExitCode)." -ForegroundColor DarkGray }
    }
}

# ---------------------------------------------------------------------------------------------
# Verify the install itself.
# ---------------------------------------------------------------------------------------------
$version = Get-ItchVersion
$itchExe = if ($version) { Join-Path $installDir "app-$version\itch.exe" } else { $null }
if ($itchExe -and (Test-ItchSigned $itchExe) -and (Test-Path -LiteralPath $setupExe)) {
    if ($before -and $before -ne $version) { Write-Host "itch updated $before -> $version." -ForegroundColor Green }
    Write-Host "itch ${version}: $installDir" -ForegroundColor Green
}
else {
    Write-Host "itch FAILED to install (log: $env:TEMP\itch-setup-log.txt)." -ForegroundColor Red
    $null = $failures.Add('itch')
}

if ($itchExe) {
    # -----------------------------------------------------------------------------------------
    # All users: write access so any account can let itch update itself.
    # -----------------------------------------------------------------------------------------
    function Test-UsersCanModify([string]$path) {
        $modify = [Security.AccessControl.FileSystemRights]::Modify
        foreach ($r in (Get-Acl -LiteralPath $path).Access) {
            try { $sid = $r.IdentityReference.Translate([Security.Principal.SecurityIdentifier]) } catch { continue }
            if ($sid -eq $usersSid -and $r.AccessControlType -eq 'Allow' -and
                ($r.FileSystemRights -band $modify) -eq $modify -and
                ($r.InheritanceFlags -band [Security.AccessControl.InheritanceFlags]::ContainerInherit)) { return $true }
        }
        return $false
    }
    if (Test-UsersCanModify $installDir) { Write-Host "All users can already update $installDir" -ForegroundColor Yellow }
    else {
        & icacls.exe $installDir /grant '*S-1-5-32-545:(OI)(CI)M' /T /C /Q | Out-Null
        if (Test-UsersCanModify $installDir) { Write-Host "Granted all users write access to $installDir" -ForegroundColor Green }
        else { Write-Host "Could not grant all users write access to $installDir" -ForegroundColor Red; $null = $failures.Add("Users access to $installDir") }
    }

    # -----------------------------------------------------------------------------------------
    # itch:/itchio: links for every account. .NET registry API: the value carries quotes and %1,
    # which reg.exe mangles (see CLAUDE.md, "Registry values must not be written from the batch layer").
    # -----------------------------------------------------------------------------------------
    $command = "`"$setupExe`" $launchArgs -- `"%1`""
    foreach ($proto in @('itch', 'itchio')) {
        try {
            $key = [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey("SOFTWARE\Classes\$proto")
            $key.SetValue('', "URL:$proto")
            $key.SetValue('URL Protocol', '')
            $icon = $key.CreateSubKey('DefaultIcon'); $icon.SetValue('', "`"$installDir\app.ico`",0"); $icon.Close()
            $cmd = $key.CreateSubKey('shell\open\command'); $cmd.SetValue('', $command); $cmd.Close()
            $key.Close()
        } catch { Write-Host "Registering $proto`: failed: $($_.Exception.Message)" -ForegroundColor Yellow }
        $check = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey("SOFTWARE\Classes\$proto\shell\open\command")
        if ($check -and $check.GetValue('') -eq $command) { Write-Host "Link handler $proto`: registered for all users." -ForegroundColor Green }
        else { Write-Host "Link handler $proto`: FAILED." -ForegroundColor Red; $null = $failures.Add("$proto`: protocol") }
        if ($check) { $check.Close() }
    }

    # -----------------------------------------------------------------------------------------
    # All-users shortcuts (with --install-dir), replacing the installer's per-user ones.
    # -----------------------------------------------------------------------------------------
    $shell = New-Object -ComObject WScript.Shell
    $publicLnk = Join-Path ([Environment]::GetFolderPath('CommonDesktopDirectory')) 'itch.lnk'
    foreach ($lnkPath in @((Join-Path ([Environment]::GetFolderPath('CommonPrograms')) 'itch.lnk'), $publicLnk)) {
        $lnk = $shell.CreateShortcut($lnkPath)
        if (-not ((Test-Path -LiteralPath $lnkPath) -and $lnk.TargetPath -eq $setupExe -and $lnk.Arguments -eq $launchArgs)) {
            $lnk.TargetPath = $setupExe
            $lnk.Arguments = $launchArgs
            $lnk.WorkingDirectory = $installDir
            $lnk.IconLocation = "$installDir\app.ico,0"
            $lnk.Description = 'itch.io'
            $lnk.Save()
        }
        $check = $shell.CreateShortcut($lnkPath)
        if ((Test-Path -LiteralPath $lnkPath) -and $check.TargetPath -eq $setupExe -and $check.Arguments -eq $launchArgs) { Write-Host "Shortcut (all users): $lnkPath" -ForegroundColor Green }
        else { Write-Host "Shortcut FAILED: $lnkPath" -ForegroundColor Red; $null = $failures.Add("Shortcut $lnkPath") }
    }
    $ownStartDir = Join-Path ([Environment]::GetFolderPath('Programs')) 'Itch Corp'
    foreach ($own in @((Join-Path ([Environment]::GetFolderPath('Desktop')) 'itch.lnk'), (Join-Path $ownStartDir 'itch.lnk'))) {
        if ((Test-Path -LiteralPath $own) -and $shell.CreateShortcut($own).TargetPath -eq $setupExe) {
            Remove-Item -LiteralPath $own -Force -ErrorAction SilentlyContinue
            Write-Host "Removed per-user duplicate: $own" -ForegroundColor DarkGray
        }
    }
    if ((Test-Path -LiteralPath $ownStartDir) -and -not (Get-ChildItem -LiteralPath $ownStartDir -Force)) { Remove-Item -LiteralPath $ownStartDir -Force -ErrorAction SilentlyContinue }

    # A copy this account installed earlier into its own profile wins over the shared one for it.
    $own = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\itch' -ErrorAction SilentlyContinue
    if ($own -and $own.InstallLocation -and ($own.InstallLocation.TrimEnd('\') -ne $installDir)) {
        $null = $notes.Add("This account also has its own itch in $($own.InstallLocation). Uninstall that one (Settings > Apps) so only the shared copy is used.")
    }

    # -----------------------------------------------------------------------------------------
    # Open itch, unelevated (explorer.exe starts the shortcut at the desktop's normal integrity).
    # -----------------------------------------------------------------------------------------
    if (-not $NoLaunch -and ($ranInstaller -or -not $wasRunning) -and (Test-Path -LiteralPath $publicLnk)) {
        Start-Process -FilePath "$env:WINDIR\explorer.exe" -ArgumentList "`"$publicLnk`""
        Write-Host "itch opened (not elevated)." -ForegroundColor Green
    }
}

Write-Host ""
foreach ($n in $notes) { Write-Host "NOTE: $n" -ForegroundColor Yellow }
try { Stop-Transcript | Out-Null } catch { }
if ($failures.Count -gt 0) {
    Write-Host "itch setup finished with failures: $($failures -join ', ')" -ForegroundColor Red
    exit 1
}
Write-Host "itch setup complete!" -ForegroundColor Green
exit 0
