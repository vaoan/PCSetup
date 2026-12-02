# Auto-elevate to Administrator - only when run directly. It is meant to be dot-sourced, and then it
# must never relaunch or exit its caller.
if ($MyInvocation.InvocationName -ne '.' -and -not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Start-Process PowerShell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`"" -Verb RunAs
    exit
}
# Applies a recursive ACL tool (takeown /r, icacls /t) to a folder tree WITHOUT following links.
# Dot-source it.
#
# Why: takeown /r and icacls /t both walk into junctions and symbolic links, /l included (checked
# 2026-12-01): one junction pointing at C:\Windows inside the tree would take ownership of, or
# reset the permissions of, Windows itself. So the tree is walked first, without following links,
# and the recursive form of the tool runs only on subtrees that contain no link. A folder that
# does hold a link gets the non-recursive form on itself and on its direct children ("dir\*"),
# which leaves a link's target alone (checked for takeown and icacls), then the recursive form on
# each link-free child.
#
#   Invoke-LinkSafeTree -Root <folder> -Single { param($Path, $IsRoot) ... } -Subtree { param($Path) ... }
#       [-Excluded { param($Name, $AtRoot) <bool> }] [-Progress { param($Path) }]
#
# -Single gets one path to treat non-recursively: a folder, a file, a link itself, or "dir\*" (all
# direct children of dir). It is also called on a folder that cannot be listed, before listing it
# again (taking ownership is what makes it listable). -Subtree gets a link-free folder to treat
# recursively. Paths are plain (no \\?\ prefix); the walk itself uses \\?\ so long paths work.
# Returns @{ Folders; Links; Skipped; Unlistable; RootIsLink } (the unlistable paths, at most 200;
# RootIsLink = the root itself is a junction/symlink, so nothing was done).

function Invoke-LinkSafeTree {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][scriptblock]$Single,
        [Parameter(Mandatory = $true)][scriptblock]$Subtree,
        [scriptblock]$Excluded = { param($Name, $AtRoot) $false },
        [scriptblock]$Progress = { param($Path) }
    )
    $script:lstState = @{
        Single = $Single; Subtree = $Subtree; Excluded = $Excluded; Progress = $Progress
        Folders = 0; Links = 0; Skipped = 0; Unlistable = (New-Object Collections.Generic.List[string])
    }
    $r = $Root.TrimEnd('\')
    if ($r -match '^[A-Za-z]:$') { $r += '\' }
    if (-not $r.StartsWith('\\?\')) { $r = '\\?\' + $r }
    $rootInfo = [IO.DirectoryInfo]$r
    # The root itself may be a junction or a symbolic link (right-click > Take Ownership on one):
    # listing it lists its TARGET, so the walk would take a junction to C:\Windows as if it were
    # the tree. A link root is counted and left alone; nothing is called on it or below it.
    if ($rootInfo.Exists -and (($rootInfo.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) -and -not ($r -match '^\\\\\?\\[A-Za-z]:\\$')) {
        $script:lstState.Links++
        return @{ Folders = 0; Links = 1; Skipped = 0; Unlistable = @(); RootIsLink = $true }
    }
    $null = Invoke-LinkSafeNode $rootInfo $true
    return @{ Folders = $script:lstState.Folders; Links = $script:lstState.Links; Skipped = $script:lstState.Skipped; Unlistable = @($script:lstState.Unlistable); RootIsLink = $false }
}

function ConvertTo-PlainPath([string]$Path) {
    if ($Path.StartsWith('\\?\')) { return $Path.Substring(4) }
    return $Path
}

# Post-order. Returns $true when the subtree is clean (no link, nothing excluded, all listable):
# the parent then covers it with one -Subtree call. Otherwise it has been handled here.
function Invoke-LinkSafeNode([IO.DirectoryInfo]$Dir, [bool]$IsRoot) {
    $s = $script:lstState
    $s.Folders++
    $plain = ConvertTo-PlainPath $Dir.FullName
    & $s.Progress $plain
    $kids = $null
    try { $kids = @($Dir.EnumerateFileSystemInfos()) }
    catch {
        & $s.Single $plain $IsRoot
        try { $kids = @($Dir.EnumerateFileSystemInfos()) }
        catch {
            if ($s.Unlistable.Count -lt 200) { $s.Unlistable.Add("${plain}: $($_.Exception.Message)") }
            return $false
        }
    }
    $dirty = $IsRoot
    $hasExcluded = $false
    $cleanDirs = New-Object Collections.Generic.List[string]
    $others = New-Object Collections.Generic.List[string]
    foreach ($k in $kids) {
        if (& $s.Excluded $k.Name $IsRoot) { $hasExcluded = $true; $dirty = $true; $s.Skipped++; continue }
        $others.Add((ConvertTo-PlainPath $k.FullName))
        if (($k.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { $dirty = $true; $s.Links++; continue }
        if (($k.Attributes -band [IO.FileAttributes]::Directory) -ne 0) {
            if (Invoke-LinkSafeNode ([IO.DirectoryInfo]$k) $false) { $cleanDirs.Add((ConvertTo-PlainPath $k.FullName)) } else { $dirty = $true }
        }
    }
    if (-not $dirty) { return $true }

    # This folder and its direct children (links themselves, never their targets) ...
    & $s.Single $plain $IsRoot
    if ($others.Count -gt 0) {
        if ($hasExcluded) { foreach ($o in $others) { & $s.Single $o $false } }
        else { & $s.Single ($plain.TrimEnd('\') + '\*') $false }
    }
    # ... then every clean subtree below it in one go.
    foreach ($c in $cleanDirs) { & $s.Subtree $c }
    return $false
}
