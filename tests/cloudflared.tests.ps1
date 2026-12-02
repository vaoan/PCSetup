# Pester 5+ suite for everything under cloudflared\.
#
#   tests\run-tests.ps1 -Path tests\cloudflared.tests.ps1
#
# Offline and read-only: nothing here starts, stops or registers a tunnel, task, service or proxy,
# and nothing calls the Cloudflare API (Invoke-RestMethod is mocked wherever the API helper runs).
# The live contract checks (tunnels, DNS, Access apps) stay in tests\recovery.tests.ps1, as do
# the ASCII-or-BOM and dangling-reference checks; this file does not repeat them.
#
# Layout:
#   1. Every file is valid where it runs: .ps1 parses under Windows PowerShell 5.1 (the host the
#      .bat wrappers and scheduled tasks use - pwsh accepts things 5.1 does not), .js/.mjs pass
#      `node --check`, .sh are LF and pass `bash -n`, .bat are CRLF and follow the repo shape.
#   2. Unit tests of the pure helpers, loaded from the real files (dot-source or AST extraction).
#   3. Regression tests, one per bug fixed in the 2026-12-02 audit. Each asserts the fix in the
#      working copy AND that the same assertion fails on the code before the fix (a pinned
#      pre-fix commit), so a test that can never fail is caught too.

BeforeDiscovery {
    $script:CfDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'cloudflared'
    $script:Ps1Files = @(Get-ChildItem -LiteralPath $script:CfDir -Filter *.ps1 -File | ForEach-Object { @{ Name = $_.Name } })
    # Filtered by extension: -Include is ignored together with -LiteralPath in Windows PowerShell 5.1.
    $script:JsFiles  = @(Get-ChildItem -LiteralPath $script:CfDir -Recurse -File |
        Where-Object { $_.Extension -in '.js', '.mjs' -and $_.FullName -notmatch '\\(node_modules|\.wrangler)\\' } |
        ForEach-Object { @{ Name = $_.FullName.Substring($script:CfDir.Length + 1) } })
    $script:ShFiles  = @(Get-ChildItem -LiteralPath $script:CfDir -Filter *.sh -File | ForEach-Object { @{ Name = $_.Name } })
    $script:BatFiles = @(Get-ChildItem -LiteralPath $script:CfDir -Filter *.bat -File | ForEach-Object { @{ Name = $_.Name } })
    $script:HasNode  = [bool](Get-Command node -ErrorAction SilentlyContinue)
    $script:GitBash  = @("$env:ProgramFiles\Git\bin\bash.exe", "$env:ProgramFiles\Git\usr\bin\bash.exe") | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    $script:HasGit   = [bool](Get-Command git -ErrorAction SilentlyContinue)
}

BeforeAll {
    $script:RepoRoot = Split-Path -Parent $PSScriptRoot
    $script:CfDir    = Join-Path $script:RepoRoot 'cloudflared'
    $script:Ps51     = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $script:GitBash  = @("$env:ProgramFiles\Git\bin\bash.exe", "$env:ProgramFiles\Git\usr\bin\bash.exe") | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1

    # The last commit before the audit fixes. Regression tests read the pre-fix code from here.
    $script:PreFixRev = '1e61736'

    function Get-CfText {
        param([Parameter(Mandatory = $true)][string]$Name)
        return [IO.File]::ReadAllText((Join-Path $script:CfDir $Name))
    }

    function Get-PreFixText {
        param([Parameter(Mandatory = $true)][string]$Name)
        $out = & git -C $script:RepoRoot show "$($script:PreFixRev):cloudflared/$Name" 2>$null
        if ($LASTEXITCODE -ne 0) { return $null }
        return ($out -join "`n")
    }

    # Defines the named functions from a .ps1 in the caller's scope, without running the script.
    function Import-ScriptFunction {
        param(
            [Parameter(Mandatory = $true)][string]$Text,
            [Parameter(Mandatory = $true)][string[]]$Name
        )
        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$errors)
        $defs = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) |
            Where-Object { $Name -contains $_.Name })
        foreach ($n in $Name) {
            if (-not ($defs | Where-Object { $_.Name -eq $n })) { throw "function $n not found" }
        }
        return (($defs | ForEach-Object { $_.Extent.Text }) -join "`n")
    }

    # Parse every cloudflared .ps1 once, in Windows PowerShell 5.1.
    $script:Parse51 = @{}
    if (Test-Path -LiteralPath $script:Ps51) {
        $probe = @'
param($dir)
$r = @{}
Get-ChildItem -LiteralPath $dir -Filter *.ps1 -File | ForEach-Object {
    $t = $null; $e = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$t, [ref]$e)
    $r[$_.Name] = @($e | ForEach-Object { "line $($_.Extent.StartLineNumber): $($_.Message)" }) -join ' | '
}
$r | ConvertTo-Json -Compress
'@
        $probeFile = Join-Path ([IO.Path]::GetTempPath()) ("cf-parse51-" + [guid]::NewGuid().ToString('N') + '.ps1')
        [IO.File]::WriteAllText($probeFile, $probe, (New-Object System.Text.UTF8Encoding($true)))
        try {
            $env:PSModulePathSaved = $env:PSModulePath
            $json = & $script:Ps51 -NoProfile -ExecutionPolicy Bypass -File $probeFile $script:CfDir
            $obj = ($json -join '') | ConvertFrom-Json
            foreach ($p in $obj.PSObject.Properties) { $script:Parse51[$p.Name] = [string]$p.Value }
        } finally {
            Remove-Item -LiteralPath $probeFile -Force -ErrorAction SilentlyContinue
        }
    }
}

