#Requires -Modules Pester

<#
    Contract tests for the Spotify -> Discord bridge.

    The bridge itself cannot be executed in a test: it streams a licensed Spotify
    account into a live Discord voice channel from a cloud VPS. So this suite
    asserts the invariants instead - the documentation and self-healing rules
    that a change could silently break.

    Two of these are the "mandatory" enforcement:

      * every top-level function in the library carries a TSDoc block, so the
        tracking cannot rot as functions are added
      * every @failureMode id referenced in code exists in FAILURES.md, and every
        failure the registry claims is auto-healed has a real detector in
        golibrespot-heal.sh - so "we self-heal that" can never be a claim the
        code does not back up

    The rest encode defects that actually shipped. The original watchdog matched
    exactly ONE log string (dealer pong loss) and therefore sat idle through a
    two-week outage in which every play returned HTTP 500; the tests below make
    narrowing it back down a build failure.

    Run:  tests\run-tests.ps1 -Path tests\spotify-discord.tests.ps1
#>

$ErrorActionPreference = 'Stop'

# NOTE: computed at DISCOVERY time, not in BeforeAll. Pester generates It blocks
# while discovering and runs their bodies later, so a variable set in BeforeAll
# does not exist inside a -ForEach expression.
#
# NOTE 2: -ForEach data must be HASHTABLES, not [pscustomobject]. Pester exposes
# hashtable keys as variables inside the test body; a PSCustomObject arrives as
# $_ only, so every property read comes back $null and the tests fail with an
# empty name - which looks like a data bug and is a Pester binding rule.
#
# NOTE 3: each item carries every path its body needs. Script-scope variables
# from discovery are NOT visible inside It bodies.
$DiscoveryRoot = Split-Path -Parent $PSScriptRoot
$DiscoveryBridge = Join-Path $DiscoveryRoot 'spotify-discord'
$DiscoveryHealer = Join-Path $DiscoveryBridge 'cloud\golibrespot-heal.sh'
$DiscoveryRegistry = Join-Path $DiscoveryBridge 'FAILURES.md'
$DiscoveryLibrary = @('bot.js', 'dj.js', 'accounts.js', 'youtube.js')

# --- collect every top-level declaration that must carry TSDoc ----------------
$DiscoveryDeclarations = @()
foreach ($file in $DiscoveryLibrary) {
    $path = Join-Path $DiscoveryBridge $file
    if (-not (Test-Path $path)) { continue }
    $lines = Get-Content $path
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        $name = $null
        if ($line -match '^(?:async\s+)?function\s+([A-Za-z_$][A-Za-z0-9_$]*)') {
            $name = $Matches[1]
        }
        elseif ($line -match '^const\s+([A-Za-z_$][A-Za-z0-9_$]*)\s*=\s*(?:async\s*)?\([^)]*\)\s*=>') {
            $name = $Matches[1]
        }
        if (-not $name) { continue }
        $previous = if ($i -gt 0) { $lines[$i - 1].Trim() } else { '' }
        $DiscoveryDeclarations += @{
            File       = $file
            Name       = $name
            Line       = $i + 1
            Documented = ($previous -eq '*/')
        }
    }
}

# --- collect exported names (they are the module's public surface) -----------
$DiscoveryExports = @()
foreach ($file in $DiscoveryLibrary) {
    $path = Join-Path $DiscoveryBridge $file
    if (-not (Test-Path $path)) { continue }
    $text = Get-Content $path -Raw
    if ($text -match 'module\.exports\s*=\s*\{([^}]*)\}') {
        foreach ($raw in $Matches[1] -split ',') {
            $name = $raw.Trim()
            if (-not $name) { continue }
            if ($name -match '^([A-Za-z_$][A-Za-z0-9_$]*)') { $name = $Matches[1] } else { continue }
            $DiscoveryExports += @{ File = $file; Name = $name; Path = $path }
        }
    }
}

