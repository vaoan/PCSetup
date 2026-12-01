# Auto-elevate to Administrator
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Start-Process PowerShell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`"" -Verb RunAs
    exit
}

# remove-scoop-copy.ps1 - dot-sourced by 2-setup-windows.bat, 6-setup-games.bat and
# optional\setup-work.bat. Defines Remove-ScoopCopy, which retires the old Scoop copy of an app
# once its real installer (winget) has been installed and verified.
#
# Why: most Scoop GUI manifests are portable. They unpack a zip, or open the vendor's installer
# with 7-Zip ("...setup.exe#/dl.7z") without ever running it. The result has no right-click menu,
# no file associations, no Apps entry, no services and exists for one account only: WinRAR
# "was not installed" for exactly that reason. The numbered scripts now install those apps with
# their real installers, and this removes the leftover portable copy so there are not two.
#
# Nothing of the user's is deleted: "scoop uninstall" WITHOUT -p keeps %USERPROFILE%\scoop\persist.
# The function returns $true when no Scoop copy is left (or there never was one).

function Remove-ScoopCopy {
    param(
        [Parameter(Mandatory = $true)][string]$Package,
        [string]$Name = $Package
    )
    if (-not (Get-Command scoop -ErrorAction SilentlyContinue)) { return $true }
    $prefix = & scoop prefix $Package 2>$null 6>$null
    if ($LASTEXITCODE -ne 0 -or -not $prefix -or -not (Test-Path -LiteralPath $prefix)) { return $true }

    Write-Host "Removing the old portable Scoop copy of $Name (the installed version replaces it)..." -ForegroundColor Cyan
    # Scoop refuses to remove an app that is running. Only processes started from THIS app's Scoop
    # folder are closed; the installed copy elsewhere is never touched.
    $appRoot = (Split-Path -Parent $prefix).TrimEnd('\') + '\'
    $running = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $p = $null; try { $p = $_.Path } catch { }
        $p -and $p.StartsWith($appRoot, [StringComparison]::OrdinalIgnoreCase)
    })
    foreach ($proc in $running) {
        try { Stop-Process -Id $proc.Id -Force -ErrorAction Stop } catch { }
    }
    if ($running.Count -gt 0) { Start-Sleep -Seconds 2 }

    $prevPref = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & scoop uninstall $Package *>$null } catch { }
    $ErrorActionPreference = $prevPref

    $left = & scoop prefix $Package 2>$null 6>$null
    if ($LASTEXITCODE -eq 0 -and $left -and (Test-Path -LiteralPath $left)) {
        Write-Host "  The Scoop copy of $Name could not be removed: $left" -ForegroundColor Red
        return $false
    }
    Write-Host "  Scoop copy of $Name removed (its persist folder is kept)." -ForegroundColor Green
    return $true
}

# Repair-ScoopShortcuts - repoints shortcuts left aiming at a removed Scoop copy.
#
# Why: "scoop uninstall" deletes its own "Scoop Apps" Start-menu folder, but not shortcuts that
# Windows or the app made elsewhere. Seen 2026-12-01 after Chrome moved to its installer: the
# taskbar pin, and the Chrome web-app shortcuts (WhatsApp Web, SSH Console, ...), still pointed at
# scoop\apps\googlechrome\current\chrome[_proxy].exe and showed as a blank, broken icon.
#
# The .lnk files are edited in place, never recreated: a Start or taskbar pin is bound to that exact
# file (see the setup-start-menu notes in CLAUDE.md), and in-place edits keep its other properties
# (the web apps' AppUserModelID). Only shortcuts whose target is MISSING and under scoop\apps are
# touched. The new target is the same file name in the installed copy, found through App Paths and
# the all-users Start-menu shortcuts. Returns the number of shortcuts it could not repair.
function Repair-ScoopShortcuts {
    # -TargetMap: file name -> replacement target for files the search below cannot place, and
    # whose installed folder changes with every update (javaw.exe -> '%JAVA_HOME%\bin\javaw.exe').
    # A .lnk keeps an environment-variable target and expands it at every launch.
    param([hashtable]$TargetMap = @{})
    $shell = New-Object -ComObject WScript.Shell
    $scoopMark = '\scoop\apps\'

    # Folders where installed apps live, from App Paths and the all-users Start-menu shortcuts.
    $installDirs = New-Object System.Collections.Generic.List[string]
    foreach ($root in @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths', 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths')) {
        foreach ($key in @(Get-ChildItem $root -ErrorAction SilentlyContinue)) {
            $exe = $null
            try { $exe = $key.GetValue('') } catch { }
            if ($exe) {
                $exe = [Environment]::ExpandEnvironmentVariables(([string]$exe).Trim('"'))
                $dir = Split-Path -Parent $exe
                if ($dir -and $dir -notlike "*$scoopMark*" -and -not $installDirs.Contains($dir)) { $installDirs.Add($dir) }
            }
        }
    }
    $allUsersMenu = Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs'
    foreach ($lnk in @(Get-ChildItem $allUsersMenu -Recurse -Filter *.lnk -ErrorAction SilentlyContinue)) {
        $t = $null
        try { $t = $shell.CreateShortcut($lnk.FullName).TargetPath } catch { }
        if ($t -and $t -notlike "*$scoopMark*") {
            $dir = Split-Path -Parent $t
            if ($dir -and -not $installDirs.Contains($dir)) { $installDirs.Add($dir) }
        }
    }

    $folders = @(
        (Join-Path $env:APPDATA 'Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar'),
        (Join-Path $env:APPDATA 'Microsoft\Internet Explorer\Quick Launch\User Pinned\ImplicitAppShortcuts'),
        (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'),
        [Environment]::GetFolderPath('Desktop'),
        (Join-Path $env:PUBLIC 'Desktop')
    )
    $unresolved = 0
    foreach ($folder in $folders) {
        if (-not $folder -or -not (Test-Path -LiteralPath $folder)) { continue }
        foreach ($lnk in @(Get-ChildItem -LiteralPath $folder -Recurse -Filter *.lnk -ErrorAction SilentlyContinue)) {
            $sc = $null
            try { $sc = $shell.CreateShortcut($lnk.FullName) } catch { continue }
            $target = $sc.TargetPath
            if (-not $target -or $target -notlike "*$scoopMark*" -or (Test-Path -LiteralPath $target)) { continue }

            $leaf = Split-Path -Leaf $target
            $newTarget = $null
            foreach ($key in $TargetMap.Keys) {
                if ($key -ieq $leaf -and (Test-Path -LiteralPath ([Environment]::ExpandEnvironmentVariables($TargetMap[$key])))) { $newTarget = $TargetMap[$key] }
            }
            if (-not $newTarget) { foreach ($dir in $installDirs) {
                $candidate = Join-Path $dir $leaf
                if (Test-Path -LiteralPath $candidate -PathType Leaf) { $newTarget = $candidate; break }
            } }
            if (-not $newTarget) {
                Write-Host "  Shortcut still points at a removed Scoop copy (no installed $leaf found): $($lnk.FullName)" -ForegroundColor Yellow
                $unresolved++
                continue
            }
            $newDir = Split-Path -Parent $newTarget
            $sc.TargetPath = $newTarget
            if ($sc.WorkingDirectory -like "*$scoopMark*") { $sc.WorkingDirectory = $newDir }
            $icon = [string]$sc.IconLocation
            if ($icon -like "*$scoopMark*") { $sc.IconLocation = "$newTarget,0" }
            try { $sc.Save() } catch { }

            # The read-back is expanded, so compare against the expanded form.
            $check = $shell.CreateShortcut($lnk.FullName).TargetPath
            if ($check -eq [Environment]::ExpandEnvironmentVariables($newTarget)) {
                Write-Host "  Shortcut repointed: $($lnk.Name) -> $newTarget" -ForegroundColor Green
            } else {
                Write-Host "  Shortcut could not be repointed: $($lnk.FullName)" -ForegroundColor Yellow
                $unresolved++
            }
        }
    }
    return $unresolved
}
