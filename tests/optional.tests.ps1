#Requires -Modules Pester
# optional\ and uninstall\: every launcher, every PowerShell file, every generated script, the pure
# helpers they carry, and a regression test for each bug fixed in the 2026-12-02 audit.
#
# Nothing here installs, uninstalls, downloads, restores or compresses anything. The scripts are
# only read, parsed, generated with PCSETUP_GENERATE_ONLY=1 into a test folder, or have single
# functions lifted out of them (by AST) and run against folders under $TestDrive.
#
# PCSETUP_OPTIONAL_TESTS_ROOT points the suite at another copy of the repo (used to prove that the
# regression tests fail on the code before the fixes: git archive HEAD into a folder, point here).

$ErrorActionPreference = 'Stop'

BeforeDiscovery {
    $root = if ($env:PCSETUP_OPTIONAL_TESTS_ROOT) { $env:PCSETUP_OPTIONAL_TESTS_ROOT } else { Join-Path $PSScriptRoot '..' }
    $root = (Resolve-Path -LiteralPath $root).Path
    $script:bats = @(foreach ($dir in 'optional', 'optional\installers', 'uninstall') {
        foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $root $dir) -Filter '*.bat' -File)) {
            @{ Name = "$dir\$($f.Name)"; Path = $f.FullName }
        }
    })
    $script:ps1s = @(foreach ($dir in 'optional', 'optional\installers', 'optional\unlock-pdf', 'uninstall') {
        $d = Join-Path $root $dir
        if (Test-Path -LiteralPath $d) {
            foreach ($f in @(Get-ChildItem -LiteralPath $d -Filter '*.ps1' -File)) { @{ Name = "$dir\$($f.Name)"; Path = $f.FullName } }
        }
    })
    # Every .bat that writes its PowerShell to %TEMP% and has the PCSETUP_GENERATE_ONLY hook.
    $script:generators = @(
        @{ Bat = 'optional\setup-work.bat';                  Out = 'temp-work-setup.ps1' },
        @{ Bat = 'optional\setup-makeplace-ffxiv.bat';       Out = 'temp-makeplace-setup.ps1' },
        @{ Bat = 'optional\move-downloads-folder.bat';       Out = 'temp-move-downloads.ps1' },
        @{ Bat = 'optional\setup-start-menu.bat';            Out = 'temp-start-menu.ps1' },
        @{ Bat = 'uninstall\context-menu-take-ownership.bat'; Out = 'temp-uninstall-takeownership.ps1' },
        @{ Bat = 'uninstall\context-menu-terminal.bat';      Out = 'temp-uninstall-ctxmenu.ps1' },
        @{ Bat = 'uninstall\driver-booster.bat';             Out = 'temp-uninstall-driver-booster.ps1' }
    )
}

