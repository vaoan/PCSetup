@echo off
:: Removes IObit Driver Booster completely, for every account: the program (its own silent
:: uninstaller), its tasks, services, drivers, autostarts and processes, and everything it leaves
:: behind. "driver-booster.bat -ReportOnly" lists what would be removed and changes nothing.
:: PCSETUP_GENERATE_ONLY=1 writes %TEMP%\temp-uninstall-driver-booster.ps1 and stops (tests).
if "%PCSETUP_GENERATE_ONLY%"=="1" goto :after_admin_check
:: Auto-elevate to Administrator
set "ELEV_ARGS="
if /I "%~1"=="-ReportOnly" set "ELEV_ARGS=-ArgumentList '-ReportOnly'"
powershell -NoProfile -ExecutionPolicy Bypass -Command "$p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent()); if ($p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { exit 0 } else { exit 1 }" >nul 2>&1
if %errorlevel% neq 0 (
    powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process '%~f0' -Verb RunAs %ELEV_ARGS%"
    exit /b
)
:after_admin_check

setlocal
set "PSModulePath="
set "PCSETUP_REPORT_ONLY="
if /I "%~1"=="-ReportOnly" set "PCSETUP_REPORT_ONLY=1"

set "SCRIPT=%TEMP%\temp-uninstall-driver-booster.ps1"
if exist "%SCRIPT%" del "%SCRIPT%" >nul

