@echo off
:: Auto-elevate to Administrator - only when NOT already elevated (same check as repair-discord.bat).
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

:: repair-discord-canary.bat
:: Double-click when Discord Canary opens and closes itself, or dies at first launch with
:: "A fatal Javascript error occured". Same repair as repair-discord.bat, pinned to the Canary
:: channel (%APPDATA%\discordcanary, %LOCALAPPDATA%\DiscordCanary), so a double-click is enough.
:: Extra arguments are passed through: -Reinstall, -NoLaunch.
:: All logic lives in sources\repair-discord.ps1.

setlocal
set "PSModulePath="
title Repair Discord Canary
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0..\sources\repair-discord.ps1" -Channel canary %*
endlocal
exit /b %errorlevel%
