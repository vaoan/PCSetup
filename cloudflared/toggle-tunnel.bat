@echo off
:: Auto-elevate to Administrator
net session >nul 2>&1
if %errorlevel% neq 0 (
    powershell -Command "Start-Process '%~f0' -Verb RunAs"
    exit /b
)

:: Toggles the ffxivbe-tunnel tunnel. Elevated: the task runs at Highest, and stopping it (or the
:: supervisor and cloudflared it started) needs admin rights. Stopping goes through
:: Stop-SupervisedTunnel: Stop-ScheduledTask alone ends the task's process but leaves the
:: cloudflared it started running, so "stopped" was not stopped.
setlocal
set "PSModulePath="
powershell -NoProfile -ExecutionPolicy Bypass -Command "$t = Get-ScheduledTask -TaskName 'ffxivbe-tunnel' -ErrorAction SilentlyContinue; if (-not $t) { Write-Host 'ffxivbe-tunnel task not found - run install-tunnel.ps1 first.' -ForegroundColor Red; Start-Sleep -Seconds 3; exit 1 }; if ($t.State -eq 'Running') { . '%~dp0shared-cloudflare-auth.ps1'; $n = Stop-SupervisedTunnel -TaskName 'ffxivbe-tunnel' -ConfigPath (Join-Path $env:USERPROFILE '.cloudflared\config.yml'); Write-Host ('ffxivbe-tunnel stopped (' + $n + ' process(es)).') -ForegroundColor Yellow } else { Start-ScheduledTask -TaskName 'ffxivbe-tunnel'; Write-Host 'ffxivbe-tunnel started.' -ForegroundColor Green }; Start-Sleep -Seconds 2"
set "RC=%errorlevel%"
endlocal & exit /b %RC%
