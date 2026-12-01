param(
    [ValidateSet('Menu', 'Worker', 'Report', 'Wait')][string]$Mode = 'Menu',
    [string]$Drives = '',
    [string]$LogFile = '',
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

# Step 0.1 - take ownership of every drive except the Windows one (owner's ask, 2026-12-01).
#
#   -Mode Menu    (0.1-ownerships.bat) shows the plan and a timed checklist like step 5: by
#                 default every fixed NTFS/ReFS drive except the Windows drive and drives already
#                 done; the user can add or remove drives or skip. No key = the default. Then it
#                 starts the Worker as a separate hidden process and returns at once, so the
#                 setup goes on installing while the drives are processed.
#   -Mode Worker  does the work and keeps a status file up to date.
#   -Mode Report  (run-all.bat, at the end) prints the worker's state; exit 1 if it failed or died.
#   -Mode Wait    (remote-call.ps1, before a reboot) waits for a running worker to finish.
#
# The work is the same as the "Take Ownership" entry script 9 puts on drives:
#   takeown /f <path> /r /d Y   +   icacls <path> /grant *S-1-3-4:F /t /c
# (owner = the account running the setup, OWNER RIGHTS full control), with two differences:
# - Links are never followed. takeown /r and icacls /t BOTH walk into junctions and symbolic
#   links, /l included (checked 2026-12-01), so one junction on D: pointing at C:\Windows would
#   take ownership of Windows. The tree is walked first without following links; the recursive
#   commands run only on subtrees that contain no link. A folder that holds links gets the
#   non-recursive form (takeown /f "dir\*", which leaves a junction's target alone - checked).
# - Folders Windows owns on purpose are left alone: System Volume Information, $RECYCLE.BIN,
#   WindowsApps / ModifiableWindowsApps / WpSystem (Store apps installed on that drive break if
#   they change hands), XboxGames, Recovery, $WinREAgent, Config.Msi, and the page/swap/
#   hibernation files.
# The Windows drive is never offered: taking ownership of it breaks Windows.

$stateDir = Join-Path $env:ProgramData 'PCSetup\ownership'
$statusFile = Join-Path $stateDir 'status.json'
$doneFile = Join-Path $stateDir 'done.json'

$excludedAnywhere = @('System Volume Information', '$RECYCLE.BIN', 'WindowsApps', 'ModifiableWindowsApps', 'WpSystem', '$WinREAgent', 'Config.Msi')
$excludedAtRoot = @('Recovery', 'XboxGames', 'pagefile.sys', 'swapfile.sys', 'hiberfil.sys', 'DumpStack.log.tmp', 'DumpStack.log')

function Format-Size([double]$Bytes) {
    if ($Bytes -ge 1TB) { return '{0:N1} TB' -f ($Bytes / 1TB) }
    return '{0:N1} GB' -f ($Bytes / 1GB)
}

function Read-JsonFile([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { return (Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json) } catch { return $null }
}

# Written to a temp file and renamed over the old one, so a reader never sees half a file.
function Write-JsonFile([string]$Path, $Object) {
    $null = New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force -ErrorAction SilentlyContinue
    $tmp = "$Path.tmp"
    [IO.File]::WriteAllText($tmp, ($Object | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding($false)))
    # [NullString]::Value, not $null: PowerShell turns $null into "" for a string argument, and
    # Replace() rejects "" as a backup path ("The path is not of a legal form").
    if (Test-Path -LiteralPath $Path) { [IO.File]::Replace($tmp, $Path, [NullString]::Value) } else { [IO.File]::Move($tmp, $Path) }
}

# Volume GUID per drive letter, so "already done" follows the disk and not the letter.
function Get-VolumeIds {
    $map = @{}
    try {
        foreach ($v in @(Get-CimInstance Win32_Volume -ErrorAction Stop)) {
            if ($v.DriveLetter) { $map[$v.DriveLetter.ToUpperInvariant()] = [string]$v.DeviceID }
        }
    }
    catch { }
    return $map
}

# Every drive the menu can show. Default = fixed, NTFS/ReFS, not Windows, not done before.
function Get-OwnershipDrives {
    $ids = Get-VolumeIds
    $done = Read-JsonFile $doneFile
    $system = $env:SystemDrive.ToUpperInvariant()
    $list = @()
    foreach ($d in [IO.DriveInfo]::GetDrives()) {
        $name = $d.Name.TrimEnd('\').ToUpperInvariant()
        if (-not $d.IsReady -or ($d.DriveType -ne 'Fixed' -and $d.DriveType -ne 'Removable')) { continue }
        $id = $ids[$name]
        $doneOn = $null
        if ($done -and $id -and ($done.PSObject.Properties.Name -contains $id)) { $doneOn = [string]$done.$id }
        $format = [string]$d.DriveFormat
        $note = ''
        $offer = $true
        if ($name -eq $system) { $offer = $false; $note = 'Windows drive - never (taking ownership of it breaks Windows)' }
        elseif ($format -notin @('NTFS', 'ReFS')) { $offer = $false; $note = "$format has no permissions to take" }
        $list += [pscustomobject]@{
            Name = $name; Label = [string]$d.VolumeLabel; Type = [string]$d.DriveType; Format = $format
            Size = [double]$d.TotalSize; Free = [double]$d.AvailableFreeSpace; VolumeId = $id
            DoneOn = $doneOn; Offer = $offer; Note = $note
            Default = ($offer -and $d.DriveType -eq 'Fixed' -and -not $doneOn)
        }
    }
    return $list
}

function Test-Excluded([string]$Name, [bool]$AtRoot) {
    if ($excludedAnywhere -contains $Name) { return $true }
    return ($AtRoot -and $excludedAtRoot -contains $Name)
}

# The worker's process, if it is still the same process that wrote the status (a reused PID
# belongs to a process with a different start time).
function Get-LiveWorker($Status) {
    if (-not $Status -or -not $Status.Pid) { return $null }
    $p = Get-Process -Id ([int]$Status.Pid) -ErrorAction SilentlyContinue
    if (-not $p) { return $null }
    try { if ($Status.StartTicks -and $p.StartTime.Ticks -ne [long]$Status.StartTicks) { return $null } } catch { }
    return $p
}

# ============================================================================ worker
function Invoke-OwnershipTool([string]$Exe, [string]$Arguments, [switch]$KeepOutput) {
    $psi = New-Object Diagnostics.ProcessStartInfo($Exe, $Arguments)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi)
    $errTask = $p.StandardError.ReadToEndAsync()
    $out = ''
    # takeown /r prints a line per file (millions on a big drive): drain it without keeping it.
    if ($KeepOutput) { $out = $p.StandardOutput.ReadToEnd() } else { $p.StandardOutput.BaseStream.CopyTo([IO.Stream]::Null) }
    $p.WaitForExit()
    $err = @($errTask.Result -split "`r?`n" | Where-Object { $_.Trim() })
    return @{ Exit = $p.ExitCode; Out = $out; Errors = $err }
}

function Format-ToolPath([string]$Path) {
    # The walk uses \\?\ paths (long paths); takeown does not accept them ("File or Directory not
    # found"), so the tools get the plain form.
    if ($Path.StartsWith('\\?\')) { $Path = $Path.Substring(4) }
    # A quoted path must not end in \ (it would escape the closing quote); a drive root has no
    # spaces, so it goes unquoted.
    if ($Path -match '^[A-Za-z]:\\\*?$') { return $Path }
    return '"' + $Path.TrimEnd('\') + '"'
}

function Invoke-TakeOwnership([string]$Path, [bool]$Recurse) {
    $target = Format-ToolPath $Path
    $takeArgs = if ($Recurse) { "/f $target /r /d $script:yes" } else { "/f $target" }
    $t = Invoke-OwnershipTool 'takeown.exe' $takeArgs
    $script:calls++
    $icaclsArgs = if ($Recurse) { "$target /grant *S-1-3-4:F /t /c /l /q" } else { "$target /grant *S-1-3-4:F /c /l /q" }
    $i = Invoke-OwnershipTool 'icacls.exe' $icaclsArgs -KeepOutput
    $script:calls++
    # icacls ends with "Successfully processed N files; Failed processing M files" (localized, but
    # always two numbers, the failures last).
    $failed = 0
    $summary = @($i.Out -split "`r?`n" | Where-Object { $_.Trim() }) | Select-Object -Last 1
    $nums = @([regex]::Matches([string]$summary, '\d+') | ForEach-Object { [long]$_.Value })
    if ($nums.Count -ge 2) { $failed = $nums[-1] } elseif ($i.Exit -ne 0) { $failed = 1 }
    $problems = @()
    if ($t.Exit -ne 0) { $problems += "takeown exit $($t.Exit) on ${Path}: $(($t.Errors | Select-Object -First 3) -join ' | ')" }
    if ($failed -gt 0) { $problems += "icacls failed on $failed item(s) under ${Path}: $(($i.Errors | Select-Object -First 3) -join ' | ')" }
    foreach ($p in $problems) { Add-WorkerFailure $p }
}

function Add-WorkerFailure([string]$Text) {
    $script:failureCount++
    if ($script:failures.Count -lt 200) { $script:failures.Add($Text) }
    Write-Host "  $Text" -ForegroundColor Red
}

function Update-WorkerStatus([string]$Current, [string]$State = 'running', [switch]$Force) {
    if (-not $Force -and $script:statusClock.ElapsedMilliseconds -lt 2000) { return }
    $script:statusClock.Restart()
    $script:status.State = $State
    $script:status.Current = $Current
    $script:status.Folders = $script:dirs
    $script:status.Links = $script:links
    $script:status.Skipped = $script:skipped
    $script:status.ToolCalls = $script:calls
    $script:status.FailureCount = $script:failureCount
    $script:status.Failures = @($script:failures)
    $script:status.Updated = (Get-Date).ToString('s')
    try { Write-JsonFile $statusFile $script:status } catch { }
}

function Invoke-Worker {
    if ($LogFile) { $env:PCSETUP_LOG = $LogFile }
    if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'start-log.ps1')) { . (Join-Path $PSScriptRoot 'start-log.ps1') }
    . (Join-Path $PSScriptRoot 'link-safe-tree.ps1')
    # takeown /d wants the localized "yes" letter.
    $script:yes = switch ([Globalization.CultureInfo]::CurrentUICulture.TwoLetterISOLanguageName) {
        { $_ -in @('es', 'pt', 'it') } { 'S'; break }
        { $_ -in @('de', 'nl') } { 'J'; break }
        'fr' { 'O'; break }
        default { 'Y' }
    }
    $script:dirs = 0; $script:links = 0; $script:skipped = 0; $script:calls = 0; $script:failureCount = 0
    $script:failures = New-Object Collections.Generic.List[string]
    $script:statusClock = [Diagnostics.Stopwatch]::StartNew()
    $me = [Security.Principal.WindowsIdentity]::GetCurrent()
    $self = Get-Process -Id $PID
    $script:status = [ordered]@{
        State = 'running'; Pid = $PID; StartTicks = $self.StartTime.Ticks; Drives = @($Drives -split ',' | Where-Object { $_ })
        Log = $env:PCSETUP_LOG; Started = (Get-Date).ToString('s'); Current = ''; DoneDrives = @()
        Folders = 0; Links = 0; Skipped = 0; ToolCalls = 0; FailureCount = 0; Failures = @(); Updated = ''
    }
    Update-WorkerStatus -Current '' -Force
    Write-Host "Taking ownership for $($me.Name): $($script:status.Drives -join ', ')" -ForegroundColor Cyan
    $ids = Get-VolumeIds
    $system = $env:SystemDrive.ToUpperInvariant()
    foreach ($drive in $script:status.Drives) {
        $drive = $drive.Trim().TrimEnd('\').ToUpperInvariant()
        if ($drive -eq $system) { Add-WorkerFailure "$drive is the Windows drive - refused"; continue }
        $root = "$drive\"
        if (-not (Test-Path -LiteralPath $root)) { Add-WorkerFailure "$drive is not present"; continue }
        $before = $script:failureCount
        $clock = [Diagnostics.Stopwatch]::StartNew()
        Write-Host "== $drive" -ForegroundColor Cyan
        try {
            # The walk that never follows links lives in link-safe-tree.ps1 (shared with step 5).
            $walk = Invoke-LinkSafeTree -Root $root `
                -Single { param($Path, $IsRoot) Invoke-TakeOwnership $Path $false } `
                -Subtree { param($Path) Invoke-TakeOwnership $Path $true } `
                -Excluded { param($Name, $AtRoot) Test-Excluded $Name $AtRoot } `
                -Progress { param($Path) $script:dirs++; Update-WorkerStatus -Current $Path }
            $script:links += $walk.Links
            $script:skipped += $walk.Skipped
            foreach ($u in $walk.Unlistable) { Add-WorkerFailure "cannot list $u" }
        }
        catch { Add-WorkerFailure "$drive stopped: $($_.Exception.Message)" }
        # Verify: the root and every top-level item now belong to this account.
        foreach ($item in @(Get-Item -LiteralPath $root -Force) + @(Get-ChildItem -LiteralPath $root -Force -ErrorAction SilentlyContinue |
                    Where-Object { -not (Test-Excluded $_.Name $true) -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) })) {
            try {
                $owner = (Get-Acl -LiteralPath $item.FullName).GetOwner([Security.Principal.SecurityIdentifier]).Value
                if ($owner -ne $me.User.Value) { Add-WorkerFailure "$($item.FullName) is still owned by $owner" }
            }
            catch { Add-WorkerFailure "cannot read the owner of $($item.FullName): $($_.Exception.Message)" }
        }
        $took = [int]$clock.Elapsed.TotalMinutes
        if ($script:failureCount -eq $before) {
            Write-Host "   $drive done in $took min" -ForegroundColor Green
            $script:status.DoneDrives = @($script:status.DoneDrives) + $drive
            if ($ids[$drive]) {
                $done = Read-JsonFile $doneFile
                $h = [ordered]@{}
                if ($done) { foreach ($p in $done.PSObject.Properties) { $h[$p.Name] = $p.Value } }
                $h[$ids[$drive]] = "$drive $((Get-Date).ToString('yyyy-MM-dd'))"
                Write-JsonFile $doneFile $h
            }
        }
        else { Write-Host "   $drive finished with $($script:failureCount - $before) problem(s) in $took min" -ForegroundColor Yellow }
    }
    $final = if ($script:failureCount -eq 0) { 'done' } else { 'failed' }
    $script:status.Finished = (Get-Date).ToString('s')
    Update-WorkerStatus -Current '' -State $final -Force
    Write-Host "Ownership: $final ($($script:dirs) folders walked, $($script:links) links left alone, $($script:skipped) system items skipped, $($script:failureCount) problems)"
    try { Stop-Transcript | Out-Null } catch { }
    if ($final -eq 'done') { exit 0 } else { exit 1 }
}

# ============================================================================ report / wait
function Show-Report {
    $s = Read-JsonFile $statusFile
    if (-not $s) { Write-Host 'Ownership (step 0.1): never started on this machine.' -ForegroundColor DarkGray; return 0 }
    $drv = @($s.Drives) -join ', '
    switch ([string]$s.State) {
        'skipped' { Write-Host 'Ownership (step 0.1): skipped.' -ForegroundColor DarkGray; return 0 }
        'done' { Write-Host "Ownership (step 0.1): done for $drv. Log: $($s.Log)" -ForegroundColor Green; return 0 }
        'failed' {
            Write-Host "Ownership (step 0.1): finished with $($s.FailureCount) problem(s) on $drv. Log: $($s.Log)" -ForegroundColor Red
            foreach ($f in @($s.Failures) | Select-Object -First 10) { Write-Host "  $f" -ForegroundColor Red }
            return 1
        }
        default {
            if (Get-LiveWorker $s) {
                Write-Host "Ownership (step 0.1): still running in the background on $drv ($($s.Folders) folders so far, now $($s.Current)). Log: $($s.Log)" -ForegroundColor Yellow
                return 0
            }
            Write-Host "Ownership (step 0.1): stopped before finishing on $drv (killed or rebooted). Run 0.1-ownerships.bat again. Log: $($s.Log)" -ForegroundColor Red
            return 1
        }
    }
}

function Wait-Worker {
    $s = Read-JsonFile $statusFile
    $p = Get-LiveWorker $s
    if ($p) {
        Write-Host 'Waiting for step 0.1 (taking ownership of the other drives) to finish before rebooting...' -ForegroundColor Cyan
        while (-not $p.HasExited) {
            $s = Read-JsonFile $statusFile
            if ($s) { Write-Host ("`r  {0} folders, now {1}" -f $s.Folders, $s.Current).PadRight(100).Substring(0, 100) -NoNewline }
            Start-Sleep -Seconds 5
        }
        Write-Host ''
    }
    return (Show-Report)
}

# ============================================================================ menu
function Show-OwnershipPlan($List) {
    Write-Host ''
    Write-Host '=============================================================' -ForegroundColor Cyan
    Write-Host '  Step 0.1 - take ownership of the other drives' -ForegroundColor Cyan
    Write-Host '=============================================================' -ForegroundColor Cyan
    Write-Host "Every file and folder on the chosen drives becomes owned by $env:USERDOMAIN\$env:USERNAME, with"
    Write-Host 'OWNER RIGHTS full control - the same as right-click > Take Ownership on the drive.'
    Write-Host 'Links (junctions, symbolic links) are never followed; System Volume Information, the recycle'
    Write-Host 'bin, Store/Xbox app folders and the page/hibernation files are left alone.'
    Write-Host 'It runs in a separate background process at low priority; the setup keeps installing.'
    Write-Host ''
    foreach ($d in $List) {
        $label = if ($d.Label) { $d.Label } else { '-' }
        $line = '  {0}  {1,-14} {2,-9} {3,10} of {4}' -f $d.Name, $label, $d.Type, (Format-Size ($d.Size - $d.Free)), (Format-Size $d.Size)
        if (-not $d.Offer) { Write-Host "$line   $($d.Note)" -ForegroundColor DarkGray }
        elseif ($d.DoneOn) { Write-Host "$line   already done ($($d.DoneOn)); not selected unless you check it" -ForegroundColor Gray }
        elseif ($d.Default) { Write-Host "$line   selected" -ForegroundColor Green }
        else { Write-Host "$line   not selected by default (removable)" -ForegroundColor Gray }
    }
}

function Start-Worker([string[]]$Names) {
    $log = if ($env:PCSETUP_LOG) { $env:PCSETUP_LOG -replace '\.log$', '-ownership.log' }
           else { Join-Path (Join-Path $env:SystemDrive 'PCSetup-logs') ('ownership-{0}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss')) }
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$PSCommandPath`"",
        '-Mode', 'Worker', '-Drives', ($Names -join ','), '-LogFile', "`"$log`"")
    # Working directory outside the run folder: remote-call.ps1 deletes its temp workspace when
    # the run ends, and a process sitting in it would keep the folder from going.
    $p = Start-Process powershell.exe -ArgumentList $argList -WindowStyle Hidden -WorkingDirectory $env:SystemRoot -PassThru
    try { $p.PriorityClass = [Diagnostics.ProcessPriorityClass]::BelowNormal } catch { }
    # Written by the launcher too, so a Report right after this already sees the job.
    Write-JsonFile $statusFile ([ordered]@{ State = 'running'; Pid = $p.Id; StartTicks = $p.StartTime.Ticks; Drives = $Names; Log = $log; Started = (Get-Date).ToString('s'); Folders = 0; Current = '' })
    Start-Sleep -Seconds 2
    if ($p.HasExited -and $p.ExitCode -ne 0) {
        Write-Host "The background process ended at once (exit $($p.ExitCode)). Log: $log" -ForegroundColor Red
        return $false
    }
    Write-Host "Started in the background (PID $($p.Id), low priority): $($Names -join ', ')" -ForegroundColor Green
    Write-Host "Log: $log - the setup goes on now; run-all reports the result at the end." -ForegroundColor Gray
    return $true
}

function Invoke-Menu {
    if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'start-log.ps1')) { . (Join-Path $PSScriptRoot 'start-log.ps1') }
    . (Join-Path $PSScriptRoot 'console-menu.ps1')
    $running = Get-LiveWorker (Read-JsonFile $statusFile)
    if ($running) {
        Write-Host "Step 0.1 is already running in the background (PID $($running.Id)); not starting it twice." -ForegroundColor Yellow
        return 0
    }
    $list = @(Get-OwnershipDrives)
    $offer = @($list | Where-Object { $_.Offer })
    Show-OwnershipPlan $list
    if ($offer.Count -eq 0) { Write-Host 'No drive other than the Windows one - nothing to do.' -ForegroundColor DarkGray; return 0 }
    $checked = [bool[]]@($offer | ForEach-Object { [bool]$_.Default })
    if (Test-InteractiveConsole) {
        $rows = @($offer | ForEach-Object {
                $label = if ($_.Label) { $_.Label } else { '-' }
                '{0}  {1,-14} {2,10} used{3}' -f $_.Name, $label, (Format-Size ($_.Size - $_.Free)), $(if ($_.DoneOn) { "  (done $($_.DoneOn))" } else { '' })
            })
        $names = @($offer | ForEach-Object { $_.Name })
        $labelFor = { param($c) $sel = @(for ($i = 0; $i -lt $c.Count; $i++) { if ($c[$i]) { $names[$i] } }); if ($sel.Count) { 'start with ' + ($sel -join ', ') } else { 'nothing checked - skip' } }.GetNewClosure()
        $r = Show-Checklist -Title 'Which drives should step 0.1 take ownership of?' -Rows $rows -Checked $checked `
            -Actions @('Start with the checked drives', 'Skip this step') -Timeout $Seconds -MenuSeconds $MenuSeconds -TimeoutAction 0 -TimeoutLabel $labelFor
        if ($r.Action -eq 1) { $checked = [bool[]]@($checked | ForEach-Object { $false }) } else { $checked = $r.Checked }
    }
    else { Write-Host 'No interactive console - going ahead with the selection above.' -ForegroundColor DarkGray }
    $chosen = @(for ($i = 0; $i -lt $offer.Count; $i++) { if ($checked[$i]) { $offer[$i].Name } })
    if ($chosen.Count -eq 0) {
        Write-Host 'Step 0.1 skipped: no drive changes hands. Run 0.1-ownerships.bat later to do it.' -ForegroundColor Yellow
        Write-JsonFile $statusFile ([ordered]@{ State = 'skipped'; Drives = @(); Started = (Get-Date).ToString('s') })
        return 0
    }
    if (Start-Worker $chosen) { return 0 }
    return 1
}

switch ($Mode) {
    'Worker' { Invoke-Worker }
    'Report' { exit (Show-Report) }
    'Wait' { exit (Wait-Worker) }
    default { exit (Invoke-Menu) }
}
