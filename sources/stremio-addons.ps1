# stremio-addons.ps1
# Adds the addons of the table below to this account's Stremio and verifies them (2026-12-12, the
# owner's ask: "stremio y sus plugins mas populares"). 2-setup-windows.bat installs Stremio itself
# (winget Stremio.Stremio) and then runs this file as a child process; it can also be run by hand.
#
# Where Stremio 4 keeps its addons: in the web app's localStorage, key "addons" (an array of
# { transportUrl, transportName, manifest, flags }) plus "addonsLastModified". That storage is a
# LevelDB inside the QtWebEngine profile, so it is not written from outside. Instead the app is
# started with QTWEBENGINE_REMOTE_DEBUGGING=<port> (Qt's own switch, bound to 127.0.0.1) and the
# app's own functions are called over the DevTools protocol:
#   API.addons.save()            the installed descriptors
#   API.addons.load(list)        replace them
#   API.pushAddonCollection()    store them and, when an account is signed in, upload them
# So with no account (a freshly formatted PC) the addons are local only, and with an account
# signed in they are also synced to it - the owner chose that on 2026-12-12. When signed in, the
# account's collection is pulled first, so a newer collection from another device is never
# overwritten by a stale local one; a pull that fails means nothing is pushed.
#
# Check -> act -> verify: the installed list is read first and nothing is written when nothing is
# missing. After adding, Stremio is closed, started again and the list is read back from the new
# process - that proves it reached the disk (and the account). Exit 0 = every addon is installed.
#
# Stremio is single-instance, so a running one is closed first (only processes from its install
# folder) and opened again at the end, through explorer.exe so it does not run elevated.
# stremio.exe is started elevated from a folder the user can write, so its signature is checked
# (Smart Code OOD, read from the installed copy 2026-12-12).
#
# Parameters:
#   -ReportOnly   list what is installed and what is missing; change nothing
#
# Add an addon by adding a row. Url is the addon's manifest URL (what "Install" in Stremio uses).

param(
    [switch]$ReportOnly
)

# Auto-elevate to Administrator (forwarding any parameters)
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $fwd = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    if ($ReportOnly) { $fwd += " -ReportOnly" }
    Start-Process PowerShell -ArgumentList $fwd -Verb RunAs
    exit
}

$ErrorActionPreference = 'Stop'

if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'start-log.ps1')) { . (Join-Path $PSScriptRoot 'start-log.ps1') }

# The addons. WatchHub and OpenSubtitles v3 ship with Stremio's default collection; they are
# listed so an account whose collection lost them gets them back. Stremio's catalog
# (api.strem.io/addonscollection.json) carries no install counts, so "most popular" is this
# fixed list, not something read at run time. The Pirate Bay+ was asked for too, but it is gone:
# thepiratebay-plus.strem.fun no longer resolves and the catalog does not list it (2026-12-12).
function Get-StremioAddonList {
    return @(
        @{ Name = 'WatchHub';         Url = 'https://watchhub.strem.io/manifest.json' },
        @{ Name = 'OpenSubtitles v3'; Url = 'https://opensubtitles-v3.strem.io/manifest.json' },
        @{ Name = 'Torrentio';        Url = 'https://torrentio.strem.fun/manifest.json' }
    )
}

