param([string]$Path = '')

# Auto-elevate to Administrator (param() has to come first in a script that takes parameters).
# Only when run with -Path: dot-sourced as a library it must never relaunch or exit its caller.
if ($Path -and -not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    # The path goes in double quotes with a trailing space (a "Z:\" root would otherwise escape the
    # closing quote); paths cannot contain a double quote, and an apostrophe is harmless here.
    $fwd = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Path `"$($Path.Trim()) `""
    Start-Process PowerShell -ArgumentList $fwd -Verb RunAs
    exit
}

# Take ownership of a folder or drive the way right-click > Take Ownership does - owner = this
# account, OWNER RIGHTS full control (takeown + icacls /grant *S-1-3-4:F) - without ever following
# a link (2026-12-01). Shared by step 0.1 (sources\ownership-drives.ps1, whole drives) and the
# Explorer "Take Ownership" entries for folders and drives that script 9 installs, which run a copy
# of this file from %ProgramData%\PCSetup\take-ownership.
#
# Dot-sourced: defines the functions only. Run with -Path (the context menu): takes ownership of
# that folder or drive, prints the result and closes after a few seconds.
#
# Why not just "takeown /r" + "icacls /t": both walk INTO junctions and symbolic links, /l included
# (checked 2026-12-01), so one junction pointing at C:\Windows would hand Windows to the user. The
# walk lives in link-safe-tree.ps1. Folders Windows owns on purpose are left alone:
# System Volume Information, $RECYCLE.BIN, WindowsApps / ModifiableWindowsApps / WpSystem (Store
# apps on that drive break if they change hands), $WinREAgent, Config.Msi anywhere; Recovery,
# XboxGames and the page/swap/hibernation files at a drive's root.

. (Join-Path $PSScriptRoot 'link-safe-tree.ps1')

$excludedAnywhere = @('System Volume Information', '$RECYCLE.BIN', 'WindowsApps', 'ModifiableWindowsApps', 'WpSystem', '$WinREAgent', 'Config.Msi')
$excludedAtRoot = @('Recovery', 'XboxGames', 'pagefile.sys', 'swapfile.sys', 'hiberfil.sys', 'DumpStack.log.tmp', 'DumpStack.log')

function Test-Excluded([string]$Name, [bool]$AtRoot) {
    if ($excludedAnywhere -contains $Name) { return $true }
    return ($AtRoot -and $excludedAtRoot -contains $Name)
}

# takeown /d wants the localized "yes" letter.
function Get-TakeownYes {
    switch ([Globalization.CultureInfo]::CurrentUICulture.TwoLetterISOLanguageName) {
        { $_ -in @('es', 'pt', 'it') } { return 'S' }
        { $_ -in @('de', 'nl') } { return 'J' }
        'fr' { return 'O' }
        default { return 'Y' }
    }
}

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

# One takeown + icacls pair on $Path, recursive or not. Returns the problems (empty = fine).
function Invoke-TakeOwnership([string]$Path, [bool]$Recurse) {
    if (-not $script:takeownYes) { $script:takeownYes = Get-TakeownYes }
    $target = Format-ToolPath $Path
    $takeArgs = if ($Recurse) { "/f $target /r /d $script:takeownYes" } else { "/f $target" }
    $t = Invoke-OwnershipTool 'takeown.exe' $takeArgs
    $icaclsArgs = if ($Recurse) { "$target /grant *S-1-3-4:F /t /c /l /q" } else { "$target /grant *S-1-3-4:F /c /l /q" }
    $i = Invoke-OwnershipTool 'icacls.exe' $icaclsArgs -KeepOutput
    # icacls ends with "Successfully processed N files; Failed processing M files" (localized, but
    # always two numbers, the failures last).
    $failed = 0
    $summary = @($i.Out -split "`r?`n" | Where-Object { $_.Trim() }) | Select-Object -Last 1
    $nums = @([regex]::Matches([string]$summary, '\d+') | ForEach-Object { [long]$_.Value })
    if ($nums.Count -ge 2) { $failed = $nums[-1] } elseif ($i.Exit -ne 0) { $failed = 1 }
    $problems = @()
    if ($t.Exit -ne 0) { $problems += "takeown exit $($t.Exit) on ${Path}: $(($t.Errors | Select-Object -First 3) -join ' | ')" }
    if ($failed -gt 0) { $problems += "icacls failed on $failed item(s) under ${Path}: $(($i.Errors | Select-Object -First 3) -join ' | ')" }
    return $problems
}

