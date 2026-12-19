#Requires -Modules Pester
# sources.tests.ps1 - every file under sources\, tested under Windows PowerShell 5.1 (where the
# setup runs), not pwsh: the 5.1 traps (@() unrolling, PSCustomObject.Count, hex literals that are
# Int32, $LASTEXITCODE left over by an earlier command) are invisible in PowerShell 7.
#
# How: each test builds a small script out of the functions it needs - taken from the source file
# with the AST, so what runs is exactly what ships - plus the test code, runs it in a fresh
# powershell.exe and reads back one "RESULT:<json>" line. Nothing here installs, uninstalls, loads a
# hive, or touches an ACL, a link or a file outside the per-run temp folder; registry reads go
# through mocks (Get-RegistryValueState, Get-PathParts...), never through test keys.
#
#   tests\run-tests.ps1 -Path tests\sources.tests.ps1

$ErrorActionPreference = 'Stop'
$IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

BeforeDiscovery {
    $script:sourceFiles = @(Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot '..\sources') -Filter *.ps1 | ForEach-Object { @{ Name = $_.Name; Path = $_.FullName } })
}

BeforeAll {
    $script:ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $script:src = (Resolve-Path (Join-Path $PSScriptRoot '..\sources')).Path
    $script:work = Join-Path ([IO.Path]::GetTempPath()) ('pcsetup-sources-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $null = New-Item -ItemType Directory -Path $script:work -Force

    # Function definitions from a source file, by name, as text (the shipped code, not a copy).
    function Get-Fn([string]$File, [string[]]$Name) {
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $script:src $File), [ref]$null, [ref]$null)
        $defs = $ast.FindAll({ param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst] }, $true)
        $out = foreach ($n in $Name) {
            $d = @($defs | Where-Object { $_.Name -eq $n }) | Select-Object -First 1
            if (-not $d) { throw "function $n not found in $File" }
            $d.Extent.Text
        }
        return ($out -join "`r`n`r`n")
    }

    # Runs $Code in a fresh Windows PowerShell 5.1 (PSModulePath cleared, as every .bat does) and
    # returns @{ Result = <the RESULT: json>; Out = <all output>; Exit; Dir = <its own temp folder> }.
    # The code can use $T (that temp folder) and $S (sources\).
    function Invoke-51([string]$Code, [hashtable]$Env = @{}) {
        $dir = Join-Path $script:work ([guid]::NewGuid().ToString('N').Substring(0, 10))
        $null = New-Item -ItemType Directory -Path $dir -Force
        $file = Join-Path $dir 'test.ps1'
        $head = "`$ErrorActionPreference = 'Stop'`r`n`$T = '$dir'`r`n`$S = '$($script:src)'`r`n"
        [IO.File]::WriteAllText($file, $head + $Code, (New-Object Text.UTF8Encoding($true)))
        $saved = @{}
        foreach ($k in @('PSModulePath') + @($Env.Keys)) { $saved[$k] = [Environment]::GetEnvironmentVariable($k, 'Process') }
        try {
            [Environment]::SetEnvironmentVariable('PSModulePath', $null, 'Process')
            foreach ($k in $Env.Keys) { [Environment]::SetEnvironmentVariable($k, $Env[$k], 'Process') }
            $out = @(& $script:ps51 -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $file 2>&1 | ForEach-Object { "$_" })
            $code = $LASTEXITCODE
        }
        finally { foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k], 'Process') } }
        $line = @($out | Where-Object { $_.StartsWith('RESULT:') }) | Select-Object -Last 1
        $result = if ($line) { $line.Substring(7) | ConvertFrom-Json } else { $null }
        return @{ Result = $result; Out = ($out -join "`n"); Exit = $code; Dir = $dir }
    }

    function New-Junction([string]$Link, [string]$Target) {
        $null = & cmd.exe /c "mklink /J `"$Link`" `"$Target`"" 2>&1
        if (-not (Test-Path -LiteralPath $Link)) { throw "could not create junction $Link" }
    }
}

AfterAll {
    # Junctions first (so nothing is followed), then the folder.
    Get-ChildItem -LiteralPath $script:work -Recurse -Force -Attributes ReparsePoint -ErrorAction SilentlyContinue |
        ForEach-Object { [IO.Directory]::Delete($_.FullName) }
    Remove-Item -LiteralPath $script:work -Recurse -Force -ErrorAction SilentlyContinue
}

Describe "every file in sources\" {
    It "<Name> parses under Windows PowerShell 5.1 and is ASCII or carries a BOM" -ForEach $sourceFiles {
        $bytes = [IO.File]::ReadAllBytes($Path)
        $bom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
        if (-not $bom) { @($bytes | Where-Object { $_ -gt 127 }).Count | Should -Be 0 -Because "$Name has no BOM, so 5.1 reads it as CP1252" }
        $r = Invoke-51 "`$e = `$null; [void][Management.Automation.Language.Parser]::ParseFile('$Path', [ref]`$null, [ref]`$e); 'RESULT:' + (ConvertTo-Json @(`$e | ForEach-Object { `$_.Message }) -Compress)"
        @($r.Result).Count | Should -Be 0 -Because ($r.Out)
    }

    It "the libraries can be dot-sourced without relaunching or ending the caller" {
        # A library's elevation block must be guarded ($MyInvocation.InvocationName -ne '.'): an
        # unguarded one 'exit's whoever dot-sources it when that process is not elevated.
        foreach ($lib in 'link-safe-tree.ps1', 'console-menu.ps1', 'winget-scope.ps1', 'remove-scoop-copy.ps1') {
            $text = Get-Content -LiteralPath (Join-Path $src $lib) -Raw
            $text | Should -Match "MyInvocation\.InvocationName -ne '\.'" -Because "$lib is dot-sourced"
        }
        $r = Invoke-51 @'
. "$S\link-safe-tree.ps1"; . "$S\console-menu.ps1"; . "$S\winget-scope.ps1"; . "$S\remove-scoop-copy.ps1"
. "$S\status-line.ps1"; . "$S\win11debloat.ps1"; . "$S\take-ownership.ps1"; . "$S\icon-writer.ps1"
'RESULT:' + (ConvertTo-Json @{ ok = [bool](Get-Command Invoke-LinkSafeTree, Show-Checklist, Install-WingetMachineApp, Remove-ScoopCopy, Invoke-CommandWithStatus, Get-RegFileMismatch, Invoke-TakeOwnershipTree, Write-NativeIcon -ErrorAction Stop) } -Compress)
'@
        $r.Result.ok | Should -BeTrue -Because $r.Out
    }

    It "the .reg files are registry exports" {
        foreach ($f in Get-ChildItem -LiteralPath $src -Filter *.reg) {
            (Get-Content -LiteralPath $f.FullName -TotalCount 1) | Should -Match '^(Windows Registry Editor Version 5\.00|REGEDIT4)'
        }
    }
}

