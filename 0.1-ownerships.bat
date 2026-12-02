@echo off
if /I "%PCSETUP_CI%"=="1" goto :after_admin_check
:: Auto-elevate to Administrator
powershell -NoProfile -ExecutionPolicy Bypass -Command "$p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent()); if ($p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { exit 0 } else { exit 1 }" >nul 2>&1
if %errorlevel% neq 0 (
    powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process '%~f0' -Verb RunAs"
    exit /b
)
:after_admin_check

:: 0.1-ownerships.bat
:: Takes ownership of every drive except the Windows one, like right-click > Take Ownership on
:: the drive. Shows the drives and a timed checklist (15 s, no key = the default: every fixed
:: NTFS drive except Windows and the drives already done), then starts the work in a separate
:: background process and returns at once, so run-all.bat goes on installing meanwhile.
:: run-all.bat reports the result at the end. All logic lives in sources\ownership-drives.ps1.

setlocal
set "PSModulePath="

set "SCRIPT=%~dp0sources\ownership-drives.ps1"
if not exist "%SCRIPT%" (
    echo ERROR: Missing script: %SCRIPT%
    exit /b 1
)

:: pcsetup-asks-first: run-all.bat calls this once with PCSETUP_ASK_ONLY=1 before any script
:: runs. -Mode Ask then shows only the checklist and writes PCSETUP_OWNERSHIP_DRIVES to
:: %PCSETUP_CHOICES%. The real run finds that variable and starts the worker without asking.
:: Set PCSETUP_OWNERSHIP_DRIVES yourself (D:,E: or NONE) to skip the menu entirely.
if /I "%PCSETUP_ASK_ONLY%"=="1" (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" -Mode Ask -ResultFile "%PCSETUP_CHOICES%"
) else (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" -Mode Menu
)
set "RC=%errorlevel%"
endlocal & exit /b %RC%