>"%SCRIPT%" echo if (Test-Path -LiteralPath "%~dp0..\sources\start-log.ps1") { . "%~dp0..\sources\start-log.ps1" }
>>"%SCRIPT%" echo # Written and run by uninstall\driver-booster.bat (-ReportOnly lists, changes nothing). Removes IObit Driver Booster completely, for every account on the PC: the program (its own
>>"%SCRIPT%" echo # silent uninstaller), its tasks, services, drivers, autostarts and processes, and everything the
>>"%SCRIPT%" echo # uninstaller leaves behind - program, ProgramData and per-user folders, registry keys, shortcuts,
>>"%SCRIPT%" echo # firewall rules, temp files.
>>"%SCRIPT%" echo #
>>"%SCRIPT%" echo # The shared IObit folders and keys (ProgramData\IObit\Aegis, IObitRtt, Install.ini, ...) are
>>"%SCRIPT%" echo # removed too, but only when no other IObit product is installed for any account; otherwise only
>>"%SCRIPT%" echo # the Driver Booster parts go and the rest is named.
>>"%SCRIPT%" echo #
>>"%SCRIPT%" echo # Check -^> act -^> verify: everything is scanned again at the end and anything still there is a
>>"%SCRIPT%" echo # failure (exit 1). Idempotent: a PC without Driver Booster prints "nothing left" and exits 0.
>>"%SCRIPT%" echo # Nothing in the setup installs Driver Booster any more (2026-12-01).
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo $ErrorActionPreference = 'Continue'
>>"%SCRIPT%" echo $ReportOnly = ($env:PCSETUP_REPORT_ONLY -eq '1')
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo $failures = New-Object System.Collections.Generic.List[string]
>>"%SCRIPT%" echo $notes = New-Object System.Collections.Generic.List[string]
>>"%SCRIPT%" echo $autostartHelper = "%~dp0..\sources\remove-driver-booster-autostart.ps1"
>>"%SCRIPT%" echo $productPattern = 'Driver Booster'
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # ---------------------------------------------------------------- accounts ----
>>"%SCRIPT%" echo # Every real profile (S-1-5-21-*). A hive that is not loaded (the account is signed out) is loaded
>>"%SCRIPT%" echo # under HKU\PCSetup-DB-^<n^> and unloaded at the end.
>>"%SCRIPT%" echo $script:LoadedHives = New-Object System.Collections.Generic.List[string]
>>"%SCRIPT%" echo function Get-UserProfiles {
>>"%SCRIPT%" echo     $list = New-Object System.Collections.Generic.List[object]
>>"%SCRIPT%" echo     $n = 0
>>"%SCRIPT%" echo     foreach ($k in @(Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList' -ErrorAction SilentlyContinue)) {
>>"%SCRIPT%" echo         $sid = $k.PSChildName
>>"%SCRIPT%" echo         if ($sid -notlike 'S-1-5-21-*') { continue }
>>"%SCRIPT%" echo         $path = [Environment]::ExpandEnvironmentVariables([string](Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue).ProfileImagePath)
>>"%SCRIPT%" echo         if (-not $path -or -not (Test-Path -LiteralPath $path)) { continue }
>>"%SCRIPT%" echo         $hive = "Registry::HKEY_USERS\$sid"
>>"%SCRIPT%" echo         if (-not (Test-Path -LiteralPath $hive)) {
>>"%SCRIPT%" echo             $dat = Join-Path $path 'NTUSER.DAT'
>>"%SCRIPT%" echo             $hive = $null
>>"%SCRIPT%" echo             if (Test-Path -LiteralPath $dat) {
>>"%SCRIPT%" echo                 $n++
>>"%SCRIPT%" echo                 $name = "PCSetup-DB-$n"
>>"%SCRIPT%" echo                 $null = ^& reg.exe load "HKU\$name" "$dat" 2^>^&1
>>"%SCRIPT%" echo                 if ($LASTEXITCODE -eq 0) { $script:LoadedHives.Add($name); $hive = "Registry::HKEY_USERS\$name" }
>>"%SCRIPT%" echo                 else { $failures.Add("registry of $path (hive could not be loaded)") }
>>"%SCRIPT%" echo             }
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo         $list.Add([pscustomobject]@{ Sid = $sid; Path = $path; Hive = $hive })
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     return $list
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo function Get-UserDesktop($prof) {
>>"%SCRIPT%" echo     $desktops = New-Object System.Collections.Generic.List[string]
>>"%SCRIPT%" echo     $desktops.Add((Join-Path $prof.Path 'Desktop'))
>>"%SCRIPT%" echo     if ($prof.Hive) {
>>"%SCRIPT%" echo         $raw = [string](Get-ItemProperty -LiteralPath "$($prof.Hive)\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders" -ErrorAction SilentlyContinue).Desktop
>>"%SCRIPT%" echo         if ($raw) {
>>"%SCRIPT%" echo             $resolved = $raw -replace '(?i)%%USERPROFILE%%', $prof.Path
>>"%SCRIPT%" echo             $resolved = [Environment]::ExpandEnvironmentVariables($resolved)
>>"%SCRIPT%" echo             if (-not $desktops.Contains($resolved)) { $desktops.Add($resolved) }
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     return $desktops
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # ------------------------------------------------------- uninstall entries ----
>>"%SCRIPT%" echo function Get-UninstallRoots($profiles) {
>>"%SCRIPT%" echo     $roots = New-Object System.Collections.Generic.List[string]
>>"%SCRIPT%" echo     $roots.Add('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall')
>>"%SCRIPT%" echo     $roots.Add('HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall')
>>"%SCRIPT%" echo     foreach ($p in $profiles) { if ($p.Hive) { $roots.Add("$($p.Hive)\Software\Microsoft\Windows\CurrentVersion\Uninstall") } }
>>"%SCRIPT%" echo     return $roots
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo function Get-IObitEntries($roots) {
>>"%SCRIPT%" echo     $entries = New-Object System.Collections.Generic.List[object]
>>"%SCRIPT%" echo     foreach ($root in $roots) {
>>"%SCRIPT%" echo         foreach ($k in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
>>"%SCRIPT%" echo             $p = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo             if (-not $p) { continue }
>>"%SCRIPT%" echo             $isIObit = ("$($p.Publisher)" -match 'IObit') -or ("$($p.DisplayName)" -match $productPattern) -or ("$($p.InstallLocation)" -match '\\IObit\\')
>>"%SCRIPT%" echo             if (-not $isIObit) { continue }
>>"%SCRIPT%" echo             $entries.Add([pscustomobject]@{
>>"%SCRIPT%" echo                 Key = $k.PSPath; Name = [string]$p.DisplayName; Uninstall = [string]$p.UninstallString
>>"%SCRIPT%" echo                 Location = [string]$p.InstallLocation; IsDriverBooster = ("$($p.DisplayName)" -match $productPattern)
>>"%SCRIPT%" echo             })
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     return $entries
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo function Split-CommandLine([string]$cmd) {
>>"%SCRIPT%" echo     if ($cmd -match '^^\s*"([^"]+)"\s*(.*)$') { return @($Matches[1], $Matches[2]) }
>>"%SCRIPT%" echo     if ($cmd -match '^^\s*(\S+\.exe)\s*(.*)$') { return @($Matches[1], $Matches[2]) }
>>"%SCRIPT%" echo     return @($cmd, '')
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo function Invoke-AutostartCleanup {
>>"%SCRIPT%" echo     if (-not (Test-Path -LiteralPath $autostartHelper)) { $failures.Add("helper missing: $autostartHelper"); return }
>>"%SCRIPT%" echo     ^& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $autostartHelper
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Inno Setup's unins000.exe copies itself to %%TEMP%% as _iu*.tmp and the first copy can return
>>"%SCRIPT%" echo # before the work is done, so the exit code is not the signal: wait for the entry to disappear.
>>"%SCRIPT%" echo function Invoke-InnoUninstall($entry) {
>>"%SCRIPT%" echo     $exe, $null = Split-CommandLine $entry.Uninstall
>>"%SCRIPT%" echo     if (-not $exe -or -not (Test-Path -LiteralPath $exe)) {
>>"%SCRIPT%" echo         Write-Host "  uninstaller not found ($exe); its leftovers are removed below" -ForegroundColor Yellow
>>"%SCRIPT%" echo         return
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     Write-Host "Running $($entry.Name)'s uninstaller (silent)..." -ForegroundColor Cyan
>>"%SCRIPT%" echo     $proc = Start-Process -FilePath $exe -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART' -PassThru -WindowStyle Hidden
>>"%SCRIPT%" echo     $deadline = (Get-Date).AddMinutes(5)
>>"%SCRIPT%" echo     while ((Get-Date) -lt $deadline) {
>>"%SCRIPT%" echo         Start-Sleep -Seconds 2
>>"%SCRIPT%" echo         $busy = @(Get-Process -ErrorAction SilentlyContinue ^| Where-Object { $_.Name -like '_iu*' -or $_.Id -eq $proc.Id })
>>"%SCRIPT%" echo         if ($busy.Count -eq 0 -and -not (Test-Path -LiteralPath $entry.Key)) { break }
>>"%SCRIPT%" echo         if ($busy.Count -eq 0 -and -not (Test-Path -LiteralPath $exe)) { break }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     Write-Host "  uninstaller finished" -ForegroundColor Gray
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # ------------------------------------------------------------ leftovers ----
>>"%SCRIPT%" echo function Remove-PathVerified([string]$path) {
>>"%SCRIPT%" echo     if (-not (Test-Path -LiteralPath $path)) { return }
>>"%SCRIPT%" echo     Write-Host "  removing $path" -ForegroundColor Gray
>>"%SCRIPT%" echo     # Read-only attributes (IObit marks some files) make Remove-Item fail on a folder tree.
>>"%SCRIPT%" echo     Get-ChildItem -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue ^| ForEach-Object {
>>"%SCRIPT%" echo         try { $_.Attributes = 'Normal' } catch {}
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo     if (Test-Path -LiteralPath $path) { Start-Sleep -Seconds 2; Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo function Remove-KeyVerified([string]$key) {
>>"%SCRIPT%" echo     if (-not (Test-Path -LiteralPath $key)) { return }
>>"%SCRIPT%" echo     Write-Host "  removing $($key -replace '^Registry::','')" -ForegroundColor Gray
>>"%SCRIPT%" echo     Remove-Item -LiteralPath $key -Recurse -Force -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Read the .lnk as bytes, never through the shell (WScript.Shell / IShellLink): resolving a
>>"%SCRIPT%" echo # shortcut can call into Windows Installer for advertised ones, and an MSI repair runs Restart
>>"%SCRIPT%" echo # Manager, which closes the programs using that product's files. The target path is stored in
>>"%SCRIPT%" echo # the file as ANSI and/or UTF-16 text, so a byte search for "\IObit\" finds it.
>>"%SCRIPT%" echo function Test-IObitShortcut([string]$file) {
>>"%SCRIPT%" echo     if ([IO.Path]::GetFileName($file) -match 'Driver Booster^|IObit') { return $true }
>>"%SCRIPT%" echo     if ($file -notlike '*.lnk') { return $false }
>>"%SCRIPT%" echo     try { $bytes = [IO.File]::ReadAllBytes($file) } catch { return $false }
>>"%SCRIPT%" echo     $ansi = [Text.Encoding]::Default.GetString($bytes)
>>"%SCRIPT%" echo     $wide = [Text.Encoding]::Unicode.GetString($bytes)
>>"%SCRIPT%" echo     # UTF-16 text can start at an odd offset in a .lnk; decode from byte 1 as well.
>>"%SCRIPT%" echo     $odd = if ($bytes.Length -gt 1) { [Text.Encoding]::Unicode.GetString($bytes, 1, $bytes.Length - 1) } else { '' }
>>"%SCRIPT%" echo     return (($ansi -match '\\IObit\\') -or ($wide -match '\\IObit\\') -or ($odd -match '\\IObit\\'))
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Everything that names Driver Booster. $whole = also the shared IObit parents (no other IObit
>>"%SCRIPT%" echo # product is installed). Returns the paths/keys so the same list drives removal and verification.
>>"%SCRIPT%" echo function Get-Leftovers($profiles, [bool]$whole) {
>>"%SCRIPT%" echo     $items = New-Object System.Collections.Generic.List[object]
>>"%SCRIPT%" echo     $machineDirs = @(${env:ProgramFiles(x86)}, $env:ProgramFiles, $env:ProgramData) ^| Where-Object { $_ }
>>"%SCRIPT%" echo     foreach ($base in $machineDirs) {
>>"%SCRIPT%" echo         $items.Add([pscustomobject]@{ Kind = 'Folder'; Path = Join-Path $base "IObit\$productPattern" })
>>"%SCRIPT%" echo         if ($whole) { $items.Add([pscustomobject]@{ Kind = 'Folder'; Path = Join-Path $base 'IObit' }) }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     foreach ($view in 'SOFTWARE', 'SOFTWARE\WOW6432Node') {
>>"%SCRIPT%" echo         $items.Add([pscustomobject]@{ Kind = 'Key'; Path = "HKLM:\$view\IObit\$productPattern" })
>>"%SCRIPT%" echo         if ($whole) { $items.Add([pscustomobject]@{ Kind = 'Key'; Path = "HKLM:\$view\IObit" }) }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     foreach ($p in $profiles) {
>>"%SCRIPT%" echo         foreach ($sub in 'AppData\Roaming', 'AppData\Local', 'AppData\LocalLow') {
>>"%SCRIPT%" echo             $items.Add([pscustomobject]@{ Kind = 'Folder'; Path = Join-Path $p.Path "$sub\IObit\$productPattern" })
>>"%SCRIPT%" echo             if ($whole) { $items.Add([pscustomobject]@{ Kind = 'Folder'; Path = Join-Path $p.Path "$sub\IObit" }) }
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo         $temp = Join-Path $p.Path 'AppData\Local\Temp'
>>"%SCRIPT%" echo         foreach ($t in @(Get-ChildItem -LiteralPath $temp -Force -ErrorAction SilentlyContinue ^| Where-Object { $_.Name -match 'iobit^|Driver ?Booster' })) {
>>"%SCRIPT%" echo             $items.Add([pscustomobject]@{ Kind = 'Folder'; Path = $t.FullName })
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo         if ($p.Hive) {
>>"%SCRIPT%" echo             $items.Add([pscustomobject]@{ Kind = 'Key'; Path = "$($p.Hive)\Software\IObit\$productPattern" })
>>"%SCRIPT%" echo             if ($whole) { $items.Add([pscustomobject]@{ Kind = 'Key'; Path = "$($p.Hive)\Software\IObit" }) }
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo     # Shortcuts: Start menu (all users + every account), Public Desktop, every account's Desktop.
>>"%SCRIPT%" echo     $shortcutDirs = New-Object System.Collections.Generic.List[string]
>>"%SCRIPT%" echo     $shortcutDirs.Add((Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs'))
>>"%SCRIPT%" echo     $shortcutDirs.Add((Join-Path $env:PUBLIC 'Desktop'))
>>"%SCRIPT%" echo     foreach ($p in $profiles) {
>>"%SCRIPT%" echo         $shortcutDirs.Add((Join-Path $p.Path 'AppData\Roaming\Microsoft\Windows\Start Menu\Programs'))
>>"%SCRIPT%" echo         foreach ($d in (Get-UserDesktop $p)) { $shortcutDirs.Add($d) }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     foreach ($dir in ($shortcutDirs ^| Select-Object -Unique)) {
>>"%SCRIPT%" echo         if (-not (Test-Path -LiteralPath $dir)) { continue }
>>"%SCRIPT%" echo         foreach ($f in @(Get-ChildItem -LiteralPath $dir -Directory -Recurse -Force -ErrorAction SilentlyContinue ^| Where-Object { $_.Name -match $productPattern })) {
>>"%SCRIPT%" echo             $items.Add([pscustomobject]@{ Kind = 'Folder'; Path = $f.FullName })
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo         foreach ($f in @(Get-ChildItem -LiteralPath $dir -File -Recurse -Force -Include *.lnk, *.url -ErrorAction SilentlyContinue)) {
>>"%SCRIPT%" echo             if (Test-IObitShortcut $f.FullName) { $items.Add([pscustomobject]@{ Kind = 'File'; Path = $f.FullName }) }
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo     # App Paths that point into an IObit folder.
>>"%SCRIPT%" echo     foreach ($ap in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\App Paths') {
>>"%SCRIPT%" echo         foreach ($k in @(Get-ChildItem -LiteralPath $ap -ErrorAction SilentlyContinue)) {
>>"%SCRIPT%" echo             if ([string](Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue).'(default)' -match '\\IObit\\') {
>>"%SCRIPT%" echo                 $items.Add([pscustomobject]@{ Kind = 'Key'; Path = $k.PSPath })
>>"%SCRIPT%" echo             }
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     return $items
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo function Get-IObitFirewallRules {
>>"%SCRIPT%" echo     try {
>>"%SCRIPT%" echo         return @(Get-NetFirewallApplicationFilter -ErrorAction Stop ^| Where-Object { $_.Program -match '\\IObit\\' } ^| Get-NetFirewallRule -ErrorAction SilentlyContinue)
>>"%SCRIPT%" echo     } catch { $notes.Add("firewall rules could not be read: $($_.Exception.Message)"); return @() }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # ================================================================== run ====
>>"%SCRIPT%" echo $profiles = @()
>>"%SCRIPT%" echo try {
>>"%SCRIPT%" echo     $profiles = @(Get-UserProfiles)
>>"%SCRIPT%" echo     $roots = @(Get-UninstallRoots $profiles)
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo     if ($ReportOnly) {
>>"%SCRIPT%" echo         $others = @(Get-IObitEntries $roots ^| Where-Object { -not $_.IsDriverBooster })
>>"%SCRIPT%" echo         Write-Host "Report only - nothing is changed." -ForegroundColor Cyan
>>"%SCRIPT%" echo         foreach ($e in @(Get-IObitEntries $roots)) { Write-Host "  installed: $($e.Name)  [$($e.Uninstall)]" }
>>"%SCRIPT%" echo         if ($others.Count -gt 0) { Write-Host "  other IObit software present: the shared IObit folders would be kept" -ForegroundColor Yellow }
>>"%SCRIPT%" echo         foreach ($item in @(Get-Leftovers $profiles ($others.Count -eq 0))) {
>>"%SCRIPT%" echo             if (Test-Path -LiteralPath $item.Path) { Write-Host "  $($item.Kind.ToLower()): $($item.Path -replace '^Registry::','')" }
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo         foreach ($rule in @(Get-IObitFirewallRules)) { Write-Host "  firewall rule: $($rule.DisplayName)" }
>>"%SCRIPT%" echo         return
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo     Write-Host "Driver Booster: stopping its processes and removing its tasks, services and autostarts..." -ForegroundColor Cyan
>>"%SCRIPT%" echo     Invoke-AutostartCleanup
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo     foreach ($entry in @(Get-IObitEntries $roots ^| Where-Object { $_.IsDriverBooster })) {
>>"%SCRIPT%" echo         Invoke-InnoUninstall $entry
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo     # The uninstaller can start IObit processes of its own (a survey page, the updater): again.
>>"%SCRIPT%" echo     Invoke-AutostartCleanup
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo     $others = @(Get-IObitEntries $roots ^| Where-Object { -not $_.IsDriverBooster })
>>"%SCRIPT%" echo     $whole = ($others.Count -eq 0)
>>"%SCRIPT%" echo     if (-not $whole) {
>>"%SCRIPT%" echo         $notes.Add("other IObit software is installed ($(($others | ForEach-Object { $_.Name }) -join ', ')); the shared IObit folders and keys were kept")
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo     # Uninstall entries the uninstaller left behind (its files are gone, the entry stayed).
>>"%SCRIPT%" echo     foreach ($entry in @(Get-IObitEntries $roots ^| Where-Object { $_.IsDriverBooster })) {
>>"%SCRIPT%" echo         $exe, $null = Split-CommandLine $entry.Uninstall
>>"%SCRIPT%" echo         if (-not $exe -or -not (Test-Path -LiteralPath $exe)) { Remove-KeyVerified $entry.Key }
>>"%SCRIPT%" echo         else { $failures.Add("$($entry.Name) is still installed (its uninstaller did not finish)") }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo     Write-Host "Removing what the uninstaller left behind..." -ForegroundColor Cyan
>>"%SCRIPT%" echo     foreach ($item in @(Get-Leftovers $profiles $whole)) {
>>"%SCRIPT%" echo         if ($item.Kind -eq 'Key') { Remove-KeyVerified $item.Path } else { Remove-PathVerified $item.Path }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     foreach ($rule in @(Get-IObitFirewallRules)) {
>>"%SCRIPT%" echo         Write-Host "  removing firewall rule $($rule.DisplayName)" -ForegroundColor Gray
>>"%SCRIPT%" echo         Remove-NetFirewallRule -Name $rule.Name -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     if (-not $whole) {
>>"%SCRIPT%" echo         # Remove the IObit parents only if they ended up empty.
>>"%SCRIPT%" echo         foreach ($base in @(${env:ProgramFiles(x86)}, $env:ProgramFiles, $env:ProgramData) ^| Where-Object { $_ }) {
>>"%SCRIPT%" echo             $dir = Join-Path $base 'IObit'
>>"%SCRIPT%" echo             if ((Test-Path -LiteralPath $dir) -and -not (Get-ChildItem -LiteralPath $dir -Force -ErrorAction SilentlyContinue)) { Remove-PathVerified $dir }
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo     # ------------------------------------------------------------ verify ----
>>"%SCRIPT%" echo     Write-Host "Verifying..." -ForegroundColor Cyan
>>"%SCRIPT%" echo     ^& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $autostartHelper ^| Out-Null
>>"%SCRIPT%" echo     if ($LASTEXITCODE -ne 0) { $failures.Add('IObit tasks, services, autostarts or processes (see remove-driver-booster-autostart.ps1 above)') }
>>"%SCRIPT%" echo     foreach ($entry in @(Get-IObitEntries $roots ^| Where-Object { $_.IsDriverBooster })) { $failures.Add("uninstall entry $($entry.Name)") }
>>"%SCRIPT%" echo     foreach ($item in @(Get-Leftovers $profiles $whole)) {
>>"%SCRIPT%" echo         if (Test-Path -LiteralPath $item.Path) { $failures.Add("$($item.Kind.ToLower()) $($item.Path -replace '^Registry::','')") }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     foreach ($rule in @(Get-IObitFirewallRules)) { $failures.Add("firewall rule $($rule.DisplayName)") }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo finally {
>>"%SCRIPT%" echo     $profiles = $null
>>"%SCRIPT%" echo     [GC]::Collect(); [GC]::WaitForPendingFinalizers()
>>"%SCRIPT%" echo     foreach ($name in $script:LoadedHives) {
>>"%SCRIPT%" echo         $null = ^& reg.exe unload "HKU\$name" 2^>^&1
>>"%SCRIPT%" echo         if ($LASTEXITCODE -ne 0) {
>>"%SCRIPT%" echo             Start-Sleep -Seconds 2; [GC]::Collect()
>>"%SCRIPT%" echo             $null = ^& reg.exe unload "HKU\$name" 2^>^&1
>>"%SCRIPT%" echo             if ($LASTEXITCODE -ne 0) { $failures.Add("hive HKU\$name still loaded - run: reg unload HKU\$name") }
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host ""
>>"%SCRIPT%" echo foreach ($n in $notes) { Write-Host "Note: $n" -ForegroundColor Yellow }
>>"%SCRIPT%" echo if ($failures.Count -gt 0) {
>>"%SCRIPT%" echo     Write-Host "Driver Booster uninstall finished with leftovers:" -ForegroundColor Red
>>"%SCRIPT%" echo     foreach ($f in $failures) { Write-Host "  - $f" -ForegroundColor Red }
>>"%SCRIPT%" echo     exit 1
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo Write-Host "Driver Booster is gone: program, tasks, services, autostarts, folders, registry and shortcuts, for every account." -ForegroundColor Green
>>"%SCRIPT%" echo exit 0

if "%PCSETUP_GENERATE_ONLY%"=="1" (
    endlocal
    exit /b 0
)
powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%"
set "UN_EXIT=%errorlevel%"
if %UN_EXIT% neq 0 (
    echo.
    echo Driver Booster uninstall finished with exit code %UN_EXIT%. Log: C:\PCSetup-logs
) else (
    del "%SCRIPT%" >nul 2>&1
)
endlocal & exit /b %UN_EXIT%
