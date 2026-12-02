function Read-RepoSecret {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Key,
        [Parameter(Mandatory = $true)]
        [string]$RepoRoot
    )

    $candidateRoots = @($RepoRoot, (Split-Path -Parent $RepoRoot)) | Where-Object { $_ } | Select-Object -Unique
    $secretsPath = $null
    foreach ($root in $candidateRoots) {
        $candidate = Join-Path $root '.secrets'
        if (Test-Path $candidate) {
            $secretsPath = $candidate
            break
        }
    }
    if (-not $secretsPath) {
        throw ".secrets not found at any of: $($candidateRoots -join ', ')"
    }

    # Tolerant of `KEY = value` and of quotes around the value, like the other readers in this
    # repo (deploy-shortener.ps1, tests\recovery.tests.ps1): a hand-edited .secrets used to read as
    # "not found" here while every other script found the key.
    $pattern = '^\s*' + [regex]::Escape($Key) + '\s*='
    $line = Get-Content $secretsPath | Where-Object { $_ -match $pattern } | Select-Object -First 1
    if (-not $line) {
        throw "Secret '$Key' not found in .secrets"
    }

    return (($line -replace ($pattern + '\s*'), '').Trim().Trim('"').Trim("'"))
}

# Splits values that arrive comma-joined. A [string[]] parameter given "a,b" through
# `powershell -File` (which is how every auto-elevation block here relaunches a script) arrives as
# ONE string, "a,b" - so allowlist-current-ip.ps1 -IpCidr and setup-access-apps.ps1 -Emails sent
# Cloudflare a single bogus entry whenever they had to elevate themselves first.
function ConvertTo-FlatList {
    param([string[]]$Value)
    return @($Value | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)
}

function Ensure-CloudflareCertPem {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RepoRoot
    )

    $pemB64 = Read-RepoSecret -Key 'FFXIVBE_PEM_B64' -RepoRoot $RepoRoot
    if (-not $pemB64 -or $pemB64 -eq 'replace_me') {
        throw "FFXIVBE_PEM_B64 is missing or placeholder in .secrets."
    }

    $pemBytes = [Convert]::FromBase64String($pemB64)
    $cfDir = Join-Path $env:USERPROFILE '.cloudflared'
    New-Item -ItemType Directory -Path $cfDir -Force | Out-Null

    $certPath = Join-Path $cfDir 'cert.pem'
    $legacyPath = Join-Path $cfDir 'ffxivbe.pem'
    [IO.File]::WriteAllBytes($certPath, $pemBytes)
    [IO.File]::WriteAllBytes($legacyPath, $pemBytes)

    return $certPath
}

function Stop-SupervisedTunnel {
    # Before a tunnel task is re-registered, everything the previous one started has to go.
    # Unregister-ScheduledTask removes the definition but NOT the running instance, so each re-run
    # of install-tunnel.ps1 / install-ssh-tunnel.ps1 left its supervisor alive and started another:
    # after five setup runs on 2026-09-30 there were 4 ffxivbe-tunnel and 3 ssh-tunnel supervisors,
    # each with its own cloudflared. Order matters: supervisors first, or they relaunch the
    # cloudflared that is killed next.
    param(
        [Parameter(Mandatory = $true)][string]$TaskName,
        [Parameter(Mandatory = $true)][string]$ConfigPath
    )
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    $configLeaf = [regex]::Escape((Split-Path -Leaf $ConfigPath))
    $supervisors = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match 'tunnel-supervisor\.ps1' -and $_.CommandLine -match "\\$configLeaf" })
    foreach ($s in $supervisors) { Stop-Process -Id $s.ProcessId -Force -ErrorAction SilentlyContinue }
    $tunnels = @(Get-CimInstance Win32_Process -Filter "Name='cloudflared.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match "\\$configLeaf" })
    foreach ($t in $tunnels) { Stop-Process -Id $t.ProcessId -Force -ErrorAction SilentlyContinue }
    return ($supervisors.Count + $tunnels.Count)
}

