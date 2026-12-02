#Requires -Modules Pester

<#
    Tests for "GPU Fixes\" - the manual CPU/GPU limit profiles of the Acer Predator laptop
    (i9-14900HX + RTX 4070 Laptop).

    NOTHING in that folder is executed here. The scripts change power plans (powercfg), lock the
    GPU clock (nvidia-smi -lgc), write the NVIDIA driver's global frame-rate limit (NVAPI), restart
    PredatorSense and run stress tests. So this suite checks structure, parses every script under
    Windows PowerShell 5.1 (what the .bat files start), and runs the pure pieces in isolation:
    functions are pulled out of the file's AST and run against fake powercfg / CIM commands.

    Run:  tests\run-tests.ps1 -Path tests\gpu-fixes.tests.ps1
#>

$ErrorActionPreference = 'Stop'

# Discovery-time data (see the notes at the top of spotify-discord.tests.ps1: -ForEach items
# must be hashtables and carry every path their body needs).
$DiscoveryGpu = Join-Path (Split-Path -Parent $PSScriptRoot) 'GPU Fixes'
$DiscoveryBats = @(Get-ChildItem -LiteralPath $DiscoveryGpu -Filter '*.bat' -File | ForEach-Object {
    @{ Name = $_.Name; Path = $_.FullName; Folder = $DiscoveryGpu }
})
$DiscoveryScripts = @(Get-ChildItem -LiteralPath $DiscoveryGpu -Filter '*.ps1' -File | ForEach-Object {
    @{ Name = $_.Name; Path = $_.FullName }
})

BeforeAll {
    $script:Gpu = Join-Path (Split-Path -Parent $PSScriptRoot) 'GPU Fixes'

    # Text of a function definition, taken from the file's AST (the script itself never runs).
    function Get-FunctionText([string]$File, [string]$Name) {
        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($File, [ref]$tokens, [ref]$errors)
        $fn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Name }, $true) |
            Select-Object -First 1
        if (-not $fn) { return $null }
        return $fn.Extent.Text
    }
    function Get-ScriptAst([string]$File) {
        $tokens = $null; $errors = $null
        return [System.Management.Automation.Language.Parser]::ParseFile($File, [ref]$tokens, [ref]$errors)
    }
    # The value of `$Name = <literal>` at script level, evaluated on its own (a hashtable literal).
    function Get-AssignedLiteral([string]$File, [string]$Name) {
        $ast = Get-ScriptAst $File
        $a = $ast.EndBlock.Statements | Where-Object {
            $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -eq "`$$Name"
        } | Select-Object -First 1
        if (-not $a) { return $null }
        return & ([scriptblock]::Create($a.Right.Extent.Text))
    }

    # Parse every .ps1 of the folder in ONE Windows PowerShell 5.1 process (the .bat files start
    # powershell.exe, not pwsh, and 5.1 reads a BOM-less file as ANSI).
    $ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $probe = Join-Path ([IO.Path]::GetTempPath()) "gpu-fixes-parse-$([guid]::NewGuid().ToString('N')).ps1"
    Set-Content -LiteralPath $probe -Encoding ASCII -Value @'
param([string]$Folder)
foreach ($f in Get-ChildItem -LiteralPath $Folder -Filter *.ps1 -File) {
    $t = $null; $e = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$t, [ref]$e)
    "{0}|{1}|{2}" -f $f.Name, @($e).Count, (@($e | ForEach-Object { $_.Message }) -join ' / ')
}
'@
    $script:Parse51 = @{}
    try {
        $env:PSModulePath_saved = $env:PSModulePath
        $env:PSModulePath = ''
        foreach ($line in @(& $ps51 -NoProfile -ExecutionPolicy Bypass -File $probe -Folder $script:Gpu)) {
            $parts = "$line" -split '\|', 3
            if ($parts.Count -eq 3) { $script:Parse51[$parts[0]] = @{ Count = [int]$parts[1]; Text = $parts[2] } }
        }
    }
    finally {
        $env:PSModulePath = $env:PSModulePath_saved
        Remove-Item Env:PSModulePath_saved -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
    }
}

Describe 'GPU Fixes: folder contents' {
    It 'has the seven numbered launchers and the six scripts' -ForEach @(@{ Bats = $DiscoveryBats.Count; Scripts = $DiscoveryScripts.Count }) {
        $Bats | Should -Be 7
        $Scripts | Should -Be 6
    }

    It 'LEEME.txt lists every numbered launcher' {
        $leeme = Get-Content -LiteralPath (Join-Path $script:Gpu 'LEEME.txt') -Raw
        foreach ($bat in Get-ChildItem -LiteralPath $script:Gpu -Filter '*.bat') {
            $n = ($bat.Name -split ' ')[0]
            $leeme | Should -Match "(?m)^\s+$n - " -Because "$($bat.Name) is a launcher the user double-clicks"
        }
    }
}

