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
set "PSModulePath="

set "SCRIPT=%TEMP%\temp-takeownership.ps1"
if exist "%SCRIPT%" del "%SCRIPT%" >nul

>"%SCRIPT%" echo if (Test-Path -LiteralPath "%~dp0sources\start-log.ps1") { . "%~dp0sources\start-log.ps1" }
>>"%SCRIPT%" echo $failures = New-Object System.Collections.ArrayList
>>"%SCRIPT%" echo function Add-Failure([string]$name) { if (-not $failures.Contains($name)) { $null = $failures.Add($name) } }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # These values are written with the .NET registry API rather than reg.exe or the
>>"%SCRIPT%" echo # PowerShell registry provider, because every other route mangles them:
>>"%SCRIPT%" echo #  * From the batch layer, quote parity put the command separator outside the quotes,
>>"%SCRIPT%" echo #    so CMD split the line and reg.exe stored a truncated command - Take Ownership
>>"%SCRIPT%" echo #    ran takeown but never icacls, leaving permissions half-applied.
>>"%SCRIPT%" echo #  * reg.exe called from PowerShell drops empty-string arguments (so /d "" for
>>"%SCRIPT%" echo #    HasLUAShield became "Invalid syntax") and mangles embedded double quotes.
>>"%SCRIPT%" echo #  * The PowerShell registry provider treats the file-class key named "*" as a
>>"%SCRIPT%" echo #    wildcard, so New-Item hangs enumerating HKCR.
>>"%SCRIPT%" echo # SetValue takes the string verbatim - no parser in between.
>>"%SCRIPT%" echo function Set-HkcrValue([string]$subKey, [string]$name, [string]$value) {
>>"%SCRIPT%" echo     try {
>>"%SCRIPT%" echo         $k = [Microsoft.Win32.Registry]::ClassesRoot.CreateSubKey($subKey)
>>"%SCRIPT%" echo         if (-not $k) { throw "CreateSubKey returned null" }
>>"%SCRIPT%" echo         $k.SetValue($name, $value, [Microsoft.Win32.RegistryValueKind]::String)
>>"%SCRIPT%" echo         $k.Close()
>>"%SCRIPT%" echo         return $true
>>"%SCRIPT%" echo     } catch { Write-Host "  $subKey ($name): $($_.Exception.Message)" -ForegroundColor Yellow; Add-Failure "$subKey\$name"; return $false }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo function Get-HkcrValue([string]$subKey, [string]$name) {
>>"%SCRIPT%" echo     $k = [Microsoft.Win32.Registry]::ClassesRoot.OpenSubKey($subKey)
>>"%SCRIPT%" echo     if (-not $k) { return $null }
>>"%SCRIPT%" echo     $v = $k.GetValue($name)
>>"%SCRIPT%" echo     $k.Close()
>>"%SCRIPT%" echo     return $v
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo function Remove-HkcrKey([string]$subKey) {
>>"%SCRIPT%" echo     try { [Microsoft.Win32.Registry]::ClassesRoot.DeleteSubKeyTree($subKey, $false) } catch { Write-Host "  remove $subKey : $($_.Exception.Message)" -ForegroundColor Yellow }
>>"%SCRIPT%" echo     $left = [Microsoft.Win32.Registry]::ClassesRoot.OpenSubKey($subKey)
>>"%SCRIPT%" echo     if ($left) { $left.Close(); Write-Host "  HKCR\$subKey could not be removed" -ForegroundColor Red; Add-Failure "remove $subKey" }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host "Enabling Long Paths support..." -ForegroundColor Cyan
>>"%SCRIPT%" echo $fsKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem'
>>"%SCRIPT%" echo try { Set-ItemProperty -Path $fsKey -Name LongPathsEnabled -Value 1 -Type DWord -Force -ErrorAction Stop } catch { Write-Host "  $($_.Exception.Message)" -ForegroundColor Yellow }
>>"%SCRIPT%" echo if ((Get-ItemProperty $fsKey -Name LongPathsEnabled -ErrorAction SilentlyContinue).LongPathsEnabled -eq 1) { Write-Host "Long paths enabled." -ForegroundColor Green }
>>"%SCRIPT%" echo else { Write-Host "LongPathsEnabled did not persist." -ForegroundColor Red; Add-Failure 'LongPathsEnabled' }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host "Adding 'Take Ownership' to context menu..." -ForegroundColor Cyan
>>"%SCRIPT%" echo foreach ($k in '*\shell\TakeOwnership', '*\shell\runas', 'Directory\shell\TakeOwnership', 'Directory\shell\runas', 'Drive\shell\runas') { Remove-HkcrKey $k }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo $amp = ([char]38).ToString() * 2
>>"%SCRIPT%" echo $q = ([char]34).ToString()
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo function Install-TakeOwnership([string]$key, [hashtable]$values, [string]$command) {
>>"%SCRIPT%" echo     foreach ($n in $values.Keys) { $null = Set-HkcrValue $key $n $values[$n] }
>>"%SCRIPT%" echo     $null = Set-HkcrValue "$key\command" '' $command
>>"%SCRIPT%" echo     $null = Set-HkcrValue "$key\command" 'IsolatedCommand' $command
>>"%SCRIPT%" echo     $back = Get-HkcrValue "$key\command" ''
>>"%SCRIPT%" echo     # Every value read back, not only the command: HasLUAShield (the shield, i.e. elevation),
>>"%SCRIPT%" echo     # AppliesTo (the system-folder exclusion) and IsolatedCommand were written unchecked before.
>>"%SCRIPT%" echo     $bad = @()
>>"%SCRIPT%" echo     foreach ($n in $values.Keys) { if ((Get-HkcrValue $key $n) -ne $values[$n]) { $bad += $(if ($n) { $n } else { '(default)' }) } }
>>"%SCRIPT%" echo     if ((Get-HkcrValue "$key\command" 'IsolatedCommand') -ne $command) { $bad += 'IsolatedCommand' }
>>"%SCRIPT%" echo     if ($back -ne $command) { Write-Host "  $key\command did not persist intact" -ForegroundColor Red; Add-Failure "$key\command" }
>>"%SCRIPT%" echo     elseif ($back -notmatch 'icacls^|take-ownership\.ps1') { Write-Host "  $key\command runs neither icacls nor take-ownership.ps1" -ForegroundColor Red; Add-Failure "$key\command" }
>>"%SCRIPT%" echo     elseif ($bad.Count -gt 0) { Write-Host "  HKCR\$key values did not persist: $($bad -join ', ')" -ForegroundColor Red; Add-Failure "$key values" }
>>"%SCRIPT%" echo     else { Write-Host "  HKCR\$key OK" -ForegroundColor Green }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Folders and drives: NOT "takeown /r" + "icacls /t" any more (2026-12-01). Both walk INTO
>>"%SCRIPT%" echo # junctions and symbolic links (/l included), so Take Ownership on a folder holding a junction
>>"%SCRIPT%" echo # to C:\Windows took Windows. The entries run sources\take-ownership.ps1 (shared with step 0.1),
>>"%SCRIPT%" echo # which never follows a link. The repo may run from a temp workspace that is deleted afterwards,
>>"%SCRIPT%" echo # so a copy goes to %%ProgramData%%\PCSetup\take-ownership. That folder must be writable by
>>"%SCRIPT%" echo # administrators only - the entries run it elevated - and step 0 owns that ACL, so it is checked
>>"%SCRIPT%" echo # here, not set; without it the folder and drive entries are not installed.
>>"%SCRIPT%" echo $pcsetupDir = Join-Path $env:ProgramData 'PCSetup'
>>"%SCRIPT%" echo function Test-AdminOnlyWrite([string]$dir) {
>>"%SCRIPT%" echo     if (-not (Test-Path -LiteralPath $dir)) { return $false }
>>"%SCRIPT%" echo     $writeRights = [Security.AccessControl.FileSystemRights]'Write, Delete, DeleteSubdirectoriesAndFiles, ChangePermissions, TakeOwnership'
>>"%SCRIPT%" echo     foreach ($r in @((Get-Acl -LiteralPath $dir).GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))) {
>>"%SCRIPT%" echo         if ($r.AccessControlType -eq 'Allow' -and @('S-1-5-18', 'S-1-5-32-544') -notcontains $r.IdentityReference.Value -and ($r.FileSystemRights -band $writeRights) -ne 0) { return $false }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     return $true
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo $toScript = $null
>>"%SCRIPT%" echo if (-not (Test-AdminOnlyWrite $pcsetupDir)) {
>>"%SCRIPT%" echo     Write-Host "  $pcsetupDir is missing or writable by non-administrators - run 0-init-prereqs.bat; the folder and drive entries are not installed." -ForegroundColor Red
>>"%SCRIPT%" echo     Add-Failure "$pcsetupDir not admin-only (step 0)"
>>"%SCRIPT%" echo } else {
>>"%SCRIPT%" echo     $toDir = Join-Path $pcsetupDir 'take-ownership'
>>"%SCRIPT%" echo     $null = New-Item -ItemType Directory -Path $toDir -Force -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo     $copyOk = $true
>>"%SCRIPT%" echo     foreach ($n in 'take-ownership.ps1', 'link-safe-tree.ps1') {
>>"%SCRIPT%" echo         $src = Join-Path "%~dp0sources" $n
>>"%SCRIPT%" echo         $dst = Join-Path $toDir $n
>>"%SCRIPT%" echo         try { Copy-Item -LiteralPath $src -Destination $dst -Force -ErrorAction Stop } catch { Write-Host "  copy $n : $($_.Exception.Message)" -ForegroundColor Red }
>>"%SCRIPT%" echo         if (-not (Test-Path -LiteralPath $dst) -or (Get-FileHash -LiteralPath $src).Hash -ne (Get-FileHash -LiteralPath $dst).Hash) { $copyOk = $false; Add-Failure "copy $n" }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     # Admins + SYSTEM full control, Users read + execute (the file and folder entries start it
>>"%SCRIPT%" echo     # unelevated, so it must be readable), nothing inherited - read back by Test-AdminOnlyWrite.
>>"%SCRIPT%" echo     try {
>>"%SCRIPT%" echo         $sec = New-Object System.Security.AccessControl.DirectorySecurity
>>"%SCRIPT%" echo         $sec.SetAccessRuleProtection($true, $false)
>>"%SCRIPT%" echo         foreach ($ace in @(@('S-1-5-18', 'FullControl'), @('S-1-5-32-544', 'FullControl'), @('S-1-5-32-545', 'ReadAndExecute'))) { $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule((New-Object System.Security.Principal.SecurityIdentifier($ace[0])), $ace[1], 'ContainerInherit,ObjectInherit', 'None', 'Allow'))) }
>>"%SCRIPT%" echo         [IO.Directory]::SetAccessControl($toDir, $sec)
>>"%SCRIPT%" echo     } catch { Write-Host "  ACL of $toDir : $($_.Exception.Message)" -ForegroundColor Red }
>>"%SCRIPT%" echo     if ($copyOk -and (Test-AdminOnlyWrite $toDir)) { $toScript = Join-Path $toDir 'take-ownership.ps1'; Write-Host "  link-safe Take Ownership installed in $toDir" -ForegroundColor Green }
>>"%SCRIPT%" echo     elseif ($copyOk) { Write-Host "  $toDir is writable by non-administrators" -ForegroundColor Red; Add-Failure "$toDir not admin-only" }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo if ($toScript) {
>>"%SCRIPT%" echo     # "%%1 " with a trailing space: a drive root's "Z:\" would otherwise escape the closing quote.
>>"%SCRIPT%" echo     # Files and folders: the script itself, unelevated, with the path in DOUBLE quotes; it elevates
>>"%SCRIPT%" echo     # itself (one UAC prompt - the user asked for it). The old form put "%%1" inside a single-quoted
>>"%SCRIPT%" echo     # -ArgumentList, so any path with an apostrophe (D:\Heiner's stuff) broke the command and nothing
>>"%SCRIPT%" echo     # happened, silently. Unelevated, it has to READ the copy: $toDir gives Users read + execute.
>>"%SCRIPT%" echo     $fileCmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ${q}$toScript${q} -Path ${q}%%1 ${q}"
>>"%SCRIPT%" echo     Install-TakeOwnership '*\shell\TakeOwnership' @{ '' = 'Take Ownership'; 'HasLUAShield' = ''; 'NoWorkingDirectory' = ''; 'NeverDefault' = '' } $fileCmd
>>"%SCRIPT%" echo     # Directories - excluded from the system folders you must never reown
>>"%SCRIPT%" echo     $dirCmd = $fileCmd
>>"%SCRIPT%" echo     $dirApplies = 'NOT (System.ItemPathDisplay:="C:\Users" OR System.ItemPathDisplay:="C:\ProgramData" OR System.ItemPathDisplay:="C:\Windows" OR System.ItemPathDisplay:="C:\Windows\System32" OR System.ItemPathDisplay:="C:\Program Files" OR System.ItemPathDisplay:="C:\Program Files (x86)")'
>>"%SCRIPT%" echo     Install-TakeOwnership 'Directory\shell\TakeOwnership' @{ '' = 'Take Ownership'; 'HasLUAShield' = ''; 'NoWorkingDirectory' = ''; 'Position' = 'middle'; 'AppliesTo' = $dirApplies } $dirCmd
>>"%SCRIPT%" echo     # Drives - the 'runas' verb self-elevates, so no Start-Process layer
>>"%SCRIPT%" echo     $driveCmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File ${q}$toScript${q} -Path ${q}%%1 ${q}"
>>"%SCRIPT%" echo     Install-TakeOwnership 'Drive\shell\runas' @{ '' = 'Take Ownership'; 'HasLUAShield' = ''; 'NoWorkingDirectory' = ''; 'Position' = 'middle'; 'AppliesTo' = 'NOT (System.ItemPathDisplay:="C:\")' } $driveCmd
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host ""
>>"%SCRIPT%" echo if ($failures.Count -gt 0) {
>>"%SCRIPT%" echo     Write-Host "Take Ownership setup finished with failures: $($failures -join ', ')" -ForegroundColor Red
>>"%SCRIPT%" echo     exit 1
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo Write-Host "Done!" -ForegroundColor Green

:: Test hook: write the PowerShell file and stop (parsed under Windows PowerShell 5.1 by
:: tests\root-scripts.tests.ps1 without changing anything on the machine).
if /I "%PCSETUP_GENERATE_ONLY%"=="1" (
    echo Generated %SCRIPT%
    endlocal & exit /b 0
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%"
set "TO_EXIT=%errorlevel%"
if %TO_EXIT% neq 0 (
    echo.
    echo Take Ownership setup finished with exit code %TO_EXIT%.
    echo Generated script: %SCRIPT%
) else (
    del "%SCRIPT%" >nul 2>&1
)
endlocal & exit /b %TO_EXIT%
