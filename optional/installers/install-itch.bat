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

:: install-itch.bat
:: Installs the itch.io app once for every Windows account on this PC (%ProgramFiles%\itch), from
:: itch.io's current installer, or updates it to the latest version when it is already there.
:: Unattended; the window closes by itself. Arguments are passed through to the .ps1: -NoLaunch
:: All logic lives in install-itch.ps1 next to this file.

setlocal
:: Windows PowerShell must not inherit PowerShell 7's PSModulePath (see CLAUDE.md, convention 1).
set "PSModulePath="
title Install itch
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0install-itch.ps1" %*
set "RC=%errorlevel%"
endlocal & exit /b %RC%
