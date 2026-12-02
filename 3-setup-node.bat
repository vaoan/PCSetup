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

:: Windows PowerShell must not inherit PowerShell 7's PSModulePath. If it does, it finds the
:: Core-only Microsoft.PowerShell.Utility/Security first and refuses to load them, so cmdlets
:: start disappearing. Clearing it here (inside setlocal) makes powershell.exe rebuild its own.
set "PSModulePath="

set "SCRIPT=%TEMP%\temp-node-setup.ps1"
if exist "%SCRIPT%" del "%SCRIPT%" >nul

:: Installs the npm-based CLIs (Codex, Copilot, pnpm) for every account. Node.js itself, npm and
:: the machine-wide npm prefix C:\ProgramData\npm (NPM_CONFIG_PREFIX, on the machine PATH, admins
:: write / Users read) belong to 0-init-prereqs.bat: this script only checks them and fails with a
:: pointer to step 0. Node comes from this account's nvm-windows 2.x in link mode (2026-12-02):
:: the real node.exe/npm.cmd are on the User PATH, so none of Scoop's nvm 2.0 shim workarounds
:: (npm-cli.js through node.exe, a User PATH prepend of the version folder) are needed here.
::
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
>>"%SCRIPT%" echo # The npm prefix step 0 sets up. Global CLIs land here as ^<name^>.cmd, machine-wide.
>>"%SCRIPT%" echo $expectedPrefix = Join-Path $env:ProgramData 'npm'
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # PATH and NPM_CONFIG_PREFIX as a fresh logon sees them: run-all.bat runs every script in one
>>"%SCRIPT%" echo # cmd process whose environment predates step 0's installs.
>>"%SCRIPT%" echo function Refresh-SetupEnvironment {
>>"%SCRIPT%" echo     $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
>>"%SCRIPT%" echo     $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
>>"%SCRIPT%" echo     $pathParts = @($machinePath, $userPath) ^| Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
>>"%SCRIPT%" echo     $env:Path = ($pathParts -join ';')
>>"%SCRIPT%" echo     $prefix = [Environment]::GetEnvironmentVariable('NPM_CONFIG_PREFIX', 'Machine')
>>"%SCRIPT%" echo     if ($prefix) { $env:NPM_CONFIG_PREFIX = $prefix }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Runs a CLI by its full path and returns the first line of its --version output, or ''.
>>"%SCRIPT%" echo # A shim that exists is not a CLI that works, so every check below runs the program.
>>"%SCRIPT%" echo function Get-CliVersion([string]$path) {
>>"%SCRIPT%" echo     if (-not $path -or -not (Test-Path -LiteralPath $path)) { return '' }
>>"%SCRIPT%" echo     $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
>>"%SCRIPT%" echo     $out = ''
>>"%SCRIPT%" echo     try { $out = (^& $path --version 2^>^&1 ^| Out-String).Trim() } catch { $out = '' } finally { $ErrorActionPreference = $prev }
>>"%SCRIPT%" echo     if ($out -match '\d+\.\d+') { return $out.Split([char]10)[0].Trim() }
>>"%SCRIPT%" echo     return ''
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Same shape as Install-ScoopPackage in sources\init-prereqs.ps1: the installed-check
>>"%SCRIPT%" echo # lives inside the function, so every entry in the package table below is guaranteed to
>>"%SCRIPT%" echo # be either already present, freshly installed, or reported as a failure. No call site
>>"%SCRIPT%" echo # can quietly opt a package out. Verified by running the CLI from the machine prefix.
>>"%SCRIPT%" echo function Install-NpmGlobalPackage([string]$package, [string]$displayName, [string]$command) {
>>"%SCRIPT%" echo     Refresh-SetupEnvironment
>>"%SCRIPT%" echo     $shim = Join-Path $expectedPrefix ($command + '.cmd')
>>"%SCRIPT%" echo     $version = Get-CliVersion $shim
>>"%SCRIPT%" echo     if ($version) {
>>"%SCRIPT%" echo         Write-Host "$displayName already installed ($version), skipping..." -ForegroundColor Yellow
>>"%SCRIPT%" echo         return $true
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     $maxAttempts = 4
>>"%SCRIPT%" echo     for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
>>"%SCRIPT%" echo         Write-Host "Installing $displayName (attempt $attempt/$maxAttempts)..." -ForegroundColor Cyan
>>"%SCRIPT%" echo         $proc = Invoke-CommandWithStatus -Label "Installing $displayName (npm)" -FilePath "cmd.exe" -ArgumentList "/c npm install -g $package --no-fund --no-audit"
>>"%SCRIPT%" echo         Refresh-SetupEnvironment
>>"%SCRIPT%" echo         # Verify by running it rather than trusting the exit code: npm can report 0
>>"%SCRIPT%" echo         # after a partial install, and a nonzero code sometimes still leaves a usable CLI.
>>"%SCRIPT%" echo         $version = Get-CliVersion $shim
>>"%SCRIPT%" echo         if ($version) {
>>"%SCRIPT%" echo             Write-Host "$displayName installed: $shim ($version)." -ForegroundColor Green
>>"%SCRIPT%" echo             return $true
>>"%SCRIPT%" echo         }
>>"%SCRIPT%" echo         Write-Host "$displayName attempt $attempt failed with exit code $($proc.ExitCode)." -ForegroundColor Yellow
>>"%SCRIPT%" echo         # npm output is captured by the status line, so show its tail on failure.
>>"%SCRIPT%" echo         $tail = @(($proc.Output + $proc.Error) -split "`n") ^| Where-Object { $_ -match '\S' } ^| Select-Object -Last 5
>>"%SCRIPT%" echo         if ($tail) { Write-Host ($tail -join "`n") -ForegroundColor DarkGray }
>>"%SCRIPT%" echo         if ($attempt -lt $maxAttempts) { Start-Sleep -Seconds (4 * $attempt) }
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo     Write-Host "$displayName FAILED after $maxAttempts attempts (no working $shim)." -ForegroundColor Red
>>"%SCRIPT%" echo     $null = $failures.Add($displayName)
>>"%SCRIPT%" echo     return $false
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo Write-Host "Starting Node CLI setup..." -ForegroundColor Cyan
>>"%SCRIPT%" echo Refresh-SetupEnvironment
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Step 0 owns Node, npm and the prefix. Check them, never install them here.
>>"%SCRIPT%" echo foreach ($tool in 'node', 'npm') {
>>"%SCRIPT%" echo     if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
>>"%SCRIPT%" echo         Write-Host "$tool is not available. Run 0-init-prereqs.bat first (it installs Node.js)." -ForegroundColor Red
>>"%SCRIPT%" echo         exit 1
>>"%SCRIPT%" echo     }
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo $prefix = [string](^& cmd.exe /c "npm config get prefix" 2^>$null ^| Select-Object -Last 1)
>>"%SCRIPT%" echo if ($prefix.Trim().TrimEnd('\') -ine $expectedPrefix) {
>>"%SCRIPT%" echo     Write-Host "npm's global prefix is '$($prefix.Trim())', expected '$expectedPrefix' (NPM_CONFIG_PREFIX). Run 0-init-prereqs.bat first." -ForegroundColor Red
>>"%SCRIPT%" echo     exit 1
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo $onMachinePath = @([Environment]::GetEnvironmentVariable('Path', 'Machine') -split ';' ^| Where-Object { $_.TrimEnd('\') -ieq $expectedPrefix })
>>"%SCRIPT%" echo if ($onMachinePath.Count -eq 0) {
>>"%SCRIPT%" echo     Write-Host "$expectedPrefix is not on the machine PATH, so the CLIs would not resolve. Run 0-init-prereqs.bat first." -ForegroundColor Red
>>"%SCRIPT%" echo     exit 1
>>"%SCRIPT%" echo }
>>"%SCRIPT%" echo Write-Host "npm global prefix: $expectedPrefix (machine-wide)." -ForegroundColor Green
>>"%SCRIPT%" echo.
>>"%SCRIPT%" echo # Add a CLI by adding one row. Command is the shim that must run from the prefix afterwards.
>>"%SCRIPT%" echo # pnpm is here because Node 25+ no longer ships corepack; verify-public-routes.ps1 and
>>"%SCRIPT%" echo # 1-delete-node-modules.bat use it.
>>"%SCRIPT%" echo $npmPackages = @(
>>"%SCRIPT%" echo     @{ Package = '@openai/codex';   Name = 'OpenAI Codex CLI';   Command = 'codex' },
>>"%SCRIPT%" echo     @{ Package = '@github/copilot'; Name = 'GitHub Copilot CLI'; Command = 'copilot' },
>>"%SCRIPT%" echo     @{ Package = 'pnpm';            Name = 'pnpm';               Command = 'pnpm' }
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

:: Test hook: write the PowerShell file and stop, so the generated script can be parsed under
:: Windows PowerShell 5.1 without installing anything.
if /I "%PCSETUP_GENERATE_ONLY%"=="1" (
    echo Generated %SCRIPT%
    endlocal & exit /b 0
)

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