# Returns the authorized_keys lines with $Key added unless a line already carries the same key
# material (type + base64 body; the comment may differ). Existing lines are kept, in order.
function Merge-AuthorizedKey {
    param(
        [AllowEmptyCollection()][AllowNull()][string[]]$Existing = @(),
        [Parameter(Mandatory = $true)][string]$Key
    )
    $lines = @($Existing | Where-Object { $_ -and $_.Trim() } | ForEach-Object { $_.TrimEnd() })
    $parts = $Key.Trim() -split '\s+'
    if ($parts.Count -lt 2) { throw "Not an SSH public key: '$Key'" }
    $body = $parts[1]
    foreach ($l in $lines) {
        if (($l -split '\s+') -contains $body) { return $lines }
    }
    return @($lines + $Key.Trim())
}

# The scheduled-task action line that runs a tunnel under tunnel-supervisor.ps1. One definition, so
# install-scheduled-tasks.ps1 registers exactly what install-tunnel.ps1 / install-ssh-tunnel.ps1 do
# (it used to register the old wscript + .vbs launcher, which died at every reboot).
function Get-SupervisedTunnelTaskArgument {
    param(
        [Parameter(Mandatory = $true)][string]$SupervisorPath,
        [Parameter(Mandatory = $true)][string]$ConfigPath,
        [Parameter(Mandatory = $true)][string]$RunTarget,
        [Parameter(Mandatory = $true)][string]$CfLog,
        [Parameter(Mandatory = $true)][string]$LogPath,
        [Parameter(Mandatory = $true)][string]$Label
    )
    return "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$SupervisorPath`" -ConfigPath `"$ConfigPath`" -RunTarget $RunTarget -CfLog `"$CfLog`" -LogPath `"$LogPath`" -Label $Label"
}

function Invoke-CloudflaredDnsRoute {
    param(
        [Parameter(Mandatory = $true)]
        [string]$CloudflaredPath,
        [Parameter(Mandatory = $true)]
        [string]$TunnelName,
        [Parameter(Mandatory = $true)]
        [string[]]$Hostnames
    )

    # Up to 4 attempts per hostname. The route call is a Cloudflare API PUT, and on 2026-09-30 it
    # timed out ("request canceled while waiting for connection (Client.Timeout exceeded while
    # awaiting headers)") in two of three consecutive setup runs - a different hostname each time,
    # the rest of the same run fine. One blip used to abort a whole installer. The call is
    # idempotent (--overwrite-dns), so repeating it is safe.
    foreach ($hostname in @($Hostnames | Select-Object -Unique)) {
        if (-not $hostname) { continue }
        $maxAttempts = 4
        for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
            $stdoutPath = Join-Path $env:TEMP ("cloudflared-route-" + [Guid]::NewGuid().ToString('N') + ".out")
            $stderrPath = Join-Path $env:TEMP ("cloudflared-route-" + [Guid]::NewGuid().ToString('N') + ".err")
            Remove-Item $stdoutPath, $stderrPath -Force -ErrorAction SilentlyContinue

            $args = @('tunnel', 'route', 'dns', '--overwrite-dns', $TunnelName, $hostname)
            $process = Start-Process -FilePath $CloudflaredPath -ArgumentList $args -NoNewWindow -Wait -PassThru -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath
            $stderr = if (Test-Path $stderrPath) { Get-Content $stderrPath -Raw } else { '' }
            $stdout = if (Test-Path $stdoutPath) { Get-Content $stdoutPath -Raw } else { '' }
            Remove-Item $stdoutPath, $stderrPath -Force -ErrorAction SilentlyContinue

            if ($process.ExitCode -eq 0) { break }
            if ($attempt -eq $maxAttempts) {
                throw "cloudflared tunnel route dns failed for $hostname after $maxAttempts attempts (exit $($process.ExitCode)): $stderr$stdout"
            }
            Write-Host "  DNS route for $hostname failed (attempt $attempt of $maxAttempts); retrying in $(5 * $attempt) s..." -ForegroundColor DarkYellow
            Start-Sleep -Seconds (5 * $attempt)
        }
    }
}

