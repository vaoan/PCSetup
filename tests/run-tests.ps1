param(
    [string]$Path = (Join-Path $PSScriptRoot 'setup.tests.ps1')
)

$ErrorActionPreference = 'Stop'

# The suite checks tools the setup just installed, but a process started afterwards (the next
# RUN step in the container build, a terminal opened before the setup) can carry a PATH older
# than what the setup wrote. Rebuild it from Machine + User like a fresh logon, keeping anything
# this process had on top. In the container this is what makes `npm` resolve to the real Node
# folder script 3 puts first in the User PATH, ahead of nvm's shim (which cannot run npm there).
try {
    $pathParts = New-Object System.Collections.Generic.List[string]
    foreach ($scope in 'Machine', 'User') {
        foreach ($p in @([Environment]::GetEnvironmentVariable('Path', $scope) -split ';')) {
            $p = [Environment]::ExpandEnvironmentVariables($p)
            if ($p -and -not $pathParts.Contains($p)) { $pathParts.Add($p) }
        }
    }
    foreach ($p in @($env:Path -split ';')) { if ($p -and -not $pathParts.Contains($p)) { $pathParts.Add($p) } }
    $env:Path = $pathParts -join ';'
}
catch { }

# Tests always run from a checkout, so this is where an unset core.hooksPath is fixed for the
# clone at hand: without it the .githooks\pre-commit hook (it stamps .v) never runs. Best effort.
try {
    $repoRoot = Split-Path -Parent $PSScriptRoot
    if ((Test-Path -LiteralPath (Join-Path $repoRoot '.git')) -and (Test-Path -LiteralPath (Join-Path $repoRoot '.githooks\pre-commit')) -and
        (Get-Command git -ErrorAction SilentlyContinue) -and ((& git -C $repoRoot config --local core.hooksPath 2>$null) -ne '.githooks')) {
        & git -C $repoRoot config --local core.hooksPath .githooks 2>$null
        Write-Host "[run-tests] git hooks turned on for $repoRoot (core.hooksPath = .githooks)"
    }
}
catch { }

function Write-Log {
    param([string]$Message)
    Write-Host "[run-tests] $Message"
}

function Ensure-Pester5 {
    $loaded = Get-Module Pester -ListAvailable | Where-Object { $_.Version.Major -ge 5 } | Sort-Object Version -Descending | Select-Object -First 1
    if (-not $loaded) {
        Write-Log "Installing Pester 5 for the current user..."
        try {
            # Install-Module asks to bootstrap the NuGet provider first, and in a container that
            # prompt has no host to answer it: it died with 'Exception calling "ShouldContinue"...
            # Object reference not set', so every CI run fell through to the manual install.
            # Installing the provider up front leaves Install-Module nothing to ask.
            if (-not (Get-PackageProvider -ListAvailable -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq 'NuGet' -and $_.Version -ge [version]'2.8.5.201' })) {
                Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Scope CurrentUser -Force | Out-Null
            }
            Install-Module Pester -Scope CurrentUser -Force -SkipPublisherCheck -MinimumVersion 5.0.0
        }
        catch {
            Write-Log "Install-Module failed, falling back to manual package install: $($_.Exception.Message)"

            $version = '5.7.1'
            $moduleRoot = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'WindowsPowerShell\Modules\Pester'
            $modulePath = Join-Path $moduleRoot $version
            $packagePath = Join-Path $env:TEMP "Pester.$version.nupkg"
            $zipPath = Join-Path $env:TEMP "Pester.$version.zip"
            $extractPath = Join-Path $env:TEMP "Pester.$version"

            Remove-Item $packagePath, $zipPath, $extractPath -Recurse -Force -ErrorAction SilentlyContinue
            New-Item -ItemType Directory -Path $modulePath -Force | Out-Null

            # Two sources, because on 2026-09-30 the Gallery answered the GitHub runner with "This
            # request is blocked by a Web Application Firewall rule". nuget.org serves the same
            # release from a different CDN, with the module under tools\ instead of the root.
            $sources = @("https://www.powershellgallery.com/api/v2/package/Pester/$version",
                         "https://www.nuget.org/api/v2/package/Pester/$version")
            $downloaded = $false
            foreach ($source in $sources) {
                try {
                    Invoke-WebRequest -Uri $source -OutFile $packagePath -UseBasicParsing
                    $downloaded = $true
                    break
                }
                catch { Write-Log "Download from $source failed: $($_.Exception.Message)" }
            }
            if (-not $downloaded) { throw "Manual Pester install failed: every download source refused." }
            Copy-Item $packagePath $zipPath -Force
            Expand-Archive -Path $zipPath -DestinationPath $extractPath -Force

            $contentRoot = $extractPath
            if (-not (Test-Path (Join-Path $contentRoot 'Pester.psd1'))) { $contentRoot = Join-Path $extractPath 'tools' }
            if (-not (Test-Path (Join-Path $contentRoot 'Pester.psd1'))) {
                throw "Manual Pester install failed: extracted module manifest not found."
            }

            Copy-Item (Join-Path $contentRoot '*') $modulePath -Recurse -Force
        }

        $loaded = Get-Module Pester -ListAvailable | Where-Object { $_.Version.Major -ge 5 } | Sort-Object Version -Descending | Select-Object -First 1
    }

    if (-not $loaded) {
        throw "Pester 5 could not be installed."
    }

    Import-Module $loaded.Path -Force
    return $loaded.Version
}

$version = Ensure-Pester5
Write-Log "Using Pester $version"

$config = New-PesterConfiguration
$config.Run.Path = $Path
$config.Run.PassThru = $true
$config.Output.Verbosity = 'Detailed'

$result = Invoke-Pester -Configuration $config
if (
    -not $result -or
    $result.FailedCount -gt 0 -or
    ($result.PSObject.Properties.Name -contains 'Result' -and $result.Result -ne 'Passed')
) {
    exit 1
}
