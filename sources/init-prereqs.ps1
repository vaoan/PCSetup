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

# The portable git fallback (only where winget cannot run - CI) lives here; gh no longer does.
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
    # Only makes sure these are present in this process; the registry order wins (machine first,
    # then user). Scoop's shims stay behind Windows' own folders and the installed tools.
    $extra = @(
        "$env:LOCALAPPDATA\Author Software\nvm",
        "$env:LOCALAPPDATA\Author Software\nvm\.nodejs",
        "$env:ProgramData\npm",
        "$env:ProgramData\scoop\shims",
        "$env:USERPROFILE\scoop\shims"
    )

    # Bootstrap paths go LAST on purpose: an installed git/gh must win over the portable copies.
    # This function rebuilds $env:Path from scratch, so the bootstrap entries have to be
    # re-appended here or they vanish on the next refresh.
    $env:Path = (@($machinePath, $userPath) + $extra + @($script:BootstrapPaths) |
        ForEach-Object { "$_" -split ';' } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
        Select-Object -Unique) -join ';'

    foreach ($scope in 'Machine', 'User') {
        foreach ($name in 'SCOOP', 'SCOOP_GLOBAL', 'NPM_CONFIG_PREFIX') {
            $value = [Environment]::GetEnvironmentVariable($name, $scope)
            if (-not [string]::IsNullOrWhiteSpace($value)) {
                Set-Item -Path "Env:$name" -Value $value
            }
        }
    }
}

# Runs a native program with stdout+stderr merged, never throwing (under 'Stop' a stderr line of a
# native command is a terminating error in 5.1). Returns ExitCode and Output (one string).
function Invoke-Native {
    param([Parameter(Mandatory)][string]$FilePath, [string[]]$ArgumentList = @())
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $code = -1
    $lines = @()
    try {
        $lines = @(& $FilePath @ArgumentList 2>&1 | ForEach-Object { "$_" })
        $code = $LASTEXITCODE
    }
    catch { $lines = @($_.Exception.Message) }
    finally { $ErrorActionPreference = $prev }
    return [pscustomobject]@{ ExitCode = $code; Output = ($lines -join "`n") }
}

# "Installed" is not "works": every tool step 0 owns is verified by running it. Returns the first
# output line matching $Pattern (the version), or '' when the program is missing or does not run.
function Get-ToolVersion {
    param([string]$Exe, [string[]]$ArgumentList = @('--version'), [string]$Pattern = '\d+\.\d+')
    if (-not $Exe) { return '' }
    if (-not (Test-Path -LiteralPath $Exe) -and -not (Get-Command $Exe -ErrorAction SilentlyContinue)) { return '' }
    $r = Invoke-Native -FilePath $Exe -ArgumentList $ArgumentList
    $hit = @($r.Output -split "`r?`n" | Where-Object { $_ -match $Pattern } | Select-Object -First 1)
    if ($hit.Count -gt 0) { return $hit[0].Trim() }
    return ''
}

# PATH is edited in the registry with the .NET API so the value kind is kept (REG_EXPAND_SZ stays
# expandable) and %VAR% entries are not baked into literal paths. Comparison is on the expanded,
# trailing-backslash-trimmed form.
function Get-PathParts {
    param([ValidateSet('Machine', 'User')][string]$Scope)
    $root = if ($Scope -eq 'Machine') { [Microsoft.Win32.Registry]::LocalMachine } else { [Microsoft.Win32.Registry]::CurrentUser }
    $sub = if ($Scope -eq 'Machine') { 'SYSTEM\CurrentControlSet\Control\Session Manager\Environment' } else { 'Environment' }
    $k = $root.OpenSubKey($sub)
    if (-not $k) { return }
    try { $raw = [string]$k.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) } finally { $k.Close() }
    return @($raw -split ';' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
}

function Set-PathParts {
    param([ValidateSet('Machine', 'User')][string]$Scope, [string[]]$Parts)
    $root = if ($Scope -eq 'Machine') { [Microsoft.Win32.Registry]::LocalMachine } else { [Microsoft.Win32.Registry]::CurrentUser }
    $sub = if ($Scope -eq 'Machine') { 'SYSTEM\CurrentControlSet\Control\Session Manager\Environment' } else { 'Environment' }
    $k = $root.CreateSubKey($sub)
    if (-not $k) { throw "CreateSubKey returned null for $Scope environment" }
    try {
        $kind = [Microsoft.Win32.RegistryValueKind]::String
        try { if ($k.GetValueKind('Path') -eq [Microsoft.Win32.RegistryValueKind]::ExpandString) { $kind = [Microsoft.Win32.RegistryValueKind]::ExpandString } } catch { }
        $value = (@($Parts) -join ';')
        if ($value -match '%') { $kind = [Microsoft.Win32.RegistryValueKind]::ExpandString }
        $k.SetValue('Path', $value, $kind)
    }
    finally { $k.Close() }
    Send-EnvironmentChange
}

function ConvertTo-PathKey([string]$Entry) {
    return ([Environment]::ExpandEnvironmentVariables("$Entry")).Trim().TrimEnd('\').ToLowerInvariant()
}

function Test-PathHasEntry([string]$Scope, [string]$Entry) {
    $key = ConvertTo-PathKey $Entry
    return [bool](@(Get-PathParts $Scope) | Where-Object { (ConvertTo-PathKey $_) -eq $key })
}

# Tells Explorer and new processes that the environment changed (what the System dialog does).
function Send-EnvironmentChange {
    try {
        if (-not ('PCSetup.EnvBroadcast' -as [type])) {
            Add-Type -Namespace PCSetup -Name EnvBroadcast -MemberDefinition @'
[DllImport("user32.dll", CharSet = CharSet.Auto, SetLastError = true)]
public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);
'@
        }
        $result = [UIntPtr]::Zero
        [void][PCSetup.EnvBroadcast]::SendMessageTimeout([IntPtr]0xffff, 0x1A, [UIntPtr]::Zero, 'Environment', 2, 5000, [ref]$result)
    }
    catch { }
}

# Puts $Entry on the $Scope PATH right after the last of the $After entries that is present (or at
# the end when none is), moving it if it sits elsewhere. Check -> act -> verify; returns $true when
# the read-back has it in place.
function Set-PathEntryAfter {
    param([ValidateSet('Machine', 'User')][string]$Scope, [string]$Entry, [string[]]$After = @())
    $key = ConvertTo-PathKey $Entry
    $afterKeys = @($After | ForEach-Object { ConvertTo-PathKey $_ })
    $test = {
        $parts = @(Get-PathParts $Scope)
        $keys = @($parts | ForEach-Object { ConvertTo-PathKey $_ })
        $at = [array]::IndexOf($keys, $key)
        if ($at -lt 0 -or @($keys | Where-Object { $_ -eq $key }).Count -ne 1) { return $false }
        for ($i = $at + 1; $i -lt $keys.Count; $i++) { if ($afterKeys -contains $keys[$i]) { return $false } }
        return $true
    }
    if (& $test) { return $true }
    $parts = @(@(Get-PathParts $Scope) | Where-Object { (ConvertTo-PathKey $_) -ne $key })
    $insertAt = $parts.Count
    for ($i = $parts.Count - 1; $i -ge 0; $i--) {
        if ($afterKeys -contains (ConvertTo-PathKey $parts[$i])) { $insertAt = $i + 1; break }
    }
    $new = @()
    if ($insertAt -gt 0) { $new += $parts[0..($insertAt - 1)] }
    $new += $Entry
    if ($insertAt -lt $parts.Count) { $new += $parts[$insertAt..($parts.Count - 1)] }
    Set-PathParts $Scope $new
    $ok = & $test
    if ($ok) { Write-Host "  $Scope PATH: $Entry placed after $(if ($After) { ($After | Select-Object -Last 1) } else { 'the existing entries' })." -ForegroundColor Green }
    else { Write-Host "  $Scope PATH: $Entry did not read back in place." -ForegroundColor Red }
    return $ok
}

# Removes every $Scope PATH entry for which $Match (given the expanded, lower-case entry) is true.
# Returns $true when none is left.
function Remove-PathEntries {
    param([ValidateSet('Machine', 'User')][string]$Scope, [scriptblock]$Match, [string]$Why = '')
    $parts = @(Get-PathParts $Scope)
    $drop = @($parts | Where-Object { & $Match (ConvertTo-PathKey $_) })
    if ($drop.Count -eq 0) { return $true }
    Set-PathParts $Scope @($parts | Where-Object { -not (& $Match (ConvertTo-PathKey $_)) })
    $left = @(@(Get-PathParts $Scope) | Where-Object { & $Match (ConvertTo-PathKey $_) })
    foreach ($d in $drop) { if ($left -notcontains $d) { Write-Host "  $Scope PATH: removed $d $Why" -ForegroundColor Green } }
    if ($left.Count -gt 0) { Write-Host "  $Scope PATH: could not remove $($left -join '; ')" -ForegroundColor Red; return $false }
    return $true
}

# Machine PATH hygiene for Scoop (2026-12-01). The user's own %USERPROFILE%\scoop\shims was put
# on the MACHINE PATH (and first, ahead of system32), so every account on this PC resolved tools
# from one user's profile - and could shadow Windows' own executables. It belongs on that user's
# PATH only (Scoop puts it there itself). Scoop's GLOBAL shims (C:\ProgramData\scoop\shims, for
# `scoop install -g`) do belong on the machine PATH, but after Windows' folders.
function Repair-ScoopMachinePath {
    $ok = $true
    $userShims = ConvertTo-PathKey (Join-Path $env:USERPROFILE 'scoop\shims')
    if (-not (Remove-PathEntries -Scope Machine -Match { param($p) $p -eq $userShims -or $p -like '*\users\*\scoop\shims' } -Why '(a per-user folder on the machine PATH)')) { $ok = $false }
    $system = @(
        "$env:SystemRoot\system32", "$env:SystemRoot", "$env:SystemRoot\System32\Wbem",
        "$env:SystemRoot\System32\WindowsPowerShell\v1.0", "$env:SystemRoot\System32\OpenSSH"
    )
    if (-not (Set-PathEntryAfter -Scope Machine -Entry (Join-Path $env:ProgramData 'scoop\shims') -After $system)) { $ok = $false }
    Refresh-SetupEnvironment
    return $ok
}