# The JavaScript evaluated inside Stremio. It returns a promise of one JSON string:
# { ready, signedIn, pullError, installed[], missing[], added[], errors[] }.
# With $Apply false it only reports. ES5 only: Stremio 4's QtWebEngine is an old Chromium.
function New-StremioAddonScript([string[]]$Urls, [bool]$Apply) {
    $list = '[' + ((@($Urls) | ForEach-Object { '"' + ($_ -replace '\\', '\\' -replace '"', '\"') + '"' }) -join ',') + ']'
    $flag = if ($Apply) { 'true' } else { 'false' }
    $body = @'
(function (urls, apply) {
  function out(o) { return JSON.stringify(o); }
  function text(e) { return String((e && e.message) || e); }
  var API;
  try { API = angular.element(document.body).injector().get('API'); }
  catch (e) { return Promise.resolve(out({ ready: false, errors: [text(e)] })); }
  var signedIn = !!API.user;
  var pull = signedIn
    ? API.pullAddonCollection().then(function () { return null; }, function (e) { return text(e); })
    : Promise.resolve(null);
  return pull.then(function (pullError) {
    var have = API.addons.save();
    var haveUrls = have.map(function (d) { return d.transportUrl; });
    var missing = urls.filter(function (u) { return haveUrls.indexOf(u) < 0; });
    var res = { ready: true, signedIn: signedIn, pullError: pullError, installed: haveUrls, missing: missing, added: [], errors: [] };
    if (!apply || !missing.length) { return out(res); }
    if (signedIn && pullError) { res.errors.push('the account collection could not be read: ' + pullError); return out(res); }
    return Promise.all(missing.map(function (u) {
      var timeout = new Promise(function (resolve, reject) { setTimeout(function () { reject(new Error('no answer in 30 s')); }, 30000); });
      var get = fetch(u).then(function (r) { if (!r.ok) { throw new Error('HTTP ' + r.status); } return r.json(); });
      return Promise.race([get, timeout]).then(function (m) {
        if (!m || !m.id || !m.name || !m.resources) { throw new Error('not an addon manifest'); }
        return { transportUrl: u, transportName: 'http', manifest: m, flags: {} };
      }).then(null, function (e) { return { transportUrl: u, error: text(e) }; });
    })).then(function (list) {
      var ok = [];
      list.forEach(function (x) { if (x.error) { res.errors.push(x.transportUrl + ': ' + x.error); } else { ok.push(x); } });
      if (!ok.length) { return out(res); }
      API.addons.load(have.concat(ok));
      return API.pushAddonCollection().then(function () {
        res.added = ok.map(function (x) { return x.transportUrl; });
        return out(res);
      }, function (e) {
        res.errors.push('saving the collection: ' + text(e));
        return out(res);
      });
    });
  });
})(__URLS__, __APPLY__)
'@
    return $body.Replace('__URLS__', $list).Replace('__APPLY__', $flag)
}

# A DevTools Runtime.evaluate reply -> @{ Ok; Value; Error }. Value is the returned string.
function ConvertFrom-CdpReply([string]$Json) {
    if ([string]::IsNullOrWhiteSpace($Json)) { return @{ Ok = $false; Value = $null; Error = 'empty reply' } }
    try { $reply = $Json | ConvertFrom-Json } catch { return @{ Ok = $false; Value = $null; Error = 'reply is not JSON' } }
    if ($reply.PSObject.Properties['error']) { return @{ Ok = $false; Value = $null; Error = "protocol error: $($reply.error.message)" } }
    $result = $reply.result
    if ($null -eq $result) { return @{ Ok = $false; Value = $null; Error = 'reply has no result' } }
    if ($result.PSObject.Properties['exceptionDetails']) {
        $detail = $result.exceptionDetails
        $what = $detail.text
        if ($detail.PSObject.Properties['exception'] -and $detail.exception.PSObject.Properties['description']) { $what = $detail.exception.description }
        return @{ Ok = $false; Value = $null; Error = "script error: $what" }
    }
    if ($null -eq $result.result -or -not $result.result.PSObject.Properties['value']) { return @{ Ok = $false; Value = $null; Error = 'reply has no value' } }
    return @{ Ok = $true; Value = $result.result.value; Error = $null }
}

# The addons of $List whose Url is in $Urls, as names (for messages).
function Get-StremioAddonNames($List, [string[]]$Urls) {
    $names = New-Object System.Collections.ArrayList
    foreach ($url in @($Urls)) {
        $row = @($List | Where-Object { $_.Url -eq $url }) | Select-Object -First 1
        if ($row) { $null = $names.Add($row.Name) } else { $null = $names.Add($url) }
    }
    return ($names -join ', ')
}