Describe 'GPU Fixes launcher <Name>' -ForEach $DiscoveryBats {

    BeforeAll {
        $script:Bytes = [IO.File]::ReadAllBytes($Path)
        $script:Text = [IO.File]::ReadAllText($Path)
    }

    It 'is CRLF only (an LF .bat breaks goto and labels)' {
        $lone = 0
        for ($i = 0; $i -lt $script:Bytes.Length; $i++) {
            if ($script:Bytes[$i] -eq 10 -and ($i -eq 0 -or $script:Bytes[$i - 1] -ne 13)) { $lone++ }
        }
        $lone | Should -Be 0
    }

    It 'auto-elevates to Administrator' {
        $script:Text | Should -Match 'net session >nul 2>&1'
        $script:Text | Should -Match "Start-Process '%~f0' -Verb RunAs"
    }

    It 'clears PSModulePath inside setlocal, before any powershell call' {
        # Started from a PowerShell 7 prompt (WezTerm), powershell.exe would inherit PS7's module
        # path and lose Microsoft.PowerShell.Utility/Management - Start-Process included.
        $setlocal = $script:Text.IndexOf('setlocal')
        $clear = $script:Text.IndexOf('set "PSModulePath="')
        $firstPs = $script:Text.IndexOf('powershell ')
        $setlocal | Should -BeGreaterThan -1
        $clear | Should -BeGreaterThan $setlocal
        $firstPs | Should -BeGreaterThan $clear
    }

    It 'runs a script that exists, with a parameter value the script accepts' {
        $m = [regex]::Match($script:Text, '-File "%~dp0([^"]+\.ps1)"(.*)')
        $m.Success | Should -BeTrue
        $target = Join-Path $Folder $m.Groups[1].Value
        $target | Should -Exist
        $rest = $m.Groups[2].Value.Trim()
        if ($rest -match '-Perfil (\S+)') {
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($target, [ref]$null, [ref]$null)
            $valid = $ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'Perfil' } |
                ForEach-Object { $_.Attributes } | Where-Object { $_.TypeName.Name -eq 'ValidateSet' } |
                ForEach-Object { $_.PositionalArguments.Value }
            $valid | Should -Contain $Matches[1]
        }
    }

    It 'passes the script exit code on' {
        $script:Text | Should -Match 'exit /b %errorlevel%'
    }
}

Describe 'GPU Fixes script <Name>' -ForEach $DiscoveryScripts {

    It 'is ASCII or carries a UTF-8 BOM (5.1 reads BOM-less files as ANSI)' {
        $b = [IO.File]::ReadAllBytes($Path)
        $bom = $b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF
        $nonAscii = @($b | Where-Object { $_ -gt 127 }).Count
        ($bom -or $nonAscii -eq 0) | Should -BeTrue
    }

    It 'parses under Windows PowerShell 5.1' {
        $script:Parse51.ContainsKey($Name) | Should -BeTrue -Because 'the 5.1 parse probe must have reported this file'
        $script:Parse51[$Name].Count | Should -Be 0 -Because $script:Parse51[$Name].Text
    }

    It 'auto-elevates to Administrator' {
        $t = Get-Content -LiteralPath $Path -Raw
        $t | Should -Match 'WindowsBuiltInRole\]::Administrator'
        $t | Should -Match '-Verb RunAs'
    }
}