# ------------------------------------------------------------------------------------------------
# 1. Every file is valid where it runs
# ------------------------------------------------------------------------------------------------
Describe 'cloudflared: every .ps1 parses under Windows PowerShell 5.1' {
    It '<Name> parses under 5.1' -ForEach $Ps1Files {
        $script:Parse51.ContainsKey($Name) | Should -BeTrue -Because 'the 5.1 parser probe must have seen the file'
        $script:Parse51[$Name] | Should -BeNullOrEmpty
    }
}

Describe 'cloudflared: every .js/.mjs passes node --check' -Skip:(-not $HasNode) {
    It '<Name> passes node --check' -ForEach $JsFiles {
        $out = & node --check (Join-Path $script:CfDir $Name) 2>&1
        $LASTEXITCODE | Should -Be 0 -Because ($out | Out-String)
    }

    It 'chat-proxy.test.mjs passes (node --test)' {
        # Two of its tests need the OS to deliver a 462 KB response that the peer ends with a TCP RST.
        # On 2026-12-02 this PC delivered NOTHING in that case - no response, no ECONNRESET - with
        # plain node and no chat-proxy.js involved, while the same exchange ending in FIN took 14 ms.
        # That is a loopback filter (AdGuard routing node.exe, see CLAUDE.md) and not a defect of
        # chat-proxy.js, so the probe below tells the two apart and the test says which it is.
        $probe = @'
import net from 'node:net'; import http from 'node:http';
const BIG = Buffer.alloc(462 * 1024, 'x');
const srv = net.createServer(s => { s.on('error', () => {}); s.once('data', () => {
  s.write(`HTTP/1.1 200 OK\r\nContent-Length: ${BIG.length}\r\nConnection: close\r\n\r\n`);
  s.write(BIG, () => setTimeout(() => s.resetAndDestroy(), 20)); }); });
srv.listen(0, '127.0.0.1', () => {
  const r = http.request({ host: '127.0.0.1', port: srv.address().port, agent: false }, res => {
    res.on('data', () => {}); res.on('end', () => process.exit(0)); res.on('error', () => process.exit(0)); });
  r.on('error', () => process.exit(0)); r.end();
  setTimeout(() => process.exit(3), 5000); });
'@
        $probeFile = Join-Path ([IO.Path]::GetTempPath()) ("cf-rst-probe-" + [guid]::NewGuid().ToString('N') + '.mjs')
        [IO.File]::WriteAllText($probeFile, $probe)
        try { & node $probeFile 2>&1 | Out-Null; $probeExit = $LASTEXITCODE } finally { Remove-Item -LiteralPath $probeFile -Force -ErrorAction SilentlyContinue }
        if ($probeExit -eq 3) {
            Set-ItResult -Skipped -Because 'loopback drops a 462 KB response ended by RST on this PC (no data, no ECONNRESET) - a filter such as AdGuard routing node.exe, not chat-proxy.js; exclude node.exe in AdGuard > App management'
            return
        }
        Push-Location $script:CfDir
        try { $out = & node --test chat-proxy.test.mjs 2>&1 } finally { Pop-Location }
        $LASTEXITCODE | Should -Be 0 -Because ($out | Select-Object -Last 30 | Out-String)
    }
}

Describe 'cloudflared: every .sh is LF and passes bash -n' {
    It '<Name> has no CR' -ForEach $ShFiles {
        [IO.File]::ReadAllBytes((Join-Path $script:CfDir $Name)) -contains [byte]13 | Should -BeFalse
    }

    It '<Name> passes bash -n (Git Bash, script on stdin)' -ForEach $ShFiles -Skip:(-not $GitBash) {
        # On stdin: a Windows path handed to MSYS bash gets rewritten.
        $out = Get-Content -LiteralPath (Join-Path $script:CfDir $Name) -Raw | & $script:GitBash -n 2>&1
        $LASTEXITCODE | Should -Be 0 -Because ($out | Out-String)
    }
}