# stremio.exe, from the uninstall entry its installer writes (HKCU: it has no all-users installer),
# then the installer's default folder.
function Get-StremioExe {
    $dirs = New-Object System.Collections.ArrayList
    foreach ($hive in @([Microsoft.Win32.Registry]::CurrentUser, [Microsoft.Win32.Registry]::LocalMachine)) {
        foreach ($sub in @('Software\Microsoft\Windows\CurrentVersion\Uninstall\Stremio', 'Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\Stremio')) {
            $key = $hive.OpenSubKey($sub)
            if (-not $key) { continue }
            try {
                foreach ($name in @('InstallLocation', 'UninstallString')) {
                    $value = [string]$key.GetValue($name)
                    if ([string]::IsNullOrWhiteSpace($value)) { continue }
                    $value = $value.Trim().Trim('"')
                    if ($name -eq 'UninstallString') { $value = Split-Path -Parent $value }
                    if ($value) { $null = $dirs.Add($value) }
                }
            } finally { $key.Close() }
        }
    }
    $null = $dirs.Add((Join-Path $env:LOCALAPPDATA 'Programs\LNV\Stremio-4'))
    foreach ($dir in $dirs) {
        $exe = Join-Path $dir 'stremio.exe'
        if (Test-Path -LiteralPath $exe) { return $exe }
    }
    return $null
}

function Test-StremioSigned([string]$Exe) {
    try {
        $sig = Get-AuthenticodeSignature -LiteralPath $Exe
        return ($sig.Status -eq 'Valid' -and $sig.SignerCertificate -and $sig.SignerCertificate.Subject -match 'O=Smart Code OOD')
    } catch { return $false }
}

# Every process running from Stremio's folder (the shell, its server stremio-runtime, QtWebEngine).
function Get-StremioProcesses([string]$Dir) {
    $prefix = $Dir.TrimEnd('\') + '\'
    return @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $path = $null
        try { $path = $_.Path } catch { }
        $path -and $path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
    })
}

function Stop-StremioProcesses([string]$Dir) {
    foreach ($proc in (Get-StremioProcesses $Dir)) { try { Stop-Process -Id $proc.Id -Force -ErrorAction Stop } catch { } }
    $deadline = (Get-Date).AddSeconds(15)
    while ((Get-Date) -lt $deadline -and @(Get-StremioProcesses $Dir).Count -gt 0) { Start-Sleep -Milliseconds 300 }
    return (@(Get-StremioProcesses $Dir).Count -eq 0)
}

function Get-FreeTcpPort {
    $listener = New-Object System.Net.Sockets.TcpListener ([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { return $listener.LocalEndpoint.Port } finally { $listener.Stop() }
}

# Starts Stremio with the DevTools port open, minimized. The variable goes only to that process.
function Start-StremioDebug([string]$Exe, [int]$Port) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.WorkingDirectory = Split-Path -Parent $Exe
    $psi.UseShellExecute = $false
    $psi.WindowStyle = [Diagnostics.ProcessWindowStyle]::Minimized
    $psi.EnvironmentVariables['QTWEBENGINE_REMOTE_DEBUGGING'] = "$Port"
    # Stremio prints its player's and server's log on stdout/stderr. Inherited, that lands in the
    # caller's output and keeps its pipe open for as long as Stremio lives; so both are read here
    # and dropped.
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $proc = [Diagnostics.Process]::Start($psi)
    $proc.BeginOutputReadLine()
    $proc.BeginErrorReadLine()
    return $proc
}

# The DevTools WebSocket URL of Stremio's page, once the web app has loaded. $null on timeout.
function Wait-StremioPage([int]$Port, [int]$Seconds = 90) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    $client = New-Object System.Net.WebClient
    try {
        while ((Get-Date) -lt $deadline) {
            try {
                $targets = @($client.DownloadString("http://127.0.0.1:$Port/json") | ConvertFrom-Json)
                $page = @($targets | Where-Object { $_.type -eq 'page' -and $_.url -match 'strem\.io/shell' }) | Select-Object -First 1
                if ($page -and $page.webSocketDebuggerUrl) { return $page.webSocketDebuggerUrl }
            } catch { }
            Start-Sleep -Milliseconds 500
        }
    } finally { $client.Dispose() }
    return $null
}

