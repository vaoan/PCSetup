@echo off
:: Auto-elevate to Administrator
net session >nul 2>&1
if %errorlevel% neq 0 (
    powershell -Command "Start-Process '%~f0' -Verb RunAs"
    exit /b
)

setlocal
:: Windows PowerShell must not inherit PowerShell 7's PSModulePath (see CLAUDE.md, Script
:: Conventions): the helper calls below use Invoke-WebRequest / Get-ItemProperty.
set "PSModulePath="

:: Installers here may ask questions (that is why they are not in the numbered run), but every item
:: is still checked -> installed -> RE-CHECKED, and anything not installed at the end is listed and
:: makes the script exit 1.
set "FAILURES="

echo === ASUS DriverHub + HYTE Nexus + Mudfish + IceDrive Setup ===
:: Driver Booster is not installed by anything any more (2026-12-01); uninstall\driver-booster.bat removes it.

echo.
echo === ASUS DriverHub ===
call :install_asus

echo.
echo === HYTE Nexus ===
call :install_nexus

echo.
echo === Mudfish Cloud VPN ===
call :install_mudfish

echo.
echo === IceDrive ===
call :install_icedrive

echo.
if defined FAILURES (
    echo === Setup finished with failures:%FAILURES% ===
    endlocal & exit /b 1
)
echo === Setup Complete: ASUS DriverHub, HYTE Nexus, Mudfish and IceDrive are installed ===
endlocal & exit /b 0

:: ---------------------------------------------------------------------------------------------
:: ASUS DriverHub has no universal installer: it is installed from the copy ASUS ships with the
:: motherboard (AsusDriverHubInstaller) or from ASUS's page. Opening the page is not installing it,
:: so without the local installer it is a failure that says where to get it.
:install_asus
set "ASUS_DRIVERHUB_EXE=%ProgramFiles%\ASUS\AsusDriverHub\ASUS DriverHub.exe"
set "ASUS_DRIVERHUB_INSTALLER=%ProgramFiles%\ASUS\AsusDriverHubInstaller\ASUS-DriverHub-Installer.exe"
if exist "%ASUS_DRIVERHUB_EXE%" (
    echo ASUS DriverHub already installed.
    goto :eof
)
if not exist "%ASUS_DRIVERHUB_INSTALLER%" (
    echo ERROR: ASUS DriverHub is not installed and there is no local installer. Opening ASUS's guidance -
    echo        install it from there, then re-run this script.
    start "" "https://www.asus.com/global/support/faq/1053934/"
    set "FAILURES=%FAILURES% ASUS-DriverHub;"
    goto :eof
)
echo Launching the local ASUS DriverHub installer...
start /wait "" "%ASUS_DRIVERHUB_INSTALLER%"
set "ASUS_RC=%errorlevel%"
if exist "%ASUS_DRIVERHUB_EXE%" (
    echo ASUS DriverHub installed.
    goto :eof
)
echo ERROR: ASUS DriverHub is still not installed ^(installer exit %ASUS_RC%^).
set "FAILURES=%FAILURES% ASUS-DriverHub;"
goto :eof

:: ---------------------------------------------------------------------------------------------
:: HYTE Nexus from HYTE's official link. Recognised by its uninstall entry (HKLM or HKCU).
:install_nexus
call :find_nexus
if "%NEXUS_FOUND%"=="1" (
    echo HYTE Nexus already installed.
    goto :eof
)
set "NEXUS_URL=https://hyte.co/nexus-download"
set "NEXUS_INSTALLER=%TEMP%\HYTE-Nexus-Setup.exe"
if exist "%NEXUS_INSTALLER%" del /f /q "%NEXUS_INSTALLER%" >nul 2>&1
echo Downloading the HYTE Nexus installer from the official HYTE link...
curl.exe -L --fail --retry 3 --progress-bar -o "%NEXUS_INSTALLER%" "%NEXUS_URL%"
:: A transfer cut half way leaves a partial file: never run that.
if errorlevel 1 del /f /q "%NEXUS_INSTALLER%" >nul 2>&1
if not exist "%NEXUS_INSTALLER%" (
    echo ERROR: Failed to download the HYTE Nexus installer.
    set "FAILURES=%FAILURES% HYTE-Nexus;"
    goto :eof
)
echo Launching the HYTE Nexus installer - follow its prompts.
start /wait "" "%NEXUS_INSTALLER%"
set "NEXUS_RC=%errorlevel%"
del /f /q "%NEXUS_INSTALLER%" >nul 2>&1
call :find_nexus
if "%NEXUS_FOUND%"=="1" (
    echo HYTE Nexus installed.
    goto :eof
)
echo ERROR: HYTE Nexus is still not installed ^(installer exit %NEXUS_RC%^).
set "FAILURES=%FAILURES% HYTE-Nexus;"
goto :eof

