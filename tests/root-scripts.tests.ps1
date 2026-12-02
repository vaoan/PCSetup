#Requires -Modules Pester
# Tests for the top-level files: the numbered setup scripts, run-all.bat, update-all.bat,
# remote-call.ps1 and test-local.bat. Nothing here installs, uninstalls or changes the machine:
# the .bat files are only run with PCSETUP_GENERATE_ONLY=1 (they write their PowerShell and stop),
# or as copies in a temp folder next to fake scripts, and every check of a generated file reads it.
# Each child gets its own TEMP, because the generators write to %TEMP%\temp-*.ps1 and another
# suite generating the same file at the same time garbles both copies.
#
# What is already covered by setup.tests.ps1 is not repeated here (the 5.1 parse of scripts 1-4,
# setup-work and makeplace, update-all's winget parser, run-all's timing and choices phase).

$ErrorActionPreference = 'Stop'
$script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$script:WinPS = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

BeforeDiscovery {
    $repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $rootBats = @(Get-ChildItem -LiteralPath $repo -Filter '*.bat' -File | ForEach-Object { @{ Name = $_.Name } })
    # Every .bat that writes a PowerShell file and has the PCSETUP_GENERATE_ONLY hook.
    $generators = @(
        @{ Bat = '1-delete-node-modules.bat'; Out = 'temp-delete-node-modules.ps1' }
        @{ Bat = '2-setup-windows.bat'; Out = 'temp-setup.ps1' }
        @{ Bat = '3-setup-node.bat'; Out = 'temp-node-setup.ps1' }
        @{ Bat = '4-fix-execution-policy.bat'; Out = 'temp-execpolicy.ps1' }
        @{ Bat = '5-move-profile-folders.bat'; Out = 'temp-move-profile.ps1' }
        @{ Bat = '6-setup-games.bat'; Out = 'temp-games-setup.ps1' }
        @{ Bat = '7-context-menu-terminal-install.bat'; Out = 'temp-ctxmenu.ps1' }
        @{ Bat = '8-fix-steam-icons.bat'; Out = 'temp-steam-icons.ps1' }
        @{ Bat = '9-context-menu-take-ownership.bat'; Out = 'temp-takeownership.ps1' }
        @{ Bat = '10-setup-exclusions.bat'; Out = 'temp-exclusions.ps1' }
        @{ Bat = '11-setup-win11debloat.bat'; Out = 'temp-debloat.ps1' }
        @{ Bat = '99-remove-windows-ai.bat'; Out = 'temp-remove-ai.ps1' }
        @{ Bat = 'update-all.bat'; Out = 'temp-update-all.ps1' }
    )
    # The ones setup.tests.ps1 does not parse yet (the hook was added to 6-99 for this file).
    $newlyParsed = @($generators | Where-Object { @('1-delete-node-modules.bat', '2-setup-windows.bat', '3-setup-node.bat', '4-fix-execution-policy.bat', 'update-all.bat') -notcontains $_.Bat })
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:WinPS = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

    # Runs a .bat in cmd.exe with the given environment overrides (value $null = removed) and
    # an optional working directory. Returns @{ ExitCode; Output }. The caller's environment is
    # restored afterwards.
    function Invoke-Bat {
        param([string]$Path, [string[]]$Arguments = @(), [hashtable]$Env = @{}, [string]$WorkingDirectory = $env:SystemRoot)
        $saved = @{}
        foreach ($k in $Env.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k, 'Process'); [Environment]::SetEnvironmentVariable($k, $Env[$k], 'Process') }
        try {
            $argText = ($Arguments | ForEach-Object { '"' + $_ + '"' }) -join ' '
            $psi = New-Object System.Diagnostics.ProcessStartInfo 'cmd.exe', ('/d /c ""' + $Path + '" ' + $argText + '"')
            $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
            $psi.WorkingDirectory = $WorkingDirectory
            $p = [System.Diagnostics.Process]::Start($psi)
            $errTask = $p.StandardError.ReadToEndAsync()
            $out = $p.StandardOutput.ReadToEnd()
            $p.WaitForExit()
            return @{ ExitCode = $p.ExitCode; Output = $out + $errTask.Result }
        }
        finally { foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k], 'Process') } }
    }

    function New-TestDir([string]$Name = 'pcsetup-root-tests') {
        $d = Join-Path ([IO.Path]::GetTempPath()) ("{0}-{1}" -f $Name, [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $d -Force | Out-Null
        return $d
    }

    function Write-Crlf([string]$Path, [string[]]$Lines) {
        [IO.File]::WriteAllText($Path, (($Lines -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
    }

    # Generates every script once, into a private TEMP. Script 5 needs an existing target drive
    # and no menu: the start-of-run answer variables give it the system drive.
    $script:GenDir = New-TestDir 'pcsetup-gen'
    $script:Generated = @{}
    foreach ($g in @(
            @('1-delete-node-modules.bat', 'temp-delete-node-modules.ps1'), @('2-setup-windows.bat', 'temp-setup.ps1'),
            @('3-setup-node.bat', 'temp-node-setup.ps1'), @('4-fix-execution-policy.bat', 'temp-execpolicy.ps1'),
            @('5-move-profile-folders.bat', 'temp-move-profile.ps1'), @('6-setup-games.bat', 'temp-games-setup.ps1'),
            @('7-context-menu-terminal-install.bat', 'temp-ctxmenu.ps1'), @('8-fix-steam-icons.bat', 'temp-steam-icons.ps1'),
            @('9-context-menu-take-ownership.bat', 'temp-takeownership.ps1'), @('10-setup-exclusions.bat', 'temp-exclusions.ps1'),
            @('11-setup-win11debloat.bat', 'temp-debloat.ps1'), @('99-remove-windows-ai.bat', 'temp-remove-ai.ps1'),
            @('update-all.bat', 'temp-update-all.ps1'))) {
        $r = Invoke-Bat -Path (Join-Path $script:RepoRoot $g[0]) -Env @{
            PCSETUP_GENERATE_ONLY = '1'; PCSETUP_CI = $null; TEMP = $script:GenDir; TMP = $script:GenDir
            PCSETUP_PROFILE_ACTION = 'MOVE'; PCSETUP_PROFILE_DRIVE = $env:SystemDrive; PCSETUP_ASK_ONLY = $null
        }
        $out = Join-Path $script:GenDir $g[1]
        $script:Generated[$g[0]] = @{ Path = $out; Exit = $r.ExitCode; Output = $r.Output }
    }

    function Get-GeneratedAst([string]$Bat) {
        $f = $script:Generated[$Bat].Path
        $tokens = $null; $errors = $null
        return [System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$tokens, [ref]$errors)
    }

    function Get-FunctionText([string]$Bat, [string]$Name) {
        $fn = (Get-GeneratedAst $Bat).Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Name }, $true)
        if (-not $fn) { throw "function $Name not found in the script $Bat generates" }
        return $fn.Extent.Text
    }

    # What CMD's echo writes for one ">>"%SCRIPT%" echo <text>" line, simulated: carets outside
    # double quotes escape the next character, carets inside quotes stay, %% is %, %~dp0 is the
    # script's folder. An unescaped & | < > outside quotes would split the line in CMD; it is
    # marked so the comparison fails. Lines that expand another %VAR% return $null (not simulated).
    function ConvertFrom-EchoLine([string]$Text, [string]$Dp0) {
        $t = $Text.Replace('%%', [string][char]1).Replace('%~dp0', $Dp0)
        if ($t -match '%[A-Za-z_][A-Za-z0-9_]*%') { return $null }
        $t = $t.Replace([string][char]1, '%')
        $sb = New-Object System.Text.StringBuilder
        $inQuote = $false
        for ($i = 0; $i -lt $t.Length; $i++) {
            $c = $t[$i]
            if ($c -eq '"') { $inQuote = -not $inQuote; [void]$sb.Append($c); continue }
            if (-not $inQuote -and $c -eq '^' -and $i + 1 -lt $t.Length) { $i++; [void]$sb.Append($t[$i]); continue }
            if (-not $inQuote -and '&|<>'.Contains([string]$c)) { [void]$sb.Append("<<CMD SPLITS HERE: $c>>"); continue }
            [void]$sb.Append($c)
        }
        return $sb.ToString()
    }

    if (-not ('PCSetupTests.Argv' -as [type])) {
        Add-Type -Namespace PCSetupTests -Name Argv -MemberDefinition @'
[DllImport("shell32.dll", SetLastError = true)] static extern System.IntPtr CommandLineToArgvW([MarshalAs(UnmanagedType.LPWStr)] string cmd, out int n);
[DllImport("kernel32.dll")] static extern System.IntPtr LocalFree(System.IntPtr p);
public static string[] Split(string cmd) {
    int n; System.IntPtr p = CommandLineToArgvW("x.exe " + cmd, out n);
    string[] r = new string[n - 1];
    for (int i = 1; i < n; i++) r[i - 1] = System.Runtime.InteropServices.Marshal.PtrToStringUni(System.Runtime.InteropServices.Marshal.ReadIntPtr(p, i * System.IntPtr.Size));
    LocalFree(p); return r;
}
'@
    }

    # Runs a context-menu command the way Explorer would (powershell.exe parses the outer command
    # line itself) with %V replaced, but with Start-Process stubbed to print what it would start:
    # the file and the joined argument string, which 5.1's Start-Process passes on as-is.
    function Invoke-ContextMenuCommand([string]$Command, [string]$Folder) {
        $line = $Command.Replace('%V', $Folder)
        if ($line -notmatch '^powershell -WindowStyle Hidden -Command "(.*)$') { throw "unexpected command shape: $Command" }
        $stub = 'function Start-Process { param($FilePath, [string[]]$ArgumentList, $Verb) [Console]::Out.WriteLine([string]$FilePath + [char]31 + ($ArgumentList -join [char]32)) }; '
        $psi = New-Object System.Diagnostics.ProcessStartInfo $script:WinPS, ('-NoProfile -Command "' + $stub + $Matches[1])
        $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
        $p = [System.Diagnostics.Process]::Start($psi)
        $errTask = $p.StandardError.ReadToEndAsync()
        $o = $p.StandardOutput.ReadToEnd(); $p.WaitForExit()
        $parts = $o.Trim() -split [char]31
        if ($parts.Count -ne 2) { return @{ File = $null; CommandLine = $null; Argv = @(); Error = $errTask.Result } }
        return @{ File = $parts[0]; CommandLine = $parts[1]; Argv = @([PCSetupTests.Argv]::Split($parts[1])); Error = '' }
    }
}

AfterAll {
    if ($script:GenDir -and (Test-Path -LiteralPath $script:GenDir)) { Remove-Item -LiteralPath $script:GenDir -Recurse -Force -ErrorAction SilentlyContinue }
}

# ---------------------------------------------------------------------------------------------
Describe "top-level .bat conventions" {
    It "<Name> is CRLF and ASCII" -ForEach $rootBats {
        $bytes = [IO.File]::ReadAllBytes((Join-Path $script:RepoRoot $Name))
        $loneLf = 0; $nonAscii = 0
        for ($i = 0; $i -lt $bytes.Length; $i++) {
            if ($bytes[$i] -eq 10 -and ($i -eq 0 -or $bytes[$i - 1] -ne 13)) { $loneLf++ }
            if ($bytes[$i] -gt 127) { $nonAscii++ }
        }
        $loneLf | Should -Be 0 -Because 'an LF .bat loses its goto labels (CLAUDE.md convention 6)'
        $nonAscii | Should -Be 0 -Because 'CMD reads the file in the OEM code page'
        $bytes[$bytes.Length - 1] | Should -Be 10 -Because 'the last line must end in CRLF too'
    }

    It "<Name> auto-elevates, and skips that only for CI or the generate-only test hook" -ForEach $rootBats {
        $t = Get-Content -LiteralPath (Join-Path $script:RepoRoot $Name) -Raw
        $t | Should -Match 'IsInRole\(\[Security\.Principal\.WindowsBuiltInRole\]::Administrator\)'
        $t | Should -Match "Start-Process '%~f0'[^`r`n]*-Verb RunAs"
        $t | Should -Match ':after_admin_check'
        foreach ($skip in [regex]::Matches($t, '(?m)^if /I "%(\w+)%"=="1" goto :after_admin_check')) {
            @('PCSETUP_CI', 'PCSETUP_GENERATE_ONLY') | Should -Contain $skip.Groups[1].Value
        }
    }

    It "<Name> clears PSModulePath inside setlocal before any later powershell call" -ForEach $rootBats {
        $lines = Get-Content -LiteralPath (Join-Path $script:RepoRoot $Name)
        $after = [array]::FindIndex([string[]]$lines, [Predicate[string]] { param($l) $l -eq ':after_admin_check' })
        $setlocal = [array]::FindIndex([string[]]$lines, [Predicate[string]] { param($l) $l -match '^\s*setlocal\b' })
        $clear = [array]::FindIndex([string[]]$lines, [Predicate[string]] { param($l) $l -match '^\s*set "PSModulePath="\s*$' })
        $clear | Should -BeGreaterThan -1
        $setlocal | Should -BeGreaterThan -1
        $clear | Should -BeGreaterThan $setlocal
        for ($i = $after + 1; $i -lt $clear; $i++) {
            $lines[$i] | Should -Not -Match '^\s*powershell\b' -Because "line $($i + 1) starts Windows PowerShell before PSModulePath is cleared"
        }
    }

    It "<Name> asks nothing in the batch layer (no pause, set /p or choice)" -ForEach $rootBats {
        $code = @(Get-Content -LiteralPath (Join-Path $script:RepoRoot $Name) | Where-Object { $_ -notmatch '^\s*(::|rem\b|>>?"%SCRIPT%" echo)' })
        @($code | Where-Object { $_ -match '^\s*(@?pause\b|choice\b)|\bset\s+/p\b|timeout\s+/t\b' }) | Should -BeNullOrEmpty
    }

    It "<Name> writes generated lines with the redirection first" -ForEach $rootBats {
        $bad = @(Get-Content -LiteralPath (Join-Path $script:RepoRoot $Name) | Where-Object { $_ -match '^\s*echo\b.*>>?\s*"%SCRIPT%"\s*$' })
        $bad | Should -BeNullOrEmpty -Because 'a line ending in a standalone digit is read as a file handle (CLAUDE.md convention 2)'
    }

    It "a script with EnableDelayedExpansion writes no '!' (CMD eats it): <Name>" -ForEach $rootBats {
        $t = Get-Content -LiteralPath (Join-Path $script:RepoRoot $Name) -Raw
        if ($t -notmatch '(?i)setlocal[^\r\n]*EnableDelayedExpansion') { return }
        @(Get-Content -LiteralPath (Join-Path $script:RepoRoot $Name) | Where-Object { $_ -match '^>>?"%SCRIPT%" echo' -and $_.Contains('!') }) |
            Should -BeNullOrEmpty -Because 'script 5 printed "Done If some apps..." - the ! was eaten'
    }
}

# ---------------------------------------------------------------------------------------------
Describe "generated scripts" {
    It "<Bat> generates its PowerShell file and stops (exit 0)" -ForEach $generators {
        $g = $script:Generated[$Bat]
        $g.Exit | Should -Be 0 -Because $g.Output
        Test-Path -LiteralPath $g.Path | Should -BeTrue -Because $g.Output
    }

    It "<Bat>'s generated file parses under Windows PowerShell 5.1" -ForEach $newlyParsed {
        $f = $script:Generated[$Bat].Path
        $out = & $script:WinPS -NoProfile -Command "`$e = `$null; [void][System.Management.Automation.Language.Parser]::ParseFile('$f', [ref]`$null, [ref]`$e); `$e | ForEach-Object { `$_.Message + ' @ line ' + `$_.Extent.StartLineNumber }; 'ERRORS=' + @(`$e).Count"
        ($out | Select-Object -Last 1) | Should -Be 'ERRORS=0' -Because ($out -join "`n")
    }

    # The whole class of CMD escaping bugs in CLAUDE.md (a split line, a caret stored verbatim, a
    # lost '!') shows up as a generated line that differs from what its echo line says.
    It "<Bat>: every generated line is exactly its echo line once CMD has unescaped it" -ForEach $generators {
        $batPath = Join-Path $script:RepoRoot $Bat
        $echo = @(Get-Content -LiteralPath $batPath | Where-Object { $_ -match '^>>?"%SCRIPT%" echo[ .]' } | ForEach-Object {
                $text = $_ -replace '^>>?"%SCRIPT%" echo', ''
                if ($text -eq '.') { '' } else { $text.Substring(1) }
            })
        $actual = @(Get-Content -LiteralPath $script:Generated[$Bat].Path)
        $actual.Count | Should -Be $echo.Count
        $dp0 = $script:RepoRoot + '\'
        for ($i = 0; $i -lt $echo.Count; $i++) {
            $expected = ConvertFrom-EchoLine $echo[$i] $dp0
            if ($null -eq $expected) { continue }
            $actual[$i].TrimEnd() | Should -BeExactly $expected.TrimEnd() -Because "generated line $($i + 1) of $Bat"
        }
    }

    It "no generated script prompts (Read-Host, ReadKey, pause, PromptForChoice, Out-GridView)" {
        foreach ($bat in $script:Generated.Keys) {
            $ast = Get-GeneratedAst $bat
            $cmds = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })
            @($cmds | Where-Object { @('Read-Host', 'pause', 'Out-GridView', 'Get-Credential') -contains $_ }) | Should -BeNullOrEmpty -Because $bat
            $members = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true) | ForEach-Object { $_.Member.Extent.Text })
            @($members | Where-Object { @('ReadKey', 'PromptForChoice', 'ReadLine') -contains $_ }) | Should -BeNullOrEmpty -Because $bat
        }
    }

    It "every generated setup script records a failure as a non-zero exit" {
        foreach ($bat in $script:Generated.Keys) {
            $exits = @((Get-GeneratedAst $bat).FindAll({ param($n) $n -is [System.Management.Automation.Language.ExitStatementAst] -and $n.Pipeline -and $n.Pipeline.Extent.Text -ne '0' }, $true))
            $exits.Count | Should -BeGreaterThan 0 -Because "$bat must be able to report a failure to run-all"
        }
    }
}

