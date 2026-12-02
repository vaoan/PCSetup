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

:: Server Core has no Copilot/Recall to remove, and the remote script targets Appx packages
:: that do not exist there.
if "%PCSETUP_CI%"=="1" (
    echo SKIP: CI mode - skipping Windows AI removal
    exit /b 0
)

:: Get-AppxPackage and friends live in modules the remote script relies on; an inherited
:: PowerShell 7 PSModulePath makes Windows PowerShell refuse to load them.
set "PSModulePath="

set "SCRIPT=%TEMP%\temp-remove-ai.ps1"
if exist "%SCRIPT%" del "%SCRIPT%" >nul

>"%SCRIPT%" echo if (Test-Path -LiteralPath "%~dp0sources\start-log.ps1") { . "%~dp0sources\start-log.ps1" }
>>"%SCRIPT%" echo [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo function Get-AiPackageCount {
>>"%SCRIPT%" echo     if (-not (Get-Command Get-AppxPackage -ErrorAction SilentlyContinue)) { return -1 }
>>"%SCRIPT%" echo     $names = 'Microsoft.Copilot', 'Microsoft.Windows.Ai.Copilot.Provider', 'MicrosoftWindows.Client.CoPilot', 'MicrosoftWindows.Client.AIX'
>>"%SCRIPT%" echo     $installed = @(Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue ^| Where-Object { $n = $_.Name; $names ^| Where-Object { $n -like "$_*" } }).Count
>>"%SCRIPT%" echo     # Provisioned copies too: they come back for every new account and were removed, never counted.
>>"%SCRIPT%" echo     $provisioned = @(Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue ^| Where-Object { $n = $_.DisplayName; $names ^| Where-Object { $n -like "$_*" } }).Count
>>"%SCRIPT%" echo     return ($installed + $provisioned)
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo $before = Get-AiPackageCount
>>"%SCRIPT%" echo Write-Host "Windows AI packages present before: $before" -ForegroundColor Cyan
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # zoicware/RemoveWindowsAI is gone: the repo AND the zoicware account were deleted from GitHub
>>"%SCRIPT%" echo # (both 404 on 2026-11-19). A deleted account name can be re-registered by anyone, so fetching
>>"%SCRIPT%" echo # that URL and running it elevated would hand this machine to whoever claims it - it is not
>>"%SCRIPT%" echo # fetched any more, and none of the anonymous copies is used either. Win11Debloat (already
>>"%SCRIPT%" echo # trusted by script 11) has the AI switches; the packages are then removed directly.
>>"%SCRIPT%" echo # Win11Debloat comes from its GitHub release (SHA-256 checked) and runs in THIS console - see
>>"%SCRIPT%" echo # sources\win11debloat.ps1 for why the debloat.raphi.re launcher is not used any more.
>>"%SCRIPT%" echo . "%~dp0sources\status-line.ps1"
>>"%SCRIPT%" echo . "%~dp0sources\win11debloat.ps1"
>>"%SCRIPT%" echo $failed = New-Object System.Collections.ArrayList
>>"%SCRIPT%" echo # The one list of AI options, shared with script 11 (which leaves exactly these out of its defaults).
>>"%SCRIPT%" echo $aiFeatures = $Win11DebloatAiOptions
>>"%SCRIPT%" echo Write-Host "Removing Windows AI with Win11Debloat's AI options + direct package removal..." -ForegroundColor Cyan
>>"%SCRIPT%" echo $root = Get-Win11Debloat
>>"%SCRIPT%" echo if ($root) {
>>"%SCRIPT%" echo     $aiArgs = @()
>>"%SCRIPT%" echo     foreach ($a in $aiFeatures) { $aiArgs += "-$a" }
>>"%SCRIPT%" echo     $null = Invoke-Win11Debloat -Root $root -Arguments $aiArgs -Label 'Win11Debloat AI options'
>>"%SCRIPT%" echo     # The same options for accounts created later: -Sysprep writes them into the Default user
>>"%SCRIPT%" echo     # profile (see "NEW ACCOUNTS" in sources\win11debloat.ps1); verified below.
>>"%SCRIPT%" echo     $sysprepIds = @(Get-Win11DebloatSysprepFeature -Root $root -FeatureId $aiFeatures)
>>"%SCRIPT%" echo     if ($sysprepIds.Count -gt 0) {
>>"%SCRIPT%" echo         $sysprepArgs = @('-Sysprep')
>>"%SCRIPT%" echo         foreach ($a in $sysprepIds) { $sysprepArgs += "-$a" }
>>"%SCRIPT%" echo         $null = Invoke-Win11Debloat -Root $root -Arguments $sysprepArgs -Label 'Win11Debloat AI options for new accounts'
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo else { Write-Host "Could not download Win11Debloat from GitHub (3 attempts); the AI settings were not applied." -ForegroundColor Red; $null = $failed.Add('Win11Debloat download') }
>>"%SCRIPT%" echo $aiNames = 'Microsoft.Copilot', 'Microsoft.Windows.Ai.Copilot.Provider', 'MicrosoftWindows.Client.CoPilot', 'MicrosoftWindows.Client.AIX'
>>"%SCRIPT%" echo foreach ($an in $aiNames) {
>>"%SCRIPT%" echo     Get-AppxPackage -AllUsers -Name "$an*" -ErrorAction SilentlyContinue ^| Remove-AppxPackage -AllUsers -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo     Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue ^| Where-Object { $_.DisplayName -like "$an*" } ^| Remove-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue ^| Out-Null
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo $after = Get-AiPackageCount
>>"%SCRIPT%" echo Write-Host ""
>>"%SCRIPT%" echo # Not verifiable is not verified: a failure (script 11 already exits 1 in the same situation).
>>"%SCRIPT%" echo if ($before -lt 0) { Write-Host "Could not enumerate Appx packages (Get-AppxPackage unavailable); the AI packages were NOT checked." -ForegroundColor Red; $null = $failed.Add('AI packages (cannot enumerate)') }
>>"%SCRIPT%" echo else {
>>"%SCRIPT%" echo     Write-Host "Windows AI packages present after: $after (was $before)" -ForegroundColor Cyan
>>"%SCRIPT%" echo     if ($after -gt 0) { Write-Host "Some AI packages are still installed. A reboot then a re-run usually clears them." -ForegroundColor Yellow; $null = $failed.Add('AI packages') }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo # The packages are only half of it: Recall, Click to Do and the Paint/Notepad/Edge switches are
>>"%SCRIPT%" echo # policies. Win11Debloat exits 0 either way, so check each option against its .reg file.
>>"%SCRIPT%" echo if ($root) {
>>"%SCRIPT%" echo     $mismatch = @(Test-Win11DebloatFeature -Root $root -FeatureId $aiFeatures)
>>"%SCRIPT%" echo     $unchecked = @(Get-Win11DebloatUncheckedFeature -Root $root -FeatureId $aiFeatures)
>>"%SCRIPT%" echo     if ($mismatch.Count -gt 0) {
>>"%SCRIPT%" echo         Write-Host "Windows AI settings that did not apply:" -ForegroundColor Red
>>"%SCRIPT%" echo         foreach ($m in $mismatch) { Write-Host "  $m" -ForegroundColor Red }
>>"%SCRIPT%" echo         $null = $failed.Add('AI settings')
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     else { Write-Host "Windows AI settings verified in the registry: $($aiFeatures.Count - $unchecked.Count) of $($aiFeatures.Count) options." -ForegroundColor Green }
>>"%SCRIPT%" echo     if ($unchecked.Count -gt 0) { Write-Host "  Applied without a registry trace, so not checkable this way: $($unchecked -join ', ')" -ForegroundColor DarkGray }
>>"%SCRIPT%" echo     if ($sysprepIds.Count -gt 0) {
>>"%SCRIPT%" echo         $newUserMismatch = @(Test-Win11DebloatDefaultUserFeature -Root $root -FeatureId $sysprepIds)
>>"%SCRIPT%" echo         if ($newUserMismatch.Count -gt 0) {
>>"%SCRIPT%" echo             Write-Host "Windows AI settings that did not reach the Default user profile (new accounts):" -ForegroundColor Red
>>"%SCRIPT%" echo             foreach ($m in $newUserMismatch) { Write-Host "  $m" -ForegroundColor Red }
>>"%SCRIPT%" echo             $null = $failed.Add('AI settings for new accounts')
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo         else { Write-Host "Windows AI settings verified in the Default user profile: $($sysprepIds.Count) options (new accounts get them)." -ForegroundColor Green }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo if ($failed.Count -gt 0) { Write-Host "Windows AI removal finished with problems: $($failed -join ', ')" -ForegroundColor Red; exit 1 }
>>"%SCRIPT%" echo Write-Host "Done! No Windows AI packages remain and every AI setting is applied." -ForegroundColor Green

:: Test hook: write the PowerShell file and stop (parsed under Windows PowerShell 5.1 by
:: tests\root-scripts.tests.ps1 without changing anything on the machine).
if /I "%PCSETUP_GENERATE_ONLY%"=="1" (
    echo Generated %SCRIPT%
    endlocal & exit /b 0
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%"
set "AI_EXIT=%errorlevel%"
if %AI_EXIT% neq 0 (
    echo.
    echo Windows AI removal finished with exit code %AI_EXIT%.
) else (
    del "%SCRIPT%" >nul 2>&1
)
endlocal & exit /b %AI_EXIT%