# --- failure ids declared by the registry, and which claim to self-heal ------
$DiscoveryRegistryIds = @()
$DiscoveryAutoHealed = @()
if (Test-Path $DiscoveryRegistry) {
    $registryText = Get-Content $DiscoveryRegistry -Raw
    foreach ($m in [regex]::Matches($registryText, '(?m)^##\s+(SD-\d{3})\s*$')) {
        $DiscoveryRegistryIds += $m.Groups[1].Value
    }
    # Table rows look like: | [SD-001](#sd-001) | description | `auto-healed` |
    foreach ($m in [regex]::Matches($registryText, '(?m)^\|\s*\[(SD-\d{3})\][^|]*\|[^|]*\|\s*`auto-healed`\s*\|')) {
        $DiscoveryAutoHealed += $m.Groups[1].Value
    }
}
$DiscoveryRegistryIds = @($DiscoveryRegistryIds | Sort-Object -Unique)
$DiscoveryAutoHealed = @($DiscoveryAutoHealed | Sort-Object -Unique)

# --- failure ids referenced by the code --------------------------------------
$DiscoveryReferencedIds = @()
foreach ($file in $DiscoveryLibrary) {
    $path = Join-Path $DiscoveryBridge $file
    if (-not (Test-Path $path)) { continue }
    foreach ($m in [regex]::Matches((Get-Content $path -Raw), '@failureMode\s+(SD-\d{3})')) {
        $DiscoveryReferencedIds += @{
            File  = $file
            Id    = $m.Groups[1].Value
            Known = ($DiscoveryRegistryIds -join ',')
        }
    }
}
$DiscoveryReferencedIds = @($DiscoveryReferencedIds |
    Sort-Object -Property { "$($_.Id)|$($_.File)" } -Unique)

# --- healer assertions, each carrying its own path ---------------------------
$DiscoveryAutoHealedItems = @($DiscoveryAutoHealed | ForEach-Object {
    @{ Id = $_; Healer = $DiscoveryHealer }
})
$DiscoveryLogStrings = @(
    @{ Text = 'failed authenticating with login5';        Healer = $DiscoveryHealer }
    @{ Text = 'failed renewing login5 access token';      Healer = $DiscoveryHealer }
    @{ Text = 'failed obtaining spclient access token';   Healer = $DiscoveryHealer }
    @{ Text = 'did not receive last pong from dealer';    Healer = $DiscoveryHealer }
)

Describe 'Spotify-Discord bridge: mandatory TSDoc' {

    BeforeAll {
        $script:Bridge = Join-Path (Split-Path -Parent $PSScriptRoot) 'spotify-discord'
    }

    It 'finds the library files to check' {
        foreach ($file in @('bot.js', 'dj.js', 'accounts.js', 'youtube.js')) {
            Join-Path $script:Bridge $file | Should -Exist
        }
    }

    It 'discovers a plausible number of top-level declarations' -ForEach @(
        @{ Count = $DiscoveryDeclarations.Count }
    ) {
        # Guards the regexes themselves: if a refactor changed the declaration
        # style, this suite would otherwise pass by checking nothing at all.
        $Count | Should -BeGreaterThan 25
    }

    It '<File>: <Name> (line <Line>) has a TSDoc block' -ForEach $DiscoveryDeclarations {
        # Every top-level function in the library is documented. TSDoc must end
        # on the line immediately above the declaration - a comment separated by
        # a blank line does not attach to the symbol in editors or generators.
        $Documented | Should -BeTrue -Because "$File line $Line ($Name) must carry a TSDoc block ending on the line directly above it"
    }

    It '<File>: exported symbol <Name> is documented' -ForEach $DiscoveryExports {
        $text = Get-Content $Path -Raw
        # The export list is not the declaration; find where the symbol is
        # declared and require a TSDoc block immediately above it.
        $pattern = '(?ms)/\*\*.*?\*/\s*(?:const|(?:async\s+)?function)\s+' + [regex]::Escape($Name) + '\b'
        $text | Should -Match $pattern -Because "$Name is part of $File's public surface and must be documented"
    }
}

