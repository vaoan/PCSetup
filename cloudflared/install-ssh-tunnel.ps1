# SSH Tunnel Auto-Installer
# Run this script to automatically set up SSH remote access via Cloudflare Tunnel
# Automatically elevates to Administrator if needed

param(
    [string]$MacPublicKey = ""
)

$ErrorActionPreference = "Stop"
$PSNativeCommandUseErrorActionPreference = $false

$accountId = 'd34896e6a0f8b2fba5e03dec659eac50'

# Invoke-CloudflareApi and the .secrets reader come from shared-cloudflare-auth.ps1 (with retries
# for the flaky API). This file used to define its own copies first, which the dot-source below
# silently replaced - two definitions, one of them dead.
. (Join-Path $PSScriptRoot 'shared-cloudflare-auth.ps1')

# Check if running as Administrator, if not, restart with elevation
$isAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $isAdmin) {
    Write-Host ""
    Write-Host "Elevating to Administrator..." -ForegroundColor Yellow
    Write-Host ""

    $scriptPath = $MyInvocation.MyCommand.Path
    $arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$scriptPath`""

    if ($MacPublicKey) {
        $arguments += " -MacPublicKey `"$MacPublicKey`""
    }

    # -PassThru + the process's own ExitCode: Start-Process never sets $LASTEXITCODE, so the old
    # `exit $LASTEXITCODE` reported whatever an earlier native command had left (usually 0).
    $elevated = Start-Process powershell -Verb RunAs -ArgumentList $arguments -Wait -PassThru
    exit $elevated.ExitCode
}

Write-Host ""
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "SSH Tunnel Auto-Installer" -ForegroundColor Green
Write-Host "========================================" -ForegroundColor Cyan
Write-Host ""

# Configuration
$sshTunnelId = "8dffdb51-77cc-43ca-8dc8-8a0c720607a5"
$sshTunnelName = "ssh-tunnel"
$sshHostname = "pc.ffxiv.be"

# Step 1: Check cloudflared (owned by 2-setup-windows.bat)
Write-Host "[1/6] Checking cloudflared..." -ForegroundColor Yellow

# MUST use official MSI path (not Chocolatey) for Smart App Control compatibility
$cloudflaredPath = 'C:\Program Files (x86)\cloudflared\cloudflared.exe'

function Invoke-CloudflaredCommand {
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments
    )

    $stdoutPath = Join-Path $env:TEMP "cloudflared-command.out"
    $stderrPath = Join-Path $env:TEMP "cloudflared-command.err"
    Remove-Item $stdoutPath, $stderrPath -Force -ErrorAction SilentlyContinue

    $process = Start-Process -FilePath $cloudflaredPath -ArgumentList $Arguments -NoNewWindow -Wait -PassThru -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath
    $stdout = if (Test-Path $stdoutPath) { Get-Content $stdoutPath -Raw } else { "" }

    Remove-Item $stdoutPath, $stderrPath -Force -ErrorAction SilentlyContinue

    return [pscustomobject]@{
        ExitCode = $process.ExitCode
        Output   = $stdout
    }
}

# Checked, never installed here: 2-setup-windows.bat owns cloudflared (winget Cloudflare.cloudflared,
# the official MSI, which lands at exactly this path - tunnel-supervisor.ps1 runs it from there).
if (-not (Test-Path -LiteralPath $cloudflaredPath)) {
    Write-Host "  X cloudflared is not installed at $cloudflaredPath." -ForegroundColor Red
    Write-Host "    It is installed by 2-setup-windows.bat (winget Cloudflare.cloudflared) - run that first." -ForegroundColor Red
    exit 1
}
$cfVersionResult = Invoke-CloudflaredCommand -Arguments @('--version')
if ($cfVersionResult.ExitCode -ne 0 -or $cfVersionResult.Output -notmatch 'version') {
    Write-Host "  X cloudflared at $cloudflaredPath does not run (exit $($cfVersionResult.ExitCode)) - reinstall it with 2-setup-windows.bat." -ForegroundColor Red
    exit 1
}
Write-Host "  OK Cloudflared: $($cfVersionResult.Output.Trim())" -ForegroundColor Green

# Step 2: Install OpenSSH Server
Write-Host ""
Write-Host "[2/6] Installing OpenSSH Server..." -ForegroundColor Yellow

$sshCapability = Get-WindowsCapability -Online | Where-Object Name -like 'OpenSSH.Server*'

