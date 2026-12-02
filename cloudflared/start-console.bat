@echo off
:: Auto-elevate to Administrator
net session >nul 2>&1
if %errorlevel% neq 0 (
    powershell -Command "Start-Process '%~f0' -Verb RunAs"
    exit /b
)

:: Windows PowerShell must not inherit a PS7 PSModulePath (WezTerm's default shell is pwsh): it then
:: refuses the Core-only Microsoft.PowerShell.* modules and cmdlets the script needs vanish.
setlocal
set "PSModulePath="
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0start-console.ps1"
set "RC=%errorlevel%"
endlocal & exit /b %RC%