Describe 'GPU Fixes: Ajustes.ps1 (profiles)' {

    BeforeAll {
        $script:Ajustes = Join-Path $script:Gpu 'Ajustes.ps1'
        $script:English = @(
            'Power Setting GUID: 75b0ae3f-bce0-45a7-8c89-c9611c25e100  (Maximum processor frequency for Processor Power Efficiency Class 1)',
            '  GUID Alias: PROCFREQMAX1',
            '  Minimum Possible Setting: 0x00000000',
            '  Maximum Possible Setting: 0xffffffff',
            '  Possible Settings increment: 0x00000001',
            '  Possible Settings units: MHz',
            'Current AC Power Setting Index: 0x00000fa0',
            'Current DC Power Setting Index: 0x00000bb8'
        )
    }

    It 'every profile sets the driver FPS cap explicitly; only Juego90 keeps one' {
        # Regression: only Juego90 touched the cap, so after Juego90 the 90 FPS limit (stored in
        # the driver, survives a reboot) stayed on through "Fabrica (sin limites)".
        $perfiles = Get-AssignedLiteral $script:Ajustes 'PERFILES'
        $perfiles | Should -Not -BeNullOrEmpty
        foreach ($k in $perfiles.Keys) {
            $perfiles[$k].ContainsKey('FPS') | Should -BeTrue -Because "profile $k must say what the FPS cap is"
        }
        $perfiles.Juego90.FPS | Should -Be 90
        $perfiles.Fabrica.FPS | Should -Be 0
        $perfiles.Fabrica.GPU | Should -Be 0
        $perfiles.Fabrica.CPU_P | Should -Be 0
    }

    It 'every profile in the table is accepted by -Perfil, and the other way round' {
        $perfiles = Get-AssignedLiteral $script:Ajustes 'PERFILES'
        $ast = Get-ScriptAst $script:Ajustes
        $valid = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Attributes } | Where-Object { $_.TypeName.Name -eq 'ValidateSet' } |
            ForEach-Object { $_.PositionalArguments.Value })
        @($valid | Where-Object { $_ -ne 'Estado' } | Sort-Object) | Should -Be @($perfiles.Keys | Sort-Object)
    }

    It 'removes the cap (-Quitar) for a profile without FPS' {
        (Get-Content -LiteralPath $script:Ajustes -Raw) | Should -Match '-Quitar -SinPausa'
    }

    It 'ConvertFrom-PowercfgIndex reads AC and DC from English output' {
        . ([scriptblock]::Create((Get-FunctionText $script:Ajustes 'ConvertFrom-PowercfgIndex')))
        ConvertFrom-PowercfgIndex $script:English 'AC' | Should -Be 4000
        ConvertFrom-PowercfgIndex $script:English 'DC' | Should -Be 3000
    }

    It 'ConvertFrom-PowercfgIndex does not depend on the language of the labels' {
        . ([scriptblock]::Create((Get-FunctionText $script:Ajustes 'ConvertFrom-PowercfgIndex')))
        $spanish = $script:English -replace 'Current AC Power Setting Index', 'Indice de configuracion de corriente alterna actual' `
                                   -replace 'Current DC Power Setting Index', 'Indice de configuracion de corriente continua actual'
        ConvertFrom-PowercfgIndex $spanish 'AC' | Should -Be 4000
        ConvertFrom-PowercfgIndex $spanish 'DC' | Should -Be 3000
    }

    It 'ConvertFrom-PowercfgIndex returns $null instead of throwing on unreadable output' {
        # The old code did [Convert]::ToInt32('', 16) and threw when the query failed.
        . ([scriptblock]::Create((Get-FunctionText $script:Ajustes 'ConvertFrom-PowercfgIndex')))
        ConvertFrom-PowercfgIndex @('Invalid Parameters -- try "/?" for help') 'AC' | Should -BeNullOrEmpty
        ConvertFrom-PowercfgIndex @() 'AC' | Should -BeNullOrEmpty
    }

    It 'Set-CpuLimite writes P-cores to PROCFREQMAX1 and E-cores to PROCFREQMAX, AC and DC, in every plan' {
        . ([scriptblock]::Create((Get-FunctionText $script:Ajustes 'Set-CpuLimite')))
        $script:calls = New-Object System.Collections.Generic.List[string]
        function powercfg {
            $script:calls.Add(($args -join ' '))
            if ($args[0] -eq '/list') {
                'Power Scheme GUID: 381b4222-f694-41f0-9685-ff5bb260df2e  (Balanced) *'
                'Power Scheme GUID: 8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c  (High performance)'
            }
        }
        Set-CpuLimite 4000 3000
        foreach ($g in '381b4222-f694-41f0-9685-ff5bb260df2e', '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c') {
            foreach ($v in 'setacvalueindex', 'setdcvalueindex') {
                $script:calls | Should -Contain "/$v $g SUB_PROCESSOR PROCFREQMAX1 4000"
                $script:calls | Should -Contain "/$v $g SUB_PROCESSOR PROCFREQMAX 3000"
            }
        }
        $script:calls[-1] | Should -Be '/setactive SCHEME_CURRENT'
    }

    It 'Get-CpuLimite reads back both limits for AC and DC' {
        . ([scriptblock]::Create((Get-FunctionText $script:Ajustes 'ConvertFrom-PowercfgIndex')))
        . ([scriptblock]::Create((Get-FunctionText $script:Ajustes 'Get-CpuLimite')))
        $script:English2 = $script:English
        function powercfg {
            if ($args -contains 'PROCFREQMAX1') { $script:English2 }
            else { $script:English2 -replace '0x00000fa0', '0x00000bb8' -replace 'DC Power Setting Index: 0x00000bb8', 'DC Power Setting Index: 0x00000960' }
        }
        $r = Get-CpuLimite
        $r.P_AC | Should -Be 4000
        $r.P_DC | Should -Be 3000
        $r.E_AC | Should -Be 3000
        $r.E_DC | Should -Be 2400
    }

    It 'verifies the CPU limit after setting it and exits non-zero on any failure' {
        $t = Get-Content -LiteralPath $script:Ajustes -Raw
        $t | Should -Match 'Set-CpuLimite \$c\.CPU_P \$c\.CPU_E\s+\$cpu = Get-CpuLimite'
        $ast = Get-ScriptAst $script:Ajustes
        $ast.EndBlock.Statements[-1].Extent.Text | Should -Match '^exit '
    }
}

Describe 'GPU Fixes: Limite_FPS.ps1 (NVIDIA driver frame-rate limit)' {

    BeforeAll { $script:Limite = Join-Path $script:Gpu 'Limite_FPS.ps1' }

    It 'always ends with exit, so a caller can read $LASTEXITCODE' {
        # Without an explicit exit, $LASTEXITCODE after `& Limite_FPS.ps1` is whatever the last
        # native command left (nvidia-smi), and an NVAPI failure looked like success.
        $ast = Get-ScriptAst $script:Limite
        $ast.EndBlock.Statements[-1].Extent.Text | Should -Be 'exit $codigo'
        (Get-Content -LiteralPath $script:Limite -Raw) | Should -Match 'catch \{[^}]*\$codigo = 1'
    }

    It 'checks the value read back against the one requested' {
        (Get-Content -LiteralPath $script:Limite -Raw) | Should -Match '\$v -ne \$Fps'
    }

    It 'forwards -SinPausa to the elevated copy' {
        (Get-Content -LiteralPath $script:Limite -Raw) | Should -Match 'if \(\$SinPausa\) \{ \$a \+= " -SinPausa" \}'
    }

    It 'the NVDRS_SETTING layout constants are self-consistent' {
        # version(4) + name(2048 wchar) -> id at 4100, type at 4104; current value after the
        # 4100-byte predefined union at 4120 -> 8220; struct size 8220 + 4100 = 12320.
        $t = Get-Content -LiteralPath $script:Limite -Raw
        $t | Should -Match 'SZ = 12320'
        $t | Should -Match 'OFF_ID = 4100, OFF_TYPE = 4104, OFF_CUR = 8220'
        (4 + 2048 * 2) | Should -Be 4100
        (4120 + 4100) | Should -Be 8220
        (8220 + 4100) | Should -Be 12320
    }
}

Describe 'GPU Fixes: Probar_Ajustes.ps1 and Barrido_90FPS.ps1 (stress tests)' {

    It '<File> forwards every bound parameter to the elevated copy' -ForEach @(
        @{ File = 'Probar_Ajustes.ps1' }, @{ File = 'Barrido_90FPS.ps1' }
    ) {
        # Regression (Probar_Ajustes): only -Minutos was forwarded, so -SoloGPU / -SoloCPU /
        # -Hilos / -Etiqueta started a different test than the one asked for.
        $ast = Get-ScriptAst (Join-Path $script:Gpu $File)
        $elev = $ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Extent.Text -match '-Verb RunAs' } |
            Select-Object -First 1
        $elev | Should -Not -BeNullOrEmpty
        $elev.Extent.Text | Should -Match '\$PSBoundParameters\.Keys'
    }

    It 'the forwarding builds the right argument string' {
        $ast = Get-ScriptAst (Join-Path $script:Gpu 'Probar_Ajustes.ps1')
        $elev = $ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Extent.Text -match '-Verb RunAs' } |
            Select-Object -First 1
        $assign = $elev.Clauses[0].Item2.Statements | Where-Object { $_.Extent.Text -match '^\$reenvio = ' } | Select-Object -First 1
        # $PSBoundParameters is automatic (every scriptblock gets its own), so the extracted code
        # reads a stand-in instead.
        $fakeBound = @{ Minutos = 5; SoloGPU = [switch]$true; SoloCPU = [switch]$false; Etiqueta = 'GPU 1600 rep' }
        $reenvio = & ([scriptblock]::Create(($assign.Right.Extent.Text -replace '\$PSBoundParameters', '$fakeBound')))
        $s = ($reenvio -join ' ')
        $s | Should -Match '-Minutos "5"'
        $s | Should -Match '(^| )-SoloGPU( |$)'
        $s | Should -Not -Match 'SoloCPU'
        $s | Should -Match '-Etiqueta "GPU 1600 rep"'
    }

    It 'Probar_Ajustes ends with an exit code that follows APROBADA/FALLO' {
        $ast = Get-ScriptAst (Join-Path $script:Gpu 'Probar_Ajustes.ps1')
        $ast.EndBlock.Statements[-1].Extent.Text | Should -Match '^exit \$\(if \(\$ok\)'
    }

    It 'Barrido checks its tools before writing prime.txt' {
        # Regression: with Prime95 missing, "$p95\prime.txt" was "\prime.txt" at the drive root.
        $t = Get-Content -LiteralPath (Join-Path $script:Gpu 'Barrido_90FPS.ps1') -Raw
        $check = $t.IndexOf('Faltan herramientas')
        $write = $t.IndexOf('Set-Content "$p95\prime.txt"')
        $check | Should -BeGreaterThan -1
        $write | Should -BeGreaterThan $check
    }

    It 'Barrido restores the user''s Prime95 local.txt after a run' {
        # Regression: the finally restored local.txt from a backup no line ever made, so it
        # deleted the user's Prime95 local.txt on every sweep.
        $lines = Get-Content -LiteralPath (Join-Path $script:Gpu 'Barrido_90FPS.ps1')
        $backup = $lines | Where-Object { $_ -match 'Copy-Item \$localTxt \$localBak' } | Select-Object -First 1
        $restore = $lines | Where-Object { $_ -match '^\s*if \(Test-Path \$localBak\) \{ Copy-Item \$localBak \$localTxt' } | Select-Object -First 1
        $backup | Should -Not -BeNullOrEmpty
        $restore | Should -Not -BeNullOrEmpty

        $dir = Join-Path $TestDrive 'p95'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $localTxt = Join-Path $dir 'local.txt'; $localBak = Join-Path $dir 'local.txt.bak_barrido'
        Set-Content -LiteralPath $localTxt -Value 'WorkerThreads=4' -Encoding ASCII
        & ([scriptblock]::Create($backup))
        Set-Content -LiteralPath $localTxt -Value 'changed by the torture test' -Encoding ASCII
        & ([scriptblock]::Create($restore))
        (Get-Content -LiteralPath $localTxt) | Should -Be 'WorkerThreads=4'
        $localBak | Should -Not -Exist
    }
}

Describe 'GPU Fixes: fan scripts (Acer WMI sensor)' {

    It '<File> decodes the RPM from bits 8-23 of gmOutput' -ForEach @(
        @{ File = 'Ventiladores.ps1'; Fn = 'Get-Rpm' },
        @{ File = 'Monitor_Ventiladores.ps1'; Fn = 'Get-S' },
        @{ File = 'Probar_Ajustes.ps1'; Fn = 'Get-Rpm' },
        @{ File = 'Barrido_90FPS.ps1'; Fn = 'Get-Rpm' }
    ) {
        . ([scriptblock]::Create((Get-FunctionText (Join-Path $script:Gpu $File) $Fn)))
        $i = 'sensor'; $acer = 'sensor'
        function Invoke-CimMethod { param($InputObject, $MethodName, $Arguments) [pscustomobject]@{ gmOutput = [uint64]$script:fake } }
        $script:fake = 0x14ED00          # 5357 rpm, status byte 0
        & $Fn 0x0201 | Should -Be 5357
        $script:fake = 2870085383        # 0xAB120707: 0x1207 = 4615 rpm; the high byte and status byte are masked
        & $Fn 0x0601 | Should -Be 4615
    }

    It '<File> stops with exit 1 when the Acer sensor is missing' -ForEach @(
        @{ File = 'Ventiladores.ps1' }, @{ File = 'Monitor_Ventiladores.ps1' }
    ) {
        $t = Get-Content -LiteralPath (Join-Path $script:Gpu $File) -Raw
        $t | Should -Match 'AcerGamingFunction -ErrorAction SilentlyContinue'
        $t | Should -Match '(?s)if \(-not \$i\) \{.*?exit 1'
    }

    It 'Ventiladores ends with an exit code that follows the result' {
        $ast = Get-ScriptAst (Join-Path $script:Gpu 'Ventiladores.ps1')
        $ast.EndBlock.Statements[-1].Extent.Text | Should -Match '^exit \$\(if \(\$fijos\)'
    }
}
