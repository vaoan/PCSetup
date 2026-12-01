# Restores the FFXIV profiles from the private GitHub backups after a format.
#
# Destinations are the ones the repos' own clone scripts use (Profiles\Me\shallow-clone*.bat,
# XIVProfiles env.example PROFILES_DIR=../Profiles, Me\Launcher.bat --roamingPath):
#   vaoan/Profiles     -> <Documents>\Juegos\FFXIV\Profiles
#   vaoan/XIVLauncher  -> <Documents>\Juegos\FFXIV\Profiles\Me\XIVLauncher   (Me's roaming path)
#   vaoan/XIVProfiles  -> <Documents>\Juegos\FFXIV\XIVProfiles                (profile manager)
#   vaoan/FFXIVConfig  -> <Documents>\My Games\FINAL FANTASY XIV - A Realm Reborn
#   vaoan/MINION       -> C:\MINION   (made private: SYSTEM + Administrators + this account only)
#   vaoan/ffxiv-secrets -> <Documents>\Juegos\FFXIV\Secrets                   (keys + plugin repo list)
#
# Then the plugin repositories (phase "plugins"): Secrets\sync-secrets.mjs rebuilds Juegos\FFXIV\.secrets
# (the per-account keys) from that repo's GitHub secrets, Secrets\repos.json (private, so no account or
# repo names live in this public repo) lists each repo, its folder under Juegos\FFXIV (Plugins\<repo>)
# and its key ("None" = public reference repo); each is cloned with that key and tied to it with
# Secrets\Set-RepoKey.ps1. Every Juegos\FFXIV path in Me's dalamudConfig.json (dev plugin paths and the
# settings keyed by them) and in ForkWatch.json is re-pointed at this account's Documents, and missing
# dev plugin DLLs are filled from the prebuilt Juegos\FFXIV\[Plugins\]<repo>\plugins\<Name>\latest.zip.
#
# Never deletes: a destination that is already a clone of the repo is fast-forwarded (or resumed
# when an earlier clone was interrupted), an empty or missing one is cloned, and a non-empty folder
# that is not that clone is MOVED aside to "<dest>.before-restore-<stamp>" first.
#
# GH_TOKEN comes from secrets.txt / .secrets and is NEVER printed or logged: it lives only in this
# process' environment and reaches git through an inline credential helper, so it is not on any
# command line, in the remote URL or in the clones' .git/config.
param(
    [string]$SecretsFile = '',
    [string[]]$Only = @()
)

# Auto-elevate to Administrator (C:\MINION is created at the drive root). After param(), which
# must be the first statement; bound parameters are forwarded to the elevated copy.
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $forward = foreach ($kv in $PSBoundParameters.GetEnumerator()) {
        if ($kv.Value -is [switch]) { if ($kv.Value.IsPresent) { "-$($kv.Key)" } }
        elseif ($kv.Value -is [array]) { "-$($kv.Key)"; "`"$($kv.Value -join ',')`"" }
        else { "-$($kv.Key)"; "`"$($kv.Value)`"" }
    }
    Start-Process PowerShell -ArgumentList (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"") + @($forward)) -Verb RunAs
    exit
}

if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'start-log.ps1')) { . (Join-Path $PSScriptRoot 'start-log.ps1') }
$ErrorActionPreference = 'Continue'

