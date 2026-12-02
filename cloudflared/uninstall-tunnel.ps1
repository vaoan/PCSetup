# Auto-elevate to Administrator
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Start-Process PowerShell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`"" -Verb RunAs
    exit
}

$ErrorActionPreference = "Stop"

Write-Host ""
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "Cloudflare Tunnel Uninstaller" -ForegroundColor Yellow
Write-Host "========================================" -ForegroundColor Cyan
Write-Host ""

$taskName = "ffxivbe-tunnel"
$configPath = Join-Path $env:USERPROFILE ".cloudflared\config.yml"
$credentialsPath = Join-Path $env:USERPROFILE ".cloudflared\c552cb9c-62bd-4c8b-9ec6-16627b1b8af3.json"
$launcherPath = Join-Path $env:USERPROFILE ".cloudflared\ffxivbe-tunnel-launcher.vbs"

# Step 1: Stop and remove scheduled task
Write-Host "[1/3] Removing scheduled task..." -ForegroundColor Yellow
$task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
# Supervisor first, then its cloudflared (Stop-SupervisedTunnel): stopping only the task left the
# supervisor's cloudflared running, and a supervisor started outside the task relaunched it.
. (Join-Path $PSScriptRoot 'shared-cloudflare-auth.ps1')
$stoppedProcs = Stop-SupervisedTunnel -TaskName $taskName -ConfigPath $configPath
if ($task) {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
    Write-Host "  OK Task removed" -ForegroundColor Green
} else {
    Write-Host "  SKIP Task not found" -ForegroundColor Gray
}

# Step 2: Kill any running cloudflared processes using this config
Write-Host ""
Write-Host "[2/3] Stopping cloudflared processes for ffxivbe-tunnel..." -ForegroundColor Yellow
$killed = $stoppedProcs
# A hardcoded command line with one account's profile path used to be matched here too; the
# tunnel name is what identifies the process, whatever the account.
Get-CimInstance Win32_Process -Filter "Name='cloudflared.exe'" | ForEach-Object {
    $cmd = $_.CommandLine
    if ($cmd -match "run ffxivbe-tunnel") {
        Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
        $killed++
    }
}
if ($killed -gt 0) {
    Write-Host "  OK Stopped $killed process(es)" -ForegroundColor Green
} else {
    Write-Host "  SKIP No matching processes running" -ForegroundColor Gray
}

# Step 3: Remove local config artifacts (recreated by install-tunnel.ps1)
Write-Host ""
Write-Host "[3/3] Config files..." -ForegroundColor Yellow
Remove-Item $configPath -Force -ErrorAction SilentlyContinue
Remove-Item $credentialsPath -Force -ErrorAction SilentlyContinue
Remove-Item $launcherPath -Force -ErrorAction SilentlyContinue
Write-Host "  OK Removed local config, credentials, and launcher" -ForegroundColor Green
Write-Host "  NOTE DNS records and Cloudflare tunnel registration kept (run cloudflared tunnel delete to remove)" -ForegroundColor Gray

Write-Host ""
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "Uninstall complete." -ForegroundColor Green
Write-Host "========================================" -ForegroundColor Cyan
Write-Host ""
Write-Host "To reinstall: .\install-tunnel.ps1" -ForegroundColor Gray
Write-Host ""