if ($sshCapability.State -eq "Installed") {
    Write-Host "  OK OpenSSH Server already installed" -ForegroundColor Green
} else {
    Write-Host "  Installing OpenSSH Server..." -ForegroundColor Gray
    Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0 | Out-Null

    # Re-QUERY rather than trust an exit code. Add-WindowsCapability is a cmdlet,
    # not a native executable, so it never sets $LASTEXITCODE -- the old check read
    # whatever a previous native command (cloudflared version, in step 1) had left
    # behind and aborted the whole installer with "X Failed to install OpenSSH
    # Server" while the capability had in fact installed perfectly. Steps 3-6 never
    # ran, so the tunnel and its scheduled task were never created, and post-format
    # recovery would fail this way on every fresh machine.
    $sshCapability = Get-WindowsCapability -Online | Where-Object Name -like 'OpenSSH.Server*'
    if ($sshCapability.State -ne "Installed") {
        Write-Host "  X Failed to install OpenSSH Server (state: $($sshCapability.State))" -ForegroundColor Red
        exit 1
    }
    Write-Host "  OK OpenSSH Server installed" -ForegroundColor Green
}

# Configure and start SSH service
Write-Host "  Configuring SSH service..." -ForegroundColor Gray
Set-Service -Name sshd -StartupType Automatic
Start-Service sshd -ErrorAction SilentlyContinue

# Same rule again: verify, do not announce. This previously printed "OK SSH service
# running" unconditionally, including when sshd was still Stopped.
$sshd = Get-Service sshd -ErrorAction SilentlyContinue
if (-not $sshd) {
    Write-Host "  X sshd service not found after install" -ForegroundColor Red
    exit 1
}
if ($sshd.Status -ne 'Running') {
    Write-Host "  X sshd is $($sshd.Status), not Running" -ForegroundColor Red
    exit 1
}
Write-Host "  OK SSH service running and set to auto-start" -ForegroundColor Green

# Configure firewall for all network profiles
Write-Host "  Configuring firewall..." -ForegroundColor Gray
$firewallRule = Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue
if ($firewallRule) {
    Set-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -Profile Any
    Write-Host "  OK Firewall rule updated for all profiles" -ForegroundColor Green
} else {
    New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -DisplayName 'OpenSSH Server (sshd)' -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22 -Profile Any
    Write-Host "  OK Firewall rule created" -ForegroundColor Green
}

# Step 3: Check/Create SSH Tunnel
Write-Host ""
Write-Host "[3/6] Setting up SSH tunnel..." -ForegroundColor Yellow

# Check if tunnel exists
$tunnelListResult = Invoke-CloudflareApi -Method GET -Path "/accounts/$accountId/cfd_tunnel"
$existingTunnel = @($tunnelListResult | Where-Object { $_.name -eq $sshTunnelName -and -not $_.deleted_at } | Select-Object -First 1)
if ($existingTunnel) {
    $sshTunnelId = $existingTunnel.id
    Write-Host "  OK Tunnel exists: $sshTunnelId" -ForegroundColor Green
} else {
    Write-Host "  Creating new tunnel..." -ForegroundColor Gray
    $createResult = Invoke-CloudflareApi -Method POST -Path "/accounts/$accountId/cfd_tunnel" -Body @{ name = $sshTunnelName }
    $sshTunnelId = $createResult.id
    Write-Host "  OK Tunnel created: $sshTunnelId" -ForegroundColor Green
}

# Step 4: Create SSH config file
Write-Host ""
Write-Host "[4/6] Creating SSH tunnel configuration..." -ForegroundColor Yellow

$configDir = Join-Path $env:USERPROFILE ".cloudflared"
if (-not (Test-Path $configDir)) {
    New-Item -ItemType Directory -Path $configDir -Force | Out-Null
}

$sshConfigPath = Join-Path $configDir "ssh-config.yml"
$credentialsPath = Join-Path $configDir "$sshTunnelId.json"
$tokenOutputPath = Join-Path $env:TEMP "cloudflared-ssh-token.out"
$tokenErrorPath = Join-Path $env:TEMP "cloudflared-ssh-token.err"

$sshConfigContent = @"
tunnel: $sshTunnelId
credentials-file: $credentialsPath
protocol: http2

ingress:
  - hostname: $sshHostname
    service: ssh://localhost:22
  - service: http_status:404
"@

Set-Content -Path $sshConfigPath -Value $sshConfigContent
Write-Host "  OK Config created: $sshConfigPath" -ForegroundColor Green

# Verify credentials file exists, if not generate from token
if (-not (Test-Path $credentialsPath)) {
    Write-Host "  Credentials file not found, generating from tunnel token..." -ForegroundColor Gray
    $tokenResponse = Invoke-CloudflareApi -Method GET -Path "/accounts/$accountId/cfd_tunnel/$sshTunnelId/token"
    $token = if ($tokenResponse.PSObject.Properties.Name -contains 'token') { $tokenResponse.token } else { $tokenResponse }
    try {
        $tokenJson = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($token.Trim()))
        $tokenData = $tokenJson | ConvertFrom-Json

        # Create credentials JSON
        $credentials = @{
            AccountTag = $tokenData.a
            TunnelSecret = $tokenData.s
            TunnelID = $tokenData.t
        } | ConvertTo-Json

        Set-Content -Path $credentialsPath -Value $credentials
        Write-Host "  OK Credentials file created: $credentialsPath" -ForegroundColor Green
    } catch {
        Write-Host "  X Failed to decode tunnel token: $_" -ForegroundColor Red
        exit 1
    }
} else {
    Write-Host "  OK Credentials file exists: $credentialsPath" -ForegroundColor Green
}