Describe 'Spotify-Discord bridge: failure registry tracking' {

    BeforeAll {
        $script:Registry = Join-Path (Split-Path -Parent $PSScriptRoot) 'spotify-discord\FAILURES.md'
    }

    It 'has a failure registry' {
        $script:Registry | Should -Exist
    }

    It 'the registry declares failure ids' -ForEach @(
        @{ Count = $DiscoveryRegistryIds.Count }
    ) {
        $Count | Should -BeGreaterThan 5
    }

    It 'the code references at least one failure id' -ForEach @(
        @{ Count = $DiscoveryReferencedIds.Count }
    ) {
        # If this drops to zero the @failureMode convention has been abandoned
        # and every check below would vacuously pass.
        $Count | Should -BeGreaterThan 0
    }

    It '<Id> referenced in <File> exists in FAILURES.md' -ForEach $DiscoveryReferencedIds {
        # A code comment claiming a failure mode the registry never heard of is
        # worse than no comment: it looks like tracking and tracks nothing.
        ($Known -split ',') | Should -Contain $Id -Because "$File references $Id, so FAILURES.md needs a '## $Id' section"
    }

    It 'every registry id has an index row in the summary table' {
        $text = Get-Content $script:Registry -Raw
        $ids = [regex]::Matches($text, '(?m)^##\s+(SD-\d{3})\s*$') | ForEach-Object { $_.Groups[1].Value }
        foreach ($id in $ids) {
            # NOTE: literal Contains, not -BeLike / -Match. The anchor contains
            # [ ] ( ) # - which -BeLike reads as a wildcard character class
            # ("pattern is not valid") and -Match reads as a regex group.
            $anchor = '[' + $id + '](#' + $id.ToLower() + ')'
            $text.Contains($anchor) | Should -BeTrue -Because "$id needs an index row in the summary table linking to its section"
        }
    }

    It 'ids are unique (never renumbered or reused)' {
        $ids = [regex]::Matches((Get-Content $script:Registry -Raw), '(?m)^##\s+(SD-\d{3})\s*$') |
            ForEach-Object { $_.Groups[1].Value }
        (@($ids | Sort-Object -Unique)).Count | Should -Be @($ids).Count
    }
}

