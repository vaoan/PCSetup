@echo off
:: Test hook: PCSETUP_GENERATE_ONLY=1 writes the PowerShell file and stops (no elevation, no run).
if /I "%PCSETUP_GENERATE_ONLY%"=="1" goto :after_admin_check
:: Auto-elevate to Administrator
net session >nul 2>&1
if %errorlevel% neq 0 (
    powershell -Command "Start-Process '%~f0' -Verb RunAs"
    exit /b
)
:after_admin_check

:: Re:MakePlace (community fork of MakePlace, the FFXIV housing layout tool) from its GitHub release,
:: into Documents\ReMakePlace (the app writes into its own folder, so it is a per-user copy there;
:: it has no installer). 7-Zip is not installed here: step 0 owns it (0-init-prereqs.bat).
:: Check -> download -> verify -> extract into ReMakePlace.new -> verify MakePlace.exe -> swap
:: (old folder renamed aside, deleted only after the new one is in place) -> verify -> exit code.
setlocal
set "PSModulePath="
set "SCRIPT=%TEMP%\temp-makeplace-setup.ps1"
if exist "%SCRIPT%" del "%SCRIPT%" >nul

>"%SCRIPT%" echo if (Test-Path -LiteralPath "%~dp0..\sources\start-log.ps1") { . "%~dp0..\sources\start-log.ps1" }
>>"%SCRIPT%" echo [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072
>>"%SCRIPT%" echo $ProgressPreference = 'SilentlyContinue'
>>"%SCRIPT%" echo function Stop-WithFailure([string]$message) { Write-Host "ERROR: $message" -ForegroundColor Red; exit 1 }
>>"%SCRIPT%" echo Write-Host "=== Re:MakePlace (FFXIV housing layout tool) ===" -ForegroundColor Magenta
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo $makeplaceDir = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'ReMakePlace'
>>"%SCRIPT%" echo $newDir = "$makeplaceDir.new"
>>"%SCRIPT%" echo $oldDir = "$makeplaceDir.old"
>>"%SCRIPT%" echo $versionFile = Join-Path $makeplaceDir 'version.txt'
>>"%SCRIPT%" echo $shortcutPath = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Re-MakePlace.lnk'
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # 7-Zip belongs to 0-init-prereqs.bat (7zip.7zip, all users): checked, never installed here.
>>"%SCRIPT%" echo $sevenZip = Join-Path $env:ProgramFiles '7-Zip\7z.exe'
>>"%SCRIPT%" echo if (-not (Test-Path -LiteralPath $sevenZip)) { Stop-WithFailure "7-Zip is missing ($sevenZip). It is installed by 0-init-prereqs.bat - run that first." }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo function Find-MakePlaceExe([string]$dir) {
>>"%SCRIPT%" echo     if (-not (Test-Path -LiteralPath $dir)) { return $null }
>>"%SCRIPT%" echo     Get-ChildItem -LiteralPath $dir -Recurse -Filter 'MakePlace.exe' -File -ErrorAction SilentlyContinue ^| Select-Object -First 1
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo # The app keeps the user's own files (saved layouts in its Save folder, settings) inside its
>>"%SCRIPT%" echo # folder, so the old copy must not be deleted with them. Every file only the old copy has is
>>"%SCRIPT%" echo # carried into the new one; program files (.exe, .dll, .pdb) are left behind, the release
>>"%SCRIPT%" echo # brings its own, and a file the release also ships is not overwritten. Returns the failures.
>>"%SCRIPT%" echo function Copy-MakePlaceUserFiles([string]$from, [string]$to) {
>>"%SCRIPT%" echo     $failed = 0
>>"%SCRIPT%" echo     $root = $from.TrimEnd('\')
>>"%SCRIPT%" echo     foreach ($f in @(Get-ChildItem -LiteralPath $root -Recurse -File -Force -ErrorAction SilentlyContinue)) {
>>"%SCRIPT%" echo         if (@('.exe', '.dll', '.pdb') -contains $f.Extension.ToLowerInvariant()) { continue }
>>"%SCRIPT%" echo         $dest = Join-Path $to $f.FullName.Substring($root.Length + 1)
>>"%SCRIPT%" echo         if (Test-Path -LiteralPath $dest) { continue }
>>"%SCRIPT%" echo         try { $null = New-Item -ItemType Directory -Path (Split-Path $dest -Parent) -Force -ErrorAction Stop; Copy-Item -LiteralPath $f.FullName -Destination $dest -Force -ErrorAction Stop }
>>"%SCRIPT%" echo         catch { Write-Host "  could not carry over $($f.FullName): $($_.Exception.Message)" -ForegroundColor Red }
>>"%SCRIPT%" echo         if (-not (Test-Path -LiteralPath $dest)) { $failed++ }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     return $failed
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo function Set-MakePlaceShortcut($exe) {
>>"%SCRIPT%" echo     $shell = New-Object -ComObject WScript.Shell
>>"%SCRIPT%" echo     $lnk = $shell.CreateShortcut($shortcutPath)
>>"%SCRIPT%" echo     $lnk.TargetPath = $exe.FullName
>>"%SCRIPT%" echo     $lnk.WorkingDirectory = $exe.DirectoryName
>>"%SCRIPT%" echo     $lnk.IconLocation = $exe.FullName
>>"%SCRIPT%" echo     $lnk.Description = 'FFXIV Housing Layout Tool'
>>"%SCRIPT%" echo     $lnk.Save()
>>"%SCRIPT%" echo     $check = $shell.CreateShortcut($shortcutPath)
>>"%SCRIPT%" echo     if (-not (Test-Path -LiteralPath $shortcutPath) -or $check.TargetPath -ine $exe.FullName) { Stop-WithFailure "the desktop shortcut $shortcutPath was not written" }
>>"%SCRIPT%" echo     Write-Host "Desktop shortcut: $shortcutPath" -ForegroundColor Green
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host "Checking for the latest Re:MakePlace release..." -ForegroundColor Cyan
>>"%SCRIPT%" echo try { $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/RemakePlace/app/releases/latest' -Headers @{ 'User-Agent' = 'PCSetup' } -TimeoutSec 60 -ErrorAction Stop }
>>"%SCRIPT%" echo catch { Stop-WithFailure "cannot read the latest release from GitHub: $($_.Exception.Message)" }
>>"%SCRIPT%" echo $latestVersion = [string]$release.tag_name
>>"%SCRIPT%" echo $asset = @($release.assets ^| Where-Object { $_.name -like '*.7z' }) ^| Select-Object -First 1
>>"%SCRIPT%" echo if (-not $asset) { Stop-WithFailure "release $latestVersion has no .7z asset" }
>>"%SCRIPT%" echo Write-Host "Latest version: $($release.name) ($latestVersion)" -ForegroundColor Green
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo $existingExe = Find-MakePlaceExe $makeplaceDir
>>"%SCRIPT%" echo $installedVersion = if (Test-Path -LiteralPath $versionFile) { (Get-Content -LiteralPath $versionFile -Raw -ErrorAction SilentlyContinue).Trim() } else { $null }
>>"%SCRIPT%" echo if ($existingExe -and $installedVersion -eq $latestVersion) {
>>"%SCRIPT%" echo     Write-Host "Already up to date ($installedVersion) in $($existingExe.DirectoryName)." -ForegroundColor Green
>>"%SCRIPT%" echo     if (-not (Test-Path -LiteralPath $shortcutPath)) { Set-MakePlaceShortcut $existingExe }
>>"%SCRIPT%" echo     exit 0
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo if ($existingExe) { Write-Host "Installed version: $(if ($installedVersion) { $installedVersion } else { 'unknown' }) - updating." -ForegroundColor Yellow }
>>"%SCRIPT%" echo else { Write-Host "Re:MakePlace is not installed - installing." -ForegroundColor Cyan }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Download, then verify size and (when GitHub publishes one) the SHA-256 digest.
>>"%SCRIPT%" echo $downloadPath = Join-Path $env:TEMP $asset.name
>>"%SCRIPT%" echo Remove-Item -LiteralPath $downloadPath -Force -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo Write-Host ("Downloading {0} ({1:N2} GB)..." -f $asset.name, ($asset.size / 1GB)) -ForegroundColor Cyan
>>"%SCRIPT%" echo curl.exe -L --fail --retry 3 --progress-bar -o $downloadPath $asset.browser_download_url
>>"%SCRIPT%" echo if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $downloadPath)) { Stop-WithFailure "the download failed (curl exit $LASTEXITCODE)" }
>>"%SCRIPT%" echo $len = (Get-Item -LiteralPath $downloadPath).Length
>>"%SCRIPT%" echo if ($len -ne [int64]$asset.size) { Remove-Item -LiteralPath $downloadPath -Force; Stop-WithFailure "the download is $len bytes, the release says $($asset.size)" }
>>"%SCRIPT%" echo $digest = [string]$asset.digest
>>"%SCRIPT%" echo if ($digest.StartsWith('sha256:') -and $digest.Length -eq 71) {
>>"%SCRIPT%" echo     $hash = (Get-FileHash -LiteralPath $downloadPath -Algorithm SHA256).Hash
>>"%SCRIPT%" echo     if ($hash -ine $digest.Substring(7)) { Remove-Item -LiteralPath $downloadPath -Force; Stop-WithFailure "the download does not match the release's SHA-256 digest" }
>>"%SCRIPT%" echo     Write-Host "Download verified (SHA-256 matches the release)." -ForegroundColor DarkGray
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Extract next to the current copy, never over it.
>>"%SCRIPT%" echo if (Test-Path -LiteralPath $newDir) { Remove-Item -LiteralPath $newDir -Recurse -Force -ErrorAction SilentlyContinue }
>>"%SCRIPT%" echo if (Test-Path -LiteralPath $newDir) { Stop-WithFailure "cannot clear the leftover $newDir" }
>>"%SCRIPT%" echo $null = New-Item -ItemType Directory -Path $newDir -Force
>>"%SCRIPT%" echo Write-Host "Extracting into $newDir..." -ForegroundColor Cyan
>>"%SCRIPT%" echo $zipOut = ^& $sevenZip x $downloadPath "-o$newDir" -y 2^>^&1
>>"%SCRIPT%" echo $zipExit = $LASTEXITCODE
>>"%SCRIPT%" echo Remove-Item -LiteralPath $downloadPath -Force -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo $newExe = Find-MakePlaceExe $newDir
>>"%SCRIPT%" echo if ($zipExit -ne 0 -or -not $newExe) {
>>"%SCRIPT%" echo     $zipOut ^| Select-Object -Last 5 ^| ForEach-Object { Write-Host "  $_" }
>>"%SCRIPT%" echo     Remove-Item -LiteralPath $newDir -Recurse -Force -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo     Stop-WithFailure "extraction failed (7-Zip exit $zipExit) or MakePlace.exe is not in the archive; the current copy is untouched"
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo Set-Content -LiteralPath (Join-Path $newDir 'version.txt') -Value $latestVersion -NoNewline -Encoding ASCII
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Swap: current copy renamed aside, the new one renamed in; on failure the old one goes back.
>>"%SCRIPT%" echo Get-Process -ErrorAction SilentlyContinue ^| Where-Object { $_.Path -and $_.Path.StartsWith($makeplaceDir + '\', [StringComparison]::OrdinalIgnoreCase) } ^| Stop-Process -Force -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo # A leftover .old is what an earlier run could not finish with: its user files go into the current copy first.
>>"%SCRIPT%" echo if ((Test-Path -LiteralPath $oldDir) -and -not (Test-Path -LiteralPath $makeplaceDir)) { try { [IO.Directory]::Move($oldDir, $makeplaceDir) } catch { Stop-WithFailure "cannot put the leftover $oldDir back: $($_.Exception.Message)" } }
>>"%SCRIPT%" echo if ((Test-Path -LiteralPath $oldDir) -and (Test-Path -LiteralPath $makeplaceDir) -and (Copy-MakePlaceUserFiles $oldDir $makeplaceDir) -gt 0) { Stop-WithFailure "the leftover $oldDir holds files that could not be carried into $makeplaceDir; it is kept, the new version stays in $newDir" }
>>"%SCRIPT%" echo if (Test-Path -LiteralPath $oldDir) { Remove-Item -LiteralPath $oldDir -Recurse -Force -ErrorAction SilentlyContinue }
>>"%SCRIPT%" echo if (Test-Path -LiteralPath $oldDir) { Stop-WithFailure "cannot clear the leftover $oldDir; the new version stays in $newDir" }
>>"%SCRIPT%" echo try {
>>"%SCRIPT%" echo     if (Test-Path -LiteralPath $makeplaceDir) { [IO.Directory]::Move($makeplaceDir, $oldDir) }
>>"%SCRIPT%" echo     [IO.Directory]::Move($newDir, $makeplaceDir)
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo catch {
>>"%SCRIPT%" echo     $why = $_.Exception.Message
>>"%SCRIPT%" echo     if (-not (Test-Path -LiteralPath $makeplaceDir) -and (Test-Path -LiteralPath $oldDir)) { [IO.Directory]::Move($oldDir, $makeplaceDir) }
>>"%SCRIPT%" echo     Stop-WithFailure "could not swap in the new version ($why); the previous copy is back in $makeplaceDir, the new one is in $newDir"
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo $finalExe = Find-MakePlaceExe $makeplaceDir
>>"%SCRIPT%" echo $finalVersion = if (Test-Path -LiteralPath $versionFile) { (Get-Content -LiteralPath $versionFile -Raw).Trim() } else { $null }
>>"%SCRIPT%" echo if (-not $finalExe -or $finalVersion -ne $latestVersion) { Stop-WithFailure "MakePlace.exe or version.txt is missing in $makeplaceDir after the swap (the previous copy is in $oldDir)" }
>>"%SCRIPT%" echo if (Test-Path -LiteralPath $oldDir) {
>>"%SCRIPT%" echo     $carryFailed = Copy-MakePlaceUserFiles $oldDir $makeplaceDir
>>"%SCRIPT%" echo     if ($carryFailed -gt 0) { Stop-WithFailure "$carryFailed of your files (saved layouts, settings) could not be carried into the new version; the previous copy is kept in $oldDir" }
>>"%SCRIPT%" echo     Remove-Item -LiteralPath $oldDir -Recurse -Force -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo     if (Test-Path -LiteralPath $oldDir) { Write-Host "Note: the previous version could not be fully deleted: $oldDir" -ForegroundColor Yellow }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo Set-MakePlaceShortcut $finalExe
>>"%SCRIPT%" echo Write-Host "Re:MakePlace $latestVersion installed in $($finalExe.DirectoryName)" -ForegroundColor Green
>>"%SCRIPT%" echo explorer.exe $finalExe.DirectoryName
>>"%SCRIPT%" echo exit 0

if /I "%PCSETUP_GENERATE_ONLY%"=="1" (
    echo Generated: %SCRIPT%
    exit /b 0
)
powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%"
set "MP_EXIT=%errorlevel%"
if %MP_EXIT% neq 0 (
    echo.
    echo Re:MakePlace setup finished with exit code %MP_EXIT%.
    echo Generated script: %SCRIPT%
) else (
    del "%SCRIPT%" >nul 2>&1
)
endlocal & exit /b %MP_EXIT%
