# Win11Debloat for 11-setup-win11debloat.bat and 99-remove-windows-ai.bat, without its launcher.
# Dot-sourced (after status-line.ps1) by the scripts those .bat files generate; a library, so no
# elevation block of its own - the callers are elevated.
#
# Why not `irm https://debloat.raphi.re/` (Get.ps1) any more, measured 2026-11-29 on 2026.10.30:
# - On a failed GitHub download or a checksum mismatch it waits on `Read-Host "Press enter to
#   exit..."`. In the unattended online run nobody presses it: the whole setup stops there.
# - It runs `Clear-Host` (our console, with everything the run printed, is wiped) and then starts
#   Win11Debloat in a NEW window, so none of its output reached C:\PCSetup-logs - only its own
#   transcript in %LOCALAPPDATA%\Win11Debloat\Logs said what happened.
# - Win11Debloat exits 0 whatever happens, and the callers only counted Appx packages: a policy
#   that did not apply (Recall, Click to Do, the Paint/Notepad/Edge AI switches) was never seen.
#
# So: the release's Win11Debloat.zip is downloaded here and checked against the release's own
# SHA256SUMS (what Get.ps1 does), Win11Debloat.ps1 runs in this console behind the status line
# with Clear-Host stubbed out and its output in the commands log, and every requested option is
# verified against the .reg file Win11Debloat imports for it (Config\Features.json maps option ->
# Regfiles\<file>), so the check follows upstream instead of a list kept by hand.

function Get-Win11Debloat {
    # Downloads + verifies + extracts the latest release on every call (760 KB). A folder left by an
    # earlier call is not trusted - its hash was checked once, its files could have changed since.
    # Returns the folder holding Win11Debloat.ps1, or $null after three failed attempts (never prompts).
    param([string]$WorkRoot = (Join-Path $env:TEMP 'PCSetup-Win11Debloat'))
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            $rel = Invoke-RestMethod -Uri 'https://api.github.com/repos/Raphire/Win11Debloat/releases/latest' -UseBasicParsing -TimeoutSec 60 -Headers @{ 'User-Agent' = 'PCSetup' }
            $tag = [string]$rel.tag_name
            if ($tag -notmatch '^[\w.\-]+$') { throw "unexpected release tag '$tag'" }
            $dest = Join-Path $WorkRoot $tag

            $zipAsset = @($rel.assets | Where-Object { $_.name -ceq 'Win11Debloat.zip' }) | Select-Object -First 1
            $sumAsset = @($rel.assets | Where-Object { $_.name -ceq 'SHA256SUMS' }) | Select-Object -First 1
            if (-not $zipAsset -or -not $sumAsset) { throw "release $tag does not publish Win11Debloat.zip and SHA256SUMS" }

            $null = New-Item -ItemType Directory -Path $WorkRoot -Force
            $zip = Join-Path $WorkRoot "$tag.zip"
            $wc = New-Object Net.WebClient
            $wc.Headers['User-Agent'] = 'PCSetup'
            $sums = $wc.DownloadString($sumAsset.browser_download_url)
            $wc.DownloadFile($zipAsset.browser_download_url, $zip)

            $expected = $null
            foreach ($line in ($sums -split "`r?`n")) {
                if ($line -match '^([0-9a-fA-F]{64})\s+\*?(.+?)\s*$' -and $Matches[2] -ceq 'Win11Debloat.zip') { $expected = $Matches[1] }
            }
            if (-not $expected) { throw 'SHA256SUMS does not list Win11Debloat.zip' }
            $actual = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
            if ($actual -ine $expected) { Remove-Item -LiteralPath $zip -Force; throw "Win11Debloat.zip does not match the release checksum ($actual)" }

            $tmp = "$dest.extract"
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force }
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            [IO.Compression.ZipFile]::ExtractToDirectory($zip, $tmp)
            Remove-Item -LiteralPath $zip -Force
            # The archive has one top folder (Win11Debloat-<tag>); the root is wherever Win11Debloat.ps1 is.
            $main = Get-ChildItem -LiteralPath $tmp -Recurse -Filter 'Win11Debloat.ps1' -File | Sort-Object { $_.FullName.Length } | Select-Object -First 1
            if (-not $main) { throw 'Win11Debloat.ps1 is not in the release archive' }
            if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Recurse -Force }
            Move-Item -LiteralPath $main.DirectoryName -Destination $dest
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
            Write-Host "Win11Debloat $tag downloaded and verified (SHA-256 matches the release)." -ForegroundColor DarkGray
            return $dest
        }
        catch {
            Write-Host "Win11Debloat download attempt $attempt of 3 failed: $($_.Exception.Message)" -ForegroundColor Yellow
            if ($attempt -lt 3) { Start-Sleep -Seconds (5 * $attempt) }
        }
    }
    return $null
}