function Invoke-CloudflareApi {
    param(
        [string]$RepoRoot = (Split-Path -Parent $PSScriptRoot),
        [Parameter(Mandatory = $true)]
        [ValidateSet('GET', 'POST', 'PUT', 'PATCH', 'DELETE')]
        [string]$Method,
        [Parameter(Mandatory = $true)]
        [string]$Path,
        [object]$Body = $null
    )

    $token = Read-RepoSecret -Key 'CLOUDFLARE_ACCOUNT_API_TOKEN' -RepoRoot $RepoRoot
    if (-not $token -or $token -eq 'replace_me') {
        throw "CLOUDFLARE_ACCOUNT_API_TOKEN is missing or placeholder in .secrets."
    }

    $headers = @{ Authorization = "Bearer $token" }
    $params = @{
        Uri     = "https://api.cloudflare.com/client/v4$Path"
        Headers = $headers
        Method  = $Method
    }
    if ($null -ne $Body) {
        $params.Body = ($Body | ConvertTo-Json -Depth 12 -Compress)
        $params.ContentType = 'application/json'
    }

    # The Cloudflare API times out or answers 5xx now and then ("Client.Timeout exceeded while
    # awaiting headers", seen on real setup runs, a different call each time). One blip used to
    # abort a whole installer - or, in verify-public-routes.ps1, leave an app on the temporary
    # everyone-bypass policy. Idempotent calls are retried; POST is retried only on 429, because a
    # POST that timed out may already have created the policy/app/tunnel it was asked for.
    $maxAttempts = 4
    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        try {
            $response = Invoke-RestMethod @params
            break
        } catch {
            $status = $null
            try { if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode } } catch { }
            $detail = if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
            if ($attempt -ge $maxAttempts -or -not (Test-CloudflareApiRetryable -Method $Method -StatusCode $status)) {
                throw "Cloudflare API $Method $Path failed (HTTP $status): $detail"
            }
            Write-Warning "Cloudflare API $Method $Path failed (HTTP $status, attempt $attempt of $maxAttempts); retrying in $(2 * $attempt) s"
            Start-Sleep -Seconds (2 * $attempt)
        }
    }
    if ($null -eq $response.success -or -not $response.success) {
        $errors = if ($response.errors) { ($response.errors | ConvertTo-Json -Depth 8 -Compress) } else { 'unknown error' }
        throw "Cloudflare API $Method $Path failed: $errors"
    }

    return $response.result
}

# Whether a failed Cloudflare API call may be repeated. $StatusCode is $null when no HTTP answer
# arrived at all (timeout, connection reset, DNS).
function Test-CloudflareApiRetryable {
    param(
        [Parameter(Mandatory = $true)][string]$Method,
        $StatusCode
    )
    if ($StatusCode -eq 429) { return $true }                 # rate limited: nothing was done
    if ($Method -eq 'POST') { return $false }                 # not idempotent: may have been applied
    if ($null -eq $StatusCode -or "$StatusCode" -eq '') { return $true }
    return ([int]$StatusCode -ge 500)
}

function Get-CloudflareCurrentPublicIp {
    $response = Invoke-RestMethod -Uri 'https://api.ipify.org?format=json' -Method Get
    if (-not $response.ip) {
        throw "Could not determine the current public IP address."
    }

    return $response.ip.Trim()
}

