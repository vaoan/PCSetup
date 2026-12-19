@echo off
:: install-silver-palace.bat
:: Installs the Silver Palace PC launcher (Elementa) from the official, signature-checked installer.
:: NOT unattended: the installer has no silent mode, so a person accepts the terms and presses
:: Quick Install in its window; everything else runs alone and the window closes by itself.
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
title Install Silver Palace
set "PCSETUP_SELF=%~f0"
set "PCSETUP_INSTALLER_DIR=%~dp0"
set "PCSETUP_PS1=%TEMP%\pcsetup-install-silver-palace.ps1"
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
# install-silver-palace.ps1
# Installs the Silver Palace PC launcher (Elementa) from the official installer, at the newest
# version. The PowerShell half of install-silver-palace.bat.
#
# Source: the URL behind "Official PC Download" on silverpalace.elementagames.com
# (hestore.elementagames.com/api/he/download?appId=sdk_launchen_prod... -> SilverPalace_<ver>.exe),
# so it is always the current build; checked by its Authenticode signature (ELEMENTA GAMES PTE.
# LTD.) before it runs. There is no winget package and no Steam release.
#
# NOT unattended, and it cannot be made so (measured 2026-12-13, installer 1.2.8.2345):
#   - The installer is Elementa's own Qt program with no silent switch (its strings hold no
#     command-line option; /S and friends are ignored). A person ticks the Terms of Service box
#     and presses "Quick Install" (or "Custom Install" to choose the folder). Accepting the terms
#     is theirs to do, so nothing here clicks for them.
#   - The game itself (tens of GB) downloads inside the launcher afterwards, after a sign-in.
#   This script does everything around that: download, signature check, start the installer,
#   wait for it, verify what it registered, and the all-users Start menu shortcut.
#
# What the installer does (same run): Quick Install picks the drive itself (D:\ here, not
# Program Files) and installs into <drive>:\SilverPalaceLauncherGlobal:
#   Launcher.exe                      the stable entry point every shortcut targets (asInvoker)
#   <version>\SilverPalaceLauncherGlobal.exe   the real launcher; its manifest is
#                                     requireAdministrator, so it ALWAYS runs elevated and asks
#                                     for UAC on every start. That is Elementa's design, so this
#                                     script does not reopen it "unelevated" as the itch and
#                                     Riot installers here do, and does not open it at all:
#                                     "Finish and Open" in the installer is the person's choice.
#   Uninstaller.exe
# It registers HKLM\...\Uninstall\SilverPalaceLauncherGlobal (DisplayName "Silver Palace",
# publisher Happyelements), gives Everyone full control of the folder (so any account can let it
# update), and writes a Public Desktop shortcut, but its Start menu folder is for this account
# only. The launcher updates itself into a new <version> folder, so nothing may point there.
#
# Check -> act -> verify -> record. Exit 0 = the launcher is installed and registered.

# Elevation is the .bat's job (it runs this text from a temporary file).
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host 'Run install-silver-palace.bat: it elevates to Administrator by itself.' -ForegroundColor Red
    exit 1
}
$installerDir = $env:PCSETUP_INSTALLER_DIR

$ErrorActionPreference = 'Continue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$failures = New-Object System.Collections.ArrayList
$notes = New-Object System.Collections.ArrayList

$logDir = Join-Path $env:LOCALAPPDATA 'PCSetup'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
try { Start-Transcript -Path (Join-Path $logDir 'install-silver-palace.log') -Append | Out-Null } catch { }

# Shared console helpers (QuickEdit off, so a click in this window cannot freeze it).
. (Join-Path $installerDir '..\..\sources\status-line.ps1')
$null = Disable-ConsoleQuickEdit

try { $host.UI.RawUI.WindowTitle = 'Install Silver Palace' } catch { }
Write-Host "Installing the Silver Palace launcher..." -ForegroundColor Cyan
Write-Host ""

$downloadUrl  = 'https://hestore.elementagames.com/api/he/download?appId=sdk_launchen_prod&source=KHNpZ21vYnx8KQ&platform=global_prod'
$launcherName = 'Launcher.exe'                    # the stable stub in the install folder
$launcherArgs = '--from-startmenu'                # what the installer's own Start shortcut passes
$waitMinutes  = 30