Describe 'Spotify-Discord bridge: self-healing watchdog' {

    BeforeAll {
        $script:Healer = Join-Path (Split-Path -Parent $PSScriptRoot) 'spotify-discord\cloud\golibrespot-heal.sh'
    }

    It 'the healer script exists' {
        $script:Healer | Should -Exist
    }

    It 'the healer is LF-only (it runs on Linux)' {
        # A CRLF shell script fails on the VPS with a confusing
        # "bad interpreter: /bin/bash^M".
        $bytes = [System.IO.File]::ReadAllBytes($script:Healer)
        ($bytes -contains 13) | Should -BeFalse -Because 'golibrespot-heal.sh must not contain CR bytes'
    }

    It 'declares an auto-heal for at least the login5 failure' -ForEach @(
        @{ Healed = ($DiscoveryAutoHealed -join ',') }
    ) {
        ($Healed -split ',') | Should -Contain 'SD-001'
    }

    It '<Id> is claimed auto-healed, so the healer must reference it' -ForEach $DiscoveryAutoHealedItems {
        # The registry says this failure is repaired unattended. Prove the healer
        # actually mentions it, so a claim cannot outlive its implementation.
        (Get-Content $Healer -Raw) | Should -BeLike "*$Id*" -Because "FAILURES.md marks $Id auto-healed, so golibrespot-heal.sh must handle it"
    }

    It 'detects the real log string: <Text>' -ForEach $DiscoveryLogStrings {
        # These are the exact strings go-librespot logs. Reworded, the detector
        # silently matches nothing - which is precisely how the original
        # watchdog missed a two-week outage.
        (Get-Content $Healer -Raw) | Should -BeLike "*$Text*"
    }

    It 'verifies an upgrade by the login5 marker, not merely that the process is up' {
        # A restarted process that still cannot authenticate is not a fixed one.
        (Get-Content $script:Healer -Raw) | Should -BeLike '*authenticated Login5*'
    }

    It 'rolls back a failed upgrade' {
        $healer = Get-Content $script:Healer -Raw
        $healer | Should -BeLike '*prev.bak*'
        $healer | Should -Match 'rolling back|rollback'
    }

    It 'backs up the Spotify credentials before upgrading' {
        # Losing state.json means redoing the interactive OAuth tunnel by hand.
        (Get-Content $script:Healer -Raw) | Should -BeLike '*state.json.bak*'
    }

    It 'never acts while audio is playing' {
        # The safety contract that makes a 2-minute timer acceptable.
        $healer = Get-Content $script:Healer -Raw
        $healer | Should -Match 'playback_active'
        $healer | Should -BeLike '*playback active - no action taken*'
    }

    It 'samples instantaneous CPU rather than the lifetime average' {
        # ps -o pcpu reports the average since process start: it misses a new
        # spin and slanders a freshly restarted process.
        (Get-Content $script:Healer -Raw) | Should -BeLike '*/proc/$pid/stat*'
    }

    It 'ignores errors logged before the last restart' {
        # Without this window the healer re-reads the same historical errors
        # every 2 minutes and escalates to an upgrade forever.
        (Get-Content $script:Healer -Raw) | Should -Match 'error_since'
    }

    It 'rate-limits restarts and upgrades' {
        $healer = Get-Content $script:Healer -Raw
        $healer | Should -Match 'MIN_SECONDS_BETWEEN_RESTARTS'
        $healer | Should -Match 'MIN_SECONDS_BETWEEN_UPGRADES'
    }

    It 'serializes concurrent runs' {
        # An upgrade outlasts the 2-minute timer interval. Overlapping runs were
        # observed interleaving during the rollback test, and a second run could
        # restart the service inside the first run's verification window.
        (Get-Content $script:Healer -Raw) | Should -Match 'flock'
    }

    It 'does not double-append the curl failure code' {
        # `curl -w %{http_code} || echo 000` yields "000000", not "000".
        (Get-Content $script:Healer -Raw) | Should -Not -Match "http_code\}' `"\`$API/status`" 2>/dev/null \|\| echo 000"
    }
}

Describe 'Spotify-Discord bridge: installer wiring' {

    BeforeAll {
        $script:SetupCloud = Get-Content (Join-Path (Split-Path -Parent $PSScriptRoot) 'spotify-discord\cloud\setup-cloud.sh') -Raw
    }

    It 'installs the healer on a rebuilt box' {
        $script:SetupCloud | Should -BeLike '*golibrespot-heal.sh*'
    }

    It 'points the watchdog unit at the healer' {
        $script:SetupCloud | Should -BeLike '*ExecStart=/usr/local/bin/golibrespot-heal.sh*'
    }

    It 'does not resurrect the old single-string watchdog' {
        # The original watchdog only ever matched dealer pong losses and missed
        # a two-week outage. Re-adding it as the timer target would be a
        # regression that looks like a cleanup.
        $script:SetupCloud | Should -Not -Match 'ExecStart=/usr/local/bin/golibrespot-watchdog\.sh'
    }

    It 'keeps needrestart from bouncing services mid-stream (SD-008)' {
        $script:SetupCloud | Should -BeLike '*nrconf*'
    }

    It 'deploys every library file, youtube.js included' {
        # bot.js requires ./youtube; a rebuilt box without it would crash at start.
        foreach ($file in @('bot.js', 'dj.js', 'accounts.js', 'youtube.js')) {
            $script:SetupCloud | Should -BeLike "*`$REPO_RAW/$file*"
        }
    }

    It 'installs the yt-dlp zipapp and keeps it updated daily (SD-016, SD-018)' {
        $script:SetupCloud | Should -BeLike '*releases/latest/download/$YTDLP_ASSET*'
        # Not the PyInstaller yt-dlp_linux: its forked child survives a kill of the parent.
        $script:SetupCloud | Should -BeLike '*YTDLP_ASSET="yt-dlp"*'
        $script:SetupCloud | Should -BeLike '*yt-dlp-update.timer*'
        $script:SetupCloud | Should -BeLike '*--update-to stable*'
    }

    It 'installs the YouTube cookies from the secret without clobbering a refreshed file (SD-015)' {
        $script:SetupCloud | Should -BeLike '*YOUTUBE_COOKIES_B64*'
        $script:SetupCloud | Should -BeLike '*! -s "$YT_COOKIES"*'
    }

    It 'the installer is LF-only (it runs on Linux)' {
        $bytes = [System.IO.File]::ReadAllBytes((Join-Path (Split-Path -Parent $PSScriptRoot) 'spotify-discord\cloud\setup-cloud.sh'))
        ($bytes -contains 13) | Should -BeFalse -Because 'setup-cloud.sh must not contain CR bytes'
    }
}

