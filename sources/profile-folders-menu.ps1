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

# Shows exactly what 5-move-profile-folders.bat is about to do, then an arrow-key menu under it
# (user's ask, 2026-11-29): Continue / Choose another drive / Skip, the default highlighted and
# a $Seconds countdown on screen. Nothing pressed: the highlighted default goes ahead, so the
# online run stays unattended. The first key stops that countdown and starts a $MenuSeconds one;
# when that runs out the highlighted item is taken, so a run someone touched and then walked
# away from still finishes. "Choose another drive" opens a submenu of the drives (+ Back); a
# drive picked there redraws the plan for it and comes back to the main menu.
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
            $how = 'moved with robocopy; originals go only once copied, files in use stay'
            $color = 'White'
        }
        Write-Host ('  {0,-12} {1}' -f $f.Name, $src) -ForegroundColor $color
        Write-Host ('  {0,-12} -> {1}   ({2})' -f '', $dst, $how) -ForegroundColor $color
    }
    Write-Host ''
    Write-Host 'Then:' -ForegroundColor Cyan
    Write-Host "  - $base is made private: only you, SYSTEM and Administrators can open it (other accounts cannot)."
    Write-Host '  - Windows is told the new locations (User Shell Folders / Shell Folders in the registry).'
    Write-Host "  - PCSETUP_DOCUMENTS is set to $base\Documents (the FFXIV and PCSetup shortcuts use it)."
    Write-Host '  - Explorer restarts once so the desktop shows the new folders.'
    Write-Host '  - Nothing is deleted. Downloads is not touched (optional\move-downloads-folder.bat does that).'
}

# Arrow-key menu drawn in place. Up/Down move the highlight, Enter takes it, 1-9 pick directly,
# Esc returns $EscIndex (or is ignored when that is -1). The countdown starts at $Timeout; the
# first key replaces it with $MenuSeconds. When it runs out $TimeoutIndex is returned - the
# DEFAULT, never just whatever happens to be highlighted: the first version took the highlight,
# so moving to "Choose another drive" and walking away opened the drive menu instead of going
# ahead, and could cycle back into it.
function Show-Menu {
    param([string]$Title, [string[]]$Items, [int]$Selected = 0, [int]$Timeout, [int]$EscIndex = -1,
        [int]$TimeoutIndex = 0, [string]$TimeoutLabel = '')
    if (-not $TimeoutLabel) { $TimeoutLabel = $Items[$TimeoutIndex] }
    $width = [Math]::Max(40, [Console]::WindowWidth - 1)
    $rows = $Items.Count + 2
    Write-Host ''
    Write-Host $Title -ForegroundColor Cyan
    # Reserve the rows first so any scrolling happens now, not while drawing at fixed rows.
    for ($i = 0; $i -lt $rows; $i++) { Write-Host '' }
    $top = [Console]::CursorTop - $rows
    $draw = {
        param($sel, $left, $touched)
        for ($i = 0; $i -lt $Items.Count; $i++) {
            [Console]::SetCursorPosition(0, $top + $i)
            $text = ('  {0} {1}. {2}' -f $(if ($i -eq $sel) { '>' } else { ' ' }), ($i + 1), $Items[$i])
            if ($text.Length -gt $width) { $text = $text.Substring(0, $width) }
            if ($i -eq $sel) { Write-Host $text.PadRight($width) -ForegroundColor Black -BackgroundColor Cyan -NoNewline }
            else { Write-Host $text.PadRight($width) -NoNewline }
        }
        [Console]::SetCursorPosition(0, $top + $Items.Count + 1)
        $hint = if ($touched) { "Up/Down + Enter to choose. With no choice in $left s: $TimeoutLabel" }
                else { "In $left s: $TimeoutLabel. Up/Down + Enter to choose something else." }
        if ($hint.Length -gt $width) { $hint = $hint.Substring(0, $width) }
        Write-Host $hint.PadRight($width) -ForegroundColor Yellow -NoNewline
    }
    try { while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true) } } catch { }
    $sel = $Selected
    $left = $Timeout
    $touched = $false
    $tick = [Diagnostics.Stopwatch]::StartNew()
    $result = $null
    $cursorWasVisible = $true
    try { $cursorWasVisible = [Console]::CursorVisible; [Console]::CursorVisible = $false } catch { }
    try {
        & $draw $sel $left $touched
        while ($null -eq $result) {
            if ([Console]::KeyAvailable) {
                $k = [Console]::ReadKey($true)
                if (-not $touched) { $touched = $true; $left = $MenuSeconds; $tick.Restart() }
                $n = 0
                switch ($k.Key) {
                    'UpArrow'   { $sel = ($sel - 1 + $Items.Count) % $Items.Count }
                    'DownArrow' { $sel = ($sel + 1) % $Items.Count }
                    'Enter'     { $result = $sel }
                    'Escape'    { if ($EscIndex -ge 0) { $result = $EscIndex } }
                    default {
                        if ([int]::TryParse([string]$k.KeyChar, [ref]$n) -and $n -ge 1 -and $n -le $Items.Count) { $sel = $n - 1; $result = $sel }
                    }
                }
                & $draw $sel $left $touched
                continue
            }
            if ($tick.ElapsedMilliseconds -ge 1000) {
                $tick.Restart()
                $left--
                if ($left -le 0) { $sel = $TimeoutIndex; $result = $sel; $left = 0 }
                & $draw $sel $left $touched
            }
            Start-Sleep -Milliseconds 50
        }
    }
    finally {
        try { [Console]::CursorVisible = $cursorWasVisible } catch { }
        [Console]::SetCursorPosition(0, $top + $rows)
    }
    Write-Host ("Chosen: " + $Items[$result]) -ForegroundColor Green
    return $result
}