BeforeAll {
    $script:root = if ($env:PCSETUP_OPTIONAL_TESTS_ROOT) { $env:PCSETUP_OPTIONAL_TESTS_ROOT } else { Join-Path $PSScriptRoot '..' }
    $script:root = (Resolve-Path -LiteralPath $script:root).Path
    $script:ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

    function Get-RepoText([string]$Rel) { [IO.File]::ReadAllText((Join-Path $script:root $Rel)) }

    # Parse errors of a file under Windows PowerShell 5.1 (what the scripts run under), '' when none.
    function Get-Ps51ParseErrors([string]$Path) {
        $probe = "`$t=`$null;`$e=`$null;[void][System.Management.Automation.Language.Parser]::ParseFile('$($Path -replace "'", "''")',[ref]`$t,[ref]`$e);if(`$e){`$e|ForEach-Object{`$_.ToString()};exit 1}"
        $out = & $script:ps51 -NoProfile -NonInteractive -Command $probe 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) { return "exit $LASTEXITCODE`n$out" }
        return ''
    }

    # Runs a .bat with PCSETUP_GENERATE_ONLY=1 and TEMP pointed at a fresh folder; returns that folder.
    # stdin is NUL, so a script that would prompt cannot block the test.
    function Invoke-Generate([string]$Rel) {
        $tmp = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $tmp
        $saved = @{ TEMP = $env:TEMP; TMP = $env:TMP; G = $env:PCSETUP_GENERATE_ONLY }
        try {
            $env:TEMP = $tmp; $env:TMP = $tmp; $env:PCSETUP_GENERATE_ONLY = '1'
            $bat = Join-Path $script:root $Rel
            $out = & cmd.exe /d /c "`"$bat`" < nul" 2>&1 | Out-String
            $script:lastGenerateExit = $LASTEXITCODE
            $script:lastGenerateOutput = $out
        }
        finally { $env:TEMP = $saved.TEMP; $env:TMP = $saved.TMP; $env:PCSETUP_GENERATE_ONLY = $saved.G }
        return $tmp
    }

    # Defines the named functions of a PowerShell file in the caller's scope, lifted out by AST.
    function Get-FunctionText([string]$Path, [string[]]$Names) {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
        foreach ($n in $Names) {
            $fn = $ast.FindAll({ param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq $n }, $true) | Select-Object -First 1
            if (-not $fn) { throw "function $n not found in $Path" }
            $fn.Extent.Text
        }
    }

    # An installer in optional\installers is one .bat; its PowerShell is the text under the
    # #PCSETUP-POWERSHELL line. Returns that text as a .ps1 in the test drive.
    function Get-InstallerBody([string]$Name) {
        $lines = [IO.File]::ReadAllLines((Join-Path $script:root "optional\installers\$Name.bat"))
        $at = [Array]::IndexOf($lines, '#PCSETUP-POWERSHELL')
        if ($at -lt 0) { throw "$Name.bat has no #PCSETUP-POWERSHELL line" }
        $out = Join-Path $TestDrive "$Name-body.ps1"
        [IO.File]::WriteAllLines($out, [string[]]$lines[($at + 1)..($lines.Length - 1)])
        return $out
    }

    # The elevation block of a launcher: the lines from the top down to its first "exit /b".
    function Get-ElevationBlock([string]$Text) {
        $i = $Text.IndexOf('exit /b')
        if ($i -lt 0) { return '' }
        return $Text.Substring(0, $i)
    }
}

# ------------------------------------------------------------------------------------------------
Describe "optional and uninstall launchers (.bat)" {
    It "<Name> is ASCII with CRLF line endings only" -ForEach $script:bats {
        $b = [IO.File]::ReadAllBytes($Path)
        @($b | Where-Object { $_ -gt 127 }).Count | Should -Be 0 -Because 'CMD reads a .bat in the OEM code page'
        $lone = 0
        for ($i = 0; $i -lt $b.Length; $i++) { if ($b[$i] -eq 10 -and ($i -eq 0 -or $b[$i - 1] -ne 13)) { $lone++ } }
        $lone | Should -Be 0 -Because 'an LF .bat breaks goto/call labels (CLAUDE.md, convention 6)'
    }
    It "<Name> elevates itself to Administrator" -ForEach $script:bats {
        $t = [IO.File]::ReadAllText($Path)
        $t | Should -Match '(net session|IsInRole\(\[Security\.Principal\.WindowsBuiltInRole\]::Administrator\))'
        $t | Should -Match "Start-Process '%~f0'[^\r\n]*-Verb RunAs"
    }
    It "<Name> clears PSModulePath before it starts Windows PowerShell on a file" -ForEach $script:bats {
        $t = [IO.File]::ReadAllText($Path)
        # The first Windows PowerShell started after the elevation block (that one only relaunches).
        $m = [regex]::new('(?im)^(?!\s*(::|rem\b))[^\r\n]*\bpowershell(\.exe)?\s+-').Match($t, (Get-ElevationBlock $t).Length); $i = if ($m.Success) { $m.Index } else { -1 }
        if ($i -lt 0) {
            # Only a delegating launcher may skip it: it must call another .bat that clears it.
            $t | Should -Match '(?m)^\s*call "'
        }
        else {
            $j = $t.IndexOf('set "PSModulePath="')
            $j | Should -BeGreaterOrEqual 0 -Because 'Windows PowerShell must not inherit PowerShell 7''s module path'
            $j | Should -BeLessThan $i
        }
    }
    It "<Name> forwards its arguments when it elevates" -ForEach $script:bats {
        $t = [IO.File]::ReadAllText($Path)
        $elev = Get-ElevationBlock $t
        $body = $t.Substring($elev.Length)
        if ($body -match '%\*|%~1') {
            $elev | Should -Match '-ArgumentList|ELEV_ARGS' -Because 'the elevated copy must run the same command'
            # Start-Process rejects an empty -ArgumentList, so a bare '%*'/'%~1' needs a no-argument branch
            # (a quoted '\"%~1\"' is never empty and needs none).
            if ($elev -match "-ArgumentList '%\*'|-ArgumentList '%~1'") { $elev | Should -Match 'if "%~1"==""' }
        }
    }
    It "<Name> has no '::' comment inside a parenthesised block" -ForEach $script:bats {
        # Inside ( ) a '::' line is a label: two in a row print "The system cannot find the drive
        # specified", and one right before ')' breaks the block. 'rem' is the safe form there.
        $depth = 0; $bad = @(); $n = 0
        foreach ($line in ([IO.File]::ReadAllText($Path) -split "`r`n")) {
            $n++
            $s = $line.Trim()
            if ($s -match '^>>?"%SCRIPT%"') { continue }     # generated PowerShell, not CMD
            if ($depth -gt 0 -and $s.StartsWith('::')) { $bad += "line $n" }
            if ($s.StartsWith(')')) { $depth-- }
            if ($s -match '\($' -and -not $s.StartsWith('::') -and -not $s.StartsWith('rem ')) { $depth++ }
        }
        $bad | Should -BeNullOrEmpty
    }
    It "<Name> only refers to files that exist" -ForEach $script:bats {
        $t = [IO.File]::ReadAllText($Path)
        $dir = Split-Path -Parent $Path
        foreach ($m in [regex]::Matches($t, '%~dp0([^"%\r\n]+\.(?:ps1|bat|bin))"')) {
            Test-Path -LiteralPath (Join-Path $dir $m.Groups[1].Value) | Should -BeTrue -Because "$($m.Value) is referenced"
        }
    }
    It "<Name> never pauses" -ForEach $script:bats {
        # Only setup-start-menu.bat may ask, and only when it was given no action.
        $t = [IO.File]::ReadAllText($Path)
        $t | Should -Not -Match '(?im)^\s*pause\b'
        if ($Name -ne 'optional\setup-start-menu.bat') { $t | Should -Not -Match 'set /p' }
    }
}

Describe "optional PowerShell files" {
    It "<Name> is ASCII or carries a UTF-8 BOM (5.1 reads a BOM-less file as CP1252)" -ForEach $script:ps1s {
        $b = [IO.File]::ReadAllBytes($Path)
        $bom = $b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF
        if (-not $bom) { @($b | Where-Object { $_ -gt 127 }).Count | Should -Be 0 }
    }
    It "<Name> elevates itself and parses under Windows PowerShell 5.1" -ForEach $script:ps1s {
        $t = [IO.File]::ReadAllText($Path)
        $t | Should -Match 'WindowsBuiltInRole\]::Administrator'
        $t | Should -Match '-Verb RunAs'
        Get-Ps51ParseErrors $Path | Should -BeNullOrEmpty
    }
    It "<Name> forwards every parameter it declares when it elevates" -ForEach $script:ps1s {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
        if (-not $ast.ParamBlock) { return }
        $t = [IO.File]::ReadAllText($Path)
        $elev = $t.Substring(0, $t.IndexOf('-Verb RunAs'))
        foreach ($p in $ast.ParamBlock.Parameters) {
            $n = $p.Name.VariablePath.UserPath
            $elev | Should -Match "-$n\b" -Because "-$n must reach the elevated copy"
        }
    }
}

Describe "generated scripts (PCSETUP_GENERATE_ONLY=1)" {
    It "<Bat> writes <Out> without elevating, running or asking, and it parses under 5.1" -ForEach $script:generators {
        $tmp = Invoke-Generate $Bat
        $script:lastGenerateExit | Should -Be 0 -Because $script:lastGenerateOutput
        $gen = Join-Path $tmp $Out
        Test-Path -LiteralPath $gen | Should -BeTrue -Because $script:lastGenerateOutput
        Get-Ps51ParseErrors $gen | Should -BeNullOrEmpty
        # Exactly one file: the hook stops after writing it (nothing else ran into TEMP).
        @(Get-ChildItem -LiteralPath $tmp -File).Count | Should -Be 1
    }
    It "<Bat> keeps the script it generated ASCII" -ForEach $script:generators {
        $tmp = Invoke-Generate $Bat
        @([IO.File]::ReadAllBytes((Join-Path $tmp $Out)) | Where-Object { $_ -gt 127 }).Count | Should -Be 0
    }
}

# ------------------------------------------------------------------------------------------------
Describe "shallow-clone-ffxiv-profiles (it used to empty the profiles folder)" {
    It "deletes nothing and hands the job to restore-ffxiv-profiles.bat for the Profiles repo only" {
        $t = Get-RepoText 'optional\shallow-clone-ffxiv-profiles.bat'
        # The old file ran "rd /s /q" and "del /f /q" on every item in Documents\Juegos\FFXIV\Profiles
        # before cloning, with no backup: a failed clone left the folder empty.
        $t | Should -Not -Match '(?i)\brd\s+/s'
        $t | Should -Not -Match '(?i)\bdel\s+/f'
        $t | Should -Not -Match '(?i)git[^\r\n]*clone'
        $t | Should -Match 'call "%~dp0restore-ffxiv-profiles\.bat" -Only Profiles'
        $t | Should -Match 'exit /b %RC%'
    }
}

Describe "restore-ffxiv-profiles.bat" {
    It "forwards -Only to the elevated copy instead of restoring everything" {
        # Unelevated, "restore-ffxiv-profiles.bat -Only plugins" started an elevated copy with no
        # arguments, which restored all six repos (~20 GB) instead of the plugin repos.
        $t = Get-RepoText 'optional\restore-ffxiv-profiles.bat'
        $elev = Get-ElevationBlock $t
        $elev | Should -Match "-ArgumentList '%\*'"
        $elev | Should -Match 'if "%~1"==""'
        $t | Should -Match 'restore-ffxiv-profiles\.ps1" %\*'
    }
}

Describe "setup-makeplace-ffxiv (an update deleted the user's saved layouts)" {
    BeforeAll {
        $tmp = Invoke-Generate 'optional\setup-makeplace-ffxiv.bat'
        $script:mpGen = Join-Path $tmp 'temp-makeplace-setup.ps1'
        $script:mpText = [IO.File]::ReadAllText($script:mpGen)
    }
    It "carries every user file from the old copy into the new one, and no program file" {
        . ([scriptblock]::Create((Get-FunctionText $script:mpGen 'Copy-MakePlaceUserFiles') -join "`n"))
        $old = Join-Path $TestDrive 'mp\ReMakePlace.old'
        $new = Join-Path $TestDrive 'mp\ReMakePlace'
        foreach ($f in 'Makeplace\MakePlace.exe', 'Makeplace\old.dll', 'Makeplace\Save\my house [v2].json', 'Makeplace\settings.ini', 'version.txt') {
            $p = Join-Path $old $f; $null = New-Item -ItemType Directory -Path (Split-Path $p) -Force; [IO.File]::WriteAllText($p, "old $f")
        }
        foreach ($f in 'Makeplace\MakePlace.exe', 'Makeplace\settings.ini', 'version.txt') {
            $p = Join-Path $new $f; $null = New-Item -ItemType Directory -Path (Split-Path $p) -Force; [IO.File]::WriteAllText($p, "new $f")
        }
        Copy-MakePlaceUserFiles $old $new | Should -Be 0
        [IO.File]::ReadAllText((Join-Path $new 'Makeplace\Save\my house [v2].json')) | Should -Be 'old Makeplace\Save\my house [v2].json'
        Test-Path -LiteralPath (Join-Path $new 'Makeplace\old.dll') | Should -BeFalse -Because 'the release brings its own program files'
        [IO.File]::ReadAllText((Join-Path $new 'Makeplace\settings.ini')) | Should -Be 'new Makeplace\settings.ini' -Because 'a file the release ships is not overwritten'
        [IO.File]::ReadAllText((Join-Path $new 'version.txt')) | Should -Be 'new version.txt'
        # Idempotent: a second pass finds nothing left to carry.
        Copy-MakePlaceUserFiles $old $new | Should -Be 0
    }
    It "reports a file it could not carry, so the old copy is kept" {
        . ([scriptblock]::Create((Get-FunctionText $script:mpGen 'Copy-MakePlaceUserFiles') -join "`n"))
        $old = Join-Path $TestDrive 'mp2\old'
        $null = New-Item -ItemType Directory -Path (Join-Path $old 'Save') -Force
        [IO.File]::WriteAllText((Join-Path $old 'Save\a.json'), 'x')
        # The destination's parent is a FILE, so the copy cannot succeed.
        $new = Join-Path $TestDrive 'mp2\new'
        $null = New-Item -ItemType Directory -Path $new -Force
        [IO.File]::WriteAllText((Join-Path $new 'Save'), 'not a folder')
        Copy-MakePlaceUserFiles $old $new 6>$null | Should -Be 1
    }
    It "never deletes the old copy before its user files are carried over" {
        $lines = $script:mpText -split "`r?`n"
        $removes = @(for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match 'Remove-Item -LiteralPath \$oldDir') { $i } })
        $removes.Count | Should -BeGreaterOrEqual 2
        foreach ($i in $removes) {
            # The carry (and the stop on failure) sits right before every removal of the old copy.
            ($lines[[Math]::Max(0, $i - 3)..($i - 1)] -join "`n") | Should -Match 'Copy-MakePlaceUserFiles \$oldDir \$makeplaceDir'
        }
        $script:mpText | Should -Match 'if \(\$carryFailed -gt 0\) \{ Stop-WithFailure'
    }
    It "puts a leftover .old back when an earlier run left no current copy" {
        $script:mpText | Should -Match "-not \(Test-Path -LiteralPath \`$makeplaceDir\)\)\s*\{ try \{ \[IO\.Directory\]::Move\(\`$oldDir, \`$makeplaceDir\)"
    }
    It "checks 7-Zip instead of installing it, verifies the download and swaps through .new" {
        $script:mpText | Should -Match "Stop-WithFailure `"7-Zip is missing"
        $script:mpText | Should -Match "Get-FileHash -LiteralPath \`$downloadPath -Algorithm SHA256"
        $script:mpText | Should -Match '\[IO\.Directory\]::Move\(\$newDir, \$makeplaceDir\)'
    }
}