:find_nexus
set "NEXUS_FOUND=0"
powershell -NoProfile -ExecutionPolicy Bypass -Command "$k = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'; if (@(Get-ItemProperty -Path $k -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -like '*HYTE*Nexus*' -or ($_.DisplayName -like '*Nexus*' -and $_.Publisher -like '*HYTE*') }).Count -gt 0) { exit 0 } else { exit 1 }" >nul 2>&1
if %errorlevel% equ 0 set "NEXUS_FOUND=1"
goto :eof

:: ---------------------------------------------------------------------------------------------
:: Moved here from 2-setup-windows.bat: the installer stops on a driver-installation question
:: that no silent switch answers, so it cannot be part of the unattended run. The download link
:: is resolved from mudfish.net/download (the filename carries the version), then the installer
:: runs interactively - answer its prompt and it finishes on its own.
:: A subroutine, not a parenthesised block: inside ( ) every %VAR% expands when the block is
:: parsed, so the URL, the installer path and %errorlevel% set in it would all read empty.
:install_mudfish
call :find_mudfish
if defined MUDFISH_EXE (
    echo Mudfish already installed at "%MUDFISH_EXE%".
    goto :eof
)
set "MUDFISH_INSTALLER=%TEMP%\MudfishSetup.exe"
if exist "%MUDFISH_INSTALLER%" del /f /q "%MUDFISH_INSTALLER%" >nul 2>&1
set "MUDFISH_URL="
echo Resolving the Mudfish download link...
for /f "usebackq delims=" %%u in (`powershell -NoProfile -ExecutionPolicy Bypass -Command "$p = (Invoke-WebRequest -Uri 'https://mudfish.net/download' -UseBasicParsing).Content; $m = [regex]::Match($p, '/download\?filename=mudfish-[0-9.]+-x86_64-win2k-setup\.exe'); if ($m.Success) { 'https://mudfish.net/releases/' + ($m.Value -replace '.*filename=', '') }"`) do set "MUDFISH_URL=%%u"
if not defined MUDFISH_URL (
    echo ERROR: Mudfish Windows installer link not found on mudfish.net/download.
    set "FAILURES=%FAILURES% Mudfish;"
    goto :eof
)
echo Downloading %MUDFISH_URL%
curl.exe -L --fail --retry 3 --progress-bar -o "%MUDFISH_INSTALLER%" "%MUDFISH_URL%"
:: A transfer cut half way leaves a partial file: never run that.
if errorlevel 1 del /f /q "%MUDFISH_INSTALLER%" >nul 2>&1
if not exist "%MUDFISH_INSTALLER%" (
    echo ERROR: Mudfish download failed.
    set "FAILURES=%FAILURES% Mudfish;"
    goto :eof
)
echo Launching the Mudfish installer - it asks about its network driver; answer it and it completes on its own.
start /wait "" "%MUDFISH_INSTALLER%"
set "MUDFISH_RC=%errorlevel%"
del /f /q "%MUDFISH_INSTALLER%" >nul 2>&1
call :find_mudfish
if defined MUDFISH_EXE (
    echo Mudfish installed at "%MUDFISH_EXE%".
    goto :eof
)
echo ERROR: Mudfish is still not installed ^(installer exit %MUDFISH_RC%^).
set "FAILURES=%FAILURES% Mudfish;"
goto :eof

:find_mudfish
set "MUDFISH_EXE="
if exist "%ProgramFiles(x86)%\Mudfish Cloud VPN\mudfish.exe" set "MUDFISH_EXE=%ProgramFiles(x86)%\Mudfish Cloud VPN\mudfish.exe"
if exist "%ProgramFiles%\Mudfish Cloud VPN\mudfish.exe" set "MUDFISH_EXE=%ProgramFiles%\Mudfish Cloud VPN\mudfish.exe"
if exist "%LOCALAPPDATA%\Mudfish Cloud VPN\mudfish.exe" set "MUDFISH_EXE=%LOCALAPPDATA%\Mudfish Cloud VPN\mudfish.exe"
goto :eof

