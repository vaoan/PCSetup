# Auto-elevate to Administrator (0-init-prereqs.bat already does; this makes the file runnable alone).
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Start-Process PowerShell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`"" -Verb RunAs
    exit
}

# Transcript into C:\PCSetup-logs first, so even a failure on the next line is on record.
$startLog = Join-Path $PSScriptRoot 'start-log.ps1'
if (Test-Path -LiteralPath $startLog) { . $startLog }

$ErrorActionPreference = 'Stop'

[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072

# Server Core and freshly-imaged machines do not always preload the compression assemblies.
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

# One-line live status for long native commands (DISM, wsl --install, installers). Shared
# with the generated scripts of 2/3/6, so it lives in its own file.
. (Join-Path $PSScriptRoot 'status-line.ps1')
# Remove-ScoopCopy / Repair-ScoopShortcuts: retire Scoop copies once the real installer verified.
. (Join-Path $PSScriptRoot 'remove-scoop-copy.ps1')

# Portable git/gh live here. Nothing else on the machine is assumed to exist yet.
$script:BootstrapRoot = Join-Path $env:ProgramData 'PCSetup\bootstrap'
$script:BootstrapPaths = New-Object System.Collections.Generic.List[string]

function Ensure-GetFileHashCommand {
    function global:Get-FileHash {
        [CmdletBinding(DefaultParameterSetName = 'Path')]
        param(
            [Parameter(Mandatory, Position = 0, ParameterSetName = 'Path')]
            [string[]]$Path,

            [Parameter(Mandatory, ParameterSetName = 'LiteralPath')]
            [Alias('PSPath')]
            [string[]]$LiteralPath,

            [Parameter(Mandatory, ParameterSetName = 'Stream')]
            [System.IO.Stream]$InputStream,

            [ValidateSet('SHA1', 'SHA256', 'SHA384', 'SHA512', 'MD5')]
            [string]$Algorithm = 'SHA256'
        )

        if ($PSCmdlet.ParameterSetName -eq 'Stream') {
            $hasher = [System.Security.Cryptography.HashAlgorithm]::Create($Algorithm)
            try {
                $hash = [BitConverter]::ToString($hasher.ComputeHash($InputStream)).Replace('-', '')
                [pscustomobject]@{
                    Algorithm = $Algorithm.ToUpperInvariant()
                    Hash = $hash
                }
            }
            finally {
                if ($hasher) { $hasher.Dispose() }
            }
            return
        }

        $pathsToProcess = if ($PSCmdlet.ParameterSetName -eq 'LiteralPath') { $LiteralPath } else { $Path }
        foreach ($item in $pathsToProcess) {
            $resolved = Resolve-Path -LiteralPath $item -ErrorAction Stop
            foreach ($resolvedPath in $resolved) {
                $stream = [System.IO.File]::OpenRead($resolvedPath.ProviderPath)
                try {
                    $hasher = [System.Security.Cryptography.HashAlgorithm]::Create($Algorithm)
                    $hash = [BitConverter]::ToString($hasher.ComputeHash($stream)).Replace('-', '')
                    [pscustomobject]@{
                        Algorithm = $Algorithm.ToUpperInvariant()
                        Hash = $hash
                        Path = $resolvedPath.ProviderPath
                    }
                }
                finally {
                    if ($hasher) { $hasher.Dispose() }
                    $stream.Dispose()
                }
            }
        }
    }
}

function Refresh-SetupEnvironment {
    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $extra = @(
        "$env:USERPROFILE\scoop\shims",
        "$env:ProgramData\scoop\shims",
        "$env:ProgramData\chocolatey\bin",
        "$env:APPDATA\nvm",
        "$env:ProgramFiles\nodejs"
    )

    # Bootstrap paths go LAST on purpose: once Scoop installs the managed git/gh, its shims must
    # win over the portable copies. This function rebuilds $env:Path from scratch, so the
    # bootstrap entries have to be re-appended here or they vanish on the next refresh.
    $env:Path = ($extra + @($machinePath, $userPath) + @($script:BootstrapPaths) |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
        Select-Object -Unique) -join ';'

    foreach ($scope in 'Machine', 'User') {
        foreach ($name in 'SCOOP', 'SCOOP_GLOBAL', 'NVM_HOME', 'NVM_SYMLINK') {
            $value = [Environment]::GetEnvironmentVariable($name, $scope)
            if (-not [string]::IsNullOrWhiteSpace($value)) {
                Set-Item -Path "Env:$name" -Value $value
            }
        }
    }
}

function Set-PathEntryFirst {
    param(
        [string]$Entry,
        [ValidateSet('Machine', 'User')]
        [string]$Scope = 'Machine'
    )

    if ([string]::IsNullOrWhiteSpace($Entry)) {
        return
    }

    $current = [Environment]::GetEnvironmentVariable('Path', $Scope)
    $parts = @($current -split ';' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $normalizedEntry = $Entry.TrimEnd('\')
    $parts = @($parts | Where-Object { $_.TrimEnd('\') -ine $normalizedEntry })
    [Environment]::SetEnvironmentVariable('Path', ((@($Entry) + $parts) -join ';'), $Scope)
}

function Get-BootstrapArchitecture {
    switch ($env:PROCESSOR_ARCHITECTURE) {
        'ARM64' { return [pscustomobject]@{ MinGit = 'arm64';  Gh = 'arm64' } }
        'x86'   { return [pscustomobject]@{ MinGit = '32-bit'; Gh = '386' } }
        default { return [pscustomobject]@{ MinGit = '64-bit'; Gh = 'amd64' } }
    }
}

function Add-BootstrapPath {
    param([string]$Directory)

    if ([string]::IsNullOrWhiteSpace($Directory)) { return }
    if (-not ($script:BootstrapPaths -contains $Directory)) {
        $script:BootstrapPaths.Add($Directory)
    }
    Refresh-SetupEnvironment
}

function Install-BootstrapTool {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$Command,
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)][string]$AssetPattern,
        [string]$ExcludePattern,
        [Parameter(Mandatory = $true)][string]$BinSubPath
    )

    $target = Join-Path $script:BootstrapRoot $Name
    $exe = Join-Path (Join-Path $target $BinSubPath) "$Command.exe"

    if (Test-Path $exe) {
        Write-Host "$Name bootstrap already present, reusing..." -ForegroundColor Yellow
        Add-BootstrapPath (Split-Path $exe -Parent)
        return
    }

    if (Get-Command $Command -ErrorAction SilentlyContinue) {
        Write-Host "$Name already on PATH, no bootstrap needed..." -ForegroundColor Yellow
        return
    }

    Write-Host "Bootstrapping portable $Name from $Repo..." -ForegroundColor Cyan
    $release = Invoke-RestMethod "https://api.github.com/repos/$Repo/releases/latest" -Headers @{ 'User-Agent' = 'PCSetup' }
    $asset = $release.assets |
        Where-Object { $_.name -like $AssetPattern } |
        Where-Object { -not $ExcludePattern -or $_.name -notlike $ExcludePattern } |
        Select-Object -First 1
    if (-not $asset) {
        throw "No asset matching '$AssetPattern' in the latest $Repo release; cannot bootstrap $Name."
    }

    $zipPath = Join-Path $env:TEMP ("pcsetup-bootstrap-{0}.zip" -f $Name)
    Remove-Item $zipPath -Force -ErrorAction SilentlyContinue

    # WebClient + ZipFile rather than Invoke-WebRequest + Expand-Archive: this runs before
    # anything is installed, and both of those cmdlets live in Microsoft.PowerShell.Utility /
    # .Archive, which a PS7-poisoned PSModulePath can make unloadable (the same failure this
    # script already works around with Ensure-GetFileHashCommand).
    [System.Net.WebClient]::new().DownloadFile($asset.browser_download_url, $zipPath)

    if (Test-Path $target) { Remove-Item $target -Recurse -Force }
    New-Item -ItemType Directory -Path $target -Force | Out-Null
    [System.IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $target)
    Remove-Item $zipPath -Force -ErrorAction SilentlyContinue

    if (-not (Test-Path $exe)) {
        $found = Get-ChildItem $target -Filter "$Command.exe" -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $found) {
            throw "$Name bootstrap archive ($($asset.name)) did not contain $Command.exe."
        }
        $exe = $found.FullName
    }

    Add-BootstrapPath (Split-Path $exe -Parent)
    Write-Host "$Name bootstrapped to $exe" -ForegroundColor Green
}

function Invoke-Logged {
    param(
        [string]$Name,
        [scriptblock]$Script
    )

    Write-Host "Installing/checking $Name..." -ForegroundColor Cyan
    try {
        $result = & $Script
        if ($result -contains $false) {
            return $false
        }
        return $true
    }
    catch {
        Write-Host "$Name failed: $($_.Exception.Message)" -ForegroundColor Yellow
        return $false
    }
}

function Test-ScoopPackageInstalled {
    param([string]$Package)

    # 6>$null: "Could not find app path for 'git'" is Write-Host output, printed for every app
    # that is (correctly) no longer a Scoop package.
    $prefix = & scoop prefix $Package 2>$null 6>$null
    return ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($prefix))
}

function Install-ScoopPackage {
    param(
        [string]$Package,
        [string[]]$Commands = @()
    )

    Refresh-SetupEnvironment
    if (Test-ScoopPackageInstalled $Package) {
        Write-Host "$Package already installed by Scoop, skipping..." -ForegroundColor Yellow
        return $true
    }

    foreach ($command in $Commands) {
        if (Get-Command $command -ErrorAction SilentlyContinue) {
            Write-Host "$Package command exists outside Scoop; installing Scoop package anyway..." -ForegroundColor Yellow
            break
        }
    }

    & scoop install $Package
    Refresh-SetupEnvironment
    # Verify the real state, never the exit code: a failed Scoop install exits 0 now and then and
    # leaves a copy without a `current` junction, which Test-ScoopPackageInstalled rejects.
    if (Test-ScoopPackageInstalled $Package) { return $true }
    Write-Host "$Package is not installed after 'scoop install' (exit $LASTEXITCODE)." -ForegroundColor Red
    return $false
}

function Install-FirstAvailableScoopPackage {
    param(
        [string]$Name,
        [string[]]$Packages,
        [string[]]$Commands = @()
    )

    foreach ($command in $Commands) {
        if (Get-Command $command -ErrorAction SilentlyContinue) {
            Write-Host "$Name already available via $command, skipping..." -ForegroundColor Yellow
            return $true
        }
    }

    foreach ($package in $Packages) {
        if (Invoke-Logged $package { Install-ScoopPackage $package $Commands }) {
            return $true
        }
    }

    return $false
}

function Install-WingetPackage {
    param(
        [string]$Id,
        [string]$Name,
        [string[]]$ExtraArgs = @()
    )

    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        Write-Host "winget is not available; cannot install $Name." -ForegroundColor Red
        return $false
    }

    if (Test-WingetPackageInstalled $Id) {
        Write-Host "$Name already installed (winget), skipping..." -ForegroundColor Yellow
        return $true
    }
    Write-Host "Installing/checking $Name via winget..." -ForegroundColor Cyan
    # winget draws its bar only on a console it owns; captured, it prints nothing at all during
    # a download (a 600 MB WSL package looked hung for minutes). Behind the status line the net
    # rate, the installer CPU and winget's last line ("Downloading https://...") carry it.
    # Start-Process joins -ArgumentList with plain spaces and quotes nothing, so a value with a space
    # ('--custom' 'PrependPath=1 Include_launcher=1') reached winget as two arguments and the Python
    # install failed at once. Quote such values here.
    $quoted = @($ExtraArgs | ForEach-Object { if ($_ -match '\s' -and $_ -notmatch '^".*"$') { '"' + $_ + '"' } else { $_ } })
    $r = Invoke-CommandWithStatus -Label "Installing $Name (winget)" -FilePath 'winget.exe' `
        -ArgumentList (@('install', '--id', $Id, '-e', '--accept-source-agreements', '--accept-package-agreements', '--silent', '--disable-interactivity') + $quoted) `
        -WatchProcess @('msiexec', 'WindowsPackageManagerServer') -WatchService @('msiserver')
    # Verify with `winget list`, never the exit code (nonzero for benign states, and some
    # installers register a moment after they return - poll like Wait-InstalledCheck in script 2).
    $deadline = [DateTime]::UtcNow.AddSeconds(90)
    do {
        if (Test-WingetPackageInstalled $Id) { return $true }
        Start-Sleep -Seconds 5
    } while ([DateTime]::UtcNow -lt $deadline)
    $tail = @(($r.Output + $r.Error) -split "`r?`n" | Where-Object { $_ -match '\S' } | Select-Object -Last 3)
    if ($tail) { Write-Host ($tail -join "`n") -ForegroundColor DarkGray }
    Write-Host "$Name is not installed after winget (exit $($r.ExitCode))." -ForegroundColor Red
    return $false
}

