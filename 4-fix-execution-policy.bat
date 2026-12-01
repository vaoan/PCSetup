@echo off
if /I "%PCSETUP_GENERATE_ONLY%"=="1" goto :after_admin_check
if /I "%PCSETUP_CI%"=="1" goto :after_admin_check
:: Auto-elevate to Administrator
powershell -NoProfile -ExecutionPolicy Bypass -Command "$p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent()); if ($p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { exit 0 } else { exit 1 }" >nul 2>&1
if %errorlevel% neq 0 (
    powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process '%~f0' -Verb RunAs"
    exit /b
)
:after_admin_check

setlocal

:: Set-ExecutionPolicy lives in Microsoft.PowerShell.Security. If Windows PowerShell inherits
:: PowerShell 7's PSModulePath it finds the Core-only copy first, refuses to load it, and the
:: cmdlet does not exist - this script then "succeeded" while changing nothing at all.
set "PSModulePath="

set "SCRIPT=%TEMP%\temp-execpolicy.ps1"
if exist "%SCRIPT%" del "%SCRIPT%" >nul

>"%SCRIPT%" echo if (Test-Path -LiteralPath "%~dp0sources\start-log.ps1") { . "%~dp0sources\start-log.ps1" }
>>"%SCRIPT%" echo $target = 'RemoteSigned'
>>"%SCRIPT%" echo if (-not (Get-Command Set-ExecutionPolicy -ErrorAction SilentlyContinue)) {
>>"%SCRIPT%" echo     Write-Host "Set-ExecutionPolicy is unavailable (Microsoft.PowerShell.Security failed to load)." -ForegroundColor Red
>>"%SCRIPT%" echo     exit 1
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # LocalMachine covers every account on this PC (a new account starts with it); CurrentUser is
>>"%SCRIPT%" echo # kept too, so an older per-user value cannot hold this account back. Both are checked,
>>"%SCRIPT%" echo # set when different, and read back; a scope that does not end up RemoteSigned fails the run.
>>"%SCRIPT%" echo $bad = @()
>>"%SCRIPT%" echo foreach ($scope in 'LocalMachine', 'CurrentUser') {
>>"%SCRIPT%" echo     $current = Get-ExecutionPolicy -Scope $scope
>>"%SCRIPT%" echo     if ($current -eq $target) { Write-Host "$scope execution policy is already $target." -ForegroundColor Yellow }
>>"%SCRIPT%" echo     else {
>>"%SCRIPT%" echo         Write-Host "Setting $scope execution policy to $target (was $current)..." -ForegroundColor Cyan
>>"%SCRIPT%" echo         try { Set-ExecutionPolicy -ExecutionPolicy $target -Scope $scope -Force -ErrorAction Stop }
>>"%SCRIPT%" echo         catch {
>>"%SCRIPT%" echo             # Do NOT exit here. Set-ExecutionPolicy throws 'Security error' while still
>>"%SCRIPT%" echo             # having written the value - observed on this machine, where CurrentUser was
>>"%SCRIPT%" echo             # RemoteSigned afterwards yet the run was reported as a failure. Check the
>>"%SCRIPT%" echo             # state below rather than trusting the exception.
>>"%SCRIPT%" echo             Write-Host "Set-ExecutionPolicy ($scope) reported: $($_.Exception.Message)" -ForegroundColor Yellow
>>"%SCRIPT%" echo             Write-Host "Verifying the value directly instead of trusting that error..." -ForegroundColor Yellow
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     # Verify the value actually stuck.
>>"%SCRIPT%" echo     $now = Get-ExecutionPolicy -Scope $scope
>>"%SCRIPT%" echo     if ($now -ne $target) {
>>"%SCRIPT%" echo         Write-Host "$scope execution policy is '$now', expected '$target'." -ForegroundColor Red
>>"%SCRIPT%" echo         $bad += $scope
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo if ($bad.Count -gt 0) { exit 1 }
>>"%SCRIPT%" echo $now = Get-ExecutionPolicy -Scope CurrentUser
>>"%SCRIPT%" echo $machine = Get-ExecutionPolicy -Scope LocalMachine
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # The scope that actually applies is the most restrictive one that is set. A Group
>>"%SCRIPT%" echo # Policy scope outranks CurrentUser, so the write can succeed while the effective
>>"%SCRIPT%" echo # policy stays Restricted - report that instead of claiming success.
>>"%SCRIPT%" echo $effective = Get-ExecutionPolicy
>>"%SCRIPT%" echo Write-Host "LocalMachine: $machine   CurrentUser: $now   Effective: $effective" -ForegroundColor Green
>>"%SCRIPT%" echo if ($effective -in @('Restricted', 'AllSigned')) {
>>"%SCRIPT%" echo     Write-Host "Effective policy is still '$effective' - a higher-precedence scope is overriding it:" -ForegroundColor Red
>>"%SCRIPT%" echo     Get-ExecutionPolicy -List ^| Format-Table -AutoSize ^| Out-String ^| Write-Host
>>"%SCRIPT%" echo     exit 1
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo Write-Host "Execution policy updated. You can now run 'claude' directly in PowerShell." -ForegroundColor Green

:: Test hook: write the PowerShell file and stop (parse it under 5.1 without changing the policy).
if /I "%PCSETUP_GENERATE_ONLY%"=="1" (
    echo Generated %SCRIPT%
    endlocal & exit /b 0
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%"
set "EP_EXIT=%errorlevel%"
if %EP_EXIT% neq 0 (
    echo.
    echo Execution policy setup failed with exit code %EP_EXIT%.
) else (
    del "%SCRIPT%" >nul 2>&1
)
endlocal & exit /b %EP_EXIT%