Describe 'Spotify-Discord bridge: YouTube source' {

    BeforeAll {
        $script:YouTube = Get-Content (Join-Path (Split-Path -Parent $PSScriptRoot) 'spotify-discord\youtube.js') -Raw
    }

    It 'streams by letting yt-dlp pipe the audio, not by handing ffmpeg the URL (SD-017)' {
        # ffmpeg -i <googlevideo URL> got HTTP 403 where yt-dlp -o - played.
        $script:YouTube | Should -Match "'-o', '-'"
        $script:YouTube | Should -Match "'-i', 'pipe:0'"
        $script:YouTube | Should -Not -Match "'-g'"
    }

    It 'gives each yt-dlp run its own cookie copy and saves it back atomically (SD-015)' {
        $script:YouTube | Should -Match 'copyFileSync\(COOKIES, tmp\)'
        $script:YouTube | Should -Match 'renameSync\(next, COOKIES\)'
    }

    It 'recognises the bot-check message, so expired cookies read as such (SD-015)' {
        $script:YouTube | Should -BeLike '*Sign in to confirm*'
    }

    It 'kills yt-dlp by process group, so a skipped track leaves no orphan (SD-018)' {
        $script:YouTube | Should -Match 'detached: true'
        $script:YouTube | Should -Match 'process\.kill\(-child\.pid'
        # Every yt-dlp start goes through spawnYtDlp; a bare spawn(YTDLP ...) would not be killable as a group.
        $script:YouTube | Should -Not -Match 'spawn\(YTDLP, \[\.\.\.baseArgs'
    }

    It 'passes user input to yt-dlp after --, so it cannot be read as an option' {
        $script:YouTube | Should -Match "'--', arg"
        $script:YouTube | Should -Match "'--', track\.url"
    }
}

Describe 'Spotify-Discord bridge: deployment truth' {

    BeforeAll {
        $script:Bridge = Join-Path (Split-Path -Parent $PSScriptRoot) 'spotify-discord'
    }

    It 'the folder CLAUDE.md exists and says where the bridge actually runs' {
        $claude = Join-Path $script:Bridge 'CLAUDE.md'
        $claude | Should -Exist
        # SD-012: the root CLAUDE.md still describes the retired local WSL
        # deployment. This file is what stops the next investigation starting on
        # the wrong machine.
        (Get-Content $claude -Raw) | Should -Match 'does not run on this PC|RackNerd|cloud VPS'
    }

    It 'pins @discordjs/voice >= 0.19 for voice gateway v8 (SD-006)' {
        $pkg = Get-Content (Join-Path $script:Bridge 'package.json') -Raw | ConvertFrom-Json
        $version = $pkg.dependencies.'@discordjs/voice'
        $version | Should -Not -BeNullOrEmpty
        [version]($version -replace '[^0-9.]', '') | Should -BeGreaterOrEqual ([version]'0.19.0')
    }
}

