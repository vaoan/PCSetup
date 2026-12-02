@echo off
:: Auto-elevate to Administrator - only when NOT already elevated (same token check as the numbered scripts)
powershell -NoProfile -ExecutionPolicy Bypass -Command "$p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent()); if ($p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { exit 0 } else { exit 1 }" >nul 2>&1
if %errorlevel% neq 0 (
    rem Forward the arguments, e.g. -Only plugins: without them the elevated copy restored everything.
    rem -ArgumentList '' is rejected ("argument is null or empty"), so forward only when there is one.
    if "%~1"=="" (
        powershell -NoProfile -Command "Start-Process '%~f0' -Verb RunAs"
    ) else (
        powershell -NoProfile -Command "Start-Process '%~f0' -ArgumentList '%*' -Verb RunAs"
    )
    exit /b
)
:: Restores the FFXIV profiles (Profiles, XIVLauncher, XIVProfiles, FFXIVConfig, MINION, the plugin
:: repos and Me's Dalamud plugins) from the private GitHub backups, using GH_TOKEN from secrets.txt.
:: See sources\restore-ffxiv-profiles.ps1. Unattended, never deletes: an existing clone is
:: fast-forwarded, a foreign non-empty folder is moved aside first.
:: Optional, NOT part of run-all.bat since 2026-11-30: it is this owner's FFXIV setup, not something
:: every PC needs. Run it after the setup (script 5 must have put Documents in place first).
setlocal
set "PSModulePath="
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0..\sources\restore-ffxiv-profiles.ps1" %*
endlocal & exit /b %errorlevel%