# The whole tree under $Root, link-safe. -OnProblem gets each problem text, -Progress each folder.
# Returns the walk's counters plus Calls (tool runs) and Problems (count).
function Invoke-TakeOwnershipTree {
    param([Parameter(Mandatory = $true)][string]$Root, [scriptblock]$OnProblem = { param($Text) }, [scriptblock]$Progress = { param($Path) })
    $script:toCalls = 0
    $script:toRetry = New-Object Collections.Generic.List[object]
    $apply = {
        param($P, $Recurse)
        $script:toCalls += 2
        if (@(Invoke-TakeOwnership $P $Recurse).Count -gt 0) { $script:toRetry.Add(@($P, $Recurse)) }
    }
    # The root-only exclusions (Recovery, XboxGames, pagefile.sys...) only mean something at a
    # DRIVE's root; at the top of an ordinary folder a "Recovery" subfolder is just a folder.
    $script:toDriveRoot = ($Root.TrimEnd('\') -match '^[A-Za-z]:$')
    $walk = Invoke-LinkSafeTree -Root $Root `
        -Single { param($Path, $IsRoot) & $apply $Path $false } `
        -Subtree { param($Path) & $apply $Path $true } `
        -Excluded { param($Name, $AtRoot) Test-Excluded $Name ($AtRoot -and $script:toDriveRoot) } `
        -Progress $Progress
    # Second pass over what failed: the tree can change under a long walk (step 5 moves the profile
    # folders onto the same drive while step 0.1 is still running). A path that is gone is not a
    # problem; one that is still there gets one more try, and only then counts.
    $script:toProblems = 0
    foreach ($r in $script:toRetry) {
        if (-not (Test-Path -LiteralPath ($r[0] -replace '\\\*$', ''))) { continue }
        $script:toCalls += 2
        foreach ($x in @(Invoke-TakeOwnership $r[0] $r[1])) { $script:toProblems++; & $OnProblem $x }
    }
    foreach ($u in $walk.Unlistable) { $script:toProblems++; & $OnProblem "cannot list $u" }
    $walk.Calls = $script:toCalls
    $walk.Problems = $script:toProblems
    return $walk
}

# Folders whose ownership must never change hands: the Windows drive as a whole and the system
# folders on it (the same list the Explorer entry hides itself on).
function Test-ProtectedTarget([string]$Full) {
    $f = $Full.TrimEnd('\').ToUpperInvariant()
    if ($f -eq $env:SystemDrive.TrimEnd('\').ToUpperInvariant()) { return $true }
    $win = $env:SystemRoot.TrimEnd('\').ToUpperInvariant()
    if ($f -eq $win -or $f.StartsWith($win + '\')) { return $true }
    foreach ($p in @((Join-Path $env:SystemDrive 'Users'), $env:ProgramData, $env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if ($p -and $f -eq $p.TrimEnd('\').ToUpperInvariant()) { return $true }
    }
    return $false
}

if (-not $Path) { return }

# ---------------------------------------------------------------- run from the context menu
# Explorer passes the path as "%1 " (with a trailing space, so a drive root's backslash cannot
# escape the closing quote); trim it back.
$target = $Path.Trim().Trim('"').Trim()
if ($target -match '^[A-Za-z]:$') { $target += '\' }
$host.UI.RawUI.WindowTitle = "Take Ownership - $target"
$me = [Security.Principal.WindowsIdentity]::GetCurrent()
Write-Host "Take Ownership: $target" -ForegroundColor Cyan
Write-Host "Owner becomes $($me.Name), with OWNER RIGHTS full control. Links are not followed." -ForegroundColor Gray
$exit = 0
if (-not (Test-Path -LiteralPath $target)) {
    Write-Host "Not found: $target" -ForegroundColor Red; $exit = 1
}
elseif (Test-ProtectedTarget ([IO.Path]::GetFullPath($target))) {
    Write-Host "Refused: $target is the Windows drive or a system folder; taking ownership of it breaks Windows." -ForegroundColor Red; $exit = 1
}
elseif ((Test-Path -LiteralPath $target -PathType Container) -and (([IO.File]::GetAttributes($target) -band [IO.FileAttributes]::ReparsePoint) -ne 0) -and $target -notmatch '^[A-Za-z]:\\$') {
    # A junction or symbolic link: walking it would walk its TARGET (C:\Windows, say), and the
    # protected-folder check above only sees the link's own path. Links are never followed.
    Write-Host "Refused: $target is a link (junction or symbolic link); links are never followed. Take ownership of the folder it points to instead." -ForegroundColor Red; $exit = 1
}
elseif (-not (Test-Path -LiteralPath $target -PathType Container)) {
    $problems = @(Invoke-TakeOwnership $target $false)
    foreach ($p in $problems) { Write-Host "  $p" -ForegroundColor Red }
    if ($problems.Count -gt 0) { $exit = 1 }
}
else {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $last = [Diagnostics.Stopwatch]::StartNew()
    $walk = Invoke-TakeOwnershipTree -Root $target `
        -OnProblem { param($Text) Write-Host "  $Text" -ForegroundColor Red } `
        -Progress { param($P) if ($last.ElapsedMilliseconds -ge 500) { $last.Restart(); $line = "  $P"; $w = [Math]::Max(20, $host.UI.RawUI.WindowSize.Width - 1); if ($line.Length -gt $w) { $line = $line.Substring(0, $w) }; Write-Host ("`r" + $line.PadRight($w)) -NoNewline } }
    Write-Host ''
    # Verify: the folder itself now belongs to this account.
    # The .NET call, not Get-Acl: launched from a PowerShell 7 window, Windows PowerShell inherits
    # PS7's PSModulePath and cannot load Microsoft.PowerShell.Security (seen 2026-12-01).
    $owner = ([IO.Directory]::GetAccessControl($target)).GetOwner([Security.Principal.SecurityIdentifier]).Value
    if ($owner -ne $me.User.Value) { Write-Host "  $target is still owned by $owner" -ForegroundColor Red; $exit = 1 }
    if ($walk.Problems -gt 0) { $exit = 1 }
    Write-Host ("{0} folders walked, {1} links left alone, {2} system items skipped, {3} problem(s), {4:N0} s" -f $walk.Folders, $walk.Links, $walk.Skipped, $walk.Problems, $clock.Elapsed.TotalSeconds)
}
if ($exit -eq 0) { Write-Host 'Done.' -ForegroundColor Green } else { Write-Host 'Finished with problems (see above).' -ForegroundColor Yellow }
Start-Sleep -Seconds $(if ($exit -eq 0) { 5 } else { 30 })
exit $exit