function Invoke-Win11Debloat {
    # Runs Win11Debloat.ps1 -Silent with $Arguments in this console (status line, output captured
    # to the commands log) and echoes its "> step" lines and anything that looks like an error.
    # Returns the Invoke-CommandWithStatus result.
    param([Parameter(Mandatory)][string]$Root, [string[]]$Arguments = @(), [string]$Label = 'Running Win11Debloat')
    $ps1 = Join-Path $Root 'Win11Debloat.ps1'
    $argText = ($Arguments | ForEach-Object { if ($_ -match '^-\w+$') { $_ } else { "'" + ($_ -replace "'", "''") + "'" } }) -join ' '
    # Clear-Host is a plain function in Windows PowerShell 5.1; a global one with the same name wins,
    # so Win11Debloat's Clear-Host no longer wipes the shared console.
    $command = "function global:Clear-Host {}; `$ProgressPreference = 'SilentlyContinue'; & '$($ps1 -replace "'", "''")' $argText -Silent; exit `$LASTEXITCODE"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $r = Invoke-CommandWithStatus -Label $Label -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded)
    foreach ($line in @(("$($r.Output)`n$($r.Error)") -split "`r?`n")) {
        if ($line -match '^\s*>\s') { Write-Host "  $($line.Trim())" -ForegroundColor DarkGray }
        elseif ($line -match '(?i)\b(error|failed|unable|exception|denied)\b' -and $line -notmatch '(?i)scheduled task .* not found|TerminatingError\(Get-ScheduledTask\)') { Write-Host "  $($line.Trim())" -ForegroundColor Yellow }
    }
    return $r
}

function Get-RegistryValueState {
    # @{ Exists; Value } for HKEY_...\path + value name ('' = default value), read without expanding.
    param([string]$Key, [string]$Name)
    $hive, $sub = $Key -split '\\', 2
    $root = switch ($hive.ToUpperInvariant()) {
        'HKEY_CURRENT_USER'  { [Microsoft.Win32.Registry]::CurrentUser }
        'HKEY_LOCAL_MACHINE' { [Microsoft.Win32.Registry]::LocalMachine }
        'HKEY_CLASSES_ROOT'  { [Microsoft.Win32.Registry]::ClassesRoot }
        'HKEY_USERS'         { [Microsoft.Win32.Registry]::Users }
        default { $null }
    }
    if (-not $root) { return @{ Exists = $false; Value = $null; KeyExists = $false } }
    $k = $root.OpenSubKey([string]$sub)
    if (-not $k) { return @{ Exists = $false; Value = $null; KeyExists = $false } }
    try {
        $exists = @($k.GetValueNames()) -contains $Name
        $value = if ($exists) { $k.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) } else { $null }
        return @{ Exists = $exists; Value = $value; KeyExists = $true }
    }
    finally { $k.Close() }
}

