@echo off
:: Auto-elevate to Administrator
net session >nul 2>&1
if %errorlevel% neq 0 (
    powershell -Command "Start-Process '%~f0' -Verb RunAs"
    exit /b
)

:: download-video.bat
:: Double-click with a Twitch VOD, YouTube video, Instagram reel/post, X (Twitter) post or TikTok
:: link in the clipboard. Detects the site, installs the tools that site needs for every account
:: (winget --scope machine / scoop install -g; winget and Scoop come from 0-init-prereqs.bat),
:: downloads into Videos (Pictures for Instagram photo posts) and shows progress in this window.
:: All logic lives in download-video.ps1 next to this file.

setlocal
set "PSModulePath="
title Download Video
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0download-video.ps1"
set "RC=%errorlevel%"
endlocal & exit /b %RC%