# ---------------------------------------------------------------------------------------------
Describe "2-setup-windows: Test-WingetApp" {
    # Without winget, '& winget list' throws CommandNotFound and leaves $LASTEXITCODE at the last
    # native call, usually 0: every app read as installed, and the retire loop then removed the old
    # Scoop copy of apps whose installed version did not exist.
    It "says not installed when winget is missing, whatever the last exit code was" {
        . ([scriptblock]::Create((Get-FunctionText '2-setup-windows.bat' 'Test-WingetApp')))
        $savedPath = $env:Path
        $empty = New-TestDir 'pcsetup-nowinget'
        try {
            $env:Path = $empty
            Get-Command winget -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
            $global:LASTEXITCODE = 0
            { $script:wingetResult = Test-WingetApp 'Google.Chrome' } | Should -Not -Throw
            $script:wingetResult | Should -BeFalse
        }
        finally { $env:Path = $savedPath; Remove-Item -LiteralPath $empty -Force -ErrorAction SilentlyContinue }
    }

    It "the Scoop retire loop asks Test-WingetApp before removing a Scoop copy" {
        $t = Get-Content -LiteralPath $script:Generated['2-setup-windows.bat'].Path -Raw
        $t | Should -Match 'if \(-not \(Test-WingetApp \$entry\.Id\)\) \{[^\r\n]*continue \}\s+if \(-not \(Remove-ScoopCopy'
    }
}