function Convert-PublicIpToCidr {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Ip
    )

    # Validated: a captive portal or an error page answering one of the IP probes must not end
    # up as a "CIDR" in the bypass policy (Cloudflare rejects the whole PUT, or worse, accepts junk).
    $cleanIp = $Ip.Trim()
    $parsed = $null
    if (-not [System.Net.IPAddress]::TryParse($cleanIp, [ref]$parsed) -or ($cleanIp -notmatch '^[0-9a-fA-F:.]+$')) {
        throw "Not an IP address: '$cleanIp'"
    }
    # [ipaddress] also accepts "12345" (= 0.0.48.57); a real probe answer is a dotted quad.
    if ($parsed.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork -and $cleanIp -notmatch '^\d{1,3}(\.\d{1,3}){3}$') {
        throw "Not an IP address: '$cleanIp'"
    }
    if ($parsed.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6) {
        return "$($parsed.ToString())/128"
    }

    return "$($parsed.ToString())/32"
}

function Test-PublicIpText {
    param([string]$Ip)
    try { $null = Convert-PublicIpToCidr -Ip $Ip; return $true } catch { return $false }
}

function Get-CloudflareCurrentPublicIpCidrs {
    $ips = New-Object System.Collections.Generic.List[string]

    foreach ($uri in @(
        'https://api.ipify.org?format=json',
        'https://api64.ipify.org?format=json'
    )) {
        try {
            $response = Invoke-RestMethod -Uri $uri -Method Get -TimeoutSec 20
            if ($response.ip) {
                $ips.Add([string]$response.ip) | Out-Null
            }
        } catch {
            Write-Warning "Could not determine public IP from $uri`: $_"
        }
    }

    try {
        $trace = Invoke-RestMethod -Uri 'https://www.cloudflare.com/cdn-cgi/trace' -Method Get -TimeoutSec 20
        $traceIp = ($trace -split "`n" | Where-Object { $_ -match '^ip=' } | Select-Object -First 1) -replace '^ip=', ''
        if ($traceIp) {
            $ips.Add($traceIp) | Out-Null
        }
    } catch {
        Write-Warning "Could not determine public IP from Cloudflare trace: $_"
    }

    try {
        $curlTrace = & curl.exe --silent --show-error --max-time 20 'https://www.cloudflare.com/cdn-cgi/trace' 2>$null
        $curlTraceIp = ($curlTrace -split "`n" | Where-Object { $_ -match '^ip=' } | Select-Object -First 1) -replace '^ip=', ''
        if ($curlTraceIp) {
            $ips.Add($curlTraceIp) | Out-Null
        }
    } catch {
        Write-Warning "Could not determine public IP from curl Cloudflare trace: $_"
    }

    $playwrightModule = Join-Path $PSScriptRoot 'node_modules\playwright'
    if ((Get-Command node -ErrorAction SilentlyContinue) -and (Test-Path $playwrightModule)) {
        $scriptPath = Join-Path $env:TEMP ("cloudflare-trace-playwright-" + [Guid]::NewGuid().ToString('N') + ".js")
        $script = @"
const { chromium } = require(String.raw`$playwrightModule`);
(async () => {
  const browser = await chromium.launch({
    headless: true,
    args: ['--no-proxy-server', '--proxy-server=direct://', '--proxy-bypass-list=*']
  });
  try {
    const page = await browser.newPage();
    await page.goto('https://www.cloudflare.com/cdn-cgi/trace', { waitUntil: 'domcontentloaded', timeout: 30000 });
    console.log(await page.locator('body').innerText());
  } finally {
    await browser.close();
  }
})().catch(error => {
  console.error(error && error.message ? error.message : String(error));
  process.exit(1);
});
"@
        try {
            Set-Content -Path $scriptPath -Value $script -Encoding UTF8
            $playwrightTrace = & node $scriptPath 2>$null
            $playwrightTraceIp = ($playwrightTrace -split "`n" | Where-Object { $_ -match '^ip=' } | Select-Object -First 1) -replace '^ip=', ''
            if ($playwrightTraceIp) {
                $ips.Add($playwrightTraceIp) | Out-Null
            }
        } catch {
            Write-Warning "Could not determine public IP from Playwright Cloudflare trace: $_"
        } finally {
            Remove-Item $scriptPath -ErrorAction SilentlyContinue
        }
    }

    # Every probe above is best-effort: curl.exe and the Playwright/node fallback
    # are allowed to fail as long as one source produced an IP. But a failed
    # native call leaves $LASTEXITCODE set, and PowerShell keeps that value until
    # the next native command - so a caller whose final statement is Write-Log
    # inherits it and appears to fail while reporting success. Clear it here,
    # where we know the function itself succeeded.
    $global:LASTEXITCODE = 0

    $cidrs = @(
        $ips |
            Where-Object { $_ -and (Test-PublicIpText -Ip $_) } |
            ForEach-Object { Convert-PublicIpToCidr -Ip $_ } |
            Select-Object -Unique
    )

    if (-not $cidrs) {
        throw "Could not determine any current public IP CIDR."
    }

    return $cidrs
}