function Get-RegFileMismatch {
    # Every dword/string/deletion in a .reg file that the live registry does not match, as text.
    # hex:/hex(n): values are not compared (none of the AI or default options use them for state).
    # -UserHiveMount: the Sysprep .reg files write HKEY_USERS\Default\... (the Default user's hive as
    # Win11Debloat mounts it); with this set those keys are read under HKEY_USERS\<mount>\ instead.
    param([Parameter(Mandatory)][string]$Path, [string]$UserHiveMount = '')
    $out = New-Object System.Collections.Generic.List[string]
    $key = $null
    foreach ($raw in ([IO.File]::ReadAllText($Path) -split "`r?`n")) {
        $line = $raw.Trim()
        if (-not $line -or $line.StartsWith(';') -or $line.StartsWith('Windows Registry Editor')) { continue }
        if ($line -match '^\[(-?)(HKEY_[^\]]+)\]$') {
            $key = $Matches[2]
            if ($UserHiveMount -and $key.StartsWith('HKEY_USERS\Default\', [StringComparison]::OrdinalIgnoreCase)) {
                $key = "HKEY_USERS\$UserHiveMount\" + $key.Substring('HKEY_USERS\Default\'.Length)
            }
            if ($Matches[1] -eq '-') {
                if ((Get-RegistryValueState $key '__pcsetup_probe__').KeyExists) { $out.Add("$key should not exist") }
                $key = $null
            }
            continue
        }
        if (-not $key) { continue }
        if ($line -notmatch '^(@|"((?:[^"\\]|\\.)*)")=(.*)$') { continue }
        $name = if ($Matches[1] -eq '@') { '' } else { $Matches[2] -replace '\\(.)', '$1' }
        $data = $Matches[3]
        $state = Get-RegistryValueState $key $name
        $label = "$key\$(if ($name) { $name } else { '(default)' })"
        if ($data -eq '-') {
            if ($state.Exists) { $out.Add("$label should be absent") }
        }
        elseif ($data -match '^dword:([0-9a-fA-F]{8})$') {
            $want = [Convert]::ToUInt32($Matches[1], 16)
            # 0xFFFFFFFFL, not 0xFFFFFFFF: in PowerShell the latter is the Int32 -1, so a DWORD with the
            # high bit set (read back as a negative Int32) stayed negative and [uint32] threw - the
            # whole check died instead of comparing. A value of another type (REG_SZ, REG_BINARY
            # where a DWORD belongs) is a mismatch, not an exception.
            $have = $null
            if ($state.Exists) { try { $have = [uint32]([int64]$state.Value -band 0xFFFFFFFFL) } catch { $have = "$($state.Value)" } }
            if ($have -ne $want) { $out.Add("$label = $(if ($state.Exists) { $have } else { 'missing' }), expected $want") }
        }
        elseif ($data -match '^"((?:[^"\\]|\\.)*)"$') {
            $want = $Matches[1] -replace '\\(.)', '$1'
            if (-not $state.Exists -or [string]$state.Value -ne $want) { $out.Add("$label = $(if ($state.Exists) { "'$($state.Value)'" } else { 'missing' }), expected '$want'") }
        }
    }
    # Plain return (unrolled): callers collect with @(...), the repo's 5.1 rule. A `, $array`
    # return wrapped in @() becomes ONE element holding the whole array - Count said 1 for 3.
    return $out.ToArray()
}

function Test-Win11DebloatFeature {
    # Verifies options against the registry: for each FeatureId, Features.json names the .reg file
    # Win11Debloat imports, and every value in it must now be in place. Options for another Windows
    # build (MinVersion/MaxVersion) and options with no .reg file are skipped, as Win11Debloat skips
    # them. Returns the mismatches as "<FeatureId>: <detail>" strings (none = all applied); collect
    # with @(...).
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string[]]$FeatureId)
    $features = @((Get-Content -LiteralPath (Join-Path $Root 'Config\Features.json') -Raw | ConvertFrom-Json).Features)
    $build = [Environment]::OSVersion.Version.Build
    $bad = New-Object System.Collections.Generic.List[string]
    foreach ($id in $FeatureId) {
        $f = $features | Where-Object { $_.FeatureId -eq $id } | Select-Object -First 1
        if (-not $f) { $bad.Add("${id}: not an option in this Win11Debloat release"); continue }
        if (-not $f.RegistryKey) { continue }
        if ($f.MinVersion -and $build -lt [int]$f.MinVersion) { continue }
        if ($f.MaxVersion -and $build -gt [int]$f.MaxVersion) { continue }
        $reg = Join-Path $Root "Regfiles\$($f.RegistryKey)"
        if (-not (Test-Path -LiteralPath $reg)) { $bad.Add("${id}: $($f.RegistryKey) is missing from the release"); continue }
        foreach ($m in @(Get-RegFileMismatch -Path $reg)) { $bad.Add("${id}: $m") }
    }
    return $bad.ToArray()
}