# Folder ACLs (privacy). Administrators + SYSTEM full control, inheritance from the parent cut,
# optionally read+execute for $ReadSids (Users, S-1-5-32-545, for a folder everyone runs programs
# from). C:\ProgramData and C:\ hand Users/Authenticated Users write or modify on new folders, so
# a folder holding logs, downloaded installers or machine-wide programs is closed down here.
# Check -> act -> verify with Get-Acl; returns $true when the read-back matches.
function Set-DirectoryAcl {
    param([Parameter(Mandatory)][string]$Path, [string[]]$ReadSids = @())
    $admins = 'S-1-5-32-544'; $system = 'S-1-5-18'
    $fullRights = [Security.AccessControl.FileSystemRights]::FullControl
    $readRights = [Security.AccessControl.FileSystemRights]'ReadAndExecute, Synchronize'
    $test = {
        $acl = Get-Acl -LiteralPath $Path
        if (-not $acl.AreAccessRulesProtected) { return $false }
        $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
        foreach ($r in $rules) {
            $sid = $r.IdentityReference.Value
            if ("$($r.AccessControlType)" -ne 'Allow') { return $false }
            if (@($admins, $system) -contains $sid) { continue }
            if ($ReadSids -notcontains $sid) { return $false }
            # Readers may hold nothing beyond read + execute.
            if (([int]$r.FileSystemRights -band (-bnot [int]$readRights)) -ne 0) { return $false }
        }
        foreach ($sid in @($admins, $system)) {
            $has = @($rules | Where-Object { $_.IdentityReference.Value -eq $sid -and ($_.FileSystemRights -band $fullRights) -eq $fullRights })
            if ($has.Count -eq 0) { return $false }
        }
        return $true
    }
    try {
        if (-not (Test-Path -LiteralPath $Path)) { New-Item -ItemType Directory -Path $Path -Force | Out-Null }
        if (& $test) { return $true }
        $new = New-Object Security.AccessControl.DirectorySecurity
        $new.SetAccessRuleProtection($true, $false)
        foreach ($sid in @($admins, $system)) {
            $new.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier($sid)), $fullRights, 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
        }
        foreach ($sid in $ReadSids) {
            $new.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier($sid)), $readRights, 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
        }
        (Get-Item -LiteralPath $Path).SetAccessControl($new)
        if (& $test) {
            Write-Host "  $Path restricted to Administrators + SYSTEM$(if ($ReadSids) { ' (Users: read/execute)' })." -ForegroundColor Green
            return $true
        }
        Write-Host "  $Path did not read back with the expected ACL." -ForegroundColor Red
        return $false
    }
    catch {
        Write-Host "  Could not set the ACL on ${Path}: $($_.Exception.Message)" -ForegroundColor Red
        return $false
    }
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

# A portable copy is only trusted while it carries a valid Authenticode signature from the expected
# signer. Git for Windows signs every git.exe as "CN=Johannes Schindelin, O=Johannes Schindelin"
# (read from this PC's Program Files\Git\cmd\git.exe on 2026-12-01, MinGit the same). A copy that
# fails - truncated, tampered, or planted in C:\ProgramData by another account before the ACL was
# tightened - is deleted and downloaded again rather than put on PATH.
function Test-TrustedSignature {
    param([string]$Path, [string]$SignerPattern)
    try {
        $sig = Get-AuthenticodeSignature -FilePath $Path -ErrorAction Stop
        return ("$($sig.Status)" -eq 'Valid' -and "$($sig.SignerCertificate.Subject)" -match $SignerPattern)
    }
    catch { return $false }
}

# Portable fallback only: used when the real installer could not run (no winget - the CI container)
# so that Scoop, which is all git operations, can still work. Returns $true when $Command.exe is
# on this process's PATH afterwards. Never throws: a failure is recorded by the caller.
function Install-BootstrapTool {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$Command,
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)][string]$AssetPattern,
        [string]$ExcludePattern,
        [Parameter(Mandatory = $true)][string]$BinSubPath,
        [string]$SignerPattern = 'Johannes Schindelin'
    )

    $target = Join-Path $script:BootstrapRoot $Name
    $exe = Join-Path (Join-Path $target $BinSubPath) "$Command.exe"

    if (Test-Path -LiteralPath $exe) {
        if (Test-TrustedSignature -Path $exe -SignerPattern $SignerPattern) {
            Write-Host "$Name bootstrap already present (signature valid), reusing..." -ForegroundColor Yellow
            Add-BootstrapPath (Split-Path $exe -Parent)
            return $true
        }
        Write-Host "$Name bootstrap at $exe has no valid '$SignerPattern' signature; replacing it." -ForegroundColor Yellow
        Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction SilentlyContinue
    }

    if (Get-Command $Command -ErrorAction SilentlyContinue) {
        Write-Host "$Name already on PATH, no bootstrap needed..." -ForegroundColor Yellow
        return $true
    }

    try {
        Write-Host "Bootstrapping portable $Name from $Repo..." -ForegroundColor Cyan
        $release = Invoke-RestMethod "https://api.github.com/repos/$Repo/releases/latest" -Headers @{ 'User-Agent' = 'PCSetup' }
        $asset = $release.assets |
            Where-Object { $_.name -like $AssetPattern } |
            Where-Object { -not $ExcludePattern -or $_.name -notlike $ExcludePattern } |
            Select-Object -First 1
        if (-not $asset) {
            Write-Host "No asset matching '$AssetPattern' in the latest $Repo release; cannot bootstrap $Name." -ForegroundColor Red
            return $false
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
    }
    catch {
        Write-Host "$Name bootstrap failed: $($_.Exception.Message)" -ForegroundColor Red
        return $false
    }

    if (-not (Test-Path $exe)) {
        $found = Get-ChildItem $target -Filter "$Command.exe" -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $found) {
            Write-Host "$Name bootstrap archive ($($asset.name)) did not contain $Command.exe." -ForegroundColor Red
            return $false
        }
        $exe = $found.FullName
    }
    if (-not (Test-TrustedSignature -Path $exe -SignerPattern $SignerPattern)) {
        Write-Host "$Name bootstrap $exe is not validly signed by '$SignerPattern'; deleted, not used." -ForegroundColor Red
        Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction SilentlyContinue
        return $false
    }

    Add-BootstrapPath (Split-Path $exe -Parent)
    Write-Host "$Name bootstrapped to $exe (signature valid)" -ForegroundColor Green
    return $true
}

# The portable copies are leftovers once the installed tool verified: removed so nothing can pick
# them up (gh's bootstrap is gone for good - GitHub CLI comes from its MSI now).
function Remove-BootstrapCopy([string]$Name) {
    $target = Join-Path $script:BootstrapRoot $Name
    if (-not (Test-Path -LiteralPath $target)) { return $true }
    Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $target) {
        Write-Host "Could not remove the old portable $Name in $target (in use?)." -ForegroundColor Yellow
        return $false
    }
    Write-Host "Removed the old portable $Name from $target." -ForegroundColor Green
    return $true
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

    # The app's 'current' junction in this account's or the global Scoop: what "scoop prefix"
    # resolves, and a failed install has none. Not "scoop prefix" itself: for every app that is
    # (correctly) no longer a Scoop package it prints "Could not find app path for 'git'", and the
    # run log's transcript records that line however its output is redirected (2026-12-01: 40 such
    # lines in one run-all log, reading like errors).
    return (Test-ScoopAppFolder $Package)
}

function Test-ScoopAppFolder([string]$Package) {
    $roots = @($env:SCOOP, (Join-Path $env:USERPROFILE 'scoop'), $env:SCOOP_GLOBAL, (Join-Path $env:ProgramData 'scoop')) | Where-Object { $_ }
    foreach ($root in $roots) {
        if (Test-Path -LiteralPath (Join-Path $root "apps\$Package\current")) { return $true }
    }
    return $false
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

function Install-WingetPackage {
    param(
        [string]$Id,
        [string]$Name,
        [string[]]$ExtraArgs = @(),
        # -Force: reinstall over an existing copy (used to change Git's components). Skips the
        # "already installed" shortcut and passes --force to winget.
        [switch]$Force
    )

    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        Write-Host "winget is not available; cannot install $Name." -ForegroundColor Red
        return $false
    }

    if (-not $Force -and (Test-WingetPackageInstalled $Id)) {
        Write-Host "$Name already installed (winget), skipping..." -ForegroundColor Yellow
        return $true
    }
    if ($Force) { $ExtraArgs = @('--force') + $ExtraArgs }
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
    $out = (Invoke-Native -FilePath 'winget.exe' -ArgumentList @('list', '--id', $Id, '-e', '--accept-source-agreements', '--disable-interactivity')).Output
    # The table repeats the id; the "no installed package" message does not.
    return ($out -match [regex]::Escape($Id))
}

# winget must RUN, not merely resolve: the App Installer alias can exist with a broken package
# behind it. `winget --version` exits 0 and prints v1.x when it works (not localized).
function Test-WingetRuns {
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { return $false }
    $r = Invoke-Native -FilePath 'winget.exe' -ArgumentList @('--version')
    return ($r.ExitCode -eq 0 -and $r.Output -match 'v\d+\.\d+')
}

# Git, gh, 7-Zip, Node, Python, Java, the VC++ and .NET runtimes all come from winget, so it is
# checked first. App Installer ships with Windows 11 but on a fresh account it can be missing
# until the Store registers it; -RegisterByFamilyName registers the copy already on disk (no
# download, no Store UI). Check -> act -> verify. The caller decides what a missing winget means:
# outside CI it is a failure (every installer below then falls back or fails), in the CI container
# (Server Core, no App Installer possible) it is expected.
function Ensure-Winget {
    if (Test-WingetRuns) {
        Write-Host "winget available: $((Invoke-Native -FilePath 'winget.exe' -ArgumentList @('--version')).Output.Trim())" -ForegroundColor Green
        return $true
    }
    Write-Host "winget is not available; registering App Installer (Microsoft.DesktopAppInstaller)..." -ForegroundColor Cyan
    try { Add-AppxPackage -RegisterByFamilyName -MainPackage 'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe' -ErrorAction Stop }
    catch { Write-Host "  Add-AppxPackage: $($_.Exception.Message)" -ForegroundColor Yellow }
    Refresh-SetupEnvironment
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    do {
        if (Test-WingetRuns) {
            Write-Host "winget available after registering App Installer." -ForegroundColor Green
            return $true
        }
        Start-Sleep -Seconds 3
    } while ([DateTime]::UtcNow -lt $deadline)
    Write-Host "winget still does not run. Install 'App Installer' from the Microsoft Store, then rerun 0-init-prereqs.bat." -ForegroundColor Red
    return $false
}

# gh, 7-Zip, Python and Java come from their real installers, for every account (2026-12-01; Git
# too, installed earlier with its own fallback). The Scoop copies were portable: one account only,
# no Apps entry, no py launcher, no Explorer menu. The Scoop copy is retired only after the
# installed one verified. Without winget (the CI container) or when the installer does not verify,
# the Scoop package is used as before, so step 0 never ends up with less than it had - but outside
# CI that is always listed as a failure (a missing winget included).
# $Found returns the installed executable, or nothing.
function Install-InstalledOrScoop {
    param(
        [string]$Name,
        [string]$WingetId,
        [string[]]$WingetArgs = @(),
        [scriptblock]$Found,
        [string]$ScoopPackage,
        [string[]]$Commands = @(),
        # Leave a verified install's Scoop copy in place; the caller retires it later (7-Zip: Scoop
        # must be switched to the installed 7z first, or it loses its extractor).
        [switch]$KeepScoopCopy
    )

    $useWinget = ($env:PCSETUP_CI -ne '1') -and [bool](Get-Command winget -ErrorAction SilentlyContinue) -and $script:WingetReady
    $haveScoop = [bool](Get-Command scoop -ErrorAction SilentlyContinue)
    if ($useWinget) {
        if (-not (& $Found)) {
            Install-WingetPackage $WingetId $Name -ExtraArgs (@('--scope', 'machine') + $WingetArgs) | Out-Null
            Refresh-SetupEnvironment
        }
        $exe = & $Found
        if ($exe) {
            Write-Host "$Name installed for all accounts: $exe" -ForegroundColor Green
            if (-not $KeepScoopCopy -and $haveScoop -and (Test-ScoopPackageInstalled $ScoopPackage)) {
                if (-not (Remove-ScoopCopy -Package $ScoopPackage -Name $Name)) { $script:Failures.Add("$Name (old Scoop copy)") }
                Refresh-SetupEnvironment
            }
            return $true
        }
        Write-Host "$Name installer did not verify; using the Scoop copy so the setup can go on." -ForegroundColor Yellow
        $script:Failures.Add("$Name installer ($WingetId) - the portable Scoop copy is used instead")
    }
    elseif ($env:PCSETUP_CI -ne '1') {
        # Outside the container a missing winget is not a fine reason to end up with a portable
        # copy: it used to fall through to Scoop here without a word.
        if (& $Found) { return $true }
        Write-Host "$Name cannot be installed with its installer: winget is not available. Falling back to the portable Scoop copy." -ForegroundColor Red
        $script:Failures.Add("$Name installer ($WingetId) - winget is not available; the portable Scoop copy is used instead")
    }
    elseif (& $Found) { return $true }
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
    # Newest by version, not by name: as text jdk-17.0.9 sorts after jdk-17.0.21.
    $hit = Get-ChildItem (Join-Path $env:ProgramFiles "Eclipse Adoptium\jdk-$Major.*\bin\java.exe") -ErrorAction SilentlyContinue |
        Sort-Object { $v = [version]'0.0'; if ($_.FullName -match '\\jdk-(\d+(?:\.\d+){1,3})') { try { $v = [version]$Matches[1] } catch { } }; $v } -Descending |
        Select-Object -First 1
    if ($hit) { return $hit.FullName }
}

