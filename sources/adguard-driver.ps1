param([switch]$Report)

# adguard-driver.ps1 - which network driver AdGuard filters with, and a note when it is not SockFilter.
# Dot-sourced by 2-setup-windows.bat; run-all.bat runs it with -Report so the note is also at the end.
#
# Why (2026-12-18): with the default WFP driver (adgnetworkwfpdrv.sys) a game froze for 100-400 ms
# many times a minute; a CPU trace showed its network thread inside that driver during the freezes.
# The choice is per AdGuard install and lives in its encrypted database. AdGuard 8.0.5604 has no
# documented switch, policy or file for it, so this only CHECKS: a person picks it once in the app.

# Auto-elevate to Administrator (not when dot-sourced: that would end the caller)
if ($MyInvocation.InvocationName -ne '.' -and -not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $fwd = if ($Report) { ' -Report' } else { '' }
    Start-Process PowerShell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`"$fwd" -Verb RunAs
    exit
}

function Test-AdGuardInstalled { return (Test-Path -LiteralPath (Join-Path $env:ProgramFiles 'AdGuard\Adguard.exe')) }

# Names of AdGuard's network drivers that are running now. Throws when Windows cannot be asked.
function Get-AdGuardRunningDriver {
    Get-CimInstance Win32_SystemDriver -Filter "Name LIKE 'adgnetwork%' AND State = 'Running'" -ErrorAction Stop | ForEach-Object { $_.Name }
}

# NotInstalled, SockFilter, WFP, TDI, None (AdGuard not set up or not running yet) or Unknown.
function Get-AdGuardDriverState {
    if (-not (Test-AdGuardInstalled)) { return 'NotInstalled' }
    try { $names = @(Get-AdGuardRunningDriver) } catch { return 'Unknown' }
    # WFP first: while it is still loaded (until a reboot) the problem can still be there.
    if ($names -contains 'adgnetworkwfpdrv') { return 'WFP' }
    if ($names -contains 'adgnetworktdidrv') { return 'TDI' }
    if ($names -contains 'adgnetworksockdrv') { return 'SockFilter' }
    return 'None'
}

# A note, never a failure: only a person can change it (like Chrome as default browser).
function Show-AdGuardDriverNote {
    $state = Get-AdGuardDriverState
    if ($state -eq 'NotInstalled') { return }
    if ($state -eq 'SockFilter') { Write-Host "AdGuard uses the SockFilter network driver." -ForegroundColor Green; return }
    $now = switch ($state) {
        'None' { 'no AdGuard network driver is running yet' }
        'Unknown' { 'the driver in use could not be read' }
        default { "it uses $state now" }
    }
    Write-Host "TO DO BY HAND - AdGuard network driver ($now):" -ForegroundColor Yellow
    Write-Host "  AdGuard > Settings > Network > network driver > SockFilter, then reboot." -ForegroundColor Yellow
    Write-Host "  The default WFP driver can freeze games." -ForegroundColor Yellow
}

if ($Report) { Show-AdGuardDriverNote; exit 0 }