# ---------------------------------------------------------------------------------------------
Describe "7-context-menu-terminal-install: the registered commands" {
    BeforeAll {
        $ast = Get-GeneratedAst '7-context-menu-terminal-install.bat'
        $gitBash = 'C:\Program Files\Git\git-bash.exe'
        $wezTerm = 'C:\Program Files\WezTerm\wezterm-gui.exe'
        $script:MenuCommands = @{}
        foreach ($name in 'cmdCommand', 'psCommand', 'gitCommand', 'wezCommand') {
            $a = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq ('$' + $name) }, $true)
            if (-not $a) { throw "`$$name not found" }
            $script:MenuCommands[$name] = [string](& ([scriptblock]::Create($a.Right.Extent.Text)))
        }
    }

    # Start-Process joins -ArgumentList with plain spaces, so '--cwd','%V' reached WezTerm as
    # "--cwd C:\a b": a folder with a space opened WezTerm in the wrong place.
    It "WezTerm gets the folder as ONE argument, spaces included" {
        $r = Invoke-ContextMenuCommand $script:MenuCommands['wezCommand'] 'C:\Program Files\My Folder'
        $r.File | Should -Be 'C:\Program Files\WezTerm\wezterm-gui.exe' -Because $r.Error
        $r.Argv | Should -Be @('start', '--no-auto-connect', '--cwd', 'C:\Program Files\My Folder')
    }

    It "WezTerm gets a drive root intact (its backslash does not escape the closing quote)" {
        $r = Invoke-ContextMenuCommand $script:MenuCommands['wezCommand'] 'D:\'
        $r.Argv | Should -Be @('start', '--no-auto-connect', '--cwd', 'D:\') -Because $r.Error
    }

    It "the cmd, PowerShell and Git Bash entries keep a folder with spaces together" {
        $folder = 'C:\Program Files\My Folder'
        $cmd = Invoke-ContextMenuCommand $script:MenuCommands['cmdCommand'] $folder
        $cmd.File | Should -Be 'cmd' -Because $cmd.Error
        $cmd.CommandLine | Should -Match ('^/k cd /d "' + [regex]::Escape($folder))
        $ps = Invoke-ContextMenuCommand $script:MenuCommands['psCommand'] $folder
        ($ps.Argv -join ' ') | Should -Be "-NoExit -Command cd '$folder'" -Because $ps.Error
        $git = Invoke-ContextMenuCommand $script:MenuCommands['gitCommand'] $folder
        $git.File | Should -Be 'C:\Program Files\Git\git-bash.exe' -Because $git.Error
        $git.Argv | Should -Be @("--cd=$folder")
    }
}