# Evaluates $Expression in the page and waits for its promise. Returns ConvertFrom-CdpReply's shape.
# -NoReply sends and returns: the "quit" call ends the process, so its answer never comes.
# Every wait is Task.Wait(ms) and the socket is aborted, not disposed gracefully: on Windows
# PowerShell 5.1 a ReceiveAsync on a connection whose peer died did not return, token or not.
function Invoke-StremioScript([string]$WsUrl, [string]$Expression, [int]$TimeoutSeconds = 120, [switch]$NoReply) {
    $ws = New-Object System.Net.WebSockets.ClientWebSocket
    $none = [Threading.CancellationToken]::None
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    try {
        if (-not $ws.ConnectAsync([Uri]$WsUrl, $none).Wait(15000)) { throw 'no connection in 15 s' }
        $message = @{ id = 1; method = 'Runtime.evaluate'; params = @{ expression = $Expression; returnByValue = $true; awaitPromise = $true } } | ConvertTo-Json -Depth 5 -Compress
        $bytes = [Text.Encoding]::UTF8.GetBytes($message)
        if (-not $ws.SendAsync((New-Object 'System.ArraySegment[byte]' (, $bytes)), [Net.WebSockets.WebSocketMessageType]::Text, $true, $none).Wait(15000)) { throw 'the request was not sent in 15 s' }
        # The abort below resets the connection; give the page a moment to read the request first.
        if ($NoReply) { Start-Sleep -Milliseconds 800; return @{ Ok = $true; Value = $null; Error = $null } }
        $buffer = New-Object byte[] 65536
        while ($true) {
            $stream = New-Object System.IO.MemoryStream
            do {
                $task = $ws.ReceiveAsync((New-Object 'System.ArraySegment[byte]' (, $buffer)), $none)
                $left = [int][Math]::Max(1, ($deadline - (Get-Date)).TotalMilliseconds)
                if (-not $task.Wait($left)) { throw "no answer in $TimeoutSeconds s" }
                $part = $task.Result
                if ($part.MessageType -eq [Net.WebSockets.WebSocketMessageType]::Close) { throw 'Stremio closed the connection' }
                $stream.Write($buffer, 0, $part.Count)
            } until ($part.EndOfMessage)
            $reply = [Text.Encoding]::UTF8.GetString($stream.ToArray())
            # Events (no id) can arrive first; the answer is the message that carries our id.
            if ($reply -match '"id"\s*:\s*1\s*[,}]') { return (ConvertFrom-CdpReply $reply) }
        }
    } catch {
        $inner = $_.Exception
        while ($inner.InnerException) { $inner = $inner.InnerException }
        return @{ Ok = $false; Value = $null; Error = "DevTools connection: $($inner.Message)" }
    } finally {
        try { $ws.Abort() } catch { }
    }
}

# Runs the addon script once the web app's API service exists (it loads a moment after the page).
function Invoke-StremioAddonPass([string]$WsUrl, [string[]]$Urls, [bool]$Apply) {
    $script = New-StremioAddonScript -Urls $Urls -Apply $Apply
    $deadline = (Get-Date).AddSeconds(60)
    $last = 'the web app did not load'
    while ((Get-Date) -lt $deadline) {
        $reply = Invoke-StremioScript -WsUrl $WsUrl -Expression $script
        if ($reply.Ok) {
            $state = $null
            try { $state = $reply.Value | ConvertFrom-Json } catch { $last = 'the answer is not JSON' }
            if ($state -and $state.ready) { return @{ Ok = $true; State = $state; Error = $null } }
            if ($state) { $last = "the web app is not ready: $(@($state.errors) -join '; ')" }
        } else { $last = $reply.Error }
        Start-Sleep -Seconds 2
    }
    return @{ Ok = $false; State = $null; Error = $last }
}

# Asks the shell to quit (its own "quit" event, so the web profile is flushed), then makes sure.
function Close-Stremio([string]$WsUrl, [string]$Dir) {
    if ($WsUrl) { $null = Invoke-StremioScript -WsUrl $WsUrl -Expression "angular.element(document.body).injector().get('ipc').send('quit'); 'ok'" -NoReply }
    $deadline = (Get-Date).AddSeconds(15)
    while ((Get-Date) -lt $deadline -and @(Get-StremioProcesses $Dir).Count -gt 0) { Start-Sleep -Milliseconds 300 }
    return (Stop-StremioProcesses $Dir)
}