function Select-Drive([string]$Current) {
    $drives = @([IO.DriveInfo]::GetDrives() | Where-Object {
            $_.IsReady -and ($_.DriveType -eq 'Fixed' -or $_.DriveType -eq 'Removable')
        } | Select-Object -First 8)
    $items = @()
    $sel = 0
    for ($i = 0; $i -lt $drives.Count; $i++) {
        $d = $drives[$i]
        $name = $d.Name.TrimEnd('\').ToUpperInvariant()
        $label = if ($d.VolumeLabel) { $d.VolumeLabel } else { '-' }
        $note = if ($name -ieq $env:SystemDrive) { '  (system drive: back to the Windows default place)' } else { '' }
        $items += ('{0}  {1,-14} {2,10} free of {3}{4}' -f $name, $label, (Format-Size $d.AvailableFreeSpace), (Format-Size $d.TotalSize), $note)
        if ($name -ieq $Current) { $sel = $i }
    }
    $items += 'Back'
    $pick = Show-Menu -Title 'Which drive should the profile folders go to?' -Items $items -Selected $sel -Timeout $MenuSeconds `
        -EscIndex ($items.Count - 1) -TimeoutIndex ($items.Count - 1) -TimeoutLabel "back, drive stays $Current"
    if ($pick -ge $drives.Count) { return $null }
    return $drives[$pick].Name.TrimEnd('\').ToUpperInvariant()
}

function Save-Choice([string]$Action, [string]$Drive) {
    Set-Content -LiteralPath $ResultFile -Encoding ASCII -Value @("ACTION=$Action", "TARGET_DRIVE=$Drive")
}

$drive = ConvertTo-DriveName $DefaultDrive
$action = if (Test-DriveReady $drive) { 'MOVE' } else { 'SKIP' }
Show-Plan $drive $action

$interactive = $env:PCSETUP_NO_MENU -ne '1' -and [Environment]::UserInteractive
if ($interactive) {
    try {
        $interactive = -not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected -and ($null -ne [Console]::KeyAvailable) -and ([Console]::WindowWidth -gt 0)
    }
    catch { $interactive = $false }
}
if (-not $interactive) {
    Write-Host ''
    Write-Host 'No interactive console - going ahead with the plan above.' -ForegroundColor DarkGray
    Save-Choice $action $drive
    # return, not exit: under the transcript start-log.ps1 starts, Windows PowerShell 5.1 logs an
    # "exit" here as 'TerminatingError(): "System error."' - a false error in every run log.
    return
}

$timeout = $Seconds
while ($true) {
    $continueText = if ($action -eq 'MOVE') { "Continue: move the folders to $drive\Users\$ProfileFolder" } else { 'Continue: skip this step (nothing is changed)' }
    $items = @($continueText, 'Choose another drive', 'Skip this step (nothing is moved, nothing is changed)')
    $choice = Show-Menu -Title 'What should step 5 do?' -Items $items -Selected 0 -Timeout $timeout -TimeoutIndex 0
    $timeout = $MenuSeconds
    if ($choice -eq 0) { break }
    if ($choice -eq 2) { $action = 'SKIP'; break }
    $picked = Select-Drive $drive
    if ($picked) {
        $drive = $picked
        $action = 'MOVE'
        Show-Plan $drive $action
    }
}

Write-Host ''
if ($action -eq 'MOVE') { Write-Host "Going ahead: profile folders -> $drive\Users\$ProfileFolder" -ForegroundColor Green }
else { Write-Host 'Going ahead: step 5 skipped.' -ForegroundColor Yellow }
Save-Choice $action $drive
return
