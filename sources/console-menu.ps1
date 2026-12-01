# Auto-elevate to Administrator - only when run directly. It is meant to be dot-sourced, and then it
# must never relaunch or exit its caller.
if ($MyInvocation.InvocationName -ne '.' -and -not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Start-Process PowerShell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`"" -Verb RunAs
    exit
}
# Console checklist used by the timed menus of the setup steps (dot-source it).
#
# Show-Checklist draws a list of toggleable rows plus action rows in place and returns
# @{ Action = <index into $Actions>; Checked = <bool[]> }. Up/Down move, Space or Enter on a row
# toggles it, 1-9 toggle row n, Enter on an action takes it. The countdown starts at $Timeout;
# the first key replaces it with $MenuSeconds. When it runs out, $TimeoutAction is taken with
# the rows as they are checked at that moment - the default, never whatever is highlighted
# (same rule as profile-folders-menu.ps1, whose first version took the highlight).

function Test-InteractiveConsole {
    if ($env:PCSETUP_NO_MENU -eq '1' -or -not [Environment]::UserInteractive) { return $false }
    try {
        return (-not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected -and
            ($null -ne [Console]::KeyAvailable) -and ([Console]::WindowWidth -gt 0))
    }
    catch { return $false }
}

function Show-Checklist {
    param([string]$Title, [string[]]$Rows, [bool[]]$Checked, [string[]]$Actions, [int]$Timeout,
        [int]$MenuSeconds = 60, [int]$TimeoutAction = 0, [scriptblock]$TimeoutLabel)
    $checked = [bool[]]@($Checked)
    $count = $Rows.Count + $Actions.Count
    $width = [Math]::Max(40, [Console]::WindowWidth - 1)
    $lines = $count + 2
    Write-Host ''
    Write-Host $Title -ForegroundColor Cyan
    for ($i = 0; $i -lt $lines; $i++) { Write-Host '' }
    $top = [Console]::CursorTop - $lines
    $draw = {
        param($sel, $left, $touched)
        for ($i = 0; $i -lt $count; $i++) {
            [Console]::SetCursorPosition(0, $top + $i)
            $mark = if ($i -eq $sel) { '>' } else { ' ' }
            if ($i -lt $Rows.Count) {
                $box = if ($checked[$i]) { '[x]' } else { '[ ]' }
                $text = ('  {0} {1}. {2} {3}' -f $mark, ($i + 1), $box, $Rows[$i])
            }
            else { $text = ('  {0}    {1}' -f $mark, $Actions[$i - $Rows.Count]) }
            if ($text.Length -gt $width) { $text = $text.Substring(0, $width) }
            if ($i -eq $sel) { Write-Host $text.PadRight($width) -ForegroundColor Black -BackgroundColor Cyan -NoNewline }
            else { Write-Host $text.PadRight($width) -NoNewline }
        }
        [Console]::SetCursorPosition(0, $top + $count + 1)
        $what = if ($TimeoutLabel) { & $TimeoutLabel $checked } else { $Actions[$TimeoutAction] }
        $hint = if ($touched) { "Space toggles, Enter chooses. With no choice in $left s: $what" }
                else { "In $left s: $what. Up/Down, Space to toggle, Enter to choose." }
        if ($hint.Length -gt $width) { $hint = $hint.Substring(0, $width) }
        Write-Host $hint.PadRight($width) -ForegroundColor Yellow -NoNewline
    }
    try { while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true) } } catch { }
    $sel = $Rows.Count + $TimeoutAction
    $left = $Timeout
    $touched = $false
    $tick = [Diagnostics.Stopwatch]::StartNew()
    $action = -1
    $cursorWasVisible = $true
    try { $cursorWasVisible = [Console]::CursorVisible; [Console]::CursorVisible = $false } catch { }
    try {
        & $draw $sel $left $touched
        while ($action -lt 0) {
            if ([Console]::KeyAvailable) {
                $k = [Console]::ReadKey($true)
                if (-not $touched) { $touched = $true; $left = $MenuSeconds; $tick.Restart() }
                $n = 0
                switch ($k.Key) {
                    'UpArrow'   { $sel = ($sel - 1 + $count) % $count }
                    'DownArrow' { $sel = ($sel + 1) % $count }
                    'Spacebar'  { if ($sel -lt $Rows.Count) { $checked[$sel] = -not $checked[$sel] } }
                    'Enter'     { if ($sel -lt $Rows.Count) { $checked[$sel] = -not $checked[$sel] } else { $action = $sel - $Rows.Count } }
                    default {
                        if ([int]::TryParse([string]$k.KeyChar, [ref]$n) -and $n -ge 1 -and $n -le $Rows.Count) {
                            $sel = $n - 1; $checked[$sel] = -not $checked[$sel]
                        }
                    }
                }
                & $draw $sel $left $touched
                continue
            }
            if ($tick.ElapsedMilliseconds -ge 1000) {
                $tick.Restart()
                $left--
                if ($left -le 0) { $left = 0; $action = $TimeoutAction; $sel = $Rows.Count + $action }
                & $draw $sel $left $touched
            }
            Start-Sleep -Milliseconds 50
        }
    }
    finally {
        try { [Console]::CursorVisible = $cursorWasVisible } catch { }
        [Console]::SetCursorPosition(0, $top + $lines)
    }
    Write-Host ('Chosen: ' + $Actions[$action]) -ForegroundColor Green
    return @{ Action = $action; Checked = $checked }
}