Describe 'cloudflared: every .bat follows the repo shape' {
    It '<Name> is CRLF' -ForEach $BatFiles {
        $bytes = [IO.File]::ReadAllBytes((Join-Path $script:CfDir $Name))
        $lf = 0; $crlf = 0
        for ($i = 0; $i -lt $bytes.Length; $i++) {
            if ($bytes[$i] -eq 10) { $lf++; if ($i -gt 0 -and $bytes[$i - 1] -eq 13) { $crlf++ } }
        }
        $crlf | Should -Be $lf
    }

    It '<Name> auto-elevates' -ForEach $BatFiles {
        $t = Get-CfText $Name
        $t | Should -Match 'net session >nul 2>&1'
        $t | Should -Match "Start-Process '%~f0' -Verb RunAs"
    }

    It '<Name> clears PSModulePath inside setlocal before powershell' -ForEach $BatFiles {
        $t = Get-CfText $Name
        $iSet = $t.IndexOf('setlocal'); $iMod = $t.IndexOf('set "PSModulePath="'); $iPs = $t.IndexOf('powershell -NoProfile')
        $iSet | Should -BeGreaterThan -1
        $iMod | Should -BeGreaterThan $iSet
        $iPs  | Should -BeGreaterThan $iMod
    }

    It '<Name> passes the PowerShell exit code back' -ForEach $BatFiles {
        $t = Get-CfText $Name
        $t | Should -Match 'set "RC=%errorlevel%"'
        $t | Should -Match 'exit /b %RC%'
    }

    It '<Name> has no pause' -ForEach $BatFiles {
        Get-CfText $Name | Should -Not -Match '(?im)^\s*pause\b'
    }
}