function Test-WingetPackageInstalled {
    param([string]$Id)
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { return $false }
    $out = & winget list --id $Id -e --accept-source-agreements --disable-interactivity 2>$null | Out-String
    # The table repeats the id; the "no installed package" message does not.
    return ($out -match [regex]::Escape($Id))
}

# Git, Python and Java come from their real installers, for every account (2026-12-01). The Scoop
# copies were portable: one account only, no Apps entry, no py launcher, and the WezTerm "Git Bash"
# profile (which points at Program Files\Git) never worked. The Scoop copy is
# retired only after the installed one verified. Without winget (the CI container) or when the
# installer does not verify, the Scoop package is used as before, so step 0 never ends up with less
# than it had - but a failed installer is still listed as a failure.
# $Found returns the installed executable, or nothing.
function Install-InstalledOrScoop {
    param(
        [string]$Name,
        [string]$WingetId,
        [string[]]$WingetArgs = @(),
        [scriptblock]$Found,
        [string]$ScoopPackage,
        [string[]]$Commands = @()
    )

    $useWinget = ($env:PCSETUP_CI -ne '1') -and [bool](Get-Command winget -ErrorAction SilentlyContinue)
    $haveScoop = [bool](Get-Command scoop -ErrorAction SilentlyContinue)
    if ($useWinget) {
        if (-not (& $Found)) {
            Install-WingetPackage $WingetId $Name -ExtraArgs (@('--scope', 'machine') + $WingetArgs) | Out-Null
            Refresh-SetupEnvironment
        }
        $exe = & $Found
        if ($exe) {
            Write-Host "$Name installed for all accounts: $exe" -ForegroundColor Green
            if ($haveScoop -and (Test-ScoopPackageInstalled $ScoopPackage)) {
                if (-not (Remove-ScoopCopy -Package $ScoopPackage -Name $Name)) { $script:Failures.Add("$Name (old Scoop copy)") }
                Refresh-SetupEnvironment
            }
            return $true
        }
        Write-Host "$Name installer did not verify; using the Scoop copy so the setup can go on." -ForegroundColor Yellow
        $script:Failures.Add("$Name installer ($WingetId) - the portable Scoop copy is used instead")
    }
    if (-not $haveScoop) { return $false }
    return (Invoke-Logged $Name { Install-ScoopPackage $ScoopPackage $Commands })
}

function Get-InstalledGit {
    $p = Join-Path $env:ProgramFiles 'Git\cmd\git.exe'
    if (Test-Path -LiteralPath $p) { return $p }
}

function Get-InstalledPython {
    $hit = Get-ChildItem (Join-Path $env:ProgramFiles 'Python3*\python.exe') -ErrorAction SilentlyContinue |
        Sort-Object { [int]($_.Directory.Name -replace '\D', '') } -Descending | Select-Object -First 1
    if ($hit) { return $hit.FullName }
}

function Get-InstalledJdk([string]$Major) {
    # Temurin's MSI folders: jdk-17.0.21.102-hotspot, jdk-8.0.514.1-hotspot.
    $hit = Get-ChildItem (Join-Path $env:ProgramFiles "Eclipse Adoptium\jdk-$Major.*\bin\java.exe") -ErrorAction SilentlyContinue |
        Sort-Object FullName -Descending | Select-Object -First 1
    if ($hit) { return $hit.FullName }
}

