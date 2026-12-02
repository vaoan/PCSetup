@echo off
:: Auto-elevate to Administrator
net session >nul 2>&1
if %errorlevel% neq 0 (
    powershell -Command "Start-Process '%~f0' -Verb RunAs"
    exit /b
)

:: Windows PowerShell must not inherit a PS7 PSModulePath (see start-console.bat).
setlocal
set "PSModulePath="
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0uninstall-console.ps1"
set "RC=%errorlevel%"
endlocal & exit /b %RC%