:: ---------------------------------------------------------------------------------------------
:: IceDrive belongs to 2-setup-windows.bat. This is only for the one case script 2 cannot handle:
:: a Dokan driver already present, where the IceDrive installer stops on a "Confirm File Replace"
:: dialog for dokan2.sys even with /S. Runs interactively. Without Dokan, script 2 installs it.
:install_icedrive
call :find_icedrive
if defined ICEDRIVE_EXE (
    echo IceDrive already installed at "%ICEDRIVE_EXE%".
    goto :eof
)
set "DOKAN_PRESENT="
if exist "%SystemRoot%\System32\dokan2.dll" set "DOKAN_PRESENT=1"
if exist "%SystemRoot%\SysWOW64\dokan2.dll" set "DOKAN_PRESENT=1"
if exist "%ProgramFiles%\Dokan" set "DOKAN_PRESENT=1"
if not defined DOKAN_PRESENT (
    echo ERROR: IceDrive is not installed. With no Dokan driver present it is installed unattended by
    echo        2-setup-windows.bat - run that script.
    set "FAILURES=%FAILURES% IceDrive-run-2-setup-windows;"
    goto :eof
)
set "ICEDRIVE_INSTALLER=%TEMP%\IcedriveSetup.exe"
if exist "%ICEDRIVE_INSTALLER%" del /f /q "%ICEDRIVE_INSTALLER%" >nul 2>&1
set "ICEDRIVE_URL="
echo Resolving the IceDrive download link...
for /f "usebackq delims=" %%u in (`powershell -NoProfile -ExecutionPolicy Bypass -Command "$p = (Invoke-WebRequest -Uri 'https://icedrive.net/apps/desktop-laptop' -UseBasicParsing -UserAgent 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)').Content; $m = [regex]::Match($p, 'https://cdn\.icedrive\.net/static/apps/win/IcedriveSetup-v[0-9.]+\.exe'); if ($m.Success) { $m.Value } else { $r = [regex]::Match($p, 'value=.(win/IcedriveSetup-v[0-9.]+\.exe)'); if ($r.Success) { 'https://cdn.icedrive.net/static/apps/' + $r.Groups[1].Value } }"`) do set "ICEDRIVE_URL=%%u"
if not defined ICEDRIVE_URL set "ICEDRIVE_URL=https://cdn.icedrive.net/static/apps/win/IcedriveSetup-v3.62.exe"
echo Downloading %ICEDRIVE_URL%
curl.exe -L --fail --retry 3 --progress-bar -A "Mozilla/5.0 (Windows NT 10.0; Win64; x64)" -e "https://icedrive.net/apps/desktop-laptop" -o "%ICEDRIVE_INSTALLER%" "%ICEDRIVE_URL%"
if errorlevel 1 del /f /q "%ICEDRIVE_INSTALLER%" >nul 2>&1
if not exist "%ICEDRIVE_INSTALLER%" (
    echo ERROR: IceDrive download failed.
    set "FAILURES=%FAILURES% IceDrive;"
    goto :eof
)
:: It runs elevated, so only IceDrive's own signed installer runs (same check as 2-setup-windows.bat):
:: a captive-portal page, a truncated file or anything else served from that URL is refused.
powershell -NoProfile -ExecutionPolicy Bypass -Command "$s = Get-AuthenticodeSignature -LiteralPath $env:ICEDRIVE_INSTALLER; if ($s.Status -eq 'Valid' -and $s.SignerCertificate.Subject -match 'O=Ice Privacy LTD') { exit 0 } else { Write-Host ('IceDrive installer rejected: signature ' + $s.Status + ', signer ' + $s.SignerCertificate.Subject); exit 1 }"
if errorlevel 1 (
    del /f /q "%ICEDRIVE_INSTALLER%" >nul 2>&1
    echo ERROR: IceDrive installer is not signed by Ice Privacy LTD - not running it.
    set "FAILURES=%FAILURES% IceDrive;"
    goto :eof
)
echo Launching the IceDrive installer - answer its Dokan driver question and it completes on its own.
start /wait "" "%ICEDRIVE_INSTALLER%"
set "ICEDRIVE_RC=%errorlevel%"
del /f /q "%ICEDRIVE_INSTALLER%" >nul 2>&1
call :find_icedrive
if defined ICEDRIVE_EXE (
    echo IceDrive installed at "%ICEDRIVE_EXE%".
    goto :eof
)
echo ERROR: IceDrive is still not installed ^(installer exit %ICEDRIVE_RC%^).
set "FAILURES=%FAILURES% IceDrive;"
goto :eof

:find_icedrive
set "ICEDRIVE_EXE="
if exist "%ProgramFiles%\Icedrive\Icedrive.exe" set "ICEDRIVE_EXE=%ProgramFiles%\Icedrive\Icedrive.exe"
if exist "%ProgramFiles(x86)%\Icedrive\Icedrive.exe" set "ICEDRIVE_EXE=%ProgramFiles(x86)%\Icedrive\Icedrive.exe"
if exist "%LOCALAPPDATA%\Programs\Icedrive\Icedrive.exe" set "ICEDRIVE_EXE=%LOCALAPPDATA%\Programs\Icedrive\Icedrive.exe"
goto :eof