# Keeps the PATH ahead of Program Files entries that a Python installer may not add.
function Ensure-MachinePathEntry([string]$Entry) {
    $parts = @([Environment]::GetEnvironmentVariable('Path', 'Machine') -split ';' | Where-Object { $_ })
    if (-not ($parts | Where-Object { $_.TrimEnd('\') -ieq $Entry.TrimEnd('\') })) {
        [Environment]::SetEnvironmentVariable('Path', ((@($Entry) + $parts) -join ';'), 'Machine')
    }
}

# Java 8 stays the default "java" and JAVA_HOME, as it was with Scoop. Its MSI (FeatureJavaHome,
# FeatureEnvironment) normally sets both; this backs that up and reads it back. A user-level
# JAVA_HOME left aiming at a removed Scoop folder would override the machine value, so it is
# cleared. The process value is set too, so the shortcut repair below can expand %JAVA_HOME%.
function Set-JavaDefault {
    $java8 = Get-InstalledJdk '8'
    if (-not $java8) { return $true }   # Scoop fallback: Scoop's own JAVA_HOME stands
    $home8 = Split-Path (Split-Path $java8 -Parent) -Parent
    if ([Environment]::GetEnvironmentVariable('JAVA_HOME', 'Machine') -ne $home8) {
        [Environment]::SetEnvironmentVariable('JAVA_HOME', $home8, 'Machine')
    }
    $userHome = [Environment]::GetEnvironmentVariable('JAVA_HOME', 'User')
    if ($userHome -and -not (Test-Path -LiteralPath $userHome)) { [Environment]::SetEnvironmentVariable('JAVA_HOME', $null, 'User') }
    Ensure-MachinePathEntry (Join-Path $home8 'bin')
    $env:JAVA_HOME = $home8
    Refresh-SetupEnvironment
    $ok = ([Environment]::GetEnvironmentVariable('JAVA_HOME', 'Machine') -eq $home8)
    if (-not $ok) { Write-Host "JAVA_HOME could not be set to $home8" -ForegroundColor Yellow }
    return $ok
}

# Git for Windows sets credential.helper=manager system-wide by default. This machine never stores
# GitHub keys in a credential manager (repos read them from .secrets), so the installer is run with
# /o:UseCredentialManager=Disabled, which it also remembers for every upgrade. An existing system
# value (an older install) is removed and the result read back.
function Clear-GitSystemCredentialHelper([string]$GitExe) {
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    $current = @(& $GitExe config --system --get-all credential.helper 2>$null)
    if ($current.Count -gt 0) {
        & $GitExe config --system --unset-all credential.helper 2>$null
        $current = @(& $GitExe config --system --get-all credential.helper 2>$null)
    }
    $ErrorActionPreference = $prev
    if ($current.Count -gt 0) {
        Write-Host "Git still has a system credential helper: $($current -join ', ')" -ForegroundColor Yellow
        return $false
    }
    return $true
}

function Ensure-HypervisorBoot {
    # Check -> act -> verify against `bcdedit /enum {current}` (the setting names and the value
    # "Auto" are not localized). hypervisorlaunchtype is what WSL2 needs; a failure is recorded.
    # vsmlaunchtype stays a warning: it is not present on every edition.
    Write-Host "Ensuring Windows hypervisor launch settings..." -ForegroundColor Cyan
    foreach ($setting in 'hypervisorlaunchtype', 'vsmlaunchtype') {
        $current = (& bcdedit /enum '{current}' 2>$null | Out-String)
        if ($current -match "(?im)^\s*$setting\s+Auto\s*$") { continue }
        & bcdedit /set $setting auto | Out-Null
        $current = (& bcdedit /enum '{current}' 2>$null | Out-String)
        if ($current -match "(?im)^\s*$setting\s+Auto\s*$") { Write-Host "  $setting = Auto" -ForegroundColor Green }
        elseif ($setting -eq 'hypervisorlaunchtype') {
            Write-Host "Could not set hypervisorlaunchtype=auto; WSL2 cannot start its VM until it is." -ForegroundColor Red
            $script:Failures.Add('bcdedit hypervisorlaunchtype=auto')
        }
        else { Write-Host "Could not set $setting=auto. Continuing." -ForegroundColor Yellow }
    }
}

$script:CacheDir = Join-Path $env:ProgramData 'PCSetup\cache'

function Get-FileSha256 {
    param([string]$Path)
    $sha = [Security.Cryptography.SHA256]::Create()
    $fs = [IO.File]::OpenRead($Path)
    try { return ([BitConverter]::ToString($sha.ComputeHash($fs)) -replace '-', '').ToLowerInvariant() }
    finally { $fs.Close(); $sha.Dispose() }
}

function Start-CachedDownload {
    # Background curl into %ProgramData%\PCSetup\cache, resumable (-C -), returning a handle for
    # Complete-CachedDownload - or $null when the file is already cached. The cache survives the
    # reboot that the WSL features force, so the second run finds the ~260 MB WSL installer and
    # the ~360 MB Ubuntu image on disk and never waits for a download.
    param(
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$FileName
    )
    $dest = Join-Path $script:CacheDir $FileName
    if (Test-Path -LiteralPath $dest) {
        Write-Host "$Label already cached at $dest" -ForegroundColor Yellow
        return $null
    }
    New-Item -ItemType Directory -Path $script:CacheDir -Force | Out-Null
    $part = "$dest.part"
    Write-Host "Downloading $Label in the background to $dest - the rest of the setup continues meanwhile." -ForegroundColor Cyan
    $job = Start-CommandCapture -Label "Downloading $Label" -FilePath 'curl.exe' `
        -ArgumentList @('-fsSL', '--retry', '3', '--retry-delay', '5', '-C', '-', '-o', $part, $Url)
    return @{ Job = $job; Destination = $dest; Part = $part; Label = $Label; Result = $null }
}

function Complete-CachedDownload {
    # Waits for a Start-CachedDownload job (the status line attaches if it is still running) and
    # returns the cached file path, or ''. With no job, returns the already-cached file if present.
    param(
        [hashtable]$Pending = $null,
        [string]$Destination = ''
    )
    if (-not $Pending) {
        if ($Destination -and (Test-Path -LiteralPath $Destination)) { return $Destination }
        return ''
    }
    if ($null -ne $Pending.Result) { return $Pending.Result }
    $sinceStart = '{0:0}s' -f $Pending.Job.Clock.Elapsed.TotalSeconds
    if (Test-CommandCaptureRunning -Job $Pending.Job) {
        Write-Host "$($Pending.Label) is still downloading in the background (running for $sinceStart); waiting for it..." -ForegroundColor Cyan
    }
    else {
        Write-Host "$($Pending.Label) finished downloading in the background ($sinceStart)." -ForegroundColor Cyan
    }
    $r = Wait-CommandWithStatus -Job $Pending.Job
    $size = if (Test-Path -LiteralPath $Pending.Part) { (Get-Item -LiteralPath $Pending.Part).Length } else { 0 }
    if ($r.ExitCode -eq 0 -and $size -gt 0) {
        Move-Item -LiteralPath $Pending.Part -Destination $Pending.Destination -Force
        Write-Host ("$($Pending.Label) cached ({0:0.0} MB, {1:0}s)." -f ($size / 1MB), $r.Elapsed.TotalSeconds) -ForegroundColor Green
        $Pending.Result = $Pending.Destination
        return $Pending.Destination
    }
    Write-Host "$($Pending.Label) download did not finish (curl exit $($r.ExitCode)): $(Get-LastOutputLine ($r.Output + $r.Error)) - the online path will be used instead." -ForegroundColor Yellow
    $Pending.Result = ''
    return ''
}

function Resolve-WslDownloads {
    # The two first-party sources: the WSL installer from Microsoft's GitHub release (the same
    # MSI winget installs) and the Ubuntu 24.04 rootfs from Canonical's image server, which also
    # publishes SHA256SUMS for it. Returns @{ Msi = @{Url; FileName} or $null; Image = @{...} }.
    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' }
    $ubuntuArch = if ($arch -eq 'arm64') { 'arm64' } else { 'amd64' }
    $msi = $null
    try {
        $release = Invoke-RestMethod 'https://api.github.com/repos/microsoft/WSL/releases/latest' -Headers @{ 'User-Agent' = 'PCSetup' } -TimeoutSec 30
        $asset = $release.assets | Where-Object { $_.name -like "wsl.*.$arch.msi" } | Select-Object -First 1
        if ($asset) { $msi = @{ Url = $asset.browser_download_url; FileName = $asset.name } }
    }
    catch {
        Write-Host "Could not resolve the latest WSL release ($($_.Exception.Message)); the installer will come through winget instead." -ForegroundColor Yellow
    }
    $base = 'https://cloud-images.ubuntu.com/wsl/releases/24.04/current'
    $imageName = "ubuntu-noble-wsl-$ubuntuArch-wsl.rootfs.tar.gz"
    return @{
        Msi   = $msi
        Image = @{ Url = "$base/$imageName"; FileName = $imageName; SumsUrl = "$base/SHA256SUMS" }
    }
}

function Test-CachedMsiSignature {
    # A cached installer is only used when it still carries a valid Microsoft Authenticode
    # signature - a truncated or tampered file fails this and the online path takes over.
    param([string]$Path)
    try {
        $sig = Get-AuthenticodeSignature -FilePath $Path -ErrorAction Stop
        return ($sig.Status -eq 'Valid' -and "$($sig.SignerCertificate.Subject)" -match 'Microsoft Corporation')
    }
    catch { return $false }
}

function Test-CachedImageChecksum {
    # Canonical's SHA256SUMS (fetched fresh, it is a few hundred bytes) must list the cached
    # image with the hash it has on disk. Any failure to fetch or match means "do not use it".
    param([string]$Path, [string]$SumsUrl)
    try {
        $sums = Invoke-RestMethod -Uri $SumsUrl -UseBasicParsing -TimeoutSec 30
        $name = [regex]::Escape((Split-Path -Leaf $Path))
        $m = [regex]::Match("$sums", "(?m)^([0-9a-fA-F]{64})\s+\*?$name\s*$")
        if (-not $m.Success) { Write-Host "  SHA256SUMS has no entry for $(Split-Path -Leaf $Path)." -ForegroundColor Yellow; return $false }
        $expected = $m.Groups[1].Value.ToLowerInvariant()
        $actual = Get-FileSha256 $Path
        if ($actual -ne $expected) { Write-Host "  SHA256 mismatch: expected $expected, file has $actual." -ForegroundColor Yellow; return $false }
        return $true
    }
    catch {
        Write-Host "  Could not verify the image checksum ($($_.Exception.Message))." -ForegroundColor Yellow
        return $false
    }
}

function Get-WslVmBlocker {
    # Why WSL2 could not create its virtual machine in this boot, read from a tool's output -
    # or '' when the failure was something a later install method can still fix.
    #
    # Every distro install method (cached image, wsl --install, the Store app's registration)
    # needs that same VM, so once wsl.exe reports HCS_E_HYPERV_NOT_INSTALLED / 0x80370102 no
    # fallback can succeed. Seen in the VirtualBox VM (no nested VT-x): the cached-image
    # registration failed with it, and the chain then ran the online install (2m50s, 395 MB),
    # the legacy syntax (4m14s, 389 MB), the winget Ubuntu app (1m47s, 358 MB) and
    # ubuntu2404 install --root (0x80370102) - nine more minutes and a gigabyte of downloads to
    # fail four more times with the same cause. The output is matched on the error names, not
    # on "Virtual Machine Platform", which wsl --install also prints while enabling the feature.
    # A WMI pre-check cannot replace this: a Hyper-V host and a VirtualBox guest without nested
    # virtualization both report HypervisorPresent=True and VMMonitorModeExtensions=False.
    param([string]$Output)
    if (-not $Output) { return '' }
    $text = $Output -replace "`0", ''
    if ($text -notmatch 'HCS_E_HYPERV_NOT_INSTALLED|0x80370102|ensure virtualization is enabled in the BIOS|WSL2 is not supported with your current machine configuration|virtualization is not enabled') {
        return ''
    }
    return @(
        'WSL2 cannot create its virtual machine in this boot (HCS_E_HYPERV_NOT_INSTALLED / 0x80370102): the hypervisor is not running, so no distro can be registered by any method.'
        '  - Real hardware: virtualization (AMD SVM / Intel VT-x) is off in the UEFI firmware. Enable it, boot, then rerun 0-init-prereqs.bat.'
        '  - Hyper-V guest: nested virtualization is off for this VM. On the host, with the VM off: Set-VMProcessor -VMName <name> -ExposeVirtualizationExtensions $true'
        '  - VirtualBox guest on a host that runs Hyper-V: nested virtualization cannot be exposed at all; WSL2 needs real hardware or a Hyper-V VM.'
        '  - If Virtual Machine Platform was enabled in this run, reboot first and rerun.'
    ) -join "`n"
}

function Test-WslDistroRegistered {
    param([string]$DistroName = 'Ubuntu-24.04')

    if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) {
        return $false
    }

    $distros = (Invoke-ProcessCapture -FilePath 'wsl.exe' -ArgumentList @('-l', '-q')).Output -replace "`0", ''
    return ($distros -match "(?m)^\s*$([regex]::Escape($DistroName))\s*$")
}

function Register-UbuntuDistro {
    if (-not (Get-Command ubuntu2404.exe -ErrorAction SilentlyContinue)) {
        return $false
    }

    Write-Host "Registering Ubuntu-24.04 WSL distro..." -ForegroundColor Cyan
    $registration = Invoke-ProcessCapture -FilePath 'ubuntu2404.exe' -ArgumentList @('install', '--root') -Label "Registering $DistroName (ubuntu2404 install --root)"
    if ($registration.ExitCode -ne 0 -and -not [string]::IsNullOrWhiteSpace($registration.Output)) {
        Write-Host $registration.Output.Trim() -ForegroundColor Yellow
    }
    $blocker = Get-WslVmBlocker $registration.Output
    if ($blocker) {
        Write-Host $blocker -ForegroundColor Yellow
        return $false
    }

    return (Test-WslDistroRegistered -DistroName 'Ubuntu-24.04')
}

function Install-WslDistro {
    param([string]$DistroName = 'Ubuntu-24.04')

    if (Test-WslDistroRegistered -DistroName $DistroName) {
        Write-Host "$DistroName already registered, skipping..." -ForegroundColor Yellow
        return $true
    }

    Write-Host "Installing/checking WSL distro: $DistroName" -ForegroundColor Cyan

    # Cached Canonical image first: no Store, no Delivery Optimization, just the extraction.
    # Requires wsl --install --from-file (WSL 2.4.4+); anything older falls to the online chain.
    $image = Complete-CachedDownload -Pending $script:WslImagePending -Destination $script:WslImagePath
    if ($image) {
        if (Test-CachedImageChecksum -Path $image -SumsUrl $script:WslImageSumsUrl) {
            Write-Host "Registering $DistroName from the cached image (wsl --install --from-file)..." -ForegroundColor Cyan
            $fromFile = Invoke-ProcessCapture -FilePath 'wsl.exe' -ArgumentList @('--install', '--from-file', $image, '--name', $DistroName, '--no-launch') -Label "Registering $DistroName from cached image"
            if ($fromFile.ExitCode -eq 0 -and (Test-WslDistroRegistered -DistroName $DistroName)) {
                Write-Host "$DistroName registered from the cached image (verified)." -ForegroundColor Green
                return $true
            }
            $blocker = Get-WslVmBlocker $fromFile.Output
            if ($blocker) {
                Write-Host "from-file registration did not finish (wsl exit $($fromFile.ExitCode)): $(Get-LastOutputLine $fromFile.Output)" -ForegroundColor Yellow
                Write-Host $blocker -ForegroundColor Yellow
                return $false
            }
            Write-Host "from-file registration did not finish (wsl exit $($fromFile.ExitCode)): $(Get-LastOutputLine $fromFile.Output) - falling back to the online install." -ForegroundColor Yellow
        }
        else {
            Write-Host "Cached image failed verification against Canonical's SHA256SUMS; deleting it and falling back to the online install." -ForegroundColor Yellow
            Remove-Item -LiteralPath $image -Force -ErrorAction SilentlyContinue
        }
    }

    $distroInstall = Invoke-ProcessCapture -FilePath 'wsl.exe' -ArgumentList @('--install', '-d', $DistroName, '--no-launch') -Label "Installing $DistroName (wsl --install)"
    if ($distroInstall.ExitCode -eq 0 -and (Test-WslDistroRegistered -DistroName $DistroName)) {
        return $true
    }
    $blocker = Get-WslVmBlocker $distroInstall.Output
    if ($blocker) {
        Write-Host "wsl --install did not finish (wsl exit $($distroInstall.ExitCode)): $(Get-LastOutputLine $distroInstall.Output)" -ForegroundColor Yellow
        Write-Host $blocker -ForegroundColor Yellow
        return $false
    }

    $distroInstall = Invoke-ProcessCapture -FilePath 'wsl.exe' -ArgumentList @('--install', $DistroName) -Label "Installing $DistroName (wsl --install, legacy syntax)"
    if ($distroInstall.ExitCode -eq 0 -and (Test-WslDistroRegistered -DistroName $DistroName)) {
        return $true
    }
    $blocker = Get-WslVmBlocker $distroInstall.Output
    if ($blocker) {
        Write-Host "wsl --install (legacy syntax) did not finish (wsl exit $($distroInstall.ExitCode)): $(Get-LastOutputLine $distroInstall.Output)" -ForegroundColor Yellow
        Write-Host $blocker -ForegroundColor Yellow
        return $false
    }

    Write-Host "WSL CLI distro install did not finish; trying Ubuntu 24.04 via winget..." -ForegroundColor Yellow
    if ((Install-WingetPackage 'Canonical.Ubuntu.2404' 'Ubuntu 24.04 LTS') -or (Get-Command ubuntu2404.exe -ErrorAction SilentlyContinue)) {
        if (Register-UbuntuDistro) {
            return $true
        }
        # The app alone is not the distro: Test-WslDistroRegistered still says no, so this is not
        # success (it used to return $true here, and step 0 reported a distro that did not exist).
        Write-Host "Ubuntu 24.04 app is installed, but WSL could not register it in this boot." -ForegroundColor Yellow
        return $false
    }

    Write-Host "$DistroName is not ready. Reboot if WSL was just enabled, then rerun 0-init-prereqs.bat." -ForegroundColor Yellow
    if (-not [string]::IsNullOrWhiteSpace($distroInstall.Output)) {
        Write-Host $distroInstall.Output.Trim() -ForegroundColor Yellow
    }
    return $false
}

function Invoke-ProcessCapture {
    # Runs a native command with its output captured, and a one-line live status while it runs
    # (nothing is drawn for the first second, so quick queries like `wsl -l -q` stay silent).
    # Before this it was Start-Process -Wait with redirected output: `wsl --install` and the
    # Ubuntu registration showed nothing at all for the minutes they take.
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,
        [string[]]$ArgumentList = @(),
        [string]$Label = ''
    )

    if (-not $Label) {
        $Label = ('Running {0} {1}' -f (Split-Path -Leaf $FilePath), ($ArgumentList -join ' ')).Trim()
        if ($Label.Length -gt 48) { $Label = $Label.Substring(0, 45) + '...' }
    }
    $r = Invoke-CommandWithStatus -Label $Label -FilePath $FilePath -ArgumentList $ArgumentList
    return [pscustomobject]@{
        ExitCode = $r.ExitCode
        Output   = "$($r.Output)`n$($r.Error)"
    }
}

function Set-DarkMode {
    # Turns Windows dark mode on for the current user without the Settings app.
    #
    # Unactivated Windows greys out Settings > Personalization, but the page only ever writes
    # two registry values, and nothing stops a script from writing them. The shipped dark.theme
    # is applied first through the Theme Manager COM API (the engine behind the Settings page
    # and behind double-clicking a .theme file), which repaints the desktop instantly - taskbar,
    # Start, Explorer, accent and wallpaper - and then the two values are written and re-read
    # explicitly, so a session with no desktop (PowerShell Direct, a service) still ends up dark
    # even when the theme engine could not run.
    #
    # Not `Start-Process dark.theme` / `rundll32 themecpl.dll,OpenThemeAction`: on this build
    # (26200, themecpl 26100.8117) that handler exits 0 after ~100 ms without applying anything,
    # from an elevated shell, from Explorer and from a scheduled task alike. The COM call is what
    # it was supposed to do, and it needs no Settings window closed afterwards.
    #
    # The wallpaper is Windows Spotlight (the background that changes to a new Bing photo by
    # itself, user's ask 2026-11-29). The theme applied is dark.theme plus `WindowsSpotlight=1`,
    # written to %LOCALAPPDATA%\PCSetup\dark-spotlight.theme: one theme, so dark mode and the
    # rotating background land in the same call. The stock spotlight.theme is Light, which is
    # why it is not used directly.
    #
    # Spotlight did NOT switch on while HKLM\...\Policies\...\CloudContent\DisableCloudOptimizedContent
    # = 1 was set: the theme applied, CurrentTheme changed, and DesktopSpotlight\Settings stayed
    # EnabledState=0 with SpotlightDisabledReason=0x66 - even with the stock spotlight.theme.
    # Removing that one value made the same call switch it on at once (EnabledState=1, wallpaper
    # = a DesktopSpotlight image). Measured on this PC (26300) on 2026-11-29; the value did not
    # come from anything in this repo. DisableWindowsConsumerFeatures, next to it, does not block
    # it and is left alone. The per-user DisableSpotlightCollectionOnDesktop (Win11Debloat's
    # -DisableDesktopSpotlight) is removed too.
    #
    # Check -> act -> verify: skipped when dark mode AND Spotlight are both already on, so a
    # re-run does not re-apply the theme. Returns $true when dark mode is on afterwards; a
    # Spotlight that would not switch on is a warning, not a failure (it is only the wallpaper).
    $personalizePath = 'Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
    $themesPath = 'Software\Microsoft\Windows\CurrentVersion\Themes'
    $spotlightPath = 'Software\Microsoft\Windows\CurrentVersion\DesktopSpotlight\Settings'
    $darkThemeFile = Join-Path $env:SystemRoot 'Resources\Themes\dark.theme'
    $themeFile = Join-Path $env:LOCALAPPDATA 'PCSetup\dark-spotlight.theme'
    $hkcu = [Microsoft.Win32.Registry]::CurrentUser

    function Get-SpotlightEnabled {
        $k = $hkcu.OpenSubKey($spotlightPath)
        if (-not $k) { return $false }
        try { return ($k.GetValue('EnabledState', 0) -eq 1) } finally { $k.Close() }
    }

    function Get-DarkModeState {
        $k = $hkcu.OpenSubKey($personalizePath)
        if (-not $k) { return @{ Apps = $null; System = $null } }
        try {
            return @{
                Apps   = $k.GetValue('AppsUseLightTheme', $null)
                System = $k.GetValue('SystemUsesLightTheme', $null)
            }
        }
        finally { $k.Close() }
    }

    $state = Get-DarkModeState
    if ($state.Apps -eq 0 -and $state.System -eq 0 -and (Get-SpotlightEnabled)) {
        Write-Host "Dark mode and Windows Spotlight wallpaper already on, skipping." -ForegroundColor Yellow
        return $true
    }

    # Policies that lock the Personalization pages independently of activation. None exist on a
    # fresh install; if one does, it is removed so the pages are as unlocked as the registry can
    # make them. The activation lock itself is not a registry setting and is not touched.
    $policyLocks = @(
        @{ Hive = 'HKCU'; Key = 'Software\Microsoft\Windows\CurrentVersion\Policies\ActiveDesktop'; Value = 'NoChangingWallPaper' },
        @{ Hive = 'HKLM'; Key = 'Software\Microsoft\Windows\CurrentVersion\Policies\ActiveDesktop'; Value = 'NoChangingWallPaper' },
        @{ Hive = 'HKCU'; Key = 'Software\Microsoft\Windows\CurrentVersion\Policies\System';        Value = 'NoDispBackgroundPage' },
        @{ Hive = 'HKCU'; Key = 'Software\Microsoft\Windows\CurrentVersion\Policies\System';        Value = 'NoDispAppearancePage' },
        @{ Hive = 'HKCU'; Key = 'Software\Microsoft\Windows\CurrentVersion\Policies\Explorer';      Value = 'NoThemesTab' },
        @{ Hive = 'HKCU'; Key = 'Software\Policies\Microsoft\Windows\Personalization';               Value = 'NoChangingColor' },
        @{ Hive = 'HKLM'; Key = 'Software\Policies\Microsoft\Windows\Personalization';               Value = 'NoChangingColor' },
        # These two keep Windows Spotlight off the desktop (see the header).
        @{ Hive = 'HKLM'; Key = 'Software\Policies\Microsoft\Windows\CloudContent';                  Value = 'DisableCloudOptimizedContent' },
        @{ Hive = 'HKCU'; Key = 'Software\Policies\Microsoft\Windows\CloudContent';                  Value = 'DisableSpotlightCollectionOnDesktop' }
    )
    foreach ($lock in $policyLocks) {
        $root = if ($lock.Hive -eq 'HKLM') { [Microsoft.Win32.Registry]::LocalMachine } else { $hkcu }
        $k = $root.OpenSubKey($lock.Key, $true)
        if (-not $k) { continue }
        try {
            if ($null -ne $k.GetValue($lock.Value, $null)) {
                $k.DeleteValue($lock.Value, $false)
                Write-Host "Removed personalization lock $($lock.Hive)\$($lock.Key)\$($lock.Value)" -ForegroundColor Yellow
            }
        }
        catch {
            Write-Host "Could not remove $($lock.Hive)\$($lock.Key)\$($lock.Value): $($_.Exception.Message)" -ForegroundColor Yellow
        }
        finally { $k.Close() }
    }

    # IThemeManager2 ({C1E8C83E-...}) on the "Windows Theme Manager 2 API" coclass in themeui.dll.
    # Undocumented; the vtable below is the layout ThemeTool/SecureUxTheme use, and every slot
    # before AddAndSelectTheme must stay in place for the call to land on the right method.
    # Verified on 26200: Init and GetThemeCount return 0 with a sane count, AddAndSelectTheme
    # switches CurrentTheme and the wallpaper within ~300 ms.
    if (-not ('PCSetup.ThemeManager' -as [type])) {
        Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace PCSetup {
    [ComImport, Guid("C1E8C83E-845D-4D95-81DB-E283FDFFC000"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IThemeManager2 {
        [PreserveSig] int Init(int flags);
        [PreserveSig] int InitAsync(IntPtr hwnd, int unk);
        [PreserveSig] int Refresh();
        [PreserveSig] int RefreshAsync(IntPtr hwnd, int unk);
        [PreserveSig] int RefreshComplete();
        [PreserveSig] int GetThemeCount(out int count);
        [PreserveSig] int GetTheme(int index, [MarshalAs(UnmanagedType.IUnknown)] out object theme);
        [PreserveSig] int IsThemeDisabled(int index, out int disabled);
        [PreserveSig] int GetCurrentTheme(out int index);
        [PreserveSig] int SetCurrentTheme(IntPtr hwnd, int index, int applyNow, int applyFlags, int packFlags);
        [PreserveSig] int GetCustomTheme(out int index);
        [PreserveSig] int GetDefaultTheme(out int index);
        [PreserveSig] int CreateThemePack(IntPtr hwnd, [MarshalAs(UnmanagedType.LPWStr)] string path, int packFlags);
        [PreserveSig] int CloneAndSetCurrentTheme(IntPtr hwnd, [MarshalAs(UnmanagedType.LPWStr)] string path, [MarshalAs(UnmanagedType.LPWStr)] out string newPath);
        [PreserveSig] int InstallThemePack(IntPtr hwnd, [MarshalAs(UnmanagedType.LPWStr)] string path, int unk, int packFlags, [MarshalAs(UnmanagedType.LPWStr)] out string newPath, [MarshalAs(UnmanagedType.IUnknown)] out object theme);
        [PreserveSig] int DeleteTheme([MarshalAs(UnmanagedType.LPWStr)] string path);
        [PreserveSig] int OpenTheme(IntPtr hwnd, [MarshalAs(UnmanagedType.LPWStr)] string path, int packFlags);
        [PreserveSig] int AddAndSelectTheme(IntPtr hwnd, [MarshalAs(UnmanagedType.LPWStr)] string path, int applyFlags, int packFlags);
    }
    [ComImport, Guid("9324DA94-50EC-4A14-A770-E90CA03E7C8F")]
    public class ThemeManagerClass {}
    public static class ThemeManager {
        // Returns the HRESULT; 0 means the theme engine accepted and applied the file.
        public static int ApplyThemeFile(string path) {
            IThemeManager2 m = (IThemeManager2)new ThemeManagerClass();
            int hr = m.Init(0);
            if (hr != 0) return hr;
            return m.AddAndSelectTheme(IntPtr.Zero, path, 0, 0);
        }
        [DllImport("user32.dll", CharSet = CharSet.Auto, SetLastError = true)]
        public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);
    }
}
'@
    }

    # Build dark-spotlight.theme from the shipped dark.theme: same colours and modes, plus the
    # Spotlight switch under [Control Panel\Desktop] (where spotlight.theme carries it).
    if (Test-Path -LiteralPath $darkThemeFile) {
        try {
            $text = [IO.File]::ReadAllText($darkThemeFile)
            $text = $text -replace '(?m)^WindowsSpotlight=.*\r?\n', ''
            $text = $text -replace '(?m)^(WallpaperStyle=.*?)\r?$', "`$1`r`nWindowsSpotlight=1"
            $text = $text -replace '(?m)^DisplayName=.*?\r?$', 'DisplayName=Dark (Windows spotlight)'
            if ($text -notmatch '(?m)^WindowsSpotlight=1') { throw 'no WallpaperStyle line in dark.theme to anchor WindowsSpotlight=1' }
            $null = New-Item -ItemType Directory -Path (Split-Path -Parent $themeFile) -Force
            [IO.File]::WriteAllText($themeFile, $text, [Text.Encoding]::Unicode)
        }
        catch {
            Write-Host "Could not build $themeFile ($($_.Exception.Message)); applying plain dark.theme." -ForegroundColor Yellow
            $themeFile = $darkThemeFile
        }
    }
    else {
        $themeFile = $darkThemeFile
    }

    # Act 1: apply the theme file. Verified by reading CurrentTheme back, not by the HRESULT.
    # The theme engine copies a theme from outside %SystemRoot% into
    # %LOCALAPPDATA%\Microsoft\Windows\Themes and records that copy, so the file NAME is compared.
    if (Test-Path -LiteralPath $themeFile) {
        Write-Host "Applying $themeFile..." -ForegroundColor Cyan
        try {
            $hr = [PCSetup.ThemeManager]::ApplyThemeFile($themeFile)
            if ($hr -ne 0) {
                Write-Host ("Theme engine refused the file (HRESULT 0x{0:X8}); falling back to the registry values." -f $hr) -ForegroundColor Yellow
            }
            $applied = $false
            $deadline = [DateTime]::UtcNow.AddSeconds(10)
            while ([DateTime]::UtcNow -lt $deadline) {
                $current = ''
                $k = $hkcu.OpenSubKey($themesPath)
                if ($k) {
                    try { $current = [string]$k.GetValue('CurrentTheme', '') } finally { $k.Close() }
                }
                $state = Get-DarkModeState
                # The copy is renamed "dark-spotlight (2).theme" when an older copy exists.
                $base = [IO.Path]::GetFileNameWithoutExtension($themeFile)
                if ($current -and [IO.Path]::GetFileNameWithoutExtension($current) -like "$base*" -and $state.Apps -eq 0 -and $state.System -eq 0) {
                    $applied = $true
                    break
                }
                Start-Sleep -Milliseconds 250
            }
            if ($applied) {
                Write-Host "Theme applied; desktop switched to dark." -ForegroundColor Green
            }
            elseif ($hr -eq 0) {
                Write-Host "Theme engine returned OK but CurrentTheme did not change within 10s; falling back to the registry values." -ForegroundColor Yellow
            }
        }
        catch {
            Write-Host "Theme engine unavailable ($($_.Exception.Message)); falling back to the registry values." -ForegroundColor Yellow
        }
    }
    else {
        Write-Host "$themeFile not found; setting dark mode through the registry only." -ForegroundColor Yellow
    }

    # Act 2: write the two values the Settings page would have written. Harmless when the theme
    # already did it; decisive when it could not run.
    $k = $hkcu.CreateSubKey($personalizePath)
    if (-not $k) { throw "CreateSubKey returned null for HKCU\$personalizePath" }
    try {
        $k.SetValue('AppsUseLightTheme', 0, [Microsoft.Win32.RegistryValueKind]::DWord)
        $k.SetValue('SystemUsesLightTheme', 0, [Microsoft.Win32.RegistryValueKind]::DWord)
    }
    finally { $k.Close() }

    # Tell running apps the colour set changed (this is what Settings broadcasts); without it the
    # taskbar and open Explorer windows keep their old colours until they restart.
    try {
        $result = [UIntPtr]::Zero
        [void][PCSetup.ThemeManager]::SendMessageTimeout([IntPtr]0xffff, 0x1A, [UIntPtr]::Zero, 'ImmersiveColorSet', 2, 5000, [ref]$result)
    }
    catch {
        Write-Host "WM_SETTINGCHANGE broadcast failed: $($_.Exception.Message)" -ForegroundColor Yellow
    }

    # Spotlight switches on a moment after the theme lands; give it up to 15 s.
    $spotlightOn = $false
    $deadline = [DateTime]::UtcNow.AddSeconds(15)
    while ([DateTime]::UtcNow -lt $deadline) {
        if (Get-SpotlightEnabled) { $spotlightOn = $true; break }
        Start-Sleep -Milliseconds 500
    }
    if ($spotlightOn) {
        Write-Host "Windows Spotlight wallpaper on (a new photo appears by itself)." -ForegroundColor Green
    }
    else {
        $reason = ''
        $k = $hkcu.OpenSubKey($spotlightPath)
        if ($k) { try { $reason = '{0:X}' -f [int]$k.GetValue('SpotlightDisabledReason', 0) } finally { $k.Close() } }
        Write-Host "Windows Spotlight wallpaper did not switch on (SpotlightDisabledReason=0x$reason); choose it in Settings > Personalization > Background. Continuing." -ForegroundColor Yellow
    }

    # Verify by reading back, not by trusting the calls above.
    $state = Get-DarkModeState
    if ($state.Apps -eq 0 -and $state.System -eq 0) {
        Write-Host "Dark mode on: AppsUseLightTheme=0, SystemUsesLightTheme=0." -ForegroundColor Green
        return $true
    }
    Write-Host "Dark mode NOT on after writing: AppsUseLightTheme=$($state.Apps), SystemUsesLightTheme=$($state.System)." -ForegroundColor Red
    return $false
}

function Set-PerformancePowerNoSleep {
    # Best performance, never sleep, screen still turns off (user's ask 2026-11-29: leave the PC
    # alone and let it work unattended). Screen off after 10 min plugged in / 5 on battery, sleep
    # and hibernate never on either. Critical-battery action is not touched.
    #
    # Which "high performance" depends on the machine:
    # - Modern Standby (S0 low power idle, every recent laptop incl. this one): Windows offers
    #   only the Balanced plan - `powercfg /list` hides any other even after
    #   `powercfg /duplicatescheme`, and the Settings Power mode slider disappears if one is
    #   forced active. The supported Windows 11 equivalent is that slider, "Power mode: Best
    #   performance" = overlay ded574b5-45a0-4f42-8737-46345c09c238. PowerSetActiveOverlayScheme
    #   (powrprof, what Settings calls) sets it for the CURRENT power source only. The stored
    #   ActiveOverlay{Ac,Dc}PowerScheme values under HKLM\...\Power\User\PowerSchemes cannot be
    #   written instead: that key grants Administrators only ReadKey (SYSTEM owns it), measured
    #   2026-11-29. So the other source is read and reported; a run on that source sets it.
    # - Anything else (desktops with S3): the High performance plan (SCHEME_MIN) is activated,
    #   duplicated from 8c5e7fda-... first if the image does not carry it.
    # 2-setup-windows.bat runs later and still caps CPU at 90 % in every plan (overheating).
    # Check -> act -> verify; returns $true when everything read back as set.
    $ok = $true
    if (-not ('PCSetup.Power' -as [type])) {
        Add-Type -Namespace PCSetup -Name Power -MemberDefinition @'
[DllImport("powrprof.dll")] public static extern uint PowerSetActiveOverlayScheme(Guid overlay);
[DllImport("powrprof.dll")] public static extern uint PowerGetEffectiveOverlayScheme(out Guid overlay);
[DllImport("powrprof.dll")] public static extern bool GetPwrCapabilities(byte[] caps);
[DllImport("kernel32.dll")] public static extern bool GetSystemPowerStatus(byte[] status);
'@
    }
    # SYSTEM_POWER_CAPABILITIES.AoAc (Modern Standby) is the BOOLEAN at byte offset 20.
    $caps = New-Object byte[] 128
    $modernStandby = [PCSetup.Power]::GetPwrCapabilities($caps) -and $caps[20] -ne 0
    $bestPerformance = [guid]'ded574b5-45a0-4f42-8737-46345c09c238'
    $highPerformance = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'

    if (-not $modernStandby) {
        $active = (powercfg /getactivescheme) -join ' '
        if ($active -notmatch $highPerformance) {
            powercfg /setactive SCHEME_MIN 2>$null | Out-Null
            $active = (powercfg /getactivescheme) -join ' '
            if ($active -notmatch $highPerformance -and $active -notmatch '\(High performance\)') {
                $dup = (powercfg /duplicatescheme $highPerformance) -join ' '
                if ($dup -match '([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})') {
                    powercfg /setactive $Matches[1] | Out-Null
                    $active = (powercfg /getactivescheme) -join ' '
                    $highPerformance = $Matches[1]
                }
            }
        }
        if ($active -match $highPerformance) { Write-Host "Power plan: High performance." -ForegroundColor Green }
        else { Write-Host "Power plan: could not activate High performance ($active)." -ForegroundColor Red; $ok = $false }
    }
    else {
        Write-Host "Modern Standby machine: keeping the Balanced plan (the only one Windows allows) with Power mode = Best performance." -ForegroundColor Cyan
    }

    # Power mode slider -> Best performance for the current power source (only meaningful under
    # Balanced, so only checked on Modern Standby machines).
    if ($modernStandby) {
        $hr = [PCSetup.Power]::PowerSetActiveOverlayScheme($bestPerformance)
        $effective = [guid]::Empty
        [void][PCSetup.Power]::PowerGetEffectiveOverlayScheme([ref]$effective)
        # SYSTEM_POWER_STATUS.ACLineStatus is byte 0: 1 = plugged in.
        $ps = New-Object byte[] 12
        $onAc = [PCSetup.Power]::GetSystemPowerStatus($ps) -and $ps[0] -eq 1
        if ($hr -eq 0 -and $effective -eq $bestPerformance) {
            Write-Host "Power mode: Best performance ($(if ($onAc) { 'plugged in' } else { 'on battery' }))." -ForegroundColor Green
        }
        else {
            Write-Host ("Power mode: Best performance did not stick (rc {0}, effective {1})." -f $hr, $effective) -ForegroundColor Red
            $ok = $false
        }
        $other = if ($onAc) { 'ActiveOverlayDcPowerScheme' } else { 'ActiveOverlayAcPowerScheme' }
        $otherMode = ''
        $k = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes')
        if ($k) { try { $otherMode = [string]$k.GetValue($other, '') } finally { $k.Close() } }
        if ($otherMode -ne "$bestPerformance") {
            Write-Host "Power mode $(if ($onAc) { 'on battery' } else { 'plugged in' }) is still not Best performance: Windows only lets it be set for the current power source. Re-run step 0 on that source, or pick it in Settings > System > Power." -ForegroundColor Yellow
        }
    }

    # Timeouts in minutes on the active plan: screen off yes, sleep/hibernate never.
    $timeouts = @(
        @{ Args = 'monitor-timeout';   Sub = 'SUB_VIDEO'; Setting = 'VIDEOIDLE';     Ac = 10; Dc = 5 },
        @{ Args = 'standby-timeout';   Sub = 'SUB_SLEEP'; Setting = 'STANDBYIDLE';   Ac = 0;  Dc = 0 },
        @{ Args = 'hibernate-timeout'; Sub = 'SUB_SLEEP'; Setting = 'HIBERNATEIDLE'; Ac = 0;  Dc = 0 }
    )
    foreach ($t in $timeouts) {
        powercfg /change "$($t.Args)-ac" $t.Ac | Out-Null
        powercfg /change "$($t.Args)-dc" $t.Dc | Out-Null
        # The last two hex values of /query are the current AC and DC index (in seconds); the
        # labels around them are localized, the numbers are not.
        $hex = @([regex]::Matches(((powercfg /query SCHEME_CURRENT $t.Sub $t.Setting) -join ' '), '0x[0-9a-fA-F]+') | ForEach-Object { [Convert]::ToInt64($_.Value, 16) })
        if ($hex.Count -ge 2 -and $hex[-2] -eq $t.Ac * 60 -and $hex[-1] -eq $t.Dc * 60) {
            $label = if ($t.Ac -eq 0) { 'never' } else { "$($t.Ac) min plugged in / $($t.Dc) min on battery" }
            Write-Host "$($t.Args): $label." -ForegroundColor Green
        }
        else {
            Write-Host "$($t.Args) did not read back as AC $($t.Ac) / DC $($t.Dc) min." -ForegroundColor Red
            $ok = $false
        }
    }
    return $ok
}

function Add-SoundDesktopShortcut {
    # "Sound" on the desktop: opens the classic Sound dialog (playback/recording devices). This is
    # the user's own Sound.lnk, copied byte for byte (2026-11-29). It was made by dragging the item
    # out of Control Panel, so it is not a file shortcut: 146 bytes, no target path, only a shell
    # ID list (Control Panel {26EE0668-A00A-44D7-9371-BEB064C98683} -> Sound
    # {F2DDFC82-8F12-4CDD-B7DC-D4FE1425AA4D}). Nothing in it names a user, drive or path, so the
    # same bytes work on any machine. Script 5 later moves the Desktop and carries it along.
    # Check -> act -> verify: an existing Sound.lnk is left alone (identical or the user's own).
    $bytes = [Convert]::FromBase64String('TAAAAAEUAgAAAAAAwAAAAAAAAEaBAAgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAEAAFAAfcGgG7iYKoNdEk3G+sGTJhoMMAAEAhCHeOQAAAAAeAHGAAAAAAAAAAAAAAIL83fISj91Mt9zU/hQlqk0AAAAAAAA=')
    $desktop = [Environment]::GetFolderPath('Desktop')
    if (-not $desktop) {
        Write-Host "No Desktop folder for this account; Sound shortcut skipped." -ForegroundColor Yellow
        return $true
    }
    $path = Join-Path $desktop 'Sound.lnk'
    if (Test-Path -LiteralPath $path) {
        Write-Host "Sound shortcut already on the desktop, left alone." -ForegroundColor Yellow
        return $true
    }
    [IO.File]::WriteAllBytes($path, $bytes)
    $written = [IO.File]::ReadAllBytes($path)
    if ([Convert]::ToBase64String($written) -eq [Convert]::ToBase64String($bytes)) {
        Write-Host "Sound shortcut added to the desktop ($path)." -ForegroundColor Green
        return $true
    }
    Write-Host "Sound shortcut did not read back as written ($path)." -ForegroundColor Red
    return $false
}

function Enable-PCSetupGitHooks {
    # core.hooksPath = .githooks in every PCSetup checkout found (see the call site). Check -> act
    # -> verify per checkout; a checkout that already has it is left alone. Returns $true.
    $candidates = @(
        (Split-Path -Parent $PSScriptRoot),
        (Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'PCSetup')
    )
    if ($env:PCSETUP_DOCUMENTS) { $candidates += (Join-Path $env:PCSETUP_DOCUMENTS 'PCSetup') }
    $seen = @{}
    foreach ($repo in $candidates) {
        if (-not $repo) { continue }
        $key = $repo.TrimEnd('\').ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        if (-not (Test-Path -LiteralPath (Join-Path $repo '.git'))) { continue }
        if (-not (Test-Path -LiteralPath (Join-Path $repo '.githooks\pre-commit'))) { continue }
        $current = (& git -C $repo config --local core.hooksPath 2>$null)
        if ($current -eq '.githooks') {
            Write-Host "git hooks: already on in $repo" -ForegroundColor DarkGray
            continue
        }
        & git -C $repo config --local core.hooksPath .githooks 2>$null
        if ((& git -C $repo config --local core.hooksPath 2>$null) -eq '.githooks') {
            Write-Host "git hooks: turned on in $repo (pre-commit stamps .v)" -ForegroundColor Green
        }
        else {
            Write-Host "git hooks: could not set core.hooksPath in $repo; run: git -C `"$repo`" config core.hooksPath .githooks" -ForegroundColor Yellow
        }
    }
    return $true
}

function Set-DeliveryOptimizationHttpOnly {
    # Delivery Optimization download mode 0 = plain HTTP from Microsoft, no peer lookup. Every
    # store-backed download in this setup goes through DO (the Ubuntu distro from wsl --install,
    # msstore winget packages such as the NVIDIA App, Windows Update payloads), and in "LAN"
    # mode DO first looks for peers - on a NAT VM or a home network that finds nothing and only
    # delays the start of each download. The policy value outranks the Settings toggle, is
    # machine-wide, and is simply "no peer sharing" - fine to leave on a personal PC.
    # Check -> act -> verify (read back); DoSvc is restarted so it picks the policy up now.
    $keyPath = 'SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization'
    $hklm = [Microsoft.Win32.Registry]::LocalMachine
    $read = {
        $k = $hklm.OpenSubKey($keyPath)
        if (-not $k) { return $null }
        try { return $k.GetValue('DODownloadMode', $null) } finally { $k.Close() }
    }
    if ((& $read) -eq 0) {
        Write-Host "Delivery Optimization already HTTP-only (DODownloadMode=0), skipping..." -ForegroundColor Yellow
        return $true
    }
    $k = $hklm.CreateSubKey($keyPath)
    if (-not $k) { throw "CreateSubKey returned null for HKLM\$keyPath" }
    try { $k.SetValue('DODownloadMode', 0, [Microsoft.Win32.RegistryValueKind]::DWord) } finally { $k.Close() }
    if ((& $read) -ne 0) {
        Write-Host "DODownloadMode did not read back as 0." -ForegroundColor Red
        return $false
    }
    $svc = Get-Service -Name DoSvc -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -eq 'Running') {
        try { Restart-Service -Name DoSvc -Force -ErrorAction Stop } catch { Write-Host "DoSvc restart skipped: $($_.Exception.Message)" -ForegroundColor Yellow }
    }
    $effective = try { (Get-DOConfig -ErrorAction Stop).DownloadMode } catch { 'n/a' }
    Write-Host "Delivery Optimization set to HTTP-only (DODownloadMode=0, effective mode: $effective)." -ForegroundColor Green
    return $true
}

function Test-WindowsFeatureEnabled {
    param([string]$FeatureName)

    $feature = Get-WindowsOptionalFeature -Online -FeatureName $FeatureName -ErrorAction SilentlyContinue
    return ($feature -and $feature.State -eq 'Enabled')
}

function Test-WindowsFeatureAvailable {
    # $false when this Windows edition has no such feature at all. Get-WindowsOptionalFeature
    # returns nothing for it and DISM fails with 0x800F080C "unknown feature" - which is what
    # Microsoft-Hyper-V-All does on Windows 11 Home. Nobody can "enable it manually" there.
    param([string]$FeatureName)

    $feature = Get-WindowsOptionalFeature -Online -FeatureName $FeatureName -ErrorAction SilentlyContinue
    return [bool]$feature
}

function Get-WindowsEditionName {
    try { (Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).Caption } catch { 'this Windows edition' }
}

function Find-FeaturePayloadSource {
    # Windows install media (the ISO still attached to a VM, the USB stick still in a fresh PC)
    # carries feature payloads under sources\sxs. Pointing DISM at it with /Source /LimitAccess
    # skips Windows Update entirely: .NET 3.5 enables in well under a minute instead of queueing
    # behind the first-boot update scan and a 68 MB Delivery Optimization download. Returns the
    # sxs folder holding a file matching $Pattern, or '' when no media is present.
    param(
        [Parameter(Mandatory)][string]$Pattern,
        [string[]]$Roots = @()
    )
    if (-not $Roots) {
        $Roots = @([IO.DriveInfo]::GetDrives() |
            Where-Object { $_.IsReady -and @('CDRom', 'Removable', 'Fixed') -contains "$($_.DriveType)" } |
            ForEach-Object { $_.RootDirectory.FullName })
    }
    foreach ($root in $Roots) {
        # Test-Path on a drive letter that does not exist (or a card reader with no card) is an
        # error, and under $ErrorActionPreference = 'Stop' it would abort the whole scan.
        try {
            # [IO.Path]::Combine, not Join-Path: Join-Path validates the drive and throws on a
            # letter that is not mounted right now.
            $sxs = [IO.Path]::Combine($root, 'sources\sxs')
            if (-not (Test-Path -LiteralPath $sxs -ErrorAction SilentlyContinue)) { continue }
            $hit = Get-ChildItem -LiteralPath $sxs -Filter $Pattern -File -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($hit) { return $sxs }
        }
        catch { }
    }
    return ''
}

function Start-WindowsFeatureEnable {
    # Kicks off `dism /Enable-Feature` in the background and returns a handle for
    # Enable-WindowsFeature -Started, or $null when the feature is already on. The setup keeps
    # installing while DISM waits in the Windows Update queue; nothing here needs .NET 3.5, so
    # the only hard constraint is that the job is collected before the next DISM call (two
    # CBS operations cannot run at once), which is what the WSL section does.
    param(
        [Parameter(Mandatory)][string]$FeatureName,
        [string]$DisplayName = $FeatureName,
        [string]$Source = ''
    )
    if (Test-WindowsFeatureEnabled $FeatureName) {
        Write-Host "$DisplayName already enabled, skipping..." -ForegroundColor Yellow
        return $null
    }
    if (-not (Test-WindowsFeatureAvailable $FeatureName)) {
        Write-Host "$DisplayName is not available on $(Get-WindowsEditionName); skipping." -ForegroundColor Yellow
        return $null
    }
    $extra = if ($Source) { @("/Source:$Source", '/LimitAccess') } else { @() }
    $how = if ($Source) { "from $Source" } else { 'through Windows Update' }
    Write-Host "Enabling Windows feature: $DisplayName ($FeatureName) in the background, $how - the rest of the setup continues meanwhile." -ForegroundColor Cyan
    $job = Start-CommandCapture -Label ("Enabling $DisplayName" + $(if ($Source) { ' from media' } else { '' })) -FilePath 'dism.exe' `
        -ArgumentList (@('/Online', '/Enable-Feature', "/FeatureName:$FeatureName", '/All', '/NoRestart') + $extra) `
        -WatchProcess @('TiWorker', 'TrustedInstaller') `
        -WatchService @('wuauserv', 'DoSvc', 'BITS', 'TrustedInstaller') `
        -ActivityLog (Join-Path $env:SystemRoot 'Logs\DISM\dism.log') `
        -GrowthLog (Join-Path $env:SystemRoot 'Logs\CBS\CBS.log')
    return @{ Job = $job; Extra = $extra; Source = $Source }
}

function Enable-WindowsFeature {
    # Check -> act (with a live status line) -> verify. Returns 'AlreadyEnabled', 'NotAvailable'
    # (this edition has no such feature - Hyper-V on Home), 'Enabled', 'RebootRequired' or
    # 'Failed'; the caller decides how bad 'Failed' is. With -Source the
    # first attempt reads the payload from install media (/LimitAccess: never Windows Update);
    # if that attempt does not verify - wrong build on the media, unreadable drive - the same
    # enable is retried the normal way through Windows Update before reporting a failure.
    # With -Started (from Start-WindowsFeatureEnable) the first attempt is the job already
    # running: the status line attaches to it if it is still going, otherwise its result is
    # just read. $null for -Started means "nothing was started" and the normal path runs.
    param(
        [Parameter(Mandatory)][string]$FeatureName,
        [string]$DisplayName = $FeatureName,
        [string]$Source = '',
        [hashtable]$Started = $null
    )
    $attempts = @()
    if ($Started) {
        $attempts += @{ Label = $Started.Job.Label; Extra = $Started.Extra; Job = $Started.Job }
        if ($Started.Extra.Count -gt 0) { $attempts += @{ Label = "Enabling $DisplayName"; Extra = @(); Job = $null } }
    }
    else {
        if (Test-WindowsFeatureEnabled $FeatureName) {
            Write-Host "$DisplayName already enabled, skipping..." -ForegroundColor Yellow
            return 'AlreadyEnabled'
        }
        if (-not (Test-WindowsFeatureAvailable $FeatureName)) {
            Write-Host "$DisplayName is not available on $(Get-WindowsEditionName); skipping." -ForegroundColor Yellow
            return 'NotAvailable'
        }
        Write-Host "Enabling Windows feature: $DisplayName ($FeatureName)" -ForegroundColor Cyan
        if ($Source) { $attempts += @{ Label = "Enabling $DisplayName from media"; Extra = @("/Source:$Source", '/LimitAccess'); Job = $null } }
        $attempts += @{ Label = "Enabling $DisplayName"; Extra = @(); Job = $null }
    }
    foreach ($attempt in $attempts) {
        if ($attempt.Job) {
            $sinceStart = '{0:0}s' -f $attempt.Job.Clock.Elapsed.TotalSeconds
            if (Test-CommandCaptureRunning -Job $attempt.Job) {
                Write-Host "$DisplayName is still enabling in the background (running for $sinceStart); waiting for it..." -ForegroundColor Cyan
            }
            else {
                Write-Host "$DisplayName finished enabling in the background ($sinceStart); checking the result..." -ForegroundColor Cyan
            }
            $r = Wait-CommandWithStatus -Job $attempt.Job
        }
        else {
            if ($attempt.Extra.Count -gt 0) {
                Write-Host "  payload source: $Source (Windows Update not contacted)" -ForegroundColor Cyan
            }
            $status = @{
                Label        = $attempt.Label
                FilePath     = 'dism.exe'
                ArgumentList = @('/Online', '/Enable-Feature', "/FeatureName:$FeatureName", '/All', '/NoRestart') + $attempt.Extra
                WatchProcess = @('TiWorker', 'TrustedInstaller')
                WatchService = @('wuauserv', 'DoSvc', 'BITS', 'TrustedInstaller')
                ActivityLog  = (Join-Path $env:SystemRoot 'Logs\DISM\dism.log')
                GrowthLog    = (Join-Path $env:SystemRoot 'Logs\CBS\CBS.log')
            }
            $r = Invoke-CommandWithStatus @status
        }
        $elapsed = '{0:0}s' -f $r.Elapsed.TotalSeconds
        if (Test-WindowsFeatureEnabled $FeatureName) {
            Write-Host "$DisplayName enabled (verified, $elapsed)." -ForegroundColor Green
            return 'Enabled'
        }
        $state = (Get-WindowsOptionalFeature -Online -FeatureName $FeatureName -ErrorAction SilentlyContinue).State
        if ($r.ExitCode -eq 3010 -or "$state" -match 'Pending') {
            Write-Host "$DisplayName enabled, reboot required (state: $state, $elapsed)." -ForegroundColor Yellow
            return 'RebootRequired'
        }
        $lastLine = ($r.Output -split "`r?`n" | Where-Object { $_ -match '\S' -and $_ -notmatch '^\s*\[' } | Select-Object -Last 1)
        if ($attempt.Extra.Count -gt 0) {
            Write-Host "  media source did not work (dism exit $($r.ExitCode), $elapsed): $lastLine - retrying through Windows Update." -ForegroundColor Yellow
            continue
        }
        Write-Host "$DisplayName NOT enabled: dism exit $($r.ExitCode), state '$state', $elapsed. $lastLine $($r.Error)".Trim() -ForegroundColor Red
        return 'Failed'
    }
}

function Enable-WslPrerequisites {
    param([string]$DistroName = 'Ubuntu-24.04')

    Write-Host "Checking WSL prerequisites for Cloudflare console routes..." -ForegroundColor Cyan
    $requiresReboot = $false

    foreach ($featureName in @('Microsoft-Windows-Subsystem-Linux', 'VirtualMachinePlatform', 'HypervisorPlatform', 'Microsoft-Hyper-V-All')) {
        $result = Enable-WindowsFeature -FeatureName $featureName
        if ($result -eq 'AlreadyEnabled') { continue }
        if ($result -eq 'NotAvailable') {
            # Windows 11 Home has no Hyper-V at all; WSL2 there runs on VirtualMachinePlatform,
            # so this is informational, not something to enable by hand after a reboot.
            if ($featureName -eq 'Microsoft-Hyper-V-All') {
                Write-Host "  (WSL2 does not need Hyper-V on this edition; VirtualMachinePlatform covers it.)" -ForegroundColor Yellow
            }
            continue
        }
        if ($result -eq 'Failed') {
            Write-Host "Failed to enable $featureName. Enable it manually, reboot, then rerun 0-init-prereqs.bat." -ForegroundColor Red
            $script:Failures.Add("Windows feature $featureName")
            continue
        }

        $requiresReboot = $true
    }

    if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) {
        Write-Host "wsl.exe is not available yet. Reboot Windows, then rerun 0-init-prereqs.bat." -ForegroundColor Yellow
        if ($requiresReboot) { Set-RebootRequiredFlag } else { $script:Failures.Add('wsl.exe missing with no reboot pending') }
        return
    }

    $wslStatus = Invoke-ProcessCapture -FilePath 'wsl.exe' -ArgumentList @('--status')
    if ($wslStatus.Output -match 'not installed') {
        # Cached Microsoft installer first (prefetched at the top of the run, signature checked);
        # winget + wsl --install only when there is none or it does not take. The MSI itself
        # needs no reboot - only the features do, and the loop above already tracked those.
        $installedFromCache = $false
        $msiPath = Complete-CachedDownload -Pending $script:WslMsiPending -Destination $script:WslMsiPath
        if ($msiPath) {
            if (Test-CachedMsiSignature $msiPath) {
                Write-Host "Installing WSL from the cached installer $msiPath..." -ForegroundColor Cyan
                $msiRun = Invoke-CommandWithStatus -Label 'Installing WSL (msi)' -FilePath 'msiexec.exe' -ArgumentList @('/i', $msiPath, '/quiet', '/norestart') -WatchProcess @('msiexec') -WatchService @('msiserver')
                $wslStatus = Invoke-ProcessCapture -FilePath 'wsl.exe' -ArgumentList @('--status')
                if ($wslStatus.Output -notmatch 'not installed') {
                    Write-Host ("WSL installed from the cached installer (verified, msiexec exit {0}, {1:0}s)." -f $msiRun.ExitCode, $msiRun.Elapsed.TotalSeconds) -ForegroundColor Green
                    $installedFromCache = $true
                }
                else {
                    Write-Host "Cached installer did not take (msiexec exit $($msiRun.ExitCode)); using the online path." -ForegroundColor Yellow
                }
            }
            else {
                Write-Host "Cached WSL installer failed the Microsoft signature check; deleting it and using the online path." -ForegroundColor Yellow
                Remove-Item -LiteralPath $msiPath -Force -ErrorAction SilentlyContinue
            }
        }
        Ensure-HypervisorBoot
        if (-not $installedFromCache) {
            Install-WingetPackage 'Microsoft.WSL' 'Windows Subsystem for Linux' | Out-Null

            Write-Host "Installing WSL platform files..." -ForegroundColor Cyan
            $wslInstall = Invoke-ProcessCapture -FilePath 'wsl.exe' -ArgumentList @('--install', '--no-distribution') -Label 'Installing WSL (wsl --install --no-distribution)'
            if ($wslInstall.ExitCode -ne 0) {
                Write-Host "WSL --no-distribution install did not finish; trying default WSL install..." -ForegroundColor Yellow
                $wslInstall = Invoke-ProcessCapture -FilePath 'wsl.exe' -ArgumentList @('--install') -Label 'Installing WSL (wsl --install)'
                if ($wslInstall.ExitCode -ne 0) {
                    Write-Host "WSL platform install did not finish. Reboot Windows, then run: wsl --install" -ForegroundColor Yellow
                    if (-not [string]::IsNullOrWhiteSpace($wslInstall.Output)) {
                        Write-Host $wslInstall.Output.Trim() -ForegroundColor Yellow
                    }
                }
            }
            $requiresReboot = $true
            $wslStatus = Invoke-ProcessCapture -FilePath 'wsl.exe' -ArgumentList @('--status')
        }
    }

    if ($wslStatus.Output -match 'virtualization is not enabled|Virtual Machine Platform') {
        Ensure-HypervisorBoot
        Write-Host "WSL2 is installed but cannot start in this boot. Reboot Windows, then rerun 0-init-prereqs.bat." -ForegroundColor Yellow
        $requiresReboot = $true
    }

    if ($requiresReboot) {
        Write-Host "WSL prerequisites were changed. Reboot Windows before installing the Cloudflare console stack." -ForegroundColor Yellow
        # A pending reboot is not a failure: the flag makes remote-call.ps1 reboot and resume.
        Set-RebootRequiredFlag
        return
    }

    # No reboot pending, so WSL had every chance in this boot: the distro must exist now. Script 2
    # (Claude Code in WSL) and the Cloudflare console rely on it. This used to be yellow text only,
    # and step 0 exited 0 on a machine with no Ubuntu.
    if (-not (Test-WslDistroRegistered -DistroName $DistroName)) {
        Install-WslDistro -DistroName $DistroName | Out-Null
    }
    if (Test-WslDistroRegistered -DistroName $DistroName) {
        Write-Host "WSL distro $DistroName is registered (verified)." -ForegroundColor Green
    }
    else {
        Write-Host "WSL distro $DistroName is NOT registered after this run." -ForegroundColor Red
        $script:Failures.Add("WSL distro $DistroName")
    }
}

function Set-RebootRequiredFlag {
    # remote-call.ps1 reads this, reboots and resumes the setup at logon (task PCSetup-resume).
    # Without it, four runs in a row on 2026-11-17/18 skipped Ubuntu and nobody knew why - so a
    # flag that could not be written is a failure, not an empty catch.
    try { Set-Content -LiteralPath $script:RebootFlagPath -Value (Get-Date -Format o) -Encoding ASCII -ErrorAction Stop } catch { }
    if (-not (Test-Path -LiteralPath $script:RebootFlagPath)) {
        Write-Host "Could not write $($script:RebootFlagPath); the automatic reboot + resume will not happen." -ForegroundColor Red
        $script:Failures.Add('reboot-required flag')
    }
}

$script:Failures = New-Object System.Collections.Generic.List[string]

# Set again by Enable-WslPrerequisites only when this run still needs a reboot.
$script:RebootFlagPath = Join-Path $env:ProgramData 'PCSetup\reboot-required.flag'
$null = New-Item -ItemType Directory -Path (Split-Path -Parent $script:RebootFlagPath) -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $script:RebootFlagPath -Force -ErrorAction SilentlyContinue
if (Test-Path -LiteralPath $script:RebootFlagPath) {
    # A stale flag would make remote-call.ps1 reboot for nothing at the end of this run.
    Write-Host "Could not remove the old $($script:RebootFlagPath)." -ForegroundColor Red
    $script:Failures.Add('stale reboot-required flag')
}

Write-Host "Starting PCSetup prerequisite initialization..." -ForegroundColor Cyan
# A click inside the window must not be able to pause an unattended run (QuickEdit selection
# blocks all output until Esc). The console is shared by every script run-all calls.
if (Disable-ConsoleQuickEdit) { Write-Host "Console QuickEdit disabled for this run (a stray click can no longer pause it)." -ForegroundColor DarkGray }
Ensure-GetFileHashCommand

# Dark mode first, before anything downloads: it is instant and the rest of the run then
# happens on a dark desktop. Not a throw - a cosmetic failure must not stop the toolchain,
# but it is recorded and the script exits 1 at the end so run-all reports it.
if ($env:PCSETUP_CI -eq '1') {
    Write-Host "SKIP: CI mode - skipping dark mode (Server Core has no theme engine or desktop)." -ForegroundColor Yellow
}
elseif (-not (Invoke-Logged 'Dark mode' { Set-DarkMode })) {
    $script:Failures.Add('Dark mode could not be turned on (see above)')
}

# Best performance, never sleep (screen still turns off), so the run - and the PC afterwards -
# can be left alone. Before the downloads, so a long step 0 cannot be interrupted by sleep.
if ($env:PCSETUP_CI -eq '1') {
    Write-Host "SKIP: CI mode - skipping power settings (container)." -ForegroundColor Yellow
}
elseif (-not (Invoke-Logged 'Power settings' { Set-PerformancePowerNoSleep })) {
    $script:Failures.Add('Power settings (best performance / never sleep) did not stick (see above)')
}

if ($env:PCSETUP_CI -eq '1') {
    Write-Host "SKIP: CI mode - skipping the Sound desktop shortcut (no desktop session)." -ForegroundColor Yellow
}
elseif (-not (Invoke-Logged 'Sound shortcut' { Add-SoundDesktopShortcut })) {
    $script:Failures.Add('Sound desktop shortcut could not be created (see above)')
}

# Before the first download: stop Delivery Optimization from hunting for peers ahead of every
# store-backed download. Tuning, not a prerequisite - a machine that refuses the policy write
# gets a warning, not a failed step 0.
if ($env:PCSETUP_CI -eq '1') {
    Write-Host "SKIP: CI mode - skipping Delivery Optimization tuning (no DoSvc on Server Core)." -ForegroundColor Yellow
}
elseif (-not (Invoke-Logged 'Delivery Optimization' { Set-DeliveryOptimizationHttpOnly })) {
    Write-Host "Delivery Optimization could not be set to HTTP-only; continuing (downloads may start slower)." -ForegroundColor Yellow
}

# .NET Framework 3.5 starts NOW, in the background, and is collected just before the WSL
# features (the next DISM call). On a fresh install DISM has no local payload and waits in the
# Windows Update queue for minutes - that wait now overlaps with everything installed below
# instead of blocking it. Install media still attached (VM ISO, USB stick) carries the payload
# and is used when present, which makes it seconds instead. Nothing in this setup needs 3.5;
# it stays a warning when it cannot be enabled.
$netfxSource = ''
$netfxPending = $null
try {
    $netfxSource = Find-FeaturePayloadSource -Pattern '*netfx3*.cab'
    if ($netfxSource) {
        Write-Host "Install media found at $netfxSource - .NET Framework 3.5 will be enabled from it." -ForegroundColor Cyan
    }
    else {
        Write-Host "No install media with sources\sxs found; .NET Framework 3.5 comes from Windows Update in the background (attach the Windows ISO/USB to make it instant)." -ForegroundColor Yellow
    }
    $netfxPending = Start-WindowsFeatureEnable -FeatureName 'NetFx3' -DisplayName '.NET Framework 3.5' -Source $netfxSource
}
catch {
    Write-Host ".NET Framework 3.5 could not be started in the background ($($_.Exception.Message)); it will be enabled in the foreground later." -ForegroundColor Yellow
}

# WSL prefetch: the ~260 MB WSL installer (Microsoft's GitHub release, Authenticode-checked
# before use) and the ~360 MB Ubuntu 24.04 image (Canonical's image server, SHA256SUMS-checked)
# download in the background into %ProgramData%\PCSetup\cache while everything else installs.
# The WSL section uses them instead of winget/Store downloads, and because the features force a
# reboot on a fresh install, the second run finds both already on disk. Only what is missing is
# fetched; a rerun with WSL and the distro in place downloads nothing.
$script:WslMsiPending = $null
$script:WslImagePending = $null
$script:WslMsiPath = ''
$script:WslImagePath = ''
$script:WslImageSumsUrl = ''
if ($env:PCSETUP_CI -eq '1') {
    Write-Host "SKIP: CI mode - skipping the WSL prefetch (no WSL on Server Core)." -ForegroundColor Yellow
}
else {
    try {
        $needWsl = $true
        $needDistro = $true
        if (Get-Command wsl.exe -ErrorAction SilentlyContinue) {
            $needWsl = ((Invoke-ProcessCapture -FilePath 'wsl.exe' -ArgumentList @('--status')).Output -match 'not installed')
            $needDistro = -not (Test-WslDistroRegistered)
        }
        if ($needWsl -or $needDistro) {
            $wslDownloads = Resolve-WslDownloads
            if ($needWsl -and $wslDownloads.Msi) {
                $script:WslMsiPath = Join-Path $script:CacheDir $wslDownloads.Msi.FileName
                $script:WslMsiPending = Start-CachedDownload -Label 'WSL installer' -Url $wslDownloads.Msi.Url -FileName $wslDownloads.Msi.FileName
            }
            if ($needDistro) {
                $script:WslImagePath = Join-Path $script:CacheDir $wslDownloads.Image.FileName
                $script:WslImageSumsUrl = $wslDownloads.Image.SumsUrl
                $script:WslImagePending = Start-CachedDownload -Label 'Ubuntu 24.04 image' -Url $wslDownloads.Image.Url -FileName $wslDownloads.Image.FileName
            }
        }
        else {
            Write-Host "WSL and Ubuntu-24.04 are already in place; nothing to prefetch." -ForegroundColor Yellow
        }
    }
    catch {
        Write-Host "WSL prefetch could not be started ($($_.Exception.Message)); the WSL section will download on its own." -ForegroundColor Yellow
    }
}
Set-PathEntryFirst "$env:USERPROFILE\scoop\shims" 'Machine'
Set-PathEntryFirst "$env:ProgramData\scoop\shims" 'Machine'
Refresh-SetupEnvironment

# ─────────────────────────────────────────────
# Git and GitHub CLI first, from portable zips, before any package manager exists.
#
# Scoop cannot function without git: "scoop update" and every "scoop bucket add" are git
# operations. The previous order ran "scoop update" and only then installed git *through Scoop*,
# so on a machine without git the run died at "Scoop update failed" before ever reaching the line
# that would have fixed it. Bootstrapping from the official release zips needs nothing but a
# network connection - no Chocolatey, no Scoop, no MSI, no admin-only installer.
#
# Scoop still installs its own managed git/gh further down; those shims take precedence because
# bootstrap paths are appended last in Refresh-SetupEnvironment.
# ─────────────────────────────────────────────
$bootstrapArch = Get-BootstrapArchitecture
Install-BootstrapTool -Name 'git' -Command 'git' -Repo 'git-for-windows/git' `
    -AssetPattern "MinGit-*-$($bootstrapArch.MinGit).zip" -ExcludePattern '*busybox*' -BinSubPath 'cmd'
Install-BootstrapTool -Name 'gh' -Command 'gh' -Repo 'cli/cli' `
    -AssetPattern "gh_*_windows_$($bootstrapArch.Gh).zip" -BinSubPath 'bin'

foreach ($required in 'git', 'gh') {
    if (-not (Get-Command $required -ErrorAction SilentlyContinue)) {
        throw "$required is not available after bootstrap; Scoop bucket operations would fail."
    }
}

# The repo's pre-commit hook (it stamps .v) lives in .githooks\, and git only runs it once
# core.hooksPath points there - a setting no clone carries, so on every freshly cloned machine
# the hook was silently off (.v stood still from 2026-10-18 to 2026-11-29). Set it in each
# PCSetup checkout this machine has: the one this run comes from (when run from a clone; the
# online run's temp workspace is not one) and Documents\PCSetup. A warning, never a failure.
Invoke-Logged 'git hooks' { Enable-PCSetupGitHooks } | Out-Null

if (-not (Get-Command choco -ErrorAction SilentlyContinue)) {
    Write-Host "Installing Chocolatey bootstrap..." -ForegroundColor Cyan
    try {
        $chocoInstallScript = (Invoke-WebRequest -Uri 'https://community.chocolatey.org/install.ps1' -UseBasicParsing -TimeoutSec 120).Content
        Invoke-Expression $chocoInstallScript
    }
    catch {
        throw "Chocolatey bootstrap failed: $($_.Exception.Message)"
    }

    Refresh-SetupEnvironment
}
else {
    Write-Host "Chocolatey already installed, skipping bootstrap..." -ForegroundColor Yellow
}

if (-not (Get-Command choco -ErrorAction SilentlyContinue)) {
    throw 'Chocolatey is not available after installation.'
}

if (-not (Get-Command scoop -ErrorAction SilentlyContinue)) {
    Write-Host "Installing Scoop..." -ForegroundColor Cyan
    $installer = Join-Path $env:TEMP 'scoop-install.ps1'
    Invoke-WebRequest -Uri 'https://get.scoop.sh' -OutFile $installer -UseBasicParsing
    & powershell -NoProfile -ExecutionPolicy Bypass -File $installer -RunAsAdmin
    Refresh-SetupEnvironment
}

# From here on one failed item never aborts the rest (convention 4): each is verified against the
# real state and recorded in $script:Failures, and the script exits 1 listing them at the end.
# The throws used to stop everything at the first hiccup - a Temurin download error left nvm,
# Node, the .NET 3.5 collection and all of WSL undone, and script 3 then said "run step 0 first"
# about a step 0 that had run. Only true dependencies are gated: nothing installs through Scoop
# without Scoop, and Node needs nvm.
$scoopReady = [bool](Get-Command scoop -ErrorAction SilentlyContinue)
if (-not $scoopReady) {
    Write-Host 'Scoop is not available after installation; every Scoop package below is skipped.' -ForegroundColor Red
    $script:Failures.Add('Scoop')
}

if ($scoopReady) {
    $null = & scoop config aria2-enabled false
    Write-Host "Updating Scoop..." -ForegroundColor Cyan
    & scoop update
    if ($LASTEXITCODE -ne 0) {
        # Not fatal for the installs below (they work from the buckets already on disk).
        Write-Host 'Scoop update failed; continuing with the buckets already on disk.' -ForegroundColor Yellow
        $script:Failures.Add('scoop update')
    }
}

# Git, Python and Java come from their real installers for every account; the Scoop package is only
# the fallback where winget is missing (CI) or the installer did not verify (recorded as a failure).
if (-not (Install-InstalledOrScoop -Name 'Git' -WingetId 'Git.Git' -WingetArgs @('--custom', '/o:UseCredentialManager=Disabled') `
        -Found { Get-InstalledGit } -ScoopPackage 'git' -Commands @('git'))) { $script:Failures.Add('Git') }
$installedGit = Get-InstalledGit
if ($installedGit -and -not (Clear-GitSystemCredentialHelper $installedGit)) {
    $script:Failures.Add('Git system credential helper could not be removed')
}

if ($scoopReady) {
    foreach ($bucket in 'extras', 'versions', 'java', 'nerd-fonts') {
        $buckets = & scoop bucket list 2>$null | Out-String
        if ($buckets -match "(?m)^\s*$bucket\s+") { continue }
        Write-Host "Adding Scoop bucket: $bucket" -ForegroundColor Cyan
        & scoop bucket add $bucket
        # Verify by listing again, not by the exit code.
        if ((& scoop bucket list 2>$null | Out-String) -notmatch "(?m)^\s*$bucket\s+") {
            Write-Host "Scoop bucket $bucket is not listed after 'scoop bucket add'." -ForegroundColor Red
            $script:Failures.Add("Scoop bucket $bucket")
        }
    }

    foreach ($pkg in @(
        @{ Name = '7-Zip'; Package = '7zip'; Commands = @('7z') },
        @{ Name = 'GitHub CLI'; Package = 'gh'; Commands = @('gh') }
    )) {
        $p = $pkg
        if (-not (Invoke-Logged $p.Name { Install-ScoopPackage $p.Package $p.Commands })) { $script:Failures.Add($p.Name) }
    }
}

# Python.Python.3.15 = the newest release line when this was written (same as Scoop had). winget
# upgrades within 3.15; a new minor line (3.16) is a new package id, so bump it here then.
if (-not (Install-InstalledOrScoop -Name 'Python' -WingetId 'Python.Python.3.15' -WingetArgs @('--custom', 'PrependPath=1 Include_launcher=1') `
        -Found { Get-InstalledPython } -ScoopPackage 'python' -Commands @('python'))) { $script:Failures.Add('Python') }
$installedPython = Get-InstalledPython
if ($installedPython) {
    $pyDir = Split-Path $installedPython -Parent
    Ensure-MachinePathEntry (Join-Path $pyDir 'Scripts')
    Ensure-MachinePathEntry $pyDir
    Refresh-SetupEnvironment
}

# Visual C++: Scoop first, winget as the fallback; a failure means neither verified.
$vcredistOk = $scoopReady -and (Install-FirstAvailableScoopPackage 'Visual C++ redistributables' @('vcredist-aio', 'vcredist2022', 'vcredist') @())
if (-not $vcredistOk) {
    foreach ($vc in @(
        @{ Id = 'Microsoft.VCRedist.2015+.x64'; Name = 'Visual C++ Redistributable x64' },
        @{ Id = 'Microsoft.VCRedist.2015+.x86'; Name = 'Visual C++ Redistributable x86' }
    )) {
        if (-not (Install-WingetPackage $vc.Id $vc.Name)) { $script:Failures.Add($vc.Name) }
    }
}

foreach ($runtime in @(
    @{ Id = 'Microsoft.DotNet.DesktopRuntime.6'; Name = '.NET 6 Desktop Runtime' },
    @{ Id = 'Microsoft.DotNet.DesktopRuntime.8'; Name = '.NET 8 Desktop Runtime' },
    @{ Id = 'Microsoft.DotNet.DesktopRuntime.9'; Name = '.NET 9 Desktop Runtime' }
)) {
    if ($env:PCSETUP_CI -eq '1' -and -not (Get-Command winget -ErrorAction SilentlyContinue)) {
        # Server Core has no App Installer and it cannot be added: nothing can install these there.
        Write-Host "SKIP: CI mode - $($runtime.Name) needs winget, which Server Core cannot have." -ForegroundColor Yellow
        continue
    }
    if (-not (Install-WingetPackage $runtime.Id $runtime.Name)) { $script:Failures.Add($runtime.Name) }
}

# Temurin's MSI installs into a versioned folder (jdk-8.0.514.1-hotspot) that changes on every
# update, so nothing may point at it directly. Java 8 is the default "java" and JAVA_HOME, as it
# was with Scoop (8 was installed last and sat first on PATH): its MSI gets FeatureJavaHome and
# FeatureEnvironment, so the MSI itself moves JAVA_HOME and PATH along on each upgrade. Java 17
# gets FeatureMain only - on PATH it would be a second "java" whose order an upgrade could flip;
# what needs 17 finds it in its own folder (Prism Launcher, unlock-pdf).
if (-not (Install-InstalledOrScoop -Name 'Temurin Java 17' -WingetId 'EclipseAdoptium.Temurin.17.JDK' `
        -WingetArgs @('--custom', 'ADDLOCAL=FeatureMain') `
        -Found { Get-InstalledJdk '17' } -ScoopPackage 'temurin17-jdk')) { $script:Failures.Add('Temurin Java 17') }
if (-not (Install-InstalledOrScoop -Name 'Temurin Java 8' -WingetId 'EclipseAdoptium.Temurin.8.JDK' `
        -WingetArgs @('--custom', 'ADDLOCAL=FeatureMain,FeatureEnvironment,FeatureJarFileRunWith,FeatureJavaHome') `
        -Found { Get-InstalledJdk '8' } -ScoopPackage 'temurin8-jdk')) { $script:Failures.Add('Temurin Java 8') }
if (-not (Set-JavaDefault)) { $script:Failures.Add('JAVA_HOME (Java 8) could not be set') }

# Shortcuts left pointing at the removed Scoop copies (Unlock PDF's javaw, Git Bash pins) are
# repointed in place. javaw/java go through %JAVA_HOME%, which the Java 8 MSI keeps current.
if ($env:PCSETUP_CI -ne '1') {
    $null = Repair-ScoopShortcuts -TargetMap @{ 'javaw.exe' = '%JAVA_HOME%\bin\javaw.exe'; 'java.exe' = '%JAVA_HOME%\bin\java.exe' }
}

$nodeReady = $false
if ($scoopReady -and (Invoke-Logged 'nvm' { Install-ScoopPackage 'nvm' @('nvm') })) {
    Refresh-SetupEnvironment
    Write-Host "Installing/checking Node.js LTS via nvm..." -ForegroundColor Cyan
    & nvm install lts
    Refresh-SetupEnvironment
    Write-Host "Activating Node.js LTS via nvm..." -ForegroundColor Cyan
    & nvm use lts
    Refresh-SetupEnvironment
    # Verify what scripts 3 and later rely on rather than nvm's exit codes. nvm 2.0 (scoop main
    # bucket since September 2026) is shim-based and has no npm.cmd on PATH; asking for "npm"
    # lets PATHEXT pick the .exe shim or 1.x's .cmd - asking for npm.cmd failed every fresh
    # install the day the bucket moved to 2.0.
    $nodeVersion = ''
    if (Get-Command node -ErrorAction SilentlyContinue) { $nodeVersion = [string](& node --version 2>$null) }
    if ($nodeVersion -notmatch '^v\d+') {
        Write-Host 'node does not run after nvm install/use lts.' -ForegroundColor Red
        $script:Failures.Add('Node.js LTS (nvm)')
    }
    elseif (-not (Get-Command npm -ErrorAction SilentlyContinue)) {
        Write-Host 'npm is not on PATH after nvm use lts.' -ForegroundColor Red
        $script:Failures.Add('npm (nvm)')
    }
    else {
        $nodeReady = $true
        Write-Host ("Node.js {0}; npm resolved to {1}" -f $nodeVersion.Trim(), (Get-Command npm).Source) -ForegroundColor Green
    }
}
elseif ($scoopReady) {
    $script:Failures.Add('nvm')
}

# Collect the .NET Framework 3.5 enable started at the top. If DISM is still busy, the status
# line attaches to it here and this is where the wait shows; if it already finished, only the
# result is checked. Must precede the WSL features: two DISM/CBS operations cannot run at once.
try {
    if ((Enable-WindowsFeature -FeatureName 'NetFx3' -DisplayName '.NET Framework 3.5' -Source $netfxSource -Started $netfxPending) -eq 'Failed') {
        Write-Host ".NET Framework 3.5 could not be enabled; continuing (optional)." -ForegroundColor Yellow
    }
}
catch {
    Write-Host ".NET Framework 3.5 enablement skipped: $($_.Exception.Message)" -ForegroundColor Yellow
}

if ($env:PCSETUP_CI -eq '1') {
    # A Server Core container has no hypervisor, no Appx surface and no winget, so every step
    # in here can only warn. Skipping keeps the CI build from spending minutes on dism and
    # winget calls whose failure is a foregone conclusion.
    Write-Host "SKIP: CI mode - skipping WSL prerequisites." -ForegroundColor Yellow
}
else {
    Enable-WslPrerequisites
}

# A prefetch still running here means the WSL section returned early (reboot pending) before it
# needed the file. Finish it now so the next run finds it in the cache instead of downloading.
foreach ($pending in @($script:WslMsiPending, $script:WslImagePending)) {
    if ($pending -and ($null -eq $pending.Result)) {
        Write-Host "Finishing the $($pending.Label) download so the next run can use it..." -ForegroundColor Cyan
        Complete-CachedDownload -Pending $pending | Out-Null
    }
}

if ($script:Failures.Count -gt 0) {
    Write-Host "Prerequisite initialization finished with $($script:Failures.Count) failure(s):" -ForegroundColor Red
    foreach ($f in $script:Failures) { Write-Host "  - $f" -ForegroundColor Red }
    exit 1
}

Write-Host "Prerequisite initialization complete." -ForegroundColor Green