# ------------------------------------------------------------------------------------------------
# 2. Unit tests of the pure helpers (loaded from the real files)
# ------------------------------------------------------------------------------------------------
Describe 'shared-cloudflare-auth.ps1 helpers' {
    BeforeAll {
        # The file only defines functions, so dot-sourcing it runs nothing.
        . (Join-Path $script:CfDir 'shared-cloudflare-auth.ps1')
        $script:SecretsRoot = Join-Path ([IO.Path]::GetTempPath()) ("cf-secrets-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:SecretsRoot | Out-Null
        [IO.File]::WriteAllText((Join-Path $script:SecretsRoot '.secrets'), (@(
            '# comment',
            'PLAIN=abc',
            '  SPACED = def  ',
            'QUOTED="ghi"',
            "SINGLE='jkl'",
            'PLAINER=nope'
        ) -join "`n"))
    }
    AfterAll { Remove-Item -LiteralPath $script:SecretsRoot -Recurse -Force -ErrorAction SilentlyContinue }

    Context 'Read-RepoSecret' {
        It 'reads KEY=value' { Read-RepoSecret -Key 'PLAIN' -RepoRoot $script:SecretsRoot | Should -Be 'abc' }
        It 'tolerates spaces around the = and the line' { Read-RepoSecret -Key 'SPACED' -RepoRoot $script:SecretsRoot | Should -Be 'def' }
        It 'strips double and single quotes' {
            Read-RepoSecret -Key 'QUOTED' -RepoRoot $script:SecretsRoot | Should -Be 'ghi'
            Read-RepoSecret -Key 'SINGLE' -RepoRoot $script:SecretsRoot | Should -Be 'jkl'
        }
        It 'does not match a key that only starts with the name' { Read-RepoSecret -Key 'PLAIN' -RepoRoot $script:SecretsRoot | Should -Not -Be 'nope' }
        It 'throws for a missing key' { { Read-RepoSecret -Key 'MISSING' -RepoRoot $script:SecretsRoot } | Should -Throw '*not found*' }
    }

    Context 'ConvertTo-FlatList' {
        It 'splits one comma-joined string (what -File delivers after elevation)' {
            ConvertTo-FlatList -Value @('a@x.com,b@y.com') | Should -Be @('a@x.com', 'b@y.com')
        }
        It 'keeps an array, trims, drops blanks and duplicates' {
            ConvertTo-FlatList -Value @(' a ', 'b,,a', '') | Should -Be @('a', 'b')
        }
        It 'returns nothing for nothing' { @(ConvertTo-FlatList -Value @()).Count | Should -Be 0 }
    }

    Context 'Convert-PublicIpToCidr / Test-PublicIpText' {
        It 'IPv4 -> /32' { Convert-PublicIpToCidr -Ip ' 203.0.113.7 ' | Should -Be '203.0.113.7/32' }
        It 'IPv6 -> /128' { Convert-PublicIpToCidr -Ip '2001:db8::1' | Should -Be '2001:db8::1/128' }
        It 'rejects an HTML error page' { { Convert-PublicIpToCidr -Ip '<html>502</html>' } | Should -Throw }
        It 'rejects a bare number that [ipaddress] would accept' { { Convert-PublicIpToCidr -Ip '12345' } | Should -Throw }
        It 'rejects words' { Test-PublicIpText -Ip 'captive portal' | Should -BeFalse }
        It 'accepts a real address' { Test-PublicIpText -Ip '198.51.100.1' | Should -BeTrue }
    }

    Context 'Test-CloudflareApiRetryable' {
        It 'retries an idempotent call on <Code>' -ForEach @(@{ Code = $null }, @{ Code = 429 }, @{ Code = 500 }, @{ Code = 502 }, @{ Code = 503 }) {
            Test-CloudflareApiRetryable -Method 'GET' -StatusCode $Code | Should -BeTrue
            Test-CloudflareApiRetryable -Method 'PUT' -StatusCode $Code | Should -BeTrue
        }
        It 'does not retry a client error (<Code>)' -ForEach @(@{ Code = 400 }, @{ Code = 403 }, @{ Code = 404 }) {
            Test-CloudflareApiRetryable -Method 'GET' -StatusCode $Code | Should -BeFalse
        }
        It 'retries POST only on 429 (a timed-out POST may have been applied)' {
            Test-CloudflareApiRetryable -Method 'POST' -StatusCode 429 | Should -BeTrue
            Test-CloudflareApiRetryable -Method 'POST' -StatusCode $null | Should -BeFalse
            Test-CloudflareApiRetryable -Method 'POST' -StatusCode 503 | Should -BeFalse
        }
    }

    Context 'Invoke-CloudflareApi retries (API mocked, nothing leaves the machine)' {
        BeforeEach {
            Mock Read-RepoSecret { 'test-token' }
            Mock Start-Sleep { }
            Mock Write-Warning { }
            $script:calls = 0
        }

        It 'retries a GET that times out, then returns the result' {
            Mock Invoke-RestMethod {
                $script:calls++
                if ($script:calls -lt 3) { throw (New-Object System.Net.WebException 'The operation has timed out') }
                [pscustomobject]@{ success = $true; result = @{ ok = 1 } }
            }
            (Invoke-CloudflareApi -Method GET -Path '/x').ok | Should -Be 1
            $script:calls | Should -Be 3
        }

        It 'gives up after 4 attempts and says which call failed' {
            Mock Invoke-RestMethod { $script:calls++; throw (New-Object System.Net.WebException 'timeout') }
            { Invoke-CloudflareApi -Method GET -Path '/accounts/x/cfd_tunnel' } | Should -Throw '*GET /accounts/x/cfd_tunnel*'
            $script:calls | Should -Be 4
        }

        It 'does not repeat a POST without an HTTP answer' {
            Mock Invoke-RestMethod { $script:calls++; throw (New-Object System.Net.WebException 'timeout') }
            { Invoke-CloudflareApi -Method POST -Path '/y' -Body @{ a = 1 } } | Should -Throw
            $script:calls | Should -Be 1
        }

        It 'never puts the token in the error' {
            Mock Invoke-RestMethod { throw (New-Object System.Net.WebException 'boom') }
            try { Invoke-CloudflareApi -Method POST -Path '/z' } catch { $_.Exception.Message | Should -Not -Match 'test-token' }
        }

        It 'throws on success=false' {
            Mock Invoke-RestMethod { [pscustomobject]@{ success = $false; errors = @(@{ code = 1000; message = 'bad' }) } }
            { Invoke-CloudflareApi -Method GET -Path '/w' } | Should -Throw '*bad*'
        }
    }

    Context 'Test-AccessAppGated' {
        It 'true only when every policy id is referenced' {
            $app = [pscustomobject]@{ policies = @([pscustomobject]@{ id = 'p1' }, [pscustomobject]@{ id = 'p2' }) }
            Test-AccessAppGated -App $app -PolicyIds @('p1', 'p2') | Should -BeTrue
            Test-AccessAppGated -App $app -PolicyIds @('p1', 'p3') | Should -BeFalse
            Test-AccessAppGated -App $null -PolicyIds @('p1') | Should -BeFalse
            Test-AccessAppGated -App ([pscustomobject]@{ policies = @() }) -PolicyIds @('p1') | Should -BeFalse
        }
    }

    Context 'Merge-AuthorizedKey' {
        BeforeAll {
            $script:k1 = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIone mac'
            $script:k2 = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItwo laptop'
        }
        It 'adds a new key and keeps the others' {
            Merge-AuthorizedKey -Existing @($k1) -Key $k2 | Should -Be @($k1, $k2)
        }
        It 'does not duplicate a key whose comment differs' {
            Merge-AuthorizedKey -Existing @($k1, $k2) -Key 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIone other-comment' | Should -Be @($k1, $k2)
        }
        It 'works on an empty file' { Merge-AuthorizedKey -Existing @() -Key $k1 | Should -Be @($k1) }
        It 'refuses something that is not a key' { { Merge-AuthorizedKey -Existing @() -Key 'garbage' } | Should -Throw }
    }

    Context 'Get-SupervisedTunnelTaskArgument' {
        It 'quotes every path and runs the supervisor' {
            $a = Get-SupervisedTunnelTaskArgument -SupervisorPath 'C:\Users\Jane Doe\.cloudflared\tunnel-supervisor.ps1' `
                -ConfigPath 'C:\Users\Jane Doe\.cloudflared\config.yml' -RunTarget 'ffxivbe-tunnel' `
                -CfLog 'C:\Users\Jane Doe\.cloudflared\ffxivbe-tunnel.log' -LogPath 'C:\Users\Jane Doe\.cloudflared\s.log' -Label 'ffxivbe-tunnel'
            $a | Should -Match '-File "C:\\Users\\Jane Doe\\\.cloudflared\\tunnel-supervisor\.ps1"'
            $a | Should -Match '-ConfigPath "C:\\Users\\Jane Doe\\\.cloudflared\\config\.yml"'
            $a | Should -Match '-RunTarget ffxivbe-tunnel'
        }
        It 'has the same flags, in the same order, as install-tunnel.ps1 and install-ssh-tunnel.ps1' {
            $shape = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \S+ -ConfigPath \S+ -RunTarget \S+ -CfLog \S+ -LogPath \S+ -Label \S+'
            Get-SupervisedTunnelTaskArgument -SupervisorPath 'a' -ConfigPath 'b' -RunTarget 'c' -CfLog 'd' -LogPath 'e' -Label 'f' | Should -Match $shape
            Get-CfText 'install-tunnel.ps1' | Should -Match $shape
            Get-CfText 'install-ssh-tunnel.ps1' | Should -Match $shape
        }
    }
}

Describe 'console-health.ps1 helpers' {
    BeforeAll {
        Invoke-Expression (Import-ScriptFunction -Text (Get-CfText 'console-health.ps1') -Name 'Test-RelayTargetsIp', 'ConvertTo-QuotedArgument')
    }
    It 'matches the exact relay target' {
        Test-RelayTargetsIp -CommandLine 'node tcp-relay.js --listen-port=8080 --target-host=172.20.1.2 --target-port=8080' -WslIp '172.20.1.2' | Should -BeTrue
        Test-RelayTargetsIp -CommandLine 'node ssh-proxy.js --target=172.20.1.2:22' -WslIp '172.20.1.2' | Should -BeTrue
    }
    It 'treats a longer stale IP as a different IP' {
        Test-RelayTargetsIp -CommandLine 'node tcp-relay.js --target-host=172.20.1.25 --target-port=8080' -WslIp '172.20.1.2' | Should -BeFalse
        Test-RelayTargetsIp -CommandLine 'node ssh-proxy.js --target=172.20.1.25:22' -WslIp '172.20.1.2' | Should -BeFalse
    }
    It 'is false with no IP or no command line' {
        Test-RelayTargetsIp -CommandLine '' -WslIp '1.2.3.4' | Should -BeFalse
        Test-RelayTargetsIp -CommandLine 'x' -WslIp '' | Should -BeFalse
    }
    It 'ConvertTo-QuotedArgument quotes only what needs it' {
        ConvertTo-QuotedArgument 'C:\a\b.js' | Should -Be 'C:\a\b.js'
        ConvertTo-QuotedArgument 'C:\Jane Doe\b.js' | Should -Be '"C:\Jane Doe\b.js"'
    }
    It 'old substring check missed the stale relay (the bug this replaces)' {
        $cmd = 'node tcp-relay.js --target-host=172.20.1.25'
        ($cmd -notmatch [regex]::Escape('172.20.1.2')) | Should -BeFalse -Because 'the old check said "already on the current IP"'
    }
}

Describe 'start-console.ps1 helpers' {
    BeforeAll {
        Invoke-Expression (Import-ScriptFunction -Text (Get-CfText 'start-console.ps1') -Name 'ConvertTo-WslPath', 'Resolve-RepoCloudflaredDir')
    }
    It 'ConvertTo-WslPath maps a drive path' {
        ConvertTo-WslPath -Path 'Z:\Users\Someone\Documents\PCSetup\cloudflared' | Should -Be '/mnt/z/Users/Someone/Documents/PCSetup/cloudflared'
    }
    It 'ConvertTo-WslPath refuses a UNC path' { { ConvertTo-WslPath -Path '\\server\share' } | Should -Throw }
    It 'Resolve-RepoCloudflaredDir takes the first folder holding the repo files' {
        Resolve-RepoCloudflaredDir -Candidates @('C:\nope-does-not-exist', $script:CfDir) | Should -Be $script:CfDir
        Resolve-RepoCloudflaredDir -Candidates @('C:\nope-does-not-exist') | Should -BeNullOrEmpty
    }
}

# ------------------------------------------------------------------------------------------------
# 3. Regression tests: each assertion passes on the fix and fails on the pre-fix code
# ------------------------------------------------------------------------------------------------
Describe 'cloudflared regressions (2026-12-02 audit)' {
    BeforeDiscovery {
        $script:Regressions = @(
            @{ Case = 'Invoke-CloudflareApi retries the flaky API'; File = 'shared-cloudflare-auth.ps1'
               Check = { param($t) $t -match 'Test-CloudflareApiRetryable -Method \$Method' -and $t -match '\$maxAttempts = 4' } }
            @{ Case = 'Read-RepoSecret tolerates KEY = value'; File = 'shared-cloudflare-auth.ps1'
               Check = { param($t) $t -match "\^\\s\*' \+ \[regex\]::Escape\(\`$Key\)" } }
            @{ Case = 'public IP probes are validated before use'; File = 'shared-cloudflare-auth.ps1'
               Check = { param($t) $t -match 'IPAddress\]::TryParse' -and $t -match 'Test-PublicIpText -Ip \$_' } }
            @{ Case = 'install-tunnel elevation returns the elevated exit code'; File = 'install-tunnel.ps1'
               Check = { param($t) $t -match '-Wait -PassThru' -and $t -match 'exit \$elevated\.ExitCode' -and $t -notmatch '(?m)^\s*exit \$LASTEXITCODE' } }
            @{ Case = 'install-ssh-tunnel elevation returns the elevated exit code'; File = 'install-ssh-tunnel.ps1'
               Check = { param($t) $t -match '-Wait -PassThru' -and $t -match 'exit \$elevated\.ExitCode' } }
            @{ Case = 'install-tunnel has no dead local Invoke-CloudflareApi'; File = 'install-tunnel.ps1'
               Check = { param($t) $t -notmatch 'function Invoke-CloudflareApi' -and $t -notmatch 'function Read-Secret' } }
            @{ Case = 'install-ssh-tunnel merges the Mac key instead of overwriting every admin key'; File = 'install-ssh-tunnel.ps1'
               Check = { param($t) $t -match 'Merge-AuthorizedKey' -and $t -notmatch 'Set-Content -Path \$adminKeysPath -Value \$MacPublicKey' } }
            @{ Case = 'install-ssh-tunnel grants by SID, not localized names'; File = 'install-ssh-tunnel.ps1'
               Check = { param($t) $t -match '\*S-1-5-32-544:F' -and $t -match '\*S-1-5-18:F' -and $t -notmatch "'Administrators:F'" } }
            @{ Case = 'allowlist-current-ip splits a comma-joined -IpCidr'; File = 'allowlist-current-ip.ps1'
               Check = { param($t) $t -match 'ConvertTo-FlatList -Value \$IpCidr' } }
            @{ Case = 'setup-access-apps splits a comma-joined -Emails'; File = 'setup-access-apps.ps1'
               Check = { param($t) $t -match 'ConvertTo-FlatList -Value \$Emails' } }
            @{ Case = 'setup-access-apps reads the gate back'; File = 'setup-access-apps.ps1'
               Check = { param($t) $t -match 'Test-AccessAppGated' -and $t -match 'Access gate NOT in place' } }
            @{ Case = 'sync-secrets runs gh/git with Continue (5.1 stderr is terminating under Stop)'; File = 'sync-secrets.ps1'
               Check = { param($t) ([regex]::Matches($t, "\`$ErrorActionPreference = 'Continue'")).Count -ge 5 } }
            @{ Case = 'sync-secrets does not call .Trim() on a possibly-null gh result'; File = 'sync-secrets.ps1'
               Check = { param($t) $t -match '\$prevRunId = "\$\(' } }
            @{ Case = 'setup-console-windows: wsl fingerprint read under Continue'; File = 'setup-console-windows.ps1'
               Check = { param($t) $t -match "(?s)function Get-WslHostFingerprint.*?\`$ErrorActionPreference = 'Continue'.*?ssh-keygen" } }
            @{ Case = 'setup-console-windows has no dead local Invoke-CloudflareApi'; File = 'setup-console-windows.ps1'
               Check = { param($t) $t -notmatch 'function Invoke-CloudflareApi' } }
            @{ Case = 'verify-console: cloudflared checks only count cloudflared.exe'; File = 'verify-console.ps1'
               Check = { param($t) $t -match "dev-console' -ProcessName 'cloudflared\.exe'" -and $t -match "run ssh-tunnel' -ProcessName 'cloudflared\.exe'" } }
            @{ Case = 'verify-console: no PowerShell-side 2>$null on the wsl sha256sum'; File = 'verify-console.ps1'
               Check = { param($t) $t -notmatch 'sha256sum "/usr/local/bin/\$name" 2>\$null' } }
            @{ Case = 'setup-cloudflare ignores a stale latest.json'; File = 'setup-cloudflare.ps1'
               Check = { param($t) $t -match '\$verifyStart = Get-Date' -and $t -match 'LastWriteTime -ge \$verifyStart' } }
            @{ Case = 'console-health compares the relay IP exactly'; File = 'console-health.ps1'
               Check = { param($t) $t -match 'Test-RelayTargetsIp -CommandLine \$cmdline' -and $t -notmatch '\$cmdline -notmatch \[regex\]::Escape\(\$WslIp\)' } }
            @{ Case = 'console-health verifies the WSL units it started'; File = 'console-health.ps1'
               Check = { param($t) $t -match 'was started but port \$port is still not listening' } }
            @{ Case = 'console-health resolves the repo instead of one account path only'; File = 'console-health.ps1'
               Check = { param($t) $t -match 'PCSETUP_DOCUMENTS' } }
            @{ Case = 'start-console checks node before the first relay'; File = 'start-console.ps1'
               Check = { param($t) $i = $t.IndexOf('if (-not $nodeExe) { Fail'); $j = $t.IndexOf('$sshProxyProc = Start-Process'); $i -ge 0 -and $j -ge 0 -and $i -lt $j } }
            @{ Case = 'start-console: proxy reported up only when alive and listening'; File = 'start-console.ps1'
               Check = { param($t) $t -match '\$proxyOk\s+= \(\$proxyProc -and -not \$proxyProc\.HasExited' } }
            @{ Case = 'start-console: WSL proxy copy path resolved, not hardcoded'; File = 'start-console.ps1'
               Check = { param($t) $t -notmatch "\`$repoWslPath = '/mnt/z/Users/Heiner" -and $t -match 'ConvertTo-WslPath -Path \$repoCfDir' } }
            @{ Case = 'start-console quotes the supervisor paths'; File = 'start-console.ps1'
               Check = { param($t) $t -match "'-ConfigPath', \(ConvertTo-QuotedArgument \`$devConfigPath\)" } }
            @{ Case = 'tunnel-supervisor quotes the config path for cloudflared'; File = 'tunnel-supervisor.ps1'
               Check = { param($t) $t -match "'--config', `"``\`"\`$ConfigPath``\`"`"" } }
            @{ Case = 'tunnel-supervisor opens the process handle so ExitCode is logged'; File = 'tunnel-supervisor.ps1'
               Check = { param($t) $t -match '\$null = \$proc\.Handle' } }
            @{ Case = 'install-scheduled-tasks registers supervised tasks, no wscript, no pause'; File = 'install-scheduled-tasks.ps1'
               Check = { param($t) $t -match 'Get-SupervisedTunnelTaskArgument' -and $t -match 'Stop-SupervisedTunnel' -and $t -match '-ExecutionTimeLimit 0' -and $t -notmatch '-Execute "wscript' -and $t -notmatch 'ReadKey' } }
            @{ Case = 'uninstall-tunnel stops the supervisor too'; File = 'uninstall-tunnel.ps1'
               Check = { param($t) $t -match 'Stop-SupervisedTunnel' -and $t -notmatch 'C:\\Users\\Heiner' } }
            @{ Case = 'uninstall-ssh-tunnel stops the supervisor too'; File = 'uninstall-ssh-tunnel.ps1'
               Check = { param($t) $t -match 'Stop-SupervisedTunnel' } }
            @{ Case = 'uninstall-console runs netsh under Continue'; File = 'uninstall-console.ps1'
               Check = { param($t) $t -match "(?s)\`$ErrorActionPreference = 'Continue'\s*\r?\nforeach \(\`$port in 2222" } }
            @{ Case = 'toggle-tunnel elevates and stops through Stop-SupervisedTunnel'; File = 'toggle-tunnel.bat'
               Check = { param($t) $t -match 'net session' -and $t -match 'Stop-SupervisedTunnel' } }
            @{ Case = 'toggle-ssh-tunnel elevates and stops through Stop-SupervisedTunnel'; File = 'toggle-ssh-tunnel.bat'
               Check = { param($t) $t -match 'net session' -and $t -match 'Stop-SupervisedTunnel' } }
            @{ Case = 'start-console.bat clears PSModulePath and passes the exit code'; File = 'start-console.bat'
               Check = { param($t) $t -match 'set "PSModulePath="' -and $t -match 'exit /b %RC%' } }
            @{ Case = 'uninstall-console.bat clears PSModulePath and passes the exit code'; File = 'uninstall-console.bat'
               Check = { param($t) $t -match 'set "PSModulePath="' -and $t -match 'exit /b %RC%' } }
            @{ Case = 'verify-public-routes restores every app even if one fails'; File = 'verify-public-routes.ps1'
               Check = { param($t) $t -match '(?s)function Restore-CanonicalGate.*?try \{\s*Set-AppPolicyRefs.*?Access gate NOT restored' } }
            @{ Case = 'deploy-shortener keeps the token off the curl command line'; File = 'deploy-shortener.ps1'
               Check = { param($t) $t -notmatch '-H "Authorization: Bearer \$token"' -and $t -match '-H "@\$headerFile"' } }
            @{ Case = 'deploy-shortener forwards -BaseUrl/-VerifyRetries through elevation'; File = 'deploy-shortener.ps1'
               Check = { param($t) $t -match "'-BaseUrl', \`$BaseUrl, '-VerifyRetries'" } }
            @{ Case = 'transfer-ffxiv-be splits a comma-joined -Nameservers'; File = 'transfer-ffxiv-be.ps1'
               Check = { param($t) $t -match "\`$Nameservers = @\(\`$Nameservers \| ForEach-Object \{ `"\`$_`" -split ','" } }
            @{ Case = 'setup-console-wsl.sh copies from its own folder'; File = 'setup-console-wsl.sh'
               Check = { param($t) $t -match 'CF_DIR="\$\(cd "\$\(dirname "\$\{BASH_SOURCE\[0\]\}"\)" && pwd\)"' -and $t -notmatch 'cp /mnt/z/Users/Heiner/Documents/PCSetup/cloudflared/' } }
        )
    }

    It 'fixed: <Case>' -ForEach $Regressions {
        & $Check (Get-CfText $File) | Should -BeTrue
    }

    It 'the check fails on the pre-fix code: <Case>' -ForEach $Regressions -Skip:(-not $HasGit) {
        $old = Get-PreFixText $File
        $old | Should -Not -BeNullOrEmpty -Because "$File must exist at the pre-fix commit"
        & $Check $old | Should -BeFalse
    }

    It 'run-tunnel-hidden.ps1 (unsupervised duplicate cloudflared launcher) is gone' {
        Test-Path -LiteralPath (Join-Path $script:CfDir 'run-tunnel-hidden.ps1') | Should -BeFalse
    }
}

# ------------------------------------------------------------------------------------------------
# 4. Every native-stderr redirect in a Stop script is safe under 5.1
# ------------------------------------------------------------------------------------------------
Describe 'cloudflared: no native 2>$null / 2>&1 that can terminate a Stop script' {
    BeforeDiscovery {
        # Files whose top-level preference is Stop. A redirect there is safe only inside a function
        # or block that switched to Continue first, or inside try { } (where a throw is handled).
        $script:StopFiles = @(Get-ChildItem -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'cloudflared') -Filter *.ps1 -File |
            Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match "(?m)^\`$ErrorActionPreference\s*=\s*['`"]Stop" } |
            ForEach-Object { @{ Name = $_.Name } })
    }

    It '<Name>: every redirected native command is Continue-scoped or in a try' -ForEach $StopFiles {
        $text = Get-CfText $Name
        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errors)
        $cmds = $ast.FindAll({ param($n)
                $n -is [System.Management.Automation.Language.CommandAst] -and
                @($n.Redirections | Where-Object { $_.FromStream -eq 'Error' }).Count -gt 0 }, $true)
        $bad = @()
        foreach ($c in $cmds) {
            $name = $c.GetCommandName()
            if ($name -and (Get-Command $name -CommandType Cmdlet, Function, Alias -ErrorAction SilentlyContinue)) { continue } # cmdlets do not throw on redirect
            $safe = $false
            $p = $c.Parent
            while ($p) {
                if ($p -is [System.Management.Automation.Language.TryStatementAst]) { $safe = $true; break }
                if ($p -is [System.Management.Automation.Language.ScriptBlockAst] -or $p -is [System.Management.Automation.Language.NamedBlockAst]) {
                    # Continue set earlier in the same block, before this command.
                    $before = $text.Substring($p.Extent.StartOffset, $c.Extent.StartOffset - $p.Extent.StartOffset)
                    $lastSet = [regex]::Matches($before, "\`$ErrorActionPreference\s*=\s*'(\w+)'") | Select-Object -Last 1
                    if ($lastSet) { $safe = ($lastSet.Groups[1].Value -eq 'Continue'); break }
                }
                $p = $p.Parent
            }
            if (-not $safe) { $bad += "line $($c.Extent.StartLineNumber): $($c.Extent.Text)" }
        }
        $bad | Should -BeNullOrEmpty
    }
}