# Keeps the PATH ahead of Program Files entries that a Python installer may not add.
function Ensure-MachinePathEntry([string]$Entry) {
    if (-not (Test-PathHasEntry 'Machine' $Entry)) {
        Set-PathParts 'Machine' (@($Entry) + @(Get-PathParts 'Machine'))
    }
}

function Get-InstalledGh {
    $p = Join-Path $env:ProgramFiles 'GitHub CLI\gh.exe'
    if (Test-Path -LiteralPath $p) { return $p }
}

function Get-Installed7Zip {
    $p = Join-Path $env:ProgramFiles '7-Zip\7z.exe'
    if (Test-Path -LiteralPath $p) { return $p }
}

# Node.js comes from nvm-windows 2.x, per user (the owner's call, 2026-12-02). The free
# ("Community") 2.x build installs only into %LOCALAPPDATA%\Author Software\nvm of the account
# that runs it; a machine-wide root is a paid "Certified Build", and 1.x (the last with a machine
# root and a symlink) has had no release since January 2025. So Node is a per-user exception:
# other accounts run nvm's installer themselves. nvm runs in "link" mode: <home>\.nodejs is a
# junction to <home>\.link\nodejs, itself a junction to installs\v<version>, so the real node.exe
# and npm.cmd are on the User PATH - not the Zig shims of "shim" mode, which broke npm when
# Scoop's nvm 2.0 used them. The 1.x layout an earlier draft of this change wrote
# (C:\ProgramData\nvm, C:\nvm4w\nodejs, machine NVM_HOME/NVM_SYMLINK) is retired by
# Remove-NvmLeftovers.
$script:NvmDefaultHome = Join-Path $env:LOCALAPPDATA 'Author Software\nvm'
$script:NvmMachineRoot = Join-Path $env:ProgramData 'nvm'
$script:NvmMachineLink = Join-Path $env:SystemDrive 'nvm4w'

