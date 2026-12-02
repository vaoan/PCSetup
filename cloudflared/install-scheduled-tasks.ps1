# Auto-elevate to Administrator
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $elevated = Start-Process PowerShell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`"" -Verb RunAs -Wait -PassThru
    exit $elevated.ExitCode
}

# Re-registers the two tunnel scheduled tasks (ffxivbe-tunnel, ssh-tunnel) from the config files
# install-tunnel.ps1 / install-ssh-tunnel.ps1 already wrote. Use those installers for a full setup;
# this only restores the tasks.
#
# Until 2026-12-02 this registered the OLD launcher - wscript + a .vbs that started cloudflared
# directly, with no tunnel-supervisor.ps1. cloudflared exits when the edge is not reachable yet at
# boot, so a tunnel restored this way died at every reboot (the documented reboot network race),
# and the script then sat on "Press any key". Now it registers exactly what the installers
# register (Get-SupervisedTunnelTaskArgument), stops the running instance first so nothing is
# doubled, verifies each task, and exits non-zero when one is missing.

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'shared-cloudflare-auth.ps1')

$configDir     = Join-Path $env:USERPROFILE '.cloudflared'
$supervisorSrc = Join-Path $PSScriptRoot 'tunnel-supervisor.ps1'
$supervisorDst = Join-Path $configDir 'tunnel-supervisor.ps1'
$failures      = New-Object System.Collections.Generic.List[string]

$tunnels = @(
    @{ Task = 'ffxivbe-tunnel'; Config = 'config.yml';     Description = 'Cloudflare Tunnel for www.ffxiv.be (supervised, boot-started)'; Installer = 'install-tunnel.ps1' },
    @{ Task = 'ssh-tunnel';     Config = 'ssh-config.yml'; Description = 'SSH Tunnel for pc.ffxiv.be (supervised, boot-started)';         Installer = 'install-ssh-tunnel.ps1' }
)

Write-Host ''
Write-Host '========================================' -ForegroundColor Cyan
Write-Host 'Install Scheduled Tasks (supervised tunnels)' -ForegroundColor Green
Write-Host '========================================' -ForegroundColor Cyan

if (-not (Test-Path -LiteralPath $supervisorSrc)) { Write-Host "  X tunnel-supervisor.ps1 not found next to this script" -ForegroundColor Red; exit 1 }
New-Item -ItemType Directory -Path $configDir -Force | Out-Null
Copy-Item -LiteralPath $supervisorSrc -Destination $supervisorDst -Force

foreach ($t in $tunnels) {
    Write-Host ''
    Write-Host "[$($t.Task)]" -ForegroundColor Yellow
    $configPath = Join-Path $configDir $t.Config
    if (-not (Test-Path -LiteralPath $configPath)) {
        $failures.Add("$($t.Task): $configPath not found - run $($t.Installer) for the full setup")
        Write-Host "  X $($t.Config) not found - run $($t.Installer)" -ForegroundColor Red
        continue
    }

    $stopped = Stop-SupervisedTunnel -TaskName $t.Task -ConfigPath $configPath
    if ($stopped -gt 0) { Write-Host "  OK Stopped $stopped process(es) from the previous task" -ForegroundColor Gray }
    Unregister-ScheduledTask -TaskName $t.Task -Confirm:$false -ErrorAction SilentlyContinue
    Remove-Item (Join-Path $configDir "$($t.Task)-launcher.vbs") -Force -ErrorAction SilentlyContinue

    $argument = Get-SupervisedTunnelTaskArgument -SupervisorPath $supervisorDst -ConfigPath $configPath -RunTarget $t.Task `
        -CfLog (Join-Path $configDir "$($t.Task).log") -LogPath (Join-Path $configDir "$($t.Task)-supervisor.log") -Label $t.Task
    $action   = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $argument
    $triggers = @((New-ScheduledTaskTrigger -AtStartup), (New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME))
    # ExecutionTimeLimit 0: the supervisor IS the task's long-lived process; the 3-day default kills it.
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -Hidden -MultipleInstances IgnoreNew -ExecutionTimeLimit 0
    $principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -RunLevel Highest
    Register-ScheduledTask -TaskName $t.Task -Action $action -Trigger $triggers -Settings $settings -Principal $principal -Description $t.Description | Out-Null
    Start-ScheduledTask -TaskName $t.Task

    $state = $null
    for ($i = 0; $i -lt 10; $i++) {
        $state = (Get-ScheduledTask -TaskName $t.Task -ErrorAction SilentlyContinue).State
        if ($state -eq 'Running') { break }
        Start-Sleep -Seconds 1
    }
    if ($state -eq 'Running') { Write-Host "  OK $($t.Task) registered and running (supervised)" -ForegroundColor Green }
    else { $failures.Add("$($t.Task): task state is '$state', not Running"); Write-Host "  X $($t.Task) is $state" -ForegroundColor Red }
}

Write-Host ''
if ($failures.Count -gt 0) {
    Write-Host 'Problems:' -ForegroundColor Red
    foreach ($f in $failures) { Write-Host "  - $f" -ForegroundColor Red }
    exit 1
}
Write-Host 'Both tunnels are registered, supervised and running; they start at boot and at logon.' -ForegroundColor Green
exit 0
