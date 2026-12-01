@echo off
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

:: install-league-of-legends.bat
:: Installs League of Legends for every Windows account on this PC from Riot's current installer,
:: then opens Riot Client (not elevated) for the sign-in that starts the game download.
:: Unattended; the window closes by itself. Arguments are passed through to the .ps1:
::   -Region LA1, NA, EUW, ...  (default LA1)   -NoLaunch
:: All logic lives in install-league-of-legends.ps1 next to this file.

setlocal
:: Windows PowerShell must not inherit PowerShell 7's PSModulePath (see CLAUDE.md, convention 1).
set "PSModulePath="
title Install League of Legends
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0install-league-of-legends.ps1" %*
set "RC=%errorlevel%"
endlocal & exit /b %RC%