function Get-CloudflareAccessApps {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RepoRoot,
        [Parameter(Mandatory = $true)]
        [string]$AccountId
    )

    $response = Invoke-CloudflareApi -RepoRoot $RepoRoot -Method GET -Path "/accounts/$AccountId/access/apps?per_page=100"
    if ($response -is [System.Array]) {
        return $response
    }

    if ($response.PSObject.Properties.Name -contains 'result') {
        return @($response.result)
    }

    return @($response)
}

# True when an Access app (as GET /access/apps returns it) references every policy id given.
function Test-AccessAppGated {
    param(
        [Parameter(Mandatory = $true)][AllowNull()]$App,
        [Parameter(Mandatory = $true)][string[]]$PolicyIds
    )
    if (-not $App) { return $false }
    $ids = @($App.policies | ForEach-Object { [string]$_.id } | Where-Object { $_ })
    foreach ($id in $PolicyIds) {
        if (-not $id -or $ids -notcontains $id) { return $false }
    }
    return $true
}

function Remove-CloudflareAccessPolicy {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RepoRoot,
        [Parameter(Mandatory = $true)]
        [string]$AccountId,
        [Parameter(Mandatory = $true)]
        [string]$AppId,
        [Parameter(Mandatory = $true)]
        [string]$PolicyId
    )

    $null = Invoke-CloudflareApi -RepoRoot $RepoRoot -Method DELETE -Path "/accounts/$AccountId/access/apps/$AppId/policies/$PolicyId"
}

function New-CloudflareAccessPolicy {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RepoRoot,
        [Parameter(Mandatory = $true)]
        [string]$AccountId,
        [Parameter(Mandatory = $true)]
        [string]$AppId,
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [Parameter(Mandatory = $true)]
        [string[]]$IpCidr,
        [int]$Precedence = 0
    )

    $includeRules = @(
        $IpCidr |
            Where-Object { $_ } |
            Select-Object -Unique |
            ForEach-Object {
                @{
                    ip = @{
                        ip = $_
                    }
                }
            }
    )

    $body = @{
        name       = $Name
        decision   = 'bypass'
        precedence = $Precedence
        include    = $includeRules
    }

    return Invoke-CloudflareApi -RepoRoot $RepoRoot -Method POST -Path "/accounts/$AccountId/access/apps/$AppId/policies" -Body $body
}

function New-CloudflareEveryoneBypassPolicy {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RepoRoot,
        [Parameter(Mandatory = $true)]
        [string]$AccountId,
        [Parameter(Mandatory = $true)]
        [string]$AppId,
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [int]$Precedence = 1
    )

    $body = @{
        name       = $Name
        decision   = 'bypass'
        precedence = $Precedence
        include    = @(
            @{
                everyone = @{}
            }
        )
    }

    return Invoke-CloudflareApi -RepoRoot $RepoRoot -Method POST -Path "/accounts/$AccountId/access/apps/$AppId/policies" -Body $body
}

# ---------------------------------------------------------------------------
# Reusable (account-level) Access policies. A reusable policy is defined once
# and attached to many apps by ID, instead of duplicating an inline policy on
# every app. Apps reference them via their `policies` array as { id, precedence }.
# ---------------------------------------------------------------------------