# The Windows AI options are 99-remove-windows-ai.bat's job, and only its job: script 11 removes
# them from its defaults (four of them - Copilot, Recall, Click to Do, the AI service - are in
# Win11Debloat's -RunDefaults set, so both scripts used to apply them). One list, used by both.
$script:Win11DebloatAiOptions = @('DisableCopilot', 'DisableRecall', 'DisableClickToDo', 'DisableAISvcAutoStart', 'DisablePaintAI', 'DisableNotepadAI', 'DisableEdgeAI')

function Get-Win11DebloatUncheckedFeature {
    # The options among $FeatureId that Test-Win11DebloatFeature cannot check because Win11Debloat
    # applies them with no .reg file (a restore point, the Store search database, removing widget
    # packages). Callers name them instead of counting them as verified. Collect with @(...).
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string[]]$FeatureId)
    $features = @((Get-Content -LiteralPath (Join-Path $Root 'Config\Features.json') -Raw | ConvertFrom-Json).Features)
    $out = foreach ($id in $FeatureId) {
        $f = $features | Where-Object { $_.FeatureId -eq $id } | Select-Object -First 1
        if ($f -and -not $f.RegistryKey) { $id }
    }
    return @($out)
}

# NEW ACCOUNTS. Every option above reaches only the account that runs the setup (HKCU) plus the
# machine-wide policies. Win11Debloat's -Sysprep mode applies the same options to the Default user
# profile instead (C:\Users\Default\NTUSER.DAT, the template every new account is copied from): it
# loads that hive as HKEY_USERS\Default, imports Regfiles\Sysprep\<file> (the same values with
# HKEY_USERS\Default paths; the HKLM parts are identical), and unloads it again. Read in 2026.10.30:
# Import-RegistryFile -> Invoke-WithTargetUserHive (reg load / reg unload in a finally), no Explorer
# restart, no app removal unless -RemoveApps is passed. Only registry-backed options are sent there;
# the others (restore point, Store search database, widget packages) are machine-wide or per-account
# work that -Sysprep would do differently, so they are left to the normal pass.

function Get-Win11DebloatSysprepFeature {
    # The options among $FeatureId that the -Sysprep pass applies and Test-Win11DebloatDefaultUserFeature
    # can check: a .reg file with a Sysprep twin, supported on this build. Collect with @(...).
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string[]]$FeatureId)
    $features = @((Get-Content -LiteralPath (Join-Path $Root 'Config\Features.json') -Raw | ConvertFrom-Json).Features)
    $build = [Environment]::OSVersion.Version.Build
    $out = foreach ($id in $FeatureId) {
        $f = $features | Where-Object { $_.FeatureId -eq $id } | Select-Object -First 1
        if (-not $f -or -not $f.RegistryKey) { continue }
        if ($f.MinVersion -and $build -lt [int]$f.MinVersion) { continue }
        if ($f.MaxVersion -and $build -gt [int]$f.MaxVersion) { continue }
        if (Test-Path -LiteralPath (Join-Path $Root "Regfiles\Sysprep\$($f.RegistryKey)")) { $id }
    }
    return @($out)
}