# Where nvm-windows 2.x is for this account: its own uninstall entry (Inno, HKCU), then the User
# NVM_HOME it writes, then the default folder. A NVM_HOME into Scoop is Scoop's nvm, not this one.
function Get-NvmHome {
    foreach ($key in Get-ChildItem 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall' -ErrorAction SilentlyContinue) {
        $e = Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction SilentlyContinue
        if ("$($e.DisplayName)" -eq 'NVM for Windows' -and $e.InstallLocation -and (Test-Path -LiteralPath (Join-Path $e.InstallLocation 'nvm.exe'))) {
            return ([string]$e.InstallLocation).TrimEnd('\')
        }
    }
    $u = [Environment]::GetEnvironmentVariable('NVM_HOME', 'User')
    if ($u -and $u -notmatch '\\scoop\\' -and (Test-Path -LiteralPath (Join-Path $u 'nvm.exe'))) { return $u.TrimEnd('\') }
    return $script:NvmDefaultHome
}

function Get-NvmExe {
    $p = Join-Path (Get-NvmHome) 'nvm.exe'
    if (Test-Path -LiteralPath $p) { return $p }
}

# The folder nvm's link mode puts on the User PATH; node.exe and npm.cmd of the default version.
function Get-NvmNodeDir { return (Join-Path (Get-NvmHome) '.nodejs') }

function Get-InstalledNode {
    $p = Join-Path (Get-NvmNodeDir) 'node.exe'
    if (Test-Path -LiteralPath $p) { return $p }
}

# Git for Windows' Inno components. The defaults (read from this PC's uninstall entry, 2.56.1) are
# ext,ext\shellhere,ext\guihere,gitlfs,assoc,assoc_sh,scalar. ext\shellhere / ext\guihere are the
# Explorer "Open Git Bash here" / "Open Git GUI here" entries (keys git_shell / git_gui), which
# 7-context-menu-terminal-install.bat removes in favour of its own "as Administrator" entry - so
# every Git upgrade put them back and the two scripts fought. /COMPONENTS replaces the selection
# (no spaces in the value, so no quotes have to survive winget's argument passing), and Inno
# remembers it for every later upgrade, winget's included.
$script:GitComponents = 'gitlfs,assoc,assoc_sh,scalar'
$script:GitInstallerArgs = "/o:UseCredentialManager=Disabled /COMPONENTS=$($script:GitComponents)"

function Get-GitSelectedComponents {
    foreach ($key in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\Git_is1', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\Git_is1') {
        $v = (Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue).'Inno Setup: Selected Components'
        if ($null -ne $v) { return [string]$v }
    }
    return $null
}

# An existing Git installed with the default components is reinstalled once (same version,
# winget --force) with the list above. Check -> act -> verify against the uninstall entry.
function Repair-GitComponents {
    $selected = Get-GitSelectedComponents
    if ($null -eq $selected) { return $true }   # not an Inno install we can read; nothing to do
    $unwanted = @($selected -split ',' | Where-Object { $_ -in @('ext', 'ext\shellhere', 'ext\guihere') })
    if ($unwanted.Count -eq 0) { return $true }
    if (-not $script:WingetReady) {
        Write-Host "Git still has the Explorer 'Git Bash/GUI here' components ($($unwanted -join ', ')); winget is needed to reinstall it without them." -ForegroundColor Yellow
        return $false
    }
    Write-Host "Reinstalling Git without the Explorer 'Git Bash/GUI here' entries (script 7 owns that menu)..." -ForegroundColor Cyan
    Install-WingetPackage 'Git.Git' 'Git (components)' -Force -ExtraArgs @('--scope', 'machine', '--custom', $script:GitInstallerArgs) | Out-Null
    $selected = Get-GitSelectedComponents
    $left = @("$selected" -split ',' | Where-Object { $_ -in @('ext\shellhere', 'ext\guihere') })
    if ($left.Count -gt 0) {
        Write-Host "Git components still include $($left -join ', ') after the reinstall." -ForegroundColor Red
        return $false
    }
    Write-Host "Git components now: $selected" -ForegroundColor Green
    return $true
}

# Visual C++ 2015-2022 runtimes, read where Microsoft's own installers record them:
# HKLM\SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\<arch>, Installed = 1 - in the 64-bit
# registry view for x64 and the 32-bit view (WOW6432Node) for x86.
function Test-VcRuntime([string]$Arch) {
    $view = if ($Arch -eq 'x86') { [Microsoft.Win32.RegistryView]::Registry32 } else { [Microsoft.Win32.RegistryView]::Registry64 }
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $view)
    try {
        $k = $base.OpenSubKey("SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\$Arch")
        if (-not $k) { return $false }
        try { return ([int]$k.GetValue('Installed', 0) -eq 1) } finally { $k.Close() }
    }
    finally { $base.Close() }
}

# Microsoft's own permalink, for when winget cannot run (the CI container): same signed bundle.
function Install-VcRedistDirect([string]$Arch) {
    $url = "https://aka.ms/vs/17/release/vc_redist.$Arch.exe"
    $file = Join-Path $script:CacheDir "vc_redist.$Arch.exe"
    try {
        New-Item -ItemType Directory -Path $script:CacheDir -Force | Out-Null
        [System.Net.WebClient]::new().DownloadFile($url, $file)
        if (-not (Test-TrustedSignature -Path $file -SignerPattern 'Microsoft Corporation')) {
            Write-Host "  $file is not validly signed by Microsoft; not run." -ForegroundColor Red
            Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
            return
        }
        $r = Invoke-CommandWithStatus -Label "Installing Visual C++ Redistributable $Arch" -FilePath $file -ArgumentList @('/install', '/quiet', '/norestart') -WatchProcess @('msiexec') -WatchService @('msiserver')
        Write-Host "  vc_redist.$Arch.exe exit $($r.ExitCode)" -ForegroundColor DarkGray
    }
    catch { Write-Host "  Visual C++ $Arch download/install failed: $($_.Exception.Message)" -ForegroundColor Red }
}

# Visual C++ x64 + x86 from Microsoft's installers (winget Microsoft.VCRedist.2015+.*), replacing
# Scoop's vcredist-aio (a third-party repack). Verified in the registry above, never by exit code.
# The Scoop copy is retired once both verify: its manifest has no uninstaller, so
# `scoop uninstall vcredist-aio` only deletes the repack's own folder and shim - the runtimes it
# once installed stay registered with Windows and are now owned by the Microsoft packages.
function Install-VcRedist {
    $ok = $true
    foreach ($vc in @(
        @{ Arch = 'x64'; Id = 'Microsoft.VCRedist.2015+.x64'; Name = 'Visual C++ Redistributable x64' },
        @{ Arch = 'x86'; Id = 'Microsoft.VCRedist.2015+.x86'; Name = 'Visual C++ Redistributable x86' }
    )) {
        if ($script:WingetReady) { Install-WingetPackage $vc.Id $vc.Name | Out-Null }
        elseif (-not (Test-VcRuntime $vc.Arch)) { Install-VcRedistDirect $vc.Arch }
        if (Test-VcRuntime $vc.Arch) { Write-Host "$($vc.Name): installed (VC\Runtimes\$($vc.Arch) Installed=1)." -ForegroundColor Green }
        else {
            Write-Host "$($vc.Name) is NOT installed (VC\Runtimes\$($vc.Arch) Installed is not 1)." -ForegroundColor Red
            $script:Failures.Add($vc.Name)
            $ok = $false
        }
    }
    if ($ok -and (Get-Command scoop -ErrorAction SilentlyContinue) -and (Test-ScoopPackageInstalled 'vcredist-aio')) {
        if (-not (Remove-ScoopCopy -Package 'vcredist-aio' -Name 'vcredist-aio (Visual C++ repack)')) { $script:Failures.Add('vcredist-aio (old Scoop copy)') }
    }
    return $ok
}

# nvm-windows itself, the way its project recommends: the setup of the newest stable release on
# GitHub (nvm-<version>-<arch>-setup.exe since 2.0; 1.x's nvm-setup.exe is gone), Authenticode-
# checked (signer Author Software Inc., read from the installed nvm.exe 2026-12-02), run silently.
# It is a per-user Inno setup: started from this elevated process it still installs for this
# account (the elevated token is the same account), into %LOCALAPPDATA%\Author Software\nvm, and
# writes the User NVM_HOME and the two User PATH entries itself.
#
# An official Node.js (the nodejs.org MSI in Program Files\nodejs, which step 0 installed from
# 2026-12-01 to 12-02) cannot stay next to it: in a silent install the setup "adopts" it
# (/OFFICIALNODE=adopt, the default, passed explicitly here) - it copies that version and the
# %APPDATA%\npm globals into nvm, then uninstalls the MSI. If that uninstall fails, the setup stops
# with a non-zero exit and rolls back (docs.nvm-windows.com/install/installers; NVM4106/NVM4115).
# A node.exe still running from Program Files\nodejs (Claude Code's MCP servers, the console
# relays) makes it fail, which is what a run-all on a second PC hit on 2026-12-02: step 0 failed
# after 52 s and nvm was not installed. Those processes run a Node that is being removed anyway,
# so they are stopped first, by name in the log (the owner's call, 2026-12-02); their apps start
# them again on the Node from nvm. The setup writes its log next to the download, and the end of
# that log is printed when it fails.
function Stop-OfficialNodeProcesses {
    $prefix = (Join-Path $env:ProgramFiles 'nodejs').TrimEnd('\') + '\'
    $running = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $p = $null; try { $p = $_.Path } catch { }
        $p -and $p.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
    })
    if ($running.Count -eq 0) { return }
    Write-Host ("Stopping {0} process(es) that run the old Node.js MSI, so nvm's setup can remove it: {1}. Restart Claude Code and cloudflared\start-console.bat afterwards if they do not come back on their own." -f $running.Count, (($running | ForEach-Object { "$($_.Name)#$($_.Id)" }) -join ', ')) -ForegroundColor Yellow
    $running | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
}

function Install-NvmDirect {
    try {
        $rel = Invoke-RestMethod 'https://api.github.com/repos/coreybutler/nvm-windows/releases/latest' -TimeoutSec 60 -Headers @{ 'User-Agent' = 'PCSetup' }
        $arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' }
        $asset = @($rel.assets | Where-Object { $_.name -match ('^nvm-[\d.]+-' + $arch + '-setup\.exe$') }) | Select-Object -First 1
        if (-not $asset) { Write-Host "  nvm-windows $($rel.tag_name) has no $arch setup asset ($((@($rel.assets.name)) -join ', '))." -ForegroundColor Red; return }
        New-Item -ItemType Directory -Path $script:CacheDir -Force | Out-Null
        $file = Join-Path $script:CacheDir $asset.name
        [System.Net.WebClient]::new().DownloadFile($asset.browser_download_url, $file)
        if (-not (Test-TrustedSignature -Path $file -SignerPattern 'Author Software Inc\.')) {
            Write-Host "  $($asset.name) is not signed by Author Software Inc.; deleted, not run." -ForegroundColor Red
            Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
            return
        }
        Stop-OfficialNodeProcesses
        $setupLog = Join-Path $script:CacheDir 'nvm-setup.log'
        Remove-Item -LiteralPath $setupLog -Force -ErrorAction SilentlyContinue
        $r = Invoke-CommandWithStatus -Label "Installing nvm-windows $($rel.tag_name)" -FilePath $file -ArgumentList @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-', '/OFFICIALNODE=adopt', "/LOG=$setupLog")
        Write-Host "  $($asset.name) exit $($r.ExitCode)" -ForegroundColor DarkGray
        if ($r.ExitCode -ne 0) {
            Write-Host "  nvm's setup failed; the end of its log ($setupLog):" -ForegroundColor Red
            Get-Content -LiteralPath $setupLog -Tail 25 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
        }
    }
    catch { Write-Host "  nvm-windows download/install failed: $($_.Exception.Message)" -ForegroundColor Red }
}

# The Node.js version this PC already runs, as nvm wants it ('26.14.0'): nvm's own default first,
# then the old nodejs.org MSI's node.exe, then the 1.x draft's version folders. 'lts' when there
# is none (a fresh machine). Read by running node, never from a folder name.
function Get-PreviousNodeVersion {
    $candidates = @((Join-Path (Get-NvmNodeDir) 'node.exe'), (Join-Path $env:ProgramFiles 'nodejs\node.exe'))
    $candidates += @(Get-ChildItem -LiteralPath $script:NvmMachineRoot -Directory -Filter 'v*' -ErrorAction SilentlyContinue |
        Sort-Object Name -Descending | ForEach-Object { Join-Path $_.FullName 'node.exe' })
    foreach ($exe in $candidates) {
        if (-not (Test-Path -LiteralPath $exe)) { continue }
        $v = Get-ToolVersion -Exe $exe -Pattern '^v\d+\.\d+\.\d+'
        if ("$v".Trim() -match '^v(\d+\.\d+\.\d+)$') { return $Matches[1] }
    }
    return 'lts'
}

# What nvm's installer sets for the account, re-asserted on every run (Scoop's `nvm` uninstaller,
# run later by Remove-NvmLeftovers, deletes NVM_HOME whatever it points at): User NVM_HOME = the
# nvm folder, and the nvm folder + its .nodejs junction on the User PATH. Node is per-user, so
# nothing of it goes on the machine PATH.
function Set-NvmUserEnvironment {
    $home_ = Get-NvmHome
    $ok = $true
    if ([Environment]::GetEnvironmentVariable('NVM_HOME', 'User') -ne $home_) { [Environment]::SetEnvironmentVariable('NVM_HOME', $home_, 'User') }
    if ([Environment]::GetEnvironmentVariable('NVM_HOME', 'User') -ne $home_) { Write-Host "User NVM_HOME did not read back as $home_." -ForegroundColor Red; $ok = $false }
    $env:NVM_HOME = $home_
    foreach ($entry in $home_, (Get-NvmNodeDir)) {
        if (-not (Test-PathHasEntry 'User' $entry)) { $null = Set-PathEntryAfter -Scope User -Entry $entry }
        if (-not (Test-PathHasEntry 'User' $entry)) { Write-Host "User PATH lacks $entry." -ForegroundColor Red; $ok = $false }
    }
    Refresh-SetupEnvironment
    return $ok
}

# nvm-windows 2.x for this account, then Node.js through it: the version the PC had, else the LTS
# (2026-12-02, the owner's call: "debe venir de nvm"; it had moved to the nodejs.org MSI on
# 2026-12-01). Installed from its own setup, the way its README recommends, not through winget.
# Verified by running node and npm from the .nodejs junction and by `nvm default`.
function Install-NodeLts {
    $nvm = Get-NvmExe
    if (-not $nvm) { Install-NvmDirect; $nvm = Get-NvmExe }
    if (-not $nvm) {
        Write-Host "nvm-windows is not installed ($(Get-NvmHome)\nvm.exe missing)." -ForegroundColor Red
        return $false
    }
    $ok = Set-NvmUserEnvironment

    # The version this PC already had becomes nvm's default (the owner's ask, 2026-12-02: keep
    # what was there, installed through nvm), else the newest LTS. `nvm use` moves the .link
    # junction, which every new shell of this account picks up. The npm globals live in
    # C:\ProgramData\npm, outside any version folder, so they carry over.
    $target = Get-PreviousNodeVersion
    Write-Host "Node.js version for nvm: $target" -ForegroundColor Cyan
    $inst = Invoke-CommandWithStatus -Label "nvm install $target" -FilePath $nvm -ArgumentList @('install', $target)
    if ($inst.ExitCode -ne 0) { Write-Host "  nvm install $target exit $($inst.ExitCode)" -ForegroundColor Yellow }
    # Link mode, never shim mode (see the top of this section). Asked for only when the junction
    # is not there, so an already-linked install is not touched.
    $nodeDir = Get-NvmNodeDir
    if (-not ((Get-Item -LiteralPath $nodeDir -Force -ErrorAction SilentlyContinue).LinkType)) {
        $mode = Invoke-CommandWithStatus -Label 'nvm use link' -FilePath $nvm -ArgumentList @('use', 'link')
        if ($mode.ExitCode -ne 0) { Write-Host "  nvm use link exit $($mode.ExitCode)" -ForegroundColor Yellow }
    }
    $use = Invoke-CommandWithStatus -Label "nvm use $target" -FilePath $nvm -ArgumentList @('use', $target)
    if ($use.ExitCode -ne 0) { Write-Host "  nvm use $target exit $($use.ExitCode)" -ForegroundColor Yellow }
    $node = Get-InstalledNode
    if (-not $node) {
        Write-Host "nvm use $target left no node.exe in ${nodeDir}: $(("$($inst.Output)`n$($use.Output)").Trim())" -ForegroundColor Red
        return $false
    }
    $nodeVersion = "$(Get-ToolVersion -Exe $node -Pattern '^v\d+\.')".Trim()
    $npmVersion = "$(Get-ToolVersion -Exe (Join-Path $nodeDir 'npm.cmd') -Pattern '^\d+\.\d+')".Trim()
    if (-not $nodeVersion) { Write-Host "node.exe does not run: $node" -ForegroundColor Red; return $false }
    if (-not $npmVersion) { Write-Host "npm does not run: $(Join-Path $nodeDir 'npm.cmd')" -ForegroundColor Red; return $false }
    $default = "$((Invoke-Native -FilePath $nvm -ArgumentList @('default')).Output)"
    if ($default -notmatch [regex]::Escape($nodeVersion)) {
        Write-Host "nvm default says '$($default.Trim())', $nodeDir runs $nodeVersion." -ForegroundColor Red; $ok = $false
    }
    if ($target -ne 'lts' -and $nodeVersion -ne "v$target") {
        Write-Host "The default Node is $nodeVersion, expected v$target (the version this PC had)." -ForegroundColor Red; $ok = $false
    }
    Write-Host "Node.js $nodeVersion, npm $npmVersion (nvm-windows, $nodeDir, this account only)" -ForegroundColor Green
    return $ok
}

# The nodejs.org MSI that step 0 installed between 2026-12-01 and 2026-12-02 (OpenJS.NodeJS.LTS)
# is retired once nvm's Node verified: Program Files\nodejs comes off the machine PATH first, then
# the MSI is uninstalled - but only when no process runs from that folder (the console relays,
# MCP servers): an MSI uninstall would have Restart Manager close them. Then it is a note, and the
# next step 0 run finishes it. Returns $true unless the uninstall ran and did not verify.
function Remove-NodeMsi {
    $dir = Join-Path $env:ProgramFiles 'nodejs'
    $dirKey = ConvertTo-PathKey $dir
    $ok = Remove-PathEntries -Scope Machine -Match { param($p) $p -eq $dirKey }.GetNewClosure() -Why '(Node now comes from nvm)'
    # Its uninstall entry, which outlives the folder when the files were deleted by hand (this PC,
    # 2026-12-02): then only msiexec /x clears it, and there is nothing left to close.
    $getEntry = {
        Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall' -ErrorAction SilentlyContinue |
            ForEach-Object { Get-ItemProperty -LiteralPath $_.PSPath -ErrorAction SilentlyContinue } |
            Where-Object { "$($_.DisplayName)" -eq 'Node.js' -and "$($_.PSChildName)" -match '^\{[0-9A-F-]+\}$' } | Select-Object -First 1
    }
    if (-not (Test-Path -LiteralPath (Join-Path $dir 'node.exe'))) {
        $entry = & $getEntry
        if (-not $entry) { return $ok }
        $r = Invoke-CommandWithStatus -Label 'Removing the Node.js MSI registration (msiexec)' -FilePath 'msiexec.exe' -ArgumentList @('/x', $entry.PSChildName, '/qn', '/norestart') -WatchProcess @('msiexec') -WatchService @('msiserver')
        Write-Host "  msiexec /x exit $($r.ExitCode)" -ForegroundColor DarkGray
        if (& $getEntry) { Write-Host "The old Node.js MSI ($($entry.DisplayVersion)) is still registered; its folder is already gone." -ForegroundColor Red; return $false }
        Write-Host "Removed the old Node.js MSI registration ($($entry.DisplayVersion))." -ForegroundColor Green
        return $ok
    }
    $prefix = $dir.TrimEnd('\') + '\'
    $running = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $p = $null; try { $p = $_.Path } catch { }
        $p -and $p.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
    })
    if ($running.Count -gt 0) {
        Write-Host ("The old Node.js MSI in {0} stays for now: {1} process(es) run from it ({2}). Restart them (cloudflared\start-console.bat for the console relays, Claude Code for its MCP servers) and rerun step 0 to remove it." -f $dir, $running.Count, (($running | ForEach-Object { "$($_.Name)#$($_.Id)" }) -join ', ')) -ForegroundColor Yellow
        return $ok
    }
    if ($script:WingetReady) {
        $r = Invoke-CommandWithStatus -Label 'Removing the Node.js MSI (winget)' -FilePath 'winget.exe' -ArgumentList @('uninstall', '--id', 'OpenJS.NodeJS.LTS', '-e', '--silent', '--disable-interactivity', '--accept-source-agreements') -WatchProcess @('msiexec') -WatchService @('msiserver')
        Write-Host "  winget uninstall OpenJS.NodeJS.LTS exit $($r.ExitCode)" -ForegroundColor DarkGray
    }
    if (Test-Path -LiteralPath (Join-Path $dir 'node.exe')) {
        $entry = Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall' -ErrorAction SilentlyContinue |
            ForEach-Object { Get-ItemProperty -LiteralPath $_.PSPath -ErrorAction SilentlyContinue } |
            Where-Object { "$($_.DisplayName)" -match '^Node\.js' -and "$($_.PSChildName)" -match '^\{[0-9A-F-]+\}$' } | Select-Object -First 1
        if ($entry) {
            $r = Invoke-CommandWithStatus -Label 'Removing the Node.js MSI (msiexec)' -FilePath 'msiexec.exe' -ArgumentList @('/x', $entry.PSChildName, '/qn', '/norestart') -WatchProcess @('msiexec') -WatchService @('msiserver')
            Write-Host "  msiexec /x exit $($r.ExitCode)" -ForegroundColor DarkGray
        }
    }
    if (Test-Path -LiteralPath (Join-Path $dir 'node.exe')) {
        Write-Host "The old Node.js MSI is still in $dir." -ForegroundColor Red
        return $false
    }
    Write-Host "Removed the old Node.js MSI ($dir); Node comes from nvm." -ForegroundColor Green
    return $ok
}

# npm's global prefix for every account: C:\ProgramData\npm (2026-12-01). By default npm -g goes
# to %APPDATA%\npm of whoever runs it, so the CLIs script 3 installs elevated existed for one
# account only. Set machine-wide through NPM_CONFIG_PREFIX (env beats every npmrc except the
# command line), the folder is admins-write / Users read+execute (a CLI on every account's PATH
# must not be writable by any of them), and it sits on the machine PATH. Node itself is per-user
# (nvm-windows 2.x), so another account runs these CLIs only once it has its own nvm + Node.
# Verified by asking npm itself: `npm config get prefix`.
function Set-NpmGlobalPrefix {
    $prefix = Join-Path $env:ProgramData 'npm'
    $ok = $true
    if (-not (Set-DirectoryAcl -Path $prefix -ReadSids @('S-1-5-32-545'))) { $ok = $false }
    if ([Environment]::GetEnvironmentVariable('NPM_CONFIG_PREFIX', 'Machine') -ne $prefix) {
        [Environment]::SetEnvironmentVariable('NPM_CONFIG_PREFIX', $prefix, 'Machine')
    }
    # A per-user value would override the machine one for that account.
    $userPrefix = [Environment]::GetEnvironmentVariable('NPM_CONFIG_PREFIX', 'User')
    if ($userPrefix -and $userPrefix -ne $prefix) { [Environment]::SetEnvironmentVariable('NPM_CONFIG_PREFIX', $null, 'User') }
    $env:NPM_CONFIG_PREFIX = $prefix
    if (-not (Set-PathEntryAfter -Scope Machine -Entry $prefix)) { $ok = $false }
    Refresh-SetupEnvironment
    $npm = Join-Path (Get-NvmNodeDir) 'npm.cmd'
    $got = (Invoke-Native -FilePath $npm -ArgumentList @('config', 'get', 'prefix')).Output
    $got = @("$got" -split "`r?`n" | Where-Object { $_ -match '\S' } | Select-Object -Last 1)
    $got = if ($got.Count) { $got[0].Trim().TrimEnd('\') } else { '' }
    if ([Environment]::GetEnvironmentVariable('NPM_CONFIG_PREFIX', 'Machine') -ne $prefix) {
        Write-Host "NPM_CONFIG_PREFIX (machine) did not read back as $prefix." -ForegroundColor Red; $ok = $false
    }
    if ($got -ine $prefix) {
        Write-Host "npm config get prefix says '$got', expected '$prefix'." -ForegroundColor Red; $ok = $false
    }
    if ($ok) { Write-Host "npm global prefix: $prefix (machine-wide, on the machine PATH)." -ForegroundColor Green }
    return $ok
}

# Deletes a folder that only an older Node/nvm layout used, unless a process still runs from it
# (the console relays started by console-health.ps1, Claude Code's MCP servers): killing live
# services is not step 0's call, so that is a note and the next run finishes it. $false only when
# the delete ran and the folder is still there.
function Remove-UnusedNodeFolder([string]$Path, [string]$What) {
    if (-not (Test-Path -LiteralPath $Path)) { return $true }
    $prefix = $Path.TrimEnd('\') + '\'
    $running = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $p = $null; try { $p = $_.Path } catch { }
        $p -and $p.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
    })
    if ($running.Count -gt 0) {
        Write-Host ("{0} {1} kept for now: {2} process(es) still run from it ({3}). Restart them (cloudflared\start-console.bat for the console relays, Claude Code for its MCP servers) and rerun step 0 to remove it." -f $What, $Path, $running.Count, (($running | ForEach-Object { "$($_.Name)#$($_.Id)" }) -join ', ')) -ForegroundColor Yellow
        return $true
    }
    # A junction is removed as a link, never walked into (its target is a live version folder).
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($item -and $item.LinkType) { [IO.Directory]::Delete($Path, $false) }
    else { Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $Path) { Write-Host "Could not delete $What $Path." -ForegroundColor Red; return $false }
    Write-Host "Removed $What $Path." -ForegroundColor Green
    return $true
}

# What older Node layouts left behind, retired once Node from nvm-windows 2.x verified:
# - Scoop's nvm (the same nvm-windows 2.0, in shim mode under scoop\persist\nvm): `scoop uninstall
#   nvm`, then its persist folder (old Node versions plus the npm globals installed into them;
#   script 3 reinstalls the CLIs into C:\ProgramData\npm). Its uninstaller deletes the User
#   NVM_HOME whatever it points at, so Set-NvmUserEnvironment re-asserts it at the end.
# - The machine-wide 1.x draft of 2026-12-02: C:\ProgramData\nvm, the C:\nvm4w\nodejs symlink, the
#   machine NVM_HOME/NVM_SYMLINK and their PATH entries (literal or %NVM_...%).
# - PATH entries into Scoop's nvm and %APPDATA%\npm (the per-user prefix the Node MSI adds).
# - HKCU "Node.js ... via nvm-windows" uninstall entries whose folder no longer exists.
# Returns $true when nothing is left that should be gone by now.
function Remove-NvmLeftovers {
    $ok = $true
    if ((Get-Command scoop -ErrorAction SilentlyContinue) -and (Test-ScoopPackageInstalled 'nvm')) {
        if (-not (Remove-ScoopCopy -Package 'nvm' -Name "nvm from Scoop (Node.js comes from this account's nvm-windows now)")) { $ok = $false }
    }
    $scoopRoot = if ($env:SCOOP) { $env:SCOOP } else { Join-Path $env:USERPROFILE 'scoop' }
    if (-not (Remove-UnusedNodeFolder (Join-Path $scoopRoot 'persist\nvm') "Scoop's old nvm folder")) { $ok = $false }
    if (-not (Remove-UnusedNodeFolder (Join-Path $script:NvmMachineLink 'nodejs') 'the old nvm 1.x symlink')) { $ok = $false }
    if ((Test-Path -LiteralPath $script:NvmMachineLink) -and -not @(Get-ChildItem -LiteralPath $script:NvmMachineLink -Force -ErrorAction SilentlyContinue).Count) {
        if (-not (Remove-UnusedNodeFolder $script:NvmMachineLink 'the empty nvm 1.x folder')) { $ok = $false }
    }
    if (-not (Remove-UnusedNodeFolder $script:NvmMachineRoot 'the old machine-wide nvm 1.x folder')) { $ok = $false }

    # %NVM_HOME% / %NVM_SYMLINK% are matched as written: expanded, they would now name this
    # account's nvm, which must stay.
    foreach ($scope in 'Machine', 'User') {
        $parts = @(Get-PathParts $scope)
        $kept = @($parts | Where-Object { $_ -notmatch '^\s*%NVM_(HOME|SYMLINK)%\\?\s*$' })
        if ($kept.Count -ne $parts.Count) {
            Set-PathParts $scope $kept
            Write-Host "  $scope PATH: removed the %NVM_HOME% / %NVM_SYMLINK% entries (Node is per-user now)." -ForegroundColor Green
        }
    }
    $gone = @((ConvertTo-PathKey $script:NvmMachineRoot), (ConvertTo-PathKey (Join-Path $script:NvmMachineLink 'nodejs')), (ConvertTo-PathKey (Join-Path $env:APPDATA 'npm')))
    foreach ($scope in 'User', 'Machine') {
        if (-not (Remove-PathEntries -Scope $scope -Match { param($p) $p -match '\\scoop\\(apps|persist)\\nvm(\\|$)' -or $gone -contains $p }.GetNewClosure() -Why '(old nvm / per-user npm prefix)')) { $ok = $false }
    }
    foreach ($name in 'NVM_HOME', 'NVM_SYMLINK') {
        # Machine: Node is per-user, so neither belongs there. User: only the ones into Scoop's
        # nvm or the 1.x layout; the User NVM_HOME of nvm-windows 2.x stays.
        $old = '\\scoop\\(apps|persist)\\nvm(\\|$)|^' + [regex]::Escape($script:NvmMachineRoot) + '\\?$|^' + [regex]::Escape($script:NvmMachineLink) + '(\\|$)'
        if ([Environment]::GetEnvironmentVariable($name, 'Machine')) { [Environment]::SetEnvironmentVariable($name, $null, 'Machine') }
        if ([Environment]::GetEnvironmentVariable($name, 'Machine')) { Write-Host "Machine $name is still set." -ForegroundColor Red; $ok = $false }
        $v = [Environment]::GetEnvironmentVariable($name, 'User')
        if ($v -and $v -match $old) { [Environment]::SetEnvironmentVariable($name, $null, 'User') }
        if ([Environment]::GetEnvironmentVariable($name, 'User') -match $old) { Write-Host "User $name still points at an old nvm." -ForegroundColor Red; $ok = $false }
    }
    Remove-Item -Path 'Env:NVM_SYMLINK' -ErrorAction SilentlyContinue

    foreach ($key in @(Get-ChildItem 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall' -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -like 'nvm4w-node-*' })) {
        $loc = (Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction SilentlyContinue).InstallLocation
        if ($loc -and -not (Test-Path -LiteralPath $loc)) {
            Remove-Item -LiteralPath $key.PSPath -Recurse -Force -ErrorAction SilentlyContinue
            if (Test-Path -LiteralPath $key.PSPath) { Write-Host "Could not remove the stale uninstall entry $($key.PSChildName)." -ForegroundColor Red; $ok = $false }
            else { Write-Host "Removed the stale uninstall entry $($key.PSChildName) ($loc is gone)." -ForegroundColor Green }
        }
    }
    if (-not (Set-NvmUserEnvironment)) { $ok = $false }
    return $ok
}

# WSL presence without reading wsl.exe's (localized) text: the WSL package installs
# Program Files\WSL\wsl.exe, and its wsl.exe answers `--version` with exit 0. The inbox
# System32\wsl.exe stub that exists with the optional feature alone does neither.
function Test-WslInstalled {
    if (Test-Path -LiteralPath (Join-Path $env:ProgramFiles 'WSL\wsl.exe')) { return $true }
    if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) { return $false }
    return ((Invoke-ProcessCapture -FilePath 'wsl.exe' -ArgumentList @('--version')).ExitCode -eq 0)
}

# WSL2 (Docker Desktop included) takes up to half the RAM without a .wslconfig: 8 GB on the 16 GB
# laptop, where its vmmem held 4.3 GB while FFXIV ran the machine out of memory (2026-11-20).
# Capped at 4 GB when there is no .wslconfig; an existing one is the user's and is left alone.
# Applies at the next WSL start. Moved here from 2-setup-windows.bat (step 0 owns WSL). Returns
# $true when the file exists afterwards (a user file without a memory= line is a note).
function Set-WslMemoryCap {
    $wslCfg = Join-Path $env:USERPROFILE '.wslconfig'
    if (-not (Test-Path -LiteralPath $wslCfg)) {
        try { [IO.File]::WriteAllText($wslCfg, "[wsl2]`r`nmemory=4GB`r`n", (New-Object Text.ASCIIEncoding)) }
        catch { Write-Host "Could not write ${wslCfg}: $($_.Exception.Message)" -ForegroundColor Red; return $false }
        $text = [IO.File]::ReadAllText($wslCfg)
        if ($text -notmatch '(?m)^\[wsl2\]' -or $text -notmatch '(?m)^memory=4GB') {
            Write-Host "$wslCfg did not read back as [wsl2] memory=4GB." -ForegroundColor Red
            return $false
        }
        Write-Host "WSL memory cap: 4 GB ($wslCfg)." -ForegroundColor Green
        return $true
    }
    if ([IO.File]::ReadAllText($wslCfg) -match '(?m)^\s*memory\s*=') { Write-Host "WSL memory cap: set in $wslCfg (left as is)." -ForegroundColor Yellow }
    else { Write-Host "WSL memory cap: $wslCfg exists without a memory= line, left as is." -ForegroundColor Yellow }
    return $true
}

# Is this a laptop? Asked of the firmware's own description, never of "has a battery": a desktop
# on a USB UPS has a Win32_Battery too. Throws when Windows cannot be asked.
function Test-IsLaptop {
    if ([int](Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).PCSystemType -eq 2) { return $true }   # 2 = Mobile
    # Portable, laptop, notebook, hand held, sub notebook, tablet, convertible, detachable
    $portable = 8, 9, 10, 11, 14, 30, 31, 32
    $chassis = @(Get-CimInstance Win32_SystemEnclosure -ErrorAction Stop | ForEach-Object { $_.ChassisTypes })
    return (@($chassis | Where-Object { $portable -contains [int]$_ }).Count -gt 0)
}

# Current AC and DC maximum processor state of a plan: the last two hex values of /query (the
# labels around them are localized). Nothing when it cannot be read.
function Get-CpuMaxProcessorState([string]$Plan) {
    $hex = @([regex]::Matches(((powercfg /query $Plan SUB_PROCESSOR PROCTHROTTLEMAX) -join ' '), '0x[0-9a-fA-F]+') | ForEach-Object { [Convert]::ToInt32($_.Value, 16) })
    if ($hex.Count -ge 2) { $hex[-2]; $hex[-1] }
}

# LAPTOPS: CPU maximum processor state 90 % on AC and DC in EVERY power plan (after the 2026-11-20
# FFXIV crashes: at 100 % the i9-14900HX overheated). DESKTOPS are not capped (2026-12-18, the
# owner's call): the 90 an older run left is put back to 100; any other value is the user's and
# stays. Step 0 owns the power settings. Returns $true when every plan reads back right.
function Set-CpuMaxProcessorState {
    try { $laptop = Test-IsLaptop }
    catch { Write-Host "Could not tell whether this PC is a laptop: $($_.Exception.Message)" -ForegroundColor Red; return $false }
    $plans = @(powercfg /list | Select-String -Pattern '[0-9a-f-]{36}' | ForEach-Object { $_.Matches[0].Value })
    if ($plans.Count -eq 0) { Write-Host "powercfg /list returned no power plans." -ForegroundColor Red; return $false }
    $cpuBad = @()
    foreach ($s in $plans) {
        $now = @(Get-CpuMaxProcessorState $s)
        if ($laptop) {
            powercfg /setacvalueindex $s SUB_PROCESSOR PROCTHROTTLEMAX 90 | Out-Null
            powercfg /setdcvalueindex $s SUB_PROCESSOR PROCTHROTTLEMAX 90 | Out-Null
        }
        elseif ($now.Count -eq 2) {
            if ($now[0] -eq 90) { powercfg /setacvalueindex $s SUB_PROCESSOR PROCTHROTTLEMAX 100 | Out-Null }
            if ($now[1] -eq 90) { powercfg /setdcvalueindex $s SUB_PROCESSOR PROCTHROTTLEMAX 100 | Out-Null }
        }
        $now = @(Get-CpuMaxProcessorState $s)
        $capped = @($now | Where-Object { $_ -eq 90 }).Count
        $expected = if ($laptop) { 2 } else { 0 }
        if ($now.Count -ne 2 -or $capped -ne $expected) { $cpuBad += $s }
    }
    powercfg /setactive SCHEME_CURRENT | Out-Null
    $what = if ($laptop) { 'capped at 90 percent (laptop)' } else { 'not capped at 90 percent (desktop)' }
    if ($cpuBad.Count -gt 0) {
        Write-Host "CPU maximum processor state should be $what but is not in: $($cpuBad -join ', ')" -ForegroundColor Red
        return $false
    }
    Write-Host "CPU maximum processor state: $what in every power plan ($($plans.Count))." -ForegroundColor Green
    return $true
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
    # Returns $true when hypervisorlaunchtype had to be changed: that only takes effect after a
    # reboot, so WSL2 cannot start its VM in this boot.
    Write-Host "Ensuring Windows hypervisor launch settings..." -ForegroundColor Cyan
    $changed = $false
    foreach ($setting in 'hypervisorlaunchtype', 'vsmlaunchtype') {
        $current = (Invoke-Native -FilePath 'bcdedit.exe' -ArgumentList @('/enum', '{current}')).Output
        if ($current -match "(?im)^\s*$setting\s+Auto\s*$") { continue }
        & bcdedit /set $setting auto | Out-Null
        $current = (Invoke-Native -FilePath 'bcdedit.exe' -ArgumentList @('/enum', '{current}')).Output
        if ($current -match "(?im)^\s*$setting\s+Auto\s*$") {
            Write-Host "  $setting = Auto" -ForegroundColor Green
            if ($setting -eq 'hypervisorlaunchtype') { $changed = $true }
        }
        elseif ($setting -eq 'hypervisorlaunchtype') {
            Write-Host "Could not set hypervisorlaunchtype=auto; WSL2 cannot start its VM until it is." -ForegroundColor Red
            $script:Failures.Add('bcdedit hypervisorlaunchtype=auto')
        }
        else { Write-Host "Could not set $setting=auto. Continuing." -ForegroundColor Yellow }
    }
    return $changed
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
    # Set-CpuMaxProcessorState then caps the CPU at 90 % in every plan on a laptop (overheating).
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

function Set-ExplorerOpensThisPC {
    # File Explorer opens on "This PC" (drives) instead of Home (2026-12-01, the owner's ask).
    # The setting is Folder Options > General > "Open File Explorer to", stored per account as
    # HKCU\...\Explorer\Advanced LaunchTo (DWORD): 1 = This PC, 2 = Home/Quick access,
    # 3 = Downloads. Explorer reads it for every new window, so no restart is needed.
    # Check -> act -> verify, through the .NET registry API like Set-DarkMode.
    $keyPath = 'Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
    $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($keyPath)
    try {
        $current = $key.GetValue('LaunchTo', $null)
        if ($current -eq 1) {
            Write-Host "File Explorer already opens on This PC." -ForegroundColor Yellow
            return $true
        }
        $key.SetValue('LaunchTo', 1, [Microsoft.Win32.RegistryValueKind]::DWord)
        $after = $key.GetValue('LaunchTo', $null)
    } finally { $key.Close() }
    if ($after -eq 1) {
        Write-Host "File Explorer now opens on This PC instead of Home." -ForegroundColor Green
        return $true
    }
    Write-Host "File Explorer start folder did not read back as This PC (LaunchTo = $after)." -ForegroundColor Red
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

    # The WSL memory cap does not depend on WSL being installed yet: it applies at its next start.
    if (-not (Set-WslMemoryCap)) { $script:Failures.Add('WSL memory cap (.wslconfig)') }

    # WSL2 needs the WSL feature and VirtualMachinePlatform; HypervisorPlatform (the Windows
    # Hypervisor Platform API) stays because it was enabled before and costs nothing. Full Hyper-V
    # (Microsoft-Hyper-V-All) is NOT enabled any more (2026-12-01): WSL2 never needed it, it is
    # missing on Home, and Docker Desktop enables what it needs itself. A machine that already has
    # it keeps it - nothing here disables a feature.
    foreach ($featureName in @('Microsoft-Windows-Subsystem-Linux', 'VirtualMachinePlatform', 'HypervisorPlatform')) {
        $result = Enable-WindowsFeature -FeatureName $featureName
        if ($result -eq 'AlreadyEnabled') { continue }
        if ($result -eq 'NotAvailable') {
            # A feature this edition does not have cannot be enabled by hand after a reboot
            # either; Enable-WindowsFeature already said so.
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

    # Installed or not is decided by the WSL package itself (Program Files\WSL\wsl.exe, or a wsl.exe
    # that answers --version), never by matching "not installed" in wsl.exe's localized text.
    if (-not (Test-WslInstalled)) {
        # Cached Microsoft installer first (prefetched at the top of the run, signature checked);
        # winget + wsl --install only when there is none or it does not take. The MSI itself
        # needs no reboot - only the features do, and the loop above already tracked those.
        $installedFromCache = $false
        $msiPath = Complete-CachedDownload -Pending $script:WslMsiPending -Destination $script:WslMsiPath
        if ($msiPath) {
            if (Test-CachedMsiSignature $msiPath) {
                Write-Host "Installing WSL from the cached installer $msiPath..." -ForegroundColor Cyan
                $msiRun = Invoke-CommandWithStatus -Label 'Installing WSL (msi)' -FilePath 'msiexec.exe' -ArgumentList @('/i', $msiPath, '/quiet', '/norestart') -WatchProcess @('msiexec') -WatchService @('msiserver')
                if (Test-WslInstalled) {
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
        if (-not $installedFromCache) {
            if ($script:WingetReady) { Install-WingetPackage 'Microsoft.WSL' 'Windows Subsystem for Linux' | Out-Null }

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
        }
        if (-not (Test-WslInstalled)) {
            Write-Host "The WSL package is still not installed after this run." -ForegroundColor Yellow
            if (-not $requiresReboot) { $script:Failures.Add('WSL package (Microsoft.WSL)') }
        }
    }

    # The hypervisor must launch at boot for WSL2's VM. Checked on every run (bcdedit, not
    # localized), not only after reading "virtualization is not enabled" in wsl.exe's text: a
    # value that had to be changed only applies after a reboot.
    if (Ensure-HypervisorBoot) {
        Write-Host "The hypervisor was off at boot; WSL2 cannot start in this boot. Reboot Windows, then rerun 0-init-prereqs.bat." -ForegroundColor Yellow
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
# Set by Ensure-Winget below; every winget-backed install checks it.
$script:WingetReady = $false

# Set again by Enable-WslPrerequisites only when this run still needs a reboot.
$script:RebootFlagPath = Join-Path $env:ProgramData 'PCSetup\reboot-required.flag'
# %ProgramData%\PCSetup holds the reboot flag, the resume counter, downloaded installers (cache)
# and the portable bootstrap git that may be put on PATH - so no other account may write there.
# ProgramData hands Users create/write on new folders; this one is Administrators + SYSTEM only,
# and an existing folder is repaired. Checked with Get-Acl.
if (-not (Set-DirectoryAcl -Path (Split-Path -Parent $script:RebootFlagPath))) {
    $script:Failures.Add("ACL of $(Split-Path -Parent $script:RebootFlagPath) (Administrators + SYSTEM only)")
}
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

# File Explorer opens on This PC, not Home - a desktop preference like the theme above.
if ($env:PCSETUP_CI -eq '1') {
    Write-Host "SKIP: CI mode - skipping the File Explorer start folder (no desktop session)." -ForegroundColor Yellow
}
elseif (-not (Invoke-Logged 'File Explorer opens on This PC' { Set-ExplorerOpensThisPC })) {
    $script:Failures.Add('File Explorer start folder (This PC) did not stick (see above)')
}

# Best performance, never sleep (screen still turns off), so the run - and the PC afterwards -
# can be left alone. Before the downloads, so a long step 0 cannot be interrupted by sleep.
if ($env:PCSETUP_CI -eq '1') {
    Write-Host "SKIP: CI mode - skipping power settings (container)." -ForegroundColor Yellow
}
elseif (-not (Invoke-Logged 'Power settings' { Set-PerformancePowerNoSleep })) {
    $script:Failures.Add('Power settings (best performance / never sleep) did not stick (see above)')
}
# The CPU cap (90 % on laptops, none on desktops) in every plan, after the plan above is chosen (it covers that plan too).
if ($env:PCSETUP_CI -ne '1' -and -not (Invoke-Logged 'CPU maximum processor state' { Set-CpuMaxProcessorState })) {
    $script:Failures.Add('CPU maximum processor state (see above)')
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
            $needWsl = -not (Test-WslInstalled)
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
# Machine PATH hygiene: the user's Scoop shims off the machine PATH, Scoop's global shims after
# Windows' own folders (see Repair-ScoopMachinePath). Check -> act -> verify, every run.
if (-not (Repair-ScoopMachinePath)) { $script:Failures.Add('Machine PATH (Scoop shims) could not be repaired') }

# ---------------------------------------------
# winget first: Git, gh, 7-Zip, Node, Python, Java and the runtimes all come from it. Outside the
# container a winget that does not run is a failure (each installer below then falls back to a
# portable copy, or fails, and says so). Server Core cannot have App Installer, so CI never uses it.
# ---------------------------------------------
if ($env:PCSETUP_CI -eq '1') {
    Write-Host "SKIP: CI mode - no winget on Server Core; the fallbacks below are used." -ForegroundColor Yellow
    $script:WingetReady = $false
}
else {
    $script:WingetReady = Ensure-Winget
    if (-not $script:WingetReady) { $script:Failures.Add('winget (App Installer) does not run - the installers below fall back or fail') }
}

# ---------------------------------------------
# Git first, from its real installer (Git.Git, machine scope), before anything needs it.
#
# Scoop cannot function without git: "scoop update" and every "scoop bucket add" are git
# operations. The original order ran "scoop update" and only then installed git *through Scoop*,
# so on a machine without git the run died at "Scoop update failed" before ever reaching the line
# that would have fixed it. Now Git for Windows is installed for every account before Scoop
# exists. The portable MinGit zip (signature-checked) is only the fallback where winget cannot run
# - the CI container - and is removed again once an installed Git is there. gh is no longer
# bootstrapped at all: it comes from its MSI further down.
# ---------------------------------------------
$installedGit = Get-InstalledGit
if (-not $installedGit -and $script:WingetReady) {
    Install-WingetPackage 'Git.Git' 'Git' -ExtraArgs @('--scope', 'machine', '--custom', $script:GitInstallerArgs) | Out-Null
    Refresh-SetupEnvironment
    $installedGit = Get-InstalledGit
    if (-not $installedGit) { $script:Failures.Add('Git installer (Git.Git) did not verify') }
}
elseif (-not $installedGit -and $env:PCSETUP_CI -ne '1') {
    $script:Failures.Add('Git installer (Git.Git) - winget is not available')
}
if ($installedGit) {
    # /o:UseCredentialManager=Disabled is in $script:GitInstallerArgs: no credential store, keys
    # come from .secrets. Components: see Repair-GitComponents.
    if (-not (Repair-GitComponents)) { $script:Failures.Add("Git components (Explorer 'Git Bash/GUI here' still selected)") }
    $gitVersion = Get-ToolVersion -Exe $installedGit -Pattern '^git version'
    if ($gitVersion) { Write-Host "Git: $gitVersion ($installedGit)" -ForegroundColor Green }
    else { Write-Host "Git is installed but does not run: $installedGit" -ForegroundColor Red; $script:Failures.Add('Git does not run') }
    if (-not (Clear-GitSystemCredentialHelper $installedGit)) { $script:Failures.Add('Git system credential helper could not be removed') }
    $null = Remove-BootstrapCopy 'git'
}
else {
    $bootstrapArch = Get-BootstrapArchitecture
    if (-not (Install-BootstrapTool -Name 'git' -Command 'git' -Repo 'git-for-windows/git' `
            -AssetPattern "MinGit-*-$($bootstrapArch.MinGit).zip" -ExcludePattern '*busybox*' -BinSubPath 'cmd')) {
        $script:Failures.Add('git (portable MinGit fallback) - Scoop bucket operations will fail')
    }
}
# The gh bootstrap of older runs (a portable copy in ProgramData, put on PATH) is not used any more.
$null = Remove-BootstrapCopy 'gh'

# The repo's pre-commit hook (it stamps .v) lives in .githooks\, and git only runs it once
# core.hooksPath points there - a setting no clone carries, so on every freshly cloned machine
# the hook was silently off (.v stood still from 2026-10-18 to 2026-11-29). Set it in each
# PCSetup checkout this machine has: the one this run comes from (when run from a clone; the
# online run's temp workspace is not one) and Documents\PCSetup. A warning, never a failure.
Invoke-Logged 'git hooks' { Enable-PCSetupGitHooks } | Out-Null

# Chocolatey is no longer installed or used (2026-12-01): everything it used to provide comes from
# winget in machine scope or from Scoop. An existing Chocolatey is left alone, not uninstalled.

# Scoop stays for what has no installer: `scoop install -g` portables (OnTopReplica,
# TwitchDownloaderCLI), the nerd font, and Scoop's own helpers (innounp, dark). Its extractor is
# the installed 7-Zip (use_external_7zip, below).
if (-not (Get-Command scoop -ErrorAction SilentlyContinue)) {
    Write-Host "Installing Scoop..." -ForegroundColor Cyan
    try {
        $installer = Join-Path $env:TEMP 'scoop-install.ps1'
        Invoke-WebRequest -Uri 'https://get.scoop.sh' -OutFile $installer -UseBasicParsing -ErrorAction Stop
        & powershell -NoProfile -ExecutionPolicy Bypass -File $installer -RunAsAdmin
    }
    catch { Write-Host "Scoop install failed: $($_.Exception.Message)" -ForegroundColor Red }
    Refresh-SetupEnvironment
}

# From here on one failed item never aborts the rest (convention 4): each is verified against the
# real state and recorded in $script:Failures, and the script exits 1 listing them at the end.
# The throws used to stop everything at the first hiccup - a Temurin download error left Node,
# the .NET 3.5 collection and all of WSL undone, and script 3 then said "run step 0 first"
# about a step 0 that had run. Only true dependencies are gated: nothing installs through Scoop
# without Scoop.
$scoopReady = [bool](Get-Command scoop -ErrorAction SilentlyContinue)
if (-not $scoopReady) {
    Write-Host 'Scoop is not available after installation; every Scoop package below is skipped.' -ForegroundColor Red
    $script:Failures.Add('Scoop')
}

if ($scoopReady) {
    Write-Host "Updating Scoop..." -ForegroundColor Cyan
    # Scoop is a PowerShell script run in THIS session, under 'Stop': an error it writes would end
    # step 0 here, before Git's fallback, gh, 7-Zip, Python, Node and WSL. Caught and recorded.
    $global:LASTEXITCODE = 0
    try { $null = & scoop config aria2-enabled false; & scoop update }
    catch { Write-Host "scoop update: $($_.Exception.Message)" -ForegroundColor Yellow; $global:LASTEXITCODE = 1 }
    if ($LASTEXITCODE -ne 0) {
        # Not fatal for the installs below (they work from the buckets already on disk).
        Write-Host 'Scoop update failed; continuing with the buckets already on disk.' -ForegroundColor Yellow
        $script:Failures.Add('scoop update')
    }
}

if ($scoopReady) {
    foreach ($bucket in 'extras', 'versions', 'java', 'nerd-fonts') {
        $buckets = & scoop bucket list 2>$null | Out-String
        if ($buckets -match "(?m)^\s*$bucket\s+") { continue }
        Write-Host "Adding Scoop bucket: $bucket" -ForegroundColor Cyan
        try { & scoop bucket add $bucket } catch { Write-Host "scoop bucket add ${bucket}: $($_.Exception.Message)" -ForegroundColor Yellow }
        # Verify by listing again, not by the exit code.
        if ((& scoop bucket list 2>$null | Out-String) -notmatch "(?m)^\s*$bucket\s+") {
            Write-Host "Scoop bucket $bucket is not listed after 'scoop bucket add'." -ForegroundColor Red
            $script:Failures.Add("Scoop bucket $bucket")
        }
    }

}

# Git without its installer (CI, or the installer failed - already recorded): Scoop's full Git, not
# just MinGit, because script 7 needs git-bash.exe. With the installed Git verified, an old Scoop
# copy is retired.
if (-not (Get-InstalledGit)) {
    if ($scoopReady) {
        if (-not (Invoke-Logged 'Git (Scoop fallback)' { Install-ScoopPackage 'git' @('git') })) { $script:Failures.Add('Git') }
    }
    elseif (-not (Get-Command git -ErrorAction SilentlyContinue)) { $script:Failures.Add('Git') }
}
elseif ($scoopReady -and (Test-ScoopPackageInstalled 'git')) {
    if (-not (Remove-ScoopCopy -Package 'git' -Name 'Git')) { $script:Failures.Add('Git (old Scoop copy)') }
    Refresh-SetupEnvironment
}

# GitHub CLI from its MSI (GitHub.cli, machine scope: Program Files\GitHub CLI on the machine PATH),
# replacing the portable bootstrap and the Scoop copy, which is retired once the MSI verified.
if (-not (Install-InstalledOrScoop -Name 'GitHub CLI' -WingetId 'GitHub.cli' `
        -Found { Get-InstalledGh } -ScoopPackage 'gh' -Commands @('gh'))) { $script:Failures.Add('GitHub CLI') }
$ghExe = Get-InstalledGh
if (-not $ghExe) { $ghCmd = Get-Command gh -ErrorAction SilentlyContinue | Select-Object -First 1; if ($ghCmd) { $ghExe = $ghCmd.Source } }
$ghVersion = Get-ToolVersion -Exe $ghExe -Pattern '^gh version'
if ($ghVersion) { Write-Host "GitHub CLI: $ghVersion ($ghExe)" -ForegroundColor Green }
else { Write-Host "GitHub CLI does not run." -ForegroundColor Red; $script:Failures.Add('GitHub CLI does not run') }

# 7-Zip from its MSI (7zip.7zip, machine scope) - the one with the Explorer menu, for every account.
# Step 0 owns it (2026-12-01; it was a script 2 row plus Scoop's copy). Scoop then uses it as its
# extractor (use_external_7zip, which finds 7z on PATH - the MSI does not add itself, so its folder
# is appended to the machine PATH), and only then is Scoop's own 7zip retired, so Scoop is never
# without an extractor. The Scoop 7zip uninstaller only drops its own HKCU menu entries.
if (-not (Install-InstalledOrScoop -Name '7-Zip' -WingetId '7zip.7zip' -Found { Get-Installed7Zip } `
        -ScoopPackage '7zip' -Commands @('7z') -KeepScoopCopy)) { $script:Failures.Add('7-Zip') }
$sevenZip = Get-Installed7Zip
if ($sevenZip) {
    if (-not (Set-PathEntryAfter -Scope Machine -Entry (Split-Path -Parent $sevenZip))) { $script:Failures.Add('7-Zip on the machine PATH') }
    Refresh-SetupEnvironment
    $sevenZipVersion = Get-ToolVersion -Exe $sevenZip -ArgumentList @('i') -Pattern '7-Zip'
    $resolved = @(Get-Command 7z -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1)
    if (-not $sevenZipVersion) { Write-Host "7-Zip does not run: $sevenZip" -ForegroundColor Red; $script:Failures.Add('7-Zip does not run') }
    elseif ($resolved.Count -eq 0 -or $resolved[0].Source -ine $sevenZip) {
        Write-Host "7z resolves to $(if ($resolved.Count) { $resolved[0].Source } else { 'nothing' }), not $sevenZip." -ForegroundColor Red
        $script:Failures.Add('7z on PATH is not the installed 7-Zip')
    }
    else {
        Write-Host "7-Zip: $sevenZipVersion ($sevenZip)" -ForegroundColor Green
        if ($scoopReady) {
            $null = & scoop config use_external_7zip true
            if ((& scoop config use_external_7zip | Out-String) -match 'true') {
                Write-Host "Scoop extracts with the installed 7-Zip (use_external_7zip = true)." -ForegroundColor Green
                if (Test-ScoopPackageInstalled '7zip') {
                    if (-not (Remove-ScoopCopy -Package '7zip' -Name '7-Zip')) { $script:Failures.Add('7-Zip (old Scoop copy)') }
                    Refresh-SetupEnvironment
                }
            }
            else {
                Write-Host "scoop config use_external_7zip did not read back as true; Scoop's own 7zip is kept." -ForegroundColor Red
                $script:Failures.Add('Scoop use_external_7zip')
            }
        }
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
    $pyVersion = Get-ToolVersion -Exe $installedPython -Pattern '^Python 3\.'
    if ($pyVersion) { Write-Host "$pyVersion ($installedPython)" -ForegroundColor Green }
    else { Write-Host "Python is installed but does not run: $installedPython" -ForegroundColor Red; $script:Failures.Add('Python does not run') }
}

# Visual C++ 2015-2022 x64 + x86 from Microsoft's installers; Scoop's vcredist-aio repack is retired.
try { $null = Install-VcRedist }
catch { Write-Host "Visual C++ redistributables: $($_.Exception.Message)" -ForegroundColor Red; $script:Failures.Add('Visual C++ redistributables') }

# .NET Desktop Runtimes 8 and 9 (6 is out of support and no longer installed; an existing one is
# left alone). Verified with `dotnet --list-runtimes`, not winget's word.
$dotnetRuntimes = @(
    @{ Id = 'Microsoft.DotNet.DesktopRuntime.8'; Name = '.NET 8 Desktop Runtime'; Major = '8' },
    @{ Id = 'Microsoft.DotNet.DesktopRuntime.9'; Name = '.NET 9 Desktop Runtime'; Major = '9' }
)
if (-not $script:WingetReady) {
    # Server Core has no App Installer and it cannot be added: nothing can install these there.
    # Outside CI the missing winget is already recorded as a failure above.
    foreach ($runtime in $dotnetRuntimes) { Write-Host "SKIP: CI mode - $($runtime.Name) needs winget, which Server Core cannot have." -ForegroundColor Yellow }
}
else {
    foreach ($runtime in $dotnetRuntimes) { Install-WingetPackage $runtime.Id $runtime.Name | Out-Null }
    $dotnetExe = Join-Path $env:ProgramFiles 'dotnet\dotnet.exe'
    $runtimeList = if (Test-Path -LiteralPath $dotnetExe) { (Invoke-Native -FilePath $dotnetExe -ArgumentList @('--list-runtimes')).Output } else { '' }
    foreach ($runtime in $dotnetRuntimes) {
        if ($runtimeList -match "(?m)^Microsoft\.WindowsDesktop\.App $($runtime.Major)\.") { Write-Host "$($runtime.Name): present (dotnet --list-runtimes)." -ForegroundColor Green }
        else { Write-Host "$($runtime.Name) is not listed by dotnet --list-runtimes." -ForegroundColor Red; $script:Failures.Add($runtime.Name) }
    }
    # Retire .NET 6 left by older runs (out of support since 2024-11; the owner chose to drop it,
    # 2026-12-01). Machine scope, so winget uninstalls it from this elevated process, no prompt.
    if (Test-WingetPackageInstalled 'Microsoft.DotNet.DesktopRuntime.6') {
        Write-Host 'Removing the .NET 6 Desktop Runtime (out of support; 8 and 9 are installed)...' -ForegroundColor Cyan
        $null = Invoke-Native -FilePath 'winget.exe' -ArgumentList @('uninstall', '--id', 'Microsoft.DotNet.DesktopRuntime.6', '-e', '--all-versions', '--silent', '--accept-source-agreements', '--disable-interactivity')
        $after = if (Test-Path -LiteralPath $dotnetExe) { (Invoke-Native -FilePath $dotnetExe -ArgumentList @('--list-runtimes')).Output } else { '' }
        if ($after -match '(?m)^Microsoft\.WindowsDesktop\.App 6\.') { Write-Host '.NET 6 Desktop Runtime is still listed by dotnet --list-runtimes.' -ForegroundColor Red; $script:Failures.Add('.NET 6 removal') }
        else { Write-Host '.NET 6 Desktop Runtime removed.' -ForegroundColor Green }
    }
}

# Chocolatey is no longer used by anything here (2026-12-01). A copy left by an older run that holds
# no package but itself is removed: its folder, its PATH entry and its environment variables. One
# that still holds packages is left alone and named, since removing it would orphan them.
function Remove-UnusedChocolatey {
    $root = [Environment]::GetEnvironmentVariable('ChocolateyInstall', 'Machine')
    if (-not $root) { $root = Join-Path $env:ProgramData 'chocolatey' }
    $choco = Join-Path $root 'bin\choco.exe'
    if (-not (Test-Path -LiteralPath $choco)) { return }
    $pkgs = @((Invoke-Native -FilePath $choco -ArgumentList @('list', '--limit-output')).Output -split "`n" |
        Where-Object { $_ -match '^([^|\s]+)\|' } | ForEach-Object { ($_ -split '\|')[0] } |
        Where-Object { $_ -notmatch '^chocolatey(-.*-extension|-core\.extension)?$' })
    if ($pkgs.Count -gt 0) {
        Write-Host "Chocolatey still holds $($pkgs -join ', '); left in place (move them to winget, then it is removed here)." -ForegroundColor Yellow
        return
    }
    Write-Host "Removing Chocolatey (nothing uses it any more; it holds no package): $root" -ForegroundColor Cyan
    try { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction Stop } catch { Write-Host "  $($_.Exception.Message)" -ForegroundColor Yellow }
    $rootKey = $root.TrimEnd('\')
    $null = Remove-PathEntries -Scope Machine -Match { param($k) $k -like "$rootKey*" } -Why '(Chocolatey)'
    foreach ($scope in 'Machine', 'User') {
        foreach ($v in 'ChocolateyInstall', 'ChocolateyLastPathUpdate', 'ChocolateyToolsLocation') {
            if ([Environment]::GetEnvironmentVariable($v, $scope)) { [Environment]::SetEnvironmentVariable($v, $null, $scope) }
        }
    }
    Send-EnvironmentChange
    if ((Test-Path -LiteralPath $choco) -or [Environment]::GetEnvironmentVariable('ChocolateyInstall', 'Machine')) {
        Write-Host '  Chocolatey is still there.' -ForegroundColor Red; $script:Failures.Add('Chocolatey removal')
    }
    else { Write-Host '  Chocolatey removed.' -ForegroundColor Green }
}
try { Remove-UnusedChocolatey } catch { Write-Host "Chocolatey removal: $($_.Exception.Message)" -ForegroundColor Red; $script:Failures.Add('Chocolatey removal') }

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
foreach ($major in '17', '8') {
    $javaExe = Get-InstalledJdk $major
    if (-not $javaExe) { continue }   # Scoop fallback (already recorded) or not installed (recorded)
    # java -version writes to stderr; Invoke-Native merges it.
    $javaVersion = Get-ToolVersion -Exe $javaExe -ArgumentList @('-version') -Pattern 'version "'
    if ($javaVersion) { Write-Host "Java ${major}: $javaVersion" -ForegroundColor Green }
    else { Write-Host "Temurin Java $major is installed but does not run: $javaExe" -ForegroundColor Red; $script:Failures.Add("Temurin Java $major does not run") }
}

# Shortcuts left pointing at the removed Scoop copies (Unlock PDF's javaw, Git Bash pins) are
# repointed in place. javaw/java go through %JAVA_HOME%, which the Java 8 MSI keeps current.
if ($env:PCSETUP_CI -ne '1') {
    $null = Repair-ScoopShortcuts -TargetMap @{ 'javaw.exe' = '%JAVA_HOME%\bin\javaw.exe'; 'java.exe' = '%JAVA_HOME%\bin\java.exe' }
}

# nvm-windows 2.x + Node.js for this account (a per-user exception, see Get-NvmHome), then the
# machine-wide npm prefix, then the old nodejs.org MSI, Scoop's nvm and the 1.x draft are retired -
# in that order, so a failed install never leaves the machine with no Node at all. Script 3
# installs the npm CLIs into the prefix.
$nodeReady = $false
try { $nodeReady = [bool](Install-NodeLts) }
catch { Write-Host "Node.js through nvm: $($_.Exception.Message)" -ForegroundColor Red }
if (-not $nodeReady) {
    $script:Failures.Add("Node.js through nvm-windows ($(Get-NvmNodeDir)) does not run")
}
elseif (-not (Set-NpmGlobalPrefix)) {
    $script:Failures.Add('npm global prefix C:\ProgramData\npm (NPM_CONFIG_PREFIX, ACL, machine PATH)')
}
else {
    if (-not (Remove-NodeMsi)) { $script:Failures.Add('the old Node.js MSI (Program Files\nodejs) could not be removed (see above)') }
    if (-not (Remove-NvmLeftovers)) { $script:Failures.Add('old Node/nvm leftovers could not be removed (see above)') }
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
