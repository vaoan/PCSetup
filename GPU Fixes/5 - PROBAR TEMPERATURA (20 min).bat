@echo off
setlocal
:: Windows PowerShell must not inherit PowerShell 7's PSModulePath (WezTerm's default shell):
:: it would then fail to load Microsoft.PowerShell.Utility/Management, Start-Process included,
:: so this comes before the elevation below.
set "PSModulePath="
:: Auto-elevate to Administrator
net session >nul 2>&1
if %errorlevel% neq 0 (
    powershell -NoProfile -Command "Start-Process '%~f0' -Verb RunAs"
    exit /b
)
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Probar_Ajustes.ps1" -Minutos 20
exit /b %errorlevel%
