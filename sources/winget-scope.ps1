# Auto-elevate to Administrator - only when run directly. It is meant to be dot-sourced, and then it
# must never relaunch or exit its caller.
if ($MyInvocation.InvocationName -ne '.' -and -not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Start-Process PowerShell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`"" -Verb RunAs
    exit
}

# winget-scope.ps1 - dot-sourced by 2-setup-windows.bat. Installs a winget package for EVERY
# account (machine scope) and migrates a per-user copy of it to that machine-wide install.
#
# Why: winget picks the per-user installer whenever a package offers one, so most of script 2's
# apps (WinSCP, BleachBit, Kiro, Claude Desktop, Sourcetree, GitHub Desktop, Rufus, ...) existed
# for the installing account only. The owner's rule is "installed for all users when possible",
# and the existing per-user copies on this PC are migrated (decision of 2026-12-01).
#
# Check -> act -> verify, with the real state re-queried every time:
#   1. Already machine-wide (winget list --scope machine, or for an MSIX row a provisioned Appx
#      package)? Done.
#   2. A per-user copy exists? Close ONLY processes running from that copy's own folder (found
#      through its HKCU uninstall entry), "winget uninstall --scope user", and verify it is gone.
#      User data and logins live in %APPDATA% / %LOCALAPPDATA% outside the program folder and
#      stay. EXCEPTION: when the per-user copy is the same MSIX package, it is NOT uninstalled -
#      removing an MSIX deletes its LocalState (the user's data), and the machine-wide install is
#      the very same package provisioned for every account; this account keeps its registration.
#   3. "winget install --scope machine"; for an MSIX row that winget did not provision (winget
#      answers "already installed" when the same package is registered for this user), the
#      package winget verified is downloaded and provisioned with Add-AppxProvisionedPackage.
#   4. Re-query; return $true only when the machine-wide copy is really there.
# Every step that fails says why and returns $false; nothing here throws past one package.

function Invoke-WingetQuiet {
    # winget with its output captured (it prints nothing useful while redirected anyway).
    # Returns @{ ExitCode; Output }.
    param([string[]]$Arguments)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    # -1 unless winget really ran: a missing winget throws before setting $LASTEXITCODE, and the
    # stale 0 of an earlier native command read as "listed" - installed - by Test-WingetScope.
    $code = -1
    try { $out = @(& winget.exe @Arguments 2>&1 | ForEach-Object { [string]$_ }); $code = $LASTEXITCODE }
    catch { $out = @($_.Exception.Message) }
    $ErrorActionPreference = $prev
    return @{ ExitCode = $code; Output = $out }
}

function Test-WingetScope {
    # True when winget lists the package as installed in the given scope ('machine' or 'user').
    param([Parameter(Mandatory = $true)][string]$Id, [Parameter(Mandatory = $true)][string]$Scope)
    $r = Invoke-WingetQuiet @('list', '--id', $Id, '-e', '--scope', $Scope, '--accept-source-agreements', '--disable-interactivity')
    return ($r.ExitCode -eq 0)
}

function Get-WingetInstalledName {
    # The Name column winget shows for an installed package in a scope (it is the uninstall
    # entry's DisplayName, possibly cut with an ellipsis). $null when not listed.
    param([string]$Id, [string]$Scope)
    $r = Invoke-WingetQuiet @('list', '--id', $Id, '-e', '--scope', $Scope, '--accept-source-agreements', '--disable-interactivity')
    if ($r.ExitCode -ne 0) { return $null }
    foreach ($raw in $r.Output) {
        # winget's spinner frames arrive in the same line, separated by CR: keep the last segment.
        $line = (([string]$raw) -split "`r")[-1]
        $idx = $line.IndexOf($Id, [StringComparison]::OrdinalIgnoreCase)
        if ($idx -gt 0) {
            $name = $line.Substring(0, $idx).Trim()
            # A truncated name ends in an ellipsis, which arrives as non-ASCII in the OEM code page.
            $name = ($name -replace '[^\x20-\x7E]+$', '').Trim()
            if ($name) { return $name }
        }
    }
    return $null
}

function Test-ProvisionedAppx {
    # True when an Appx/MSIX package whose DisplayName matches the wildcard is provisioned for
    # every account. $null when the provisioning list cannot be read (a check that could not run).
    param([Parameter(Mandatory = $true)][string]$Pattern)
    try { $all = @(Get-AppxProvisionedPackage -Online -ErrorAction Stop) }
    catch { return $null }
    return [bool]($all | Where-Object { $_.DisplayName -like $Pattern })
}