try {
    Write-Host "  Ensuring Cloudflare cert.pem from .secrets..." -ForegroundColor Gray
    $null = Ensure-CloudflareCertPem -RepoRoot (Split-Path -Parent $PSScriptRoot)
    Write-Host "  OK cert.pem ready" -ForegroundColor Green

    Write-Host "  Provisioning DNS route..." -ForegroundColor Gray
    Invoke-CloudflaredDnsRoute -CloudflaredPath $cloudflaredPath -TunnelName $sshTunnelId -Hostnames @($sshHostname)
    Write-Host "  OK DNS route provisioned" -ForegroundColor Green
} catch {
    Write-Host "  X DNS route provisioning failed: $_" -ForegroundColor Red
    exit 1
}

# Step 5: Create scheduled task
Write-Host ""
Write-Host "[5/6] Creating scheduled task..." -ForegroundColor Yellow

$taskName = "ssh-tunnel"

# Stop the running instance (supervisor + cloudflared) first, then remove the task. Unregistering
# alone leaves the old supervisor running, and every re-run added one more (Stop-SupervisedTunnel).
$stopped = Stop-SupervisedTunnel -TaskName $taskName -ConfigPath $sshConfigPath
if ($stopped -gt 0) { Write-Host "  OK Stopped $stopped process(es) from the previous install" -ForegroundColor Gray }
Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue

# Deploy the self-healing supervisor next to the config. It waits for the
# Cloudflare edge to be reachable before launching cloudflared and relaunches it
# if it exits — so the tunnel survives a reboot where the network/ProtonVPN isn't
# ready yet at logon (cloudflared's own precheck would otherwise hard-fail + exit).
$supervisorSrc = Join-Path $PSScriptRoot 'tunnel-supervisor.ps1'
$supervisorDst = Join-Path $configDir 'tunnel-supervisor.ps1'
Copy-Item $supervisorSrc $supervisorDst -Force
$cfLogPath  = Join-Path $configDir 'ssh-tunnel.log'
$supLogPath = Join-Path $configDir 'ssh-tunnel-supervisor.log'

# Remove the legacy one-shot VBS launcher if it exists (replaced by the supervisor).
Remove-Item (Join-Path $configDir "ssh-tunnel-launcher.vbs") -Force -ErrorAction SilentlyContinue

$action = New-ScheduledTaskAction -Execute "powershell.exe" `
    -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$supervisorDst`" -ConfigPath `"$sshConfigPath`" -RunTarget $sshTunnelName -CfLog `"$cfLogPath`" -LogPath `"$supLogPath`" -Label ssh-tunnel"
$triggers = @(
    (New-ScheduledTaskTrigger -AtStartup),
    (New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME)
)
# ExecutionTimeLimit 0 is REQUIRED: the supervisor is the task's own long-lived
# process, so the default 3-day limit would otherwise kill the tunnel.
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -Hidden -MultipleInstances IgnoreNew -ExecutionTimeLimit 0
$principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -RunLevel Highest

Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $triggers -Settings $settings -Principal $principal -Description "SSH Tunnel for $sshHostname (supervised, boot-started)" | Out-Null
Write-Host "  OK Scheduled task installed: $taskName (supervised)" -ForegroundColor Green

# Start task
Start-ScheduledTask -TaskName $taskName
Write-Host "  OK Task started" -ForegroundColor Green

# Create desktop shortcut for SSH tunnel toggle
Write-Host "  Creating desktop shortcut..." -ForegroundColor Gray
$desktop = if (Test-Path "$env:USERPROFILE\OneDrive\Desktop") {
    "$env:USERPROFILE\OneDrive\Desktop"
} elseif (Test-Path "$env:USERPROFILE\Desktop") {
    "$env:USERPROFILE\Desktop"
} else {
    [Environment]::GetFolderPath("Desktop")
}

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$togglePath = Join-Path $scriptDir "toggle-ssh-tunnel.bat"

if (Test-Path $togglePath) {
    $ws = New-Object -ComObject WScript.Shell
    $shortcut = $ws.CreateShortcut("$desktop\Toggle SSH Tunnel.lnk")
    $shortcut.TargetPath = $togglePath
    $shortcut.WorkingDirectory = $scriptDir
    $shortcut.IconLocation = "shell32.dll,144"
    $shortcut.Description = "Toggle SSH Tunnel (Start/Stop)"
    $shortcut.Save()
    Write-Host "  OK Desktop shortcut created" -ForegroundColor Green
}