# ---------------------------------------------------------------------------------------------
# Detection: the installer's own uninstall entry (either hive, either registry view) and the
# launcher exe in the folder that entry names.
# ---------------------------------------------------------------------------------------------
function Get-SilverPalaceInstall {
    $uninstall = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
    foreach ($hive in @([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryHive]::CurrentUser)) {
        foreach ($view in @([Microsoft.Win32.RegistryView]::Registry64, [Microsoft.Win32.RegistryView]::Registry32)) {
            $base = $null; $root = $null
            try {
                $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey($hive, $view)
                $root = $base.OpenSubKey($uninstall)
                if (-not $root) { continue }
                foreach ($name in $root.GetSubKeyNames()) {
                    $key = $root.OpenSubKey($name)
                    if (-not $key) { continue }
                    try {
                        $display = [string]$key.GetValue('DisplayName')
                        if ($name -notmatch 'Silver\s?Palace' -and $display -notmatch 'Silver\s?Palace') { continue }
                        $dir = [string]$key.GetValue('InstallLocation')
                        if (-not $dir) { $dir = [string]$key.GetValue('InstallPath') }
                        if (-not $dir) { continue }
                        $dir = $dir.Trim('"').TrimEnd('\')
                        $exe = Join-Path $dir $launcherName
                        if (-not (Test-Path -LiteralPath $exe)) { continue }
                        return [pscustomobject]@{
                            Key     = "$hive\$uninstall\$name"
                            Name    = $display
                            Version = [string]$key.GetValue('DisplayVersion')
                            Dir     = $dir
                            Exe     = $exe
                            AllUsers = ($hive -eq [Microsoft.Win32.RegistryHive]::LocalMachine)
                        }
                    } finally { $key.Close() }
                }
            } catch { }
            finally { if ($root) { $root.Close() }; if ($base) { $base.Close() } }
        }
    }
    return $null
}

function Test-ElementaSigned([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return $false }
    $sig = Get-AuthenticodeSignature -LiteralPath $path
    return ($sig.Status -eq 'Valid' -and $sig.SignerCertificate -and $sig.SignerCertificate.Subject -match 'O=ELEMENTA GAMES PTE\. LTD\.')
}

$ranInstaller = $false
$before = Get-SilverPalaceInstall

# ---------------------------------------------------------------------------------------------
# Install. An existing launcher is left alone: it updates itself (and the game) on every start.
# ---------------------------------------------------------------------------------------------
if ($before) {
    Write-Host "Silver Palace launcher $($before.Version) is already installed in $($before.Dir)." -ForegroundColor Yellow
    Write-Host "  It updates itself and the game when it starts; the installer is not run again." -ForegroundColor DarkGray
}
else {
    $dlDir = Join-Path $env:TEMP ("pcsetup-silver-palace-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dlDir -Force | Out-Null
    $setup = Join-Path $dlDir 'SilverPalace-setup.exe'
    Write-Host "Downloading the current Silver Palace installer (about 235 MB)..." -ForegroundColor Cyan
    & curl.exe -L --fail --retry 5 --retry-all-errors --retry-delay 3 --progress-bar -A 'Mozilla/5.0' -o $setup $downloadUrl
    $ok = ($LASTEXITCODE -eq 0) -and (Test-Path -LiteralPath $setup) -and ((Get-Item -LiteralPath $setup).Length -gt 50MB)
    if (-not $ok) { Write-Host "Installer download FAILED (curl exit $LASTEXITCODE)." -ForegroundColor Red }
    elseif (-not (Test-ElementaSigned $setup)) {
        # A captive portal or error page would also "download"; only Elementa's signed binary runs.
        Write-Host "Installer signature check FAILED - not running it." -ForegroundColor Red
        $ok = $false
    }
    else {
        $ver = (Get-Item -LiteralPath $setup).VersionInfo.ProductVersion
        Write-Host ("Installer $ver signed by ELEMENTA GAMES PTE. LTD. ({0:0} MB)." -f ((Get-Item -LiteralPath $setup).Length / 1MB)) -ForegroundColor Green
    }

    if ($ok) {
        Write-Host ""
        Write-Host "The installer window is opening. It has no silent mode, so in that window:" -ForegroundColor Yellow
        Write-Host "  1. tick the Terms of Service / Privacy Policy box" -ForegroundColor Yellow
        Write-Host "  2. press 'Quick Install' (or 'Custom Install' to choose the folder)" -ForegroundColor Yellow
        Write-Host "  3. press 'Finish and Open' when it is done (the launcher asks for admin rights itself)" -ForegroundColor Yellow
        Write-Host "Waiting up to $waitMinutes minutes for it..." -ForegroundColor DarkGray
        $proc = $null
        try { $proc = Start-Process -FilePath $setup -WorkingDirectory $dlDir -PassThru } catch { Write-Host "Could not start the installer: $($_.Exception.Message)" -ForegroundColor Red }
        if ($proc) {
            $null = $proc.Handle   # or .ExitCode is empty once it has exited
            $ranInstaller = $true
            $started = Get-Date
            if ($proc.WaitForExit($waitMinutes * 60 * 1000)) {
                Write-Host ("The installer exited with code {0} after {1:0}s." -f $proc.ExitCode, ((Get-Date) - $started).TotalSeconds) -ForegroundColor DarkGray
            }
            else {
                Write-Host "The installer is still open after $waitMinutes minutes - going on without it." -ForegroundColor Red
                $null = $notes.Add("The installer window was left open. Finish it, then run this script again to verify.")
            }
        }
    }
    else { $null = $failures.Add('Silver Palace installer download') }
    Remove-Item -LiteralPath $dlDir -Recurse -Force -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------------------------
# Verify what the installer registered.
# ---------------------------------------------------------------------------------------------
$install = Get-SilverPalaceInstall
if ($install -and (Test-ElementaSigned $install.Exe)) {
    Write-Host "Silver Palace launcher $($install.Version): $($install.Dir)" -ForegroundColor Green
    Write-Host "  uninstall entry: $($install.Key)" -ForegroundColor DarkGray
    if (-not $install.AllUsers) { $null = $notes.Add("The launcher registered itself for this account only (its uninstall entry is under HKCU).") }

    # The game is downloaded into the launcher's drive later; say so now if it will not fit.
    try {
        $drive = New-Object IO.DriveInfo ([IO.Path]::GetPathRoot($install.Dir))
        $freeGb = [Math]::Round($drive.AvailableFreeSpace / 1GB)
        if ($freeGb -lt 115) { $null = $notes.Add("$($drive.Name) has $freeGb GB free; Elementa recommends 115 GB for the game. Choose another drive for the game in the launcher if needed.") }
    } catch { }

    # -----------------------------------------------------------------------------------------
    # Start menu shortcut for every account, on the stable Launcher.exe. The installer's own
    # Start shortcut is for this account only; it is removed so this account does not see two
    # (its "Uninstall Silver Palace" shortcut stays).
    # -----------------------------------------------------------------------------------------
    $shell = New-Object -ComObject WScript.Shell
    $commonLnk = Join-Path ([Environment]::GetFolderPath('CommonPrograms')) 'Silver Palace.lnk'
    $lnk = $shell.CreateShortcut($commonLnk)
    if (-not ((Test-Path -LiteralPath $commonLnk) -and $lnk.TargetPath -eq $install.Exe -and $lnk.Arguments -eq $launcherArgs)) {
        $lnk.TargetPath = $install.Exe
        $lnk.Arguments = $launcherArgs
        $lnk.WorkingDirectory = $install.Dir
        $lnk.IconLocation = "$($install.Exe),0"
        $lnk.Description = 'Silver Palace'
        $lnk.Save()
    }
    $check = $shell.CreateShortcut($commonLnk)
    if ((Test-Path -LiteralPath $commonLnk) -and $check.TargetPath -eq $install.Exe -and $check.Arguments -eq $launcherArgs) { Write-Host "Shortcut (all users): $commonLnk" -ForegroundColor Green }
    else { Write-Host "Shortcut FAILED: $commonLnk" -ForegroundColor Red; $null = $failures.Add("Shortcut $commonLnk") }

    $ownLnk = Join-Path ([Environment]::GetFolderPath('Programs')) 'SilverPalaceLauncherGlobal\Silver Palace.lnk'
    if ((Test-Path -LiteralPath $ownLnk) -and (Test-Path -LiteralPath $commonLnk) -and $shell.CreateShortcut($ownLnk).TargetPath -eq $install.Exe) {
        Remove-Item -LiteralPath $ownLnk -Force -ErrorAction SilentlyContinue
        Write-Host "Removed per-user duplicate: $ownLnk" -ForegroundColor DarkGray
    }

    Write-Host "Open 'Silver Palace' from the Start menu and sign in to download the game." -ForegroundColor Cyan
    Write-Host "  The launcher asks for administrator rights on every start; that is its own design." -ForegroundColor DarkGray
}
else {
    if ($install) { Write-Host "$($install.Exe) is NOT signed by ELEMENTA GAMES PTE. LTD." -ForegroundColor Red }
    else { Write-Host "Silver Palace launcher is NOT installed (no uninstall entry with $launcherName)." -ForegroundColor Red }
    if ($ranInstaller) { Write-Host "  Was the installer cancelled? Run this script again to retry." -ForegroundColor Red }
    $null = $failures.Add('Silver Palace launcher')
}

Write-Host ""
foreach ($n in $notes) { Write-Host "NOTE: $n" -ForegroundColor Yellow }
try { Stop-Transcript | Out-Null } catch { }
if ($failures.Count -gt 0) {
    Write-Host "Silver Palace setup finished with failures: $($failures -join ', ')" -ForegroundColor Red
    exit 1
}
Write-Host "Silver Palace setup complete!" -ForegroundColor Green
exit 0
