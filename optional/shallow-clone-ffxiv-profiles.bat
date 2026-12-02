@echo off
:: Auto-elevate to Administrator - only when NOT already elevated (same token check as the numbered scripts)
powershell -NoProfile -ExecutionPolicy Bypass -Command "$p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent()); if ($p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { exit 0 } else { exit 1 }" >nul 2>&1
if %errorlevel% neq 0 (
    powershell -NoProfile -Command "Start-Process '%~f0' -Verb RunAs"
    exit /b
)
:: shallow-clone-ffxiv-profiles.bat - kept only so the old name still works.
:: It used to EMPTY Documents\Juegos\FFXIV\Profiles (it deleted everything in it, with no backup) and
:: then clone vaoan/Profiles into it, so a failed clone (no network, no access) left the profiles
:: folder empty. It now restores just that repo through restore-ffxiv-profiles.bat, which never
:: deletes: an existing clone is fast-forwarded, a missing or empty folder is cloned, and a foreign
:: non-empty folder is moved aside to <dest>.before-restore-<stamp> first.
setlocal
set "PSModulePath="
call "%~dp0restore-ffxiv-profiles.bat" -Only Profiles
set "RC=%errorlevel%"
endlocal & exit /b %RC%
