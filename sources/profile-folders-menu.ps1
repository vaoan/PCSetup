param(
    [string]$DefaultDrive = 'Z:',
    [string]$ProfileFolder = $env:USERNAME,
    [string]$MoveFiles = '1',
    [Parameter(Mandatory = $true)][string]$ResultFile,
    [int]$Seconds = 15,
    [int]$MenuSeconds = 60
)

# Auto-elevate to Administrator (param() has to come first in a script that takes parameters).
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    foreach ($p in $PSBoundParameters.GetEnumerator()) { $argList += "-$($p.Key)"; $argList += "`"$($p.Value)`"" }
    Start-Process PowerShell -ArgumentList $argList -Verb RunAs -Wait
    exit
}

# Shows exactly what 5-move-profile-folders.bat is about to do, then waits $Seconds for a key.
# No key: the default plan goes ahead, so the online run stays unattended (user's ask,
# 2026-11-29). A key opens a menu: go ahead, pick another drive, or skip the step. Every prompt
# in the menu has its own timer too ($MenuSeconds); when it runs out, the plan on screen goes
# ahead, so a run that someone touched and then walked away from still finishes.
#
# Without an interactive console (PowerShell Direct in the VM test, redirected input, a
# service) nothing waits: the plan is printed and the default is used at once.
# PCSETUP_NO_MENU=1 does the same on purpose.
#
# The decision goes to $ResultFile as KEY=VALUE lines (ACTION=MOVE|SKIP, TARGET_DRIVE=X:),
# which the .bat reads the same way it reads profile-folders.config. This script never moves,
# writes or deletes anything else.

if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'start-log.ps1')) { . (Join-Path $PSScriptRoot 'start-log.ps1') }

# Same folders as the table in 5-move-profile-folders.bat (Name = folder under the target,
# User = value name in User Shell Folders, used to read where the folder is now).
$folders = @(
    @{ Name = 'Desktop';     User = 'Desktop' },
    @{ Name = 'Documents';   User = 'Personal' },
    @{ Name = 'Music';       User = 'My Music' },
    @{ Name = 'Pictures';    User = 'My Pictures' },
    @{ Name = 'Videos';      User = 'My Video' },
    @{ Name = '3D Objects';  User = '{31C0DD25-9439-4F12-BF41-7FF4EDA38722}' },
    @{ Name = 'Favorites';   User = 'Favorites' },
    @{ Name = 'Contacts';    User = '{56784854-C6CB-462B-8169-88E350ACB882}' },
    @{ Name = 'Links';       User = '{BFB9D5E0-C6A9-404C-B2B2-AE6DB6AF4968}' },
    @{ Name = 'Saved Games'; User = '{4C5C32FF-BB9D-43B0-B5B4-2D72E54EAAA4}' },
    @{ Name = 'Searches';    User = '{7D1D3A04-DEBB-4115-95CF-2F29DA2920DA}' }
)
$userKey = 'Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders'

function ConvertTo-DriveName([string]$Drive) {
    $d = $Drive.Trim().TrimEnd('\')
    if ($d.Length -eq 1) { $d += ':' }
    return $d.ToUpperInvariant()
}

function Test-DriveReady([string]$Drive) {
    try { return ([IO.DriveInfo]::new($Drive)).IsReady } catch { return $false }
}

function Format-Size([double]$Bytes) {
    if ($Bytes -ge 1TB) { return '{0:N1} TB' -f ($Bytes / 1TB) }
    return '{0:N1} GB' -f ($Bytes / 1GB)
}

function Get-CurrentFolderPath([string]$ValueName, [string]$Name) {
    $k = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($userKey)
    $raw = $null
    if ($k) {
        try { $raw = $k.GetValue($ValueName, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) } finally { $k.Close() }
    }
    if ($raw) { return [Environment]::ExpandEnvironmentVariables([string]$raw) }
    return (Join-Path $env:USERPROFILE $Name)
}

function Show-Plan([string]$Drive, [string]$Action) {
    $base = "$Drive\Users\$ProfileFolder"
    Write-Host ''
    Write-Host '=============================================================' -ForegroundColor Cyan
    Write-Host '  Step 5 - move the profile folders (Desktop, Documents, ...)' -ForegroundColor Cyan
    Write-Host '=============================================================' -ForegroundColor Cyan
    if ($Action -eq 'SKIP') {
        if (-not (Test-DriveReady $Drive)) {
            Write-Host "Drive $Drive is not present on this machine." -ForegroundColor Yellow
        }
        Write-Host 'PLAN: SKIP this step. Every folder stays exactly where it is; nothing is moved,' -ForegroundColor Yellow
        Write-Host '      the registry is not touched. Run 5-move-profile-folders.bat later to do it.' -ForegroundColor Yellow
        return
    }
    $info = [IO.DriveInfo]::new($Drive)
    $label = if ($info.VolumeLabel) { " ($($info.VolumeLabel))" } else { '' }
    Write-Host ("PLAN: move the profile folders to $base   [drive $Drive$label, {0} free of {1}]" -f (Format-Size $info.AvailableFreeSpace), (Format-Size $info.TotalSize)) -ForegroundColor Green
    Write-Host ''
    foreach ($f in $folders) {
        $src = Get-CurrentFolderPath $f.User $f.Name
        $dst = Join-Path $base $f.Name
        if ($src.TrimEnd('\') -ieq $dst) {
            $how = 'already there - nothing to do'
            $color = 'DarkGray'
        }
        elseif (-not (Test-Path -LiteralPath $src)) {
            $how = 'is created empty there (the old folder does not exist)'
            $color = 'Gray'
        }
        elseif ($MoveFiles -ne '1') {
            $how = "only the registry is repointed; the files STAY in $src"
            $color = 'Yellow'
        }
        elseif ([IO.Path]::GetPathRoot($src) -ieq [IO.Path]::GetPathRoot($dst) -and
                -not (Get-ChildItem -LiteralPath $dst -Force -ErrorAction SilentlyContinue | Select-Object -First 1)) {
            # Same rule as the .bat: same drive and an empty (or missing) destination = one rename.
            $how = 'renamed in place - instant, nothing is copied'
            $color = 'White'
        }
        else {
            $how = 'files are moved with robocopy (each original is removed only after its copy is written; files in use stay behind)'
            $color = 'White'
        }
        Write-Host ('  {0,-12} {1}' -f $f.Name, $src) -ForegroundColor $color
        Write-Host ('  {0,-12} -> {1}   ({2})' -f '', $dst, $how) -ForegroundColor $color
    }
    Write-Host ''
    Write-Host 'Then:' -ForegroundColor Cyan
    Write-Host '  - Windows is told the new locations (User Shell Folders / Shell Folders in the registry).'
    Write-Host "  - PCSETUP_DOCUMENTS is set to $base\Documents (the FFXIV and PCSetup shortcuts use it)."
    Write-Host '  - Explorer restarts once so the desktop shows the new folders.'
    Write-Host '  - Nothing is deleted. Downloads is not touched (optional\move-downloads-folder.bat does that).'
}

# Waits up to $Timeout seconds for a key, redrawing one countdown line. Returns the key or $null.
function Read-KeyWithTimeout([int]$Timeout, [string]$Message) {
    try { while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true) } } catch { return $null }
    for ($left = $Timeout; $left -gt 0; $left--) {
        Write-Host -NoNewline ("`r$Message ($left s) ").PadRight(78)
        for ($i = 0; $i -lt 10; $i++) {
            if ([Console]::KeyAvailable) {
                $k = [Console]::ReadKey($true)
                Write-Host ''
                return $k
            }
            Start-Sleep -Milliseconds 100
        }
    }
    Write-Host ("`r$Message (0 s) ").PadRight(78)
    return $null
}

