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

:: Server Core ships none of the consumer Appx packages Win11Debloat removes, and no OneDrive.
if "%PCSETUP_CI%"=="1" (
    echo SKIP: CI mode - skipping Win11Debloat
    exit /b 0
)

:: Win11Debloat and the OneDrive cleanup lean on Get-AppxPackage / Get-ScheduledTask, which live
:: in modules. An inherited PowerShell 7 PSModulePath makes Windows PowerShell refuse to load
:: them, so the debloat would appear to run and remove nothing.
set "PSModulePath="

set "SCRIPT=%TEMP%\temp-debloat.ps1"
if exist "%SCRIPT%" del "%SCRIPT%" >nul

>"%SCRIPT%" echo if (Test-Path -LiteralPath "%~dp0sources\start-log.ps1") { . "%~dp0sources\start-log.ps1" }
>>"%SCRIPT%" echo [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
>>"%SCRIPT%" echo $failures = New-Object System.Collections.ArrayList
>>"%SCRIPT%" echo function Add-Failure([string]$name) { if (-not $failures.Contains($name)) { $null = $failures.Add($name) } }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo $targets = 'Microsoft.OneDrive','Microsoft.YourPhone','Microsoft.WindowsCamera','Microsoft.Windows.Photos','Microsoft.ZuneMusic','Microsoft.RemoteDesktop','Microsoft.Whiteboard'
>>"%SCRIPT%" echo function Get-RemainingTargets {
>>"%SCRIPT%" echo     if (-not (Get-Command Get-AppxPackage -ErrorAction SilentlyContinue)) { return $null }
>>"%SCRIPT%" echo     # ,@() keeps an EMPTY result an array. A bare @() is unrolled to $null on return, which the
>>"%SCRIPT%" echo     # caller read as "Get-AppxPackage unavailable" - so every run after a successful debloat
>>"%SCRIPT%" echo     # failed (2026-11-19).
>>"%SCRIPT%" echo     # Provisioned copies count too: a surviving one comes back for every new account, and it was
>>"%SCRIPT%" echo     # removed below but never checked.
>>"%SCRIPT%" echo     $installed = @(Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue ^| Where-Object { $targets -contains $_.Name } ^| ForEach-Object { $_.Name })
>>"%SCRIPT%" echo     $provisioned = @(Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue ^| Where-Object { $targets -contains $_.DisplayName } ^| ForEach-Object { $_.DisplayName + ' (provisioned)' })
>>"%SCRIPT%" echo     return ,@($installed + $provisioned ^| Select-Object -Unique)
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo $before = Get-RemainingTargets
>>"%SCRIPT%" echo if ($null -eq $before) { Write-Host "Get-AppxPackage unavailable; cannot manage Appx packages." -ForegroundColor Red; exit 1 }
>>"%SCRIPT%" echo Write-Host "Target apps present before: $(if ($before.Count) { $before -join ', ' } else { 'none' })" -ForegroundColor Cyan
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Win11Debloat comes from its GitHub release (SHA-256 checked) and runs in THIS console, never
>>"%SCRIPT%" echo # through the debloat.raphi.re launcher, which can stop the unattended run on a Read-Host,
>>"%SCRIPT%" echo # wipes the console and hides the output in a second window. See sources\win11debloat.ps1.
>>"%SCRIPT%" echo . "%~dp0sources\status-line.ps1"
>>"%SCRIPT%" echo . "%~dp0sources\win11debloat.ps1"
>>"%SCRIPT%" echo $root = Get-Win11Debloat
>>"%SCRIPT%" echo if (-not $root) { Write-Host "Could not download Win11Debloat from GitHub (3 attempts); nothing was changed." -ForegroundColor Red; exit 1 }
>>"%SCRIPT%" echo # The defaults are passed one by one instead of -RunDefaults, WITHOUT the Windows AI options:
>>"%SCRIPT%" echo # those belong to 99-remove-windows-ai.bat ($Win11DebloatAiOptions in the helper). -RunDefaults
>>"%SCRIPT%" echo # includes Copilot, Recall, Click to Do and the AI service, so both scripts applied them.
>>"%SCRIPT%" echo # The app half of Win11Debloat's default mode is its default app list. It is passed as explicit
>>"%SCRIPT%" echo # ids WITHOUT the apps other scripts install ($Win11DebloatKeepApps): 'Apps=Default' includes
>>"%SCRIPT%" echo # the Store Spotify, and it uninstalled the Spotify script 2 had just installed (2026-12-01).
>>"%SCRIPT%" echo $defaults = @(Get-Win11DebloatDefaultFeatures -Root $root ^| Where-Object { $Win11DebloatAiOptions -notcontains $_ })
>>"%SCRIPT%" echo $defaultApps = @(Get-Win11DebloatDefaultApps -Root $root)
>>"%SCRIPT%" echo $defaultArgs = @()
>>"%SCRIPT%" echo foreach ($d in $defaults) { $defaultArgs += "-$d" }
>>"%SCRIPT%" echo if ($defaultApps.Count -gt 0) { $defaultArgs += @('-RemoveApps', '-Apps', ($defaultApps -join ',')) }
>>"%SCRIPT%" echo Write-Host "Kept (installed by another script): $($Win11DebloatKeepApps -join ', ')" -ForegroundColor Cyan
>>"%SCRIPT%" echo Write-Host "Running Win11Debloat defaults (AI options left to script 99): $($defaults -join ', ')" -ForegroundColor Cyan
>>"%SCRIPT%" echo $null = Invoke-Win11Debloat -Root $root -Arguments $defaultArgs -Label 'Win11Debloat defaults'
>>"%SCRIPT%" echo # Our app list needs a SECOND pass. With -RunDefaults, Win11Debloat's Show-CliDefaultModeOptions
>>"%SCRIPT%" echo # overwrites -Apps with 'Default' (Add-Parameter replaces the value), so the list passed alongside
>>"%SCRIPT%" echo # it was silently ignored: on 2026-11-18 Photos, Camera, Media Player and Phone Link survived
>>"%SCRIPT%" echo # four runs. -RemoveApps -Apps on their own are executed as given.
>>"%SCRIPT%" echo Write-Host "Running Win11Debloat app removal: $($targets -join ', ')" -ForegroundColor Cyan
>>"%SCRIPT%" echo $null = Invoke-Win11Debloat -Root $root -Arguments @('-RemoveApps', '-Apps', ($targets -join ',')) -Label 'Win11Debloat app removal'
>>"%SCRIPT%" echo # The passes above reach only THIS account (plus the machine-wide policies). A third pass with
>>"%SCRIPT%" echo # -Sysprep writes the same registry options into the Default user profile, so every account
>>"%SCRIPT%" echo # created later starts with them. See "NEW ACCOUNTS" in sources\win11debloat.ps1.
>>"%SCRIPT%" echo $sysprepIds = @(Get-Win11DebloatSysprepFeature -Root $root -FeatureId $defaults)
>>"%SCRIPT%" echo if ($sysprepIds.Count -gt 0) {
>>"%SCRIPT%" echo     $sysprepArgs = @('-Sysprep')
>>"%SCRIPT%" echo     foreach ($d in $sysprepIds) { $sysprepArgs += "-$d" }
>>"%SCRIPT%" echo     Write-Host "Running Win11Debloat for new accounts (Default user profile): $($sysprepIds -join ', ')" -ForegroundColor Cyan
>>"%SCRIPT%" echo     $null = Invoke-Win11Debloat -Root $root -Arguments $sysprepArgs -Label 'Win11Debloat defaults for new accounts'
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo # Backstop for anything still installed for the current user or provisioned for new ones.
>>"%SCRIPT%" echo foreach ($t in $targets) {
>>"%SCRIPT%" echo     Get-AppxPackage -AllUsers -Name $t -ErrorAction SilentlyContinue ^| Remove-AppxPackage -AllUsers -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo     Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue ^| Where-Object { $_.DisplayName -eq $t } ^| Remove-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue ^| Out-Null
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host "Removing OneDrive leftovers..." -ForegroundColor Cyan
>>"%SCRIPT%" echo $oneDriveExe = Join-Path $env:LOCALAPPDATA 'Microsoft\OneDrive\OneDrive.exe'
>>"%SCRIPT%" echo if (Test-Path $oneDriveExe) {
>>"%SCRIPT%" echo     Start-Process -FilePath $oneDriveExe -ArgumentList '/shutdown' -Wait -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo     Start-Process -FilePath $oneDriveExe -ArgumentList '/uninstall' -Wait -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo foreach ($setup in @("$env:SystemRoot\System32\OneDriveSetup.exe", "$env:SystemRoot\SysWOW64\OneDriveSetup.exe")) {
>>"%SCRIPT%" echo     if (Test-Path $setup) { Start-Process -FilePath $setup -ArgumentList '/uninstall' -Wait -ErrorAction SilentlyContinue }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo Start-Sleep -Seconds ^2
>>"%SCRIPT%" echo Get-Process OneDrive,OneDriveStandaloneUpdater,FileCoAuth -ErrorAction SilentlyContinue ^| Stop-Process -Force -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo Get-AppxPackage -AllUsers Microsoft.OneDrive -ErrorAction SilentlyContinue ^| Remove-AppxPackage -AllUsers -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo $policyPath = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\OneDrive'
>>"%SCRIPT%" echo try { if (-not (Test-Path $policyPath)) { New-Item -Path $policyPath -Force -ErrorAction Stop ^| Out-Null }; New-ItemProperty -Path $policyPath -Name 'DisableFileSyncNGSC' -PropertyType DWord -Value 1 -Force -ErrorAction Stop ^| Out-Null } catch { Write-Host "OneDrive policy: $($_.Exception.Message)" -ForegroundColor Yellow }
>>"%SCRIPT%" echo if ((Get-ItemProperty -Path $policyPath -Name 'DisableFileSyncNGSC' -ErrorAction SilentlyContinue).DisableFileSyncNGSC -ne 1) { Write-Host "DisableFileSyncNGSC did not persist; OneDrive can reinstall itself." -ForegroundColor Red; Add-Failure 'OneDrive reinstall policy' }
>>"%SCRIPT%" echo foreach ($runPath in @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Run','HKLM:\Software\Microsoft\Windows\CurrentVersion\Run')) {
>>"%SCRIPT%" echo     Remove-ItemProperty -Path $runPath -Name 'OneDrive' -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo     # A new account also gets 'OneDriveSetup = OneDriveSetup.exe /thfirstsetup', which reinstalls
>>"%SCRIPT%" echo     # OneDrive at the next sign-in. It survived every run until it was matched by value here.
>>"%SCRIPT%" echo     $runKey = Get-ItemProperty -Path $runPath -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo     if ($runKey) { foreach ($p in $runKey.PSObject.Properties) { if ($p.Name -notlike 'PS*' -and [string]$p.Value -match 'OneDrive(Setup)?\.exe') { Remove-ItemProperty -Path $runPath -Name $p.Name -ErrorAction SilentlyContinue; Write-Host "  removed Run entry $($p.Name)" } } }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo Get-ScheduledTask -ErrorAction SilentlyContinue ^| Where-Object { $_.TaskName -like 'OneDrive*' } ^| Unregister-ScheduledTask -Confirm:$false -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo foreach ($nsPath in @('Registry::HKEY_CLASSES_ROOT\CLSID\{018D5C66-4533-4307-9B53-224DE2ED1FE6}','Registry::HKEY_CLASSES_ROOT\WOW6432Node\CLSID\{018D5C66-4533-4307-9B53-224DE2ED1FE6}')) {
>>"%SCRIPT%" echo     if (Test-Path $nsPath) { New-ItemProperty -Path $nsPath -Name 'System.IsPinnedToNameSpaceTree' -PropertyType DWord -Value 0 -Force ^| Out-Null }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo Start-Sleep -Seconds ^2
>>"%SCRIPT%" echo Remove-Item 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace\{018D5C66-4533-4307-9B53-224DE2ED1FE6}' -Recurse -Force -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo Remove-Item 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace\{018D5C66-4533-4307-9B53-224DE2ED1FE6}' -Recurse -Force -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo # The program's own folders go; %%UserProfile%%\OneDrive is the user's synced files, so it goes
>>"%SCRIPT%" echo # only when it holds no file at all (a fresh account's empty placeholder). It was deleted with
>>"%SCRIPT%" echo # -Recurse -Force whatever was in it, and nothing checked any of these.
>>"%SCRIPT%" echo foreach ($folder in @("$env:LocalAppData\Microsoft\OneDrive", "$env:ProgramData\Microsoft OneDrive", "$env:SystemDrive\OneDriveTemp")) {
>>"%SCRIPT%" echo     if (Test-Path -LiteralPath $folder) { Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue }
>>"%SCRIPT%" echo     if (Test-Path -LiteralPath $folder) { Write-Host "Could not remove $folder" -ForegroundColor Red; Add-Failure "OneDrive leftover $folder" }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo $userOneDrive = Join-Path $env:UserProfile 'OneDrive'
>>"%SCRIPT%" echo if (Test-Path -LiteralPath $userOneDrive) {
>>"%SCRIPT%" echo     if (Get-ChildItem -LiteralPath $userOneDrive -Recurse -Force -File -ErrorAction SilentlyContinue ^| Select-Object -First 1) { Write-Host "$userOneDrive holds files; kept (they are yours)." -ForegroundColor Yellow }
>>"%SCRIPT%" echo     else { Remove-Item -LiteralPath $userOneDrive -Recurse -Force -ErrorAction SilentlyContinue; if (Test-Path -LiteralPath $userOneDrive) { Write-Host "Could not remove the empty $userOneDrive" -ForegroundColor Red; Add-Failure 'empty OneDrive folder' } }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo Start-Sleep -Seconds ^1
>>"%SCRIPT%" echo if (-not (Get-Process explorer -ErrorAction SilentlyContinue) -and (Test-Path "$env:SystemRoot\explorer.exe")) { Start-Process explorer.exe }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Verify rather than trusting the remote script's exit code.
>>"%SCRIPT%" echo $after = Get-RemainingTargets
>>"%SCRIPT%" echo Write-Host ""
>>"%SCRIPT%" echo Write-Host "Target apps still present: $(if ($after.Count) { $after -join ', ' } else { 'none' })" -ForegroundColor Cyan
>>"%SCRIPT%" echo if ($after.Count -gt 0) { Write-Host "Some apps survived removal - they are often reprovisioned until the next reboot." -ForegroundColor Yellow; foreach ($a in $after) { Add-Failure $a } }
>>"%SCRIPT%" echo if (Test-Path (Join-Path $env:LOCALAPPDATA 'Microsoft\OneDrive\OneDrive.exe')) { Write-Host "OneDrive.exe is still present." -ForegroundColor Yellow; Add-Failure 'OneDrive' }
>>"%SCRIPT%" echo # Both Run keys, not only HKCU: the HKLM entries were removed above and never checked.
>>"%SCRIPT%" echo foreach ($runPath in @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Run','HKLM:\Software\Microsoft\Windows\CurrentVersion\Run')) {
>>"%SCRIPT%" echo     $odRun = @((Get-ItemProperty -Path $runPath -ErrorAction SilentlyContinue).PSObject.Properties ^| Where-Object { $_.Name -notlike 'PS*' -and [string]$_.Value -match 'OneDrive(Setup)?\.exe' })
>>"%SCRIPT%" echo     if ($odRun.Count -gt 0) { Write-Host "OneDrive still starts at sign-in ($runPath): $($odRun[0].Name)" -ForegroundColor Red; Add-Failure "OneDrive Run entry $runPath" }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo $odTasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue ^| Where-Object { $_.TaskName -like 'OneDrive*' } ^| ForEach-Object { $_.TaskName })
>>"%SCRIPT%" echo if ($odTasks.Count -gt 0) { Write-Host "OneDrive scheduled tasks remain: $($odTasks -join ', ')" -ForegroundColor Red; Add-Failure 'OneDrive scheduled tasks' }
>>"%SCRIPT%" echo foreach ($nsKey in @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace\{018D5C66-4533-4307-9B53-224DE2ED1FE6}','HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace\{018D5C66-4533-4307-9B53-224DE2ED1FE6}')) {
>>"%SCRIPT%" echo     if (Test-Path -LiteralPath $nsKey) { Write-Host "OneDrive is still in the Explorer navigation pane: $nsKey" -ForegroundColor Red; Add-Failure 'OneDrive navigation pane entry' }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo # Win11Debloat exits 0 whatever happened: check every default option against its .reg file,
>>"%SCRIPT%" echo # and name the ones it applies without one instead of counting them as verified.
>>"%SCRIPT%" echo $mismatch = @(Test-Win11DebloatFeature -Root $root -FeatureId $defaults)
>>"%SCRIPT%" echo $unchecked = @(Get-Win11DebloatUncheckedFeature -Root $root -FeatureId $defaults)
>>"%SCRIPT%" echo if ($mismatch.Count -gt 0) {
>>"%SCRIPT%" echo     Write-Host "Win11Debloat defaults that did not apply:" -ForegroundColor Red
>>"%SCRIPT%" echo     foreach ($m in $mismatch) { Write-Host "  $m" -ForegroundColor Red }
>>"%SCRIPT%" echo     Add-Failure 'Win11Debloat defaults'
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo else { Write-Host "Win11Debloat defaults verified in the registry: $($defaults.Count - $unchecked.Count) of $($defaults.Count) options." -ForegroundColor Green }
>>"%SCRIPT%" echo if ($unchecked.Count -gt 0) { Write-Host "  Applied without a registry trace, so not checkable this way: $($unchecked -join ', ')" -ForegroundColor DarkGray }
>>"%SCRIPT%" echo # New accounts: read the Default user's hive back (loaded under HKU\PCSetupDefault, unloaded after).
>>"%SCRIPT%" echo if ($sysprepIds.Count -gt 0) {
>>"%SCRIPT%" echo     $newUserMismatch = @(Test-Win11DebloatDefaultUserFeature -Root $root -FeatureId $sysprepIds)
>>"%SCRIPT%" echo     if ($newUserMismatch.Count -gt 0) {
>>"%SCRIPT%" echo         Write-Host "Win11Debloat defaults that did not reach the Default user profile (new accounts):" -ForegroundColor Red
>>"%SCRIPT%" echo         foreach ($m in $newUserMismatch) { Write-Host "  $m" -ForegroundColor Red }
>>"%SCRIPT%" echo         Add-Failure 'Win11Debloat defaults for new accounts'
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     else { Write-Host "Win11Debloat defaults verified in the Default user profile: $($sysprepIds.Count) options (new accounts get them)." -ForegroundColor Green }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo if ($failures.Count -gt 0) {
>>"%SCRIPT%" echo     Write-Host "Debloat finished with leftovers: $($failures -join ', ')" -ForegroundColor Red
>>"%SCRIPT%" echo     Write-Host "Reboot and re-run to clear reprovisioned apps." -ForegroundColor Yellow
>>"%SCRIPT%" echo     exit 1
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo Write-Host "Done! All targeted apps removed." -ForegroundColor Green

:: Test hook: write the PowerShell file and stop (parsed under Windows PowerShell 5.1 by
:: tests\root-scripts.tests.ps1 without changing anything on the machine).
if /I "%PCSETUP_GENERATE_ONLY%"=="1" (
    echo Generated %SCRIPT%
    endlocal & exit /b 0
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%"
set "DB_EXIT=%errorlevel%"
if %DB_EXIT% neq 0 (
    echo.
    echo Debloat finished with exit code %DB_EXIT%.
    echo Generated script: %SCRIPT%
) else (
    del "%SCRIPT%" >nul 2>&1
)
endlocal & exit /b %DB_EXIT%
