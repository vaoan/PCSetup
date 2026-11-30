@echo off
:: Auto-elevate to Administrator - only when NOT already elevated (the same token check as the numbered
:: scripts; `net session` also fails when the Server service is off and then asked for admin again).
:: Arguments are forwarded so an elevated copy runs the same command.
powershell -NoProfile -ExecutionPolicy Bypass -Command "$p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent()); if ($p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { exit 0 } else { exit 1 }" >nul 2>&1
if %errorlevel% neq 0 (
    rem -ArgumentList '' is rejected ("argument is null or empty"), so forward only when there is one.
    if "%~1"=="" (
        powershell -NoProfile -Command "Start-Process '%~f0' -Verb RunAs"
    ) else (
        powershell -NoProfile -Command "Start-Process '%~f0' -ArgumentList '%*' -Verb RunAs"
    )
    exit /b
)

:: repair-discord.bat
:: Double-click when Discord opens and closes itself, or dies at first launch with
:: "A fatal Javascript error occured". Removes the stale pinned-update keys from settings.json,
:: reinstalls (normal mode) when the updater database is unregistered, then launches Discord and
:: watches it for 30 s. Arguments are passed through: -Channel canary, -Reinstall, -NoLaunch.
:: All logic lives in sources\repair-discord.ps1 (shared with 2-setup-windows.bat, which installs
:: Discord and Canary through it).

setlocal
set "PSModulePath="
title Repair Discord
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0..\sources\repair-discord.ps1" %*
endlocal
exit /b %errorlevel%
