param([switch]$Open)

# Auto-elevate to Administrator
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $fwd = if ($Open) { ' -Open' } else { '' }
    Start-Process PowerShell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`"$fwd" -Verb RunAs
    exit
}

# rufus.ps1 - where Rufus is, for 2-setup-windows.bat (dot-sourced: the all-users Start-menu
# shortcut) and optional\open-rufus-latest.bat (-Open: start it).
#
# Rufus has no installer, only a single exe, so winget installs it as a "portable" package.
# 2-setup-windows.bat installs it with --scope machine: the exe goes to
# %ProgramFiles%\WinGet\Packages\Rufus.Rufus_<source>\ and a rufus.exe link to
# %ProgramFiles%\WinGet\Links (on the machine PATH), for every account. The per-user location
# (%LOCALAPPDATA%\Microsoft\WinGet\Packages) is still searched, last, for a machine that has not
# run the migration yet. The package folder carries a source suffix, so it is globbed, not
# hardcoded. Updates come from winget (update-all.bat).

function Get-RufusExe {
    $patterns = @(
        (Join-Path $env:ProgramFiles 'WinGet\Packages\Rufus.Rufus_*\rufus*.exe'),
        (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages\Rufus.Rufus_*\rufus*.exe')
    )
    foreach ($p in $patterns) {
        $exe = Get-ChildItem -Path $p -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1 -ExpandProperty FullName
        if ($exe) { return $exe }
    }
    return $null
}

if ($Open) {
    $exe = Get-RufusExe
    if (-not $exe) {
        Write-Host "Rufus is not installed. Run 2-setup-windows.bat, which installs it for every account (winget Rufus.Rufus)." -ForegroundColor Red
        exit 1
    }
    # The old version of this launcher downloaded its own copy here; that copy is retired.
    $oldCache = Join-Path $env:LOCALAPPDATA 'PCSetupCache\Rufus'
    if (Test-Path -LiteralPath $oldCache) {
        Remove-Item -LiteralPath $oldCache -Recurse -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $oldCache) { Write-Host "Could not remove the old Rufus copy in $oldCache." -ForegroundColor Yellow }
        else { Write-Host "Removed the old Rufus copy in $oldCache." -ForegroundColor DarkGray }
    }
    try { Start-Process -FilePath $exe -ErrorAction Stop } catch { Write-Host "Rufus did not start: $($_.Exception.Message)" -ForegroundColor Red; exit 1 }
    Write-Host "Opened $exe" -ForegroundColor Green
    exit 0
}
