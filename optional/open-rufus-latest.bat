@echo off
:: Auto-elevate to Administrator
net session >nul 2>&1
if %errorlevel% neq 0 (
    powershell -NoProfile -Command "Start-Process '%~f0' -Verb RunAs"
    exit /b
)

:: Opens the Rufus that 2-setup-windows.bat installs for every account (winget Rufus.Rufus,
:: machine scope; updated by update-all.bat). It no longer downloads and keeps its own copy in
:: %LOCALAPPDATA%\PCSetupCache\Rufus - that copy is removed on the first run. If Rufus is not
:: installed it says so and points to script 2.
setlocal
set "PSModulePath="
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0..\sources\rufus.ps1" -Open
set "RUFUS_EXIT=%errorlevel%"
endlocal & exit /b %RUFUS_EXIT%