function Test-MachineScopeApp {
    param([Parameter(Mandatory = $true)][string]$Id, [string]$Appx)
    if (Test-WingetScope -Id $Id -Scope 'machine') { return $true }
    if ($Appx) { return [bool](Test-ProvisionedAppx -Pattern $Appx) }
    return $false
}

function Get-UserInstallRoot {
    # Folder of a per-user install, from its HKCU uninstall entry: InstallLocation, else the folder
    # of DisplayIcon / UninstallString (Squirrel apps: %LOCALAPPDATA%\<App>\Update.exe). Only a
    # folder strictly inside this account's profile is returned - it bounds which processes may be
    # closed, so it must never be a shared or system folder.
    param([string]$DisplayName)
    if (-not $DisplayName) { return $null }
    $match = @(Get-UserUninstallEntries -DisplayName $DisplayName)
    $tooBroad = @($env:USERPROFILE, $env:APPDATA, $env:LOCALAPPDATA, (Join-Path $env:LOCALAPPDATA 'Programs'), (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages')) |
        ForEach-Object { ([string]$_).TrimEnd('\') }
    foreach ($e in $match) {
        $cands = @()
        if ($e.InstallLocation) { $cands += ([string]$e.InstallLocation).Trim('"') }
        foreach ($v in @($e.DisplayIcon, $e.UninstallString)) {
            if (-not $v) { continue }
            $m = [regex]::Match([string]$v, '^\s*"?([A-Za-z]:\\[^"]+?\.exe)')
            if ($m.Success) { $cands += (Split-Path -Parent $m.Groups[1].Value) }
        }
        foreach ($c in $cands) {
            $full = $null
            try { $full = [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($c)).TrimEnd('\') } catch { continue }
            if (-not $full.StartsWith($env:USERPROFILE.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { continue }
            if ($tooBroad -contains $full) { continue }
            if (Test-Path -LiteralPath $full) { return $full }
        }
    }
    return $null
}

function Stop-ProcessesUnder {
    # Closes only processes whose executable lives under $Root. Returns how many were stopped.
    param([string]$Root)
    if (-not $Root) { return 0 }
    $prefix = $Root.TrimEnd('\') + '\'
    $running = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $p = $null; try { $p = $_.Path } catch { }
        $p -and $p.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
    })
    foreach ($proc in $running) { try { Stop-Process -Id $proc.Id -Force -ErrorAction Stop } catch { } }
    if ($running.Count -gt 0) { Start-Sleep -Seconds 2 }
    return $running.Count
}

function Invoke-WingetWithStatus {
    # Through the shared status line when status-line.ps1 is loaded, plainly otherwise.
    param([string]$Label, [string[]]$Arguments)
    if (Get-Command Invoke-CommandWithStatus -ErrorAction SilentlyContinue) {
        try { $null = Invoke-CommandWithStatus -Label $Label -FilePath winget.exe -ArgumentList $Arguments -WatchProcess msiexec -WatchService msiserver }
        catch { Write-Host "  $Label error: $($_.Exception.Message)" -ForegroundColor Yellow }
    } else {
        $null = Invoke-WingetQuiet $Arguments
    }
}

function Wait-Until {
    param([scriptblock]$Check, [int]$Seconds = 90)
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ($true) {
        if (& $Check) { return $true }
        if ((Get-Date) -gt $deadline) { return $false }
        Start-Sleep -Seconds 5
    }
}

function Get-UserUninstallEntries {
    # This account's uninstall entries (HKCU) whose DisplayName is $DisplayName, or starts with it.
    param([string]$DisplayName)
    if (-not $DisplayName) { return @() }
    $entries = @(Get-ChildItem 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall' -ErrorAction SilentlyContinue | ForEach-Object {
        try { Get-ItemProperty -LiteralPath $_.PSPath -ErrorAction Stop } catch { }
    } | Where-Object { $_.DisplayName })
    $match = @($entries | Where-Object { $_.DisplayName -eq $DisplayName })
    if ($match.Count -eq 0) {
        # winget cuts long names, so a prefix is allowed - but only when it is unambiguous: with two
        # candidates ("Foo" -> "Foo Desktop" and "Foo Desktop Helper") an uninstall could remove an
        # app nobody asked to migrate. Then nothing matches and the caller reports the copy as left.
        $wild = [Management.Automation.WildcardPattern]::Escape($DisplayName) + '*'
        $match = @($entries | Where-Object { $_.DisplayName -like $wild })
        if ($match.Count -gt 1) {
            Write-Host "  '$DisplayName' matches several uninstall entries ($(($match | ForEach-Object { $_.DisplayName }) -join '; ')); none is touched." -ForegroundColor Yellow
            return @()
        }
    }
    return $match
}

function Split-UninstallCommand {
    # '"C:\x\unins000.exe" /SILENT' -> @{ Exe = 'C:\x\unins000.exe'; Args = '/SILENT' }
    param([string]$Command)
    $c = ([string]$Command).Trim()
    $m = [regex]::Match($c, '^"([^"]+)"\s*(.*)$')
    # Unquoted: up to the first ".exe" - a per-user path can hold spaces ("C:\Users\Jane Doe\...").
    if (-not $m.Success) { $m = [regex]::Match($c, '^(.+?\.exe)(?:\s+(.*))?$', 'IgnoreCase') }
    if (-not $m.Success) { return $null }
    return @{ Exe = [Environment]::ExpandEnvironmentVariables($m.Groups[1].Value); Args = $m.Groups[2].Value.Trim() }
}

function Get-SilentUninstall {
    # The silent form of a per-user uninstall entry, from its QuietUninstallString or, without one,
    # from the installer type its UninstallString shows. $null when it cannot be made silent - an
    # uninstaller that might show a window or a prompt is never started (the run is unattended).
    param($Entry)
    if ($Entry.QuietUninstallString) {
        $q = Split-UninstallCommand $Entry.QuietUninstallString
        # Inno's /SILENT still shows a progress window; /VERYSILENT shows nothing.
        if ($q -and $q.Exe -match '\\unins\d+\.exe$') { $q.Args = '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART' }
        if ($q) { return $q }
    }
    $u = Split-UninstallCommand $Entry.UninstallString
    if (-not $u) { return $null }
    $leaf = Split-Path -Leaf $u.Exe
    if ($leaf -ieq 'msiexec.exe') {
        $g = [regex]::Match($u.Args, '\{[0-9A-Fa-f-]{36}\}')
        if ($g.Success) { return @{ Exe = 'msiexec.exe'; Args = "/x $($g.Value) /qn /norestart" } }
        return $null
    }
    if ($leaf -match '^unins\d+\.exe$') { return @{ Exe = $u.Exe; Args = '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART' } }
    if ($leaf -ieq 'Update.exe' -and $u.Args -match '--uninstall') { return @{ Exe = $u.Exe; Args = '--uninstall -s' } }
    if ($leaf -match '^(uninst|uninstall)') { return @{ Exe = $u.Exe; Args = (($u.Args + ' /S').Trim()) } }   # NSIS
    return $null
}

function Remove-WingetPortableUserCopy {
    # A winget "portable" package installed for this account (Rufus) has no uninstaller of its own:
    # its uninstall entry just says "winget uninstall --product-code <key>", and winget refuses that
    # elevated. It is only files: the package folder, its command link and the HKCU entry.
    param($Entry)
    $key = $Entry.PSChildName
    $pkgRoot = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'
    $dir = Join-Path $pkgRoot $key
    if ($Entry.InstallLocation) { $dir = ([string]$Entry.InstallLocation).Trim('"') }
    $full = [IO.Path]::GetFullPath($dir).TrimEnd('\')
    # Only ever a folder directly under this account's WinGet\Packages.
    if ((Split-Path -Parent $full) -ine $pkgRoot.TrimEnd('\')) { return $false }
    $links = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links'
    foreach ($l in @(Get-ChildItem -LiteralPath $links -Force -ErrorAction SilentlyContinue)) {
        $target = $null; try { $target = [string]$l.Target } catch { }
        if ($target -and $target.StartsWith($full + '\', [StringComparison]::OrdinalIgnoreCase)) { Remove-Item -LiteralPath $l.FullName -Force -ErrorAction SilentlyContinue }
    }
    if (Test-Path -LiteralPath $full) { Remove-Item -LiteralPath $full -Recurse -Force -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $Entry.PSPath -Recurse -Force -ErrorAction SilentlyContinue
    return (-not (Test-Path -LiteralPath $full))
}

function Invoke-UserUninstall {
    # Removes a per-user install with the rights the setup already has. "winget uninstall --scope
    # user" refuses to run elevated ("The package installed for user scope cannot be uninstalled
    # when running with administrator privileges", 2026-12-01), and running it unelevated instead
    # made WinSCP's uninstaller ask for admin rights - a UAC prompt in an unattended run. The app's
    # own uninstaller, started from this elevated process in its silent form, runs as this same
    # account (so it removes this account's copy) and asks nothing.
    param($Entry)
    if (([string]$Entry.UninstallString) -match '^\s*winget(\.exe)?\s') { return (Remove-WingetPortableUserCopy $Entry) }
    $cmd = Get-SilentUninstall $Entry
    if (-not $cmd) {
        Write-Host "  No silent uninstall known for '$($Entry.DisplayName)' ($($Entry.UninstallString)); not started." -ForegroundColor Yellow
        return $false
    }
    if ($cmd.Exe -ne 'msiexec.exe' -and -not (Test-Path -LiteralPath $cmd.Exe)) {
        Write-Host "  The uninstaller $($cmd.Exe) is missing." -ForegroundColor Yellow
        return $false
    }
    Write-Host "  Running: `"$($cmd.Exe)`" $($cmd.Args)" -ForegroundColor DarkGray
    try {
        $p = Start-Process -FilePath $cmd.Exe -ArgumentList $cmd.Args -WindowStyle Hidden -PassThru -ErrorAction Stop
        if (-not $p.WaitForExit(600000)) { Write-Host '  The uninstaller is still running after 10 minutes.' -ForegroundColor Yellow; return $false }
        return $true
    }
    catch { Write-Host "  Could not start the uninstaller: $($_.Exception.Message)" -ForegroundColor Yellow; return $false }
}

function Remove-UserScopeCopy {
    # Uninstalls the per-user copy of a winget package. $true when no per-user copy is left.
    param([Parameter(Mandatory = $true)][string]$Id, [string]$Name = $Id)
    $listed = Get-WingetInstalledName -Id $Id -Scope 'user'
    if (-not $listed) { return $true }
    $root = Get-UserInstallRoot -DisplayName $listed
    Write-Host "Removing the per-user copy of $Name ($listed) so it can be installed for every account..." -ForegroundColor Cyan
    if ($root) {
        $stopped = Stop-ProcessesUnder -Root $root
        if ($stopped -gt 0) { Write-Host "  Closed $stopped process(es) running from $root" -ForegroundColor DarkGray }
    } else {
        Write-Host "  (its folder is not in its uninstall entry; nothing is closed first)" -ForegroundColor DarkGray
    }
    $entries = @(Get-UserUninstallEntries -DisplayName $listed)
    if ($entries.Count -eq 0) { Write-Host "  No uninstall entry for $listed in this account." -ForegroundColor Yellow }
    foreach ($e in $entries) { $null = Invoke-UserUninstall $e }
    # Squirrel uninstallers (GitHub Desktop, Sourcetree, the old Claude) return before they finish.
    if (Wait-Until -Seconds 60 -Check { -not (Test-WingetScope -Id $Id -Scope 'user') }) {
        Write-Host "  Per-user $Name removed (settings and logins in the profile are kept)." -ForegroundColor Green
        return $true
    }
    Write-Host "  The per-user $Name could not be removed (close it and re-run this script)." -ForegroundColor Red
    return $false
}

function Install-MsixProvisioned {
    # Downloads the package winget verifies (hash-checked by winget) and provisions it for every
    # account. Used when "winget install --scope machine" left the MSIX unprovisioned.
    param([string]$Id, [string]$Name, [string]$Source)
    $dir = Join-Path $env:TEMP ('PCSetup-msix-' + ($Id -replace '[^\w.-]', '_'))
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
    $null = New-Item -ItemType Directory -Path $dir -Force
    $dlArgs = @('download', '--id', $Id, '-e', '--scope', 'machine', '-d', $dir, '--accept-source-agreements', '--accept-package-agreements', '--disable-interactivity')
    if ($Source) { $dlArgs += @('--source', $Source) }
    Invoke-WingetWithStatus -Label "Downloading $Name (winget)" -Arguments $dlArgs
    $pkg = Get-ChildItem -LiteralPath $dir -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Extension -match '^\.(msix|msixbundle|appx|appxbundle)$' } | Select-Object -First 1
    if (-not $pkg) { Write-Host "  winget did not download an MSIX package for $Name." -ForegroundColor Red; return }
    try {
        $null = Add-AppxProvisionedPackage -Online -PackagePath $pkg.FullName -SkipLicense -ErrorAction Stop
        Write-Host "  $Name provisioned for every account from $($pkg.Name)." -ForegroundColor DarkGray
    } catch { Write-Host "  Provisioning $Name failed: $($_.Exception.Message)" -ForegroundColor Red }
    Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
}

function Register-ProvisionedForCurrentUser {
    # A provisioned package reaches every account at its next sign-in; this account gets it now,
    # so the app is not missing until a sign-out. A failure here is only a note: the sign-in does it.
    param([string]$Pattern, [string]$Name)
    if (Get-AppxPackage -ErrorAction SilentlyContinue | Where-Object { $_.Name -like $Pattern }) { return }
    $prov = $null
    try { $prov = @(Get-AppxProvisionedPackage -Online -ErrorAction Stop | Where-Object { $_.DisplayName -like $Pattern }) | Select-Object -First 1 } catch { }
    if (-not $prov) { return }
    # PackageName = <name>_<version>_<arch>_<resource>_<publisherId>; the family is name_publisherId.
    $parts = ([string]$prov.PackageName) -split '_'
    if ($parts.Count -lt 5) { return }
    $family = $parts[0] + '_' + $parts[-1]
    try { Add-AppxPackage -RegisterByFamilyName -MainPackage $family -ErrorAction Stop } catch { }
    if (Get-AppxPackage -ErrorAction SilentlyContinue | Where-Object { $_.Name -like $Pattern }) { Write-Host "  $Name registered for this account too." -ForegroundColor DarkGray }
    else { Write-Host "  NOTE: $Name appears for this account at its next sign-in." -ForegroundColor Yellow }
}

function Install-WingetMachineApp {
    # Returns $true when the package ends up installed for every account.
    #   -Appx: DisplayName wildcard of the MSIX package, for rows whose machine installer is MSIX
    #          (a provisioned package counts as machine-wide, and is the fallback route).
    param(
        [Parameter(Mandatory = $true)][string]$Id,
        [string]$Name = $Id,
        [string]$Source,
        [string]$Appx
    )
    if (Test-MachineScopeApp -Id $Id -Appx $Appx) { Write-Host "$Name already installed for all users, skipping..." -ForegroundColor Yellow; return $true }
    if ($Appx -and $null -eq (Test-ProvisionedAppx -Pattern $Appx)) {
        Write-Host "$Name : the provisioned-package list cannot be read (Get-AppxProvisionedPackage failed); not installed." -ForegroundColor Red
        return $false
    }

    $userCopy = Test-WingetScope -Id $Id -Scope 'user'
    # The same MSIX registered for this account is kept (uninstalling it deletes its data); it is
    # provisioned for everyone below and this account's registration simply stays.
    $sameMsix = $false
    if ($userCopy -and $Appx) {
        $sameMsix = [bool](Get-AppxPackage -ErrorAction SilentlyContinue | Where-Object { $_.Name -like $Appx -or $_.PackageFullName -like $Appx })
    }
    if ($userCopy -and -not $sameMsix) {
        if (-not (Remove-UserScopeCopy -Id $Id -Name $Name)) { return $false }
    }

    Write-Host "Installing $Name for all users via winget..." -ForegroundColor Cyan
    $installArgs = @('install', '--id', $Id, '-e', '--scope', 'machine', '--accept-source-agreements', '--accept-package-agreements', '--silent', '--disable-interactivity')
    if ($Source) { $installArgs += @('--source', $Source) }
    Invoke-WingetWithStatus -Label "Installing $Name for all users (winget)" -Arguments $installArgs
    if ($Appx -and -not (Test-MachineScopeApp -Id $Id -Appx $Appx)) { Install-MsixProvisioned -Id $Id -Name $Name -Source $Source }

    if (Wait-Until -Check { Test-MachineScopeApp -Id $Id -Appx $Appx }) {
        Write-Host "$Name installed for all users." -ForegroundColor Green
        if ($Appx) { Register-ProvisionedForCurrentUser -Pattern $Appx -Name $Name }
        return $true
    }
    Write-Host "$Name FAILED to install for all users." -ForegroundColor Red
    return $false
}