function Get-CloudflareReusablePolicies {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RepoRoot,
        [Parameter(Mandatory = $true)]
        [string]$AccountId
    )

    $response = Invoke-CloudflareApi -RepoRoot $RepoRoot -Method GET -Path "/accounts/$AccountId/access/policies?per_page=100"
    if ($response -is [System.Array]) { return @($response) }
    if ($response.PSObject.Properties.Name -contains 'result') { return @($response.result) }
    return @($response)
}

function New-CloudflareReusablePolicy {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RepoRoot,
        [Parameter(Mandatory = $true)]
        [string]$AccountId,
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [Parameter(Mandatory = $true)]
        [ValidateSet('allow', 'bypass', 'deny', 'non_identity')]
        [string]$Decision,
        [Parameter(Mandatory = $true)]
        [object[]]$Include
    )

    $body = @{
        name     = $Name
        decision = $Decision
        include  = @($Include)
    }

    return Invoke-CloudflareApi -RepoRoot $RepoRoot -Method POST -Path "/accounts/$AccountId/access/policies" -Body $body
}

function Set-CloudflareReusablePolicyInclude {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RepoRoot,
        [Parameter(Mandatory = $true)]
        [string]$AccountId,
        [Parameter(Mandatory = $true)]
        [string]$PolicyId,
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [Parameter(Mandatory = $true)]
        [ValidateSet('allow', 'bypass', 'deny', 'non_identity')]
        [string]$Decision,
        [Parameter(Mandatory = $true)]
        [object[]]$Include
    )

    $body = @{
        name     = $Name
        decision = $Decision
        include  = @($Include)
    }

    return Invoke-CloudflareApi -RepoRoot $RepoRoot -Method PUT -Path "/accounts/$AccountId/access/policies/$PolicyId" -Body $body
}

function Remove-CloudflareReusablePolicy {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RepoRoot,
        [Parameter(Mandatory = $true)]
        [string]$AccountId,
        [Parameter(Mandatory = $true)]
        [string]$PolicyId
    )

    $null = Invoke-CloudflareApi -RepoRoot $RepoRoot -Method DELETE -Path "/accounts/$AccountId/access/policies/$PolicyId"
}

function Get-CloudflareAccessApp {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RepoRoot,
        [Parameter(Mandatory = $true)]
        [string]$AccountId,
        [Parameter(Mandatory = $true)]
        [string]$AppId
    )

    return Invoke-CloudflareApi -RepoRoot $RepoRoot -Method GET -Path "/accounts/$AccountId/access/apps/$AppId"
}

# Replaces an app's config with a careful PUT that preserves every existing
# field (app_launcher_visible, allowed_idps, destinations, cookie flags, ...)
# and only overrides the keys passed in -Set. Read-only and association fields
# are stripped so Cloudflare accepts the payload. `policies` is only sent when
# explicitly provided in -Set (as an array of { id, precedence } refs), so a
# session-only update never disturbs an app's policy attachments.
function Update-CloudflareAccessApp {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RepoRoot,
        [Parameter(Mandatory = $true)]
        [string]$AccountId,
        [Parameter(Mandatory = $true)]
        [object]$App,
        [Parameter(Mandatory = $true)]
        [hashtable]$Set
    )

    $exclude = @('id', 'uid', 'aud', 'created_at', 'updated_at', 'tags', 'scim_config', 'reusable', 'policies')
    $payload = [ordered]@{}
    foreach ($prop in $App.PSObject.Properties) {
        if ($exclude -contains $prop.Name) { continue }
        $payload[$prop.Name] = $prop.Value
    }
    foreach ($key in $Set.Keys) {
        $payload[$key] = $Set[$key]
    }

    return Invoke-CloudflareApi -RepoRoot $RepoRoot -Method PUT -Path "/accounts/$AccountId/access/apps/$($App.id)" -Body $payload
}