Describe "link-safe-tree.ps1" {
    BeforeAll {
        $script:lst = @'
. "$S\link-safe-tree.ps1"
$root = Join-Path $T 'root'; $outside = Join-Path $T 'outside'
foreach ($d in "$root\a\sub", "$root\b\c", "$root\System Volume Information", $outside) { $null = New-Item -ItemType Directory -Path $d -Force }
foreach ($f in "$root\a\f.txt", "$root\a\sub\g.txt", "$root\b\h.txt", "$root\b\c\i.txt", "$root\r.txt", "$outside\secret.txt") { Set-Content -LiteralPath $f -Value x }
$null = cmd /c "mklink /J `"$root\b\j`" `"$outside`""
$calls = New-Object Collections.Generic.List[string]
$single = { param($P, $IsRoot) $calls.Add("S|$P") }
$subtree = { param($P) $calls.Add("T|$P") }
$excluded = { param($N, $AtRoot) $N -eq 'System Volume Information' }
'@ + "`r`n"
    }

    It "never hands a link, its target or an excluded folder to a recursive call" {
        $r = Invoke-51 ($lst + @'
$w = Invoke-LinkSafeTree -Root $root -Single $single -Subtree $subtree -Excluded $excluded
[IO.Directory]::Delete("$root\b\j")
'RESULT:' + (ConvertTo-Json @{ calls = @($calls); links = $w.Links; skipped = $w.Skipped; root = $root; isLink = $w.RootIsLink } -Compress)
'@)
        $calls = @($r.Result.calls); $root = $r.Result.root
        $r.Result | Should -Not -BeNullOrEmpty -Because $r.Out
        $calls | Should -Contain "T|$root\a"
        $calls | Should -Contain "T|$root\b\c"
        $calls | Should -Contain "S|$root\b"
        $calls | Should -Contain "S|$root\b\*"
        $calls | Should -Not -Contain "T|$root\b"
        $calls | Should -Not -Contain "T|$root"
        @($calls | Where-Object { $_ -match 'outside|System Volume Information|\\b\\j\\' }).Count | Should -Be 0
        $r.Result.links | Should -Be 1
        $r.Result.skipped | Should -Be 1
        $r.Result.isLink | Should -BeFalse
    }

    It "a root that is itself a junction is not walked (regression: it walked the target)" {
        # Right-click > Take Ownership on a junction to C:\Windows: listing the junction lists
        # C:\Windows, so the old walk called takeown on Windows' own folders.
        $r = Invoke-51 ($lst + @'
$w = Invoke-LinkSafeTree -Root "$root\b\j" -Single $single -Subtree $subtree -Excluded $excluded
[IO.Directory]::Delete("$root\b\j")
'RESULT:' + (ConvertTo-Json @{ calls = @($calls); isLink = $w.RootIsLink; links = $w.Links } -Compress)
'@)
        @($r.Result.calls | Where-Object { $_ }).Count | Should -Be 0 -Because ($r.Out)
        $r.Result.isLink | Should -BeTrue
        $r.Result.links | Should -Be 1
    }
}

Describe "take-ownership.ps1" {
    BeforeAll { $script:to = ". `"`$S\take-ownership.ps1`"`r`n" }

    It "excludes Windows' own folders everywhere and the page files only at a drive root" {
        $r = Invoke-51 ($to + @'
'RESULT:' + (ConvertTo-Json @{
    svi = Test-Excluded 'System Volume Information' $false; apps = Test-Excluded 'WindowsApps' $false
    recRoot = Test-Excluded 'Recovery' $true; recDeep = Test-Excluded 'Recovery' $false
    page = Test-Excluded 'pagefile.sys' $true; data = Test-Excluded 'Data' $true } -Compress)
'@)
        $r.Result.svi | Should -BeTrue; $r.Result.apps | Should -BeTrue
        $r.Result.recRoot | Should -BeTrue; $r.Result.recDeep | Should -BeFalse
        $r.Result.page | Should -BeTrue; $r.Result.data | Should -BeFalse
    }

    It "formats tool paths without \\?\ and never ends a quoted path in a backslash" {
        $r = Invoke-51 ($to + @'
'RESULT:' + (ConvertTo-Json @{ a = Format-ToolPath '\\?\D:\Some Folder\'; b = Format-ToolPath 'D:\'; c = Format-ToolPath 'D:\*'; d = Format-ToolPath 'D:\x\*'; y = Get-TakeownYes } -Compress)
'@)
        $r.Result.a | Should -Be '"D:\Some Folder"'
        $r.Result.b | Should -Be 'D:\'
        $r.Result.c | Should -Be 'D:\*'
        $r.Result.d | Should -Be '"D:\x\*"'
        $r.Result.y | Should -Match '^[A-Z]$'
    }

    It "refuses the Windows drive and the system folders" {
        $r = Invoke-51 ($to + @'
'RESULT:' + (ConvertTo-Json @{ drive = Test-ProtectedTarget "$env:SystemDrive\"; win = Test-ProtectedTarget $env:SystemRoot
    sys32 = Test-ProtectedTarget "$env:SystemRoot\System32"; pf = Test-ProtectedTarget $env:ProgramFiles
    users = Test-ProtectedTarget "$env:SystemDrive\Users"; other = Test-ProtectedTarget 'Q:\Data'; winLike = Test-ProtectedTarget "$($env:SystemRoot)Old" } -Compress)
'@)
        foreach ($k in 'drive', 'win', 'sys32', 'pf', 'users') { $r.Result.$k | Should -BeTrue -Because $k }
        $r.Result.other | Should -BeFalse
        $r.Result.winLike | Should -BeFalse
    }

    It "the context-menu run refuses a junction instead of walking its target" {
        (Get-Content -LiteralPath (Join-Path $src 'take-ownership.ps1') -Raw) | Should -Match 'Refused: \$target is a link'
    }

    It "takes ownership of a temp tree with the real tools and leaves a junction's target alone" -Skip:(-not $IsAdmin) {
        $r = Invoke-51 ($to + @'
$root = Join-Path $T 'tree'; $outside = Join-Path $T 'outside'
$null = New-Item -ItemType Directory -Path "$root\in\deep", $outside -Force
Set-Content "$root\in\deep\f.txt" x; Set-Content "$outside\o.txt" x
$null = cmd /c "mklink /J `"$root\j`" `"$outside`""
$w = Invoke-TakeOwnershipTree -Root $root
$hasOwnerRights = { param($p) @(([IO.Directory]::GetAccessControl($p)).GetAccessRules($true, $false, [Security.Principal.SecurityIdentifier]) | Where-Object { $_.IdentityReference.Value -eq 'S-1-3-4' }).Count -gt 0 }
$res = @{ problems = $w.Problems; links = $w.Links; inside = (& $hasOwnerRights "$root\in\deep"); outside = (& $hasOwnerRights $outside) }
[IO.Directory]::Delete("$root\j")
'RESULT:' + (ConvertTo-Json $res -Compress)
'@)
        $r.Result.problems | Should -Be 0 -Because $r.Out
        $r.Result.links | Should -Be 1
        $r.Result.inside | Should -BeTrue
        $r.Result.outside | Should -BeFalse -Because 'the junction target must not be touched'
    }

    It "a tree whose root is a junction gets no tool call at all" {
        $r = Invoke-51 ($to + @'
$outside = Join-Path $T 'outside'; $null = New-Item -ItemType Directory -Path $outside -Force
$null = cmd /c "mklink /J `"$T\link`" `"$outside`""
$w = Invoke-TakeOwnershipTree -Root "$T\link"
[IO.Directory]::Delete("$T\link")
'RESULT:' + (ConvertTo-Json @{ calls = $w.Calls; isLink = $w.RootIsLink } -Compress)
'@)
        $r.Result.calls | Should -Be 0
        $r.Result.isLink | Should -BeTrue
    }
}

Describe "ownership-drives.ps1" {
    BeforeAll {
        $script:od = (Get-Fn 'ownership-drives.ps1' 'Format-Size', 'Read-JsonFile', 'Write-JsonFile', 'Get-LiveWorker', 'Show-Report', 'Invoke-Menu') + "`r`n`$statusFile = Join-Path `$T 'status.json'`r`n"
    }

    It "writes JSON atomically and reads it back; a broken file reads as nothing" {
        $r = Invoke-51 ($od + @'
Write-JsonFile $statusFile ([ordered]@{ State = 'running'; Drives = @('D:') })
Write-JsonFile $statusFile ([ordered]@{ State = 'done'; Drives = @('D:', 'E:') })
$a = Read-JsonFile $statusFile
Set-Content -LiteralPath "$T\bad.json" -Value '{ not json'
'RESULT:' + (ConvertTo-Json @{ state = $a.State; drives = @($a.Drives); bad = ($null -eq (Read-JsonFile "$T\bad.json")); missing = ($null -eq (Read-JsonFile "$T\none.json")); tmpLeft = (Test-Path "$statusFile.tmp"); size = (Format-Size 1.5TB) } -Compress)
'@)
        $r.Result.state | Should -Be 'done'
        @($r.Result.drives) | Should -Be @('D:', 'E:')
        $r.Result.bad | Should -BeTrue
        $r.Result.missing | Should -BeTrue
        $r.Result.tmpLeft | Should -BeFalse
        $r.Result.size | Should -Match '^1[.,]5 TB$'
    }

    It "recognises the live worker by PID and start time, never by PID alone" {
        $r = Invoke-51 ($od + @'
$me = Get-Process -Id $PID
'RESULT:' + (ConvertTo-Json @{
    same = [bool](Get-LiveWorker ([pscustomobject]@{ Pid = $PID; StartTicks = $me.StartTime.Ticks }))
    reused = [bool](Get-LiveWorker ([pscustomobject]@{ Pid = $PID; StartTicks = $me.StartTime.Ticks + 1 }))
    none = [bool](Get-LiveWorker $null) } -Compress)
'@)
        $r.Result.same | Should -BeTrue
        $r.Result.reused | Should -BeFalse
        $r.Result.none | Should -BeFalse
    }

    It "Report: done/skipped/never = 0, failed and a dead 'running' worker = 1" {
        $r = Invoke-51 ($od + @'
$codes = @{}
$codes.never = Show-Report
foreach ($s in @(@{ State = 'done' }, @{ State = 'skipped' }, @{ State = 'failed'; FailureCount = 1; Failures = @('x') }, @{ State = 'running'; Pid = 999999; StartTicks = 1 })) {
    Write-JsonFile $statusFile $s; $codes[$s.State] = Show-Report
}
'RESULT:' + (ConvertTo-Json $codes -Compress)
'@)
        $r.Result.never | Should -Be 0
        $r.Result.done | Should -Be 0
        $r.Result.skipped | Should -Be 0
        $r.Result.failed | Should -Be 1
        $r.Result.running | Should -Be 1
    }

    It "a drive chosen at the start of the run as 'D:\' is still taken (regression: TrimEnd('') kept the backslash)" {
        Copy-Item -LiteralPath (Join-Path $src 'console-menu.ps1') -Destination $work -Force
        $r = Invoke-51 ($od + @'
Copy-Item "$T\..\console-menu.ps1" $T
function Get-OwnershipDrives { @([pscustomobject]@{ Name = 'D:'; Label = 'Data'; Type = 'Fixed'; Size = 1GB; Free = 1MB; Offer = $true; Default = $false; DoneOn = $null; Note = '' },
                                 [pscustomobject]@{ Name = 'E:'; Label = 'More'; Type = 'Fixed'; Size = 1GB; Free = 1MB; Offer = $true; Default = $true; DoneOn = $null; Note = '' }) }
function Show-OwnershipPlan { }
function Start-Worker([string[]]$Names) { $script:started = $Names; return $true }
$env:PCSETUP_OWNERSHIP_DRIVES = 'D:\'
$code = Invoke-Menu
'RESULT:' + (ConvertTo-Json @{ code = $code; started = @($script:started) } -Compress)
'@)
        $r.Result.code | Should -Be 0 -Because $r.Out
        @($r.Result.started) | Should -Be @('D:')
    }
}

Describe "status-line.ps1" {
    BeforeAll { $script:sl = ". `"`$S\status-line.ps1`"`r`n" }

    It "reads the last percentage, clamped to 100 (regression: '150%' threw while drawing the bar)" {
        $r = Invoke-51 ($sl + @'
'RESULT:' + (ConvertTo-Json @{ dism = Get-ProgressPercent "[==   12.5%   ]`r[=====   35.0%  ]"; none = ($null -eq (Get-ProgressPercent 'no numbers'))
    over = Get-ProgressPercent 'speed 150%'; big = (Get-ProgressPercent 'x 1234% y'); last = Get-LastOutputLine "a`r`nb   c`r`n`r`n" } -Compress)
'@)
        $r.Result.dism | Should -Be 35
        $r.Result.none | Should -BeTrue
        $r.Result.over | Should -Be 100
        $r.Result.big | Should -BeNullOrEmpty -Because '1234% is not a percentage of anything'
        $r.Result.last | Should -Be 'b c'
    }

    It "draws the line for a tool that prints more than 100% without throwing" {
        $r = Invoke-51 ($sl + @'
$res = Invoke-CommandWithStatus -Label 'Test' -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-Command', "Write-Output '150%'; Start-Sleep -Seconds 3; exit 7") -QuietSeconds 0
'RESULT:' + (ConvertTo-Json @{ exit = $res.ExitCode; out = $res.Output } -Compress)
'@)
        $r.Result.exit | Should -Be 7 -Because $r.Out
        $r.Result.out | Should -Match '150%'
    }

    It "keeps an argument with a space in one piece (regression: Start-Process split it)" {
        $r = Invoke-51 ($sl + @'
$d = Join-Path $T 'dir with space'; $null = New-Item -ItemType Directory -Path $d
Set-Content -LiteralPath "$d\echo.ps1" -Value 'Write-Output ("[" + ($args -join "|") + "]")'
$res = Invoke-CommandWithStatus -Label 'Echo' -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "$d\echo.ps1", 'arg one', 'two')
'RESULT:' + (ConvertTo-Json @{ exit = $res.ExitCode; out = "$($res.Output)".Trim(); q = @((ConvertTo-CommandLineArgument 'a b'), (ConvertTo-CommandLineArgument 'C:\x y\'), (ConvertTo-CommandLineArgument '--dir="C:\a b"'), (ConvertTo-CommandLineArgument 'plain')) } -Compress)
'@)
        $r.Result.exit | Should -Be 0 -Because $r.Out
        $r.Result.out | Should -Be '[arg one|two]'
        @($r.Result.q) | Should -Be @('"a b"', '"C:\x y\\"', '--dir="C:\a b"', 'plain')
    }

    It "leaves a single argument string alone (callers pass '/S /NORESTART' that way)" {
        $r = Invoke-51 ($sl + @'
$res = Invoke-CommandWithStatus -Label 'Cmd' -FilePath 'cmd.exe' -ArgumentList '/c echo one two& exit 3'
'RESULT:' + (ConvertTo-Json @{ exit = $res.ExitCode; out = "$($res.Output)".Trim() } -Compress)
'@)
        $r.Result.exit | Should -Be 3
        $r.Result.out | Should -Be 'one two'
    }

    It "logs every command to <log>-commands.log and removes its temp capture files" {
        $r = Invoke-51 ($sl + @'
$before = @(Get-ChildItem $env:TEMP -Filter 'pcsetup-status-*' -ErrorAction SilentlyContinue).Count
$job = Start-CommandCapture -Label 'Logged' -FilePath 'cmd.exe' -ArgumentList '/c echo hello'
$res = Wait-CommandWithStatus -Job $job
'RESULT:' + (ConvertTo-Json @{ log = (Get-Content -LiteralPath "$T\run-commands.log" -Raw); left = (Test-Path $job.Stdout) -or (Test-Path $job.Stderr) } -Compress)
'@) -Env @{ PCSETUP_LOG = (Join-Path $work 'placeholder.log') }
        # PCSETUP_LOG is fixed per test run; point it into this test's folder from inside instead.
        $r2 = Invoke-51 ($sl + @'
$env:PCSETUP_LOG = Join-Path $T 'run.log'
$job = Start-CommandCapture -Label 'Logged' -FilePath 'cmd.exe' -ArgumentList '/c echo hello'
$res = Wait-CommandWithStatus -Job $job
'RESULT:' + (ConvertTo-Json @{ log = (Get-Content -LiteralPath "$T\run-commands.log" -Raw); left = ((Test-Path $job.Stdout) -or (Test-Path $job.Stderr)) } -Compress)
'@)
        $r2.Result.log | Should -Match '\| Logged \| exit 0'
        $r2.Result.log | Should -Match 'hello'
        $r2.Result.left | Should -BeFalse
    }

    It "reads the last real dism.log message" {
        $r = Invoke-51 ($sl + @'
$log = Join-Path $T 'dism.log'
Set-Content -LiteralPath $log -Value @(
    '2026-12-01 10:00:00, Info                  DISM   PID=1 TID=2 Enabling feature NetFx3 - CDISMPackageManager::Enable',
    '2026-12-01 10:00:01, Info                  CSI    noise',
    '2026-12-01 10:00:02, Info                  DISM   DISM.EXE: ')
'RESULT:' + (ConvertTo-Json @{ msg = Get-DismLogMessage $log; none = Get-DismLogMessage "$T\missing.log" } -Compress)
'@)
        $r.Result.msg | Should -Be 'Enabling feature NetFx3'
        $r.Result.none | Should -Be ''
    }

    It "QuickEdit: a process without a console gets false, not an exception" {
        $r = Invoke-51 ($sl + "'RESULT:' + (ConvertTo-Json @{ v = (Disable-ConsoleQuickEdit) } -Compress)")
        $r.Result.v | Should -BeOfType [bool]
    }
}

Describe "winget-scope.ps1" {
    BeforeAll { $script:ws = ". `"`$S\winget-scope.ps1`"`r`n" }

    It "splits uninstall commands, also an unquoted path with spaces (regression)" {
        $r = Invoke-51 ($ws + @'
$a = Split-UninstallCommand '"C:\Users\x\AppData\Local\App\unins000.exe" /SILENT'
$b = Split-UninstallCommand 'C:\Users\Jane Doe\AppData\Local\App\uninst.exe /S'
$c = Split-UninstallCommand 'C:\x\Update.exe --uninstall'
$d = Split-UninstallCommand 'rundll32 something'
'RESULT:' + (ConvertTo-Json @{ a = $a; b = $b; c = $c; d = ($null -eq $d) } -Compress)
'@)
        $r.Result.a.Exe | Should -Be 'C:\Users\x\AppData\Local\App\unins000.exe'
        $r.Result.a.Args | Should -Be '/SILENT'
        $r.Result.b.Exe | Should -Be 'C:\Users\Jane Doe\AppData\Local\App\uninst.exe'
        $r.Result.b.Args | Should -Be '/S'
        $r.Result.c.Args | Should -Be '--uninstall'
        $r.Result.d | Should -BeTrue
    }

    It "only ever starts an uninstaller in a known silent form" {
        $r = Invoke-51 ($ws + @'
$e = { param($h) [pscustomobject]$h }
'RESULT:' + (ConvertTo-Json @{
    inno = Get-SilentUninstall (& $e @{ QuietUninstallString = '"C:\a\unins000.exe" /SILENT'; UninstallString = '"C:\a\unins000.exe"' })
    msi = Get-SilentUninstall (& $e @{ UninstallString = 'MsiExec.exe /X{12345678-1234-1234-1234-123456789ABC}' })
    sq = Get-SilentUninstall (& $e @{ UninstallString = '"C:\a\Update.exe" --uninstall' })
    nsis = Get-SilentUninstall (& $e @{ UninstallString = '"C:\a\Uninstall App.exe"' })
    unknown = ($null -eq (Get-SilentUninstall (& $e @{ UninstallString = '"C:\a\remove.exe"' })))
    msiNoGuid = ($null -eq (Get-SilentUninstall (& $e @{ UninstallString = 'MsiExec.exe /I foo' }))) } -Compress)
'@)
        $r.Result.inno.Args | Should -Be '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART'
        $r.Result.msi.Exe | Should -Be 'msiexec.exe'
        $r.Result.msi.Args | Should -Be '/x {12345678-1234-1234-1234-123456789ABC} /qn /norestart'
        $r.Result.sq.Args | Should -Be '--uninstall -s'
        $r.Result.nsis.Args | Should -Be '/S'
        $r.Result.unknown | Should -BeTrue
        $r.Result.msiNoGuid | Should -BeTrue
    }

    It "a winget that cannot run is not 'installed' (regression: the stale exit code 0 read as listed)" {
        $r = Invoke-51 ($ws + @'
$env:PATH = "$env:SystemRoot\System32"
Set-Alias -Name winget.exe -Value no-such-winget-here
cmd /c exit 0
$q = Invoke-WingetQuiet @('list', '--id', 'X.Y', '-e')
'RESULT:' + (ConvertTo-Json @{ code = $q.ExitCode; listed = (Test-WingetScope -Id 'X.Y' -Scope machine) } -Compress)
'@)
        $r.Result.code | Should -Be -1 -Because $r.Out
        $r.Result.listed | Should -BeFalse
    }

    It "reads winget's Name column, spinner frames and ellipsis stripped" {
        $r = Invoke-51 ($ws + @'
function Invoke-WingetQuiet { param([string[]]$Arguments) @{ ExitCode = 0; Output = @("   - `r   \ `rName                 Id            Version", '----', ("Some Long App Na" + [char]0x2026 + "  Vendor.App    1.0")) } }
'RESULT:' + (ConvertTo-Json @{ n = Get-WingetInstalledName -Id 'Vendor.App' -Scope user } -Compress)
'@)
        $r.Result.n | Should -Be 'Some Long App Na'
    }

    It "bounds the processes it may close to a folder strictly inside the profile" {
        $r = Invoke-51 ($ws + @'
$env:USERPROFILE = Join-Path $T 'profile'; $env:LOCALAPPDATA = "$env:USERPROFILE\AppData\Local"; $env:APPDATA = "$env:USERPROFILE\AppData\Roaming"
$null = New-Item -ItemType Directory -Path "$env:LOCALAPPDATA\Programs\App", "$env:LOCALAPPDATA\Programs" -Force
function Get-UserUninstallEntries { param($DisplayName) switch ($DisplayName) {
    'good' { [pscustomobject]@{ InstallLocation = "$env:LOCALAPPDATA\Programs\App" } }
    'broad' { [pscustomobject]@{ InstallLocation = "$env:LOCALAPPDATA\Programs" } }
    'outside' { [pscustomobject]@{ InstallLocation = $env:SystemRoot } }
    'icon' { [pscustomobject]@{ DisplayIcon = "`"$env:LOCALAPPDATA\Programs\App\app.exe`",0" } } } }
'RESULT:' + (ConvertTo-Json @{ good = Get-UserInstallRoot 'good'; broad = Get-UserInstallRoot 'broad'; outside = Get-UserInstallRoot 'outside'; icon = Get-UserInstallRoot 'icon'; root = "$env:LOCALAPPDATA\Programs\App" } -Compress)
'@)
        $r.Result.good | Should -Be $r.Result.root
        $r.Result.icon | Should -Be $r.Result.root
        $r.Result.broad | Should -BeNullOrEmpty
        $r.Result.outside | Should -BeNullOrEmpty
    }

    It "removes a winget portable copy only from this account's WinGet\Packages" {
        $r = Invoke-51 ($ws + @'
$env:LOCALAPPDATA = Join-Path $T 'local'
$pkg = "$env:LOCALAPPDATA\Microsoft\WinGet\Packages\Rufus.Rufus_x"; $null = New-Item -ItemType Directory $pkg -Force; Set-Content "$pkg\rufus.exe" x
$elsewhere = Join-Path $T 'elsewhere'; $null = New-Item -ItemType Directory $elsewhere; Set-Content "$elsewhere\keep.txt" x
Set-Content "$T\entry1" x; Set-Content "$T\entry2" x
$ok = Remove-WingetPortableUserCopy ([pscustomobject]@{ PSChildName = 'Rufus.Rufus_x'; InstallLocation = $null; PSPath = "$T\entry1" })
$refused = Remove-WingetPortableUserCopy ([pscustomobject]@{ PSChildName = 'x'; InstallLocation = $elsewhere; PSPath = "$T\entry2" })
'RESULT:' + (ConvertTo-Json @{ ok = $ok; gone = -not (Test-Path $pkg); refused = $refused; kept = (Test-Path "$elsewhere\keep.txt") } -Compress)
'@)
        $r.Result.ok | Should -BeTrue
        $r.Result.gone | Should -BeTrue
        $r.Result.refused | Should -BeFalse
        $r.Result.kept | Should -BeTrue
    }

    It "Install-WingetMachineApp: done when already machine-wide; fails without installing when the per-user copy stays" {
        $r = Invoke-51 ($ws + @'
$script:installs = 0
function Invoke-WingetWithStatus { $script:installs++ }
function Test-MachineScopeApp { param($Id, $Appx) $Id -eq 'Already.There' }
function Test-WingetScope { param($Id, $Scope) $Scope -eq 'user' }
function Remove-UserScopeCopy { param($Id, $Name) $false }
'RESULT:' + (ConvertTo-Json @{ there = Install-WingetMachineApp -Id 'Already.There'; stuck = Install-WingetMachineApp -Id 'User.Copy'; installs = $script:installs } -Compress)
'@)
        $r.Result.there | Should -BeTrue
        $r.Result.stuck | Should -BeFalse
        $r.Result.installs | Should -Be 0
    }
}

Describe "remove-scoop-copy.ps1" {
    BeforeAll { $script:rs = ". `"`$S\remove-scoop-copy.ps1`"`r`n" }

    It "finds Scoop where SCOOP / SCOOP_GLOBAL say, and only a 'current' folder counts" {
        $r = Invoke-51 ($rs + @'
$env:SCOOP = "$T\scoop\"; $env:SCOOP_GLOBAL = "$T\gscoop"
$null = New-Item -ItemType Directory "$T\scoop\apps\good\current", "$T\scoop\apps\failed\1.0", "$T\gscoop\apps\g\current" -Force
'RESULT:' + (ConvertTo-Json @{ root = Get-ScoopRoot; groot = Get-ScoopRoot -Global; good = [bool](Get-ScoopAppDir 'good'); failed = [bool](Get-ScoopAppDir 'failed'); g = [bool](Get-ScoopAppDir 'g' -Global); gLocal = [bool](Get-ScoopAppDir 'g') } -Compress)
'@)
        $r.Result.root | Should -BeLike '*\scoop'
        $r.Result.groot | Should -BeLike '*\gscoop'
        $r.Result.good | Should -BeTrue
        $r.Result.failed | Should -BeFalse
        $r.Result.g | Should -BeTrue
        $r.Result.gLocal | Should -BeFalse
    }

    It "Remove-ScoopCopy verifies the folder is gone instead of trusting scoop" {
        $r = Invoke-51 ($rs + @'
$env:SCOOP = "$T\scoop"
$null = New-Item -ItemType Directory "$T\scoop\apps\gone\current", "$T\scoop\apps\stuck\current" -Force
function scoop { param($Verb, $App) if ($Verb -eq 'uninstall' -and $App -eq 'gone') { Remove-Item "$env:SCOOP\apps\gone" -Recurse -Force } }
'RESULT:' + (ConvertTo-Json @{ gone = Remove-ScoopCopy -Package 'gone'; stuck = Remove-ScoopCopy -Package 'stuck'; never = Remove-ScoopCopy -Package 'never' } -Compress)
'@)
        $r.Result.gone | Should -BeTrue
        $r.Result.stuck | Should -BeFalse
        $r.Result.never | Should -BeTrue
    }

    It "Install-ScoopGlobalApp: fails when the global copy does not verify, retires the per-user copy when it does" {
        $r = Invoke-51 ($rs + @'
$env:SCOOP = "$T\scoop"; $env:SCOOP_GLOBAL = "$T\gscoop"
$null = New-Item -ItemType Directory "$T\scoop\apps\app\current" -Force
function scoop { param($Verb, $App, $Flag) if ($Verb -eq 'install') { $null = New-Item -ItemType Directory "$env:SCOOP_GLOBAL\apps\$App\current" -Force } elseif ($Verb -eq 'uninstall' -and -not $Flag) { Remove-Item "$env:SCOOP\apps\$App" -Recurse -Force } }
$bad = Install-ScoopGlobalApp -Package 'app' -Verify { param($d) $false }
$perUserAfterBad = Test-Path "$T\scoop\apps\app\current"
$good = Install-ScoopGlobalApp -Package 'app' -Verify { param($d) Test-Path $d }
'RESULT:' + (ConvertTo-Json @{ bad = $bad; keptAfterBad = $perUserAfterBad; good = $good; perUserGone = -not (Test-Path "$T\scoop\apps\app") } -Compress)
'@)
        $r.Result.bad | Should -BeFalse
        $r.Result.keptAfterBad | Should -BeTrue -Because 'the per-user copy stays until a global one verified'
        $r.Result.good | Should -BeTrue
        $r.Result.perUserGone | Should -BeTrue
    }
}

Describe "win11debloat.ps1" {
    BeforeAll { $script:wd = ". `"`$S\win11debloat.ps1`"`r`n" }

    It "compares every value of a .reg file, a DWORD with the high bit set included (regression)" {
        $r = Invoke-51 ($wd + @'
Set-Content -LiteralPath "$T\t.reg" -Encoding Unicode -Value @(
    'Windows Registry Editor Version 5.00', '',
    '[HKEY_CURRENT_USER\Software\PCSetupTest]',
    '"Ok"=dword:00000001', '"High"=dword:ffffffff', '"Wrong"=dword:00000002', '"Str"="a\"b"', '"Gone"=-', '"Bin"=dword:00000001', '"Missing"=dword:00000000',
    '[-HKEY_CURRENT_USER\Software\PCSetupTestDeleted]',
    '[HKEY_USERS\Default\Software\X]', '"V"=dword:00000001')
$script:seen = New-Object Collections.Generic.List[string]
function Get-RegistryValueState { param($Key, $Name)
    $script:seen.Add("$Key|$Name")
    if ($Key -like '*PCSetupTestDeleted') { return @{ Exists = $false; Value = $null; KeyExists = $true } }
    switch ($Name) {
        'Ok' { @{ Exists = $true; Value = 1; KeyExists = $true } }
        'High' { @{ Exists = $true; Value = [int]-1; KeyExists = $true } }
        'Wrong' { @{ Exists = $true; Value = 1; KeyExists = $true } }
        'Str' { @{ Exists = $true; Value = 'a"b'; KeyExists = $true } }
        'Gone' { @{ Exists = $true; Value = 'x'; KeyExists = $true } }
        'Bin' { @{ Exists = $true; Value = [byte[]](1, 2, 3); KeyExists = $true } }
        default { @{ Exists = $Name -eq 'V'; Value = 1; KeyExists = $true } } } }
$m = @(Get-RegFileMismatch -Path "$T\t.reg" -UserHiveMount 'PCSetupDefault')
'RESULT:' + (ConvertTo-Json @{ m = $m; seen = @($script:seen) } -Compress)
'@)
        $m = @($r.Result.m)
        ($m -join "`n") | Should -Not -Match '\\High' -Because 'dword:ffffffff read back as Int32 -1 is a match'
        ($m -join "`n") | Should -Not -Match '\\Ok |\\Str '
        ($m -join "`n") | Should -Match 'Wrong = 1, expected 2'
        ($m -join "`n") | Should -Match 'Gone should be absent'
        ($m -join "`n") | Should -Match 'Bin = .*expected 1'
        ($m -join "`n") | Should -Match 'Missing = missing'
        ($m -join "`n") | Should -Match 'PCSetupTestDeleted should not exist'
        @($r.Result.seen) | Should -Contain 'HKEY_USERS\PCSetupDefault\Software\X|V'
        $m.Count | Should -Be 5 -Because ($m -join '; ')
    }

    It "reads a real value without writing anything, and an unknown hive is 'missing'" {
        $r = Invoke-51 ($wd + @'
$a = Get-RegistryValueState 'HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows NT\CurrentVersion' 'CurrentBuild'
$b = Get-RegistryValueState 'HKEY_NOPE\x' 'y'
'RESULT:' + (ConvertTo-Json @{ a = $a.Exists; b = $b.Exists } -Compress)
'@)
        $r.Result.a | Should -BeTrue
        $r.Result.b | Should -BeFalse
    }

    It "maps options to .reg files from Features.json, skipping other builds and naming unknown options" {
        $r = Invoke-51 ($wd + @'
$root = Join-Path $T 'w'; $null = New-Item -ItemType Directory "$root\Config", "$root\Regfiles\Sysprep" -Force
$features = @{ Features = @(
    @{ FeatureId = 'A'; RegistryKey = 'A.reg' }, @{ FeatureId = 'Old'; RegistryKey = 'Old.reg'; MaxVersion = 1000 },
    @{ FeatureId = 'NoReg' }, @{ FeatureId = 'Gone'; RegistryKey = 'Gone.reg' }, @{ FeatureId = 'B'; RegistryKey = 'B.reg' }) }
$features | ConvertTo-Json -Depth 5 | Set-Content "$root\Config\Features.json"
'x' | Set-Content "$root\Regfiles\A.reg"; 'x' | Set-Content "$root\Regfiles\B.reg"; 'x' | Set-Content "$root\Regfiles\Sysprep\A.reg"
function Get-RegFileMismatch { param($Path, $UserHiveMount) if ($Path -like '*\B.reg') { 'v = 0, expected 1' } }
@{ Apps = @(@{ AppId = 'Keep.Me'; SelectedByDefault = $true }, @{ AppId = 'SpotifyAB.SpotifyMusic'; SelectedByDefault = $true }, @{ AppId = @('Two.A', 'Two.B'); SelectedByDefault = $true }, @{ AppId = 'Not.Default'; SelectedByDefault = $false }) } | ConvertTo-Json -Depth 5 | Set-Content "$root\Config\Apps.json"
@{ Settings = @(@{ Name = 'On'; Value = $true }, @{ Name = 'Off'; Value = $false }) } | ConvertTo-Json -Depth 5 | Set-Content "$root\Config\DefaultSettings.json"
'RESULT:' + (ConvertTo-Json @{
    bad = @(Test-Win11DebloatFeature -Root $root -FeatureId 'A', 'Old', 'NoReg', 'Gone', 'B', 'Unknown')
    unchecked = @(Get-Win11DebloatUncheckedFeature -Root $root -FeatureId 'A', 'NoReg')
    sysprep = @(Get-Win11DebloatSysprepFeature -Root $root -FeatureId 'A', 'B', 'Old', 'NoReg')
    apps = @(Get-Win11DebloatDefaultApps -Root $root)
    defaults = @(Get-Win11DebloatDefaultFeatures -Root $root)
    ai = $script:Win11DebloatAiOptions.Count } -Compress)
'@)
        $bad = @($r.Result.bad)
        $bad | Should -Contain 'B: v = 0, expected 1'
        $bad | Should -Contain 'Gone: Gone.reg is missing from the release'
        $bad | Should -Contain 'Unknown: not an option in this Win11Debloat release'
        $bad.Count | Should -Be 3 -Because 'A matches, Old is for another build, NoReg has no .reg file'
        @($r.Result.unchecked) | Should -Be @('NoReg')
        @($r.Result.sysprep) | Should -Be @('A')
        @($r.Result.apps) | Should -Be @('Keep.Me', 'Two.A', 'Two.B')
        @($r.Result.defaults) | Should -Be @('On')
        $r.Result.ai | Should -Be 7
    }

    It "a single mismatch still counts as one when collected with @() (5.1 unrolling)" {
        $r = Invoke-51 ($wd + @'
Set-Content "$T\one.reg" -Value @('[HKEY_CURRENT_USER\X]', '"A"=dword:00000001')
function Get-RegistryValueState { @{ Exists = $false; Value = $null; KeyExists = $true } }
'RESULT:' + (ConvertTo-Json @{ n = @(Get-RegFileMismatch -Path "$T\one.reg").Count } -Compress)
'@)
        $r.Result.n | Should -Be 1
    }
}

Describe "profile-folders-menu.ps1" {
    It "without a console it writes the default: MOVE to a present drive, SKIP for a missing one" {
        $r = Invoke-51 @'
$env:PCSETUP_LOG = Join-Path $T 'menu.log'
& "$S\profile-folders-menu.ps1" -DefaultDrive $env:SystemDrive -ProfileFolder 'tester' -ResultFile "$T\present.txt"
& "$S\profile-folders-menu.ps1" -DefaultDrive 'Q' -ProfileFolder 'tester' -ResultFile "$T\missing.txt"
'RESULT:' + (ConvertTo-Json @{ present = [string[]](Get-Content "$T\present.txt"); missing = [string[]](Get-Content "$T\missing.txt") } -Compress)
'@ -Env @{ PCSETUP_NO_MENU = '1' }
        if (-not (Test-Path 'Q:\')) {
            @($r.Result.missing) | Should -Be @('ACTION=SKIP', 'TARGET_DRIVE=Q:')
        }
        @($r.Result.present) | Should -Be @('ACTION=MOVE', "TARGET_DRIVE=$($env:SystemDrive.ToUpperInvariant())")
    }
}

Describe "console-menu.ps1" {
    It "is not interactive with PCSETUP_NO_MENU=1 or with redirected output" {
        $r = Invoke-51 @'
. "$S\console-menu.ps1"
$redirected = Test-InteractiveConsole
$env:PCSETUP_NO_MENU = '1'
'RESULT:' + (ConvertTo-Json @{ redirected = $redirected; nomenu = Test-InteractiveConsole } -Compress)
'@
        $r.Result.redirected | Should -BeFalse
        $r.Result.nomenu | Should -BeFalse
    }

    It "times out to the DEFAULT action, never to the highlight (source contract)" {
        $text = Get-Content -LiteralPath (Join-Path $src 'console-menu.ps1') -Raw
        $text | Should -Match '\$action = \$TimeoutAction'
        $text | Should -Not -Match '(?i)read-host|\bpause\b'
    }
}

Describe "start-log.ps1" {
    It "starts a transcript in PCSETUP_LOG with the header line, and never throws" {
        $r = Invoke-51 @'
$env:PCSETUP_LOG = Join-Path $T 'logs\run.log'
. "$S\start-log.ps1"
Write-Host 'inside the log'
Stop-Transcript | Out-Null
$env:PCSETUP_LOG = 'Q:\no\such\drive\x.log'
$threw = $false; try { . "$S\start-log.ps1" } catch { $threw = $true }
'RESULT:' + (ConvertTo-Json @{ log = (Get-Content -LiteralPath "$T\logs\run.log" -Raw); threw = $threw } -Compress)
'@
        $r.Result.log | Should -Match '>>> .* \| admin (True|False) \| PS 5\.'
        $r.Result.log | Should -Match 'inside the log'
        $r.Result.threw | Should -BeFalse
    }
}

Describe "rufus.ps1" {
    It "finds the newest Rufus, machine-wide first, per-user last" {
        $r = Invoke-51 @'
$env:ProgramFiles = Join-Path $T 'pf'; $env:LOCALAPPDATA = Join-Path $T 'local'
$m = "$env:ProgramFiles\WinGet\Packages\Rufus.Rufus_Microsoft.Winget.Source_x"; $u = "$env:LOCALAPPDATA\Microsoft\WinGet\Packages\Rufus.Rufus_y"
$null = New-Item -ItemType Directory $m, $u -Force
Set-Content "$m\rufus-4.5.exe" x; Set-Content "$m\rufus-4.6.exe" x; (Get-Item "$m\rufus-4.5.exe").LastWriteTime = (Get-Date).AddDays(-5)
Set-Content "$u\rufus-9.exe" x
. "$S\rufus.ps1"
$first = Get-RufusExe
Remove-Item $m -Recurse -Force
'RESULT:' + (ConvertTo-Json @{ first = $first; fallback = Get-RufusExe; none = $null } -Compress)
'@
        $r.Result.first | Should -BeLike '*\pf\WinGet\Packages\*\rufus-4.6.exe'
        $r.Result.fallback | Should -BeLike '*\local\Microsoft\WinGet\Packages\*\rufus-9.exe'
    }
}

Describe "install-claude-yolo.ps1" {
    It "with no claude.exe it fails (exit 1) and writes nothing" {
        $r = Invoke-51 @'
$env:USERPROFILE = Join-Path $T 'profile'
& "$S\install-claude-yolo.ps1"
'RESULT:' + (ConvertTo-Json @{ code = $LASTEXITCODE; wrapper = (Test-Path "$env:USERPROFILE\.local\claude-wrap") } -Compress)
'@
        $r.Result.code | Should -Be 1
        $r.Result.wrapper | Should -BeFalse
    }

    It "the wrapper swaps --yolo and runs the untouched claude.exe" {
        $text = Get-Content -LiteralPath (Join-Path $src 'install-claude-yolo.ps1') -Raw
        $text | Should -Match ([regex]::Escape("set _a=%_a:--yolo=--dangerously-skip-permissions%"))
        $text | Should -Match ([regex]::Escape('"%USERPROFILE%\.local\bin\claude.exe" %_a%'))
        $text | Should -Match 'grep -qs ''PCSetup claude --yolo'''
    }
}

Describe "remove-driver-booster-autostart.ps1" {
    It "never resolves a shortcut through the shell (regression: WScript.Shell can start an MSI repair)" {
        $text = Get-Content -LiteralPath (Join-Path $src 'remove-driver-booster-autostart.ps1') -Raw
        $text | Should -Not -Match '-ComObject WScript\.Shell|\.CreateShortcut\('
    }

    It "finds an IObit target in a .lnk's bytes: ANSI, UTF-16 at an even and at an odd offset" {
        $r = Invoke-51 ((Get-Fn 'remove-driver-booster-autostart.ps1' 'Test-IObitShortcutBytes') + @'

$iobitPattern = '\\IObit\\'
$path = 'C:\Program Files (x86)\IObit\Driver Booster\DriverBooster.exe'
$ansi = [Text.Encoding]::Default.GetBytes("xx$path`0")
$even = [byte[]](0, 0) + [Text.Encoding]::Unicode.GetBytes($path)
$odd = [byte[]](0) + [Text.Encoding]::Unicode.GetBytes($path)
$other = [Text.Encoding]::Unicode.GetBytes('C:\Program Files\Other\app.exe')
'RESULT:' + (ConvertTo-Json @{ ansi = Test-IObitShortcutBytes $ansi; even = Test-IObitShortcutBytes $even; odd = Test-IObitShortcutBytes $odd; other = Test-IObitShortcutBytes $other; empty = Test-IObitShortcutBytes $null } -Compress)
'@)
        $r.Result.ansi | Should -BeTrue
        $r.Result.even | Should -BeTrue
        $r.Result.odd | Should -BeTrue
        $r.Result.other | Should -BeFalse
        $r.Result.empty | Should -BeFalse
    }
}

Describe "repair-discord.ps1" {
    It "only a before-quit in the LAST session counts as the app quitting" {
        $r = Invoke-51 ((Get-Fn 'repair-discord.ps1' 'Test-CurrentSessionQuit', 'Test-SettingTrue') + @'

Set-Content "$T\a.log" -Value @('Discord starting: 1', 'before-quit', 'Discord starting: 2', 'ready')
Set-Content "$T\b.log" -Value @('Discord starting: 1', 'ready', 'Discord starting: 2', 'before-quit')
Set-Content "$T\c.log" -Value @('nothing')
$s = [pscustomobject]@{ USE_PINNED_UPDATE_MANIFEST = $true; SKIP_HOST_UPDATE = $false }
'RESULT:' + (ConvertTo-Json @{ a = Test-CurrentSessionQuit "$T\a.log"; b = Test-CurrentSessionQuit "$T\b.log"; c = Test-CurrentSessionQuit "$T\c.log"
    pin = Test-SettingTrue $s 'USE_PINNED_UPDATE_MANIFEST'; skip = Test-SettingTrue $s 'SKIP_HOST_UPDATE'; absent = Test-SettingTrue $s 'X'; nul = Test-SettingTrue $null 'X' } -Compress)
'@)
        $r.Result.a | Should -BeFalse
        $r.Result.b | Should -BeTrue
        $r.Result.c | Should -BeFalse
        $r.Result.pin | Should -BeTrue
        $r.Result.skip | Should -BeFalse
        $r.Result.absent | Should -BeFalse
        $r.Result.nul | Should -BeFalse
    }

    It "a locked old install folder is a recorded failure, not a crash (regression: Remove-Item threw under 'Stop')" {
        $text = Get-Content -LiteralPath (Join-Path $src 'repair-discord.ps1') -Raw
        $text | Should -Match 'try \{ Remove-Item -LiteralPath \$installDir -Recurse -Force -ErrorAction Stop \}'
        $text | Should -Match 'could not remove the old \$installDir'
    }
}

Describe "stremio-addons.ps1" {
    BeforeAll {
        $script:stremioText = Get-Content -LiteralPath (Join-Path $src 'stremio-addons.ps1') -Raw
        # The script that runs inside Stremio, exactly as the helper builds it, driven by node with a
        # fake page: API (the app's own service), fetch and angular. $Scenario sets the fake up.
        function Invoke-StremioJs([string]$Apply, [string]$Scenario) {
            $gen = Invoke-51 ((Get-Fn 'stremio-addons.ps1' 'New-StremioAddonScript') + @"

[IO.File]::WriteAllText("`$T\addon.js", (New-StremioAddonScript -Urls @('https://a.example/manifest.json', 'https://b.example/manifest.json') -Apply $Apply), (New-Object Text.ASCIIEncoding))
'RESULT:' + (ConvertTo-Json @{ ok = `$true } -Compress)
"@)
            $gen.Result.ok | Should -BeTrue -Because $gen.Out
            $harness = @"
const fs = require('fs');
const state = { descriptors: [{ transportUrl: 'https://a.example/manifest.json' }], pushed: 0, pulled: 0 };
const API = { user: null,
  addons: { save: () => state.descriptors.slice(), load: (l) => { state.descriptors = l; } },
  pullAddonCollection: () => { state.pulled++; return Promise.resolve(); },
  pushAddonCollection: () => { state.pushed++; return Promise.resolve(); } };
global.document = { body: {} };
global.angular = { element: () => ({ injector: () => ({ get: () => API }) }) };
global.fetch = (u) => Promise.resolve({ ok: true, status: 200, json: () => Promise.resolve({ id: 'x', name: 'X', resources: ['stream'] }) });
$Scenario
eval(fs.readFileSync(process.argv[2], 'utf8')).then((json) => {
  console.log('RESULT:' + JSON.stringify({ res: JSON.parse(json), pushed: state.pushed, pulled: state.pulled, urls: state.descriptors.map((d) => d.transportUrl), transport: state.descriptors.map((d) => d.transportName || '') }));
  process.exit(0);
});
"@
            $file = Join-Path $gen.Dir 'harness.js'
            [IO.File]::WriteAllText($file, $harness, (New-Object Text.UTF8Encoding($false)))
            $out = @(& node $file (Join-Path $gen.Dir 'addon.js') 2>&1 | ForEach-Object { "$_" })
            $line = @($out | Where-Object { $_.StartsWith('RESULT:') }) | Select-Object -Last 1
            if (-not $line) { throw "no result from node: $($out -join "`n")" }
            return ($line.Substring(7) | ConvertFrom-Json)
        }
    }

    It "the addon table holds manifest URLs over https and nothing twice" {
        $r = Invoke-51 ((Get-Fn 'stremio-addons.ps1' 'Get-StremioAddonList', 'Get-StremioAddonNames') + @'

$list = @(Get-StremioAddonList)
'RESULT:' + (ConvertTo-Json @{ count = $list.Count; urls = @($list | ForEach-Object { $_.Url }); names = @($list | ForEach-Object { $_.Name })
    label = Get-StremioAddonNames $list @($list[0].Url, 'https://unknown.example/manifest.json') } -Compress)
'@)
        $urls = @($r.Result.urls)
        $r.Result.count | Should -BeGreaterThan 0 -Because $r.Out
        foreach ($u in $urls) { $u | Should -Match '^https://[^/]+/(.+/)?manifest\.json$' }
        @($urls | Select-Object -Unique).Count | Should -Be $urls.Count
        $urls | Should -Contain 'https://torrentio.strem.fun/manifest.json'
        # Gone since 2026-12-12 (the host no longer resolves): a dead row fails every run.
        $urls | Should -Not -Contain 'https://thepiratebay-plus.strem.fun/manifest.json'
        $r.Result.label | Should -Be "$(@($r.Result.names)[0]), https://unknown.example/manifest.json"
    }

    It "a DevTools reply is a value, a script error or a protocol error - never a silent pass" {
        $r = Invoke-51 ((Get-Fn 'stremio-addons.ps1' 'ConvertFrom-CdpReply') + @'

$ok = ConvertFrom-CdpReply '{"id":1,"result":{"result":{"type":"string","value":"{\"ready\":true}"}}}'
$ex = ConvertFrom-CdpReply '{"id":1,"result":{"result":{"type":"object"},"exceptionDetails":{"text":"Uncaught","exception":{"description":"ReferenceError: angular is not defined"}}}}'
$pe = ConvertFrom-CdpReply '{"id":1,"error":{"code":-32000,"message":"Target closed"}}'
$nv = ConvertFrom-CdpReply '{"id":1,"result":{"result":{"type":"undefined"}}}'
$em = ConvertFrom-CdpReply ''
$nj = ConvertFrom-CdpReply 'not json'
'RESULT:' + (ConvertTo-Json @{ ok = $ok.Ok; value = $ok.Value; ex = $ex.Ok; exErr = $ex.Error; pe = $pe.Ok; peErr = $pe.Error; nv = $nv.Ok; em = $em.Ok; nj = $nj.Ok } -Compress)
'@)
        $r.Result.ok | Should -BeTrue -Because $r.Out
        $r.Result.value | Should -Be '{"ready":true}'
        $r.Result.ex | Should -BeFalse
        $r.Result.exErr | Should -Match 'angular is not defined'
        $r.Result.pe | Should -BeFalse
        $r.Result.peErr | Should -Match 'Target closed'
        $r.Result.nv | Should -BeFalse
        $r.Result.em | Should -BeFalse
        $r.Result.nj | Should -BeFalse
    }

    It "with no account it adds only what is missing, through the app's own save, and never pulls" -Skip:(-not (Get-Command node -ErrorAction SilentlyContinue)) {
        $r = Invoke-StremioJs '$true' ''
        @($r.res.missing) | Should -Be @('https://b.example/manifest.json')
        @($r.res.added) | Should -Be @('https://b.example/manifest.json')
        @($r.urls) | Should -Be @('https://a.example/manifest.json', 'https://b.example/manifest.json')
        @($r.transport)[1] | Should -Be 'http'
        $r.pushed | Should -Be 1
        $r.pulled | Should -Be 0
        $r.res.signedIn | Should -BeFalse
    }

    It "report only changes nothing, and nothing missing saves nothing" -Skip:(-not (Get-Command node -ErrorAction SilentlyContinue)) {
        $r = Invoke-StremioJs '$false' ''
        @($r.res.missing) | Should -Be @('https://b.example/manifest.json')
        $r.pushed | Should -Be 0
        @($r.urls).Count | Should -Be 1
        $r = Invoke-StremioJs '$true' "state.descriptors.push({ transportUrl: 'https://b.example/manifest.json' });"
        @($r.res.missing).Count | Should -Be 0
        $r.pushed | Should -Be 0
    }

    It "signed in, the account is read first, and an unreadable account is never overwritten" -Skip:(-not (Get-Command node -ErrorAction SilentlyContinue)) {
        $r = Invoke-StremioJs '$true' "API.user = { _id: '1' };"
        $r.pulled | Should -Be 1
        $r.pushed | Should -Be 1
        $r.res.signedIn | Should -BeTrue
        $r = Invoke-StremioJs '$true' "API.user = { _id: '1' }; API.pullAddonCollection = () => Promise.reject(new Error('offline'));"
        $r.pushed | Should -Be 0
        @($r.urls).Count | Should -Be 1
        @($r.res.errors) -join ' ' | Should -Match 'offline'
    }

    It "an addon that does not answer, or answers with something else, is an error and is not saved" -Skip:(-not (Get-Command node -ErrorAction SilentlyContinue)) {
        $r = Invoke-StremioJs '$true' "global.fetch = () => Promise.resolve({ ok: false, status: 404 });"
        $r.pushed | Should -Be 0
        @($r.res.errors) -join ' ' | Should -Match 'b\.example.*HTTP 404'
        $r = Invoke-StremioJs '$true' "global.fetch = () => Promise.resolve({ ok: true, json: () => Promise.resolve({ hello: 1 }) });"
        $r.pushed | Should -Be 0
        @($r.res.errors) -join ' ' | Should -Match 'not an addon manifest'
    }

    It "checks stremio.exe's signature, verifies from a second start, and cannot hang on a dead connection" {
        $stremioText | Should -Match "O=Smart Code OOD"
        $stremioText | Should -Match 'if \(-not \(Test-StremioSigned \$exe\)\)'
        # Verification is a new process reading the list back, not the answer of the one that wrote it.
        $stremioText | Should -Match '\$check = Invoke-StremioSession -Exe \$exe -Urls \$urls -Apply \$false'
        # Regression (2026-12-12): after "quit" the reply never comes and ReceiveAsync().Result never
        # returned under 5.1, so the helper hung with Stremio already closed.
        $stremioText | Should -Match "send\('quit'\); 'ok'`" -NoReply"
        $stremioText | Should -Not -Match 'ReceiveAsync\([^\r\n]*\)\.Result'
        # Stremio's own log must not reach the caller's pipe (it held the pipe open, and filled the log).
        $stremioText | Should -Match 'RedirectStandardOutput = \$true'
        $stremioText | Should -Match 'BeginOutputReadLine\(\)'
        # Reopened unelevated when it was open before.
        $stremioText | Should -Match 'Start-Process explorer\.exe -ArgumentList'
    }
}

Describe "adguard-driver.ps1" {
    It "reports <Expected> for drivers '<Names>'" -ForEach @(
        @{ Names = 'adgnetworksockdrv'; Expected = 'SockFilter' }
        @{ Names = 'adgnetworkwfpdrv'; Expected = 'WFP' }
        @{ Names = 'adgnetworksockdrv,adgnetworkwfpdrv'; Expected = 'WFP' }
        @{ Names = 'adgnetworktdidrv'; Expected = 'TDI' }
        @{ Names = ''; Expected = 'None' }
        @{ Names = 'THROW'; Expected = 'Unknown' }
    ) {
        $r = Invoke-51 ((Get-Fn 'adguard-driver.ps1' 'Get-AdGuardDriverState', 'Show-AdGuardDriverNote') + @"

function Test-AdGuardInstalled { return `$true }
function Get-AdGuardRunningDriver { if ('$Names' -eq 'THROW') { throw 'no WMI' }; '$Names' -split ',' | Where-Object { `$_ } }
Show-AdGuardDriverNote
'RESULT:' + (ConvertTo-Json @{ state = (Get-AdGuardDriverState) } -Compress)
"@)
        $r.Result.state | Should -Be $Expected -Because $r.Out
        if ($Expected -eq 'SockFilter') { $r.Out | Should -Not -Match 'TO DO BY HAND' } else { $r.Out | Should -Match 'TO DO BY HAND' }
    }

    It "says nothing when AdGuard is not installed, and dot-sourcing does not end the caller" {
        $r = Invoke-51 @'
. "$S\adguard-driver.ps1"
function Test-AdGuardInstalled { return $false }
Show-AdGuardDriverNote
'RESULT:' + (ConvertTo-Json @{ state = (Get-AdGuardDriverState) } -Compress)
'@
        $r.Result.state | Should -Be 'NotInstalled' -Because $r.Out
        $r.Out | Should -Not -Match 'TO DO BY HAND|SockFilter'
    }

    It "script 2 and run-all both show the note" {
        $root = Split-Path -Parent $src
        (Get-Content -LiteralPath (Join-Path $root '2-setup-windows.bat') -Raw) | Should -Match 'echo Show-AdGuardDriverNote'
        (Get-Content -LiteralPath (Join-Path $root 'run-all.bat') -Raw) | Should -Match 'adguard-driver\.ps1" -Report'
    }
}

Describe "init-prereqs.ps1: CPU cap on laptops only" {
    BeforeAll {
        # powercfg and the hardware query are fakes: nothing here touches a real power plan.
        $script:cpuFns = (Get-Fn 'init-prereqs.ps1' 'Test-IsLaptop', 'Get-CpuMaxProcessorState', 'Set-CpuMaxProcessorState') + @'

$script:v = @{ '11111111-1111-1111-1111-111111111111' = @(90, 90); '22222222-2222-2222-2222-222222222222' = @(100, 75) }
$script:stuck = $false
function powercfg {
    if ($args[0] -eq '/list') { foreach ($k in ($script:v.Keys | Sort-Object)) { "Power Scheme GUID: $k  (x)" } }
    elseif ($args[0] -eq '/query') { 'Max: 0x00000064'; 'AC: 0x{0:x8}' -f $script:v[$args[1]][0]; 'DC: 0x{0:x8}' -f $script:v[$args[1]][1] }
    elseif ($script:stuck) { }
    elseif ($args[0] -eq '/setacvalueindex') { $script:v[$args[1]][0] = [int]$args[4] }
    elseif ($args[0] -eq '/setdcvalueindex') { $script:v[$args[1]][1] = [int]$args[4] }
}
$script:type = 1; $script:chassis = 3
function Get-CimInstance {
    param($ClassName, $ErrorAction)
    if ($script:type -eq 'THROW') { throw 'no WMI' }
    if ($ClassName -eq 'Win32_ComputerSystem') { [pscustomobject]@{ PCSystemType = $script:type } } else { [pscustomobject]@{ ChassisTypes = @($script:chassis) } }
}
function Out-Cpu { $ok = Set-CpuMaxProcessorState; 'RESULT:' + (ConvertTo-Json @{ ok = $ok; one = $script:v['11111111-1111-1111-1111-111111111111']; two = $script:v['22222222-2222-2222-2222-222222222222'] } -Compress) }
'@ + "`r`n"
    }

    It "<Case>" -ForEach @(
        @{ Case = 'a laptop gets 90 in every plan'; Setup = '$script:type = 2'; Ok = $true; One = @(90, 90); Two = @(90, 90) }
        @{ Case = 'a laptop known only by its chassis is capped too'; Setup = '$script:chassis = 10'; Ok = $true; One = @(90, 90); Two = @(90, 90) }
        @{ Case = 'a desktop loses the old 90 and keeps any other value'; Setup = ''; Ok = $true; One = @(100, 100); Two = @(100, 75) }
        @{ Case = 'a desktop whose 90 does not go away is a failure'; Setup = '$script:stuck = $true'; Ok = $false; One = @(90, 90); Two = @(100, 75) }
        @{ Case = 'an unreadable PC type is a failure and changes nothing'; Setup = '$script:type = "THROW"'; Ok = $false; One = @(90, 90); Two = @(100, 75) }
    ) {
        $r = Invoke-51 ($cpuFns + $Setup + "`r`nOut-Cpu")
        $r.Result.ok | Should -Be $Ok -Because $r.Out
        @($r.Result.one) | Should -Be $One
        @($r.Result.two) | Should -Be $Two
    }
}

Describe "init-prereqs.ps1" {
    BeforeAll {
        # PATH helpers over an in-memory PATH instead of the registry.
        $script:pathFns = (Get-Fn 'init-prereqs.ps1' 'ConvertTo-PathKey', 'Set-PathEntryAfter', 'Remove-PathEntries') + @'

$script:paths = @{ Machine = @() }
function Get-PathParts { param($Scope) return @($script:paths[$Scope]) }
function Set-PathParts { param($Scope, [string[]]$Parts) $script:paths[$Scope] = @($Parts) }
'@ + "`r`n"
    }

    It "Set-PathEntryAfter puts an entry after the last anchor, once, and is idempotent" {
        $r = Invoke-51 ($pathFns + @'
$script:paths.Machine = @('C:\Windows\system32', 'C:\ProgramData\scoop\shims', 'C:\Windows', 'C:\Tools')
$a = Set-PathEntryAfter -Scope Machine -Entry 'C:\ProgramData\scoop\shims' -After @('C:\Windows\system32', 'C:\Windows\')
$once = @($script:paths.Machine)
$b = Set-PathEntryAfter -Scope Machine -Entry 'C:\ProgramData\scoop\shims' -After @('C:\Windows\system32', 'C:\Windows')
$c = Set-PathEntryAfter -Scope Machine -Entry '%ProgramFiles%\7-Zip'
'RESULT:' + (ConvertTo-Json @{ a = $a; b = $b; c = $c; once = $once; final = @($script:paths.Machine) } -Compress)
'@)
        $r.Result.a | Should -BeTrue
        @($r.Result.once) | Should -Be @('C:\Windows\system32', 'C:\Windows', 'C:\ProgramData\scoop\shims', 'C:\Tools')
        $r.Result.b | Should -BeTrue
        $r.Result.c | Should -BeTrue
        @($r.Result.final)[-1] | Should -Be '%ProgramFiles%\7-Zip'
    }

    It "Remove-PathEntries drops only the matches, compared expanded and case-insensitively" {
        $r = Invoke-51 ($pathFns + @'
$script:paths.Machine = @('C:\Windows', 'C:\Users\Someone\scoop\shims\', '%USERPROFILE%\scoop\shims', 'C:\Keep')
$env:USERPROFILE = 'C:\Users\Me'
$ok = Remove-PathEntries -Scope Machine -Match { param($p) $p -like '*\users\*\scoop\shims' }
'RESULT:' + (ConvertTo-Json @{ ok = $ok; left = @($script:paths.Machine); key = ConvertTo-PathKey ' C:\X\Y\ ' } -Compress)
'@)
        $r.Result.ok | Should -BeTrue
        @($r.Result.left) | Should -Be @('C:\Windows', 'C:\Keep')
        $r.Result.key | Should -Be 'c:\x\y'
    }

    It "Invoke-Native reports the real exit code, -1 for a missing program, and never throws on stderr" {
        $r = Invoke-51 ((Get-Fn 'init-prereqs.ps1' 'Invoke-Native', 'Get-ToolVersion') + @'

$a = Invoke-Native -FilePath 'cmd.exe' -ArgumentList @('/c', 'echo out& echo err 1>&2& exit 3')
cmd /c exit 0
$b = Invoke-Native -FilePath 'no-such-tool-pcsetup.exe'
'RESULT:' + (ConvertTo-Json @{ ac = $a.ExitCode; ao = $a.Output; bc = $b.ExitCode; v = Get-ToolVersion -Exe 'cmd.exe' -ArgumentList @('/c', 'echo tool version 1.2.3') -Pattern 'version'; missing = Get-ToolVersion -Exe 'no-such-tool-pcsetup.exe' } -Compress)
'@)
        $r.Result.ac | Should -Be 3
        $r.Result.ao | Should -Match 'out'
        $r.Result.ao | Should -Match 'err'
        $r.Result.bc | Should -Be -1
        $r.Result.v | Should -Be 'tool version 1.2.3'
        $r.Result.missing | Should -Be ''
    }

    It "picks the newest JDK by version, not by name (regression: jdk-17.0.9 sorted above jdk-17.0.21)" {
        $r = Invoke-51 ((Get-Fn 'init-prereqs.ps1' 'Get-InstalledJdk', 'Get-InstalledPython') + @'

$env:ProgramFiles = Join-Path $T 'pf'
foreach ($d in 'jdk-17.0.9.9-hotspot', 'jdk-17.0.21.102-hotspot', 'jdk-8.0.514.1-hotspot') { $null = New-Item -ItemType Directory "$env:ProgramFiles\Eclipse Adoptium\$d\bin" -Force; Set-Content "$env:ProgramFiles\Eclipse Adoptium\$d\bin\java.exe" x }
foreach ($d in 'Python39', 'Python315') { $null = New-Item -ItemType Directory "$env:ProgramFiles\$d" -Force; Set-Content "$env:ProgramFiles\$d\python.exe" x }
'RESULT:' + (ConvertTo-Json @{ j17 = Get-InstalledJdk '17'; j8 = Get-InstalledJdk '8'; none = Get-InstalledJdk '21'; py = Get-InstalledPython } -Compress)
'@)
        $r.Result.j17 | Should -BeLike '*jdk-17.0.21.102-hotspot\bin\java.exe'
        $r.Result.j8 | Should -BeLike '*jdk-8.0.514.1-hotspot\bin\java.exe'
        $r.Result.none | Should -BeNullOrEmpty
        $r.Result.py | Should -BeLike '*\Python315\python.exe'
    }

    It "recognises a WSL VM blocker by its error names only" {
        $r = Invoke-51 ((Get-Fn 'init-prereqs.ps1' 'Get-WslVmBlocker') + @'

'RESULT:' + (ConvertTo-Json @{
    hcs = [bool](Get-WslVmBlocker "Error: Wsl/Service/RegisterDistro/CreateVm/HCS/HCS_E_HYPERV_NOT_INSTALLED")
    nul = [bool](Get-WslVmBlocker ("0`0x`08`00`03`07`00`01`00`02" -replace "`0", '' ))
    vmp = [bool](Get-WslVmBlocker 'Installing: Virtual Machine Platform')
    empty = [bool](Get-WslVmBlocker '') } -Compress)
'@)
        $r.Result.hcs | Should -BeTrue
        $r.Result.vmp | Should -BeFalse
        $r.Result.empty | Should -BeFalse
    }

    It "Test-ScoopAppFolder needs the 'current' folder, in the account's or the global Scoop" {
        $r = Invoke-51 ((Get-Fn 'init-prereqs.ps1' 'Test-ScoopAppFolder') + @'

$env:SCOOP = "$T\s"; $env:USERPROFILE = "$T\p"; $env:SCOOP_GLOBAL = "$T\g"; $env:ProgramData = "$T\pd"
$null = New-Item -ItemType Directory "$T\s\apps\a\current", "$T\g\apps\b\current", "$T\s\apps\c\1.0" -Force
'RESULT:' + (ConvertTo-Json @{ a = Test-ScoopAppFolder 'a'; b = Test-ScoopAppFolder 'b'; c = Test-ScoopAppFolder 'c' } -Compress)
'@)
        $r.Result.a | Should -BeTrue
        $r.Result.b | Should -BeTrue
        $r.Result.c | Should -BeFalse
    }

    It "Set-DirectoryAcl closes a temp folder to Administrators + SYSTEM (+ readers) and reads it back" -Skip:(-not $IsAdmin) {
        $r = Invoke-51 ((Get-Fn 'init-prereqs.ps1' 'Set-DirectoryAcl') + @'

$d = Join-Path $T 'acl'
$a = Set-DirectoryAcl -Path $d -ReadSids @('S-1-5-32-545')
$again = Set-DirectoryAcl -Path $d -ReadSids @('S-1-5-32-545')
$acl = [IO.Directory]::GetAccessControl($d)
$sids = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | ForEach-Object { $_.IdentityReference.Value } | Sort-Object -Unique)
$acl2 = [IO.Directory]::GetAccessControl($d); $acl2.SetAccessRuleProtection($false, $true); [IO.Directory]::SetAccessControl($d, $acl2)
'RESULT:' + (ConvertTo-Json @{ a = $a; again = $again; protected = $acl.AreAccessRulesProtected; sids = $sids } -Compress)
'@)
        $r.Result.a | Should -BeTrue -Because $r.Out
        $r.Result.again | Should -BeTrue
        $r.Result.protected | Should -BeTrue
        @($r.Result.sids) | Should -Be @('S-1-5-18', 'S-1-5-32-544', 'S-1-5-32-545')
    }

    It "a Scoop error cannot end step 0 (scoop update and bucket add are caught)" {
        $text = Get-Content -LiteralPath (Join-Path $src 'init-prereqs.ps1') -Raw
        $text | Should -Match 'try \{ \$null = & scoop config aria2-enabled false; & scoop update \}'
        $text | Should -Match 'try \{ & scoop bucket add \$bucket \}'
        $text | Should -Match '(?m)^\s+exit 1\s*$'
    }
}

Describe "restore-ffxiv-profiles.ps1" {
    It "reads the repo lists 5.1 refuses: a BOM and trailing commas" {
        $r = Invoke-51 ((Get-Fn 'restore-ffxiv-profiles.ps1' 'ConvertFrom-RepoJson') + @'

$a = ConvertFrom-RepoJson ([string][char]0xFEFF + '[{"InternalName":"A"}]')
$b = ConvertFrom-RepoJson '[{"InternalName":"B","X":[1,2,],},]'
'RESULT:' + (ConvertTo-Json @{ a = @($a)[0].InternalName; b = @($b)[0].InternalName } -Compress)
'@)
        $r.Result.a | Should -Be 'A'
        $r.Result.b | Should -Be 'B'
    }

    It "makes a temp folder private and verifies it" -Skip:(-not $IsAdmin) {
        $r = Invoke-51 ((Get-Fn 'restore-ffxiv-profiles.ps1' 'Get-PrivateFolderProblem', 'Set-PrivateFolder') + @'

$script:PrivateSids = @('S-1-5-18', 'S-1-5-32-544', [Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
$script:OwnerSids = @('S-1-3-4', 'S-1-3-0')
$failures = New-Object System.Collections.ArrayList
$d = Join-Path $T 'minion'; $null = New-Item -ItemType Directory $d
$before = @(Get-PrivateFolderProblem $d).Count
Set-PrivateFolder -Path $d -Name 'MINION'
$after = @(Get-PrivateFolderProblem $d).Count
$acl = [IO.Directory]::GetAccessControl($d); $acl.SetAccessRuleProtection($false, $true); [IO.Directory]::SetAccessControl($d, $acl)
'RESULT:' + (ConvertTo-Json @{ before = $before; after = $after; failures = $failures.Count } -Compress)
'@)
        $r.Result.before | Should -BeGreaterThan 0
        $r.Result.after | Should -Be 0 -Because $r.Out
        $r.Result.failures | Should -Be 0
    }
}

Describe "icon-writer.ps1 and the icon generators" {
    It "writes a valid .ico: DIB entries below 256, PNG at 256, offsets that add up" {
        $r = Invoke-51 @'
. "$S\icon-writer.ps1"
$render = { param($s) $b = New-Object System.Drawing.Bitmap $s, $s; $g = [System.Drawing.Graphics]::FromImage($b); $g.Clear([System.Drawing.Color]::FromArgb(255, 10, 20, 30)); $g.Dispose(); $b }
$dib = ConvertTo-IconDib (& $render 16)
$null = Write-NativeIcon -Path "$T\t.ico" -Render $render -Sizes @(256, 32, 16)
$bytes = [IO.File]::ReadAllBytes("$T\t.ico")
$count = [BitConverter]::ToUInt16($bytes, 4)
$entries = foreach ($i in 0..($count - 1)) { $o = 6 + 16 * $i; @{ w = $bytes[$o]; size = [BitConverter]::ToUInt32($bytes, $o + 8); off = [BitConverter]::ToUInt32($bytes, $o + 12) } }
$png = $bytes[$entries[0].off + 1] -eq 0x50
$dibHeader = [BitConverter]::ToInt32($bytes, $entries[2].off)
'RESULT:' + (ConvertTo-Json @{ type = $dib.GetType().Name; dibLen = $dib.Length; count = $count; png = $png; dibHeader = $dibHeader; total = $bytes.Length; end = $entries[2].off + $entries[2].size } -Compress)
'@
        $r.Result.type | Should -Be 'Byte[]'
        $r.Result.dibLen | Should -Be (40 + 16 * 16 * 4 + 4 * 16)
        $r.Result.count | Should -Be 3
        $r.Result.png | Should -BeTrue
        $r.Result.dibHeader | Should -Be 40
        $r.Result.end | Should -Be $r.Result.total
    }

    It "the generators write into optional\ through icon-writer.ps1 (not run here: they overwrite the shipped icons)" {
        foreach ($f in 'make-compress-video-icon.ps1', 'make-download-video-icon.ps1') {
            $text = Get-Content -LiteralPath (Join-Path $src $f) -Raw
            $text | Should -Match "icon-writer\.ps1"
            $text | Should -Match "Write-NativeIcon -Path \(Join-Path \(Split-Path \`$PSScriptRoot -Parent\) 'optional\\"
        }
    }
}