# ---------------------------------------------------------------------------------------------
Describe "8-fix-steam-icons" {
    # Get-Content -Path treats [ ] as wildcards: a shortcut named "Game [Beta].url" could not be
    # read (5.1 even rejects -Raw then), so its icon was never checked.
    It "reads every desktop shortcut by literal path" {
        $gets = @((Get-GeneratedAst '8-fix-steam-icons.bat').FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Get-Content' }, $true))
        $gets.Count | Should -BeGreaterThan 0
        foreach ($g in $gets) { $g.Extent.Text | Should -Match '-LiteralPath' }
    }
}

# ---------------------------------------------------------------------------------------------
Describe "0-init-prereqs and 0.1-ownerships (thin launchers)" {
    BeforeEach {
        $script:dir = New-TestDir 'pcsetup-launcher'
        New-Item -ItemType Directory -Path (Join-Path $script:dir 'sources') | Out-Null
    }
    AfterEach { Remove-Item -LiteralPath $script:dir -Recurse -Force -ErrorAction SilentlyContinue }

    It "step 0 passes sources\init-prereqs.ps1's exit code on" {
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot '0-init-prereqs.bat') -Destination $script:dir
        Set-Content -LiteralPath (Join-Path $script:dir 'sources\init-prereqs.ps1') -Value 'exit 5' -Encoding ASCII
        $r = Invoke-Bat -Path (Join-Path $script:dir '0-init-prereqs.bat') -Env @{ PCSETUP_CI = '1' }
        $r.ExitCode | Should -Be 5 -Because $r.Output
    }

    It "step 0 fails when sources\init-prereqs.ps1 is missing" {
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot '0-init-prereqs.bat') -Destination $script:dir
        $r = Invoke-Bat -Path (Join-Path $script:dir '0-init-prereqs.bat') -Env @{ PCSETUP_CI = '1' }
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'Missing prerequisite script'
    }

    It "step 0.1 runs the menu normally, only the question in ask mode, and passes the exit code on" {
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot '0.1-ownerships.bat') -Destination $script:dir
        $trace = Join-Path $script:dir 'trace.txt'
        Set-Content -LiteralPath (Join-Path $script:dir 'sources\ownership-drives.ps1') -Encoding ASCII -Value @(
            'param([string]$Mode, [string]$ResultFile)'
            "Add-Content -LiteralPath '$trace' -Value (`$Mode + '|' + `$ResultFile)"
            'exit 3')
        $choices = Join-Path $script:dir 'choices.txt'
        $r = Invoke-Bat -Path (Join-Path $script:dir '0.1-ownerships.bat') -Env @{ PCSETUP_CI = '1'; PCSETUP_ASK_ONLY = $null }
        $r.ExitCode | Should -Be 3
        $r = Invoke-Bat -Path (Join-Path $script:dir '0.1-ownerships.bat') -Env @{ PCSETUP_CI = '1'; PCSETUP_ASK_ONLY = '1'; PCSETUP_CHOICES = $choices }
        $r.ExitCode | Should -Be 3
        @(Get-Content -LiteralPath $trace) | Should -Be @('Menu|', "Ask|$choices")
    }
}

