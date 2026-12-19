@echo off
:: install-league-of-legends.bat
:: Installs League of Legends for every Windows account on this PC from Riot's current installer,
:: then opens Riot Client (not elevated) for the sign-in that starts the game download.
:: Unattended; the window closes by itself. Arguments:
::   -Region LA1, NA, EUW, ...  (default LA1)   -NoLaunch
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
title Install League of Legends
set "PCSETUP_SELF=%~f0"
set "PCSETUP_INSTALLER_DIR=%~dp0"
set "PCSETUP_PS1=%TEMP%\pcsetup-install-league-of-legends.ps1"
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
# install-league-of-legends.ps1
# Installs League of Legends (Riot Client + the League product) for EVERY Windows account on this
# PC, from Riot's own "current" installer, so it is always the newest build. Launched by
# install-league-of-legends.bat; runs unattended and closes when done.
#
# Why not winget: the RiotGames.LeagueOfLegends.* manifests point at Riot's "current" URL but pin
# an InstallerSha256, so the hash goes stale every time Riot republishes the bootstrapper. The same
# URL is fetched here and checked by its Authenticode signature (Riot Games, Inc.) instead. The
# switches are the ones winget's manifest documents: --skip-to-install (no clicks),
# --disable-auto-launch, --log-root.
#
# What "unattended" can and cannot cover (measured 2026-11-30, installer 73 MB, Riot Client
# release DF34710309BE0062): the installer lays down Riot Client, registers League
# (%ProgramData%\Riot Games\Metadata\league_of_legends.live) and writes the all-users shortcuts
# (Public Desktop + all-users Start menu\Riot Games) in ~35 s, then opens Riot Client on its
# LOGIN screen. The game files (~20 GB) only download after someone signs in - no switch skips
# that. So this script installs everything up to the login, closes the elevated Riot Client the
# installer opened, and reopens it UNELEVATED (through explorer.exe) so the sign-in and the game
# download run as the normal user, like a game should.
#
# --install-path is deliberately NOT passed: Riot treats it as the folder for BOTH Riot Client and
# League, so --install-path="C:\Riot Games\League of Legends" produced
# C:\Riot Games\League of Legends\Riot Client and ...\League of Legends\League of Legends. Without
# it Riot uses its standard layout, C:\Riot Games\Riot Client + C:\Riot Games\League of Legends.
#
# All accounts: C:\Riot Games and %ProgramData%\Riot Games are machine-wide; BUILTIN\Users get
# Modify on both so any account can patch the game unelevated; Riot's own shortcuts already go to
# the all-users locations and are verified here. (Its uninstall entry lands in HKCU of the account
# that installed, so only that account lists it under Apps - the game itself works for everyone.)
#
# Check -> act -> verify -> record. Exit 0 = Riot Client + League installed and verified.
#
# Parameters:
#   -Region    LoL server the installer is branded for (default LA1 = Latin America North). It only
#              picks the default region and language; the account decides where you play.
#   -NoLaunch  do not reopen Riot Client at the end

param(
    [ValidateSet('NA', 'EUW', 'EUNE', 'LA1', 'LA2', 'BR', 'OC1', 'TR', 'RU', 'JP', 'KR', 'SG2', 'TW2', 'VN2', 'PBE')]
    [string]$Region = 'LA1',
    [switch]$NoLaunch
)

# Elevation is the .bat's job (it runs this text from a temporary file).
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host 'Run install-league-of-legends.bat: it elevates to Administrator by itself.' -ForegroundColor Red
    exit 1
}
$installerDir = $env:PCSETUP_INSTALLER_DIR

$ErrorActionPreference = 'Continue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$failures = New-Object System.Collections.ArrayList
$notes = New-Object System.Collections.ArrayList

$logDir = Join-Path $env:LOCALAPPDATA 'PCSetup'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
try { Start-Transcript -Path (Join-Path $logDir 'install-league-of-legends.log') -Append | Out-Null } catch { }

# One-line live status for the installer (shared with the numbered scripts).
. (Join-Path $installerDir '..\..\sources\status-line.ps1')
$null = Disable-ConsoleQuickEdit

try { $host.UI.RawUI.WindowTitle = 'Install League of Legends' } catch { }
Write-Host "Installing League of Legends ($Region) for all users..." -ForegroundColor Cyan
Write-Host ""

$riotData     = Join-Path $env:ProgramData 'Riot Games'
$productYaml  = Join-Path $riotData 'Metadata\league_of_legends.live\league_of_legends.live.product_settings.yaml'
$riotProcs    = @('RiotClientServices', 'Riot Client', 'RiotClientUx', 'RiotClientUxRender', 'RiotClientCrashHandler')
$usersSid     = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-545')   # BUILTIN\Users, any language