function Select-Drive {
    $drives = @([IO.DriveInfo]::GetDrives() | Where-Object {
            $_.IsReady -and ($_.DriveType -eq 'Fixed' -or $_.DriveType -eq 'Removable')
        } | Select-Object -First 9)
    Write-Host ''
    Write-Host 'Drives on this machine:' -ForegroundColor Cyan
    for ($i = 0; $i -lt $drives.Count; $i++) {
        $d = $drives[$i]
        $name = $d.Name.TrimEnd('\')
        $label = if ($d.VolumeLabel) { $d.VolumeLabel } else { '-' }
        $note = if ($name -ieq $env:SystemDrive) { '  (system drive: puts the folders back in the Windows default place)' } else { '' }
        Write-Host ('  [{0}] {1}  {2,-16} {3,10} free of {4}{5}' -f ($i + 1), $name, $label, (Format-Size $d.AvailableFreeSpace), (Format-Size $d.TotalSize), $note)
    }
    Write-Host '  [Esc] back'
    $k = Read-KeyWithTimeout $MenuSeconds 'Press the number of the drive'
    if (-not $k) { return $null }
    $n = 0
    if ([int]::TryParse([string]$k.KeyChar, [ref]$n) -and $n -ge 1 -and $n -le $drives.Count) {
        return $drives[$n - 1].Name.TrimEnd('\').ToUpperInvariant()
    }
    return $null
}

function Save-Choice([string]$Action, [string]$Drive) {
    Set-Content -LiteralPath $ResultFile -Encoding ASCII -Value @("ACTION=$Action", "TARGET_DRIVE=$Drive")
}

$drive = ConvertTo-DriveName $DefaultDrive
$action = if (Test-DriveReady $drive) { 'MOVE' } else { 'SKIP' }
Show-Plan $drive $action

$interactive = $env:PCSETUP_NO_MENU -ne '1' -and [Environment]::UserInteractive
if ($interactive) {
    try { $interactive = -not [Console]::IsInputRedirected -and ($null -ne [Console]::KeyAvailable) } catch { $interactive = $false }
}
if (-not $interactive) {
    Write-Host ''
    Write-Host 'No interactive console - going ahead with the plan above.' -ForegroundColor DarkGray
    Save-Choice $action $drive
    exit 0
}

Write-Host ''
$key = Read-KeyWithTimeout $Seconds 'Press any key to change this plan; otherwise it goes ahead'
if ($key) {
    while ($true) {
        Write-Host ''
        $go = if ($action -eq 'MOVE') { "move the folders to $drive\Users\$ProfileFolder" } else { 'skip this step' }
        Write-Host 'What do you want to do?' -ForegroundColor Cyan
        Write-Host "  [Enter] Go ahead: $go"
        Write-Host '  [D]     Choose another drive'
        Write-Host '  [S]     Skip this step (nothing is moved, nothing is changed)'
        $k = Read-KeyWithTimeout $MenuSeconds 'Choose; when the time runs out the plan above goes ahead'
        if (-not $k -or $k.Key -eq 'Enter') { break }
        if ($k.Key -eq 'S') { $action = 'SKIP'; Show-Plan $drive $action; break }
        if ($k.Key -eq 'D') {
            $picked = Select-Drive
            if ($picked) {
                $drive = $picked
                $action = 'MOVE'
            }
            Show-Plan $drive $action
        }
    }
}

Write-Host ''
if ($action -eq 'MOVE') { Write-Host "Going ahead: profile folders -> $drive\Users\$ProfileFolder" -ForegroundColor Green }
else { Write-Host 'Going ahead: step 5 skipped.' -ForegroundColor Yellow }
Save-Choice $action $drive
exit 0