$docs = [Environment]::GetFolderPath('MyDocuments')
$ffxiv = Join-Path $docs 'Juegos\FFXIV'
# The profile launchers (<profile>.lnk, made by Profiles\New-ProfileShortcut.ps1) run
# cmd /c "%PCSETUP_DOCUMENTS%\Juegos\FFXIV\Profiles\<name>\Launcher.bat": no account name in them.
# PCSETUP_DOCUMENTS belongs to 5-move-profile-folders.bat (it sets it on every run, moved or not);
# this script only checks it, and the restore still runs so the files are not held hostage by it.
$script:docsVarWrong = ([Environment]::GetEnvironmentVariable('PCSETUP_DOCUMENTS', 'User') -ne $docs.TrimEnd('\'))
if ($script:docsVarWrong) {
    Write-Host "PCSETUP_DOCUMENTS is not $($docs.TrimEnd('\')); the profile launchers will not start until 5-move-profile-folders.bat is run." -ForegroundColor Red
}
$repos = @(
    @{ Name = 'Profiles';    Branch = 'main';   Dest = (Join-Path $ffxiv 'Profiles') },
    @{ Name = 'XIVLauncher'; Branch = 'master'; Dest = (Join-Path $ffxiv 'Profiles\Me\XIVLauncher') },
    @{ Name = 'XIVProfiles'; Branch = 'main';   Dest = (Join-Path $ffxiv 'XIVProfiles') },
    @{ Name = 'FFXIVConfig'; Branch = 'main';   Dest = (Join-Path $docs 'My Games\FINAL FANTASY XIV - A Realm Reborn') },
    @{ Name = 'MINION';      Branch = 'master'; Dest = 'C:\MINION' },
    @{ Name = 'ffxiv-secrets'; Branch = 'main'; Dest = (Join-Path $ffxiv 'Secrets') }
)
$doPlugins = ($Only.Count -eq 0) -or ($Only -contains 'plugins')
if ($Only.Count -gt 0) { $repos = @($repos | Where-Object { $Only -contains $_.Name }) }

function Get-GhToken {
    $candidates = @()
    if ($SecretsFile) { $candidates += $SecretsFile }
    foreach ($drive in (Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue).Root) { $candidates += (Join-Path $drive 'secrets.txt') }
    $candidates += (Join-Path (Split-Path -Parent $PSScriptRoot) '.secrets')
    $candidates += 'Z:\Github\aeleos\.secrets'
    foreach ($c in $candidates) {
        if (-not (Test-Path -LiteralPath $c)) { continue }
        $line = Get-Content -LiteralPath $c -ErrorAction SilentlyContinue | Where-Object { $_ -match '^\s*GH_TOKEN\s*=' } | Select-Object -First 1
        if ($line) {
            $value = ($line -replace '^\s*GH_TOKEN\s*=\s*', '').Trim().Trim('"')
            if ($value) { Write-Host "GH_TOKEN read from $c (value not shown)"; return $value }
        }
    }
    return $null
}

if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Write-Host 'git is not installed - run 0-init-prereqs.bat first.' -ForegroundColor Red; exit 1 }
$token = Get-GhToken
if (-not $token) {
    Write-Host 'No GH_TOKEN found in any secrets.txt / .secrets - cannot reach the private repos.' -ForegroundColor Red; exit 1
}
$env:GH_TOKEN = $token
Remove-Variable token
# The helper body runs in Git for Windows' sh; $GH_TOKEN is expanded there, not here.
$helper = 'credential.helper=!f() { echo username=x-access-token; echo password=$GH_TOKEN; }; f'

function Invoke-Git {
    param([string[]]$GitArgs)
    # HTTP/1.1: over HTTP/2 the XIVLauncher clone crawled at 6-13 KiB/s while the same clone with
    # HTTP/1.1 ran at ~9 MiB/s and plain GitHub downloads at ~25 MB/s (measured 2026-11-19).
    & git -c credential.helper= -c $helper -c core.longpaths=true -c http.version=HTTP/1.1 @GitArgs 2>&1 | ForEach-Object { Write-Host "    $_" }
    return $LASTEXITCODE
}

function Restore-PluginRepos {
    $secretsDir = Join-Path $ffxiv 'Secrets'
    $sync = Join-Path $secretsDir 'sync-secrets.mjs'
    $manifest = Join-Path $secretsDir 'repos.json'
    $keysFile = Join-Path $ffxiv '.secrets'
    Write-Host ""
    Write-Host "== plugin repositories (Secrets\repos.json)" -ForegroundColor Cyan
    if (-not (Test-Path -LiteralPath $sync) -or -not (Test-Path -LiteralPath $manifest)) {
        Write-Host "  FAILED: $secretsDir has no sync-secrets.mjs / repos.json" -ForegroundColor Red; $null = $failures.Add('plugins'); return
    }
    # node and gh come from steps 2-3 of this same run; this process started with the old PATH.
    $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
    if ((Get-Command node -ErrorAction SilentlyContinue) -and (Get-Command gh -ErrorAction SilentlyContinue)) {
        # GH_TOKEN (this run's own-account key) is what sync-secrets.mjs authenticates gh with.
        & node $sync 2>&1 | ForEach-Object { Write-Host "    $_" }
        if ($LASTEXITCODE -ne 0) {
            Write-Host "  key sync failed (exit $LASTEXITCODE); using the existing .secrets if any" -ForegroundColor Red
            $null = $failures.Add('plugin key sync')
        }
    }
    else {
        # Not this script's job to install them: node and gh come from 0-init-prereqs.bat.
        Write-Host '  node or gh missing - run 0-init-prereqs.bat; using the existing .secrets if any' -ForegroundColor Red
        $null = $failures.Add('plugin key sync (node/gh missing)')
    }
    $keys = @{}
    if (Test-Path -LiteralPath $keysFile) {
        foreach ($l in Get-Content -LiteralPath $keysFile) { if ($l -match '^\s*([A-Z0-9_]+)\s*=\s*(.+?)\s*$') { $keys[$Matches[1]] = $Matches[2] } }
    }
    $setRepoKey = Join-Path $secretsDir 'Set-RepoKey.ps1'
    foreach ($e in (Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json)) {
        $dest = Join-Path $ffxiv $e.folder
        Write-Host "  -- $($e.folder)"
        # key "None": a public reference repo (read by a plugin, never pushed): no token, no Set-RepoKey.
        $public = ([string]$e.key -eq 'None')
        if ($public) { Remove-Item Env:GH_TOKEN -ErrorAction SilentlyContinue }
        else {
            $keyName = 'GH_TOKEN_' + ([string]$e.key).ToUpperInvariant()
            if (-not $keys[$keyName]) { Write-Host "    FAILED: $keyName is not in $keysFile" -ForegroundColor Red; $null = $failures.Add($e.folder); continue }
            $env:GH_TOKEN = $keys[$keyName]
        }
        $isClone = $false
        if (Test-Path -LiteralPath (Join-Path $dest '.git')) {
            # Any remote: a fork's own repo is "fork" once origin points at the original (below).
            foreach ($rn in @(& git -C $dest remote 2>$null)) {
                $ru = (& git -C $dest remote get-url $rn 2>$null)
                if ($ru -and ($ru -replace '\.git$', '') -ieq ($e.url -replace '\.git$', '')) { $isClone = $true }
            }
        }
        if ($isClone) {
            # Full clones (these are worked on): a fast-forward only, local work is never touched.
            $code = Invoke-Git @('-C', $dest, 'pull', '--ff-only')
            if ($code -ne 0) { Write-Host "    pull failed (exit $code); the existing copy is kept as is" -ForegroundColor Yellow }
        }
        else {
            if ((Test-Path -LiteralPath $dest) -and (Get-ChildItem -LiteralPath $dest -Force -ErrorAction SilentlyContinue | Select-Object -First 1)) {
                $aside = "$dest.before-restore-$(Get-Date -Format yyyyMMdd-HHmmss)"
                try { Move-Item -LiteralPath $dest -Destination $aside -ErrorAction Stop; Write-Host "    moved the existing folder to $aside (nothing deleted)" -ForegroundColor Yellow }
                catch { Write-Host "    FAILED: could not move $dest aside: $($_.Exception.Message)" -ForegroundColor Red; $null = $failures.Add($e.folder); continue }
            }
            $parent = Split-Path -Parent $dest
            if (-not (Test-Path -LiteralPath $parent)) { $null = New-Item -ItemType Directory -Path $parent -Force }
            $cloneArgs = @('clone', '--progress', '--config', 'core.longpaths=true')
            if ($e.branch) { $cloneArgs += @('--branch', [string]$e.branch) }
            $code = Invoke-Git ($cloneArgs + @($e.url, $dest))
            if ($code -ne 0) { Write-Host "    FAILED: clone exit $code" -ForegroundColor Red; $null = $failures.Add($e.folder); continue }
        }
        if ($public) { Write-Host '    OK (public, no key)' -ForegroundColor Green; continue }
        # A fork (repos.json "upstream"): the layout its README-FORK.md and ForkWatch expect - origin is the
        # original repository, "fork" is ours (the branch keeps pushing there). Cloned plainly, origin was ours,
        # so ForkWatch compared against our stale copy of upstream's branch, and ICE's Main-Branch was not there
        # at all ("origin/Main-Branch is not in the repository", 2026-11-20).
        if ($e.upstream) {
            $o = (& git -C $dest remote get-url origin 2>$null)
            if (($o -replace '\.git$', '') -ine ([string]$e.upstream -replace '\.git$', '')) {
                $remotes = @(& git -C $dest remote 2>$null)
                if ($remotes -notcontains 'fork') { & git -C $dest remote rename origin fork 2>$null }
                if (@(& git -C $dest remote 2>$null) -contains 'origin') { & git -C $dest remote set-url origin $e.upstream } else { & git -C $dest remote add origin $e.upstream }
            }
            # Verify the layout instead of trusting the three git calls above.
            $o = (& git -C $dest remote get-url origin 2>$null)
            $f = (& git -C $dest remote get-url fork 2>$null)
            if (($o -replace '\.git$', '') -ine ([string]$e.upstream -replace '\.git$', '') -or ($f -replace '\.git$', '') -ine ($e.url -replace '\.git$', '')) {
                Write-Host "    FAILED: remotes are not origin = upstream, fork = ours" -ForegroundColor Red
                $null = $failures.Add("$($e.folder) remotes")
            }
            # --no-recurse-submodules: this fetch exists for the upstream refs (ForkWatch). With the
            # default on-demand recursion git also fetched the submodule commits upstream points at,
            # and a fork whose submodule remote lacks one failed the whole step with
            # "upload-pack: not our ref <sha>" (2026-11-30) - a normal fork divergence, not a broken
            # restore. The checked-out submodules are restored on their own just below.
            $code = Invoke-Git @('-C', $dest, 'fetch', '--quiet', '--tags', '--no-recurse-submodules', 'origin')
            if ($code -ne 0) { Write-Host "    upstream fetch failed (exit $code)" -ForegroundColor Red; $null = $failures.Add("$($e.folder) upstream fetch") }
        }
        # ECommons, PunishLib, the own shared libraries...: without them nothing builds (CS0246, 2026-11-20).
        # The -c credential helper reaches the submodule clones too, so private ones use the same key.
        if (Test-Path -LiteralPath (Join-Path $dest '.gitmodules')) {
            $code = Invoke-Git @('-C', $dest, 'submodule', 'update', '--init', '--recursive')
            if ($code -ne 0) { Write-Host "    submodules failed (exit $code)" -ForegroundColor Red; $null = $failures.Add("$($e.folder) submodules") }
        }
        # Pushes from this clone then use the same key; its output names the account, so it stays out of the log.
        if (Test-Path -LiteralPath $setRepoKey) {
            # Output discarded (it names the account), but the result is checked: "OK" used to be
            # printed whatever Set-RepoKey did.
            $global:LASTEXITCODE = 0
            $keyOk = $true
            try { & $setRepoKey -Repo $dest -Key $e.key *> $null; if (-not $? -or $LASTEXITCODE -ne 0) { $keyOk = $false } }
            catch { $keyOk = $false }
            if ($keyOk) { Write-Host "    OK, tied to key $($e.key)" -ForegroundColor Green }
            else { Write-Host "    cloned, but Set-RepoKey failed - pushes from it will not use key $($e.key)" -ForegroundColor Red; $null = $failures.Add("$($e.folder) key") }
        }
        else { Write-Host "    FAILED: $setRepoKey is missing" -ForegroundColor Red; $null = $failures.Add("$($e.folder) key") }
    }
    Remove-Variable keys
    Restore-DevPluginDlls
}

function Restore-DevPluginDlls {
    $cfgPath = Join-Path $ffxiv 'Profiles\Me\XIVLauncher\dalamudConfig.json'
    if (-not (Test-Path -LiteralPath $cfgPath)) { return }
    Write-Host ""
    Write-Host "== Dalamud dev plugins" -ForegroundColor Cyan
    $jsonFfxiv = $ffxiv.TrimEnd('\').Replace('\', '\\') + '\\'
    # A hashtable, so the regex callbacks (their own scope) can count into it.
    $count = @{ Placed = 0; Repointed = 0 }
    # 1) Every JSON string under an old Documents' Juegos\FFXIV, in the dev plugin paths, the per-plugin
    #    settings keyed by DLL path (DevPluginSettings) and ForkWatch's RepoPath values, now points here.
    foreach ($file in @($cfgPath, (Join-Path $ffxiv 'Profiles\Me\XIVLauncher\pluginConfigs\ForkWatch.json'))) {
        if (-not (Test-Path -LiteralPath $file)) { continue }
        $bytes = [IO.File]::ReadAllBytes($file)
        $bom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
        $text = [IO.File]::ReadAllText($file)
        $before = $count.Repointed
        $text = [regex]::Replace($text, '"[A-Za-z]:\\\\(?:[^"\\]+\\\\)*?Juegos\\\\FFXIV\\\\', {
            param($m)
            if ($m.Value -ne ('"' + $jsonFfxiv)) { $count.Repointed++ }
            return '"' + $jsonFfxiv
        })
        # Same encoding as before; the old account's path only worked through a junction.
        if ($count.Repointed -gt $before) { [IO.File]::WriteAllText($file, $text, (New-Object Text.UTF8Encoding($bom))) }
    }
    # 2) A dev plugin DLL that is missing comes from the prebuilt zip in the plugin repo.
    $text = [IO.File]::ReadAllText($cfgPath)
    foreach ($m in [regex]::Matches($text, '"Path":\s*"[^"]*?\\\\Juegos\\\\FFXIV\\\\([^"]+?\.dll)"')) {
        $rel = $m.Groups[1].Value.Replace('\\', '\')
        $dll = Join-Path $ffxiv $rel
        $name = [IO.Path]::GetFileNameWithoutExtension($dll)
        if (-not (Test-Path -LiteralPath $dll)) {
            # The plugin repo sits in Juegos\FFXIV\<repo> or Juegos\FFXIV\Plugins\<repo>.
            $zip = @(Get-ChildItem -Path (Join-Path $ffxiv "*\plugins\$name\latest.zip"), (Join-Path $ffxiv "*\*\plugins\$name\latest.zip") -ErrorAction SilentlyContinue) | Select-Object -First 1
            if ($zip) {
                try {
                    Add-Type -AssemblyName System.IO.Compression.FileSystem
                    $dir = Split-Path -Parent $dll
                    $null = New-Item -ItemType Directory -Force -Path $dir
                    [IO.Compression.ZipFile]::ExtractToDirectory($zip.FullName, $dir)
                }
                catch { Write-Host "    $name : extract failed: $($_.Exception.Message)" -ForegroundColor Red }
                # Verify the DLL Dalamud will load is there, not that the extract call returned.
                if (Test-Path -LiteralPath $dll) { Write-Host "    $name : extracted from $($zip.FullName)" -ForegroundColor Green; $count.Placed++ }
                else { Write-Host "    $name : $dll is still missing after the extract" -ForegroundColor Red; $null = $failures.Add("dev plugin $name") }
            }
            else {
                Write-Host "    $name : no DLL and no prebuilt zip - build it from its repo" -ForegroundColor Red
                $null = $failures.Add("dev plugin $name (no DLL, no prebuilt zip)")
            }
        }
    }
    Write-Host "  dev plugins: $($count.Placed) DLL(s) placed, $($count.Repointed) path(s) re-pointed at $ffxiv"
}

# installedPlugins is not in the XIVLauncher backup (binaries), so after a format Me had none of its ~150
# plugins (2026-11-20). Dalamud's collections still name each one with its WorkingPluginId: every plugin in
# DefaultProfile / SavedProfiles that is not a dev plugin is installed the way Dalamud installs it - the
# repo's zip in installedPlugins\<Name>\<version>\ plus its LocalPluginManifest (<Name>.json) carrying the
# same WorkingPluginId, so the collections recognise it. Official repo first, then the enabled third-party
# repos in config order; the testing build when the plugin is opted into testing and it is newer.
# A plugin no repo has any more, or a download the server refuses, is reported, not fatal.
# Dalamud (Newtonsoft) reads repo lists that Windows PowerShell 5.1's ConvertFrom-Json refuses: a BOM
# (Koenari), trailing commas (AshPluggyRepo), "Invalid JSON primitive" (yomishino). BOM and trailing commas are
# cleaned here; anything else goes through PowerShell 7 (step 2 installs it), which reads them all.
function ConvertFrom-RepoJson {
    param([string]$Text)
    $Text = $Text.TrimStart([char]0xFEFF)
    try { return ($Text | ConvertFrom-Json) } catch { }
    $clean = [regex]::Replace($Text, ',(\s*[\]}])', '$1')
    try { return ($clean | ConvertFrom-Json) } catch { }
    $pwsh = Get-Command pwsh -ErrorAction SilentlyContinue
    if ($pwsh) {
        $file = [IO.Path]::GetTempFileName()
        try {
            [IO.File]::WriteAllText($file, $Text, (New-Object Text.UTF8Encoding($false)))
            $out = & $pwsh.Source -NoProfile -NonInteractive -Command "Get-Content -LiteralPath '$file' -Raw | ConvertFrom-Json | ConvertTo-Json -Depth 20 -Compress"
            if ($LASTEXITCODE -eq 0 -and $out) { return (($out -join "`n") | ConvertFrom-Json) }
        } finally { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
    }
    throw 'unreadable repo list'
}

function Restore-DalamudPlugins {
    $xl = Join-Path $ffxiv 'Profiles\Me\XIVLauncher'
    $cfgPath = Join-Path $xl 'dalamudConfig.json'
    if (-not (Test-Path -LiteralPath $cfgPath)) { return }
    Write-Host ""
    Write-Host "== Dalamud plugins of Me's collections" -ForegroundColor Cyan
    $ProgressPreference = 'SilentlyContinue'
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $cfg = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    $dev = @($cfg.DevPluginLoadLocations.'$values' | ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_.Path) })
    $optIn = @($cfg.PluginTestingOptIns.'$values' | ForEach-Object { $_.InternalName })
    $want = [ordered]@{}
    foreach ($prof in @($cfg.DefaultProfile) + @($cfg.SavedProfiles.'$values')) {
        foreach ($pl in @($prof.Plugins.'$values')) {
            if ($pl -and $pl.InternalName -and -not $want.Contains($pl.InternalName) -and $dev -notcontains $pl.InternalName) { $want[$pl.InternalName] = $pl.WorkingPluginId }
        }
    }
    $sources = @('https://kamori.goats.dev/Plugin/PluginMaster') + @($cfg.ThirdRepoList.'$values' | Where-Object { $_.IsEnabled } | ForEach-Object { $_.Url })
    $index = @{}
    foreach ($s in $sources) {
        try {
            $resp = Invoke-WebRequest -Uri $s -UseBasicParsing -TimeoutSec 60 -Headers @{ 'User-Agent' = 'Dalamud' }
            # 5.1 hands a non-text content type (playersync.io) back as byte[]: decode it, never [string] it.
            $body = if ($resp.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($resp.Content) } else { [string]$resp.Content }
            $items = ConvertFrom-RepoJson $body
        }
        catch { Write-Host "    repo unreachable: $s" -ForegroundColor Red; $null = $failures.Add("plugin repo unreachable: $s"); continue }
        foreach ($m in @($items)) { if ($m.InternalName -and -not $index.ContainsKey($m.InternalName)) { $index[$m.InternalName] = @{ Repo = $s; M = $m } } }
    }
    $dest = Join-Path $xl 'installedPlugins'
    $tmp = Join-Path $env:TEMP 'pcsetup-dalamud-plugins'
    $null = New-Item -ItemType Directory -Force -Path $dest, $tmp
    $installed = 0; $present = 0; $notFound = @(); $failed = @()
    foreach ($name in $want.Keys) {
        if (-not $index.ContainsKey($name)) { $notFound += $name; continue }
        $m = $index[$name].M; $repo = $index[$name].Repo
        $testing = $false
        if (($optIn -contains $name) -and $m.TestingAssemblyVersion -and $m.DownloadLinkTesting) {
            try { $testing = ([version]$m.TestingAssemblyVersion -gt [version]$m.AssemblyVersion) } catch { }
        }
        if (-not $m.DownloadLinkInstall -and $m.DownloadLinkTesting) { $testing = $true }
        if ($testing) { $ver = $m.TestingAssemblyVersion; $url = $m.DownloadLinkTesting } else { $ver = $m.AssemblyVersion; $url = $m.DownloadLinkInstall }
        $dir = Join-Path (Join-Path $dest $name) $ver
        if (Test-Path -LiteralPath (Join-Path $dir "$name.json")) { $present++; continue }
        $zip = Join-Path $tmp "$name.zip"
        try {
            Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing -TimeoutSec 300 -Headers @{ 'User-Agent' = 'Dalamud' }
            $null = New-Item -ItemType Directory -Force -Path $dir
            Expand-Archive -LiteralPath $zip -DestinationPath $dir -Force
            $local = [ordered]@{}
            foreach ($prop in $m.PSObject.Properties) { $local[$prop.Name] = $prop.Value }
            $local['AssemblyVersion'] = $ver
            $local['InstalledFromUrl'] = if ($repo -like '*kamori.goats.dev*') { 'OFFICIAL' } else { $repo }
            $local['WorkingPluginId'] = $want[$name]
            $local['Disabled'] = $false
            $local['Testing'] = $testing
            $local['ScheduledForDeletion'] = $false
            [IO.File]::WriteAllText((Join-Path $dir "$name.json"), ($local | ConvertTo-Json -Depth 10), (New-Object Text.UTF8Encoding($false)))
            # Dalamud loads <dir>\<Name>.dll next to its manifest: both must be there.
            if (-not (Test-Path -LiteralPath (Join-Path $dir "$name.dll"))) { throw "$name.dll is not in the downloaded package" }
            $installed++
        }
        catch { $failed += "$name ($($_.Exception.Message))" }
        finally { Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue }
    }
    $color = if ($failed.Count) { 'Red' } else { 'Green' }
    Write-Host "  plugins: $installed installed, $present already there, $($notFound.Count) in no repo, $($failed.Count) failed" -ForegroundColor $color
    # A plugin that no repo lists any more cannot be installed by anyone - a note, not a failure.
    if ($notFound.Count) { Write-Host "    in no repo any more (nothing can install them): $($notFound -join ', ')" -ForegroundColor Yellow }
    foreach ($f in $failed) { Write-Host "    failed: $f" -ForegroundColor Red; $null = $failures.Add("plugin $(($f -split ' ')[0])") }
}

# Privacy. C:\MINION sits at the drive root, where C:\ hands Authenticated Users Modify and Users Read
# to everything created below it: every account on the PC could read (and change) it. It gets the
# same protected ACL 5-move-profile-folders.bat gives the profile base: SYSTEM, Administrators and
# this account, full control, inherited by everything inside, nothing inherited from C:\. SIDs, never
# names (localized). Setting it on the folder makes Windows re-apply inheritance to every file below.
$script:PrivateSids = @('S-1-5-18', 'S-1-5-32-544', [Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
# OWNER RIGHTS / CREATOR OWNER only ever reach the owner.
$script:OwnerSids = @('S-1-3-4', 'S-1-3-0')
# Everyone, Authenticated Users, Users, Interactive, Anonymous, Local, Guests.
$script:BroadSids = @('S-1-1-0', 'S-1-5-11', 'S-1-5-32-545', 'S-1-5-4', 'S-1-5-7', 'S-1-2-0', 'S-1-5-32-546')

function Get-PrivateFolderProblem {
    # What keeps $Path from being private, as text (nothing = private). Collect with @(...).
    param([string]$Path)
    try { $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop } catch { return "cannot read the ACL of $Path" }
    $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
    if (-not $acl.AreAccessRulesProtected) { "$Path still inherits from its parent" }
    foreach ($r in $rules) {
        $sid = $r.IdentityReference.Value
        if ($r.AccessControlType -eq 'Allow' -and $script:PrivateSids -notcontains $sid -and $script:OwnerSids -notcontains $sid) { "$Path grants $sid" }
    }
    $full = [Security.AccessControl.FileSystemRights]::FullControl
    foreach ($sid in $script:PrivateSids) {
        $ok = @($rules | Where-Object { $_.IdentityReference.Value -eq $sid -and $_.AccessControlType -eq 'Allow' -and -not $_.IsInherited -and (($_.FileSystemRights -band $full) -eq $full) -and (([int]$_.InheritanceFlags -band 3) -eq 3) -and ([int]$_.PropagationFlags -eq 0) })
        if ($ok.Count -eq 0) { "$Path gives $sid no full control inherited by files and subfolders" }
    }
}

function Set-PrivateFolder {
    # Check -> act -> verify. Records a failure under $Name when the folder does not end up private.
    param([string]$Path, [string]$Name)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    if (@(Get-PrivateFolderProblem $Path).Count -eq 0) { Write-Host "  $Path is private" -ForegroundColor Green; return }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $sec = New-Object System.Security.AccessControl.DirectorySecurity
        $sec.SetAccessRuleProtection($true, $false)
        foreach ($sid in $script:PrivateSids) {
            $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule((New-Object System.Security.Principal.SecurityIdentifier($sid)), [Security.AccessControl.FileSystemRights]::FullControl, 'ContainerInherit, ObjectInherit', 'None', 'Allow')))
        }
        # Only the DACL is written; the owner stays as it is.
        [IO.Directory]::SetAccessControl($Path, $sec)
    }
    catch { Write-Host "  setting the ACL on $Path failed: $($_.Exception.Message)" -ForegroundColor Red }
    $left = @(Get-PrivateFolderProblem $Path)
    if ($left.Count -eq 0) { Write-Host ("  {0} made private (SYSTEM, Administrators, {1}) in {2:N0} s" -f $Path, $env:USERNAME, $sw.Elapsed.TotalSeconds) -ForegroundColor Green }
    else { foreach ($p in $left) { Write-Host "  $p" -ForegroundColor Red }; $null = $failures.Add("$Name (not private)") }
}

function Confirm-InheritsPrivacy {
    # A destination under Documents must take its ACL from the (private) Documents, which belongs to
    # 5-move-profile-folders.bat: a protected ACL is switched back to inheriting (its explicit entries
    # are kept) and explicit broad entries are removed. Broad entries that come FROM Documents are
    # script 5's to fix, so they are a failure that points there.
    param([string]$Path, [string]$Name)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    try {
        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
        $changed = $false
        if ($acl.AreAccessRulesProtected) { $acl.SetAccessRuleProtection($false, $true); $changed = $true }
        foreach ($r in @($acl.GetAccessRules($true, $false, [Security.Principal.SecurityIdentifier]))) {
            if ($script:BroadSids -contains $r.IdentityReference.Value) { $acl.RemoveAccessRuleSpecific($r); $changed = $true }
        }
        if ($changed) { [IO.Directory]::SetAccessControl($Path, $acl); Write-Host "  $Path now inherits from Documents" -ForegroundColor Yellow }
        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    }
    catch { Write-Host "  cannot check the ACL of ${Path}: $($_.Exception.Message)" -ForegroundColor Red; $null = $failures.Add("$Name (ACL unreadable)"); return }
    $broad = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | Where-Object { $_.AccessControlType -eq 'Allow' -and $script:BroadSids -contains $_.IdentityReference.Value })
    if ($acl.AreAccessRulesProtected) { Write-Host "  $Path still does not inherit from Documents" -ForegroundColor Red; $null = $failures.Add("$Name (ACL)") }
    elseif ($broad.Count -gt 0) {
        Write-Host "  $Path is readable by other accounts ($(@($broad | ForEach-Object { $_.IdentityReference.Value } | Select-Object -Unique) -join ', ')), inherited from Documents - run 5-move-profile-folders.bat, which makes the profile private" -ForegroundColor Red
        $null = $failures.Add("$Name (Documents not private: run 5-move-profile-folders.bat)")
    }
}