# Step 6: SSH Key setup (optional)
Write-Host ""
Write-Host "[6/6] SSH Key Authentication..." -ForegroundColor Yellow

$adminKeysPath = "C:\ProgramData\ssh\administrators_authorized_keys"

if ($MacPublicKey) {
    Write-Host "  Setting up SSH key..." -ForegroundColor Gray

    # Create ProgramData\ssh directory if needed
    $sshDir = "C:\ProgramData\ssh"
    if (-not (Test-Path $sshDir)) {
        New-Item -ItemType Directory -Path $sshDir -Force | Out-Null
    }

    # ADD the key, never replace the file. Set-Content used to overwrite it, so every other key in
    # administrators_authorized_keys was deleted - and setup-cloudflare.ps1 re-runs this with the
    # FIRST key of that same file when .secrets has no MAC_SSH_PUBLIC_KEY, so each setup run cut
    # the file down to one key.
    $existing = @()
    if (Test-Path -LiteralPath $adminKeysPath) { $existing = @(Get-Content -LiteralPath $adminKeysPath) }
    $merged = @(Merge-AuthorizedKey -Existing $existing -Key $MacPublicKey)
    $changed = (($merged -join "`n") -ne ($existing -join "`n"))
    if ($changed) {
        # ASCII, no BOM: sshd does not skip a BOM on the first key.
        [IO.File]::WriteAllText($adminKeysPath, (($merged -join "`r`n") + "`r`n"), (New-Object System.Text.ASCIIEncoding))
    }

    # sshd ignores administrators_authorized_keys unless only Administrators and SYSTEM can touch it.
    # By SID, not by name: 'Administrators' is localized on a non-English Windows and icacls fails.
    icacls $adminKeysPath /inheritance:r /grant '*S-1-5-32-544:F' /grant '*S-1-5-18:F' | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Host "  X Could not set the permissions sshd requires on $adminKeysPath (icacls exit $LASTEXITCODE)" -ForegroundColor Red
        exit 1
    }

    # Restart sshd only when the key list changed (it re-reads the file per connection anyway).
    if ($changed) { Restart-Service sshd }

    $keyBody = ($MacPublicKey.Trim() -split '\s+')[1]
    if (-not (Select-String -LiteralPath $adminKeysPath -SimpleMatch $keyBody -Quiet)) {
        Write-Host "  X The key is not in $adminKeysPath after writing it" -ForegroundColor Red
        exit 1
    }
    Write-Host "  OK SSH key configured ($(if ($changed) { 'added' } else { 'already present' }); $($merged.Count) key(s) in total)" -ForegroundColor Green
} else {
    if (Test-Path $adminKeysPath) {
        Write-Host "  OK SSH key already configured" -ForegroundColor Green
    } else {
        Write-Host "  SKIPPED No SSH key provided" -ForegroundColor Yellow
        Write-Host ""
        Write-Host "  To set up key authentication later:" -ForegroundColor Gray
        Write-Host "  1. On Mac: cat ~/.ssh/id_ed25519.pub" -ForegroundColor Gray
        Write-Host "  2. Run this script again with: -MacPublicKey 'ssh-ed25519 AAAA...'" -ForegroundColor Gray
        Write-Host "  Or manually add key to: $adminKeysPath" -ForegroundColor Gray
    }
}

# Final summary
Write-Host ""
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "Installation Complete!" -ForegroundColor Green
Write-Host "========================================" -ForegroundColor Cyan
Write-Host ""

Write-Host "Waiting 15 seconds for tunnel to connect..." -ForegroundColor Yellow
Start-Sleep -Seconds 15

# Check tunnel status
$taskStatus = (Get-ScheduledTask -TaskName $taskName).State
Write-Host ""
Write-Host "SSH Tunnel Status: $taskStatus" -ForegroundColor Cyan
Write-Host ""

Write-Host "========================================" -ForegroundColor Cyan
Write-Host "Cloudflare DNS route provisioned headlessly." -ForegroundColor Green
Write-Host "No dashboard step is required for the tunnel itself." -ForegroundColor Green
Write-Host "If you manage Access/WAF separately, keep that in your Cloudflare automation." -ForegroundColor Gray
Write-Host "========================================" -ForegroundColor Cyan
Write-Host ""
Write-Host "To connect from Mac:" -ForegroundColor Cyan
Write-Host "  ssh windows-remote" -ForegroundColor White
Write-Host ""
Write-Host "(Requires ~/.ssh/config with ProxyCommand setup - see SETUP_GUIDE.md)" -ForegroundColor Gray
Write-Host ""