# ---------------------------------------------------------------------------------------------
# Detection - paths are read from Riot's own machine-wide records, never assumed.
# ---------------------------------------------------------------------------------------------
function Get-RiotClientExe {
    $json = Join-Path $riotData 'RiotClientInstalls.json'
    if (-not (Test-Path -LiteralPath $json)) { return $null }
    try {
        $cfg = Get-Content -LiteralPath $json -Raw | ConvertFrom-Json
        foreach ($p in @($cfg.rc_live, $cfg.rc_default)) {
            if ($p) { $w = $p -replace '/', '\'; if (Test-Path -LiteralPath $w) { return $w } }
        }
    } catch { }
    return $null
}

function Get-LeagueRoot {
    # product_install_root is the Riot Games folder ("C:/Riot Games"); the game itself goes into
    # "League of Legends" under it (that is also the InstallLocation of its uninstall entry).
    if (-not (Test-Path -LiteralPath $productYaml)) { return $null }
    $line = Get-Content -LiteralPath $productYaml | Where-Object { $_ -match '^\s*product_install_root:' } | Select-Object -First 1
    if (-not $line) { return $null }
    $root = (($line -split ':', 2)[1]).Trim().Trim('"').Trim("'") -replace '/', '\'
    return (Join-Path $root 'League of Legends')
}

function Test-LeagueGameDownloaded {
    $root = Get-LeagueRoot
    return [bool]($root -and (Test-Path -LiteralPath (Join-Path $root 'LeagueClient.exe')))
}

function Test-RiotSigned([string]$path) {
    $sig = Get-AuthenticodeSignature -LiteralPath $path
    return ($sig.Status -eq 'Valid' -and $sig.SignerCertificate -and $sig.SignerCertificate.Subject -match 'Riot Games')
}

# ---------------------------------------------------------------------------------------------
# Install (only when Riot Client or the League registration is missing). An existing install is
# not re-run: Riot Client patches itself and League to the newest version every time it starts,
# which is as current as it gets.
# ---------------------------------------------------------------------------------------------
$ranInstaller = $false
if ((Get-RiotClientExe) -and (Get-LeagueRoot)) {
    Write-Host "Riot Client and League of Legends already installed, skipping the installer." -ForegroundColor Yellow
    Write-Host "  (Riot Client updates itself and League to the latest patch whenever it starts.)" -ForegroundColor DarkGray
}
else {
    $url = "https://lol.secure.dyn.riotcdn.net/channels/public/x/installer/current/live.$($Region.ToLower()).exe"
    if ($Region -eq 'PBE') { $url = 'https://lol.secure.dyn.riotcdn.net/channels/public/x/installer/current/pbe.pbe.exe' }
    $dlDir = Join-Path $env:TEMP ("pcsetup-lol-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dlDir -Force | Out-Null
    $setup = Join-Path $dlDir "Install League of Legends $($Region.ToLower()).exe"

    Write-Host "Downloading the current Riot installer: $url" -ForegroundColor Cyan
    & curl.exe -L --fail --retry 5 --retry-all-errors --retry-delay 3 --progress-bar -o $setup $url
    $ok = ($LASTEXITCODE -eq 0) -and (Test-Path -LiteralPath $setup) -and ((Get-Item -LiteralPath $setup).Length -gt 1MB)
    if (-not $ok) { Write-Host "Installer download FAILED (curl exit $LASTEXITCODE)." -ForegroundColor Red }
    elseif (-not (Test-RiotSigned $setup)) {
        # A captive portal or error page would also "download"; only Riot's signed binary runs.
        Write-Host "Installer signature check FAILED - not running it." -ForegroundColor Red
        $ok = $false
    }
    else { Write-Host ("Installer signed by Riot Games, Inc. ({0:0} MB)." -f ((Get-Item -LiteralPath $setup).Length / 1MB)) -ForegroundColor Green }

    if ($ok) {
        $riotLog = Join-Path $logDir 'riot-installer'
        New-Item -ItemType Directory -Path $riotLog -Force | Out-Null
        $res = Invoke-CommandWithStatus -Label 'Installing Riot Client + League of Legends' -FilePath $setup `
            -ArgumentList '--skip-to-install', '--disable-auto-launch', "--log-root=`"$riotLog`"" -WatchProcess $riotProcs
        Write-Host ("Riot installer exited with code {0} after {1:0}s." -f $res.ExitCode, $res.Elapsed.TotalSeconds) -ForegroundColor DarkGray
        $ranInstaller = $true
    }
    Remove-Item -LiteralPath $dlDir -Recurse -Force -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------------------------
# Verify. The installer can hand over to Riot Client before the records are written, so poll.
# ---------------------------------------------------------------------------------------------
$deadline = (Get-Date).AddSeconds(90)
while (-not ((Get-RiotClientExe) -and (Get-LeagueRoot)) -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 3 }

$rc = Get-RiotClientExe
$leagueRoot = Get-LeagueRoot
if ($rc -and (Test-RiotSigned $rc)) { Write-Host "Riot Client: $rc" -ForegroundColor Green }
else { Write-Host "Riot Client FAILED to install (Riot logs: $logDir\riot-installer)." -ForegroundColor Red; $null = $failures.Add('Riot Client') }
if ($leagueRoot) { Write-Host "League of Legends registered at $leagueRoot" -ForegroundColor Green }
else { Write-Host "League of Legends FAILED to register with Riot Client." -ForegroundColor Red; $null = $failures.Add('League of Legends') }

# ---------------------------------------------------------------------------------------------
# All users: write access to the game and Riot Client data, so another account can sign in and
# patch unelevated. Check -> act -> verify on each folder.
# ---------------------------------------------------------------------------------------------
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

if ($rc) {
    $riotRoot = Split-Path -Parent (Split-Path -Parent $rc)   # ...\Riot Games\Riot Client\X.exe -> ...\Riot Games
    foreach ($dir in @($riotRoot, $riotData, $leagueRoot) | Select-Object -Unique) {
        if (-not $dir) { continue }
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        if (Test-UsersCanModify $dir) { Write-Host "All users can already update $dir" -ForegroundColor Yellow; continue }
        & icacls.exe $dir /grant '*S-1-5-32-545:(OI)(CI)M' /T /C /Q | Out-Null
        if (Test-UsersCanModify $dir) { Write-Host "Granted all users write access to $dir" -ForegroundColor Green }
        else { Write-Host "Could not grant all users write access to $dir" -ForegroundColor Red; $null = $failures.Add("Users access to $dir") }
    }
}

# ---------------------------------------------------------------------------------------------
# All-users shortcuts. Riot writes them itself; recreate only one that is missing.
# ---------------------------------------------------------------------------------------------
if ($rc) {
    $shell = New-Object -ComObject WScript.Shell
    $icon = Join-Path $riotData 'Metadata\league_of_legends.live\league_of_legends.live.ico'
    $targets = @(
        (Join-Path ([Environment]::GetFolderPath('CommonPrograms')) 'Riot Games\League of Legends.lnk'),
        (Join-Path ([Environment]::GetFolderPath('CommonDesktopDirectory')) 'League of Legends.lnk')
    )
    foreach ($lnkPath in $targets) {
        if (-not (Test-Path -LiteralPath $lnkPath)) {
            New-Item -ItemType Directory -Path (Split-Path -Parent $lnkPath) -Force | Out-Null
            $lnk = $shell.CreateShortcut($lnkPath)
            $lnk.TargetPath = $rc
            $lnk.Arguments = '--launch-product=league_of_legends --launch-patchline=live'
            $lnk.WorkingDirectory = Split-Path -Parent $rc
            if (Test-Path -LiteralPath $icon) { $lnk.IconLocation = "$icon,0" }
            $lnk.Save()
        }
        if ((Test-Path -LiteralPath $lnkPath) -and ($shell.CreateShortcut($lnkPath).TargetPath -eq $rc)) { Write-Host "Shortcut (all users): $lnkPath" -ForegroundColor Green }
        else { Write-Host "Shortcut FAILED: $lnkPath" -ForegroundColor Red; $null = $failures.Add("Shortcut $lnkPath") }
    }
}

# ---------------------------------------------------------------------------------------------
# Hand over to the user. The installer leaves Riot Client open on its login screen ELEVATED (it
# inherited this script's token); a game started from there would run as administrator too. Close
# it and reopen it through explorer.exe, which starts it at the desktop's normal integrity level.
# ---------------------------------------------------------------------------------------------
if ($rc -and $leagueRoot) {
    # Only the instance this run started is closed; a Riot Client that was already open (maybe
    # mid-match) is left alone and not launched a second time.
    $alreadyOpen = $false
    if ($ranInstaller) {
        Get-Process -Name $riotProcs -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
    }
    else { $alreadyOpen = [bool](Get-Process -Name 'RiotClientServices' -ErrorAction SilentlyContinue) }
    if (-not $NoLaunch -and -not $alreadyOpen) {
        $launch = Join-Path ([Environment]::GetFolderPath('CommonDesktopDirectory')) 'League of Legends.lnk'
        Start-Process -FilePath "$env:WINDIR\explorer.exe" -ArgumentList "`"$launch`""
        Write-Host "Riot Client opened (not elevated)." -ForegroundColor Green
    }
    if (Test-LeagueGameDownloaded) {
        $null = $notes.Add('The game is downloaded; Riot Client brings it to the latest patch when it starts.')
    }
    else {
        $null = $notes.Add('Sign in to Riot Client: the game files (~20 GB) download after the first sign-in. Riot does not allow that step without an account.')
    }
    if (-not (Get-Service -Name vgc -ErrorAction SilentlyContinue)) {
        $null = $notes.Add('Riot Vanguard (anti-cheat, required) is installed by Riot Client with the game and asks for a reboot before the first match.')
    }
}

Write-Host ""
foreach ($n in $notes) { Write-Host "NOTE: $n" -ForegroundColor Yellow }
try { Stop-Transcript | Out-Null } catch { }
if ($failures.Count -gt 0) {
    Write-Host "League of Legends setup finished with failures: $($failures -join ', ')" -ForegroundColor Red
    exit 1
}
Write-Host "League of Legends setup complete!" -ForegroundColor Green
exit 0