$failures = New-Object System.Collections.ArrayList
try {
    foreach ($r in $repos) {
        $url = "https://github.com/vaoan/$($r.Name).git"
        $dest = $r.Dest
        Write-Host ""
        Write-Host "== $($r.Name) -> $dest" -ForegroundColor Cyan
        $isClone = $false
        if (Test-Path -LiteralPath (Join-Path $dest '.git')) {
            $origin = (& git -C $dest remote get-url origin 2>$null)
            $isClone = ($origin -and ($origin.TrimEnd('/') -replace '\.git$', '') -ieq ($url -replace '\.git$', ''))
        }
        if ($isClone) {
            # An interrupted clone leaves .git with the right origin but no commit checked out.
            & git -C $dest rev-parse --verify --quiet HEAD *> $null
            if ($LASTEXITCODE -ne 0) {
                Write-Host '  an earlier clone was interrupted; resuming it'
                $code = Invoke-Git @('-C', $dest, 'fetch', '--progress', '--depth', '1', 'origin', $r.Branch)
                # No -f: a file in the way stops the checkout instead of being overwritten.
                if ($code -eq 0) { $code = Invoke-Git @('-C', $dest, 'checkout', '-B', $r.Branch, 'FETCH_HEAD') }
                if ($code -ne 0) { Write-Host "  FAILED: resume exit $code" -ForegroundColor Red; $null = $failures.Add($r.Name) } else { Write-Host '  OK (resumed)' -ForegroundColor Green }
                continue
            }
            Write-Host '  already restored; fast-forwarding'
            $code = Invoke-Git @('-C', $dest, 'pull', '--ff-only', '--depth', '1')
            if ($code -ne 0) { Write-Host "  pull failed (exit $code); the existing copy is kept as is" -ForegroundColor Yellow }
            continue
        }
        $notEmpty = (Test-Path -LiteralPath $dest) -and (Get-ChildItem -LiteralPath $dest -Force -ErrorAction SilentlyContinue | Select-Object -First 1)
        if ($notEmpty) {
            # Moved aside, never deleted. Seen on 2026-11-19: the game's boot updater had already
            # created FFXIV_BOOT.cfg and downloads\ in the FFXIVConfig folder, so the restore stopped.
            $aside = "$dest.before-restore-$(Get-Date -Format yyyyMMdd-HHmmss)"
            try { Move-Item -LiteralPath $dest -Destination $aside -ErrorAction Stop; Write-Host "  $dest had other files; moved them to $aside (nothing deleted)" -ForegroundColor Yellow }
            catch { Write-Host "  FAILED: $dest has files, is not a clone of $($r.Name), and could not be moved aside: $($_.Exception.Message)" -ForegroundColor Red; $null = $failures.Add($r.Name); continue }
        }
        $parent = Split-Path -Parent $dest
        if (-not (Test-Path -LiteralPath $parent)) { $null = New-Item -ItemType Directory -Path $parent -Force }
        $started = Get-Date
        $code = Invoke-Git @('clone', '--progress', '--depth', '1', '--single-branch', '--branch', $r.Branch, '--config', 'core.longpaths=true', $url, $dest)
        $secs = [int]((Get-Date) - $started).TotalSeconds
        $files = @(Get-ChildItem -LiteralPath $dest -Force -ErrorAction SilentlyContinue).Count
        if ($code -ne 0 -or $files -lt 2) {
            Write-Host "  FAILED: clone exit $code ($secs s)" -ForegroundColor Red
            $null = $failures.Add($r.Name)
        }
        else {
            Write-Host ("  OK in {0} s ({1:N2} GB)" -f $secs, ((Get-ChildItem -LiteralPath $dest -Recurse -Force -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum / 1GB)) -ForegroundColor Green
        }
    }
    # Privacy of what was restored: C:\MINION gets its own private ACL (nothing above it is private),
    # the Documents destinations inherit from the private profile.
    Write-Host ""
    Write-Host "== privacy of the restored folders" -ForegroundColor Cyan
    foreach ($r in $repos) {
        if ($r.Dest -like "$($docs.TrimEnd('\'))\*") { Confirm-InheritsPrivacy -Path $r.Dest -Name $r.Name }
        else { Set-PrivateFolder -Path $r.Dest -Name $r.Name }
    }
    if ($doPlugins) { Restore-PluginRepos; Restore-DalamudPlugins }
}
finally {
    Remove-Item Env:GH_TOKEN -ErrorAction SilentlyContinue
}

Write-Host ""
if ($script:docsVarWrong) { $null = $failures.Add('PCSETUP_DOCUMENTS (run 5-move-profile-folders.bat)') }
if ($failures.Count -gt 0) { Write-Host "FFXIV restore finished with failures: $($failures -join ', ')" -ForegroundColor Red; exit 1 }
Write-Host 'FFXIV profiles restored.' -ForegroundColor Green
exit 0