# ---------------------------------------------------------------------------------------------
Describe "run-all" {
    # The folder lists used to be pasted into the PowerShell command as '%ROOT%': an apostrophe in
    # the path (remote-call's workspace is under %TEMP%, so a user named O'Brien) ended the string,
    # nothing was enumerated and the run stopped with "Could not enumerate the setup scripts".
    It "runs the numbered scripts from a folder whose path has an apostrophe" {
        $dir = New-TestDir "pcsetup-o'brien"
        try {
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'run-all.bat') -Destination $dir
            $trace = Join-Path $dir 'trace.txt'
            Write-Crlf (Join-Path $dir '0-first.bat') @('@echo off', ">>`"$trace`" echo run 0-first", 'exit /b 0')
            Write-Crlf (Join-Path $dir '1-asks.bat') @('@echo off', ':: pcsetup-asks-first',
                'if "%PCSETUP_ASK_ONLY%"=="1" (', "    >>`"$trace`" echo ask 1-asks", '    exit /b 0', ')',
                ">>`"$trace`" echo run 1-asks", 'exit /b 0')
            $r = Invoke-Bat -Path (Join-Path $dir 'run-all.bat') -Env @{
                PCSETUP_CI = '1'; PCSETUP_REMOTE_CALL = '1'; PCSETUP_LOG = (Join-Path $dir 'run.log'); TEMP = $dir; TMP = $dir
            }
            $r.ExitCode | Should -Be 0 -Because $r.Output
            @(Get-Content -LiteralPath $trace | ForEach-Object { $_.Trim() }) | Should -Be @('ask 1-asks', 'run 0-first', 'run 1-asks')
        }
        finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It "never runs itself, test-local.bat or an unnumbered .bat, and orders 0, 0.1, 1, 2, 10" {
        $dir = New-TestDir 'pcsetup-order'
        try {
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'run-all.bat') -Destination $dir
            $trace = Join-Path $dir 'trace.txt'
            foreach ($n in '10-x', '2-x', '0.1-x', '0-x', '1-x', 'test-local', 'run-other', 'helper-x') {
                Write-Crlf (Join-Path $dir "$n.bat") @('@echo off', ">>`"$trace`" echo $n", 'exit /b 0')
            }
            $r = Invoke-Bat -Path (Join-Path $dir 'run-all.bat') -Env @{
                PCSETUP_CI = '1'; PCSETUP_REMOTE_CALL = '1'; PCSETUP_LOG = (Join-Path $dir 'run.log'); TEMP = $dir; TMP = $dir
            }
            $r.ExitCode | Should -Be 0 -Because $r.Output
            @(Get-Content -LiteralPath $trace | ForEach-Object { $_.Trim() }) | Should -Be @('0-x', '0.1-x', '1-x', '2-x', '10-x')
        }
        finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It "exits 1 and says how to bootstrap when there is no numbered script" {
        $dir = New-TestDir 'pcsetup-empty'
        try {
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'run-all.bat') -Destination $dir
            $r = Invoke-Bat -Path (Join-Path $dir 'run-all.bat') -Env @{
                PCSETUP_CI = '1'; PCSETUP_REMOTE_CALL = '1'; PCSETUP_LOG = (Join-Path $dir 'run.log'); TEMP = $dir; TMP = $dir
            }
            $r.ExitCode | Should -Be 1
            $r.Output | Should -Match 'irm i\.ffxiv\.be \| iex'
        }
        finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

# ---------------------------------------------------------------------------------------------
Describe "test-local" {
    # An elevated copy starts in C:\Windows\System32 (and a run from any other folder had the same
    # problem): docker build then found no Dockerfile.test and no build context. The branch argument
    # was also dropped by the elevation, so the elevated copy tested main.
    It "builds from the repo folder, with the branch it was given, and passes docker's exit code on" {
        $fake = New-TestDir 'pcsetup-fakedocker'
        try {
            $rec = Join-Path $fake 'docker-call.txt'
            # A real executable: a fake docker.cmd would take over the batch (no "call") and never return.
            $src = Join-Path $fake 'docker.cs'
            Set-Content -LiteralPath $src -Encoding ASCII -Value ('class P { static int Main() { System.IO.File.WriteAllLines(@"' + $rec + '", new[] { "CWD=" + System.IO.Directory.GetCurrentDirectory(), "ARGS=" + System.Environment.CommandLine }); return 7; } }')
            $csc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
            & $csc '/nologo' ('/out:' + (Join-Path $fake 'docker.exe')) $src | Out-Null
            Test-Path -LiteralPath (Join-Path $fake 'docker.exe') | Should -BeTrue
            $r = Invoke-Bat -Path (Join-Path $script:RepoRoot 'test-local.bat') -Arguments @('feature/x') -WorkingDirectory $fake -Env @{
                PCSETUP_CI = '1'; Path = ($fake + ';' + $env:Path)
            }
            $r.ExitCode | Should -Be 7 -Because $r.Output
            $call = Get-Content -LiteralPath $rec
            $call[0] | Should -Be ('CWD=' + $script:RepoRoot)
            $call[1] | Should -Match 'BRANCH=feature/x'
            $call[1] | Should -Match '-f Dockerfile\.test \.'
            $r.Output | Should -Match 'TESTS FAILED - docker build exit code 7'
        }
        finally { Remove-Item -LiteralPath $fake -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It "forwards the branch to the elevated copy" {
        Get-Content -LiteralPath (Join-Path $script:RepoRoot 'test-local.bat') -Raw |
            Should -Match "Start-Process '%~f0' -ArgumentList '%~1' -Verb RunAs"
    }
}

# ---------------------------------------------------------------------------------------------
Describe "remote-call.ps1" {
    BeforeAll {
        $script:rcAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'remote-call.ps1'), [ref]$null, [ref]$null)
        function Get-RcValue([string]$Name) {
            $a = $script:rcAst.Find({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq ('$' + $Name) }, $true)
            return (& ([scriptblock]::Create($a.Right.Extent.Text)))
        }
    }

    # "Anything a numbered script reads at runtime must be on the allowlist": the temp workspace
    # holds only what remote-call materializes, and a missing file reads as a broken download.
    It "materializes every file the numbered scripts and run-all read from their folder" {
        $topExt = @(Get-RcValue 'allowedExtensions')
        $subdirs = Get-RcValue 'allowedSubdirectories'
        $bats = @(Get-ChildItem -LiteralPath $script:RepoRoot -Filter '*.bat' -File | Where-Object { [char]::IsDigit($_.BaseName[0]) -or $_.Name -eq 'run-all.bat' })
        $refs = foreach ($b in $bats) {
            foreach ($m in [regex]::Matches((Get-Content -LiteralPath $b.FullName -Raw), '(?:%~dp0|%ROOT%)([A-Za-z0-9_.\\-]+\.[A-Za-z0-9]+)')) { $m.Groups[1].Value }
        }
        @($refs).Count | Should -BeGreaterThan 5
        foreach ($rel in ($refs | Select-Object -Unique)) {
            $parts = $rel.Split('\')
            $ext = [IO.Path]::GetExtension($rel)
            if ($parts.Count -eq 1) { $topExt | Should -Contain $ext -Because $rel }
            else {
                $parts.Count | Should -Be 2 -Because "$rel is deeper than one folder"
                $subdirs.ContainsKey($parts[0]) | Should -BeTrue -Because $rel
                $subdirs[$parts[0]] | Should -Contain $ext -Because $rel
            }
            Test-Path -LiteralPath (Join-Path $script:RepoRoot $rel) | Should -BeTrue -Because "$rel is referenced"
        }
        # And what sources\ dot-sources from its own folder.
        foreach ($f in Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'sources') -Filter '*.ps1') {
            foreach ($m in [regex]::Matches((Get-Content -LiteralPath $f.FullName -Raw), "PSScriptRoot\s+'([^']+)'")) {
                $subdirs['sources'] | Should -Contain ([IO.Path]::GetExtension($m.Groups[1].Value)) -Because "$($f.Name) loads $($m.Groups[1].Value)"
            }
        }
    }

    It "resolves the archive root from the zip, never from the branch name" {
        $t = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'remote-call.ps1') -Raw
        $t | Should -Not -Match '\$repoRootName\s*=\s*"PCSetup-\$Branch"'
        $t | Should -Match '\$repoRootName = \$zip\.Entries'
        $t | Should -Match 'No files were materialized'
    }

    It "elevates by re-fetching the same branch when run through irm | iex" {
        $t = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'remote-call.ps1') -Raw
        $t | Should -Match 'branch=" \+ \[uri\]::EscapeDataString\(\$Branch\)'
        $t | Should -Match '-EncodedCommand \$enc" -Verb RunAs'
    }

    It "passes run-all.bat's exit code on as a failure" {
        $t = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'remote-call.ps1') -Raw
        $t | Should -Match 'Start-Process -FilePath "cmd\.exe" -ArgumentList "/c `"\$runAllPath`"" [^\r\n]*-Wait -PassThru'
        $t | Should -Match 'if \(\$proc\.ExitCode -ne 0\) \{\s+throw'
    }
}