# One start of Stremio: open, run the pass, close. Returns Invoke-StremioAddonPass's shape.
function Invoke-StremioSession([string]$Exe, [string[]]$Urls, [bool]$Apply) {
    $dir = Split-Path -Parent $Exe
    $port = Get-FreeTcpPort
    $null = Start-StremioDebug -Exe $Exe -Port $port
    $wsUrl = Wait-StremioPage -Port $port
    try {
        if (-not $wsUrl) { return @{ Ok = $false; State = $null; Error = 'Stremio did not open its page within 90 s (it needs a desktop session and the network)' } }
        return (Invoke-StremioAddonPass -WsUrl $wsUrl -Urls $Urls -Apply $Apply)
    } finally {
        if (-not (Close-Stremio -WsUrl $wsUrl -Dir $dir)) { Write-Host "Stremio could not be closed; close it by hand." -ForegroundColor Yellow }
    }
}

$addons = @(Get-StremioAddonList)
$urls = @($addons | ForEach-Object { $_.Url })

$exe = Get-StremioExe
if (-not $exe) {
    Write-Host "Stremio is not installed. 2-setup-windows.bat installs it (winget Stremio.Stremio)." -ForegroundColor Red
    exit 1
}
if (-not (Test-StremioSigned $exe)) {
    Write-Host "$exe is not signed by Smart Code OOD; it is not started." -ForegroundColor Red
    exit 1
}
$dir = Split-Path -Parent $exe

$wasRunning = (@(Get-StremioProcesses $dir).Count -gt 0)
if ($wasRunning) {
    Write-Host "Stremio is open; closing it to read its addons (it is opened again at the end)." -ForegroundColor Yellow
    if (-not (Stop-StremioProcesses $dir)) {
        Write-Host "The running Stremio could not be closed." -ForegroundColor Red
        exit 1
    }
}

$exitCode = 0
try {
    Write-Host "Reading Stremio's addons..." -ForegroundColor Cyan
    $pass = Invoke-StremioSession -Exe $exe -Urls $urls -Apply (-not $ReportOnly)
    if (-not $pass.Ok) {
        Write-Host "Stremio's addons could not be read: $($pass.Error)" -ForegroundColor Red
        $exitCode = 1
    } else {
        $state = $pass.State
        $where = if ($state.signedIn) { 'a Stremio account is signed in: addons are synced to it' } else { 'no account signed in: addons are local to this Windows account' }
        Write-Host "Stremio has $(@($state.installed).Count) addons ($where)." -ForegroundColor Gray
        $missing = @($state.missing)
        if ($missing.Count -eq 0) {
            Write-Host "Every addon is already installed: $(Get-StremioAddonNames $addons $urls)." -ForegroundColor Green
        } elseif ($ReportOnly) {
            Write-Host "Missing (report only, nothing changed): $(Get-StremioAddonNames $addons $missing)." -ForegroundColor Yellow
            $exitCode = 1
        } else {
            foreach ($problem in @($state.errors)) { Write-Host "  $problem" -ForegroundColor Red }
            if (@($state.added).Count -gt 0) { Write-Host "Added: $(Get-StremioAddonNames $addons @($state.added)). Starting Stremio again to verify..." -ForegroundColor Cyan }
            # Verify from a new process: what it reads came from the disk (and the account).
            $check = Invoke-StremioSession -Exe $exe -Urls $urls -Apply $false
            if (-not $check.Ok) {
                Write-Host "The addons could not be read back: $($check.Error)" -ForegroundColor Red
                $exitCode = 1
            } elseif (@($check.State.missing).Count -gt 0) {
                Write-Host "NOT installed: $(Get-StremioAddonNames $addons @($check.State.missing))." -ForegroundColor Red
                $exitCode = 1
            } else {
                Write-Host "Verified after a restart: $(Get-StremioAddonNames $addons $urls)." -ForegroundColor Green
            }
        }
    }
} finally {
    if ($wasRunning) {
        # explorer.exe starts it at the desktop's normal integrity level, not with this script's admin token.
        Start-Process explorer.exe -ArgumentList "`"$exe`""
    }
}
exit $exitCode