Describe "setup-optional-software" {
    BeforeAll { $script:os = Get-RepoText 'optional\setup-optional-software.bat' }
    It "runs the IceDrive installer only when it is signed by Ice Privacy LTD (it runs elevated)" {
        $i = $script:os.IndexOf(':install_icedrive')
        $section = $script:os.Substring($i)
        $sig = $section.IndexOf('Get-AuthenticodeSignature')
        $run = $section.IndexOf('start /wait "" "%ICEDRIVE_INSTALLER%"')
        $sig | Should -BeGreaterThan 0
        $run | Should -BeGreaterThan $sig
        $section | Should -Match "O=Ice Privacy LTD"
    }
    It "never runs a partly downloaded installer" {
        foreach ($v in 'NEXUS_INSTALLER', 'MUDFISH_INSTALLER', 'ICEDRIVE_INSTALLER') {
            $script:os | Should -Match ("curl\.exe [^\r\n]*-o `"%$v%`"[^\r\n]*\r\n(::[^\r\n]*\r\n)?if errorlevel 1 del /f /q `"%$v%`"")
        }
    }
    It "records every item that is not installed and exits 1" {
        $script:os | Should -Match 'if defined FAILURES \(\r\n[^\r\n]*\r\n\s*endlocal & exit /b 1'
        foreach ($item in 'ASUS-DriverHub', 'HYTE-Nexus', 'Mudfish', 'IceDrive') { $script:os | Should -Match "FAILURES=%FAILURES% $item" }
    }
}

Describe "setup-start-menu" {
    BeforeAll {
        $tmp = Invoke-Generate 'optional\setup-start-menu.bat'
        $script:smGen = Join-Path $tmp 'temp-start-menu.ps1'
    }
    It "backs up the Programs shortcuts but never Startup (that would change sign-in autostarts)" {
        . ([scriptblock]::Create((Get-FunctionText $script:smGen 'Get-ProgramShortcuts') -join "`n"))
        $r = Join-Path $TestDrive 'Programs'
        foreach ($f in 'Me.lnk', 'Games\xivboy [1].lnk', 'Startup\autostart.lnk', 'readme.txt') {
            $p = Join-Path $r $f; $null = New-Item -ItemType Directory -Path (Split-Path $p) -Force; [IO.File]::WriteAllText($p, 'x')
        }
        $got = @(Get-ProgramShortcuts -Root $r | ForEach-Object { $_.Rel } | Sort-Object)
        $got | Should -Be @('Games\xivboy [1].lnk', 'Me.lnk')
    }
    It "takes 'backup'/'restore' unattended and forwards it through elevation" {
        $t = Get-RepoText 'optional\setup-start-menu.bat'
        $t | Should -Match 'if /I "%ACTION%"=="backup"\s+goto :have_action'
        $t | Should -Match 'if /I "%ACTION%"=="restore" goto :have_action'
        (Get-ElevationBlock $t) | Should -Match "-ArgumentList '%~1'"
    }
    It "verifies the backup by size and refuses an empty one" {
        $g = [IO.File]::ReadAllText($script:smGen)
        $g | Should -Match 'Backup file is missing or empty'
        $g | Should -Match 'Backup file is empty; refusing to restore'
        $g | Should -Match 'Restored file size does not match the backup'
    }
}

Describe "move-downloads-folder" {
    It "reads the current location, records a robocopy failure and verifies the registry value" {
        $tmp = Invoke-Generate 'optional\move-downloads-folder.bat'
        $g = [IO.File]::ReadAllText((Join-Path $tmp 'temp-move-downloads.ps1'))
        $g | Should -Match '\{374DE290-123F-4565-9164-39C4925E467B\}'
        $g | Should -Match 'if \(\$LASTEXITCODE -ge 8\)'
        $g | Should -Match '\$back = \(Get-ItemProperty'
        $g | Should -Match 'exit 1'
        # Explorer is only restarted once everything held.
        $g.IndexOf('Stop-Process -Name explorer') | Should -BeGreaterThan $g.IndexOf('if ($failures.Count -gt 0)')
    }
}

Describe "uninstall\context-menu-*" {
    It "removes every entry script 7 adds and puts the modern menu back, verifying each" {
        $tmp = Invoke-Generate 'uninstall\context-menu-terminal.bat'
        $g = [IO.File]::ReadAllText((Join-Path $tmp 'temp-uninstall-ctxmenu.ps1'))
        $s7 = Get-RepoText '7-context-menu-terminal-install.bat'
        foreach ($m in [regex]::Matches($s7, "Set-ShellEntry \`$r '(\w+)'")) { $g | Should -Match ([regex]::Escape("'$($m.Groups[1].Value)'")) }
        $g | Should -Match '86ca1aa0-34aa-4e8b-a509-50c905bae2a2'
        $g | Should -Match 'OpenSubKey\(\$subKey\)'
    }
    It "removes every Take Ownership entry script 9 adds, and its script copy" {
        $tmp = Invoke-Generate 'uninstall\context-menu-take-ownership.bat'
        $g = [IO.File]::ReadAllText((Join-Path $tmp 'temp-uninstall-takeownership.ps1'))
        $s9 = Get-RepoText '9-context-menu-take-ownership.bat'
        foreach ($m in [regex]::Matches($s9, "Install-TakeOwnership '([^']+)'")) { $g | Should -Match ([regex]::Escape("'$($m.Groups[1].Value)'")) }
        $g | Should -Match "PCSetup\\take-ownership"
    }
}

# ------------------------------------------------------------------------------------------------
Describe "download-video helpers" {
    BeforeAll {
        $dv = Join-Path $script:root 'optional\download-video.ps1'
        $script:Av1SvtPreset = '5'
        . ([scriptblock]::Create((Get-FunctionText $dv 'Format-Duration', 'Get-SafeName', 'Format-QualityTag', 'Get-Av1EncoderArgs',
                                      'Get-EncodeHeadroom', 'Get-StampFormat', 'Get-Av1TargetPath', 'Get-CancelHint', 'Resolve-VideoLink',
                                      'Get-LoginSources', 'New-PcSetupStamp', 'ConvertFrom-PcSetupStamp') -join "`n"))
        $script:dvText = [IO.File]::ReadAllText($dv)
    }
    It "formats durations as m ss under an hour and h mm ss above" {
        Format-Duration 0    | Should -Be '0m 00s'
        Format-Duration 65   | Should -Be '1m 05s'
        Format-Duration 3600 | Should -Be '1h 00m 00s'
        Format-Duration 20706 | Should -Be '5h 45m 06s'
        Format-Duration 90061 | Should -Be '25h 01m 01s'
    }
    It "builds safe file names: no invalid characters, no newlines, collapsed spaces, capped length" {
        Get-SafeName 'a:b*c?"d<e>f|g/h\i' | Should -Be 'abcdefghi'
        Get-SafeName "line one`r`nline   two  " | Should -Be 'line one line two'
        (Get-SafeName ('x' * 300)).Length | Should -Be 120
        (Get-SafeName ('word ' * 10) -Max 12) | Should -Be 'word word wo'
        Get-SafeName '' | Should -Be ''
    }
    It "tags the quality as height p rounded-fps" {
        Format-QualityTag 1080 59.94 | Should -Be '1080p60'
        Format-QualityTag 720 25 | Should -Be '720p25'
        Format-QualityTag 1440 29.97 | Should -Be '1440p30'
    }
    It "encodes with SVT-AV1 by default and NVENC only on request, both 10-bit" {
        $cpu = Get-Av1EncoderArgs $false 33
        $cpu[1] | Should -Be 'libsvtav1'
        ($cpu -join ' ') | Should -Match '-preset 5 -crf 33 -pix_fmt yuv420p10le'
        $gpu = Get-Av1EncoderArgs $true 36
        $gpu[1] | Should -Be 'av1_nvenc'
        ($gpu -join ' ') | Should -Match '-cq 36'
        ($gpu -join ' ') | Should -Match 'p010le'
    }
    It "needs 80 % of the source free to encode" {
        Get-EncodeHeadroom 1000 | Should -Be 800
        Get-EncodeHeadroom 5GB | Should -Be ([long](5GB * 0.8))
    }
    It "stamps only containers it can stream-copy with a comment" {
        Get-StampFormat 'a.mp4' | Should -Be 'mp4'
        Get-StampFormat 'a.M4V' | Should -Be 'mp4'
        Get-StampFormat 'a.mov' | Should -Be 'mov'
        Get-StampFormat 'a.mkv' | Should -BeNullOrEmpty
        Get-StampFormat 'a.webm' | Should -BeNullOrEmpty
    }
    It "writes an encode of a non-mp4 next to it as .mp4" {
        Get-Av1TargetPath 'Z:\v\clip [1].mp4' | Should -Be 'Z:\v\clip [1].mp4'
        Get-Av1TargetPath 'Z:\v\clip.MKV' | Should -Be 'Z:\v\clip.mp4'
        Get-Av1TargetPath 'Z:\v\clip.mov' | Should -Be 'Z:\v\clip.mp4'
    }
    It "tells the viewer how to cancel, by where the work runs" {
        $Worker = $true;  Get-CancelHint | Should -Match 'Press X'
        $Worker = $false; Get-CancelHint | Should -Match 'Closing this window'
    }
    It "reads a stamp back exactly as it wrote it" {
        $s = New-PcSetupStamp -Kind av1 -Crf 37 -Vmaf 96.04 -Target 95 -Encoder 'SVT-AV1 preset 5 (CPU)' -Date '2026-12-02'
        $s | Should -Be 'PCSetup: AV1 crf 37, VMAF 96.0 at target 95, SVT-AV1 preset 5 (CPU), 2026-12-02'
        $r = ConvertFrom-PcSetupStamp "site text | $s"
        $r.Kind | Should -Be 'av1'; $r.Crf | Should -Be 37; $r.Encoder | Should -Be 'SVT-AV1 preset 5 (CPU)'
        $k = ConvertFrom-PcSetupStamp (New-PcSetupStamp -Kind kept -Target 95 -Reason 'crf 29 = 116% at 93.7' -Date '2026-12-02')
        $k.Kind | Should -Be 'kept'; $k.Reason | Should -Be 'crf 29 = 116% at 93.7'
        ConvertFrom-PcSetupStamp 'just a comment' | Should -BeNullOrEmpty
    }
    It "rejects what is not a link of a supported site, case-insensitively accepts the rest" {
        (Resolve-VideoLink 'HTTPS://WWW.YOUTUBE.COM/watch?v=dQw4w9WgXcQ').Site | Should -Be 'youtube'
        (Resolve-VideoLink 'https://www.youtube.com/shorts/dQw4w9WgXcQ').Id | Should -Be 'dQw4w9WgXcQ'
        Resolve-VideoLink 'not a link at all' | Should -BeNullOrEmpty
        Resolve-VideoLink $null | Should -BeNullOrEmpty
    }
    It "adopts only the newest export that really holds a cookie for the site, then tries Firefox, then none" {
        $dl = Join-Path $TestDrive 'Downloads'; $null = New-Item -ItemType Directory -Path $dl -Force
        $appdata = Join-Path $TestDrive 'AppData'; $null = New-Item -ItemType Directory -Path (Join-Path $appdata 'Mozilla\Firefox\Profiles') -Force
        $good = Join-Path $dl 'x.com_cookies.txt'
        [IO.File]::WriteAllText($good, "# Netscape HTTP Cookie File`n.x.com`tTRUE`t/`tTRUE`t0`tauth_token`tsecret`n")
        (Get-Item $good).LastWriteTime = (Get-Date).AddHours(-2)
        # Newer, matches the filter, but holds no x.com cookie: must not be adopted.
        $wrong = Join-Path $dl 'x.com_cookies (1).txt'
        [IO.File]::WriteAllText($wrong, "# Netscape HTTP Cookie File`n.example.org`tTRUE`t/`tTRUE`t0`tid`t1`n")
        $cookieFile = Join-Path $TestDrive 'PCSetup\x-cookies.txt'
        function Get-DownloadsFolder { $dl }
        function Write-Ok([string]$t) { }
        function Write-Info([string]$t) { }
        $savedAppData = $env:APPDATA
        try {
            $env:APPDATA = $appdata
            $sets = Get-LoginSources -CookieFile $cookieFile -ExportFilters @('*x.com_cookies*.txt') -DomainPattern 'x\.com|twitter\.com'
        }
        finally { $env:APPDATA = $savedAppData }
        [IO.File]::ReadAllText($cookieFile) | Should -Match 'auth_token'
        @($sets | ForEach-Object { $_.Name }) | Should -Be @('cookies file', 'Firefox cookies', 'no cookies')
        $sets[0].Args | Should -Be @('--cookies', $cookieFile)
    }
    It "forwards every launch option through elevation" {
        $elev = $script:dvText.Substring(0, $script:dvText.IndexOf('Start-Process PowerShell -ArgumentList $fwd -Verb RunAs'))
        foreach ($p in 'Url', 'MaxHeight', 'Gpu', 'MinVmaf', 'Recheck', 'CompressFile', 'CompressFolder', 'CompressDownloads', 'Ending', 'NoMessageBox', 'Inline', 'Worker') {
            $elev | Should -Match "-$p\b"
        }
    }
}

Describe "unlock-pdf.ps1" {
    It "writes shortcut paths that hold no account name" {
        $u = Join-Path $script:root 'optional\unlock-pdf.ps1'
        . ([scriptblock]::Create((Get-FunctionText $u 'ConvertTo-PortablePath') -join "`n"))
        $docs = 'Z:\Users\Someone\Documents'
        $useDocsVar = $true
        ConvertTo-PortablePath "$docs\PCSetup\optional\unlock-pdf\dist\unlock-pdf.jar" | Should -Be '%PCSETUP_DOCUMENTS%\PCSetup\optional\unlock-pdf\dist\unlock-pdf.jar'
        ConvertTo-PortablePath '%JAVA_HOME%\bin\javaw.exe' | Should -Be '%JAVA_HOME%\bin\javaw.exe'
        ConvertTo-PortablePath "$env:USERPROFILE\x\y.jar" | Should -Be '%USERPROFILE%\x\y.jar'
        # A Documents path that only starts with the same letters is not inside Documents.
        ConvertTo-PortablePath "$docs-old\a.jar" | Should -Be "$docs-old\a.jar"
        $useDocsVar = $false
        ConvertTo-PortablePath "$docs\a.jar" | Should -Be "$docs\a.jar"
    }
}

Describe "optional installers: detection helpers" {
    It "itch counts as installed only when state.json names a version whose itch.exe exists" {
        $f = Get-InstallerBody 'install-itch'
        . ([scriptblock]::Create((Get-FunctionText $f 'Get-ItchVersion') -join "`n"))
        $installDir = Join-Path $TestDrive 'itch'
        Get-ItchVersion | Should -BeNullOrEmpty
        $null = New-Item -ItemType Directory -Path $installDir -Force
        [IO.File]::WriteAllText((Join-Path $installDir 'state.json'), '{"current":"26.22.0"}')
        Get-ItchVersion | Should -BeNullOrEmpty -Because 'the app folder is missing'
        $null = New-Item -ItemType Directory -Path (Join-Path $installDir 'app-26.22.0') -Force
        [IO.File]::WriteAllText((Join-Path $installDir 'app-26.22.0\itch.exe'), 'x')
        Get-ItchVersion | Should -Be '26.22.0'
        [IO.File]::WriteAllText((Join-Path $installDir 'state.json'), '{ broken')
        Get-ItchVersion | Should -BeNullOrEmpty
    }
    It "League's paths come from Riot's own records, never assumed" {
        $f = Get-InstallerBody 'install-league-of-legends'
        . ([scriptblock]::Create((Get-FunctionText $f 'Get-RiotClientExe', 'Get-LeagueRoot') -join "`n"))
        $riotData = Join-Path $TestDrive 'RiotData'
        $productYaml = Join-Path $riotData 'Metadata\league.yaml'
        Get-RiotClientExe | Should -BeNullOrEmpty
        Get-LeagueRoot | Should -BeNullOrEmpty
        $null = New-Item -ItemType Directory -Path (Split-Path $productYaml) -Force
        $games = (Join-Path $TestDrive 'Riot Games') -replace '\\', '/'
        [IO.File]::WriteAllText($productYaml, "product_install_full_path: `"x`"`nproduct_install_root: `"$games`"`n")
        Get-LeagueRoot | Should -Be (Join-Path (Join-Path $TestDrive 'Riot Games') 'League of Legends')
        $exe = Join-Path $TestDrive 'Riot Games\Riot Client\RiotClientServices.exe'
        $null = New-Item -ItemType Directory -Path (Split-Path $exe) -Force; [IO.File]::WriteAllText($exe, 'x')
        [IO.File]::WriteAllText((Join-Path $riotData 'RiotClientInstalls.json'), (@{ rc_default = ($exe -replace '\\', '/'); rc_live = 'C:/nowhere/x.exe' } | ConvertTo-Json))
        Get-RiotClientExe | Should -Be $exe
    }
}