# --- every file in the folder: syntax, line endings, regressions of the 2026-12-02 audit ---
$DiscoveryJs = @(Get-ChildItem -LiteralPath $DiscoveryBridge -Recurse -Filter '*.js' -File |
    Where-Object { $_.FullName -notmatch '\\node_modules\\' } | ForEach-Object { @{ Name = $_.Name; Path = $_.FullName } })
$DiscoverySh = @(Get-ChildItem -LiteralPath (Join-Path $DiscoveryBridge 'cloud') -Filter '*.sh' -File |
    ForEach-Object { @{ Name = $_.Name; Path = $_.FullName } })
$DiscoveryPs = @(Get-ChildItem -LiteralPath (Join-Path $DiscoveryBridge 'cloud') -Filter '*.ps1' -File |
    ForEach-Object { @{ Name = $_.Name; Path = $_.FullName } })

BeforeAll {
    # Git for Windows' bash (the one on PATH may be WSL's launcher, which needs a running distro).
    $script:Bash = @(
        (Join-Path $env:ProgramFiles 'Git\bin\bash.exe'),
        (Join-Path $env:ProgramFiles 'Git\usr\bin\bash.exe')
    ) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    $script:Node = (Get-Command node -ErrorAction SilentlyContinue).Source

    # Run a bash snippet (LF, from a temp file) with the given environment; returns stdout + exit code.
    function Invoke-BashSnippet([string]$Code, [hashtable]$Env = @{}) {
        $f = Join-Path $TestDrive "snippet-$([guid]::NewGuid().ToString('N')).sh"
        [IO.File]::WriteAllText($f, ($Code -replace "`r`n", "`n"), (New-Object Text.UTF8Encoding $false))
        $saved = @{}
        foreach ($k in $Env.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, $Env[$k]) }
        try { $out = & $script:Bash $f.Replace('\', '/') 2>&1; return @{ Out = ($out -join "`n"); Code = $LASTEXITCODE } }
        finally { foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) } }
    }
}

Describe 'Spotify-Discord bridge: JavaScript <Name>' -ForEach $DiscoveryJs {
    It 'passes node --check' {
        if (-not $script:Node) { Set-ItResult -Skipped -Because 'node is not installed'; return }
        $out = & $script:Node --check $Path 2>&1
        $LASTEXITCODE | Should -Be 0 -Because ($out -join "`n")
    }
}

Describe 'Spotify-Discord bridge: node unit tests' {
    It 'spotify-discord/tests passes under node --test' {
        if (-not $script:Node) { Set-ItResult -Skipped -Because 'node is not installed'; return }
        $dir = Join-Path (Split-Path -Parent $PSScriptRoot) 'spotify-discord\tests'
        $files = @(Get-ChildItem -LiteralPath $dir -Filter '*.test.js' | ForEach-Object FullName)
        $files.Count | Should -BeGreaterThan 0
        $out = & $script:Node --test @files 2>&1
        $LASTEXITCODE | Should -Be 0 -Because ($out -join "`n")
    }
}