function Get-DefaultUserHivePath {
    # NTUSER.DAT of the Default profile, from ProfileList (normally C:\Users\Default\NTUSER.DAT).
    $dir = (Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList' -Name Default -ErrorAction SilentlyContinue).Default
    if (-not $dir) { $dir = Join-Path $env:SystemDrive 'Users\Default' }
    return (Join-Path ([Environment]::ExpandEnvironmentVariables($dir)) 'NTUSER.DAT')
}

function Test-Win11DebloatDefaultUserFeature {
    # Verifies the -Sysprep pass: loads the Default user's hive under HKEY_USERS\PCSetupDefault, checks
    # every value of each option's Regfiles\Sysprep\<file> there, and unloads it in a finally. Returns
    # mismatches as "<FeatureId> (new accounts): <detail>" strings, or one line saying the hive could
    # not be read (a check that could not run is a failure, not a pass). Collect with @(...).
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string[]]$FeatureId)
    $features = @((Get-Content -LiteralPath (Join-Path $Root 'Config\Features.json') -Raw | ConvertFrom-Json).Features)
    $hive = Get-DefaultUserHivePath
    $mount = 'PCSetupDefault'
    $loadedHere = $false
    $bad = New-Object System.Collections.Generic.List[string]
    # A hive still mounted (ours from an interrupted run, or HKU\Default that Win11Debloat failed to
    # unload) is used and then unloaded too: while NTUSER.DAT is loaded, Windows cannot copy it into
    # a new account's profile.
    $probe = [Microsoft.Win32.Registry]::Users.OpenSubKey($mount)
    if (-not $probe) { $probe = [Microsoft.Win32.Registry]::Users.OpenSubKey('Default'); if ($probe) { $mount = 'Default' } }
    if ($probe) { $probe.Close(); $loadedHere = $true }
    else {
        if (-not (Test-Path -LiteralPath $hive)) { return @("Default user hive $hive is missing; new accounts were not checked") }
        $null = & reg.exe load "HKU\$mount" $hive 2>&1
        if ($LASTEXITCODE -ne 0) { return @("could not load the Default user hive $hive (reg load exit $LASTEXITCODE); new accounts were not checked") }
        $loadedHere = $true
    }
    try {
        foreach ($id in $FeatureId) {
            $f = $features | Where-Object { $_.FeatureId -eq $id } | Select-Object -First 1
            if (-not $f -or -not $f.RegistryKey) { continue }
            $reg = Join-Path $Root "Regfiles\Sysprep\$($f.RegistryKey)"
            if (-not (Test-Path -LiteralPath $reg)) { continue }
            foreach ($m in @(Get-RegFileMismatch -Path $reg -UserHiveMount $mount)) { $bad.Add("$id (new accounts): $m") }
        }
    }
    finally {
        if ($loadedHere) {
            # Every key handle above is closed (Get-RegistryValueState); collect so none is pending.
            [GC]::Collect(); [GC]::WaitForPendingFinalizers()
            for ($i = 1; $i -le 5; $i++) {
                $null = & reg.exe unload "HKU\$mount" 2>&1
                if ($LASTEXITCODE -eq 0) { break }
                Start-Sleep -Seconds 1
            }
            if ($LASTEXITCODE -ne 0) { $bad.Add("HKEY_USERS\$mount could not be unloaded (reg unload exit $LASTEXITCODE); unload it by hand: reg unload HKU\$mount") }
        }
    }
    return $bad.ToArray()
}

# Apps another script installs on purpose. Win11Debloat's default app list ("-Apps Default",
# Config\Apps.json SelectedByDefault) includes SpotifyAB.SpotifyMusic - the Store Spotify that
# 2-setup-windows.bat installs (its own installer refuses to run elevated). Script 11 ran after
# script 2 and uninstalled it on 2026-12-01. Script 11 now passes the default list as explicit ids
# without these, never 'Default'. Add a row here when a script installs a Store app from that list.
$script:Win11DebloatKeepApps = @('SpotifyAB.SpotifyMusic')

function Get-Win11DebloatDefaultApps {
    # Win11Debloat's default app ids (Config\Apps.json, SelectedByDefault) minus $Win11DebloatKeepApps.
    # An entry with several AppIds is kept whole if any of them is kept. Collect with @(...).
    param([Parameter(Mandatory)][string]$Root)
    $apps = @((Get-Content -LiteralPath (Join-Path $Root 'Config\Apps.json') -Raw | ConvertFrom-Json).Apps)
    $out = foreach ($a in $apps) {
        if (-not $a.SelectedByDefault) { continue }
        $ids = @($a.AppId | ForEach-Object { [string]$_ } | Where-Object { $_ })
        if (@($ids | Where-Object { $script:Win11DebloatKeepApps -contains $_ }).Count -gt 0) { continue }
        $ids
    }
    return @($out | Select-Object -Unique)
}

function Get-Win11DebloatDefaultFeatures {
    # The option ids -RunDefaults applies (Config\DefaultSettings.json, Value = true); collect with @(...).
    param([Parameter(Mandatory)][string]$Root)
    $settings = @((Get-Content -LiteralPath (Join-Path $Root 'Config\DefaultSettings.json') -Raw | ConvertFrom-Json).Settings)
    return @($settings | Where-Object { $_.Value -eq $true } | ForEach-Object { [string]$_.Name })
}
