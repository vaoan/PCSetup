@echo off
if /I "%PCSETUP_CI%"=="1" goto :after_admin_check
:: Auto-elevate to Administrator
powershell -NoProfile -ExecutionPolicy Bypass -Command "$p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent()); if ($p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { exit 0 } else { exit 1 }" >nul 2>&1
if %errorlevel% neq 0 (
    powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process '%~f0' -Verb RunAs"
    exit /b
)
:after_admin_check

setlocal

:: Windows PowerShell must not inherit PowerShell 7's PSModulePath. If it does, it finds the
:: Core-only Microsoft.PowerShell.Utility/Security first and refuses to load them, so cmdlets
:: start disappearing. Clearing it here (inside setlocal) makes powershell.exe rebuild its own.
set "PSModulePath="

set "SCRIPT=%TEMP%\temp-node-setup.ps1"
if exist "%SCRIPT%" del "%SCRIPT%" >nul

:: Redirection goes FIRST on every line. Written as `echo ... >>"%SCRIPT%"`, a line ending in a
:: standalone digit is read by CMD as a file-handle redirect: `echo $maxAttempts = 3>>"%SCRIPT%"`
:: silently became `$maxAttempts = ` (handle 3 redirected to the file, text sent to the console).
:: $maxAttempts was then $null, `1 -le $null` is false, and the retry loop never ran a single
:: attempt - so no npm package was ever installed while the script reported success.
>"%SCRIPT%" echo if (Test-Path -LiteralPath "%~dp0sources\start-log.ps1") { . "%~dp0sources\start-log.ps1" }
>>"%SCRIPT%" echo [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072
>>"%SCRIPT%" echo $failures = New-Object System.Collections.ArrayList
>>"%SCRIPT%" echo # One-line live status for long native commands (installers, npm). Shared with
>>"%SCRIPT%" echo # sources\init-prereqs.ps1 - see sources\status-line.ps1.
>>"%SCRIPT%" echo . "%~dp0sources\status-line.ps1"
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo function Refresh-SetupEnvironment {
>>"%SCRIPT%" echo     $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
>>"%SCRIPT%" echo     $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
>>"%SCRIPT%" echo     $pathParts = @($machinePath, $userPath) ^| Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
>>"%SCRIPT%" echo     $env:Path = ($pathParts -join ';')
>>"%SCRIPT%" echo     foreach ($scope in 'Machine', 'User') {
>>"%SCRIPT%" echo         foreach ($name in 'NVM_HOME', 'NVM_SYMLINK') {
>>"%SCRIPT%" echo             $value = [Environment]::GetEnvironmentVariable($name, $scope)
>>"%SCRIPT%" echo             if (-not [string]::IsNullOrWhiteSpace($value)) { Set-Item -Path "Env:$name" -Value $value }
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     # npm puts global .cmd shims in its prefix directory. With nvm 1.x that is the NVM_SYMLINK
>>"%SCRIPT%" echo     # folder, which is already on PATH; with nvm 2.x (shim mode) it is the version folder
>>"%SCRIPT%" echo     # (scoop\persist\nvm\nodejs\v24.21.0), which is NOT on PATH - only the .nodejs shim
>>"%SCRIPT%" echo     # folder is, and that holds node/npm/npx alone. So codex and copilot installed fine and
>>"%SCRIPT%" echo     # were unreachable from every new terminal. The prefix goes on the User PATH once,
>>"%SCRIPT%" echo     # persistently (no-op when already there), and on this process PATH for the verification.
>>"%SCRIPT%" echo     $npmPrefix = ^& cmd.exe /c "npm prefix -g" 2^>$null
>>"%SCRIPT%" echo     if ($npmPrefix -and (Test-Path $npmPrefix)) {
>>"%SCRIPT%" echo         $env:Path = "$npmPrefix;$env:Path"
>>"%SCRIPT%" echo         $userPathParts = @([Environment]::GetEnvironmentVariable('Path', 'User') -split ';')
>>"%SCRIPT%" echo         if ($userPathParts -notcontains $npmPrefix) {
>>"%SCRIPT%" echo             [Environment]::SetEnvironmentVariable('Path', (@($npmPrefix) + $userPathParts -join ';'), 'User')
>>"%SCRIPT%" echo             Write-Host "Added npm global prefix to the user PATH: $npmPrefix" -ForegroundColor Cyan
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # The folder of the active Node version (it holds the real node.exe and npm), found through the
>>"%SCRIPT%" echo # node on PATH: either that folder itself (npm prefix already on PATH) or nvm 2.x's .nodejs
>>"%SCRIPT%" echo # shim folder, whose sibling nodejs\v^<version^> is the real one.
>>"%SCRIPT%" echo function Get-NvmVersionDir {
>>"%SCRIPT%" echo     $node = Get-Command node -ErrorAction SilentlyContinue
>>"%SCRIPT%" echo     if (-not $node) { return $null }
>>"%SCRIPT%" echo     $dir = Split-Path -Parent $node.Source
>>"%SCRIPT%" echo     if (Test-Path (Join-Path $dir 'node_modules\npm\bin\npm-cli.js')) { return $dir }
>>"%SCRIPT%" echo     $versions = Join-Path (Split-Path -Parent $dir) 'nodejs'
>>"%SCRIPT%" echo     $ver = ''
>>"%SCRIPT%" echo     try { $ver = ([string](^& $node.Source --version 2^>$null)).Trim() } catch { }
>>"%SCRIPT%" echo     if ($ver -and (Test-Path (Join-Path $versions "$ver\node_modules\npm\bin\npm-cli.js"))) { return (Join-Path $versions $ver) }
>>"%SCRIPT%" echo     $newest = Get-ChildItem -LiteralPath $versions -Directory -ErrorAction SilentlyContinue ^| Where-Object { Test-Path (Join-Path $_.FullName 'node_modules\npm\bin\npm-cli.js') } ^| Sort-Object { [version]($_.Name.TrimStart('v')) } -Descending ^| Select-Object -First 1
>>"%SCRIPT%" echo     if ($newest) { return $newest.FullName }
>>"%SCRIPT%" echo     return $null
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo $script:npmDirectDir = $null
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Same shape as Install-ScoopPackage in sources\init-prereqs.ps1: the installed-check
>>"%SCRIPT%" echo # lives inside the function, so every entry in the package table below is guaranteed to
>>"%SCRIPT%" echo # be either already present, freshly installed, or reported as a failure. No call site
>>"%SCRIPT%" echo # can quietly opt a package out.
>>"%SCRIPT%" echo function Install-NpmGlobalPackage([string]$package, [string]$displayName, [string]$command) {
>>"%SCRIPT%" echo     Refresh-SetupEnvironment
>>"%SCRIPT%" echo     if (Get-Command $command -ErrorAction SilentlyContinue) {
>>"%SCRIPT%" echo         Write-Host "$displayName already installed, skipping..." -ForegroundColor Yellow
>>"%SCRIPT%" echo         return $true
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     $maxAttempts = 4
>>"%SCRIPT%" echo     for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
>>"%SCRIPT%" echo         Write-Host "Installing $displayName (attempt $attempt/$maxAttempts)..." -ForegroundColor Cyan
>>"%SCRIPT%" echo         if ($script:npmDirectDir) {
>>"%SCRIPT%" echo             $npmCli = Join-Path $script:npmDirectDir 'node_modules\npm\bin\npm-cli.js'
>>"%SCRIPT%" echo             $proc = Invoke-CommandWithStatus -Label "Installing $displayName (npm, direct)" -FilePath (Join-Path $script:npmDirectDir 'node.exe') -ArgumentList @("`"$npmCli`"", 'install', '-g', $package, '--no-fund', '--no-audit')
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo         else {
>>"%SCRIPT%" echo             $proc = Invoke-CommandWithStatus -Label "Installing $displayName (npm)" -FilePath "cmd.exe" -ArgumentList "/c npm install -g $package --no-fund --no-audit"
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo         Refresh-SetupEnvironment
>>"%SCRIPT%" echo         # Verify the shim exists rather than trusting the exit code: npm can report 0
>>"%SCRIPT%" echo         # after a partial install, and a nonzero code sometimes still leaves a usable CLI.
>>"%SCRIPT%" echo         if (Get-Command $command -ErrorAction SilentlyContinue) {
>>"%SCRIPT%" echo             Write-Host "$displayName installed." -ForegroundColor Green
>>"%SCRIPT%" echo             return $true
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo         Write-Host "$displayName attempt $attempt failed with exit code $($proc.ExitCode)." -ForegroundColor Yellow
>>"%SCRIPT%" echo         # npm output is captured by the status line now, so show its tail on failure.
>>"%SCRIPT%" echo         $tail = @(($proc.Output + $proc.Error) -split "`n") ^| Where-Object { $_ -match '\S' } ^| Select-Object -Last 5
>>"%SCRIPT%" echo         if ($tail) { Write-Host ($tail -join "`n") -ForegroundColor DarkGray }
>>"%SCRIPT%" echo         # nvm 2.x signs the scripts it installs and refuses to run npm-cli.js when it cannot verify
>>"%SCRIPT%" echo         # them. On Windows Server Core (the CI container) the API it uses does not exist: the
>>"%SCRIPT%" echo         # install logs "unable to read script security state: The request is not supported" and
>>"%SCRIPT%" echo         # every npm call then fails with "unable to read delegated script identity" - this broke
>>"%SCRIPT%" echo         # every container run since nvm 2.0. Only for those two messages (the API is missing, not
>>"%SCRIPT%" echo         # a changed file), npm runs with the version's real node.exe instead of the nvm shim, and
>>"%SCRIPT%" echo         # that folder (npm's global prefix) goes on the User PATH so the CLIs resolve.
>>"%SCRIPT%" echo         $allOut = [string]$proc.Output + [string]$proc.Error
>>"%SCRIPT%" echo         if (-not $script:npmDirectDir -and ($allOut -like '*unable to read delegated script identity*' -or $allOut -like '*unable to read script security state*')) {
>>"%SCRIPT%" echo             $script:npmDirectDir = Get-NvmVersionDir
>>"%SCRIPT%" echo             if ($script:npmDirectDir) {
>>"%SCRIPT%" echo                 Write-Host "nvm cannot verify its own scripts on this system (no script security API, e.g. Windows Server Core); running npm with the real node.exe in $($script:npmDirectDir) instead." -ForegroundColor Yellow
>>"%SCRIPT%" echo                 $userPathParts = @([Environment]::GetEnvironmentVariable('Path', 'User') -split ';')
>>"%SCRIPT%" echo                 if ($userPathParts -notcontains $script:npmDirectDir) { [Environment]::SetEnvironmentVariable('Path', (@($script:npmDirectDir) + $userPathParts -join ';'), 'User') }
>>"%SCRIPT%" echo                 continue
>>"%SCRIPT%" echo             }
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo         if ($attempt -lt $maxAttempts) { Start-Sleep -Seconds (4 * $attempt) }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     Write-Host "$displayName FAILED after $maxAttempts attempts." -ForegroundColor Red
>>"%SCRIPT%" echo     $null = $failures.Add($displayName)
>>"%SCRIPT%" echo     return $false
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host "Starting Node CLI setup..." -ForegroundColor Cyan
>>"%SCRIPT%" echo Refresh-SetupEnvironment
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # npm, not npm.cmd: nvm 2.x ships npm as an .exe shim and has no npm.cmd on PATH.
>>"%SCRIPT%" echo foreach ($tool in 'nvm', 'node', 'npm') {
>>"%SCRIPT%" echo     if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
>>"%SCRIPT%" echo         Write-Host "$tool is not available. Run 0-init-prereqs.bat first." -ForegroundColor Red
>>"%SCRIPT%" echo         exit 1
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Add a CLI by adding one row. Command is what must resolve on PATH afterwards.
>>"%SCRIPT%" echo $npmPackages = @(
>>"%SCRIPT%" echo     @{ Package = '@openai/codex';   Name = 'OpenAI Codex CLI';   Command = 'codex' },
>>"%SCRIPT%" echo     @{ Package = '@github/copilot'; Name = 'GitHub Copilot CLI'; Command = 'copilot.cmd' }
>>"%SCRIPT%" echo )
>>"%SCRIPT%" echo foreach ($entry in $npmPackages) {
>>"%SCRIPT%" echo     Install-NpmGlobalPackage $entry.Package $entry.Name $entry.Command ^| Out-Null
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # There is deliberately no "gh extension install github/gh-copilot" step. That extension
>>"%SCRIPT%" echo # is archived upstream and is now impossible to install: modern gh has a built-in
>>"%SCRIPT%" echo # "gh copilot" command, so the install aborts with
>>"%SCRIPT%" echo # '"copilot" matches the name of a built-in command or alias'. gh copilot shells out to
>>"%SCRIPT%" echo # the standalone Copilot CLI installed above, so the capability is already covered.
>>"%SCRIPT%" echo if (Get-Command gh -ErrorAction SilentlyContinue) {
>>"%SCRIPT%" echo     Write-Host "gh copilot is built into GitHub CLI; no extension to install." -ForegroundColor Yellow
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host ""
>>"%SCRIPT%" echo if ($failures.Count -gt 0) {
>>"%SCRIPT%" echo     Write-Host "Node CLI setup finished with failures: $($failures -join ', ')" -ForegroundColor Red
>>"%SCRIPT%" echo     exit 1
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo Write-Host "Node CLI setup complete." -ForegroundColor Green

powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%"
set "NODE_EXIT=%errorlevel%"
if %NODE_EXIT% neq 0 (
    echo.
    echo Node setup failed with exit code %NODE_EXIT%.
    echo Generated script: %SCRIPT%
) else (
    del "%SCRIPT%" >nul 2>&1
)
endlocal & exit /b %NODE_EXIT%