Describe 'Spotify-Discord bridge: shell script <Name>' -ForEach $DiscoverySh {
    It 'is LF only (it runs on the VPS)' {
        [IO.File]::ReadAllText($Path) | Should -Not -Match "`r"
    }
    It 'passes bash -n' {
        if (-not $script:Bash) { Set-ItResult -Skipped -Because 'Git for Windows bash is not installed'; return }
        $out = & $script:Bash -n $Path.Replace('\', '/') 2>&1
        $LASTEXITCODE | Should -Be 0 -Because ($out -join "`n")
    }
}

Describe 'Spotify-Discord bridge: PowerShell <Name>' -ForEach $DiscoveryPs {
    It 'is ASCII or carries a UTF-8 BOM' {
        $b = [IO.File]::ReadAllBytes($Path)
        $bom = $b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF
        ($bom -or @($b | Where-Object { $_ -gt 127 }).Count -eq 0) | Should -BeTrue
    }
    It 'parses under Windows PowerShell 5.1' {
        $ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $cmd = "`$t=`$null;`$e=`$null;[void][Management.Automation.Language.Parser]::ParseFile('$($Path.Replace("'", "''"))',[ref]`$t,[ref]`$e);@(`$e).Count"
        $saved = $env:PSModulePath; $env:PSModulePath = ''
        try { $n = & $ps51 -NoProfile -Command $cmd } finally { $env:PSModulePath = $saved }
        "$n".Trim() | Should -Be '0'
    }
}

Describe 'Spotify-Discord bridge: config files' {
    BeforeAll { $script:Bridge = Join-Path (Split-Path -Parent $PSScriptRoot) 'spotify-discord' }

    It 'config.yml writes the pipe the bot reads and keeps the API on 3678 with a fixed callback port' {
        $c = Get-Content (Join-Path $script:Bridge 'config.yml') -Raw
        $c | Should -Match '/tmp/spotify-discord\.fifo'
        $c | Should -Match '3678'
        $c | Should -Match 'callback_port:\s*8898'
        (Get-Content (Join-Path $script:Bridge 'bot.js') -Raw) | Should -Match '/tmp/spotify-discord\.fifo'
    }

    It 'package.json is valid JSON whose dependencies cover every bare require()' {
        $pkg = Get-Content (Join-Path $script:Bridge 'package.json') -Raw | ConvertFrom-Json
        $deps = @($pkg.dependencies.PSObject.Properties.Name)
        $builtins = 'fs', 'path', 'os', 'child_process', 'http', 'https', 'net', 'events', 'stream', 'crypto', 'util', 'url', 'readline', 'timers', 'zlib', 'dns'
        foreach ($f in 'bot.js', 'dj.js', 'accounts.js', 'youtube.js') {
            $t = Get-Content (Join-Path $script:Bridge $f) -Raw
            foreach ($m in [regex]::Matches($t, "require\('([^'./][^']*)'\)")) {
                $name = $m.Groups[1].Value -replace '^node:', ''
                $root = if ($name.StartsWith('@')) { ($name -split '/')[0..1] -join '/' } else { ($name -split '/')[0] }
                if ($builtins -contains $root) { continue }
                $deps | Should -Contain $root -Because "$f requires '$name'"
            }
        }
    }

    It '.env.example documents every key setup-cloud.sh asks for' {
        $envEx = Get-Content (Join-Path $script:Bridge '.env.example') -Raw
        foreach ($k in 'DISCORD_BOT_TOKEN', 'DISCORD_GUILD_ID', 'SPOTIFY_FIFO') { $envEx | Should -Match "(?m)^#?\s*$k=" }
        # Placeholders only, never a real token.
        $envEx | Should -Not -Match '(?m)^DISCORD_BOT_TOKEN=[A-Za-z0-9_\-]{20,}\.'
    }
}

Describe 'Spotify-Discord bridge: healer reads its logs without SIGPIPE false negatives (SD-020)' {
    BeforeAll { $script:Healer = Join-Path (Split-Path -Parent $PSScriptRoot) 'spotify-discord\cloud\golibrespot-heal.sh' }

    It 'has no `| grep -q` anywhere (pipefail turns its early exit into 141 = "not found")' {
        $code = @(Get-Content $script:Healer | Where-Object { $_ -notmatch '^\s*#' })
        @($code | Where-Object { $_ -match '\|\s*grep\s+-q' }) | Should -BeNullOrEmpty
    }

    It 'still runs set -o pipefail, which is why the rule matters' {
        (Get-Content $script:Healer -Raw) | Should -Match 'set -uo pipefail'
    }

    It 'bash proves the trap: a pipe misses a match the here-string finds' {
        if (-not $script:Bash) { Set-ItResult -Skipped -Because 'Git for Windows bash is not installed'; return }
        $r = Invoke-BashSnippet @'
set -uo pipefail
LOGS="failed authenticating with login5: UNKNOWN_ERROR
$(head -c 300000 /dev/zero | tr '\0' 'x')"
if echo "$LOGS" | grep -qE 'failed authenticating with login5'; then echo pipe=found; else echo pipe=missed; fi
if grep -qE 'failed authenticating with login5' <<<"$LOGS"; then echo here=found; else echo here=missed; fi
'@
        $r.Out | Should -Match 'pipe=missed'
        $r.Out | Should -Match 'here=found'
    }
}

Describe 'Spotify-Discord bridge: setup-cloud.sh never leaves a half-decoded secret (SD-021)' {
    BeforeAll {
        $setup = Get-Content (Join-Path (Split-Path -Parent $PSScriptRoot) 'spotify-discord\cloud\setup-cloud.sh') -Raw
        $script:StateBlock = [regex]::Match($setup, '(?ms)^if \[ -n "\$\{SPOTIFY_GO_LIBRESPOT_STATE_B64:-\}" \].*?^fi$').Value
        $script:CookieBlock = [regex]::Match($setup, '(?ms)^if \[ -n "\$\{YOUTUBE_COOKIES_B64:-\}" \].*?^fi$').Value
    }

    It 'both restore blocks exist' {
        $script:StateBlock | Should -Not -BeNullOrEmpty
        $script:CookieBlock | Should -Not -BeNullOrEmpty
    }

    It 'state.json: a good secret is restored, a bad one leaves no file' {
        if (-not $script:Bash) { Set-ItResult -Skipped -Because 'Git for Windows bash is not installed'; return }
        $dir = (Join-Path $TestDrive 'glr').Replace('\', '/'); New-Item -ItemType Directory $dir -Force | Out-Null
        $code = "CONFIG_DIR='$dir'`n$($script:StateBlock)"
        $good = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"credentials":{"username":"u","data":"QUJD"}}'))

        $r = Invoke-BashSnippet $code @{ SPOTIFY_GO_LIBRESPOT_STATE_B64 = '!!!not base64!!!' }
        Test-Path "$dir/state.json" | Should -BeFalse -Because $r.Out
        Test-Path "$dir/state.json.tmp" | Should -BeFalse
        $r = Invoke-BashSnippet $code @{ SPOTIFY_GO_LIBRESPOT_STATE_B64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{}')) }
        Test-Path "$dir/state.json" | Should -BeFalse -Because 'a blob with no credential is not a login'

        $r = Invoke-BashSnippet $code @{ SPOTIFY_GO_LIBRESPOT_STATE_B64 = $good }
        Get-Content "$dir/state.json" -Raw | Should -Match '"data":"QUJD"' -Because $r.Out
    }

    It 'youtube cookies: a bad secret leaves no file, so the next run retries' {
        if (-not $script:Bash) { Set-ItResult -Skipped -Because 'Git for Windows bash is not installed'; return }
        $file = (Join-Path $TestDrive 'yt-cookies.txt').Replace('\', '/')
        $code = "YT_COOKIES='$file'`n$($script:CookieBlock)"
        $r = Invoke-BashSnippet $code @{ YOUTUBE_COOKIES_B64 = '!!!' }
        Test-Path $file | Should -BeFalse -Because $r.Out
        Test-Path "$file.tmp" | Should -BeFalse
        $r = Invoke-BashSnippet $code @{ YOUTUBE_COOKIES_B64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("# Netscape HTTP Cookie File`n")) }
        Get-Content $file -Raw | Should -Match 'Netscape' -Because $r.Out
    }
}

Describe 'Spotify-Discord bridge: vps-ssh.ps1 -Script sends LF without a BOM (SD-022)' {
    It 'sets a BOM-less $OutputEncoding and strips CR before piping into bash -s' {
        $t = Get-Content (Join-Path (Split-Path -Parent $PSScriptRoot) 'spotify-discord\cloud\vps-ssh.ps1') -Raw
        $t | Should -Match '\$OutputEncoding = New-Object System\.Text\.UTF8Encoding \$false'
        $t | Should -Match '-replace "`r`n", "`n"\) \| & \$ssh\.Source @common ''bash -s'''
    }
}
