#Requires -Modules Pester

$ErrorActionPreference = 'Stop'
$IsCI = $env:PCSETUP_CI -eq '1'
# Script scope on purpose: -Skip: is evaluated at discovery, before BeforeAll runs.
$IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

BeforeAll {
    function Test-WingetPackageInstalled {
        param(
            [Parameter(Mandatory)]
            [string]$Id
        )

        $output = winget list --id $Id -e --accept-source-agreements 2>&1 | Out-String
        return ($LASTEXITCODE -eq 0 -and $output -match [regex]::Escape($Id))
    }

    function Test-ScoopPackageInstalled {
        param(
            [Parameter(Mandatory)]
            [string]$Package
        )

        if (-not (Get-Command scoop -ErrorAction SilentlyContinue)) { return $false }
        # Deliberately not "scoop list": a failed install stays listed forever with an empty
        # Version and Info='Install failed', so matching that text reports a broken app as
        # present. "scoop prefix" resolves the 'current' junction, which a failed install lacks.
        $prefix = & scoop prefix $Package 2>$null 6>$null
        return ($LASTEXITCODE -eq 0 -and $prefix -and (Test-Path $prefix))
    }

    function Get-CloudflaredPublicRoutes {
        $script = Get-Content (Join-Path $PSScriptRoot '..\cloudflared\verify-public-routes.mjs') -Raw
        $matches = [regex]::Matches($script, "\['([^']+)',\s*'([^']+)'\]")
        foreach ($match in $matches) {
            [pscustomobject]@{
                Hostname = $match.Groups[1].Value
                Url      = $match.Groups[2].Value
            }
        }
    }
}

# -----------------------------
# 0 - init-prereqs
# -----------------------------
Describe "0-init-prereqs" {
    It "script exists" {
        Test-Path (Join-Path $PSScriptRoot "..\0-init-prereqs.bat") | Should -BeTrue
    }
    It "Scoop installed" {
        (scoop --version 2>&1) | Should -Match '\S+'
    }
    It "Git installed" {
        (git --version 2>&1) | Should -Match 'git version'
    }
    It "Git binary exists" {
        ((Get-Command git -ErrorAction SilentlyContinue).Source) | Should -Not -BeNullOrEmpty
    }
    It "GitHub CLI installed" {
        (gh --version 2>&1 | Out-String) | Should -Match 'gh version'
    }
    # Node.js from this account's nvm-windows 2.x in link mode (2026-12-02, a per-user exception).
    It "Node.js runs from nvm's .nodejs junction" {
        $nvmHome = [Environment]::GetEnvironmentVariable('NVM_HOME', 'User')
        if (-not $nvmHome) { $nvmHome = Join-Path $env:LOCALAPPDATA 'Author Software\nvm' }
        Test-Path (Join-Path $nvmHome 'nvm.exe') | Should -BeTrue
        (Get-Item -LiteralPath (Join-Path $nvmHome '.nodejs') -Force).LinkType | Should -Be 'Junction'
        (& (Join-Path $nvmHome '.nodejs\node.exe') --version 2>&1) | Should -Match 'v\d+'
    }
    It "npm installed" {
        (npm --version 2>&1) | Should -Match '\d+\.\d+'
    }
    It "npm's global prefix is C:\ProgramData\npm for every account" -Skip:($IsCI) {
        [Environment]::GetEnvironmentVariable('NPM_CONFIG_PREFIX', 'Machine') | Should -Be (Join-Path $env:ProgramData 'npm')
    }
    It "Scoop's nvm, the old Node MSI and the machine nvm 1.x draft are gone" -Skip:($IsCI) {
        Test-Path "$env:ProgramFiles\nodejs\node.exe" | Should -BeFalse
        Test-Path "$env:ProgramData\nvm" | Should -BeFalse
        Test-Path "$env:SystemDrive\nvm4w\nodejs" | Should -BeFalse
        foreach ($name in 'NVM_HOME', 'NVM_SYMLINK') { [Environment]::GetEnvironmentVariable($name, 'Machine') | Should -BeNullOrEmpty }
        foreach ($scope in 'Machine', 'User') {
            @([Environment]::GetEnvironmentVariable('Path', $scope) -split ';' | Where-Object { $_ -match '\\scoop\\(apps|persist)\\nvm|%NVM_|\\ProgramData\\nvm|\\nvm4w\\' }) | Should -BeNullOrEmpty
        }
    }
    It "Chocolatey is neither installed nor used by step 0 or update-all" {
        $s = Get-Content (Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1") -Raw
        $code = (($s -split "`r?`n") | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
        $code | Should -Not -Match 'community\.chocolatey\.org|Get-Command choco|& choco'
        $upd = Get-Content (Join-Path $PSScriptRoot "..\update-all.bat") -Raw
        # update-all never runs choco; it only reports a Chocolatey still left with packages.
        (($upd -split "`r?`n") | Where-Object { $_ -notmatch 'echo #' }) -join "`n" | Should -Not -Match '& choco|choco(\.exe)?["'']?\s+(upgrade|outdated|install)'
        $upd | Should -Match 'Add-Failure "Chocolatey is still installed'
    }
    It "step 0 makes sure winget runs, and a missing winget outside CI is a failure" {
        $s = Get-Content (Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1") -Raw
        $s | Should -Match 'function Test-WingetRuns'
        $s | Should -Match 'function Ensure-Winget'
        $s | Should -Match "Add-AppxPackage -RegisterByFamilyName -MainPackage 'Microsoft\.DesktopAppInstaller_8wekyb3d8bbwe'"
        $s | Should -Match "\`$script:WingetReady = Ensure-Winget"
        $s | Should -Match "Failures\.Add\('winget \(App Installer\) does not run"
        # The silent Scoop fallback is recorded outside CI, a missing winget included.
        $s | Should -Match 'winget is not available; the portable Scoop copy is used instead'
    }
    It "step 0 owns gh, 7-Zip, the VC++ and .NET runtimes, all from Microsoft/vendor installers in machine scope" {
        $s = Get-Content (Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1") -Raw
        $s | Should -Match "-WingetId 'GitHub\.cli'"
        $s | Should -Match "-WingetId '7zip\.7zip'"
        # 7-Zip is Scoop's extractor: Scoop is switched to it before its own 7zip is retired.
        $s | Should -Match 'scoop config use_external_7zip true'
        $s.IndexOf('scoop config use_external_7zip true') | Should -BeLessThan $s.IndexOf("Remove-ScoopCopy -Package '7zip'")
        $s | Should -Match "Microsoft\.VCRedist\.2015\+\.x64"
        $s | Should -Match 'VC\\Runtimes\\\$Arch'
        $s | Should -Match "Remove-ScoopCopy -Package 'vcredist-aio'"
        $s | Should -Match "Microsoft\.DotNet\.DesktopRuntime\.8"
        $s | Should -Match "Microsoft\.DotNet\.DesktopRuntime\.9"
        # 6 is never installed (only retired: see "step 0 retires what the setup no longer uses").
        $s | Should -Not -Match "Id = 'Microsoft\.DotNet\.DesktopRuntime\.6'"
        $s | Should -Match "'--list-runtimes'"
        # The gh bootstrap is gone; only MinGit stays, as the CI fallback, signature-checked.
        $s | Should -Not -Match "Install-BootstrapTool -Name 'gh'"
        $s | Should -Match "SignerPattern = 'Johannes Schindelin'"
        $s | Should -Match "Remove-BootstrapCopy 'gh'"
        # Versions are verified by running the tools.
        $s | Should -Match 'function Get-ToolVersion'
        foreach ($p in 'Get-ToolVersion -Exe $installedGit', 'Get-ToolVersion -Exe $installedPython', 'Get-ToolVersion -Exe $javaExe', 'Get-ToolVersion -Exe $node') {
            $s | Should -Match ([regex]::Escape($p))
        }
        # Script 2 no longer has its own 7-Zip row.
        Get-Content (Join-Path $PSScriptRoot "..\2-setup-windows.bat") -Raw | Should -Not -Match "Id = '7zip\.7zip'"
    }
    It "step 0 installs Node through this account's nvm-windows 2.x (link mode), with a machine npm prefix" {
        $s = Get-Content (Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1") -Raw
        $code = (($s -split "`r?`n") | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
        # nvm's own setup from its latest GitHub release (2.x names it nvm-<ver>-<arch>-setup.exe;
        # looking for 1.x's nvm-setup.exe found nothing), signature-checked, no machine /DIR (the
        # free 2.x build supports only its per-user root).
        $s | Should -Match "repos/coreybutler/nvm-windows/releases/latest"
        $s | Should -Match ([regex]::Escape("'^nvm-[\d.]+-' + `$arch + '-setup\.exe$'"))
        $s | Should -Match "SignerPattern 'Author Software Inc\\\.'"
        $code | Should -Not -Match '/DIR='
        # An official Node.js MSI is adopted by nvm's setup, which uninstalls it; a node.exe still
        # running from Program Files\nodejs makes that fail and the setup roll back (second PC,
        # 2026-12-02), so those processes are stopped first and the setup's log is kept.
        $s | Should -Match "'/OFFICIALNODE=adopt'"
        $s | Should -Match '"/LOG=\$setupLog"'
        $nvmInstall = $s.Substring($s.IndexOf('function Install-NvmDirect'))
        $nvmInstall.IndexOf('Stop-OfficialNodeProcesses') | Should -BeLessThan $nvmInstall.IndexOf("'/OFFICIALNODE=adopt'")
        $s | Should -Match "function Stop-OfficialNodeProcesses"
        $code | Should -Not -Match "Install-WingetPackage 'OpenJS\.NodeJS"
        $s | Should -Match "Join-Path \`$env:LOCALAPPDATA 'Author Software\\nvm'"
        # Link mode: node/npm run from <nvm>\.nodejs, never from the shims.
        $s | Should -Match "function Get-NvmNodeDir \{ return \(Join-Path \(Get-NvmHome\) '\.nodejs'\) \}"
        $s | Should -Match "@\('use', 'link'\)"
        $code | Should -Not -Match '\.shim'
        # Nothing of Node goes on the machine PATH or into machine variables.
        $code | Should -Not -Match "SetEnvironmentVariable\('NVM_(HOME|SYMLINK)', [^,]+, 'Machine'\)"
        $s | Should -Match "\[Environment\]::SetEnvironmentVariable\('NPM_CONFIG_PREFIX', \`$prefix, 'Machine'\)"
        $s | Should -Match "Set-PathEntryAfter -Scope Machine -Entry \`$prefix\)"
        $s | Should -Match "'config', 'get', 'prefix'"
        # Install, then prefix, then retire - a failed install never leaves no Node at all.
        $s.IndexOf('try { $nodeReady = [bool](Install-NodeLts) }') | Should -BeLessThan $s.IndexOf('elseif (-not (Set-NpmGlobalPrefix))')
        $s.IndexOf('elseif (-not (Set-NpmGlobalPrefix))') | Should -BeLessThan $s.IndexOf('if (-not (Remove-NodeMsi))')
        $s.IndexOf('if (-not (Remove-NodeMsi))') | Should -BeLessThan $s.IndexOf('if (-not (Remove-NvmLeftovers))')
        # Scoop's nvm uninstaller deletes NVM_HOME, so the user environment is re-asserted after it.
        $leftovers = $s.Substring($s.IndexOf('function Remove-NvmLeftovers'))
        $leftovers.IndexOf("Remove-ScoopCopy -Package 'nvm'") | Should -BeLessThan $leftovers.IndexOf('Set-NvmUserEnvironment')
    }
    It "step 0 keeps the user's Scoop shims off the machine PATH and the global shims after Windows' folders" {
        $s = Get-Content (Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1") -Raw
        $s | Should -Match 'function Repair-ScoopMachinePath'
        $s | Should -Match "if \(-not \(Repair-ScoopMachinePath\)\)"
        $s | Should -Not -Match 'Set-PathEntryFirst'
        # PATH is edited with the .NET registry API so REG_EXPAND_SZ and %VAR% entries survive.
        $s | Should -Match 'DoNotExpandEnvironmentNames'
        $s | Should -Match 'RegistryValueKind\]::ExpandString'
    }
    It "Set-PathEntryAfter and Remove-PathEntries place and remove entries (against a scratch PATH)" {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1"), [ref]$null, [ref]$null)
        foreach ($name in 'ConvertTo-PathKey', 'Set-PathEntryAfter', 'Remove-PathEntries') {
            $fn = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
            . ([scriptblock]::Create($fn.Extent.Text))
        }
        # The registry is replaced by an in-memory PATH for the test.
        $script:fakePath = @('C:\Windows\system32', 'C:\Windows', 'C:\Tools', 'C:\Users\x\scoop\shims')
        function Get-PathParts { param($Scope) return $script:fakePath }
        function Set-PathParts { param($Scope, [string[]]$Parts) $script:fakePath = @($Parts) }
        function Write-Host { }
        Set-PathEntryAfter -Scope Machine -Entry 'C:\ProgramData\scoop\shims' -After @('C:\Windows\system32', 'C:\Windows') | Should -BeTrue
        ($script:fakePath -join ';') | Should -Be 'C:\Windows\system32;C:\Windows;C:\ProgramData\scoop\shims;C:\Tools;C:\Users\x\scoop\shims'
        # Already in place: nothing moves.
        Set-PathEntryAfter -Scope Machine -Entry 'C:\ProgramData\scoop\shims\' -After @('C:\Windows') | Should -BeTrue
        $script:fakePath.Count | Should -Be 5
        Remove-PathEntries -Scope Machine -Match { param($p) $p -like '*\users\*\scoop\shims' } | Should -BeTrue
        ($script:fakePath -join ';') | Should -Be 'C:\Windows\system32;C:\Windows;C:\ProgramData\scoop\shims;C:\Tools'
    }
    It "step 0 restricts C:\ProgramData\PCSetup and the logs folder to administrators" {
        $s = Get-Content (Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1") -Raw
        $s | Should -Match 'function Set-DirectoryAcl'
        $s | Should -Match 'if \(-not \(Set-DirectoryAcl -Path \(Split-Path -Parent \$script:RebootFlagPath\)\)\)'
        $s | Should -Match 'SetAccessRuleProtection\(\$true, \$false\)'
        foreach ($f in 'sources\start-log.ps1', 'remote-call.ps1') {
            $t = Get-Content (Join-Path $PSScriptRoot "..\$f") -Raw
            $t | Should -Match "'S-1-5-32-544', 'S-1-5-18'" -Because "$f restricts C:\PCSetup-logs"
            $t | Should -Match 'SetAccessRuleProtection\(\$true, \$false\)'
        }
    }
    It "WSL presence is decided by the WSL package, never by wsl.exe's localized text" {
        $s = Get-Content (Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1") -Raw
        $s | Should -Match 'function Test-WslInstalled'
        $code = (($s -split "`r?`n") | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
        $code | Should -Not -Match "-match 'not installed'"
        $code | Should -Not -Match "-notmatch 'not installed'"
        $s | Should -Match 'if \(Ensure-HypervisorBoot\)'
    }
    It "step 0 owns the CPU cap and the WSL memory cap (moved from script 2)" {
        $s = Get-Content (Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1") -Raw
        $s | Should -Match 'powercfg /setacvalueindex \$s SUB_PROCESSOR PROCTHROTTLEMAX 90'
        $s | Should -Match 'powercfg /setdcvalueindex \$s SUB_PROCESSOR PROCTHROTTLEMAX 90'
        $s | Should -Match "Failures\.Add\('CPU maximum processor state \(see above\)'\)"
        # The 90 % cap comes after the power plan is chosen, so it covers that plan too.
        $s.IndexOf("Invoke-Logged 'CPU maximum processor state'") | Should -BeGreaterThan $s.IndexOf("Invoke-Logged 'Power settings'")
        # An existing .wslconfig is the user's and is never overwritten.
        $s | Should -Match 'function Set-WslMemoryCap'
        $s | Should -Match 'if \(-not \(Test-Path -LiteralPath \$wslCfg\)\) \{'
        $s | Should -Match 'memory=4GB'
        $bat = Get-Content (Join-Path $PSScriptRoot "..\2-setup-windows.bat") -Raw
        $batCode = (($bat -split "`r?`n") | Where-Object { $_ -notmatch 'echo\s+#' -and $_ -notmatch '^\s*::' }) -join "`n"
        $batCode | Should -Not -Match 'PROCTHROTTLEMAX'
        $batCode | Should -Not -Match '\.wslconfig'
    }
    It "initialization owns WSL prerequisites for console routes" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1") -Raw
        $script | Should -Match 'Enable-WslPrerequisites'
        $script | Should -Match 'Microsoft-Windows-Subsystem-Linux'
        $script | Should -Match 'VirtualMachinePlatform'
        $script | Should -Match 'HypervisorPlatform'
        # Full Hyper-V is not enabled any more (2026-12-01): WSL2 never needed it and Home lacks it.
        $script | Should -Match "foreach \(\`$featureName in @\('Microsoft-Windows-Subsystem-Linux', 'VirtualMachinePlatform', 'HypervisorPlatform'\)\)"
        $script | Should -Match 'Ubuntu-24\.04'
        $script | Should -Match 'Microsoft\.WSL'
        $script | Should -Match 'Canonical\.Ubuntu\.2404'
        $script | Should -Match 'ubuntu2404\.exe'
        $script | Should -Match "install', '--root"
        # Set and read back from `bcdedit /enum {current}`; a hypervisorlaunchtype that does not stick is a failure.
        $script | Should -Match "foreach \(\`$setting in 'hypervisorlaunchtype', 'vsmlaunchtype'\)"
        $script | Should -Match 'bcdedit /set \$setting auto'
        $script | Should -Match "Failures\.Add\('bcdedit hypervisorlaunchtype=auto'\)"
        $script | Should -Match "--install', '--no-distribution"
        $script | Should -Match "--install'\)"
    }
    It "turns dark mode on first, before any package manager work" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1") -Raw
        $script | Should -Match 'function Set-DarkMode'
        # Applies the shipped theme (instant, same as double-clicking it) and writes the two
        # Personalize values the locked Settings page would have written.
        $script | Should -Match 'Resources\\Themes\\dark\.theme'
        $script | Should -Match 'AppsUseLightTheme'
        $script | Should -Match 'SystemUsesLightTheme'
        $script | Should -Match 'ImmersiveColorSet'
        # It must run before the Git install so the desktop is dark while the rest installs.
        $script.IndexOf('Set-DarkMode') | Should -BeLessThan $script.IndexOf('$installedGit = Get-InstalledGit')
        # Server Core has no theme engine or desktop session; the step skips there.
        $script | Should -Match "PCSETUP_CI -eq '1'\) \{[^}]*skipping dark mode"
    }
    It "makes File Explorer open on This PC, not Home, next to the theme (2026-12-01)" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1") -Raw
        $script | Should -Match 'function Set-ExplorerOpensThisPC'
        # LaunchTo: 1 = This PC, 2 = Home. Written and read back through the .NET registry API.
        $script | Should -Match "SetValue\('LaunchTo', 1, \[Microsoft\.Win32\.RegistryValueKind\]::DWord\)"
        $script | Should -Match "Invoke-Logged 'File Explorer opens on This PC'"
        $script | Should -Match "PCSETUP_CI -eq '1'\) \{[^}]*File Explorer start folder"
        # Right after the dark mode step, before anything downloads.
        $call = $script.IndexOf("Invoke-Logged 'File Explorer opens on This PC'")
        $call | Should -BeGreaterThan $script.IndexOf("Invoke-Logged 'Dark mode'")
        $call | Should -BeLessThan $script.IndexOf("Invoke-Logged 'Power settings'")
    }
    It "sets a Windows Spotlight wallpaper with dark mode, and clears the policy that blocks it" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1") -Raw
        $script | Should -Match 'WindowsSpotlight=1'
        $script | Should -Match 'dark-spotlight\.theme'
        # With this policy set, Spotlight stays EnabledState=0 (SpotlightDisabledReason 0x66).
        $script | Should -Match "Value = 'DisableCloudOptimizedContent'"
        $script | Should -Match "GetValue\('EnabledState'"
        # The theme engine renames its copy "dark-spotlight (2).theme"; an exact-name match failed.
        $script | Should -Match 'GetFileNameWithoutExtension\(\$current\) -like "\$base\*"'
    }
    It "turns the .githooks pre-commit hook on in PCSetup checkouts (no clone carries core.hooksPath)" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1") -Raw
        $script | Should -Match 'function Enable-PCSetupGitHooks'
        $script | Should -Match 'config --local core\.hooksPath \.githooks'
        # After the Git install - git does not exist before it on a fresh machine.
        $script.IndexOf("Invoke-Logged 'git hooks'") | Should -BeGreaterThan $script.IndexOf('$installedGit = Get-InstalledGit')
        Get-Content (Join-Path $PSScriptRoot "run-tests.ps1") -Raw | Should -Match 'config --local core\.hooksPath \.githooks'
        Test-Path (Join-Path $PSScriptRoot '..\.githooks\pre-commit') | Should -BeTrue
    }
    It "puts the Control Panel Sound shortcut on the desktop, byte for byte" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1") -Raw
        $script | Should -Match 'function Add-SoundDesktopShortcut'
        $b64 = [regex]::Match($script, "Add-SoundDesktopShortcut[\s\S]*?FromBase64String\('([^']+)'\)").Groups[1].Value
        $bytes = [Convert]::FromBase64String($b64)
        $bytes.Length | Should -Be 146
        # Shell link header, and the Sound item's GUID {F2DDFC82-8F12-4CDD-B7DC-D4FE1425AA4D} in the ID list.
        [BitConverter]::ToUInt32($bytes, 0) | Should -Be 0x4C
        $hex = [BitConverter]::ToString($bytes)
        $hex | Should -Match ([regex]::Escape([BitConverter]::ToString(([guid]'F2DDFC82-8F12-4CDD-B7DC-D4FE1425AA4D').ToByteArray())))
        $script | Should -Match "PCSETUP_CI -eq '1'\) \{[^}]*skipping the Sound desktop shortcut"
    }
    It "sets best performance and never-sleep power, screen still turning off" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1") -Raw
        $script | Should -Match 'function Set-PerformancePowerNoSleep'
        $script | Should -Match 'ded574b5-45a0-4f42-8737-46345c09c238'
        $script | Should -Match 'PowerSetActiveOverlayScheme'
        $script | Should -Match 'SCHEME_MIN'
        $script | Should -Match "'standby-timeout';\s+Sub = 'SUB_SLEEP'; Setting = 'STANDBYIDLE';\s+Ac = 0;\s+Dc = 0"
        $script | Should -Match "'hibernate-timeout'; Sub = 'SUB_SLEEP'; Setting = 'HIBERNATEIDLE'; Ac = 0;\s+Dc = 0"
        $script | Should -Match "'monitor-timeout';\s+Sub = 'SUB_VIDEO'; Setting = 'VIDEOIDLE';\s+Ac = 10; Dc = 5"
        $script | Should -Match "PCSETUP_CI -eq '1'\) \{[^}]*skipping power settings"
        # Before the downloads, so sleep cannot interrupt step 0 itself.
        $script.IndexOf("Invoke-Logged 'Power settings'") | Should -BeLessThan $script.IndexOf('$installedGit = Get-InstalledGit')
    }
    It "DISM feature enables run behind the shared live status line and are verified" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1") -Raw
        $helper = Get-Content (Join-Path $PSScriptRoot "..\sources\status-line.ps1") -Raw
        # The helper is shared with the generated scripts of 2/3/6, so it lives in sources\
        # (already on remote-call.ps1's allowlist) and step 0 dot-sources it.
        $script | Should -Match "\. \(Join-Path \`$PSScriptRoot 'status-line\.ps1'\)"
        $script | Should -Not -Match 'function Invoke-CommandWithStatus'
        $helper | Should -Match 'function Invoke-CommandWithStatus'
        $script | Should -Match 'function Enable-WindowsFeature'
        $script | Should -Match "Enable-WindowsFeature -FeatureName 'NetFx3'"
        $script | Should -Match "WatchProcess\s*=\s*@\('TiWorker', 'TrustedInstaller'\)"
        # The download half of a DISM enable runs in svchost-hosted services; they are resolved
        # to PIDs through Win32_Service so the CPU figure moves during that phase too.
        $script | Should -Match "WatchService\s*=\s*@\('wuauserv', 'DoSvc', 'BITS', 'TrustedInstaller'\)"
        $helper | Should -Match 'Win32_Service'
        # No bare dism call may remain: it draws its own bar, which cannot tell "downloading
        # from Windows Update" from "hung", and nothing verified the feature afterwards.
        $script | Should -Not -Match '& dism\.exe'
        # A feature this edition does not have (Hyper-V on Windows 11 Home: DISM 0x800F080C,
        # Get-WindowsOptionalFeature returns nothing) is reported as unavailable, not failed,
        # and the WSL loop moves on without asking for a manual enable + reboot.
        $script | Should -Match 'function Test-WindowsFeatureAvailable'
        $script | Should -Match "return 'NotAvailable'"
        $script | Should -Match "if \(\`$result -eq 'NotAvailable'\) \{"
        # The silent capture wrapper (wsl --install, distro registration) goes through the
        # status line too, and no Start-Process -Wait is left in step 0.
        $script | Should -Match 'function Invoke-ProcessCapture[\s\S]*Invoke-CommandWithStatus -Label'
        $code = (($script -split "`r?`n") | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
        $code | Should -Not -Match 'Start-Process[^\n]*-Wait'
        $helper | Should -Match 'RedirectStandardOutput\s*=\s*\$stdout'
        # Without touching .Handle, .ExitCode is $null once the process has exited (5.1 quirk),
        # and DISM's 3010 "reboot required" would be lost.
        $helper | Should -Match '\$null = \$proc\.Handle'
        # The signals that move while DISM's own percentage sits still.
        $helper | Should -Match 'GetAllNetworkInterfaces'
        $helper | Should -Match 'TotalProcessorTime'
    }
    It "WSL installer and Ubuntu image are prefetched in the background into a verified cache" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1") -Raw
        foreach ($fn in 'Start-CachedDownload', 'Complete-CachedDownload', 'Resolve-WslDownloads', 'Test-CachedMsiSignature', 'Test-CachedImageChecksum', 'Get-FileSha256') {
            $script | Should -Match "function $fn"
        }
        # First-party sources only, resumable curl, and both files verified before use.
        $script | Should -Match 'api\.github\.com/repos/microsoft/WSL/releases/latest'
        $script | Should -Match 'cloud-images\.ubuntu\.com/wsl/releases/24\.04/current'
        $script | Should -Match "'-C', '-'"
        $script | Should -Match 'Get-AuthenticodeSignature'
        $script | Should -Match 'SHA256SUMS'
        $script | Should -Match "'--install', '--from-file', \`$image, '--name', \`$DistroName, '--no-launch'"
        $script | Should -Match "'/i', \`$msiPath, '/quiet', '/norestart'"
        # Started before the Git install; unfinished downloads are completed at the very end.
        $script.IndexOf("Start-CachedDownload -Label 'WSL installer'") | Should -BeLessThan $script.IndexOf('$installedGit = Get-InstalledGit')
        $script.IndexOf('Finishing the $($pending.Label) download') | Should -BeGreaterThan $script.LastIndexOf('Enable-WslPrerequisites')
        $script | Should -Match "PCSETUP_CI -eq '1'\) \{[^}]*skipping the WSL prefetch"

        # Mechanics without the network: curl handles file:// URLs, so a temp file stands in for
        # the 360 MB image. The helpers are extracted from the real script.
        . (Join-Path $PSScriptRoot "..\sources\status-line.ps1")
        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1"), [ref]$tokens, [ref]$errors)
        foreach ($name in 'Get-FileSha256', 'Start-CachedDownload', 'Complete-CachedDownload') {
            $fn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true) | Select-Object -First 1
            Invoke-Expression $fn.Extent.Text
        }
        $script:CacheDir = Join-Path $env:TEMP "pcsetup-test-cache-$([guid]::NewGuid().ToString('N'))"
        $srcFile = Join-Path $env:TEMP "pcsetup-test-src-$([guid]::NewGuid().ToString('N')).bin"
        try {
            $bytes = New-Object byte[] 300000
            (New-Object Random 7).NextBytes($bytes)
            [IO.File]::WriteAllBytes($srcFile, $bytes)
            $url = 'file:///' + ($srcFile -replace '\\', '/')
            $pending = Start-CachedDownload -Label 'test blob' -Url $url -FileName 'blob.bin'
            $pending | Should -Not -BeNullOrEmpty
            $path = Complete-CachedDownload -Pending $pending
            $path | Should -Be (Join-Path $script:CacheDir 'blob.bin')
            (Get-Item $path).Length | Should -Be 300000
            (Get-FileSha256 $path) | Should -Be (Get-FileSha256 $srcFile)
            Test-Path "$path.part" | Should -BeFalse
            # Second time: already cached, nothing started, same path returned.
            (Start-CachedDownload -Label 'test blob' -Url $url -FileName 'blob.bin') | Should -BeNullOrEmpty
            (Complete-CachedDownload -Pending $null -Destination $path) | Should -Be $path
            # Collecting the same job twice returns the recorded result without waiting again.
            (Complete-CachedDownload -Pending $pending) | Should -Be $path
            # A failed download leaves nothing behind and reports ''.
            $bad = Start-CachedDownload -Label 'missing blob' -Url 'file:///C:/pcsetup-does-not-exist.bin' -FileName 'missing.bin'
            (Complete-CachedDownload -Pending $bad) | Should -Be ''
            Test-Path (Join-Path $script:CacheDir 'missing.bin') | Should -BeFalse
        }
        finally {
            Remove-Item $script:CacheDir, $srcFile -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    It "winget installs run behind the status line, which shows the tool's last output line" {
        # winget draws its bar only on a console it owns; captured, it prints nothing during a
        # download, so a 600 MB WSL package looked hung. The status line adds the last stdout
        # line for tools without a percentage ("Downloading https://...").
        . (Join-Path $PSScriptRoot "..\sources\status-line.ps1")
        $sample = "Found 7-Zip [7zip.7zip] Version 26.03`r`nDownloading https://www.7-zip.org/a/7z2603-x64.msi`r`n"
        Get-LastOutputLine $sample | Should -Be 'Downloading https://www.7-zip.org/a/7z2603-x64.msi'
        Get-LastOutputLine "a`r  [=== 50% ===]  `r [=== 51% ===] " | Should -Be '[=== 51% ===]'
        Get-LastOutputLine '' | Should -Be ''
        $helper = Get-Content (Join-Path $PSScriptRoot "..\sources\status-line.ps1") -Raw
        $helper | Should -Match 'Get-LastOutputLine \$outText'
        $script = Get-Content (Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1") -Raw
        $script | Should -Not -Match '& winget install'
        $script | Should -Match "Invoke-CommandWithStatus -Label `"Installing \`$Name \(winget\)`" -FilePath 'winget\.exe'"
        $script | Should -Match "'--disable-interactivity'"
        foreach ($bat in '2-setup-windows.bat', '6-setup-games.bat') {
            $text = Get-Content (Join-Path $PSScriptRoot "..\$bat") -Raw
            $text | Should -Not -Match '\^& winget install'
            $text | Should -Match 'Invoke-CommandWithStatus -Label "Installing \$displayName \(winget\)" -FilePath winget\.exe'
            $text | Should -Match '--disable-interactivity'
        }
    }
    It "QuickEdit is switched off for the console so a stray click cannot pause an unattended run" {
        # QuickEdit selection ("Select Administrator: Windows PowerShell" in the title) blocks
        # every write until Esc. remote-call.ps1 switches it off before the download (its own
        # inline copy - status-line.ps1 is not on disk yet), step 0 again via the shared helper.
        $helper = Get-Content (Join-Path $PSScriptRoot "..\sources\status-line.ps1") -Raw
        $helper | Should -Match 'function Disable-ConsoleQuickEdit'
        $helper | Should -Match 'SetConsoleMode'
        $script = Get-Content (Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1") -Raw
        $script | Should -Match 'if \(Disable-ConsoleQuickEdit\)'
        $script.IndexOf('Disable-ConsoleQuickEdit') | Should -BeLessThan $script.IndexOf("Invoke-Logged 'Dark mode'")
        $remote = Get-Content (Join-Path $PSScriptRoot "..\remote-call.ps1") -Raw
        $remote | Should -Match 'SetConsoleMode\(\$consoleIn'
        $remote | Should -Match '-bnot \[uint32\]0x40'
    }
    It "Delivery Optimization is set to HTTP-only before the first download, as tuning not a prerequisite" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1") -Raw
        $script | Should -Match 'function Set-DeliveryOptimizationHttpOnly'
        $script | Should -Match 'SOFTWARE\\Policies\\Microsoft\\Windows\\DeliveryOptimization'
        $script | Should -Match "SetValue\('DODownloadMode', 0"
        # Runs before the Git install (the first big download) and after dark mode.
        $script.IndexOf("Invoke-Logged 'Delivery Optimization'") | Should -BeGreaterThan $script.IndexOf("Invoke-Logged 'Dark mode'")
        $script.IndexOf("Invoke-Logged 'Delivery Optimization'") | Should -BeLessThan $script.IndexOf('$installedGit = Get-InstalledGit')
        # A refused policy write is a warning, never a recorded failure.
        $script | Should -Match 'Delivery Optimization could not be set to HTTP-only; continuing'
        $script | Should -Match "PCSETUP_CI -eq '1'\) \{[^}]*skipping Delivery Optimization"
    }
    It "script 3 only checks Node, npm and the machine prefix that step 0 owns, and verifies each CLI from the prefix" {
        $bat = Get-Content (Join-Path $PSScriptRoot "..\3-setup-node.bat") -Raw
        $code = ($bat -split "`r?`n" | Where-Object { $_ -notmatch 'echo\s+#' -and $_ -notmatch '^\s*::' }) -join "`n"
        $bat | Should -Match "foreach \(\`$tool in 'node', 'npm'\)"
        $code | Should -Not -Match 'nvm'
        $bat | Should -Match '"/c npm install -g \$package'
        $bat | Should -Match "\`$expectedPrefix = Join-Path \`$env:ProgramData 'npm'"
        $bat | Should -Match '"npm config get prefix"'
        $bat | Should -Match 'Run 0-init-prereqs\.bat first'
        # The CLI is run from the prefix; a shim on PATH is not proof it works.
        $bat | Should -Match "\`$shim = Join-Path \`$expectedPrefix \(\`$command \+ '\.cmd'\)"
        foreach ($row in "Package = '@openai/codex'", "Package = '@github/copilot'", "Package = 'pnpm'") { $bat | Should -Match ([regex]::Escape($row)) }
        # Script 3 no longer touches PATH; step 0 put the prefix on the machine PATH.
        $code | Should -Not -Match "SetEnvironmentVariable\('Path'"
    }
    It "NetFx3 is enabled from install media when sources\sxs is reachable, else Windows Update" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1") -Raw
        $script | Should -Match "Find-FeaturePayloadSource -Pattern '\*netfx3\*\.cab'"
        $script | Should -Match "-DisplayName '\.NET Framework 3\.5' -Source \`$netfxSource"
        # Started in the background right after the DO tuning, before the first download, and
        # collected (status line attached if still running) just before the WSL features - the
        # next DISM call, which cannot overlap with it.
        $script | Should -Match "\`$netfxPending = Start-WindowsFeatureEnable -FeatureName 'NetFx3'"
        $script.IndexOf("Start-WindowsFeatureEnable -FeatureName 'NetFx3'") | Should -BeLessThan $script.IndexOf('$installedGit = Get-InstalledGit')
        $script | Should -Match "-Source \`$netfxSource -Started \`$netfxPending"
        # Collected after Node ('& nvm use lts' once made this IndexOf -1, so the check always passed).
        $script.IndexOf('$nodeReady = [bool](Install-NodeLts)') | Should -BeGreaterThan 0
        $script.IndexOf('-Started $netfxPending') | Should -BeGreaterThan $script.IndexOf('$nodeReady = [bool](Install-NodeLts)')
        $script.IndexOf('-Started $netfxPending') | Should -BeLessThan $script.LastIndexOf('Enable-WslPrerequisites')
        $helper = Get-Content (Join-Path $PSScriptRoot "..\sources\status-line.ps1") -Raw
        $helper | Should -Match 'function Start-CommandCapture'
        $helper | Should -Match 'function Wait-CommandWithStatus'
        # /LimitAccess is what keeps DISM off Windows Update; without it the media is only a hint.
        $script | Should -Match '"/Source:\$Source", ''/LimitAccess'''
        # And a media attempt that does not verify must fall through to the plain attempt.
        $script | Should -Match 'retrying through Windows Update'

        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1"), [ref]$tokens, [ref]$errors)
        $fn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Find-FeaturePayloadSource' }, $true) | Select-Object -First 1
        $fn | Should -Not -BeNullOrEmpty
        Invoke-Expression $fn.Extent.Text
        $root = Join-Path $env:TEMP "pcsetup-test-media-$([guid]::NewGuid().ToString('N'))"
        $empty = Join-Path $env:TEMP "pcsetup-test-nomedia-$([guid]::NewGuid().ToString('N'))"
        try {
            $sxs = Join-Path $root 'sources\sxs'
            New-Item -ItemType Directory -Path $sxs, (Join-Path $empty 'sources\sxs') -Force | Out-Null
            Set-Content (Join-Path $sxs 'microsoft-windows-netfx3-ondemand-package~31bf3856ad364e35~amd64~~.cab') 'x'
            Find-FeaturePayloadSource -Pattern '*netfx3*.cab' -Roots @($empty, $root) | Should -Be $sxs
            Find-FeaturePayloadSource -Pattern '*netfx3*.cab' -Roots @($empty) | Should -Be ''
            Find-FeaturePayloadSource -Pattern '*netfx3*.cab' -Roots @('Q:\does-not-exist\') | Should -Be ''
        }
        finally { Remove-Item $root, $empty -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It "stops the distro fallback chain as soon as wsl.exe says the VM cannot be created" {
        # Seen in the VirtualBox VM (no nested VT-x): the cached-image registration failed with
        # Wsl/Service/RegisterDistro/CreateVm/HCS/HCS_E_HYPERV_NOT_INSTALLED, and the script then
        # ran the online install (2m50s, 395 MB), the legacy syntax (4m14s, 389 MB), the winget
        # Ubuntu app (1m47s, 358 MB) and ubuntu2404 install --root (0x80370102) - four more
        # failures with the same cause. Every install method needs the same VM, so once wsl.exe
        # reports it cannot be created the chain must stop and name the real cause.
        $path = Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1"
        $script = Get-Content $path -Raw
        $script | Should -Match 'function Get-WslVmBlocker'

        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
        $blockerFn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-WslVmBlocker' }, $true) | Select-Object -First 1
        $blockerFn | Should -Not -BeNullOrEmpty
        Invoke-Expression $blockerFn.Extent.Text

        # The exact lines from the screenshot, plus the NUL-laden UTF-16 shape wsl.exe emits.
        (Get-WslVmBlocker 'Error code: Wsl/Service/RegisterDistro/CreateVm/HCS/HCS_E_HYPERV_NOT_INSTALLED') | Should -Not -BeNullOrEmpty
        (Get-WslVmBlocker "Installing, this may take a few minutes...`nWslRegisterDistribution failed with error: 0x80370102`nPlease enable the Virtual Machine Platform Windows feature and ensure virtualization is enabled in the BIOS.") | Should -Not -BeNullOrEmpty
        (Get-WslVmBlocker "E`0r`0r`0o`0r`0 `0c`0o`0d`0e`0:`0 `0W`0s`0l`0/`0H`0C`0S`0_`0E`0_`0H`0Y`0P`0E`0R`0V`0_`0N`0O`0T`0_`0I`0N`0S`0T`0A`0L`0L`0E`0D`0") | Should -Not -BeNullOrEmpty
        # Failures a later method can still fix are not blockers.
        (Get-WslVmBlocker 'Error code: Wsl/InstallDistro/WSL_E_DISTRO_NOT_FOUND') | Should -Be ''
        (Get-WslVmBlocker 'Installing: Virtual Machine Platform') | Should -Be ''
        (Get-WslVmBlocker '') | Should -Be ''
        (Get-WslVmBlocker $null) | Should -Be ''

        # Every attempt in Install-WslDistro is followed by the check, so no method runs after a
        # blocker has been seen, and the ubuntu2404 registration reports the same cause.
        $installFn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Install-WslDistro' }, $true) | Select-Object -First 1
        $attempts = ([regex]::Matches($installFn.Extent.Text, 'Invoke-ProcessCapture')).Count
        $attempts | Should -BeGreaterThan 2
        ([regex]::Matches($installFn.Extent.Text, 'Get-WslVmBlocker')).Count | Should -BeGreaterOrEqual $attempts
        $registerFn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Register-UbuntuDistro' }, $true) | Select-Object -First 1
        $registerFn.Extent.Text | Should -Match 'Get-WslVmBlocker'
        # The message must say what to do on each kind of machine, not just "not ready".
        $script | Should -Match 'nested virtualization'
        $script | Should -Match 'ExposeVirtualizationExtensions'

        # Behaviour, not text: run the real Install-WslDistro with wsl.exe stubbed to fail the
        # way the VM did. Exactly one attempt may run, and winget must never be reached.
        Invoke-Expression $installFn.Extent.Text
        $script:calls = New-Object System.Collections.Generic.List[string]
        function Test-WslDistroRegistered { param($DistroName) return $false }
        function Complete-CachedDownload { param($Pending, $Destination) return 'C:\cache\ubuntu.tar.gz' }
        function Test-CachedImageChecksum { param($Path, $SumsUrl) return $true }
        function Get-LastOutputLine { param($Text) return "$Text" }
        function Install-WingetPackage { $script:calls.Add('winget'); return $true }
        function Register-UbuntuDistro { $script:calls.Add('register'); return $true }
        function Invoke-ProcessCapture {
            param($FilePath, $ArgumentList, $Label)
            $script:calls.Add("capture: $($ArgumentList -join ' ')")
            return [pscustomobject]@{ ExitCode = -1; Output = "Error code: Wsl/Service/RegisterDistro/CreateVm/HCS/HCS_E_HYPERV_NOT_INSTALLED`n" }
        }
        $script:WslImagePending = $null; $script:WslImagePath = 'x'; $script:WslImageSumsUrl = 'x'
        $result = Install-WslDistro -DistroName 'Ubuntu-24.04' 6>$null
        $result | Should -BeFalse
        @($script:calls).Count | Should -Be 1
        $script:calls[0] | Should -Match '^capture: --install --from-file'

        # And when the cached image is absent, the online attempt is the one and only attempt.
        $script:calls.Clear()
        function Complete-CachedDownload { param($Pending, $Destination) return $null }
        Install-WslDistro -DistroName 'Ubuntu-24.04' 6>$null | Should -BeFalse
        @($script:calls) | Should -Be @('capture: --install -d Ubuntu-24.04 --no-launch')
    }
    It "status line runs a command to completion with exit code, output and empty args dropped" {
        . (Join-Path $PSScriptRoot "..\sources\status-line.ps1")
        $fake = Join-Path $env:TEMP "pcsetup-test-fake-$([guid]::NewGuid().ToString('N')).ps1"
        Set-Content $fake -Value @'
foreach ($p in 5, 37.8, 100) { [Console]::Out.Write("`r[=== $p% ===] "); Start-Sleep -Milliseconds 400 }
[Console]::Out.WriteLine()
'The operation completed successfully.'
[Console]::Error.WriteLine('warning on stderr')
exit 7
'@
        try {
            # An empty element in -ArgumentList used to be a Start-Process binding error; a caller
            # that builds arguments from variables can hand one over.
            $r = Invoke-CommandWithStatus -Label 'Fake install' -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '', '-ExecutionPolicy', 'Bypass', '-File', $fake) -WatchProcess @('powershell') -WatchService @('Dnscache', 'no-such-service')
            $r.ExitCode | Should -Be 7
            Get-ProgressPercent $r.Output | Should -Be 100
            $r.Output | Should -Match 'completed successfully'
            $r.Error | Should -Match 'warning on stderr'
            $r.Elapsed.TotalSeconds | Should -BeGreaterThan 1

            # Start now, do other work, attach later: the background .NET 3.5 pattern.
            $job = Start-CommandCapture -Label 'Background fake' -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $fake)
            Test-CommandCaptureRunning -Job $job | Should -BeTrue
            Start-Sleep -Milliseconds 300
            $r2 = Wait-CommandWithStatus -Job $job
            Test-CommandCaptureRunning -Job $job | Should -BeFalse
            $r2.ExitCode | Should -Be 7
            Get-ProgressPercent $r2.Output | Should -Be 100
            Test-Path -LiteralPath $job.Stdout | Should -BeFalse
        }
        finally { Remove-Item $fake -Force -ErrorAction SilentlyContinue }
    }
    It "status helpers parse DISM's redirected output and dism.log" {
        . (Join-Path $PSScriptRoot "..\sources\status-line.ps1")
        # Captured from `dism /Online /Enable-Feature /FeatureName:NetFx3` with stdout redirected:
        # the bar keeps coming, one CR-prefixed line per refresh.
        $dism = "Enabling feature(s)`r`n`r[           0.1%           ] `r`n`r[=====   35.0%       ] `r`n`r[=========70.5%===   ] `r`n"
        Get-ProgressPercent $dism | Should -Be 70.5
        Get-ProgressPercent "Deployment Image Servicing and Management tool`r`nVersion: 10.0.26100" | Should -BeNullOrEmpty
        Get-ProgressPercent '' | Should -BeNullOrEmpty

        # Real dism.log tail: CSI noise, PID/TID and "- CClass::Method" suffixes, and the bare
        # "DISM.EXE:" footer lines that must be skipped in favour of the last real message.
        $log = Join-Path $env:TEMP "pcsetup-test-dism-$([guid]::NewGuid().ToString('N')).log"
        @(
            "2026-09-18 02:57:08, Info                  DISM   DISM Package Manager: PID=33208 TID=42832 Loaded servicing stack for online use. - CDISMPackageManager::CreateCbsSession",
            "2026-09-18 02:57:08, Info                  CSI    00000001 Shim considered [l:123]'\??\C:\WINDOWS\WinSxS\amd64_microsoft-windows-servicingstack'",
            "2026-09-18 02:57:08, Info                  DISM   DISM.EXE: Image session has been closed. Reboot required=no.",
            "2026-09-18 02:57:08, Info                  DISM   DISM.EXE: "
        ) | Set-Content $log
        try {
            Get-DismLogMessage $log | Should -Be 'DISM.EXE: Image session has been closed. Reboot required=no.'
            Set-Content $log "2026-09-18 02:57:08, Info                  DISM   DISM Package Manager: PID=1 TID=2 Finalizing CBS core. - CDISMPackageManager::Finalize"
            Get-DismLogMessage $log | Should -Be 'DISM Package Manager: Finalizing CBS core.'
            Get-DismLogMessage (Join-Path $env:TEMP 'does-not-exist-pcsetup.log') | Should -Be ''
        }
        finally { Remove-Item $log -Force -ErrorAction SilentlyContinue }
    }
    It "dark mode is on for the current user" -Skip:($IsCI) {
        $k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
        (Get-ItemProperty $k).AppsUseLightTheme   | Should -Be 0
        (Get-ItemProperty $k).SystemUsesLightTheme | Should -Be 0
    }
    It ".NET 8 desktop runtime installed" -Skip:($IsCI) {
        (dotnet --list-runtimes 2>&1 | Out-String) | Should -Match 'Microsoft\.WindowsDesktop\.App 8\.'
    }
    It ".NET 9 desktop runtime installed" -Skip:($IsCI) {
        (dotnet --list-runtimes 2>&1 | Out-String) | Should -Match 'Microsoft\.WindowsDesktop\.App 9\.'
    }
}

# -----------------------------
# 1 - delete-node-modules
# -----------------------------
Describe "1-delete-node-modules" {
    It "script exists" {
        Test-Path (Join-Path $PSScriptRoot "..\1-delete-node-modules.bat") | Should -BeTrue
    }
}

# -----------------------------
# 2 - setup-windows
# -----------------------------
Describe "2-setup-windows" {
    It "post-install checks wait for installers that hand off to an updater (Discord, Claude Desktop)" {
        $bat = Get-Content (Join-Path $PSScriptRoot "..\2-setup-windows.bat") -Raw
        # winget said "Successfully installed", the check taken the instant it returned said
        # FAILED, and the app was there seconds later (Discord and Claude Desktop, seen in the VM).
        $bat | Should -Match 'function Wait-InstalledCheck'
        $bat | Should -Match 'if \(Wait-InstalledCheck \{ Test-WingetApp \$id \}\)'
        # One direct installer left (Install-DirectExe); Chrome Remote Desktop's MSI became the
        # winget row Google.ChromeRemoteDesktopHost (machine scope) on 2026-12-01.
        (($bat -split "`r?`n") | Where-Object { $_ -match 'Wait-InstalledCheck \{ Test-Path \$installedPath \}' }).Count | Should -Be 1
        $bat | Should -Not -Match 'function Install-DirectMsi'
        $bat | Should -Match "Id = 'Google\.ChromeRemoteDesktopHost';\s+Name = 'Chrome Remote Desktop'; Scope = 'machine'"
        $bat | Should -Not -Match 'if \(Test-WingetApp \$id\) \{ Write-Host "\$displayName installed\."'
        # `& $check` inside an echo line: the & MUST be escaped or CMD splits the line there and
        # the generated function reads `if ($` (a real parse error that shipped for one round).
        $bat | Should -Match 'if \(\^& \$check\)'
        $games = Get-Content (Join-Path $PSScriptRoot "..\6-setup-games.bat") -Raw
        $games | Should -Match 'if \(Wait-InstalledCheck \{ Test-WingetApp \$id \}\)'
        $games | Should -Match 'if \(\^& \$check\)'
        # Nothing may kill an app the installer opened: the fix is to not open it in the first place.
        $bat | Should -Not -Match 'Stop-LaunchedApp|Stop-Process -Name Discord'
    }
    It "IceDrive installs before Dokan, never re-runs its installer, and is skipped when a Dokan driver already exists" {
        # IceDrive bundles an older Dokan and copies dokan2.sys with the shell copy UI: with a newer
        # driver already in System32\DRIVERS the installer stops on "Confirm File Replace" even
        # with /S (seen in the VM after Dokan was installed first).
        $bat = Get-Content (Join-Path $PSScriptRoot "..\2-setup-windows.bat") -Raw
        $code = (($bat -split "`r?`n") | Where-Object { $_ -notmatch 'echo #' }) -join "`n"
        $code | Should -Not -Match 'Ensure-DokanInstalled \^\| Out-Null\n[^\n]*\$ok = \$false'
        $code.IndexOf('Invoke-CommandWithStatus -Label "Installing IceDrive"') | Should -BeLessThan $code.IndexOf('Dokan missing after IceDrive install; installing it separately')
        $code | Should -Not -Match 'Installing IceDrive \(retry\)'
        $code | Should -Match 'elseif \(Test-DokanInstalled\) \{'
        # Not installed is a failure (named, with the way out), no longer a yellow "skipped".
        $code | Should -Match 'IceDrive NOT installed: a Dokan driver is already present'
        $code | Should -Match "Add-Failure 'IceDrive \(Dokan already present"
        $code | Should -Match 'Wait-InstalledCheck \{ Test-IceDriveInstalled \}'
        $opt = Get-Content (Join-Path $PSScriptRoot "..\optional\setup-optional-software.bat") -Raw
        $opt | Should -Match 'call :install_icedrive'
        $opt | Should -Match 'start /wait "" "%ICEDRIVE_INSTALLER%"'
    }
    It "Mudfish is not part of the unattended run; it lives in the optional script" {
        # Its installer stops on a driver-installation question no silent switch answers, which
        # blocked the whole run in the VM.
        $bat = Get-Content (Join-Path $PSScriptRoot "..\2-setup-windows.bat") -Raw
        (($bat -split "`r?`n") | Where-Object { $_ -match 'Mudfish' -and $_ -notmatch 'echo #' }).Count | Should -Be 0
        $opt = Get-Content (Join-Path $PSScriptRoot "..\optional\setup-optional-software.bat") -Raw
        $opt | Should -Match 'mudfish\.net/download'
        $opt | Should -Match 'start /wait "" "%MUDFISH_INSTALLER%"'
        # Batch files must stay CRLF (an LF .bat breaks goto/labels silently).
        $opt | Should -Not -Match '(?<!\r)\n'
    }
    It "NVIDIA App is skipped without an NVIDIA GPU and is optional with one" {
        $bat = Get-Content (Join-Path $PSScriptRoot "..\2-setup-windows.bat") -Raw
        $bat | Should -Match 'function Test-GpuVendor'
        $bat | Should -Match 'Win32_VideoController'
        $bat | Should -Match "Name = 'NVIDIA App'; Source = 'msstore'; RequiresGpu = 'NVIDIA'; Optional = \`$true"
        $bat | Should -Match 'if \(\$requiresGpu -and -not \(Test-GpuVendor \$requiresGpu\)\)'
        $bat | Should -Match 'elseif \(\$optional\) \{ Write-Host "\$displayName did not install; optional, continuing\."'
        $bat | Should -Match 'Install-WingetApp \$entry\.Id \$entry\.Name \$entry\.Source \$entry\.RequiresGpu \(\[bool\]\$entry\.Optional\)'
    }
    It "Stremio is a winget row and its addons are added and verified by sources\stremio-addons.ps1" {
        $bat = Get-Content (Join-Path $PSScriptRoot "..\2-setup-windows.bat") -Raw
        # Per-user: its Nullsoft installer has no all-users mode, so no Scope = 'machine'.
        $bat | Should -Match "@\{ Id = 'Stremio\.Stremio';\s+Name = 'Stremio' \}"
        $bat | Should -Match 'sources\\stremio-addons\.ps1" 2\^>\^&1 \^\| ForEach-Object'
        $bat | Should -Match "Add-Failure 'Stremio addons'"
        # The addons step comes after the winget loop that installs Stremio.
        $bat.IndexOf('sources\stremio-addons.ps1" 2') | Should -BeGreaterThan $bat.IndexOf('foreach ($entry in $wingetApps)')
    }
    It "Discord and Discord Canary are installed and verified by sources\repair-discord.ps1, never with -s or winget" {
        # -s lays the files down without registering the host in installer.db, so Discord usually
        # came out broken (InconsistentInstallerState). winget runs the installer with no switches
        # from the elevated setup. The helper installs in normal mode, unelevated, signature checked,
        # and verifies; script 2 records a failure for a channel that does not end up healthy.
        $bat = Get-Content (Join-Path $PSScriptRoot "..\2-setup-windows.bat") -Raw
        $bat | Should -Match "Channel = 'stable'; Name = 'Discord' \}, @\{ Channel = 'canary'; Name = 'Discord Canary' \}"
        $bat | Should -Match 'sources\\repair-discord\.ps1" -Channel \$discord\.Channel -SkipLaunchWhenHealthy'
        $bat | Should -Match 'Add-Failure \$discord\.Name'
        $bat | Should -Not -Match 'Install-DirectExe "Discord'
        $bat | Should -Not -Match "Id = 'Discord\.Discord"
        $bat | Should -Not -Match 'discord\.com/api/download\?platform=win|api/download/canary\?platform=win'
        # winget still recognises the installed app and would "upgrade" it interactively; Discord
        # updates itself, so update-all must leave both alone.
        $upd = Get-Content (Join-Path $PSScriptRoot "..\update-all.bat") -Raw
        $upd | Should -Match "'Discord\.Discord'\s*="
        $upd | Should -Match "'Discord\.Discord\.Canary'\s*="
    }
    It "direct installers run behind the shared status line, never a silent Start-Process -Wait" {
        $bat = Get-Content (Join-Path $PSScriptRoot "..\2-setup-windows.bat") -Raw
        $bat | Should -Match '>>"%SCRIPT%" echo \. "%~dp0sources\\status-line\.ps1"'
        $bat | Should -Not -Match 'Start-Process[^\r\n]*-Wait'
        $bat | Should -Match 'Invoke-CommandWithStatus -Label "Installing \$name" -FilePath \$tmp'
        $bat | Should -Match 'Invoke-CommandWithStatus -Label "Installing Dokan \(msi\)"[^\r\n]*-WatchProcess msiexec -WatchService msiserver'
        $bat | Should -Match 'Invoke-CommandWithStatus -Label "Installing IceDrive"'
    }
    It "Python installed" {
        (python --version 2>&1) | Should -Match 'Python \d+\.\d+'
    }
    It "7-Zip installed" {
        (Get-Command 7z -ErrorAction SilentlyContinue) | Should -Not -BeNullOrEmpty
    }
    It "Notepad++ installed" -Skip:($IsCI) {
        Test-WingetPackageInstalled -Id 'Notepad++.Notepad++' | Should -BeTrue
    }
    It "PuTTY installed" {
        (Get-Command putty -ErrorAction SilentlyContinue) | Should -Not -BeNullOrEmpty
    }
    It "VS Code installed" {
        (Get-Command code -ErrorAction SilentlyContinue) | Should -Not -BeNullOrEmpty
    }
    It "cloudflared installed (MSI)" {
        (Get-Command cloudflared -ErrorAction SilentlyContinue) | Should -Not -BeNullOrEmpty
    }
    It "cloudflared runs" {
        (cloudflared --version 2>&1) | Should -Match 'cloudflared version'
    }
    # GUI/winget-only — skip in CI containers
    # Real installers now (winget), not Scoop's portable copies: those had no context menu, no
    # associations and no Apps entry - WinRAR looked "not installed" because of it.
    It "WinRAR installed, with its Explorer context menu" -Skip:($IsCI) {
        Test-Path "$env:ProgramFiles\WinRAR\WinRAR.exe" | Should -BeTrue
        $k = [Microsoft.Win32.Registry]::ClassesRoot.OpenSubKey('*\shellex\ContextMenuHandlers\WinRAR')
        $k | Should -Not -BeNullOrEmpty
        $k.Close()
    }
    It "VLC installed" -Skip:($IsCI) {
        Test-Path "$env:ProgramFiles\VideoLAN\VLC\vlc.exe" | Should -BeTrue
    }
    It "Firefox installed" -Skip:($IsCI) {
        $installed = (Get-Command firefox -ErrorAction SilentlyContinue) -or
            (Test-Path "$env:ProgramFiles\Mozilla Firefox\firefox.exe") -or
            (Test-Path "${env:ProgramFiles(x86)}\Mozilla Firefox\firefox.exe") -or
            (Test-WingetPackageInstalled -Id 'Mozilla.Firefox')
        [bool]$installed | Should -BeTrue
    }
    It "WinSCP installed" -Skip:($IsCI) {
        Test-WingetPackageInstalled -Id 'WinSCP.WinSCP' | Should -BeTrue
    }
    It "EarTrumpet installed" -Skip:($IsCI) {
        Test-WingetPackageInstalled -Id 'File-New-Project.EarTrumpet' | Should -BeTrue
    }
    It "Sourcetree installed" -Skip:($IsCI) {
        $installed = (Get-Command SourceTree -ErrorAction SilentlyContinue) -or
            (Test-Path "$env:LOCALAPPDATA\SourceTree\SourceTree.exe") -or
            (Test-Path "$env:ProgramFiles\Atlassian\Sourcetree\SourceTree.exe") -or
            (Test-WingetPackageInstalled -Id 'Atlassian.Sourcetree')
        [bool]$installed | Should -BeTrue
    }
    It "GitHub Desktop installed" -Skip:($IsCI) {
        $installed = (Test-Path "$env:LOCALAPPDATA\GitHubDesktop\GitHubDesktop.exe") -or (Test-WingetPackageInstalled -Id 'GitHub.GitHubDesktop')
        $installed | Should -BeTrue
    }
    It "ProtonVPN installed" -Skip:($IsCI) {
        $installed = (Get-Command protonvpn -ErrorAction SilentlyContinue) -or
            (Test-Path "$env:ProgramFiles\Proton\VPN\ProtonVPN.exe") -or
            (Test-Path "$env:ProgramFiles\Proton\VPN\Proton VPN.exe") -or
            (Test-WingetPackageInstalled -Id 'Proton.ProtonVPN')
        [bool]$installed | Should -BeTrue
    }
    It "AdGuard installed" -Skip:($IsCI) {
        $installed = (Get-Command Adguard -ErrorAction SilentlyContinue) -or
            (Get-Command AdGuard -ErrorAction SilentlyContinue) -or
            (Test-Path "$env:ProgramFiles\Adguard\Adguard.exe") -or
            (Test-Path "$env:ProgramFiles\AdGuard\AdGuard.exe") -or
            (Test-WingetPackageInstalled -Id 'AdGuard.AdGuard')
        [bool]$installed | Should -BeTrue
    }
    It "Streamlabs OBS installed" -Skip:($IsCI) {
        $installed = (Get-Command streamlabs-obs -ErrorAction SilentlyContinue) -or
            (Test-Path "$env:ProgramFiles\Streamlabs OBS\Streamlabs OBS.exe") -or
            (Test-Path "$env:ProgramFiles\Streamlabs\Streamlabs Desktop\Streamlabs Desktop.exe") -or
            (Test-WingetPackageInstalled -Id 'Streamlabs.Streamlabs')
        [bool]$installed | Should -BeTrue
    }
    It "PowerShell 7 installed" -Skip:($IsCI) {
        $installed = (Get-Command pwsh -ErrorAction SilentlyContinue) -or
            (Test-Path 'C:\Program Files\PowerShell\7\pwsh.exe') -or
            (Test-WingetPackageInstalled -Id 'Microsoft.PowerShell')
        [bool]$installed | Should -BeTrue
    }
    It "WezTerm installed" -Skip:($IsCI) {
        Test-Path 'C:\Program Files\WezTerm\wezterm-gui.exe' | Should -BeTrue
    }
    It ".wezterm.lua deployed" -Skip:($IsCI) {
        Test-Path "$env:USERPROFILE\.wezterm.lua" | Should -BeTrue
    }
    It "Claude Desktop installed" -Skip:($IsCI) {
        # Squirrel build in LOCALAPPDATA until 2026; now an MSIX package named "Claude" (WindowsApps).
        $squirrel = Test-Path "$env:LOCALAPPDATA\AnthropicClaude\claude.exe"
        $msix = [bool](powershell -NoProfile -Command "Get-AppxPackage -Name Claude" 2>$null)
        ($squirrel -or $msix) | Should -BeTrue
    }
    It "Claude Code installed" -Skip:($IsCI) {
        (Get-Command claude -ErrorAction SilentlyContinue) | Should -Not -BeNullOrEmpty
    }
    It "GUI apps come from real installers; Scoop is left only for what has none" {
        # Scoop's GUI manifests are portable (zip, or the vendor setup opened with 7-Zip and never
        # run): no context menu, associations, Apps entry or services, one account only.
        $bat = Get-Content (Join-Path $PSScriptRoot "..\2-setup-windows.bat") -Raw
        $bat | Should -Not -Match '\$scoopApps'
        $scoopCalls = @([regex]::Matches($bat, "echo Install-ScoopApp '([^']+)'") | ForEach-Object { $_.Groups[1].Value })
        ($scoopCalls | Sort-Object) -join ',' | Should -Be 'JetBrainsMono-NF,ontopreplica'
        foreach ($pair in @("RARLab\.WinRAR';\s+Name = 'WinRAR';\s+Scoop = 'winrar'", "Google\.Chrome'", "VideoLAN\.VLC'", "Mozilla\.Firefox'", "Microsoft\.VisualStudioCode'.*Scope = 'machine'", "9NCBCSZSJRSB'.*Source = 'msstore'")) {
            $bat | Should -Match $pair
        }
        # Old portable copies are retired only after the installed one verified, never purged.
        $bat.IndexOf('. "%~dp0sources\remove-scoop-copy.ps1"') | Should -BeGreaterThan $bat.IndexOf('foreach ($entry in $wingetApps) { Install-WingetApp')
        $bat | Should -Match 'if \(-not \(Test-WingetApp \$entry\.Id\)\)'
        # WinRAR 7 registers only in the Win11 new menu; script 7 forces the classic one.
        $bat | Should -Match "SOFTWARE\\Classes\\\*\\shellex\\ContextMenuHandlers\\WinRAR"
        $bat | Should -Match "SetValue\('LegacyMenu', 1"
        $games = Get-Content (Join-Path $PSScriptRoot "..\6-setup-games.bat") -Raw
        $games | Should -Not -Match 'Install-ScoopApp'
        $games | Should -Match "Id = 'Valve\.Steam'"
        $games | Should -Match 'remove-scoop-copy\.ps1'
        $work = Get-Content (Join-Path $PSScriptRoot "..\optional\setup-work.bat") -Raw
        $work | Should -Not -Match "echo Install-ScoopApp '"
        $helper = Get-Content (Join-Path $PSScriptRoot "..\sources\remove-scoop-copy.ps1") -Raw
        $helper | Should -Match 'scoop uninstall \$Package '
        $helper | Should -Not -Match '& scoop uninstall[^\r\n]*(-p\b|--purge)'
        # Pins and shortcuts aiming at the removed copy are repointed (Chrome's taskbar pin broke).
        # In script 2 a shortcut left unrepaired is a failure (Repair-ScoopShortcuts returns the count).
        $bat | Should -Match 'echo \$shortcutsLeft = \[int\]\(@\(Repair-ScoopShortcuts\)\[-1\]\)'
        $bat | Should -Match 'if \(\$shortcutsLeft -gt 0\) \{ Add-Failure'
        foreach ($b in @($games, $work)) { $b | Should -Match 'echo \$null = Repair-ScoopShortcuts' }
        # What Scoop still installs goes in for every account (scoop install -g).
        $helper | Should -Match 'function Install-ScoopGlobalApp'
        $helper | Should -Match '& scoop install \$Package --global'
        $bat | Should -Match 'Install-ScoopGlobalApp -Package \$package'
    }
    It "script 2 installs for every account where the app has a machine installer, and migrates per-user copies" {
        $bat = Get-Content (Join-Path $PSScriptRoot "..\2-setup-windows.bat") -Raw
        foreach ($id in 'WinSCP\.WinSCP', 'BleachBit\.BleachBit', 'Amazon\.Kiro', 'Anthropic\.Claude', 'File-New-Project\.EarTrumpet', 'Microsoft\.PowerShell', 'Atlassian\.Sourcetree', 'GitHub\.GitHubDesktop', 'ShareX\.ShareX', 'Rufus\.Rufus') {
            $bat | Should -Match "Id = '$id';[^\r\n]*Scope = 'machine'"
        }
        # Telegram and 2FAGuard have no machine installer (only a portable zip): they stay per-user.
        $bat | Should -Not -Match "Id = 'Telegram\.TelegramDesktop';[^\r\n]*Scope = 'machine'"
        $bat | Should -Not -Match "Id = 'timokoessler\.2FAGuard';[^\r\n]*Scope = 'machine'"
        $bat | Should -Match '. "%~dp0sources\\winget-scope\.ps1"'
        $scope = Get-Content (Join-Path $PSScriptRoot "..\sources\winget-scope.ps1") -Raw
        foreach ($fn in 'Test-WingetScope', 'Remove-UserScopeCopy', 'Install-MsixProvisioned', 'Install-WingetMachineApp') {
            $scope | Should -Match "function $fn"
        }
        # A same-package MSIX is provisioned, never uninstalled (that would delete the app's data).
        $scope | Should -Match 'Add-AppxProvisionedPackage'
        # Rufus: machine portable plus an all-users Start menu shortcut.
        $bat | Should -Match '. "%~dp0sources\\rufus\.ps1"'
        $bat | Should -Match "Microsoft\\Windows\\Start Menu\\Programs\\Rufus\.lnk"
        # Clink for every account, not just the installing one.
        $bat | Should -Match "'autorun', '--allusers', 'install'"
        # WezTerm config (shipped as base64): the Nerd Font with a fallback, and pwsh found when
        # WezTerm starts (Program Files or the MSIX alias), not a hardcoded Program Files path.
        $b64 = [regex]::Match($bat, "\`$luaB64 = '([^']+)'").Groups[1].Value
        $b64 | Should -Not -BeNullOrEmpty
        $lua = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64))
        $lua | Should -Match "font_with_fallback\(\{ 'JetBrainsMono Nerd Font', 'JetBrains Mono' \}\)"
        $lua | Should -Match 'function find_pwsh'
        $lua | Should -Match 'WindowsApps/pwsh\.ex\[e\]'
        # An existing file gets only those two blocks replaced, after a backup.
        $bat | Should -Match "\.before-pcsetup-"
    }
    It "step 0 installs Git, Python and Java with their installers, Scoop only as fallback" {
        $s = Get-Content (Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1") -Raw
        foreach ($id in 'Python.Python.3.15', 'EclipseAdoptium.Temurin.17.JDK', 'EclipseAdoptium.Temurin.8.JDK') {
            $s | Should -Match "-WingetId '$([regex]::Escape($id))'"
        }
        $s | Should -Not -Match "Invoke-Logged 'Git' \{ Install-ScoopPackage"
        $s | Should -Not -Match "Install-ScoopPackage 'temurin"
        # Git first, machine scope, before Scoop exists (Scoop is all git operations), with the
        # Explorer "Git Bash/GUI here" components left out: script 7 owns that menu.
        $s | Should -Match "Install-WingetPackage 'Git\.Git' 'Git' -ExtraArgs @\('--scope', 'machine', '--custom', \`$script:GitInstallerArgs\)"
        $s | Should -Match "\`$script:GitComponents = 'gitlfs,assoc,assoc_sh,scalar'"
        $s | Should -Match 'function Repair-GitComponents'
        $s.IndexOf("Install-WingetPackage 'Git.Git' 'Git'") | Should -BeLessThan $s.IndexOf('& scoop update')
        $s.IndexOf("Install-WingetPackage 'Git.Git' 'Git'") | Should -BeLessThan $s.IndexOf("Write-Host `"Installing Scoop...`"")
        # MinGit is only the fallback where winget cannot run, after the installer path.
        $s.IndexOf("Install-BootstrapTool -Name 'git'") | Should -BeGreaterThan $s.IndexOf("Install-WingetPackage 'Git.Git' 'Git'")
        # No credential store: the installer option, plus a read-back removal.
        $s | Should -Match '/o:UseCredentialManager=Disabled'
        $s | Should -Match 'config --system --unset-all credential\.helper'
        # Java 8 keeps JAVA_HOME through its MSI; 17 stays off PATH.
        $s | Should -Match "Temurin\.8\.JDK'[^\r\n]*\r?\n[^\r\n]*FeatureJavaHome"
        $s | Should -Match "Temurin\.17\.JDK'[^\r\n]*\r?\n[^\r\n]*'ADDLOCAL=FeatureMain'\)"
        # CI has no winget: the Scoop fallback must stay.
        $s | Should -Match "PCSETUP_CI -ne '1'\) -and \[bool\]\(Get-Command winget"
        # The fallback still records a failure, so a portable copy never passes silently.
        $s | Should -Match 'the portable Scoop copy is used instead'
        $unlock = Get-Content (Join-Path $PSScriptRoot "..\optional\unlock-pdf.ps1") -Raw
        $unlock | Should -Match "'%JAVA_HOME%\\bin\\javaw\.exe'"
    }
    It "Repair-ScoopShortcuts repoints a stale Scoop pin in place and keeps its arguments" -Skip:($IsCI) {
        $root = Join-Path ([IO.Path]::GetTempPath()) ("scoop-lnk-" + [guid]::NewGuid().ToString('N'))
        $appData = Join-Path $root 'AppData'; $progData = Join-Path $root 'ProgramData'; $public = Join-Path $root 'Public'
        $installed = Join-Path $root 'Program Files\FakeApp'
        $pins = Join-Path $appData 'Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar'
        $allUsers = Join-Path $progData 'Microsoft\Windows\Start Menu\Programs'
        foreach ($d in @($pins, $allUsers, $installed, (Join-Path $public 'Desktop'))) { New-Item -ItemType Directory -Force $d | Out-Null }
        $leaf = "pcsetup-fake-$([guid]::NewGuid().ToString('N').Substring(0,8)).exe"
        Set-Content (Join-Path $installed $leaf) 'x'
        $sh = New-Object -ComObject WScript.Shell
        $ok = $sh.CreateShortcut((Join-Path $allUsers 'FakeApp.lnk')); $ok.TargetPath = Join-Path $installed $leaf; $ok.Save()
        $stale = Join-Path $pins 'FakeApp.lnk'
        $s = $sh.CreateShortcut($stale)
        $s.TargetPath = "C:\Users\nobody\scoop\apps\fakeapp\current\$leaf"
        $s.WorkingDirectory = 'C:\Users\nobody\scoop\apps\fakeapp\current'
        $s.Arguments = '--keep-me'
        $s.Save()
        $helper = Join-Path $PSScriptRoot '..\sources\remove-scoop-copy.ps1'
        $cmd = "`$env:APPDATA='$appData'; `$env:ProgramData='$progData'; `$env:PUBLIC='$public'; . '$helper'; exit (Repair-ScoopShortcuts)"
        try {
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command $cmd | Out-Null
            $LASTEXITCODE | Should -Be 0
            $after = $sh.CreateShortcut($stale)
            $after.TargetPath | Should -Be (Join-Path $installed $leaf)
            $after.WorkingDirectory | Should -Be $installed
            $after.Arguments | Should -Be '--keep-me'
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It "the WezTerm prompt block wraps a copy of the old prompt, never itself (2026-12-01)" {
        # The first block saved Get-Item function:prompt - the live FunctionInfo, which the next line
        # rewrote - so the prompt called itself until the call stack overflowed: ~20 s per prompt, and
        # PowerShell, its admin entry and WezTerm looked like they never started.
        $bat = Get-Content (Join-Path $PSScriptRoot "..\2-setup-windows.bat") -Raw
        $b64 = [regex]::Match($bat, "\`$profB64 = '([^']+)'").Groups[1].Value
        $block = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64))
        $block | Should -Match 'PCSetup WezTerm bell notification'
        $block | Should -Not -Match '=\s*Get-Item\s+function:prompt'
        $block | Should -Match '_WezOrigPrompt = \$function:prompt'
        $file = Join-Path $env:TEMP ('pcsetup-wezbell-' + [guid]::NewGuid().ToString('N') + '.ps1')
        try {
            [IO.File]::WriteAllText($file, $block)
            # Loaded twice, as a profile run by hand again would be; both hosts.
            $cmd = ". '$file'; . '$file'; `$sw = [Diagnostics.Stopwatch]::StartNew(); `$null = prompt; `$null = prompt; [int]`$sw.ElapsedMilliseconds"
            foreach ($exe in @('powershell.exe') + @((Get-Command pwsh -ErrorAction SilentlyContinue).Source | Where-Object { $_ })) {
                $ms = & $exe -NoProfile -ExecutionPolicy Bypass -Command $cmd
                [int]($ms | Select-Object -Last 1) | Should -BeLessThan 3000 -Because "$exe must answer the prompt at once"
            }
        } finally { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
        # The old block is removed from existing profiles, and the result is verified by running the prompt.
        $bat | Should -Match '\$profOldB64 = '
        $bat | Should -Match "Add-Failure `"PowerShell profile \`$PROFILE \(prompt hangs\)`""
    }
    It "Patch My PC declared in the winget table" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\2-setup-windows.bat") -Raw
        $script | Should -Match "Id = 'PatchMyPC\.PatchMyPC'"
    }
    It "Patch My PC installed" -Skip:($IsCI) {
        $installed = (Test-Path "$env:ProgramFiles\Patch My PC\Patch My PC Home Updater\PatchMyPC-HomeUpdater.exe") -or
            (Test-WingetPackageInstalled -Id 'PatchMyPC.PatchMyPC')
        [bool]$installed | Should -BeTrue
    }
    It "Driver Booster is installed by nothing (2026-12-01, the owner's call); uninstall\driver-booster.bat removes it" {
        foreach ($f in '2-setup-windows.bat', 'update-all.bat', 'optional\setup-optional-software.bat') {
            $raw = Get-Content (Join-Path $PSScriptRoot "..\$f") -Raw
            $raw | Should -Not -Match 'IObit\.DriverBooster' -Because "$f must not install Driver Booster"
            $raw | Should -Not -Match 'remove-driver-booster-autostart' -Because "$f has nothing of IObit to clean up"
        }
        Test-Path -LiteralPath (Join-Path $PSScriptRoot '..\uninstall\driver-booster.bat') | Should -BeTrue
    }
    It "remove-driver-booster-autostart removes IObit tasks and Run values and nothing else" -Skip:(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) -or $IsCI) {
        # Decoys under a temp "\IObit\" folder: the script matches by install path, so these must go,
        # and an unrelated Run value must survive. Run under Windows PowerShell 5.1, like the setup.
        $root = Join-Path $env:TEMP ("pcsetup-iobit-" + [guid]::NewGuid().ToString('N'))
        $exe = Join-Path $root 'IObit\Driver Booster\Fake.exe'
        New-Item -ItemType Directory -Path (Split-Path $exe) -Force | Out-Null
        Set-Content -LiteralPath $exe -Value '' -Encoding ASCII
        $taskName = 'PCSetup Test IObit Decoy'
        $runKey = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'
        try {
            Register-ScheduledTask -TaskName $taskName -Action (New-ScheduledTaskAction -Execute $exe) -Trigger (New-ScheduledTaskTrigger -AtLogOn) -Force | Out-Null
            Set-ItemProperty -Path $runKey -Name 'PCSetupTestIObit' -Value "`"$exe`" /tray"
            Set-ItemProperty -Path $runKey -Name 'PCSetupTestKeep' -Value "`"$root\Other\Keep.exe`""
            $script = Join-Path $PSScriptRoot '..\sources\remove-driver-booster-autostart.ps1'
            $saved = $env:PSModulePath; $env:PSModulePath = $null
            try { $out = & "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $script 2>&1 | Out-String }
            finally { $env:PSModulePath = $saved }
            $LASTEXITCODE | Should -Be 0 -Because $out
            Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
            (Get-ItemProperty -Path $runKey).PSObject.Properties.Name | Should -Not -Contain 'PCSetupTestIObit'
            (Get-ItemProperty -Path $runKey).PSObject.Properties.Name | Should -Contain 'PCSetupTestKeep'
            $out | Should -Match 'no IObit autostarts left'
        }
        finally {
            Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
            Remove-ItemProperty -Path $runKey -Name 'PCSetupTestIObit', 'PCSetupTestKeep' -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

# ─────────────────────────────────────────────
# 3 — setup-node
# ─────────────────────────────────────────────
Describe "3-setup-node" {
    It "npm installs run behind the shared status line and show their output tail on failure" {
        $bat = Get-Content (Join-Path $PSScriptRoot "..\3-setup-node.bat") -Raw
        $bat | Should -Match '>>"%SCRIPT%" echo \. "%~dp0sources\\status-line\.ps1"'
        $bat | Should -Not -Match 'Start-Process[^\r\n]*-Wait'
        $bat | Should -Match '\$proc = Invoke-CommandWithStatus -Label "Installing \$displayName \(npm\)"'
        # The nvm 2.x workaround (npm-cli.js through the real node.exe on Server Core) went with nvm.
        $bat | Should -Not -Match 'function Get-NvmVersionDir'
        # The output is captured now, so a failed attempt must still show what npm said.
        $bat | Should -Match '\$tail = @\(\(\$proc\.Output \+ \$proc\.Error\)'
    }
    It "Node.js installed" {
        (node --version 2>&1) | Should -Match 'v\d+'
    }
    It "npm installed" {
        (npm --version 2>&1) | Should -Match '\d+\.\d+'
    }
    It "codex, copilot and pnpm run from the machine prefix" -Skip:($IsCI) {
        foreach ($cmd in 'codex', 'copilot', 'pnpm') {
            $shim = Join-Path $env:ProgramData "npm\$cmd.cmd"
            Test-Path $shim | Should -BeTrue -Because "$cmd belongs in C:\ProgramData\npm"
        }
    }
}

# ─────────────────────────────────────────────
# 4 — fix-execution-policy
# ─────────────────────────────────────────────
Describe "4-fix-execution-policy" {
    It "CurrentUser policy is RemoteSigned" {
        # Script 4 sets Windows PowerShell 5.1's CurrentUser scope; PS7 keeps a separate one, so
        # asking the host this suite happens to run in (pwsh) reads a scope the script never sets.
        $policy = if ($PSVersionTable.PSEdition -eq 'Desktop') { [string](Get-ExecutionPolicy -Scope CurrentUser) }
                  else { [string](powershell.exe -NoProfile -Command "Get-ExecutionPolicy -Scope CurrentUser") }
        $policy.Trim() | Should -Be 'RemoteSigned'
    }
    It "LocalMachine policy is RemoteSigned (every account on the PC)" {
        $policy = if ($PSVersionTable.PSEdition -eq 'Desktop') { [string](Get-ExecutionPolicy -Scope LocalMachine) }
                  else { [string](powershell.exe -NoProfile -Command "Get-ExecutionPolicy -Scope LocalMachine") }
        $policy.Trim() | Should -Be 'RemoteSigned'
    }
    It "sets LocalMachine and CurrentUser, verifies each, and still falls through on the 'Security error' throw" {
        $bat = Get-Content (Join-Path $PSScriptRoot "..\4-fix-execution-policy.bat") -Raw
        $bat | Should -Match ">>`"%SCRIPT%`" echo foreach \(\`$scope in 'LocalMachine', 'CurrentUser'\) \{"
        $bat | Should -Match 'Set-ExecutionPolicy -ExecutionPolicy \$target -Scope \$scope -Force -ErrorAction Stop'
        $bat | Should -Match 'if \(\$bad\.Count -gt 0\) \{ exit 1 \}'
        $bat | Should -Match 'Verifying the value directly instead of trusting that error'
    }
}

# ─────────────────────────────────────────────
# 5 — move-profile-folders (skipped in CI)
# ─────────────────────────────────────────────
Describe "5-move-profile-folders" {
    BeforeAll {
        $script:moveBat   = Join-Path $PSScriptRoot '..\5-move-profile-folders.bat'
        $script:generated = Join-Path $env:TEMP 'temp-move-profile.ps1'

        # Runs a COPY of the script from a temp folder with its own profile-folders.config, under
        # PCSETUP_GENERATE_ONLY so nothing is relocated on the test machine. PCSETUP_CI is cleared
        # for the child: its CI guard exits before the drive check and would mask what is under test.
        function Invoke-MoveProfileGenerateOnly {
            param([Parameter(Mandatory)][string]$TargetDrive)
            $dir = Join-Path $env:TEMP ('pcsetup-move-profile-test-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            $bat = Join-Path $dir '5-move-profile-folders.bat'
            Copy-Item -LiteralPath $script:moveBat -Destination $bat
            Set-Content -LiteralPath (Join-Path $dir 'profile-folders.config') -Encoding ASCII -Value @(
                "TARGET_DRIVE=$TargetDrive", 'TARGET_PROFILE_FOLDER=PCSetupTest', 'MOVE_FILES=0')
            Remove-Item -LiteralPath $script:generated -Force -ErrorAction SilentlyContinue
            $savedCI = $env:PCSETUP_CI
            $env:PCSETUP_GENERATE_ONLY = '1'
            $env:PCSETUP_CI = $null
            try {
                $output = & cmd.exe /c "`"$bat`"" 2>&1 | Out-String
                $exit = $LASTEXITCODE
            }
            finally {
                $env:PCSETUP_GENERATE_ONLY = $null
                $env:PCSETUP_CI = $savedCI
                Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
            }
            [pscustomobject]@{
                Output    = $output
                ExitCode  = $exit
                Generated = (Test-Path -LiteralPath $script:generated)
            }
        }

        # A drive letter nothing on this machine answers to. DriveInfo lists mapped and
        # removable drives too, which Get-PSDrive can miss.
        $used = @([IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1).ToUpperInvariant() })
        $script:absentDrive = [string]([char[]]'DEFGHIJKLMNOPQRSTUVWXY' |
            Where-Object { $used -notcontains [string]$_ -and -not (Test-Path -LiteralPath "$($_):\") } |
            Select-Object -First 1)
    }

    It "Desktop relocated to Z drive" -Skip:($IsCI) {
        $desktop = [Environment]::GetFolderPath('Desktop')
        $desktop | Should -Match '^Z:\\'
    }

    It "skips with exit 0 and touches nothing when the target drive is absent" {
        $script:absentDrive | Should -Not -BeNullOrEmpty
        $r = Invoke-MoveProfileGenerateOnly -TargetDrive "$($script:absentDrive):"
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match 'SKIP'
        $r.Output | Should -Match ([regex]::Escape("$($script:absentDrive):"))
        $r.Generated | Should -BeFalse -Because 'an absent drive must stop the script before the relocation script is even written'
    }

    # The .bat asks sources\profile-folders-menu.ps1 what to do. Here the menu is a stub that
    # only writes a choice, so these exercise the .bat's side of the contract and move nothing.
    It "honours the menu's choice: <Name>" -ForEach @(
        @{ Name = 'SKIP ends the step with exit 0'; Choice = 'ACTION=SKIP|TARGET_DRIVE=Z:'; Expect = 'skipped - folders stay' },
        @{ Name = 'a chosen drive replaces the configured one'; Choice = 'ACTION=MOVE|TARGET_DRIVE=ABSENT'; Expect = 'is not present' }
    ) {
        $dir = Join-Path $env:TEMP ('pcsetup-move-menu-test-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $dir 'sources') -Force | Out-Null
        Copy-Item -LiteralPath $script:moveBat -Destination (Join-Path $dir '5-move-profile-folders.bat')
        Set-Content -LiteralPath (Join-Path $dir 'profile-folders.config') -Encoding ASCII -Value @(
            "TARGET_DRIVE=$env:SystemDrive", 'TARGET_PROFILE_FOLDER=PCSetupTest', 'MOVE_FILES=0')
        $lines = ($Choice -replace 'ABSENT', "$($script:absentDrive):") -split '\|'
        $stub = "param([string]`$DefaultDrive,[string]`$ProfileFolder,[string]`$MoveFiles,[string]`$ResultFile)`r`nSet-Content -LiteralPath `$ResultFile -Encoding ASCII -Value @('" + ($lines -join "','") + "')"
        Set-Content -LiteralPath (Join-Path $dir 'sources\profile-folders-menu.ps1') -Encoding ASCII -Value $stub
        Remove-Item -LiteralPath $script:generated -Force -ErrorAction SilentlyContinue
        $savedCI = $env:PCSETUP_CI; $env:PCSETUP_CI = $null
        try { $out = & cmd.exe /c "`"$(Join-Path $dir '5-move-profile-folders.bat')`"" 2>&1 | Out-String; $exit = $LASTEXITCODE }
        finally { $env:PCSETUP_CI = $savedCI; Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
        $exit | Should -Be 0
        $out | Should -Match $Expect
        Test-Path -LiteralPath $script:generated | Should -BeFalse -Because 'neither choice may reach the relocation script'
    }

    It "the menu shows the plan and uses the default at once without an interactive console" {
        $res = Join-Path $env:TEMP ('pf-choice-' + [guid]::NewGuid().ToString('N') + '.txt')
        $menu = Join-Path $PSScriptRoot '..\sources\profile-folders-menu.ps1'
        $savedPath = $env:PSModulePath; $env:PSModulePath = $null
        try {
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $out = '' | powershell.exe -NoProfile -ExecutionPolicy Bypass -File $menu -DefaultDrive $env:SystemDrive -ProfileFolder 'PCSetupTest' -MoveFiles 0 -ResultFile $res 2>&1 | Out-String
            $sw.Elapsed.TotalSeconds | Should -BeLessThan 10 -Because 'no console = no 15 s wait'
            $out | Should -Match 'PLAN: move the profile folders'
            $out | Should -Match 'only the registry is repointed'
            $out | Should -Match 'No interactive console'
            (Get-Content -LiteralPath $res) | Should -Be @('ACTION=MOVE', "TARGET_DRIVE=$($env:SystemDrive.ToUpperInvariant())")
            Remove-Item -LiteralPath $res
            $null = '' | powershell.exe -NoProfile -ExecutionPolicy Bypass -File $menu -DefaultDrive "$($script:absentDrive):" -ResultFile $res 2>&1
            (Get-Content -LiteralPath $res)[0] | Should -Be 'ACTION=SKIP'
        }
        finally { $env:PSModulePath = $savedPath; Remove-Item -LiteralPath $res -Force -ErrorAction SilentlyContinue }
    }

    It "the menu's folder list matches the .bat's" {
        $bat = Get-Content $script:moveBat -Raw
        $menuText = Get-Content (Join-Path $PSScriptRoot '..\sources\profile-folders-menu.ps1') -Raw
        $batNames = @([regex]::Matches($bat, "@\{ Name = '([^']+)'") | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
        $menuNames = @([regex]::Matches($menuText, "@\{ Name = '([^']+)'") | ForEach-Object { $_.Groups[1].Value })
        $menuNames | Should -Be $batNames
    }

    It "generates a parseable relocation script when the target drive exists" {
        $r = Invoke-MoveProfileGenerateOnly -TargetDrive $env:SystemDrive
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Not -Match 'SKIP'
        $r.Generated | Should -BeTrue
        $tokens = $null; $errors = $null
        [System.Management.Automation.Language.Parser]::ParseFile($script:generated, [ref]$tokens, [ref]$errors) | Out-Null
        $errors | Should -BeNullOrEmpty
    }

    It "aborts before the registry step when a target folder could not be created" {
        # The failure this guards: with the drive present but unwritable, every folder creation
        # failed and the registry was STILL repointed at the missing paths before exiting 1.
        $r = Invoke-MoveProfileGenerateOnly -TargetDrive $env:SystemDrive
        $r.Generated | Should -BeTrue
        $text = Get-Content -LiteralPath $script:generated -Raw
        $create = $text.IndexOf('Creating target folders')
        $reg    = $text.IndexOf('Updating registry')
        $guard  = $text.IndexOf('registry left untouched')
        $create | Should -BeGreaterThan -1
        $reg    | Should -BeGreaterThan $create
        $guard  | Should -BeGreaterThan $create -Because 'the guard must come after the folder creation loop'
        $guard  | Should -BeLessThan $reg -Because 'the guard must run before the registry is written'
        $text.Substring($guard, $reg - $guard) | Should -Match '\bexit 1\b'
    }
}

# ─────────────────────────────────────────────
# 6 — setup-games (skipped in CI)
# ─────────────────────────────────────────────
Describe "6-setup-games" {
    It "TexTools and FFLogs installers run behind the shared status line" {
        $bat = Get-Content (Join-Path $PSScriptRoot "..\6-setup-games.bat") -Raw
        $bat | Should -Match '>>"%SCRIPT%" echo \. "%~dp0sources\\status-line\.ps1"'
        $bat | Should -Not -Match 'Start-Process[^\r\n]*-Wait'
        $bat | Should -Match 'Invoke-CommandWithStatus -Label "Installing TexTools"'
        $bat | Should -Match 'Invoke-CommandWithStatus -Label "Installing FFLogs Uploader"'
    }
    # 2026-11-18: Install_TexTools.exe installs to Program Files; checking only the zip folder
    # reported it FAILED and reinstalled it on every run.
    It "TexTools is detected where its installer actually puts it" {
        $bat = Get-Content (Join-Path $PSScriptRoot "..\6-setup-games.bat") -Raw
        $bat | Should -Match 'function Get-TexToolsExe'
        $bat | Should -Match 'ProgramFiles\\FFXIV TexTools\\FFXIV_TexTools'
        $bat | Should -Not -Match 'Test-Path \$ttExe'
    }
    # 2026-11-18: a hand-installed Steam in Program Files (x86) got an empty Scoop copy beside it.
    # Steam now comes from winget (Valve.Steam), whose "winget list" check sees a hand-installed one,
    # and no Scoop copy is ever installed.
    It "a Steam installed outside Scoop is not duplicated" {
        $bat = Get-Content (Join-Path $PSScriptRoot "..\6-setup-games.bat") -Raw
        $bat | Should -Match "Id = 'Valve\.Steam'"
        $bat | Should -Not -Match '\^& scoop install'
    }
    It "Steam installed" -Skip:($IsCI) {
        $installed = (Get-Command steam -ErrorAction SilentlyContinue) -or (Test-Path "${env:ProgramFiles(x86)}\Steam\steam.exe")
        $installed | Should -BeTrue
    }
}

# ─────────────────────────────────────────────
# 7 — context-menu-terminal-install
# ─────────────────────────────────────────────
Describe "7-context-menu-terminal-install" {
    It "classic context menu enabled" {
        $key = 'HKCU:\Software\Classes\CLSID\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}\InprocServer32'
        (Get-Item $key -ErrorAction SilentlyContinue) | Should -Not -BeNullOrEmpty
    }
    It "Open Terminal as Admin entry exists" {
        $key = 'HKLM:\SOFTWARE\Classes\Directory\shell\OpenTerminalAdmin'
        (Get-Item $key -ErrorAction SilentlyContinue) | Should -Not -BeNullOrEmpty
    }
    It "Open PowerShell as Admin entry exists" {
        $key = 'HKLM:\SOFTWARE\Classes\Directory\shell\OpenPowerShellAdmin'
        (Get-Item $key -ErrorAction SilentlyContinue) | Should -Not -BeNullOrEmpty
    }
    It "Open Git Bash entry exists" {
        $key = 'HKLM:\SOFTWARE\Classes\Directory\shell\OpenGitBashAdmin'
        (Get-Item $key -ErrorAction SilentlyContinue) | Should -Not -BeNullOrEmpty
    }
    It "Open WezTerm as Admin entry exists" {
        $key = 'HKLM:\SOFTWARE\Classes\Directory\shell\OpenWezTermAdmin'
        (Get-Item $key -ErrorAction SilentlyContinue) | Should -Not -BeNullOrEmpty
    }
}

# ─────────────────────────────────────────────
# 8 — fix-steam-icons (no reliable artifact)
# ─────────────────────────────────────────────
Describe "8-fix-steam-icons" {
    It "script exists" {
        Test-Path (Join-Path $PSScriptRoot "..\8-fix-steam-icons.bat") | Should -BeTrue
    }
}

# ─────────────────────────────────────────────
# 9 — context-menu-take-ownership
# ─────────────────────────────────────────────
Describe "9-context-menu-take-ownership" {
    It "long paths enabled" {
        $val = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' -Name 'LongPathsEnabled' -ErrorAction SilentlyContinue).LongPathsEnabled
        $val | Should -Be 1
    }
    It "Take Ownership entry exists for files" {
        $key = 'HKLM:\SOFTWARE\Classes\*\shell\TakeOwnership'
        (Get-Item -LiteralPath $key -ErrorAction SilentlyContinue) | Should -Not -BeNullOrEmpty
    }
}

# ─────────────────────────────────────────────
# 10 — setup-exclusions (Defender — skipped in CI)
# ─────────────────────────────────────────────
Describe "10-setup-exclusions" {
    It "XIVLauncher Defender exclusion added" -Skip:($IsCI) {
        (Get-MpPreference).ExclusionPath | Should -Contain "$env:APPDATA\XIVLauncher"
    }
    It "WezTerm Defender exclusion added" -Skip:($IsCI) {
        (Get-MpPreference).ExclusionPath | Should -Contain "$env:PROGRAMFILES\WezTerm"
    }
}

# ─────────────────────────────────────────────
# 11 — setup-win11debloat
# ─────────────────────────────────────────────
Describe "11-setup-win11debloat" {
    It "script exists" {
        Test-Path (Join-Path $PSScriptRoot "..\11-setup-win11debloat.bat") | Should -BeTrue
    }
    It "OneDrive not running" -Skip:($IsCI) {
        $proc = Get-Process OneDrive -ErrorAction SilentlyContinue
        $proc | Should -BeNullOrEmpty
    }
    # -RunDefaults makes Win11Debloat overwrite -Apps with 'Default', so our list was ignored
    # and Photos/Camera/Media Player/Phone Link survived four runs on 2026-11-18.
    It "never passes -Apps in the same call as -RunDefaults" {
        $lines = Get-Content (Join-Path $PSScriptRoot "..\11-setup-win11debloat.bat")
        @($lines | Where-Object { $_ -match '-RunDefaults' -and $_ -match '-Apps' }) | Should -BeNullOrEmpty
        @($lines | Where-Object { $_ -match "Invoke-Win11Debloat -Root \`$root -Arguments @\('-RemoveApps', '-Apps'" }).Count | Should -Be 1
    }
    It "verifies the default options in the registry instead of trusting Win11Debloat's exit 0" {
        $bat = Get-Content (Join-Path $PSScriptRoot "..\11-setup-win11debloat.bat") -Raw
        # The defaults go in one by one, minus the AI options (script 99 owns those).
        $bat | Should -Match '\$defaults = @\(Get-Win11DebloatDefaultFeatures -Root \$root \^\| Where-Object \{ \$Win11DebloatAiOptions -notcontains \$_ \}\)'
        $bat | Should -Not -Match "Arguments @\('-RunDefaults'\)"
        $bat | Should -Match "\`$defaultArgs \+= @\('-RemoveApps', '-Apps', \(\`$defaultApps -join ','\)\)"
        $bat | Should -Match '\$mismatch = @\(Test-Win11DebloatFeature -Root \$root -FeatureId \$defaults\)'
        $bat | Should -Match "Add-Failure 'Win11Debloat defaults'"
    }
    # 'Apps=Default' includes the Store Spotify, and script 11 uninstalled the Spotify script 2 had
    # just installed (2026-12-01). The default list goes in as explicit ids minus the keep list.
    It "never removes Win11Debloat's 'Default' app list, which includes apps script 2 installs" {
        $bat = Get-Content (Join-Path $PSScriptRoot "..\11-setup-win11debloat.bat") -Raw
        $bat | Should -Not -Match "'-Apps', 'Default'"
        $bat | Should -Match '\$defaultApps = @\(Get-Win11DebloatDefaultApps -Root \$root\)'
    }
    It "keeps the Store Spotify out of the default app list" {
        $root = Join-Path ([IO.Path]::GetTempPath()) ("w11d-test-" + [guid]::NewGuid())
        New-Item -ItemType Directory -Path (Join-Path $root 'Config') -Force | Out-Null
        try {
            '{"Apps":[{"AppId":["king.com.CandyCrushSaga"],"SelectedByDefault":true},{"AppId":["SpotifyAB.SpotifyMusic"],"SelectedByDefault":true},{"AppId":["Microsoft.Paint"],"SelectedByDefault":false}]}' |
                Set-Content -LiteralPath (Join-Path $root 'Config\Apps.json')
            . (Join-Path $PSScriptRoot "..\sources\win11debloat.ps1")
            $apps = @(Get-Win11DebloatDefaultApps -Root $root)
            $apps | Should -Be @('king.com.CandyCrushSaga')
        }
        finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }
    It "removes the OneDriveSetup Run entry, not only 'OneDrive'" {
        $bat = Get-Content (Join-Path $PSScriptRoot "..\11-setup-win11debloat.bat") -Raw
        $bat | Should -Match "OneDrive\(Setup\)\?\\\.exe"
    }
}

# ─────────────────────────────────────────────
# Run log on the system drive + resume after reboot (2026-11-19)
# ─────────────────────────────────────────────
Describe "run log and resume" {
    BeforeDiscovery {
        $numbered = @(Get-ChildItem (Join-Path $PSScriptRoot "..") -Filter '*.bat' |
            # 0 and 0.1 generate nothing: their .ps1 in sources\ starts the transcript itself.
            Where-Object { [char]::IsDigit($_.Name[0]) -and $_.Name -notin @('0-init-prereqs.bat', '0.1-ownerships.bat') } |
            ForEach-Object { @{ Name = $_.Name } })
    }
    It "<Name> starts the transcript on the first generated line" -ForEach $numbered {
        $first = Get-Content (Join-Path $PSScriptRoot "..\$Name") | Where-Object { $_ -match '^>"%SCRIPT%" echo ' } | Select-Object -First 1
        $first | Should -Match 'sources\\start-log\.ps1'
    }
    It "init-prereqs.ps1 starts the transcript before anything else runs" {
        $text = Get-Content (Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1") -Raw
        $text.IndexOf('start-log.ps1') | Should -BeLessThan $text.IndexOf("ErrorActionPreference = 'Stop'")
    }
    It "ownership-drives.ps1 logs its menu to the run log and its worker to a log of its own" {
        $text = Get-Content (Join-Path $PSScriptRoot "..\sources\ownership-drives.ps1") -Raw
        $text | Should -Match "function Invoke-Menu(\(\[switch\]\`$AskOnly\))? \{\s*\r?\n\s*if \(Test-Path -LiteralPath \(Join-Path \`$PSScriptRoot 'start-log\.ps1'\)\)"
        $text | Should -Match "if \(\`$LogFile\) \{ \`$env:PCSETUP_LOG = \`$LogFile \}"
        $text | Should -Match "-replace '\\\.log\$', '-ownership\.log'"
    }
    It "run-all.bat and remote-call.ps1 log to the system drive" {
        Get-Content (Join-Path $PSScriptRoot "..\run-all.bat") -Raw | Should -Match '%SystemDrive%\\PCSetup-logs\\'
        Get-Content (Join-Path $PSScriptRoot "..\remote-call.ps1") -Raw | Should -Match 'PCSetup-logs'
    }
    # remote-call.ps1 only fetches the repo and runs run-all.bat, in CI as on a real machine. Its
    # old PCSETUP_CI bootstrap (choco git/python/gh/nvm + a pinned Node) duplicated step 0, gave
    # the container two nvms and two Nodes, and failed builds on Chocolatey 5xx (2026-11-30).
    # run-all.bat runs every script in ONE cmd process whose PATH predates step 0, so a script that
    # calls what step 0 installed must rebuild PATH from the registry first. Script 7 failed CI on
    # "git-bash.exe not found" once remote-call's duplicate Program Files git was gone (2026-11-30).
    It "every numbered script that calls scoop/winget/git/pnpm rebuilds PATH from the registry first" {
        foreach ($f in Get-ChildItem (Join-Path $PSScriptRoot '..') -Filter '*.bat' | Where-Object { $_.Name -match '^\d' }) {
            $text = Get-Content -LiteralPath $f.FullName -Raw
            $code = ($text -split "`r?`n" | Where-Object { $_ -notmatch 'echo\s+#' -and $_ -notmatch '^\s*::' }) -join "`n"
            if ($code -notmatch 'Get-Command (scoop|winget|git|pnpm)|\^& (scoop|winget) ') { continue }
            ($text -match "GetEnvironmentVariable\('Path', 'Machine'\)") | Should -BeTrue -Because "$($f.Name) calls PATH tools from step 0"
        }
    }
    It "remote-call.ps1 has no CI-only install path" {
        $code = (Get-Content (Join-Path $PSScriptRoot "..\remote-call.ps1") | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
        $code | Should -Not -Match 'choco(\.exe)?\s+install'
        $code | Should -Not -Match 'nvm(\.exe)?\S*\s+install|\$nvmExe'
        # The one CI decision allowed: a container does not reboot.
        @([regex]::Matches($code, 'PCSETUP_CI')).Count | Should -Be 1
        $code | Should -Match 'PCSETUP_NO_REBOOT -eq "1" -or \$env:PCSETUP_CI -eq "1"'
    }
    It "remote-call.ps1 resumes after the reboot step 0 asks for" {
        $remote = Get-Content (Join-Path $PSScriptRoot "..\remote-call.ps1") -Raw
        $remote | Should -Match 'reboot-required\.flag'
        $remote | Should -Match 'Register-ScheduledTask -TaskName \$resumeTaskName'
        Get-Content (Join-Path $PSScriptRoot "..\sources\init-prereqs.ps1") -Raw | Should -Match 'RebootFlagPath'
    }
    # The online command must run unattended: the old RunOnce resume sat at a UAC prompt after
    # the reboot, and the reboot itself waited for someone to read "REBOOT NOW".
    It "remote-call.ps1 reboot + resume need nobody at the keyboard" {
        $remote = Get-Content (Join-Path $PSScriptRoot "..\remote-call.ps1") -Raw
        $remote | Should -Match '-AtLogOn'
        $remote | Should -Match '-RunLevel Highest'
        $remote | Should -Match 'shutdown\.exe /r /t \d+'
        $remote | Should -Match 'Unregister-ScheduledTask -TaskName \$resumeTaskName'
        $remote | Should -Not -Match 'Set-ItemProperty[^\r\n]*RunOnce'
        # Not admin under irm | iex: $PSCommandPath is empty, so elevation re-fetches the entry point.
        $remote | Should -Match '-EncodedCommand \$enc" -Verb RunAs'
    }
    It "2-setup-windows sets up claude --yolo on Windows and in WSL" {
        $bat = Get-Content (Join-Path $PSScriptRoot "..\2-setup-windows.bat") -Raw
        $bat | Should -Match 'sources\\install-claude-yolo\.ps1"\s*\r?\n'
        $bat | Should -Match 'install-claude-yolo\.ps1" -WslDistro \$wslDistro'
        $helper = Get-Content (Join-Path $PSScriptRoot "..\sources\install-claude-yolo.ps1") -Raw
        $helper | Should -Match '%_a:--yolo=--dangerously-skip-permissions%'
    }
    # The inline version closed the PowerShell string at \" and wrote nothing to ~/.bashrc.
    It "2-setup-windows writes the WSL PATH line through base64, not nested quotes" {
        $bat = Get-Content (Join-Path $PSScriptRoot "..\2-setup-windows.bat") -Raw
        $bat | Should -Not -Match 'PATH=\\"'
        $bat | Should -Match 'base64 -d \| bash'
    }
    # Valve stores SteamPath with forward slashes, which 5.1's -LiteralPath rejects.
    It "10-setup-exclusions normalises Valve's SteamPath" {
        Get-Content (Join-Path $PSScriptRoot "..\10-setup-exclusions.bat") -Raw | Should -Match "SteamPath -replace '/', '\\'"
    }
    It "5-move-profile-folders moves (rename first) and never deletes source files" {
        $bat = Get-Content (Join-Path $PSScriptRoot "..\5-move-profile-folders.bat") -Raw
        $bat | Should -Match '\[IO\.Directory\]::Move\(\$src, \$dst\)'
        $bat | Should -Not -Match 'Remove-Item[^\r\n]*\$src'
    }
    # Without /XJ robocopy followed Documents\My Pictures (junction -> ..\Pictures) and moved the
    # real Screenshots/Captures into Documents\My Pictures, My Videos, My Music.
    It "5-move-profile-folders robocopy does not follow junctions (/XJ)" {
        $lines = Get-Content (Join-Path $PSScriptRoot "..\5-move-profile-folders.bat") | Where-Object { $_ -match 'robocopy\.exe' }
        $lines | Should -Not -BeNullOrEmpty
        foreach ($l in $lines) { $l | Should -Match '/XJ' }
    }
    It "5-move-profile-folders: moving Documents leaves Pictures behind the My Pictures junction alone" {
        # Runs the script's own robocopy flags against a fake profile with the real Windows layout.
        $line = Get-Content (Join-Path $PSScriptRoot "..\5-move-profile-folders.bat") | Where-Object { $_ -match 'robocopy\.exe' } | Select-Object -First 1
        $flags = ([regex]::Match($line, '\$src \$dst ([^)]+)\)')).Groups[1].Value -split '\s+' | Where-Object { $_ }
        $flags | Should -Contain '/MOVE'
        $root = Join-Path ([IO.Path]::GetTempPath()) ("pcsetup-xj-" + [guid]::NewGuid().ToString('N'))
        try {
            $old = Join-Path $root 'old'; $new = Join-Path $root 'new'
            $null = New-Item -ItemType Directory -Force (Join-Path $old 'Documents'), (Join-Path $old 'Pictures\Screenshots'), (Join-Path $new 'Documents')
            Set-Content -LiteralPath (Join-Path $old 'Documents\doc.txt') -Value 'doc'
            Set-Content -LiteralPath (Join-Path $old 'Pictures\Screenshots\shot.png') -Value 'png'
            $null = New-Item -ItemType Junction -Path (Join-Path $old 'Documents\My Pictures') -Target (Join-Path $old 'Pictures')
            & robocopy.exe (Join-Path $old 'Documents') (Join-Path $new 'Documents') @flags | Out-Null
            $LASTEXITCODE | Should -BeLessThan 8
            Test-Path -LiteralPath (Join-Path $new 'Documents\doc.txt') | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $old 'Pictures\Screenshots\shot.png') | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $new 'Documents\My Pictures') | Should -BeFalse
        } finally {
            $j = Join-Path $root 'old\Documents\My Pictures'
            if (Test-Path -LiteralPath $j) { [IO.Directory]::Delete($j, $false) }
            Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    # Shortcuts with Z:\Users\Heiner\... in them did nothing under account PC-COSITO (Me.lnk,
    # Download Video, Unlock PDF and their Start pins). They anchor on %PCSETUP_DOCUMENTS% now.
    It "5-move-profile-folders sets PCSETUP_DOCUMENTS for account-independent shortcuts" {
        Get-Content (Join-Path $PSScriptRoot "..\5-move-profile-folders.bat") -Raw | Should -Match "SetEnvironmentVariable\('PCSETUP_DOCUMENTS', \`$docsDst, 'User'\)"
    }
    It "repo shortcuts are written with %PCSETUP_DOCUMENTS%, not an absolute path" {
        $dv = Get-Content (Join-Path $PSScriptRoot "..\optional\download-video.ps1") -Raw
        $dv | Should -Match "'%PCSETUP_DOCUMENTS%' \+ \`$bat\.Substring"
        $dv | Should -Not -Match '\$s\.Arguments = "/c `"\$bat`""'
        $up = Get-Content (Join-Path $PSScriptRoot "..\optional\unlock-pdf.ps1") -Raw
        $up | Should -Match '\$lnk\.Arguments = "-jar `"\$\(ConvertTo-PortablePath \$jar\)`""'
    }
    It "restore-ffxiv-profiles never prints the token and never deletes a destination" {
        $r = Get-Content (Join-Path $PSScriptRoot "..\sources\restore-ffxiv-profiles.ps1") -Raw
        $r | Should -Not -Match 'Write-Host[^\r\n]*\$token'
        $r | Should -Not -Match 'Write-Host[^\r\n]*GH_TOKEN[^\r\n]*\$env:GH_TOKEN'
        $r | Should -Not -Match 'Remove-Item[^\r\n]*\$dest'
        $r | Should -Match 'Remove-Item Env:GH_TOKEN'
        # A foreign folder (the game's boot updater had filled FFXIVConfig's) is moved aside, not deleted.
        $r | Should -Match 'Move-Item -LiteralPath \$dest -Destination \$aside'
        # HTTP/2 crawled at ~10 KiB/s on a 25 MB/s line; HTTP/1.1 ran at ~9 MiB/s.
        $r | Should -Match 'http\.version=HTTP/1\.1'
    }
    # The plugin repos live in a second account; its name and the repo list stay in the private
    # ffxiv-secrets repo (repos.json), never in this public one.
    It "restore-ffxiv-profiles takes the plugin repos from the private manifest and never names them" {
        $r = Get-Content (Join-Path $PSScriptRoot "..\sources\restore-ffxiv-profiles.ps1") -Raw
        $r | Should -Match "Name = 'ffxiv-secrets'"
        $r | Should -Match "Join-Path \`$secretsDir 'repos\.json'"
        $r | Should -Match 'if \(\$doPlugins\) \{ Restore-PluginRepos;'
        $r | Should -Not -Match 'github\.com/(?!vaoan/)[\w-]+/'
        $r | Should -Not -Match 'Write-Host[^\r\n]*\$keys\['
        # Set-RepoKey prints the account and e-mail: kept out of the log.
        $r | Should -Match '& \$setRepoKey -Repo \$dest -Key \$e\.key \*> \$null'
    }
    It "restore-ffxiv-profiles fills dev plugin DLLs from the prebuilt zips without deleting" {
        $r = Get-Content (Join-Path $PSScriptRoot "..\sources\restore-ffxiv-profiles.ps1") -Raw
        $r | Should -Match 'plugins\\\$name\\latest\.zip'
        $r | Should -Match 'if \(-not \(Test-Path -LiteralPath \$dll\)\)'
        # Plain clones, not --depth 1: these repos are worked on and pushed from.
        $r | Should -Match "\`$cloneArgs = @\('clone', '--progress', '--config', 'core\.longpaths=true'\)"
        # Without the submodules (ECommons...) no plugin builds.
        $r | Should -Match "Invoke-Git @\('-C', \`$dest, 'submodule', 'update', '--init', '--recursive'\)"
        Get-Content (Join-Path $PSScriptRoot "..\2-setup-windows.bat") -Raw | Should -Match "Id = 'Microsoft\.DotNet\.SDK\.10'"
    }
    # Forks: origin = the original repository (README-FORK.md, ForkWatch's Remote), "fork" = ours.
    It "restore-ffxiv-profiles gives forks origin = upstream and keeps recognising them by any remote" {
        $r = Get-Content (Join-Path $PSScriptRoot "..\sources\restore-ffxiv-profiles.ps1") -Raw
        $r | Should -Match 'remote rename origin fork'
        $r | Should -Match 'remote add origin \$e\.upstream'
        $r | Should -Match 'foreach \(\$rn in @\(& git -C \$dest remote'
        $r.IndexOf('remote rename origin fork') | Should -BeLessThan $r.IndexOf('& $setRepoKey -Repo $dest')
    }
    # 2026-11-20: Docker's WSL VM (~4 GB from logon) + FFXIV ran the PC out of virtual memory.
    It "2-setup-windows keeps Docker out of autostart and lets Windows manage the page file, after the installs" {
        $bat = Get-Content (Join-Path $PSScriptRoot "..\2-setup-windows.bat") -Raw
        $docker = $bat.IndexOf("-Name 'Docker Desktop' -ErrorAction SilentlyContinue")
        $docker | Should -BeGreaterThan $bat.IndexOf('foreach ($entry in $wingetApps)')
        $bat | Should -Match 'AutomaticManagedPagefile = \$true'
        $bat | Should -Match "Add-Failure 'system-managed page file'"
    }
    # The CPU cap (2026-11-20: at 100 % the laptop overheated) and the WSL memory cap moved to
    # step 0 on 2026-12-01; see "step 0 owns the CPU cap and the WSL memory cap".
    # installedPlugins is not backed up: after the format Me had none of its ~150 plugins.
    It "restore-ffxiv-profiles reinstalls the collections' plugins with their collection ids" {
        $r = Get-Content (Join-Path $PSScriptRoot "..\sources\restore-ffxiv-profiles.ps1") -Raw
        $r | Should -Match 'if \(\$doPlugins\) \{ Restore-PluginRepos; Restore-DalamudPlugins \}'
        $r | Should -Match "\`$local\['WorkingPluginId'\] = \`$want\[\`$name\]"
        $r | Should -Match '\$dev -notcontains \$pl\.InternalName'
        $r | Should -Match "'OFFICIAL'"
    }
    It "ConvertFrom-RepoJson reads the repo lists Windows PowerShell 5.1 refuses" {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot "..\sources\restore-ffxiv-profiles.ps1"), [ref]$null, [ref]$null)
        $fn = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'ConvertFrom-RepoJson' }, $true)
        . ([scriptblock]::Create($fn.Extent.Text))
        @(ConvertFrom-RepoJson ([char]0xFEFF + '[{"InternalName":"A"}]'))[0].InternalName | Should -Be 'A'
        @(ConvertFrom-RepoJson "[`n {`"InternalName`": `"B`",`n },`n]").InternalName | Should -Be 'B'
    }
    # Dev plugin settings are keyed by DLL path and ForkWatch stores repo paths: all must follow the move.
    It "restore-ffxiv-profiles re-points every old Juegos\FFXIV path, keys included" {
        $r = Get-Content (Join-Path $PSScriptRoot "..\sources\restore-ffxiv-profiles.ps1") -Raw
        $r | Should -Match "pluginConfigs\\ForkWatch\.json"
        $pattern = '"[A-Za-z]:\\\\(?:[^"\\]+\\\\)*?Juegos\\\\FFXIV\\\\'
        $r.Contains("'$pattern'") | Should -BeTrue
        $sample = '{"Z:\\Users\\Old\\Documents\\Juegos\\FFXIV\\Plugins\\A\\A.dll": {}, "RepoPath": "D:\\Docs\\Juegos\\FFXIV\\Plugins\\B", "x": "C:\\Other\\A.dll"}'
        $out = [regex]::Replace($sample, $pattern, '"N:\\New\\Juegos\\FFXIV\\')
        $out | Should -Be '{"N:\\New\\Juegos\\FFXIV\\Plugins\\A\\A.dll": {}, "RepoPath": "N:\\New\\Juegos\\FFXIV\\Plugins\\B", "x": "C:\\Other\\A.dll"}'
    }
    # A restore from an October backup replaced a newer layout and left nothing to go back to.
    It "setup-start-menu restore saves the current layout before touching anything" {
        $bat = Get-Content (Join-Path $PSScriptRoot "..\optional\setup-start-menu.bat") -Raw
        $save = $bat.IndexOf('start-menu-before-restore')
        $save | Should -BeGreaterThan 0
        $save | Should -BeLessThan $bat.IndexOf('foreach ($item in @(Get-ProgramShortcuts -Root $shortcuts))')
        $save | Should -BeLessThan $bat.IndexOf('Copy-Item $backup $startMenu')
    }
    # The FFXIV restore is this owner's game setup, not something every PC needs: it is optional
    # and never part of run-all.bat (it was step 12 until 2026-11-30).
    It "the FFXIV restore is optional only, never a numbered (run-all) script" {
        # Runs it = calls the helper script; a comment that points at the optional launcher is fine.
        @(Get-ChildItem (Join-Path $PSScriptRoot '..') -Filter '*.bat' | Where-Object { $_.Name -match '^\d' -and (Get-Content -LiteralPath $_.FullName -Raw) -match 'restore-ffxiv-profiles\.(ps1|bat)"' }) | Should -BeNullOrEmpty
        $bat = Get-Content (Join-Path $PSScriptRoot "..\optional\restore-ffxiv-profiles.bat") -Raw
        $bat | Should -Match '%~dp0\.\.\\sources\\restore-ffxiv-profiles\.ps1" %\*'
        # Elevates only when the token is not already admin (no second UAC prompt from an elevated run).
        $bat | Should -Match 'IsInRole\(\[Security\.Principal\.WindowsBuiltInRole\]::Administrator\)'
    }
    # 'Heiner' here sent account PC-COSITO's Desktop/Documents/... to Z:\Users\Heiner.
    It "profile-folders.config does not hardcode a user name" {
        $line = Get-Content (Join-Path $PSScriptRoot "..\profile-folders.config") | Where-Object { $_ -match '^TARGET_PROFILE_FOLDER=' }
        $line | Should -Match '^TARGET_PROFILE_FOLDER=(AUTO)?\s*$'
    }
}

# ─────────────────────────────────────────────
# 99 — remove-windows-ai
# ─────────────────────────────────────────────
Describe "99-remove-windows-ai" {
    It "script exists" {
        Test-Path (Join-Path $PSScriptRoot "..\99-remove-windows-ai.bat") | Should -BeTrue
    }
    # The zoicware repo and account were deleted (2026-11-19); a deleted account name can be
    # re-registered by anyone, so nothing may be fetched from it and run elevated.
    It "never fetches the deleted zoicware RemoveWindowsAI script" {
        $lines = Get-Content (Join-Path $PSScriptRoot "..\99-remove-windows-ai.bat") | Where-Object { $_ -notmatch 'echo\s+#' -and $_ -notmatch '^\s*::' }
        ($lines -join "`n") | Should -Not -Match 'githubusercontent\.com/zoicware'
    }
    It "removes Windows AI unattended through Win11Debloat's AI options, and verifies the settings" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\99-remove-windows-ai.bat") -Raw
        # One list of AI options, in the helper, shared with 11 (which leaves exactly these out).
        $script | Should -Match '\$aiFeatures = \$Win11DebloatAiOptions'
        $helper = Get-Content (Join-Path $PSScriptRoot "..\sources\win11debloat.ps1") -Raw
        foreach ($opt in 'DisableCopilot', 'DisableRecall', 'DisableClickToDo', 'DisableAISvcAutoStart', 'DisablePaintAI', 'DisableNotepadAI', 'DisableEdgeAI') { $helper | Should -Match "'$opt'" }
        # Not being able to enumerate Appx packages is a failure now, as it is in 11.
        $script | Should -Match "failed\.Add\('AI packages \(cannot enumerate\)'\)"
        $script | Should -Match 'Invoke-Win11Debloat -Root \$root -Arguments \$aiArgs'
        $script | Should -Match 'Remove-AppxProvisionedPackage'
        # Packages alone are half of it: the policies are checked against Win11Debloat's .reg files.
        $script | Should -Match '\$mismatch = @\(Test-Win11DebloatFeature -Root \$root -FeatureId \$aiFeatures\)'
    }
}

# Shared by 11 and 99 (2026-11-29). The debloat.raphi.re launcher could stop the unattended run on
# a Read-Host, wiped the console and hid Win11Debloat's output in a second window.
Describe "sources\win11debloat.ps1" {
    BeforeAll {
        $script:wdHelper = Join-Path $PSScriptRoot '..\sources\win11debloat.ps1'
    }
    It "11 and 99 use the helper, never the debloat.raphi.re launcher" {
        foreach ($name in '11-setup-win11debloat.bat', '99-remove-windows-ai.bat') {
            $lines = Get-Content (Join-Path $PSScriptRoot "..\$name") | Where-Object { $_ -notmatch 'echo\s+#' -and $_ -notmatch '^\s*::' }
            ($lines -join "`n") | Should -Not -Match 'debloat\.raphi\.re' -Because "$name must not run the launcher"
            ($lines -join "`n") | Should -Match '>>"%SCRIPT%" echo \. "%~dp0sources\\win11debloat\.ps1"'
        }
    }
    It "never prompts: no Read-Host / ReadKey, checksum required, Clear-Host stubbed" {
        $text = Get-Content $script:wdHelper -Raw
        $code = ($text -split "`r?`n" | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
        $code | Should -Not -Match 'Read-Host|ReadKey'
        $code | Should -Match "SHA256SUMS"
        $code | Should -Match 'function global:Clear-Host \{\}'
    }
    It "a download that keeps failing returns `$null after 3 attempts without asking anything" {
        . $script:wdHelper
        Mock Invoke-RestMethod { throw 'simulated: no network' }
        Mock Start-Sleep { }
        $r = Get-Win11Debloat -WorkRoot (Join-Path $TestDrive 'wd')
        $r | Should -BeNullOrEmpty
        Should -Invoke Invoke-RestMethod -Times 3 -Exactly
    }
    It "Test-Win11DebloatFeature compares each .reg value with the live registry" {
        . $script:wdHelper
        $root = Join-Path $TestDrive 'wdroot'
        New-Item -ItemType Directory -Path (Join-Path $root 'Config'), (Join-Path $root 'Regfiles') -Force | Out-Null
        $key = 'Software\PCSetupTest-' + [guid]::NewGuid().ToString('N')
        $features = @{ Features = @(
            @{ FeatureId = 'Good'; RegistryKey = 'good.reg'; MinVersion = $null; MaxVersion = $null },
            @{ FeatureId = 'Bad'; RegistryKey = 'bad.reg'; MinVersion = $null; MaxVersion = $null },
            @{ FeatureId = 'Future'; RegistryKey = 'bad.reg'; MinVersion = 999999; MaxVersion = $null },
            @{ FeatureId = 'NoReg'; RegistryKey = $null; MinVersion = $null; MaxVersion = $null }) }
        $features | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $root 'Config\Features.json')
        $good = "Windows Registry Editor Version 5.00`r`n`r`n[HKEY_CURRENT_USER\$key]`r`n`"Num`"=dword:00000001`r`n`"Str`"=`"on`"`r`n`"Gone`"=-`r`n"
        $bad = "Windows Registry Editor Version 5.00`r`n`r`n[HKEY_CURRENT_USER\$key]`r`n`"Num`"=dword:00000002`r`n`"Missing`"=dword:00000001`r`n`r`n[-HKEY_CURRENT_USER\$key]`r`n"
        [IO.File]::WriteAllText((Join-Path $root 'Regfiles\good.reg'), $good, [Text.Encoding]::Unicode)
        [IO.File]::WriteAllText((Join-Path $root 'Regfiles\bad.reg'), $bad, [Text.Encoding]::Unicode)
        $k = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($key)
        try {
            $k.SetValue('Num', 1, [Microsoft.Win32.RegistryValueKind]::DWord)
            $k.SetValue('Str', 'on')
            @(Test-Win11DebloatFeature -Root $root -FeatureId 'Good', 'Future', 'NoReg').Count | Should -Be 0
            $m = @(Test-Win11DebloatFeature -Root $root -FeatureId 'Bad')
            $m.Count | Should -Be 3
            ($m -join "`n") | Should -Match 'Num = 1, expected 2'
            ($m -join "`n") | Should -Match 'Missing = missing, expected 1'
            ($m -join "`n") | Should -Match 'should not exist'
            @(Test-Win11DebloatFeature -Root $root -FeatureId 'Unknown')[0] | Should -Match 'not an option'
        }
        finally { $k.Close(); [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($key, $false) }
    }
}

# -----------------------------
# update-all (utility, no number prefix)
# -----------------------------
Describe "run-all" {
    It "prints wall-clock time per script and a total in the summary" {
        $bat = Get-Content (Join-Path $PSScriptRoot "..\run-all.bat") -Raw
        $bat | Should -Match ':elapsed'
        $bat | Should -Match 'Time per script'
        # Fake scripts: one sleeps ~2 s and succeeds, one fails with 3. PCSETUP_REMOTE_CALL keeps
        # the runner from opening Explorer at the end.
        $dir = Join-Path $env:TEMP "pcsetup-test-runall-$([guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $dir | Out-Null
        try {
            Copy-Item (Join-Path $PSScriptRoot "..\run-all.bat") $dir
            [IO.File]::WriteAllText((Join-Path $dir '0-fast.bat'), "@echo off`r`nping -n 3 127.0.0.1 >nul`r`nexit /b 0`r`n")
            [IO.File]::WriteAllText((Join-Path $dir '1-fails.bat'), "@echo off`r`nexit /b 3`r`n")
            $env:PCSETUP_REMOTE_CALL = '1'
            $out = & cmd.exe /c "`"$(Join-Path $dir 'run-all.bat')`"" 2>&1 | Out-String
            $code = $LASTEXITCODE
            $code | Should -Be 1
            $out | Should -Match 'Time per script \(total 0m 0[1-9]s\)'
            $out | Should -Match '0m 0[1-9]s  0-fast\.bat  \(exit 0\)'
            $out | Should -Match '0m 0\ds  1-fails\.bat  \(exit 3\)'
            $out | Should -Match '1-fails\.bat - exit 3 after 0m 0\ds'
        }
        finally {
            $env:PCSETUP_REMOTE_CALL = $null
            Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    # Owner's rule (2026-12-02): every choice is made at the start, then the run goes on alone.
    # Fake scripts: 1-asks is marked, records each call to a file and answers in ask mode; 0-first
    # is unmarked and must never be called in the choices phase (it would just do its work).
    It "asks the marked scripts first, before anything runs, and hands the answers to the real run" {
        $dir = Join-Path $env:TEMP "pcsetup-test-runall-ask-$([guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $dir | Out-Null
        try {
            Copy-Item (Join-Path $PSScriptRoot "..\run-all.bat") $dir
            $trace = Join-Path $dir 'trace.txt'
            [IO.File]::WriteAllText((Join-Path $dir '0-first.bat'), "@echo off`r`n>>`"$trace`" echo run 0-first ask=%PCSETUP_ASK_ONLY%`r`nexit /b 0`r`n")
            [IO.File]::WriteAllText((Join-Path $dir '1-asks.bat'), (@(
                        '@echo off', ':: pcsetup-asks-first',
                        "if `"%PCSETUP_ASK_ONLY%`"==`"1`" (", "    >>`"$trace`" echo ask 1-asks",
                        '    >>"%PCSETUP_CHOICES%" echo PCSETUP_TEST_PICK=blue', '    >>"%PCSETUP_CHOICES%" echo EVIL=1',
                        '    exit /b 0', ')',
                        ">>`"$trace`" echo run 1-asks pick=%PCSETUP_TEST_PICK% evil=%EVIL% ask=%PCSETUP_ASK_ONLY%",
                        'exit /b 0', '') -join "`r`n"))
            $env:PCSETUP_REMOTE_CALL = '1'
            $out = & cmd.exe /c "`"$(Join-Path $dir 'run-all.bat')`"" 2>&1 | Out-String
            $LASTEXITCODE | Should -Be 0 -Because $out
            $lines = @(Get-Content -LiteralPath $trace | ForEach-Object { $_.Trim() })
            $lines[0] | Should -Be 'ask 1-asks'
            $lines[1] | Should -Be 'run 0-first ask='
            $lines[2] | Should -Be 'run 1-asks pick=blue evil= ask='
            $lines.Count | Should -Be 3
        }
        finally {
            $env:PCSETUP_REMOTE_CALL = $null
            Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It "the scripts with a menu carry the marker and answer in ask mode" {
        foreach ($f in '0.1-ownerships.bat', '5-move-profile-folders.bat') {
            $t = Get-Content (Join-Path $PSScriptRoot "..\$f") -Raw
            $t | Should -Match 'pcsetup-asks-first'
            $t | Should -Match 'PCSETUP_ASK_ONLY'
        }
        Get-Content (Join-Path $PSScriptRoot '..\0.1-ownerships.bat') -Raw | Should -Match '-Mode Ask -ResultFile "%PCSETUP_CHOICES%"'
        Get-Content (Join-Path $PSScriptRoot '..\5-move-profile-folders.bat') -Raw | Should -Match 'echo PCSETUP_PROFILE_ACTION=!PF_ACTION!'
    }
}

# Scripts with a PCSETUP_GENERATE_ONLY hook: CMD writes the PowerShell file and stops, and the
# file is parsed under Windows PowerShell 5.1 - what CMD's echo actually wrote is what runs, and a
# lost caret or quote shows up only there. PCSETUP_CI is cleared for the child (script 2 skips its
# whole body in CI before generating anything).
Describe "generated scripts parse under Windows PowerShell 5.1" {
    BeforeDiscovery {
        $generatedScripts = @(
            @{ Bat = '1-delete-node-modules.bat'; Out = 'temp-delete-node-modules.ps1' }
            @{ Bat = '2-setup-windows.bat'; Out = 'temp-setup.ps1' }
            @{ Bat = '3-setup-node.bat'; Out = 'temp-node-setup.ps1' }
            @{ Bat = '4-fix-execution-policy.bat'; Out = 'temp-execpolicy.ps1' }
            @{ Bat = 'optional\setup-work.bat'; Out = 'temp-work-setup.ps1' }
            @{ Bat = 'optional\setup-makeplace-ffxiv.bat'; Out = 'temp-makeplace-setup.ps1' }
        )
    }
    It "<Bat> generates a script that parses" -ForEach $generatedScripts {
        $generated = Join-Path $env:TEMP $Out
        Remove-Item -LiteralPath $generated -Force -ErrorAction SilentlyContinue
        $savedCI = $env:PCSETUP_CI
        $env:PCSETUP_GENERATE_ONLY = '1'
        $env:PCSETUP_CI = $null
        try { & cmd.exe /c "`"$(Join-Path $PSScriptRoot "..\$Bat")`"" | Out-Null }
        finally { $env:PCSETUP_GENERATE_ONLY = $null; $env:PCSETUP_CI = $savedCI }
        Test-Path -LiteralPath $generated | Should -BeTrue
        $out = & "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -Command "`$e = `$null; [void][System.Management.Automation.Language.Parser]::ParseFile('$generated', [ref]`$null, [ref]`$e); `$e | ForEach-Object { `$_.Message + ' @ line ' + `$_.Extent.StartLineNumber }; 'ERRORS=' + @(`$e).Count"
        ($out | Select-Object -Last 1) | Should -Be 'ERRORS=0' -Because ($out -join "`n")
    }
    It "script 3's retry count survives CMD (a trailing standalone digit is a file handle)" {
        Get-Content (Join-Path $PSScriptRoot '..\3-setup-node.bat') -Raw | Should -Match '>>"%SCRIPT%" echo     \$maxAttempts = 4'
    }
}

# ─────────────────────────────────────────────
# 0.1 - take ownership of the other drives (2026-12-01)
# ─────────────────────────────────────────────
Describe "0.1-ownerships" {
    BeforeAll {
        $script:ownBat = Join-Path $PSScriptRoot '..\0.1-ownerships.bat'
        $script:ownPs1 = Join-Path $PSScriptRoot '..\sources\ownership-drives.ps1'
        $script:ownAst = [System.Management.Automation.Language.Parser]::ParseFile($script:ownPs1, [ref]$null, [ref]$null)
        function Get-OwnFunctionText([string]$Name) {
            $fn = $script:ownAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Name }, $true)
            if (-not $fn) { throw "function $Name not found in ownership-drives.ps1" }
            return $fn.Extent.Text
        }
    }
    It "the .bat follows the conventions: CRLF, elevation, PSModulePath cleared, logic in sources\" {
        $bat = [IO.File]::ReadAllText($script:ownBat)
        $bat | Should -Not -Match '(?<!\r)\n'
        $bat | Should -Match 'Start-Process ''%~f0'' -Verb RunAs'
        $bat | Should -Match 'set "PSModulePath="'
        $bat | Should -Match 'set "SCRIPT=%~dp0sources\\ownership-drives\.ps1"'
        $bat | Should -Match '-File "%SCRIPT%" -Mode Menu'
        # The menu is timed and the work goes to a background process: the run never waits on it.
        $ps1 = Get-Content $script:ownPs1 -Raw
        $ps1 | Should -Match "-WindowStyle Hidden -WorkingDirectory \`$env:SystemRoot -PassThru"
        $ps1 | Should -Match 'ProcessPriorityClass\]::BelowNormal'
        $ps1 | Should -Match '-Timeout \$Seconds -MenuSeconds \$MenuSeconds -TimeoutAction 0'
    }
    It "ownership-drives.ps1 and console-menu.ps1 are ASCII and parse under Windows PowerShell 5.1" {
        foreach ($f in $script:ownPs1, (Join-Path $PSScriptRoot '..\sources\console-menu.ps1')) {
            @([IO.File]::ReadAllBytes($f) | Where-Object { $_ -gt 127 }).Count | Should -Be 0 -Because "$f must stay ASCII"
            $out = & "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -Command "`$e = `$null; [void][System.Management.Automation.Language.Parser]::ParseFile('$f', [ref]`$null, [ref]`$e); 'ERRORS=' + @(`$e).Count"
            ($out | Select-Object -Last 1) | Should -Be 'ERRORS=0' -Because $f
        }
    }
    It "never offers the Windows drive, and refuses it in the worker too" {
        $doneFile = Join-Path $env:TEMP ("pcsetup-own-done-" + [guid]::NewGuid().ToString('N') + '.json')
        foreach ($n in 'Read-JsonFile', 'Get-VolumeIds', 'Get-OwnershipDrives') { Invoke-Expression (Get-OwnFunctionText $n) }
        $list = @(Get-OwnershipDrives)
        $sys = @($list | Where-Object { $_.Name -eq $env:SystemDrive.ToUpperInvariant() })
        $sys.Count | Should -Be 1
        $sys[0].Offer | Should -BeFalse
        $sys[0].Default | Should -BeFalse
        @($list | Where-Object { $_.Default -and -not $_.Offer }).Count | Should -Be 0
        @($list | Where-Object { $_.Default -and $_.Type -ne 'Fixed' }).Count | Should -Be 0
        Get-OwnFunctionText 'Invoke-Worker' | Should -Match 'if \(\$drive -eq \$system\) \{ Add-WorkerFailure "\$drive is the Windows drive - refused"; continue \}'
    }
    It "leaves the folders Windows owns on purpose alone" {
        # The lists live in the file shared with script 9's Explorer entry.
        $ps1 = Get-Content (Join-Path $PSScriptRoot '..\sources\take-ownership.ps1') -Raw
        foreach ($n in 'System Volume Information', '$RECYCLE.BIN', 'WindowsApps', 'ModifiableWindowsApps', 'WpSystem', '$WinREAgent', 'Config.Msi') {
            $ps1 | Should -Match ("\`$excludedAnywhere = @\([^)]*'" + [regex]::Escape($n) + "'")
        }
        foreach ($n in 'Recovery', 'XboxGames', 'pagefile.sys', 'swapfile.sys', 'hiberfil.sys') {
            $ps1 | Should -Match ("\`$excludedAtRoot = @\([^)]*'" + [regex]::Escape($n) + "'")
        }
    }
    It "runs the recursive takeown/icacls only on link-free subtrees" {
        # takeown /r and icacls /t (even /l) walk INTO junctions and symbolic links: a junction to
        # C:\Windows on another drive would hand Windows to the user. Checked 2026-12-01.
        # The walk is shared with step 5 (sources\link-safe-tree.ps1).
        $walker = Get-Content (Join-Path $PSScriptRoot '..\sources\link-safe-tree.ps1') -Raw
        $walker | Should -Match 'ReparsePoint\) -ne 0\) \{ \$dirty = \$true'
        $walker | Should -Match 'foreach \(\$c in \$cleanDirs\) \{ & \$s\.Subtree \$c \}'
        @([regex]::Matches($walker, '& \$s\.Subtree')).Count | Should -Be 1
        # The takeown/icacls pair over that walk is shared by step 0.1 and script 9's Explorer entry.
        $to = Get-Content (Join-Path $PSScriptRoot '..\sources\take-ownership.ps1') -Raw
        $to | Should -Match '-Subtree \{ param\(\$Path\) & \$apply \$Path \$true \}'
        $to | Should -Match '-Single \{ param\(\$Path, \$IsRoot\) & \$apply \$Path \$false \}'
        $to | Should -Match '/grant \*S-1-3-4:F /t /c /l /q'
        (Get-Content $script:ownPs1 -Raw) | Should -Match 'Invoke-TakeOwnershipTree -Root \$root'
    }
    It "does not follow a junction to a folder outside the tree (functional, Windows PowerShell 5.1)" -Skip:(-not $IsAdmin -or $IsCI) {
        $root = Join-Path $env:TEMP ('pcsetup-own-' + [guid]::NewGuid().ToString('N'))
        $tree = Join-Path $root 'tree'; $outside = Join-Path $root 'outside'
        foreach ($d in "$tree\clean\deep", "$tree\withlink\sub", "$tree\System Volume Information", $outside) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
        Set-Content "$tree\clean\deep\a.txt" 'a'; Set-Content "$tree\withlink\sub\b.txt" 'b'
        Set-Content "$tree\System Volume Information\x.txt" 'x'; Set-Content "$outside\secret.txt" 's'
        New-Item -ItemType Junction -Path "$tree\withlink\link" -Target $outside | Out-Null
        $runner = Join-Path $root 'run.ps1'
        try {
            # Everything starts owned by SYSTEM, so a change of hands is visible.
            & icacls.exe $root /setowner '*S-1-5-18' /t /c /l /q | Out-Null
            # The shared file, dot-sourced as step 0.1 does (no -Path: functions only).
            $body = @(
                "`$ErrorActionPreference = 'Stop'"
                ". '$(Join-Path $PSScriptRoot '..\sources\take-ownership.ps1')'"
                "`$w = Invoke-TakeOwnershipTree -Root '$tree' -OnProblem { param(`$t) `"F: `$t`" | Out-Host }"
                '"FAILURES=$($w.Problems)"; "LINKS=$($w.Links)"; "SKIPPED=$($w.Skipped)"'
            )
            Set-Content -LiteralPath $runner -Value $body -Encoding UTF8
            $out = @(& "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $runner 2>&1 | ForEach-Object { "$_" })
            $out | Should -Contain 'FAILURES=0' -Because ($out -join "`n")
            $out | Should -Contain 'LINKS=1'
            $out | Should -Contain 'SKIPPED=1'
            $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            $ownerOf = { param($p) (Get-Acl -LiteralPath $p).GetOwner([Security.Principal.SecurityIdentifier]).Value }
            foreach ($p in $tree, "$tree\clean\deep\a.txt", "$tree\withlink", "$tree\withlink\sub\b.txt") { & $ownerOf $p | Should -Be $me -Because "$p is inside the tree" }
            # The junction's target and what Windows owns keep their owner.
            foreach ($p in $outside, "$outside\secret.txt", "$tree\System Volume Information", "$tree\System Volume Information\x.txt") { & $ownerOf $p | Should -Be 'S-1-5-18' -Because "$p must not change hands" }
        }
        finally {
            Remove-Item -LiteralPath "$tree\withlink\link" -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    It "script 9's folder and drive entries run the same link-safe file, from an admin-only copy" {
        $s9 = Get-Content (Join-Path $PSScriptRoot '..\9-context-menu-take-ownership.bat') -Raw
        # No raw recursive takeown/icacls on folders or drives any more (they follow junctions).
        $s9 | Should -Not -Match '/r /d y'
        $s9 | Should -Match "foreach \(\`$n in 'take-ownership\.ps1', 'link-safe-tree\.ps1'\)"
        $s9 | Should -Match 'Test-AdminOnlyWrite \$pcsetupDir'
        # Files and folders: the script itself with the path in double quotes (an apostrophe in a
        # single-quoted -ArgumentList used to break the command); it elevates itself.
        $s9 | Should -Match '\$fileCmd = "powershell\.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \$\{q\}\$toScript\$\{q\} -Path \$\{q\}%%1 \$\{q\}"'
        $s9 | Should -Match '\$dirCmd = \$fileCmd'
        $s9 | Should -Not -Match "Start-Process cmd -ArgumentList '/c takeown"
        $s9 | Should -Match "@\('S-1-5-32-545', 'ReadAndExecute'\)"
        $s9 | Should -Match '\$driveCmd = "powershell\.exe -NoProfile -ExecutionPolicy Bypass -File \$\{q\}\$toScript\$\{q\} -Path \$\{q\}%%1 \$\{q\}"'
        $to = Get-Content (Join-Path $PSScriptRoot '..\sources\take-ownership.ps1') -Raw
        # Elevates only when run with -Path, so dot-sourcing it never relaunches or exits the caller.
        $to | Should -Match 'if \(\$Path -and -not \(\[Security\.Principal\.WindowsPrincipal\]'
        $to | Should -Match 'function Test-ProtectedTarget'
        (Get-Content (Join-Path $PSScriptRoot '..\uninstall\context-menu-take-ownership.bat') -Raw) | Should -Match "PCSetup\\take-ownership"
    }
    It "run-all sorts by [double] so 0.1 runs between 0 and 1, and reports the background job at the end" {
        $runAll = Get-Content (Join-Path $PSScriptRoot '..\run-all.bat') -Raw
        $runAll | Should -Match "Sort-Object \{ \[double\]\(\`$_\.BaseName -split '-'\)\[0\] \}"
        $runAll | Should -Match 'ownership-drives\.ps1" -Mode Report'
        $runAll | Should -Match 'if errorlevel 1 >>"%FAIL_LIST%" echo 0\.1-ownerships\.bat'
        $names = @('99-remove-windows-ai.bat', '1-delete-node-modules.bat', '0.1-ownerships.bat', '10-setup-exclusions.bat', '0-init-prereqs.bat', '2-setup-windows.bat')
        $sorted = @($names | Sort-Object { [double]($_ -split '-')[0] })
        ($sorted -join ',') | Should -Be '0-init-prereqs.bat,0.1-ownerships.bat,1-delete-node-modules.bat,2-setup-windows.bat,10-setup-exclusions.bat,99-remove-windows-ai.bat'
        # remote-call waits for the job before its automatic reboot, which would cut it off.
        $remote = Get-Content (Join-Path $PSScriptRoot '..\remote-call.ps1') -Raw
        $remote | Should -Match '-File \$ownershipScript -Mode Wait'
        $remote.IndexOf('-Mode Wait') | Should -BeLessThan $remote.IndexOf('& shutdown.exe /r /t 60')
    }
}

# ─────────────────────────────────────────────
# One owner per thing, all users, no portables (2026-12-01)
# ─────────────────────────────────────────────
Describe "ownership and all-users refactor" {
    It "script 5 makes the relocated profile private and verifies it" {
        $bat = Get-Content (Join-Path $PSScriptRoot '..\5-move-profile-folders.bat') -Raw
        $bat | Should -Match "\`$privateSids = @\('S-1-5-18', 'S-1-5-32-544', \`$userSid\)"
        $bat | Should -Match 'SetAccessRuleProtection\(\$true, \$false\)'
        $bat | Should -Match 'Add-Failure "private \$base"'
        # Back on the system drive the real profile's ACL is Windows' own and is not touched.
        $bat | Should -Match 'if \(\$base -ieq \$env:USERPROFILE\.TrimEnd'
    }
    It "restore-ffxiv-profiles makes C:\MINION private" {
        $r = Get-Content (Join-Path $PSScriptRoot '..\sources\restore-ffxiv-profiles.ps1') -Raw
        $r | Should -Match 'SetAccessRuleProtection\(\$true, \$false\)'
        $r | Should -Match 'C:\\MINION'
    }
    It "script 6: CurseForge for every account, TexTools only from a verified installer, FFLogs signer checked, Steam via HKLM" {
        $g = Get-Content (Join-Path $PSScriptRoot '..\6-setup-games.bat') -Raw
        $g | Should -Match 'function Remove-CurseForgeUserCopy'
        $g | Should -Match "Get-CurseForgeExe -Scope Machine"
        $g | Should -Match 'the portable zip is not used'
        $g | Should -Match '\$ttHash -ine \$ttDigest\.Substring\(7\)'
        $g | Should -Match "-notlike '\*Irksome and Strange\*'"
        $g | Should -Match "HKLM:\\SOFTWARE\\WOW6432Node\\Valve\\Steam' -Name InstallPath"
    }
    It "scripts 8 and 10 find Steam through HKCU, then HKLM, then Program Files (x86); no Scoop lookups" {
        foreach ($f in '8-fix-steam-icons.bat', '10-setup-exclusions.bat') {
            $t = Get-Content (Join-Path $PSScriptRoot "..\$f") -Raw
            $code = (($t -split "`r?`n") | Where-Object { $_ -notmatch 'echo\s+#' -and $_ -notmatch '^\s*::' }) -join "`n"
            $t | Should -Match "HKLM:\\SOFTWARE\\WOW6432Node\\Valve\\Steam'"
            $code | Should -Not -Match 'scoop prefix'
        }
        $s8 = Get-Content (Join-Path $PSScriptRoot '..\8-fix-steam-icons.bat') -Raw
        $s8 | Should -Match 'Steam is not installed - run 6-setup-games\.bat'
        # The third-party SFTA.ps1 is no longer downloaded and run.
        $s10 = Get-Content (Join-Path $PSScriptRoot '..\10-setup-exclusions.bat') -Raw
        (($s10 -split "`r?`n") | Where-Object { $_ -notmatch 'echo\s+#' -and $_ -notmatch '^\s*::' }) -join "`n" | Should -Not -Match 'SFTA'
    }
    It "script 7 checks Git's own Explorer entries are absent and looks nothing up in Scoop" {
        $t = Get-Content (Join-Path $PSScriptRoot '..\7-context-menu-terminal-install.bat') -Raw
        $code = (($t -split "`r?`n") | Where-Object { $_ -notmatch 'echo\s+#' -and $_ -notmatch '^\s*::' }) -join "`n"
        $t | Should -Match "foreach \(\`$gitKey in 'git_shell', 'git_gui'\)"
        $code | Should -Not -Match 'scoop prefix'
    }
    It "Win11Debloat options reach new accounts too (-Sysprep pass, verified in the Default user's hive)" {
        $w = Get-Content (Join-Path $PSScriptRoot '..\sources\win11debloat.ps1') -Raw
        foreach ($fn in 'Get-Win11DebloatSysprepFeature', 'Test-Win11DebloatDefaultUserFeature') { $w | Should -Match "function $fn" }
        $w | Should -Match "\`$mount = 'PCSetupDefault'"
        $w | Should -Match 'reg\.exe unload "HKU\\\$mount"'
        foreach ($f in '11-setup-win11debloat.bat', '99-remove-windows-ai.bat') {
            $t = Get-Content (Join-Path $PSScriptRoot "..\$f") -Raw
            $t | Should -Match "\`$sysprepArgs = @\('-Sysprep'\)"
            $t | Should -Match 'Test-Win11DebloatDefaultUserFeature -Root \$root -FeatureId \$sysprepIds'
        }
    }
    It "setup-work installs for every account and only checks Docker (script 2 owns it)" {
        $w = Get-Content (Join-Path $PSScriptRoot '..\optional\setup-work.bat') -Raw
        $w | Should -Not -Match '(?<!\r)\n'
        $w | Should -Match 'set "PSModulePath="'
        $w | Should -Match 'sources\\start-log\.ps1'
        $w | Should -Match 'Docker Desktop is missing: it is installed by 2-setup-windows\.bat'
        $w | Should -Not -Match "Id = 'Docker\.DockerDesktop'"
    }
    It "setup-optional-software verifies every item and exits 1 on failure" {
        $o = Get-Content (Join-Path $PSScriptRoot '..\optional\setup-optional-software.bat') -Raw
        $o | Should -Match 'set "PSModulePath="'
        $o | Should -Match 'if defined FAILURES \('
        $o | Should -Match 'endlocal & exit /b 1'
    }
    It "Re:MakePlace only checks 7-Zip (step 0 owns it) and swaps a verified copy in" {
        $m = Get-Content (Join-Path $PSScriptRoot '..\optional\setup-makeplace-ffxiv.bat') -Raw
        $m | Should -Match "Join-Path \`$env:ProgramFiles '7-Zip\\7z\.exe'"
        $m | Should -Match 'It is installed by 0-init-prereqs\.bat'
        $m | Should -Match '\$newDir = "\$makeplaceDir\.new"'
        $m | Should -Match '\$asset\.digest'
    }
    It "download-video installs its tools for every account and no longer bootstraps Scoop or git" {
        $d = Get-Content (Join-Path $PSScriptRoot '..\optional\download-video.ps1') -Raw
        $code = (($d -split "`r?`n") | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
        $code | Should -Not -Match 'get\.scoop\.sh'
        foreach ($id in 'yt-dlp\.yt-dlp', 'Gyan\.FFmpeg', 'DenoLand\.Deno', 'mikf\.gallery-dl') { $d | Should -Match "Winget = '$id'" }
    }
    It "unlock-pdf uses the machine JAVA_HOME and has no Scoop fallback" {
        $u = Get-Content (Join-Path $PSScriptRoot '..\optional\unlock-pdf.ps1') -Raw
        $code = (($u -split "`r?`n") | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
        $u | Should -Match "GetEnvironmentVariable\('JAVA_HOME', 'Machine'\)"
        $code | Should -Not -Match 'scoop'
    }
    It "the Cloudflare scripts check cloudflared (script 2 owns it) and never install it or WSL" {
        foreach ($f in 'setup-cloudflare.ps1', 'install-tunnel.ps1', 'install-ssh-tunnel.ps1') {
            $t = Get-Content (Join-Path $PSScriptRoot "..\cloudflared\$f") -Raw
            $code = (($t -split "`r?`n") | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
            $code | Should -Not -Match 'msiexec' -Because "$f must not install cloudflared"
            $t | Should -Match '2-setup-windows\.bat'
        }
        $setup = Get-Content (Join-Path $PSScriptRoot '..\cloudflared\setup-cloudflare.ps1') -Raw
        $setupCode = (($setup -split "`r?`n") | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
        $setupCode | Should -Not -Match "'--install'"
        $setup | Should -Match 'PCSetup\\reboot-required\.flag'
    }
    It "install-itch checks the installed itch-setup's signature before running --upgrade" {
        $i = Get-Content (Join-Path $PSScriptRoot '..\optional\installers\install-itch.bat') -Raw
        $i.IndexOf('if (-not (Test-ItchSigned $setupExe))') | Should -BeGreaterThan 0
        $i.IndexOf('if (-not (Test-ItchSigned $setupExe))') | Should -BeLessThan $i.IndexOf("'--upgrade', '--silent'")
    }
}

Describe "update-all" {
    BeforeAll {
        $script:updateAllBat = Join-Path $PSScriptRoot "..\update-all.bat"
        $script:updateAllText = if (Test-Path $script:updateAllBat) { Get-Content $script:updateAllBat -Raw } else { '' }
    }
    It "script exists" {
        Test-Path $script:updateAllBat | Should -BeTrue
    }
    It "clears PSModulePath before spawning Windows PowerShell" {
        $script:updateAllText | Should -Match 'set "PSModulePath="'
    }
    It "puts redirection first on every generated line" {
        # `echo ... 3>>"%SCRIPT%"` eats a trailing standalone digit as a file handle (see 3-setup-node.bat).
        $trailing = ($script:updateAllText -split "`r?`n") | Where-Object { $_ -match '^\s*echo\b.*>>\s*"%SCRIPT%"\s*$' }
        $trailing | Should -BeNullOrEmpty
    }
    It "updates every package manager the setup scripts install with" {
        $script:updateAllText | Should -Match 'scoop update \*'
        # "*" alone covers this account's apps; the all-users (scoop install -g) ones need --global.
        $script:updateAllText | Should -Match 'scoop update \* --global'
        $script:updateAllText | Should -Match 'winget upgrade'
        # No Chocolatey any more (2026-12-01): the setup neither installs nor uses it.
        (($script:updateAllText -split "`r?`n") | Where-Object { $_ -notmatch 'echo #' }) -join "`n" | Should -Not -Match '& choco|choco(\.exe)?["'']?\s+(upgrade|outdated|install)'
        $script:updateAllText | Should -Match 'npm install -g \$name@latest'
        $script:updateAllText | Should -Not -Match 'npm\.cmd'
        # The npm CLIs live in the machine prefix; another prefix would update a different set.
        $script:updateAllText | Should -Match "\`$npmPrefixExpected = Join-Path \`$env:ProgramData 'npm'"
    }
    It "runs Patch My PC silently as the final sweep" {
        $script:updateAllText | Should -Match 'PatchMyPC-HomeUpdater\.exe'
        $script:updateAllText | Should -Match "'/s'"
    }
    It "never upgrades WSL through winget (restarting the VM kills the WSL-hosted console services)" {
        $script:updateAllText | Should -Match "'Microsoft\.WSL'"
    }
    It "generated winget parser reads a captured upgrade table" {
        # The parser is extracted from the GENERATED file, so this exercises what CMD's echo
        # actually wrote. The first version lost its '^' anchors to CMD and returned zero rows
        # while winget itself listed 21 upgrades - which no static check on the .bat could see.
        $generated = Join-Path $env:TEMP 'temp-update-all.ps1'
        Remove-Item $generated -Force -ErrorAction SilentlyContinue
        $env:PCSETUP_GENERATE_ONLY = '1'
        try { & cmd.exe /c "`"$script:updateAllBat`"" | Out-Null } finally { $env:PCSETUP_GENERATE_ONLY = $null }
        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($generated, [ref]$tokens, [ref]$errors)
        $fn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'ConvertFrom-WingetTable' }, $true) | Select-Object -First 1
        $fn | Should -Not -BeNullOrEmpty
        Invoke-Expression $fn.Extent.Text
        $fixture = @(
            "   -`r   \`r   |`r   /`rName                        Id                          Version      Available    Source",
            "-------------------------------------------------------------------------------------------------",
            "AdGuard                     AdGuard.AdGuard             7.22.5282.0  8.0.5570     winget",
            "Windows Subsystem for Linux Microsoft.WSL               2.7.11.0     2.7.13       winget",
            "Docker Desktop              Docker.DockerDesktop        4.85.0       4.91.0       winget",
            "3 upgrades available.",
            "",
            "The following packages have an upgrade available, but require explicit targeting for upgrade:",
            "Name                        Id                          Version      Available    Source",
            "-------------------------------------------------------------------------------------------------",
            "Something Pinned            Vendor.Pinned               1.0          2.0          winget"
        )
        $rows = ConvertFrom-WingetTable $fixture
        @($rows | ForEach-Object { $_.Id }) | Should -Be @('AdGuard.AdGuard', 'Microsoft.WSL', 'Docker.DockerDesktop')
        @($rows | ForEach-Object { $_.Name })[1] | Should -Be 'Windows Subsystem for Linux'
        (ConvertFrom-WingetTable @('No installed package found matching input criteria.')).Count | Should -Be 0
    }
    It "consumes the outdated lists by variable, never by piping the function directly" {
        # Both helpers return a collection. In Windows PowerShell 5.1 a function's output is
        # unrolled one level, so `Get-WingetOutdated | Where-Object` hands Where-Object the whole
        # ArrayList as ONE object: `$_.Id` then member-enumerates into an array, the skip table
        # never matches, and the failure printed the merged nonsense
        # "Winamp Windows Subsystem for Linux (Winamp.Winamp Microsoft.WSL) still outdated".
        # `Get-ScoopOutdated` has the mirror problem: one outdated app comes back as a bare
        # PSCustomObject whose .Count is empty in 5.1, which printed "Scoop: updated 0 of .".
        $generated = Join-Path $env:TEMP 'temp-update-all.ps1'
        Remove-Item $generated -Force -ErrorAction SilentlyContinue
        $env:PCSETUP_GENERATE_ONLY = '1'
        try { & cmd.exe /c "`"$script:updateAllBat`"" | Out-Null } finally { $env:PCSETUP_GENERATE_ONLY = $null }
        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($generated, [ref]$tokens, [ref]$errors)
        $calls = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -in @('Get-WingetOutdated', 'Get-ScoopOutdated') }, $true)
        @($calls).Count | Should -BeGreaterThan 2
        foreach ($call in $calls) {
            $pipeline = $call.Parent
            $pipeline.PipelineElements.Count | Should -Be 1 -Because "$($call.Extent.Text) at line $($call.Extent.StartLineNumber) must not feed a pipeline"
            $assignment = $pipeline.Parent
            while ($assignment -and $assignment -isnot [System.Management.Automation.Language.AssignmentStatementAst]) { $assignment = $assignment.Parent }
            $assignment | Should -Not -BeNullOrEmpty -Because "$($call.Extent.Text) at line $($call.Extent.StartLineNumber) must be assigned to a variable first"
            $assignment.Right.Extent.Text | Should -Match '^@\(' -Because "$($call.Extent.Text) at line $($call.Extent.StartLineNumber) must be wrapped in @() so one row still has a Count"
        }
    }
    It "generated winget parser gives one row a Count of 1" {
        $generated = Join-Path $env:TEMP 'temp-update-all.ps1'
        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($generated, [ref]$tokens, [ref]$errors)
        $fn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'ConvertFrom-WingetTable' }, $true) | Select-Object -First 1
        Invoke-Expression $fn.Extent.Text
        $one = @(ConvertFrom-WingetTable @(
            "Name   Id            Version Available    Source",
            "--------------------------------------------------",
            "Winamp Winamp.Winamp 5.92.0  5.92.0.10042 winget",
            "1 upgrades available."
        ))
        $one.Count | Should -Be 1
        $one[0].Id | Should -Be 'Winamp.Winamp'
        $one[0].Name | Should -Be 'Winamp'
    }
    It "generated script parses under Windows PowerShell 5.1" {
        # PCSETUP_GENERATE_ONLY makes the .bat write the PowerShell file and stop, so the real
        # CMD echo/escape processing is exercised without upgrading anything on this machine.
        $generated = Join-Path $env:TEMP 'temp-update-all.ps1'
        Remove-Item $generated -Force -ErrorAction SilentlyContinue
        $env:PCSETUP_GENERATE_ONLY = '1'
        try { & cmd.exe /c "`"$script:updateAllBat`"" | Out-Null } finally { $env:PCSETUP_GENERATE_ONLY = $null }
        Test-Path $generated | Should -BeTrue
        $probe = "`$t=`$null;`$e=`$null;[void][System.Management.Automation.Language.Parser]::ParseFile('$generated',[ref]`$t,[ref]`$e);if(`$e){`$e|ForEach-Object{`$_.ToString()};exit 1}"
        $out = & powershell.exe -NoProfile -NonInteractive -Command $probe 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 0 -Because $out
    }
}


Describe "download-video" {
    BeforeAll {
        $script:dvScript = Join-Path $PSScriptRoot "..\optional\download-video.ps1"
        # The script runs whole when dot-sourced (param + elevation + clipboard), so the pure helpers
        # are lifted out of it by name through the AST and defined here on their own.
        $tokens = $null; $errors = $null
        $script:dvAst = [System.Management.Automation.Language.Parser]::ParseFile($script:dvScript, [ref]$tokens, [ref]$errors)
        $script:dvParseErrors = $errors
        foreach ($name in 'Resolve-VideoLink', 'ConvertFrom-TweetApi', 'Select-TweetFormat', 'Get-SafeName', 'Get-CompressCandidates', 'Get-Av1TargetPath',
                          'Get-SampleWindows', 'Find-QualityCrf', 'Get-PredictedBytes', 'Get-MatchedStart',
                          'New-PcSetupStamp', 'ConvertFrom-PcSetupStamp', 'Join-PcSetupComment') {
            $fn = $script:dvAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true) | Select-Object -First 1
            if ($fn) { Invoke-Expression $fn.Extent.Text }
        }
        # Trimmed from live responses for x.com/mlmgay86/status/2100353858320859279 (2026-09-20).
        $script:fxJson = @'
{"code":200,"message":"OK","tweet":{"id":"2100353858320859279","url":"https://x.com/mlmgay86/status/2100353858320859279","text":"","created_at":"Wed Sep 16 22:39:17 +0000 2026","created_timestamp":1789598357,"possibly_sensitive":true,
"author":{"screen_name":"mlmgay86","name":"fancy name"},
"media":{"all":[],"videos":[{"id":"2096705266976956416","type":"video","duration":164.566,"width":1080,"height":720,
"url":"https://video.twimg.com/amplify_video/2096705266976956416/vid/avc1/1080x720/okN8tSxGjT3RqceU.mp4?tag=14",
"formats":[{"url":"https://video.twimg.com/amplify_video/2096705266976956416/pl/qBr3-4yPRqZ03LMQ.m3u8?tag=14","container":"m3u8"},
{"url":"https://video.twimg.com/amplify_video/2096705266976956416/vid/avc1/404x270/YeI-p9bPqpHon4c9.mp4?tag=14","bitrate":288000,"container":"mp4","codec":"h264"},
{"url":"https://video.twimg.com/amplify_video/2096705266976956416/vid/avc1/540x360/27co2cwXftLP9dem.mp4?tag=14","bitrate":832000,"container":"mp4","codec":"h264"},
{"url":"https://video.twimg.com/amplify_video/2096705266976956416/vid/avc1/1080x720/okN8tSxGjT3RqceU.mp4?tag=14","bitrate":2176000,"container":"mp4","codec":"h264"}]}]}}}
'@
        $script:vxJson = @'
{"date":"Wed Sep 16 22:39:17 +0000 2026","date_epoch":1789598357,"hasMedia":true,"possibly_sensitive":true,"text":"look at this https://t.co/GJeUks91pE","tweetID":"2100353858320859279","user_name":"fancy name","user_screen_name":"mlmgay86",
"media_extended":[{"duration_millis":164566,"id_str":"2096705266976956416","size":{"height":720,"width":1080},"type":"video","url":"https://video.twimg.com/amplify_video/2096705266976956416/vid/avc1/1080x720/okN8tSxGjT3RqceU.mp4"}]}
'@
    }
    It "parses under Windows PowerShell 5.1 with no errors" {
        $script:dvParseErrors | Should -BeNullOrEmpty
        $probe = "`$t=`$null;`$e=`$null;[void][System.Management.Automation.Language.Parser]::ParseFile('$($script:dvScript)',[ref]`$t,[ref]`$e);if(`$e){`$e|ForEach-Object{`$_.ToString()};exit 1}"
        $out = & powershell.exe -NoProfile -NonInteractive -Command $probe 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 0 -Because $out
    }
    It "never compresses a download, only on purpose" {
        # Compression is opt-in (-CompressFile / -CompressFolder), so no site function may call it.
        foreach ($site in 'Invoke-Twitch', 'Invoke-YouTube', 'Invoke-Instagram', 'Invoke-X', 'Invoke-TikTok') {
            $fn = $script:dvAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $site }, $true) | Select-Object -First 1
            $fn | Should -Not -BeNullOrEmpty -Because "$site must exist"
            $calls = @($fn.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Compress-Video' }, $true))
            $calls.Count | Should -Be 0 -Because "$site must keep the file as downloaded"
        }
    }
    It "Twitch temp cleanup never deletes another run's live parts" {
        # It did once, 2026-10-14.
        $fn = $script:dvAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-Twitch' }, $true) | Select-Object -First 1
        $fn.Extent.Text | Should -Match '& \$clearTemp -Only \$tempOurs'
        $fn.Extent.Text | Should -Match "Where-Object \{ -not \(& \`$isLive \`$_\) \}"
    }
    It "routes every supported link shape to its site" {
        Get-Command Resolve-VideoLink -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        $cases = @(
            @{ Url = 'https://www.twitch.tv/videos/2367654321';                          Site = 'twitch';    Id = '2367654321' },
            @{ Url = 'https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=10s';                Site = 'youtube';   Id = 'dQw4w9WgXcQ' },
            @{ Url = 'https://youtu.be/dQw4w9WgXcQ';                                      Site = 'youtube';   Id = 'dQw4w9WgXcQ' },
            @{ Url = 'https://www.instagram.com/reel/DAbCdEfGhIj/?igsh=abc';             Site = 'instagram'; Id = 'DAbCdEfGhIj'; Kind = 'reel' },
            @{ Url = 'https://www.instagram.com/p/DAbCdEfGhIj/';                         Site = 'instagram'; Id = 'DAbCdEfGhIj'; Kind = 'p' },
            @{ Url = 'https://x.com/mlmgay86/status/2100353858320859279';                Site = 'x';         Id = '2100353858320859279' },
            @{ Url = 'https://x.com/mlmgay86/status/2100353858320859279?s=20&t=abc';     Site = 'x';         Id = '2100353858320859279' },
            @{ Url = 'https://twitter.com/mlmgay86/status/2100353858320859279';          Site = 'x';         Id = '2100353858320859279' },
            @{ Url = 'https://mobile.twitter.com/mlmgay86/status/2100353858320859279';   Site = 'x';         Id = '2100353858320859279' },
            @{ Url = 'https://x.com/i/status/2100353858320859279';                       Site = 'x';         Id = '2100353858320859279' },
            @{ Url = 'https://x.com/i/web/status/2100353858320859279';                   Site = 'x';         Id = '2100353858320859279' },
            @{ Url = 'https://fxtwitter.com/mlmgay86/status/2100353858320859279';        Site = 'x';         Id = '2100353858320859279' },
            @{ Url = 'https://vxtwitter.com/mlmgay86/status/2100353858320859279';        Site = 'x';         Id = '2100353858320859279' },
            @{ Url = 'https://www.tiktok.com/@scout2015/video/6718335390845095173?is_from_webapp=1'; Site = 'tiktok'; Id = '6718335390845095173'; Kind = 'video' },
            @{ Url = 'https://www.tiktok.com/@scout2015.fan_/video/6718335390845095173'; Site = 'tiktok';    Id = '6718335390845095173'; Kind = 'video' },
            @{ Url = 'https://m.tiktok.com/v/6718335390845095173.html';                  Site = 'tiktok';    Id = '6718335390845095173'; Kind = 'video' },
            @{ Url = 'https://www.tiktok.com/embed/v2/6718335390845095173';              Site = 'tiktok';    Id = '6718335390845095173'; Kind = 'video' },
            @{ Url = 'https://www.tiktok.com/@scout2015/photo/7412345678901234567';      Site = 'tiktok';    Id = '7412345678901234567'; Kind = 'photo' },
            @{ Url = 'https://vm.tiktok.com/ZMreR5Uuv/';                                 Site = 'tiktok';    Id = 'ZMreR5Uuv';           Kind = 'short' },
            @{ Url = 'https://vt.tiktok.com/ZSabc123/';                                  Site = 'tiktok';    Id = 'ZSabc123';            Kind = 'short' },
            @{ Url = 'https://www.tiktok.com/t/ZTabc123/';                               Site = 'tiktok';    Id = 'ZTabc123';            Kind = 'short' }
        )
        foreach ($c in $cases) {
            $link = Resolve-VideoLink $c.Url
            $link | Should -Not -BeNullOrEmpty -Because $c.Url
            $link.Site | Should -Be $c.Site -Because $c.Url
            $link.Id   | Should -Be $c.Id   -Because $c.Url
            if ($c.Kind) { $link.Kind | Should -Be $c.Kind -Because $c.Url }
        }
        foreach ($bad in 'https://www.netflix.com/title/status/12345', 'https://x.com/mlmgay86', 'https://x.com/home', 'https://www.tiktok.com/@scout2015', 'https://www.tiktok.com/foryou', 'C:\Videos\clip [1080p60].mp4', '') {
            Resolve-VideoLink $bad | Should -BeNullOrEmpty -Because $bad
        }
    }
    It "reads a tweet from fxtwitter and from vxtwitter into the same shape" {
        Get-Command ConvertFrom-TweetApi -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        $fx = ConvertFrom-TweetApi $script:fxJson 'fxtwitter'
        $fx.Author | Should -Be 'mlmgay86'
        $fx.Date   | Should -Be '2026-09-16'
        $fx.Text   | Should -Be ''
        @($fx.Videos).Count | Should -Be 1
        [Math]::Floor($fx.Videos[0].Seconds) | Should -Be 164
        # Only the mp4 formats, with the resolution read from the URL; the m3u8 is left out.
        @($fx.Videos[0].Formats).Count | Should -Be 3
        @($fx.Videos[0].Formats | ForEach-Object { $_.Height }) | Should -Be @(270, 360, 720)
        ($fx.Videos[0].Formats | Where-Object { $_.Height -eq 720 }).Bitrate | Should -Be 2176000

        $vx = ConvertFrom-TweetApi $script:vxJson 'vxtwitter'
        $vx.Author | Should -Be 'mlmgay86'
        $vx.Date   | Should -Be '2026-09-16'
        $vx.Text   | Should -Be 'look at this'      # the t.co media link is not part of the caption
        @($vx.Videos).Count | Should -Be 1
        [Math]::Floor($vx.Videos[0].Seconds) | Should -Be 164
        @($vx.Videos[0].Formats).Count | Should -Be 1
        $vx.Videos[0].Formats[0].Height | Should -Be 720
        $vx.Videos[0].Formats[0].Url | Should -Match '1080x720'

        # A tweet the service could not see (fxtwitter answers code 404 with tweet null on some
        # edge nodes for sensitive posts) and a tweet without media both come back as nothing usable.
        (ConvertFrom-TweetApi '{"code":404,"message":"NOT_FOUND","tweet":null}' 'fxtwitter') | Should -BeNullOrEmpty
        $noMedia = ConvertFrom-TweetApi '{"code":200,"message":"OK","tweet":{"id":"1","text":"hi","created_timestamp":1789598357,"author":{"screen_name":"a"},"media":null}}' 'fxtwitter'
        $noMedia | Should -Not -BeNullOrEmpty
        @($noMedia.Videos).Count | Should -Be 0
        (ConvertFrom-TweetApi '<!DOCTYPE html><html></html>' 'fxtwitter') | Should -BeNullOrEmpty
    }
    It "picks the highest resolution within -MaxHeight, or the smallest when nothing fits" {
        Get-Command Select-TweetFormat -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        $video = (ConvertFrom-TweetApi $script:fxJson 'fxtwitter').Videos[0]
        (Select-TweetFormat $video 0).Height   | Should -Be 720
        (Select-TweetFormat $video 720).Height | Should -Be 720
        (Select-TweetFormat $video 480).Height | Should -Be 360
        (Select-TweetFormat $video 100).Height | Should -Be 270
        # One fitting format must come back as itself, not as "nothing fits" - see the .Count guard below.
        $one = [pscustomobject]@{ Formats = @([pscustomobject]@{ Url = 'u'; Width = 640; Height = 360; Bitrate = 1 }) }
        (Select-TweetFormat $one 480).Height | Should -Be 360
        (Select-TweetFormat $one 0).Height   | Should -Be 360
    }
    It "never assigns an array-wrapping if-expression to a variable (5.1 unrolls it)" {
        # `$x = if ($c) { @(...) } else { @(...) }` sends the branch through the pipeline, so a
        # one-element array arrives as the bare object and `$x.Count` is empty in Windows
        # PowerShell 5.1. The first live X run built zero downloads from a single-video post
        # exactly this way. Same trap as the update-all `@()` rule; this pins it for this file.
        $hits = $script:dvAst.FindAll({ param($n)
            $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and
            $n.Right.Extent.Text -match '^\s*if\b' -and $n.Right.Extent.Text -match '@\(' }, $true)
        @($hits | ForEach-Object { "line $($_.Extent.StartLineNumber): $($_.Extent.Text)" }) | Should -BeNullOrEmpty
    }
    It "folder mode offers the videos directly inside a folder, largest first, and nothing else" {
        Get-Command Get-CompressCandidates -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        $dir = Join-Path $env:TEMP ('pcsetup-compress-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Force -Path (Join-Path $dir 'sub') | Out-Null
        try {
            [IO.File]::WriteAllBytes((Join-Path $dir 'small.mp4'), (New-Object byte[] 10))
            [IO.File]::WriteAllBytes((Join-Path $dir 'Big Clip [id].MOV'), (New-Object byte[] 300))
            [IO.File]::WriteAllBytes((Join-Path $dir 'medium.webm'), (New-Object byte[] 100))
            [IO.File]::WriteAllBytes((Join-Path $dir 'notes.txt'), (New-Object byte[] 500))
            [IO.File]::WriteAllBytes((Join-Path $dir 'half.mp4.av1-tmp'), (New-Object byte[] 900))
            [IO.File]::WriteAllBytes((Join-Path $dir 'gone.mp4.h264-old'), (New-Object byte[] 900))
            [IO.File]::WriteAllBytes((Join-Path $dir 'sub\nested.mp4'), (New-Object byte[] 999))
            $found = @(Get-CompressCandidates $dir)
            @($found | ForEach-Object { $_.Name }) | Should -Be @('Big Clip [id].MOV', 'medium.webm', 'small.mp4')
        } finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
        # The encode is an mp4 container, so only an .mp4 source keeps its name.
        Get-Av1TargetPath 'Z:\v\clip [id].mp4' | Should -Be 'Z:\v\clip [id].mp4'
        Get-Av1TargetPath 'Z:\v\clip.MOV'     | Should -Be 'Z:\v\clip.mp4'
        Get-Av1TargetPath 'Z:\v\clip.webm'    | Should -Be 'Z:\v\clip.mp4'
    }
    It "spreads the quality samples over the file, and verifies on different windows than it searched" {
        Get-Command Get-SampleWindows -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        # A clip no longer than two minimum windows is measured whole, for the search and the check alike.
        $short = @(Get-SampleWindows -Seconds 9)
        $short.Count | Should -Be 1
        $short[0].Start | Should -Be 0
        $short[0].Length | Should -Be 9
        @(Get-SampleWindows -Seconds 25 -Verify)[0].Start | Should -Be 0
        @(Get-SampleWindows -Seconds 25 -Verify)[0].Length | Should -Be 25
        # A 10-minute file: several windows, each inside the file, in order, none overlapping.
        $w = @(Get-SampleWindows -Seconds 600 -SampleSeconds 15)
        $w.Count | Should -BeGreaterThan 2
        $w.Count | Should -BeLessOrEqual 6
        foreach ($x in $w) { $x.Length | Should -Be 15; $x.Start | Should -BeGreaterOrEqual 0; ($x.Start + $x.Length) | Should -BeLessOrEqual 600 }
        for ($i = 1; $i -lt $w.Count; $i++) { $w[$i].Start | Should -BeGreaterThan ($w[$i-1].Start + 15) }
        # The check scores a file of up to 30 minutes whole (no seek to mis-pair frames on a clip
        # with jittery timestamps - one scored 37.9 on seeked windows and 96 whole)...
        $v = @(Get-SampleWindows -Seconds 600 -SampleSeconds 15 -Verify)
        $v.Count | Should -Be 1
        $v[0].Start | Should -Be 0
        $v[0].Length | Should -Be 600
        # ...and a longer VOD on windows that sit between the search windows, never on top of them.
        $w = @(Get-SampleWindows -Seconds 7200 -SampleSeconds 15)
        $v = @(Get-SampleWindows -Seconds 7200 -SampleSeconds 15 -Verify)
        $v.Count | Should -Be $w.Count
        for ($i = 0; $i -lt $w.Count; $i++) {
            $v[$i].Start | Should -BeGreaterThan ($w[$i].Start + 15)
            ($v[$i].Start + 15) | Should -BeLessOrEqual 7200
        }
        # A long VOD gets one window per 10 minutes, capped at 20 (the search is still ~1-2 % of the
        # encode, and six windows on 6 h were too few to trust); every file gets six at least while
        # they fit, shortened rather than fewer, because two windows on a 2.5-minute test clip
        # averaged 95.9 where the whole file scored 93.0.
        @(Get-SampleWindows -Seconds 22800).Count | Should -Be 20
        @(Get-SampleWindows -Seconds 7200).Count | Should -Be 12
        $c = @(Get-SampleWindows -Seconds 150)
        $c.Count | Should -Be 6
        $c[0].Length | Should -Be 5
        @(Get-SampleWindows -Seconds 61).Count | Should -Be 2
        # One probe never encodes more than a fifth of the file: the old rule sampled half of a
        # short clip on every probe, so the search cost several times the encode itself.
        foreach ($len in 61, 150, 180, 300, 600, 1800, 7200, 22800) {
            $sum = (@(Get-SampleWindows -Seconds $len) | Measure-Object Length -Sum).Sum
            $sum | Should -BeLessOrEqual ($len * 0.2 + 0.5) -Because "a $len s file must not be sampled beyond 20 %"
        }
    }
    It "starts each check window on the same frame index in both files, not the same second" {
        Get-Command Get-MatchedStart -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        # The 5h45 VOD of 2026-10-12: same frames, but every encoded frame 1/60 s later than its
        # source. Seeking both to the same second compared each frame with its neighbour.
        $ref = [double[]](0..999 | ForEach-Object { $_ / 60 })
        $enc = [double[]](0..999 | ForEach-Object { ($_ + 1) / 60 })
        $m = Get-MatchedStart $ref $enc 10.0 60
        # Each start sits half a frame before frame 600 of its own file, so the seek lands on it.
        $m.Reference | Should -BeGreaterThan ($ref[599]); $m.Reference | Should -BeLessThan ($ref[600])
        $m.Distorted | Should -BeGreaterThan ($enc[599]); $m.Distorted | Should -BeLessThan ($enc[600])
        $m.Matched | Should -BeTrue
        # Different frame counts: fall back to the same second on both sides.
        $f = Get-MatchedStart $ref ([double[]]$enc[0..900]) 10.0 60
        $f.Matched | Should -BeFalse; $f.Reference | Should -Be 10.0; $f.Distorted | Should -Be 10.0
        # And the check on the finished file really uses it.
        $cv = $script:dvAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Compress-Video' }, $true) | Select-Object -First 1
        $cv.Extent.Text | Should -Match 'Get-MatchedStart \$refTimes \$encTimes'
        $cv.Extent.Text | Should -Match 'Measure-Vmaf \$Ffmpeg \$Path \$m\.Reference \$temp \$m\.Distorted'
    }
    It "finds the highest crf that still meets the VMAF target, with few measurements, and gives up when nothing fits" {
        Get-Command Find-QualityCrf -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        # A fake encoder: VMAF falls 0.5 per crf from 99 at crf 20; size halves every 10 crf from 100% at crf 20.
        $script:probed = @()
        $measure = { param([int]$crf) $script:probed += $crf; [pscustomobject]@{ Vmaf = 99 - 0.5 * ($crf - 20); Ratio = [Math]::Pow(0.5, ($crf - 20) / 10.0) } }
        $r = Find-QualityCrf -Measure $measure -TargetVmaf 95 -StartCrf 35 -MinCrf 20 -MaxCrf 55
        $r.Crf | Should -Be 28          # 99 - 0.5*8 = 95.0 passes, crf 29 = 94.5 fails
        $r.Vmaf | Should -Be 95
        $script:probed.Count | Should -BeLessOrEqual 4 -Because "aiming each probe where the line crosses the target needs three or four sample encodes; bisection took six"
        # Start above the answer or below it - the same crf comes out, just as fast.
        foreach ($start in 22, 50) {
            $script:probed = @()
            (Find-QualityCrf -Measure $measure -TargetVmaf 95 -StartCrf $start -MinCrf 20 -MaxCrf 55).Crf | Should -Be 28
            $script:probed.Count | Should -BeLessOrEqual 4
        }
        # A curve that is not a straight line (steeper at high crf, as real encodes are) still
        # ends on the exact highest passing crf, never one below or above it.
        $curved = { param([int]$crf) $script:probed += $crf; [pscustomobject]@{ Vmaf = 99 - 0.02 * [Math]::Pow($crf - 15, 2); Ratio = 0.5 } }
        foreach ($t in 97, 95, 93, 90) {
            $script:probed = @()
            $expect = 20; while (99 - 0.02 * [Math]::Pow($expect + 1 - 15, 2) -ge $t) { $expect++ }
            (Find-QualityCrf -Measure $curved -TargetVmaf $t -StartCrf 35 -MinCrf 20 -MaxCrf 55).Crf | Should -Be $expect
            $script:probed.Count | Should -BeLessOrEqual 6
        }
        # Noise: a lower crf that scores worse than a higher one must not end in a crf that failed.
        $noisy = { param([int]$crf) [pscustomobject]@{ Vmaf = $(if ($crf -eq 27) { 94 } else { 99 - 0.5 * ($crf - 20) }); Ratio = 0.5 } }
        $n = Find-QualityCrf -Measure $noisy -TargetVmaf 95 -StartCrf 35 -MinCrf 20 -MaxCrf 55
        $n.Vmaf | Should -BeGreaterOrEqual 95
        # Everything passes: the top of the range is the answer.
        (Find-QualityCrf -Measure $measure -TargetVmaf 80 -StartCrf 35 -MinCrf 20 -MaxCrf 55).Crf | Should -Be 55
        # Nothing reaches the target, even at the floor: no crf, and the reason names the best it saw.
        $none = Find-QualityCrf -Measure $measure -TargetVmaf 99.5 -StartCrf 35 -MinCrf 20 -MaxCrf 55
        $none.Crf | Should -BeNullOrEmpty
        $none.Reason | Should -Match 'crf 20'
        $none.Reason | Should -Match '99'
        # A source already leaner than the encoder can match: a failing crf whose encode is already
        # as big as the source means every lower crf is bigger still, so the search stops there.
        $script:probed = @()
        $lean = { param([int]$crf) $script:probed += $crf; [pscustomobject]@{ Vmaf = 90 - 0.5 * ($crf - 35); Ratio = 1.4 * [Math]::Pow(0.5, ($crf - 35) / 10.0) } }
        $stop = Find-QualityCrf -Measure $lean -TargetVmaf 95 -StartCrf 35 -MinCrf 20 -MaxCrf 55 -MaxRatio 0.97
        $stop.Crf | Should -BeNullOrEmpty
        $stop.Reason | Should -Match 'not smaller|bigger|larger'
        $script:probed.Count | Should -Be 1 -Because "crf 35 already fails the target at 140% of the source; going lower cannot help"
    }
    It "predicts the encoded size from the sample ratio with the copied audio left out of the scaling" {
        Get-Command Get-PredictedBytes -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        # 100,000,000-byte file, 60 s, 1 Mbit/s audio = 7,500,000 bytes of audio; the other
        # 92,500,000 of video halve: 46,250,000 + 7,500,000.
        Get-PredictedBytes -SourceBytes 100000000 -Seconds 60 -AudioBitsPerSecond 1000000 -VideoRatio 0.5 | Should -Be ([long]53750000)
        # No audio: the whole file scales.
        Get-PredictedBytes -SourceBytes 100000000 -Seconds 60 -AudioBitsPerSecond 0 -VideoRatio 0.5 | Should -Be ([long]50000000)
    }
    It "compresses with SVT-AV1 preset 5 by default, NVENC only on -Gpu, and never swaps in an encode that failed the quality check" {
        $text = Get-Content $script:dvScript -Raw
        $text | Should -Match '\[switch\]\$Gpu'
        $text | Should -Not -Match '\[switch\]\$Cpu'
        $text | Should -Match "Av1SvtPreset = '5'"
        $text | Should -Match 'MinVmaf'
        $fn = $script:dvAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Compress-Video' }, $true) | Select-Object -First 1
        $fn | Should -Not -BeNullOrEmpty
        $fn.Extent.Text | Should -Match 'Find-QualityCrf'
        $fn.Extent.Text | Should -Match 'Measure-Vmaf'
        # The VMAF check on the finished encode must come before the swap, and a miss gets one retry lower.
        $fn.Extent.Text.IndexOf('Measure-Vmaf') | Should -BeLessThan $fn.Extent.Text.IndexOf('.h264-old')
        $fn.Extent.Text | Should -Match '\$attempt -le 2'
        $fn.Extent.Text | Should -Match 'Encoding it again at crf'
        # libvmaf pairs its inputs by timestamp; a variable-frame-rate clip scored 73.5 that way and
        # 93.0 paired by order (settb + setpts=N on both sides). Both sides, or the sync is back.
        $vm = $script:dvAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Measure-Vmaf' }, $true) | Select-Object -First 1
        $vm | Should -Not -BeNullOrEmpty
        ([regex]::Matches($vm.Extent.Text, 'settb=AVTB,setpts=N/')).Count | Should -Be 2
        $vm.Extent.Text | Should -Not -Match 'log_path=[A-Za-z]:'
        # Every frame is scored: n_subsample inflated the same encode's score by 0.2-0.4 (2026-10-12).
        $vm.Extent.Text | Should -Not -Match 'n_subsample='
    }
    It "stamps its verdict into the file's own comment tag and reads it back, so a re-run needs no cache" {
        Get-Command New-PcSetupStamp -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        $av1 = New-PcSetupStamp -Kind av1 -Crf 40 -Vmaf 96.12 -Target 95 -Encoder 'SVT-AV1 preset 4' -Date '2026-09-23'
        $av1 | Should -Be 'PCSetup: AV1 crf 40, VMAF 96.1 at target 95, SVT-AV1 preset 4, 2026-09-23'
        $kept = New-PcSetupStamp -Kind kept -Target 95 -Reason 'crf 29 = 116% at 93.7' -Date '2026-09-23'
        $kept | Should -Be 'PCSetup: kept, cannot get smaller at VMAF 95 (crf 29 = 116% at 93.7), 2026-09-23'
        # The site's own comment survives in front of the stamp; a second stamp replaces the first.
        Join-PcSetupComment -Existing 'from the site' -Stamp $av1 | Should -Be "from the site | $av1"
        Join-PcSetupComment -Existing '' -Stamp $av1 | Should -Be $av1
        Join-PcSetupComment -Existing "from the site | $kept" -Stamp $av1 | Should -Be "from the site | $av1"
        # Reading back.
        $r = ConvertFrom-PcSetupStamp "from the site | $av1"
        $r.Kind | Should -Be 'av1'; $r.Crf | Should -Be 40; $r.Vmaf | Should -Be 96.1; $r.Target | Should -Be 95; $r.Date | Should -Be '2026-09-23'
        $r = ConvertFrom-PcSetupStamp $kept
        $r.Kind | Should -Be 'kept'; $r.Target | Should -Be 95; $r.Date | Should -Be '2026-09-23'
        ConvertFrom-PcSetupStamp 'from the site' | Should -BeNullOrEmpty
        ConvertFrom-PcSetupStamp '' | Should -BeNullOrEmpty
        # Compress-Video consults the stamp before any probe, honours -Recheck, and writes both kinds.
        $fn = $script:dvAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Compress-Video' }, $true) | Select-Object -First 1
        $fn.Extent.Text.IndexOf('ConvertFrom-PcSetupStamp') | Should -BeLessThan $fn.Extent.Text.IndexOf('Find-QualityCrf')
        $fn.Extent.Text | Should -Match '\$Recheck'
        $fn.Extent.Text | Should -Match "New-PcSetupStamp -Kind av1"
        $fn.Extent.Text | Should -Match 'Set-VideoStamp'
        $text = Get-Content $script:dvScript -Raw
        $text | Should -Match '\[switch\]\$Recheck'
        # The kept stamp is a stream copy, never a re-encode, and the file is verified before the swap.
        $ks = $script:dvAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Set-VideoStamp' }, $true) | Select-Object -First 1
        $ks | Should -Not -BeNullOrEmpty
        $ks.Extent.Text | Should -Match "'-c', 'copy'"
        $ks.Extent.Text | Should -Not -Match 'libsvtav1|av1_nvenc'
        $ks.Extent.Text.IndexOf('Get-VideoSpec') | Should -BeLessThan $ks.Extent.Text.IndexOf('Move-Item')
    }
    It "ships a 'Compress all videos here' launcher that works from whatever folder it is copied into" {
        $here = Join-Path $PSScriptRoot '..\optional\compress-here.bat'
        Test-Path $here | Should -BeTrue
        $bat = Get-Content $here -Raw
        $bat | Should -Match 'net session >nul 2>&1'
        $bat | Should -Match '%~dp0'                       # the folder it sits in - a .lnk cannot know that
        $bat | Should -Match '__PCSETUP_OPTIONAL__'        # filled in by Ensure-Shortcuts for the copies
        $bat | Should -Match 'compress-folder\.bat'
        $bat | Should -Not -Match "`n[^`r]*`n"              # CRLF, or goto/labels stop working
        # Run a copy from a folder with spaces and brackets, against a fake compress-folder.bat that
        # records the argument it was given: it must be that folder, without a trailing backslash.
        $root = Join-Path $env:TEMP ('pcsetup-here-' + [guid]::NewGuid().ToString('N'))
        $tool = Join-Path $root 'tool'; $target = Join-Path $root 'My Clips [2026]'
        New-Item -ItemType Directory -Force -Path $tool, $target | Out-Null
        try {
            [IO.File]::WriteAllText((Join-Path $tool 'compress-folder.bat'), ('@echo off' + "`r`n" + '>"%~dp0got.txt" echo %~1' + "`r`n"), [Text.Encoding]::ASCII)
            [IO.File]::WriteAllText((Join-Path $target 'Compress all videos here.bat'), $bat.Replace('__PCSETUP_OPTIONAL__', $tool), [Text.Encoding]::ASCII)
            $env:PCSETUP_GENERATE_ONLY = '1'
            & cmd.exe /c "`"$(Join-Path $target 'Compress all videos here.bat')`"" | Out-Null
            $got = Join-Path $tool 'got.txt'
            Test-Path $got | Should -BeTrue -Because 'the launcher must call compress-folder.bat'
            (Get-Content $got -Raw).Trim() | Should -Be $target
        } finally {
            Remove-Item Env:PCSETUP_GENERATE_ONLY -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
        }
        # Ensure-Shortcuts drops the filled-in copy into Videos and Downloads, next to an icon'd
        # shortcut pinned to that folder (the only way a .lnk can get the icon AND the right folder).
        $es = $script:dvAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Ensure-Shortcuts' }, $true) | Select-Object -First 1
        $es.Extent.Text | Should -Match 'compress-here\.bat'
        $es.Extent.Text | Should -Match 'Compress all videos here \(copy into any folder\)\.bat'
        $es.Extent.Text | Should -Match '__PCSETUP_OPTIONAL__'
        $es.Extent.Text | Should -Match 'Get-DownloadsFolder'
        $es.Extent.Text | Should -Match 'Compress all videos here\.lnk'
        $es.Extent.Text | Should -Match 'compress-video\.ico'
        $es.Extent.Text | Should -Match '\$s\.WorkingDirectory = \$dir'
        # Both icons ship with the repo as NATIVE multi-size .ico files: every entry below 256 px is
        # a plain 32-bit DIB (Explorer often ignores PNG entries there and downscales the 256 one,
        # which looked "scaled up"), only 256 is PNG, and the sizes Explorer asks for at 100/125/150 %
        # (16, 20, 24, 32, 36, 40, 48, 60, 72, 96, 120, 144, 256) are all present.
        foreach ($name in 'compress-video', 'download-video') {
            $ico = Join-Path $PSScriptRoot "..\optional\$name.ico"
            Test-Path $ico | Should -BeTrue -Because "$name.ico must ship"
            $bytes = [IO.File]::ReadAllBytes($ico)
            [BitConverter]::ToUInt16($bytes, 2) | Should -Be 1        # icon resource
            $count = [BitConverter]::ToUInt16($bytes, 4)
            $sizes = @{}
            for ($i = 0; $i -lt $count; $i++) {
                $e = 6 + 16 * $i
                $w = $bytes[$e]; if ($w -eq 0) { $w = 256 }
                $len = [BitConverter]::ToUInt32($bytes, $e + 8)
                $off = [BitConverter]::ToUInt32($bytes, $e + 12)
                ($off + $len) | Should -BeLessOrEqual $bytes.Length -Because "$name.ico: the $w px entry must lie inside the file (the first writer unrolled the byte arrays and wrote 70 KB files pointing past their end)"
                $isPng = ($bytes[$off] -eq 0x89 -and $bytes[$off + 1] -eq 0x50)
                $sizes[[int]$w] = $isPng
                if ($w -lt 256) {
                    $isPng | Should -BeFalse -Because "$name.ico: the $w px entry must be a DIB, not PNG"
                    [BitConverter]::ToInt32($bytes, $off) | Should -Be 40 -Because "$name.ico: a DIB entry starts with a 40-byte BITMAPINFOHEADER"
                    $len | Should -Be (40 + $w * $w * 4 + [int]([Math]::Ceiling($w / 32.0) * 4) * $w) -Because "$name.ico: 32-bit pixels plus the 1-bit AND mask, $w px"
                } else { $isPng | Should -BeTrue -Because "$name.ico: the 256 px entry is the PNG one" }
            }
            foreach ($need in 16, 20, 24, 32, 36, 40, 48, 60, 72, 96, 120, 144, 256) { $sizes.ContainsKey($need) | Should -BeTrue -Because "$name.ico needs a native $need px entry" }
        }
        Test-Path (Join-Path $PSScriptRoot '..\sources\make-compress-video-icon.ps1') | Should -BeTrue
        Test-Path (Join-Path $PSScriptRoot '..\sources\icon-writer.ps1') | Should -BeTrue
    }
    It "switches QuickEdit off in every visible window before any progress is drawn" {
        # A click in the viewer used to freeze it in a text selection ("Select 27% Encoding ...")
        # while the worker finished unseen. The function is the one from sources\status-line.ps1.
        $fn = $script:dvAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Disable-ConsoleQuickEdit' }, $true) | Select-Object -First 1
        $fn | Should -Not -BeNullOrEmpty
        $fn.Extent.Text | Should -Match 'SetConsoleMode'
        $fn.Extent.Text | Should -Match '0x40'
        $text = Get-Content $script:dvScript -Raw
        $text | Should -Match '\} else \{\s*\$null = Disable-ConsoleQuickEdit'
    }
    It "dispatches through Resolve-VideoLink and names X in the unsupported-link help" {
        $text = Get-Content $script:dvScript -Raw
        $text | Should -Match 'Resolve-VideoLink \$Url'
        $text | Should -Match 'https://x\.com/'
    }
}

Describe "repair-discord" {
    BeforeAll {
        $script:bat = Get-Content (Join-Path $PSScriptRoot "..\optional\repair-discord.bat") -Raw
        # In sources\ since 2026-11-30: shared by the optional launcher and 2-setup-windows.bat.
        $script:ps1 = Get-Content (Join-Path $PSScriptRoot "..\sources\repair-discord.ps1") -Raw
        $script:ps1Path = Join-Path $PSScriptRoot "..\sources\repair-discord.ps1"
        $script:ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    }

    It "launcher elevates, clears PSModulePath and forwards its arguments" {
        # Token check, not `net session`; and arguments forwarded to the elevated copy only when present
        # (Start-Process rejects -ArgumentList ''). Verified 2026-11-30: a -Reinstall from an elevated
        # console showed 0 UAC prompts and left Discord running unelevated.
        $bat | Should -Match 'IsInRole\(\[Security\.Principal\.WindowsBuiltInRole\]::Administrator\)'
        (($bat -split "`r?`n" | Where-Object { $_ -notmatch '^\s*::' }) -join "`n") | Should -Not -Match 'net session'
        $bat | Should -Match 'if "%~1"==""'
        $bat | Should -Match 'set "PSModulePath="'
        $bat | Should -Match '%~dp0\.\.\\sources\\repair-discord\.ps1" %\*'
    }

    It "reinstalls with the x64 installer in normal mode, launched unelevated, never with -s" {
        # -s is exactly what leaves installer.db unregistered (the InconsistentInstallerState crash).
        $ps1 | Should -Match "arch = if \(\`$env:PROCESSOR_ARCHITECTURE -eq 'ARM64'\) \{ 'arm64' \} else \{ 'x64' \}"
        $ps1 | Should -Match 'installers/latest\?channel=\$Channel&platform=win&arch=\$arch'
        $ps1 | Should -Match 'Start-Unelevated -Path \$installer'
        $ps1 | Should -Not -Match "ArgumentList\s+'-s'"
        $ps1 | Should -Match 'explorer\.exe'
        $ps1 | Should -Match 'Get-AuthenticodeSignature'
    }

    It "writes settings.json without a BOM (Node's JSON.parse rejects U+FEFF)" {
        $ps1 | Should -Match 'UTF8Encoding \$false'
        $ps1 | Should -Not -Match 'Set-Content[^\n]*settings'
    }

    It "only counts a before-quit from the current session, not the installer's own hook run" {
        # The normal-mode installer runs Discord once with --squirrel-install (which logs a
        # before-quit) right before the real launch; the first version of the watch counted that
        # and reported a healthy reinstall as "quit within 30 s".
        $ps1 | Should -Match 'Discord starting'
        $ps1 | Should -Not -Match 'datetime\]::Parse'
    }

    It "removes the stale pinned-manifest keys, keeps a valid pin, and leaves a healthy install alone" -Skip:(-not $IsAdmin) {
        # Fake profile: registered install (Update.exe, app-1.0.0\Discord.exe, a 100 KB installer.db)
        # and a settings.json carrying the keys Discord's x64 migration leaves behind. -NoLaunch, so
        # nothing is started; the real Discord is untouched because APPDATA/LOCALAPPDATA are redirected.
        $root = Join-Path $env:TEMP ("repair-discord-test-" + [guid]::NewGuid().ToString('N'))
        $local = Join-Path $root 'Local'; $roaming = Join-Path $root 'Roaming'
        $install = Join-Path $local 'Discord'; $userData = Join-Path $roaming 'discord'
        New-Item -ItemType Directory -Path (Join-Path $install 'app-1.0.0'), $userData -Force | Out-Null
        New-Item -ItemType File -Path (Join-Path $install 'Update.exe'), (Join-Path $install 'app-1.0.0\Discord.exe') -Force | Out-Null
        [IO.File]::WriteAllBytes((Join-Path $install 'installer.db'), (New-Object byte[] 102400))
        $settings = Join-Path $userData 'settings.json'
        [IO.File]::WriteAllText($settings, '{"SKIP_HOST_UPDATE":true,"USE_PINNED_UPDATE_MANIFEST":true,"BACKGROUND_COLOR":"#121214","IS_MAXIMIZED":true}', (New-Object Text.UTF8Encoding $false))

        $savedAppData = $env:APPDATA; $savedLocal = $env:LOCALAPPDATA
        try {
            $env:APPDATA = $roaming; $env:LOCALAPPDATA = $local

            $out = & $ps51 -NoProfile -ExecutionPolicy Bypass -File $ps1Path -NoLaunch 2>&1 | Out-String
            $LASTEXITCODE | Should -Be 0 -Because $out
            $out | Should -Match 'pinned_update\.json is missing'
            $out | Should -Match 'keys removed'
            $after = Get-Content $settings -Raw | ConvertFrom-Json
            $after.PSObject.Properties.Name | Should -Not -Contain 'USE_PINNED_UPDATE_MANIFEST'
            $after.PSObject.Properties.Name | Should -Not -Contain 'SKIP_HOST_UPDATE'
            $after.BACKGROUND_COLOR | Should -Be '#121214'
            $after.IS_MAXIMIZED | Should -BeTrue
            [IO.File]::ReadAllBytes($settings)[0] | Should -Be 0x7B -Because 'the rewritten file must start with { and not a BOM'
            (Get-ChildItem $userData -Filter 'settings.json.bak-*').Count | Should -Be 1

            # Second run: nothing left to do, nothing downloaded.
            $out = & $ps51 -NoProfile -ExecutionPolicy Bypass -File $ps1Path -NoLaunch 2>&1 | Out-String
            $LASTEXITCODE | Should -Be 0 -Because $out
            $out | Should -Match 'Nothing needed repairing'
            (Get-ChildItem $userData -Filter 'settings.json.bak-*').Count | Should -Be 1

            # What script 2 runs every time: a healthy install is checked but NOT opened.
            $out = & $ps51 -NoProfile -ExecutionPolicy Bypass -File $ps1Path -SkipLaunchWhenHealthy 2>&1 | Out-String
            $LASTEXITCODE | Should -Be 0 -Because $out
            $out | Should -Match 'Discord is not opened just to watch it'
            $out | Should -Not -Match 'starting Discord\.exe'

            # A pin whose file exists is valid and must be left alone.
            [IO.File]::WriteAllText($settings, '{"USE_PINNED_UPDATE_MANIFEST":true}', (New-Object Text.UTF8Encoding $false))
            [IO.File]::WriteAllText((Join-Path $userData 'pinned_update.json'), '{}', (New-Object Text.UTF8Encoding $false))
            $out = & $ps51 -NoProfile -ExecutionPolicy Bypass -File $ps1Path -NoLaunch 2>&1 | Out-String
            $LASTEXITCODE | Should -Be 0 -Because $out
            $out | Should -Match 'valid pin'
            (Get-Content $settings -Raw | ConvertFrom-Json).USE_PINNED_UPDATE_MANIFEST | Should -BeTrue
        }
        finally {
            $env:APPDATA = $savedAppData; $env:LOCALAPPDATA = $savedLocal
            Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

# â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€\r
# cloudflared scheduled tasks\r
# â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€\r
Describe "optional installers" {
    BeforeDiscovery {
        $script:installerBats = @(Get-ChildItem (Join-Path $PSScriptRoot "..\optional\installers") -Filter *.bat -File |
            ForEach-Object { @{ Name = $_.Name; Path = $_.FullName } })
    }
    BeforeAll {
        $script:ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    }

    It "<Name> is CRLF, elevates, clears PSModulePath and forwards its arguments" -ForEach $installerBats {
        $raw = [IO.File]::ReadAllText($Path)
        ($raw -replace "`r`n", '') | Should -Not -Match "`n"
        $raw | Should -Match 'net session >nul 2>&1'
        $raw | Should -Match 'set "PSModulePath="'
        $raw | Should -Match '-File "%PCSETUP_PS1%" %\*'
    }

    # One file per installer (2026-12-17, the owner's ask): the PowerShell lives in the .bat, under
    # the #PCSETUP-POWERSHELL line, and the .bat writes it to %TEMP% before running it.
    It "<Name> is the only file of its installer and writes its own PowerShell, which parses under 5.1" -ForEach $installerBats {
        Test-Path -LiteralPath ([IO.Path]::ChangeExtension($Path, '.ps1')) | Should -BeFalse
        @([IO.File]::ReadAllBytes($Path) | Where-Object { $_ -gt 127 }).Count | Should -Be 0
        $lines = [IO.File]::ReadAllLines($Path)
        $at = [Array]::IndexOf($lines, '#PCSETUP-POWERSHELL')
        $at | Should -BeGreaterThan 0
        $body = $lines[($at + 1)..($lines.Length - 1)]
        # The text runs from a temporary file, so it cannot know its own folder or relaunch itself.
        ($body -join "`n") | Should -Not -Match '\$PSScriptRoot|\$PSCommandPath'
        ($body -join "`n") | Should -Match 'WindowsBuiltInRole\]::Administrator'

        $tmp = Join-Path $TestDrive ([IO.Path]::GetFileNameWithoutExtension($Path))
        $null = New-Item -ItemType Directory -Path $tmp -Force
        $oldTemp = $env:TEMP; $oldGen = $env:PCSETUP_GENERATE_ONLY
        try {
            $env:TEMP = $tmp; $env:PCSETUP_GENERATE_ONLY = '1'
            & cmd.exe /c "`"$Path`"" | Out-Null
            $LASTEXITCODE | Should -Be 0
        } finally { $env:TEMP = $oldTemp; $env:PCSETUP_GENERATE_ONLY = $oldGen }
        $made = Join-Path $tmp ('pcsetup-' + [IO.Path]::GetFileNameWithoutExtension($Path) + '.ps1')
        Test-Path -LiteralPath $made | Should -BeTrue
        @([IO.File]::ReadAllLines($made)) | Should -Be $body
        $out = & $ps51 -NoProfile -Command "`$e = `$null; [void][Management.Automation.Language.Parser]::ParseFile('$made', [ref]`$null, [ref]`$e); `$e.Count"
        $out | Should -Be '0'
    }

    It "Driver Booster comes from winget, is verified by its uninstall entry and signature, and loses its autostarts" {
        $ps1 = Get-Content (Join-Path $PSScriptRoot "..\optional\installers\install-driver-booster.bat") -Raw
        $ps1 | Should -Match "\`$wingetId = 'IObit\.DriverBooster'"
        $ps1 | Should -Match '--disable-interactivity'
        $ps1 | Should -Match 'Get-AuthenticodeSignature'
        $ps1 | Should -Match '\[Il\]Obit Co'
        # The exe is in a versioned folder that only DisplayIcon names; a silent setup can hang on its own updater.
        $ps1 | Should -Match 'DisplayIcon'
        $ps1 | Should -Match 'Get-Process -Name AutoUpdate'
        $ps1 | Should -Match 'remove-driver-booster-autostart\.ps1'
        # The cleanup runs on every pass (an update puts the tasks back), not only after an install.
        $ps1.IndexOf('-File $autostartHelper') | Should -BeGreaterThan $ps1.IndexOf('if (-not $found) {')
        # Optional means optional: no numbered script installs it.
        Get-ChildItem (Join-Path $PSScriptRoot '..') -Filter '*.bat' -File | Where-Object { $_.Name -match '^\d' } |
            ForEach-Object { (Get-Content $_.FullName -Raw) | Should -Not -Match 'IObit\.DriverBooster' }
    }
    It "League of Legends comes from Riot's current installer, signature-checked, for all users" {
        $ps1 = Get-Content (Join-Path $PSScriptRoot "..\optional\installers\install-league-of-legends.bat") -Raw
        $ps1 | Should -Match 'installer/current/live\.'
        $ps1 | Should -Match 'Get-AuthenticodeSignature'
        $ps1 | Should -Match "--skip-to-install"
        $ps1 | Should -Match "--disable-auto-launch"
        $ps1 | Should -Match 'S-1-5-32-545'
        $ps1 | Should -Match "CommonPrograms"
        # --install-path is the folder for Riot Client AND League: passing the League folder nested
        # both (League of Legends\Riot Client, League of Legends\League of Legends).
        $ps1 | Should -Not -Match "[`"']--install-path"
        # Riot Client must reopen unelevated, or the sign-in and every game it starts run as admin.
        $ps1 | Should -Match 'explorer\.exe'
    }

    It "itch goes to one shared folder that every account's shortcut and link handler point at" {
        $ps1 = Get-Content (Join-Path $PSScriptRoot "..\optional\installers\install-itch.bat") -Raw
        $ps1 | Should -Match 'itch\.io/app/download\?platform=windows'
        $ps1 | Should -Match 'Get-AuthenticodeSignature'
        $ps1 | Should -Match "Join-Path \`$env:ProgramFiles 'itch'"
        # Without --install-dir another account's itch-setup looks in ITS profile and installs a
        # second copy there; the shortcuts and the itch: handler must carry it.
        $ps1 | Should -Match '\$launchArgs\s*=\s*"--prefer-launch --appname itch --install-dir='
        $ps1 | Should -Match 'Arguments = \$launchArgs'
        $ps1 | Should -Match 'Registry\]::LocalMachine\.CreateSubKey\("SOFTWARE\\Classes\\\$proto"\)'
        $ps1 | Should -Match 'S-1-5-32-545'
        $ps1 | Should -Match 'explorer\.exe'
    }

    It "Silver Palace comes from Elementa's own download, signature-checked, with shortcuts on the stable Launcher.exe" {
        $ps1 = Get-Content (Join-Path $PSScriptRoot "..\optional\installers\install-silver-palace.bat") -Raw
        $ps1 | Should -Match 'hestore\.elementagames\.com/api/he/download\?appId=sdk_launchen_prod'
        $ps1 | Should -Match 'Get-AuthenticodeSignature'
        $ps1 | Should -Match 'O=ELEMENTA GAMES PTE'
        # The launcher updates itself into a new <version> folder; a shortcut into that folder dies
        # with the next update (the first draft pointed there).
        $ps1 | Should -Match "\`$launcherName = 'Launcher\.exe'"
        $ps1 | Should -Not -Match 'Get-ChildItem[^\r\n]*-Recurse'
        $ps1 | Should -Match "CommonPrograms"
        # The installer has no silent mode: nothing may pretend otherwise by passing a switch, and
        # the wait on its window is bounded.
        $ps1 | Should -Not -Match "(?i)ArgumentList\s+'/S'"
        $ps1 | Should -Match 'WaitForExit\(\$waitMinutes'
        # The real launcher is requireAdministrator, so reopening it "unelevated" only adds a UAC
        # prompt: the script must not start it.
        $ps1 | Should -Not -Match 'explorer\.exe"'
    }
}

Describe "uninstall\driver-booster" {
    # One self-contained .bat, like the other uninstall scripts: it writes its PowerShell to
    # %TEMP%\temp-uninstall-driver-booster.ps1 with ">>"%SCRIPT%" echo" lines and runs it.
    # Everything below checks what CMD actually wrote (PCSETUP_GENERATE_ONLY=1), not the .bat text.
    BeforeAll {
        $script:ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $script:dbBat = Join-Path $PSScriptRoot '..\uninstall\driver-booster.bat'
        $script:dbGen = Join-Path $env:TEMP 'temp-uninstall-driver-booster.ps1'
        $env:PCSETUP_GENERATE_ONLY = '1'
        try { & cmd.exe /c "`"$dbBat`"" | Out-Null; $script:dbGenExit = $LASTEXITCODE } finally { $env:PCSETUP_GENERATE_ONLY = $null }
        $script:dbSrc = Get-Content -LiteralPath $dbGen -Raw
    }

    It "the .bat is CRLF, elevates, clears PSModulePath, forwards -ReportOnly and never pauses" {
        $raw = [IO.File]::ReadAllText($dbBat)
        ($raw -replace "`r`n", '') | Should -Not -Match "`n"
        $raw | Should -Match 'WindowsBuiltInRole\]::Administrator'
        $raw | Should -Match 'set "PSModulePath="'
        $raw | Should -Match "ELEV_ARGS=-ArgumentList '-ReportOnly'"
        $raw | Should -Match 'set "PCSETUP_REPORT_ONLY=1"'
        $raw | Should -Not -Match '(?im)^\s*(pause|timeout)\b'
        # No separate .ps1: the script lives inside the .bat.
        Test-Path -LiteralPath (Join-Path $PSScriptRoot '..\uninstall\driver-booster.ps1') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $PSScriptRoot '..\sources\uninstall-driver-booster.ps1') | Should -BeFalse
    }

    It "the generated script is ASCII, starts the run log and parses under Windows PowerShell 5.1" {
        $dbGenExit | Should -Be 0
        @([IO.File]::ReadAllBytes($dbGen) | Where-Object { $_ -gt 127 }).Count | Should -Be 0
        ($dbSrc -split "`r?`n")[0] | Should -Match 'sources\\start-log\.ps1"\) \{ \. "'
        # CMD ate nothing: carets, pipes and redirections inside the PowerShell survived.
        $dbSrc | Should -Match ([regex]::Escape("& powershell.exe -NoProfile -ExecutionPolicy Bypass -File `$autostartHelper | Out-Null"))
        $dbSrc | Should -Match ([regex]::Escape("if (`$cmd -match '^\s*`"([^`"]+)`"\s*(.*)`$')"))
        $dbSrc | Should -Match ([regex]::Escape("'Driver Booster|IObit'"))
        $out = & $ps51 -NoProfile -Command "`$e = `$null; [void][Management.Automation.Language.Parser]::ParseFile('$dbGen', [ref]`$null, [ref]`$e); `$e.Count"
        $out | Should -Be '0'
    }

    It "finds \IObit\ in a shortcut whether the UTF-16 text starts at an even or an odd byte" {
        $ast = [Management.Automation.Language.Parser]::ParseInput($dbSrc, [ref]$null, [ref]$null)
        $fn = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Test-IObitShortcut' }, $true)
        $fn | Should -Not -BeNullOrEmpty
        . ([scriptblock]::Create($fn.Extent.Text))
        $dir = Join-Path $env:TEMP "pcsetup-db-lnk-$([guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $dir | Out-Null
        try {
            $text = [Text.Encoding]::Unicode.GetBytes('C:\Program Files (x86)\IObit\x\x.exe')
            foreach ($pad in 0, 1) {
                $f = Join-Path $dir "s$pad.lnk"
                [IO.File]::WriteAllBytes($f, [byte[]](@(0) * (16 + $pad) + $text + @(0, 0)))
                Test-IObitShortcut $f | Should -BeTrue -Because "offset $pad"
            }
            $clean = Join-Path $dir 'clean.lnk'
            [IO.File]::WriteAllBytes($clean, [byte[]](@(0) * 17 + [Text.Encoding]::Unicode.GetBytes('C:\Program Files\Other\o.exe')))
            Test-IObitShortcut $clean | Should -BeFalse
        }
        finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It "uninstalls silently, for every account, and verifies what is left" {
        # Inno Setup's own silent switches; no prompt in an unattended run.
        $dbSrc | Should -Match "'/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART'"
        # Every profile, signed-out ones through their NTUSER.DAT, unloaded again.
        $dbSrc | Should -Match 'ProfileList'
        $dbSrc | Should -Match 'reg\.exe load'
        $dbSrc | Should -Match 'reg\.exe unload'
        # Processes, tasks, services, drivers and autostarts come from the shared helper, before and after.
        $dbSrc | Should -Match 'sources\\remove-driver-booster-autostart\.ps1"'
        Test-Path -LiteralPath (Join-Path $PSScriptRoot '..\sources\remove-driver-booster-autostart.ps1') | Should -BeTrue
        # Shared IObit folders only when no other IObit product is installed.
        $dbSrc | Should -Match 'other IObit software is installed'
        # Verified: a re-scan, and leftovers exit 1.
        $dbSrc | Should -Match 'Verifying'
        $dbSrc | Should -Match 'exit 1'
    }

    It "never resolves a shortcut through the shell (an advertised one can start an MSI repair)" {
        # 2026-12-01: during this script's first test run an MSI repair of AdGuard ran Restart
        # Manager, which closed FFXIV and the terminal. Shortcuts are read as bytes instead.
        $dbSrc | Should -Not -Match '-ComObject WScript\.Shell|\.CreateShortcut\('
    }

    It "-ReportOnly changes nothing and exits 0" -Skip:(-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        $before = @(Get-ChildItem 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall' -ErrorAction SilentlyContinue).Count
        $out = & cmd.exe /c "`"$dbBat`" -ReportOnly" 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 0
        $out | Should -Match 'Report only - nothing is changed'
        @(Get-ChildItem 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall' -ErrorAction SilentlyContinue).Count | Should -Be $before
        @(& reg.exe query HKU 2>$null | Where-Object { $_ -match 'PCSetup-DB-' }).Count | Should -Be 0
    }
}

Describe "run log stays free of false errors" {
    # Found reading the run-all log of 2026-12-01: everything succeeded, yet the log held a
    # 'TerminatingError(): "System error."' and ~40 "Could not find app path for '<app>'" lines.
    It "no setup script asks 'scoop prefix' (the transcript records its 'Could not find app path' whatever is redirected)" {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        $hits = @(Get-ChildItem -LiteralPath $repoRoot -Recurse -File -Include '*.ps1', '*.bat' |
            Where-Object { $_.FullName -notmatch '\\(tests|\.git)\\' } |
            Select-String -Pattern 'scoop(\.cmd)?\s+prefix\s+\$' |
            Where-Object { $_.Line -notmatch '^\s*(>>"%SCRIPT%" echo\s*)?#' } |
            ForEach-Object { "$($_.Path):$($_.LineNumber)" })
        $hits | Should -BeNullOrEmpty
    }

    It "the step 5 menu ends with return, not exit (5.1's transcript logs that exit as a TerminatingError)" {
        $menu = Join-Path $PSScriptRoot '..\sources\profile-folders-menu.ps1'
        $tmp = Join-Path $env:TEMP ('pcsetup-menu-log-' + [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        $saved = @{ Log = $env:PCSETUP_LOG; NoMenu = $env:PCSETUP_NO_MENU; Mod = $env:PSModulePath }
        try {
            $env:PCSETUP_LOG = Join-Path $tmp 'menu.log'; $env:PCSETUP_NO_MENU = '1'; $env:PSModulePath = $null
            & (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -NoProfile -ExecutionPolicy Bypass -File $menu -DefaultDrive 'Q:' -ProfileFolder 'x' -ResultFile (Join-Path $tmp 'choice.txt') | Out-Null
            $LASTEXITCODE | Should -Be 0
            (Get-Content -LiteralPath (Join-Path $tmp 'choice.txt')) | Should -Contain 'ACTION=SKIP'
            (Get-Content -LiteralPath $env:PCSETUP_LOG -Raw) | Should -Not -Match 'TerminatingError'
        }
        finally {
            $env:PCSETUP_LOG = $saved.Log; $env:PCSETUP_NO_MENU = $saved.NoMenu; $env:PSModulePath = $saved.Mod
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Describe "cloudflared scheduled tasks" {
    It "web installer uses boot plus logon triggers" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\cloudflared\install-tunnel.ps1") -Raw
        $script | Should -Match 'New-ScheduledTaskTrigger -AtStartup'
        $script | Should -Match 'New-ScheduledTaskTrigger -AtLogOn -User \$env:USERNAME'
        $script | Should -Match 'MultipleInstances IgnoreNew'
        # Supervised since the reboot-race fix: the task runs tunnel-supervisor.ps1 itself (it waits
        # for the edge, relaunches cloudflared), so it must never be time-limited. The old
        # wscript + .vbs launcher started cloudflared directly and died at every reboot.
        $script | Should -Match 'tunnel-supervisor\.ps1'
        $script | Should -Match '-ExecutionTimeLimit 0'
        $script | Should -Not -Match 'Execute "wscript\.exe"'
    }

    It "ssh installer uses boot plus logon triggers" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\cloudflared\install-ssh-tunnel.ps1") -Raw
        $script | Should -Match 'New-ScheduledTaskTrigger -AtStartup'
        $script | Should -Match 'New-ScheduledTaskTrigger -AtLogOn -User \$env:USERNAME'
        $script | Should -Match 'MultipleInstances IgnoreNew'
        # Supervised since the reboot-race fix: the task runs tunnel-supervisor.ps1 itself (it waits
        # for the edge, relaunches cloudflared), so it must never be time-limited. The old
        # wscript + .vbs launcher started cloudflared directly and died at every reboot.
        $script | Should -Match 'tunnel-supervisor\.ps1'
        $script | Should -Match '-ExecutionTimeLimit 0'
        $script | Should -Not -Match 'Execute "wscript\.exe"'
    }
}

Describe "unlock-pdf" {
    BeforeAll {
        $script:UnlockDir = Join-Path $PSScriptRoot "..\optional"
        $script:Jar = Join-Path $script:UnlockDir "unlock-pdf\dist\unlock-pdf.jar"
        $script:Java = Get-Command java -ErrorAction SilentlyContinue
        $script:Qpdf = Get-Command qpdf -ErrorAction SilentlyContinue
    }

    It "setup and build scripts parse under Windows PowerShell 5.1; the launcher is CRLF and forwards a dropped file" {
        foreach ($p in "unlock-pdf.ps1", "unlock-pdf\build.ps1") {
            $err = $null; [void][Management.Automation.Language.Parser]::ParseFile((Join-Path $script:UnlockDir $p), [ref]$null, [ref]$err)
            $err.Count | Should -Be 0 -Because "$p must parse"
        }
        $bat = [IO.File]::ReadAllText((Join-Path $script:UnlockDir "unlock-pdf.bat"))
        $bat | Should -Not -Match '[^\r]\n' -Because 'a .bat with LF line endings breaks goto/labels'
        $bat | Should -Match '-Path "%~1"'
    }

    It "the build pins its libraries and verifies each download against Maven's SHA-1" {
        $build = Get-Content (Join-Path $script:UnlockDir "unlock-pdf\build.ps1") -Raw
        $build | Should -Match "Artifact = 'pdfbox';\s+Version = '3\.\d+\.\d+'"
        $build | Should -Match '\.sha1'
        $build | Should -Match 'SHA-1 mismatch'
        $build | Should -Match '--release'
    }

    It "the app is opened unelevated through explorer.exe, never started from the elevated setup" {
        # Windows blocks drag-and-drop from Explorer into an elevated window (UIPI).
        $setup = Get-Content (Join-Path $script:UnlockDir "unlock-pdf.ps1") -Raw
        $setup | Should -Match 'Start-Process explorer\.exe'
        $setup | Should -Not -Match 'Start-Process \$javaw'
    }

    It "the committed jar runs and unlocks a real encrypted PDF without touching the original" {
        if (-not $script:Java -or -not $script:Qpdf -or -not (Test-Path -LiteralPath $script:Jar)) {
            Set-ItResult -Skipped -Because 'needs java, qpdf (to make the encrypted test file) and the built jar'
            return
        }
        $dir = Join-Path $env:TEMP ("unlock-pdf-test [" + [Guid]::NewGuid().ToString('N').Substring(0, 6) + "]")
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        try {
            & $script:Qpdf.Source --empty (Join-Path $dir "plain.pdf")
            & $script:Qpdf.Source --encrypt pw1 owner 256 -- (Join-Path $dir "plain.pdf") (Join-Path $dir "locked file.pdf")
            $env:UNLOCK_PDF_PASSWORD = 'pw1'
            $out = & $script:Java.Source -jar $script:Jar --cli (Join-Path $dir "locked file.pdf") 2>&1 | Out-String
            $LASTEXITCODE | Should -Be 0 -Because $out
            $out | Should -Match '^DONE\t.*\tcopy='
            & $script:Qpdf.Source --is-encrypted (Join-Path $dir "locked file (unlocked).pdf")
            $LASTEXITCODE | Should -Be 2 -Because 'the copy must have no encryption'
            & $script:Qpdf.Source --is-encrypted (Join-Path $dir "locked file.pdf")
            $LASTEXITCODE | Should -Be 0 -Because 'the original must stay encrypted'
            $env:UNLOCK_PDF_PASSWORD = 'wrong'
            $out = & $script:Java.Source -jar $script:Jar --cli (Join-Path $dir "locked file.pdf") 2>&1 | Out-String
            $out | Should -Match '^WRONG_PASSWORD\t'
        } finally {
            $env:UNLOCK_PDF_PASSWORD = $null
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It "turns a protected PDF into one picture per page, numbered, in a '(pages)' folder" {
        if (-not $script:Java -or -not $script:Qpdf -or -not (Test-Path -LiteralPath $script:Jar)) {
            Set-ItResult -Skipped -Because 'needs java, qpdf (to make the encrypted test file) and the built jar'
            return
        }
        $dir = Join-Path $env:TEMP ("unlock-pdf-pics [" + [Guid]::NewGuid().ToString('N').Substring(0, 6) + "]")
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        try {
            # Two blank US Letter pages, written by hand; qpdf rebuilds the xref and encrypts it.
            $raw = "%PDF-1.4`n1 0 obj`n<< /Type /Catalog /Pages 2 0 R >>`nendobj`n2 0 obj`n<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>`nendobj`n" +
                   "3 0 obj`n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>`nendobj`n4 0 obj`n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>`nendobj`n" +
                   "trailer << /Root 1 0 R /Size 5 >>`n%%EOF`n"
            [IO.File]::WriteAllText((Join-Path $dir "raw.pdf"), $raw, [Text.Encoding]::ASCII)
            & $script:Qpdf.Source (Join-Path $dir "raw.pdf") (Join-Path $dir "two.pdf") 2>$null
            & $script:Qpdf.Source --encrypt pw2 owner 256 -- (Join-Path $dir "two.pdf") (Join-Path $dir "two locked.pdf")
            $env:UNLOCK_PDF_PASSWORD = 'pw2'
            $out = & $script:Java.Source -jar $script:Jar --cli --pictures --no-copy --dpi 72 (Join-Path $dir "two locked.pdf") 2>&1 | Out-String
            $LASTEXITCODE | Should -Be 0 -Because $out
            $out | Should -Match '\tpictures=2\t'
            $pics = @(Get-ChildItem -LiteralPath (Join-Path $dir "two locked (pages)") | ForEach-Object Name)
            $pics | Should -Be @('two locked - page 001.png', 'two locked - page 002.png')
            Test-Path -LiteralPath (Join-Path $dir "two locked (unlocked).pdf") | Should -BeFalse -Because '--no-copy writes pictures only'
        } finally {
            $env:UNLOCK_PDF_PASSWORD = $null
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
Describe "cloudflared re-runs are idempotent" {
    It "both tunnel installers stop the running supervisor before re-registering the task" {
        # Unregister-ScheduledTask leaves the running instance alive; five setup runs left four
        # ffxivbe-tunnel and three ssh-tunnel supervisors, each with its own cloudflared.
        foreach ($name in 'install-tunnel.ps1', 'install-ssh-tunnel.ps1') {
            $script = Get-Content (Join-Path $PSScriptRoot "..\cloudflared\$name") -Raw
            $stop = $script.IndexOf('Stop-SupervisedTunnel')
            $unreg = $script.IndexOf('Unregister-ScheduledTask')
            $stop | Should -BeGreaterThan -1 -Because "$name must stop the previous supervisor"
            $stop | Should -BeLessThan $unreg -Because "$name must stop the old instance before removing its task"
        }
        $shared = Get-Content (Join-Path $PSScriptRoot "..\cloudflared\shared-cloudflare-auth.ps1") -Raw
        $shared | Should -Match 'Stop-ScheduledTask'
        $shared.IndexOf("'tunnel-supervisor\.ps1'") | Should -BeLessThan $shared.IndexOf("Name='cloudflared.exe'") -Because 'supervisors must die first or they relaunch cloudflared'
    }

    It "DNS routes are retried, because one Cloudflare API timeout used to abort an installer" {
        $shared = Get-Content (Join-Path $PSScriptRoot "..\cloudflared\shared-cloudflare-auth.ps1") -Raw
        $shared | Should -Match '\$maxAttempts = \d'
        $shared | Should -Match '--overwrite-dns'
    }
}
Describe "cloudflared staging recovery" {
    It "single full installer entrypoint exists, and it is the only one" {
        # setup-cloudflare.bat replaced install-all.* + post-format-recovery.ps1 (2026-09-30). The
        # user asked for ONE thing to run; a second orchestrator coming back is how the old pair drifted.
        Test-Path (Join-Path $PSScriptRoot "..\cloudflared\setup-cloudflare.bat") | Should -BeTrue
        Test-Path (Join-Path $PSScriptRoot "..\cloudflared\setup-cloudflare.ps1") | Should -BeTrue
        foreach ($old in 'install-all.bat', 'install-all.ps1', 'post-format-recovery.ps1') {
            Test-Path (Join-Path $PSScriptRoot "..\cloudflared\$old") | Should -BeFalse -Because "$old was folded into setup-cloudflare.ps1"
        }
    }

    It "the entrypoint runs every building block, supervised tunnels first, verification last" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\cloudflared\setup-cloudflare.ps1") -Raw
        $order = 'install-tunnel\.ps1', 'install-ssh-tunnel\.ps1', 'setup-console-wsl\.sh', 'setup-console-windows\.ps1', 'console-health\.ps1', 'verify-console\.ps1'
        $last = -1
        foreach ($part in $order) {
            $m = [regex]::Match($script, "'$part'|/$part'")
            $m.Success | Should -BeTrue -Because "setup-cloudflare.ps1 must run $part"
            $m.Index | Should -BeGreaterThan $last -Because "$part runs out of order"
            $last = $m.Index
        }
        $script | Should -Match "'-Install'" -Because 'the ConsoleHealth watchdog must be registered'
        $script | Should -Not -Match 'ReadKey|Read-Host' -Because 'the setup must run unattended'
    }

    It "the entrypoint resumes itself after a reboot instead of asking for a second run" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\cloudflared\setup-cloudflare.ps1") -Raw
        $script | Should -Match 'CurrentVersion\\RunOnce'
        $script | Should -Match 'Complete 2'
    }

    It "clean-install smoke test script exists" {
        Test-Path (Join-Path $PSScriptRoot "..\cloudflared\test-clean-install.ps1") | Should -BeTrue
    }

    It "clean-install smoke test runs uninstall then recovery then full verification" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\cloudflared\test-clean-install.ps1") -Raw
        $script | Should -Match 'sync-secrets\.ps1'
        $script | Should -Match 'uninstall-console\.ps1'
        $script | Should -Match 'uninstall-tunnel\.ps1'
        $script | Should -Match 'uninstall-ssh-tunnel\.ps1'
        $script | Should -Match 'setup-cloudflare\.ps1'
        $script | Should -Match 'verify-console\.ps1'
    }

    It "console verifier uses Access-aware public route wrapper" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\cloudflared\verify-console.ps1") -Raw
        $script | Should -Match 'verify-public-routes\.ps1'
        $script | Should -Match 'powershell -NoProfile -ExecutionPolicy Bypass -File \$scriptPath -ReportDir \$ReportDir'
        $script | Should -Not -Match '& node \$scriptPath \$ReportDir'
    }

    It "console verifier checks local code-server folder switching" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\cloudflared\verify-console.ps1") -Raw
        $script | Should -Match 'code-server folder switch PCSetup'
        $script | Should -Match 'http://127\.0\.0\.1:8080/\?folder=/mnt/z/Users/Heiner/Documents/PCSetup'
    }

    It "WSL console setup installs Node 22 and repairs ungit" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\cloudflared\setup-console-wsl.sh") -Raw
        $script | Should -Match 'https://deb\.nodesource\.com/setup_22\.x'
        $script | Should -Match 'NODE_MAJOR'
        $script | Should -Match 'validate_ungit'
        $script | Should -Match 'npm uninstall -g ungit'
        $script | Should -Match 'npm install -g ungit@1\.5\.30'
        $script | Should -Match 'Ungit started'
    }

    It "public verifier rejects console fallback placeholders" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\cloudflared\verify-public-routes.mjs") -Raw
        $script | Should -Match 'looksLikeFallbackPage'
        $script | Should -Match 'placeholder fallback page'
        $script | Should -Match 'Route online'
        $script | Should -Match 'WSL setup is pending'
    }

    It "console scripts use official cloudflared MSI path" {
        $setupScript = Get-Content (Join-Path $PSScriptRoot "..\cloudflared\setup-console-windows.ps1") -Raw
        $startScript = Get-Content (Join-Path $PSScriptRoot "..\cloudflared\start-console.ps1") -Raw
        $setupScript | Should -Match 'C:\\Program Files \(x86\)\\cloudflared\\cloudflared\.exe'
        $startScript | Should -Match 'C:\\Program Files \(x86\)\\cloudflared\\cloudflared\.exe'
        $setupScript | Should -Not -Match 'chocolatey\\lib\\cloudflared'
        $startScript | Should -Not -Match 'chocolatey\\lib\\cloudflared'
    }

    It "Windows TCP relay connects directly to WSL IP for code-server stability" {
        $relayScript = Get-Content (Join-Path $PSScriptRoot "..\cloudflared\tcp-relay.js") -Raw
        $startScript = Get-Content (Join-Path $PSScriptRoot "..\cloudflared\start-console.ps1") -Raw
        $relayScript | Should -Match 'target-host'
        $relayScript | Should -Match 'net\.connect'
        $relayScript | Should -Not -Match ([regex]::Escape("spawn('wsl'"))
        $startScript | Should -Match '--target-host=\$wslIp'
    }

    It "public route verifier requires pnpm from script 3 and bootstraps Chromium" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\cloudflared\verify-public-routes.ps1") -Raw
        $script | Should -Match 'Ensure-Pnpm'
        # One owner per thing: pnpm is installed by 3-setup-node.bat, this only checks it runs.
        $script | Should -Not -Match 'npm install -g pnpm'
        $script | Should -Match 'It is installed by 3-setup-node\.bat'
        $script | Should -Match 'pnpm install'
        $script | Should -Match "PNPM_CONFIG_CONFIRM_MODULES_PURGE = 'false'"
        $script | Should -Match "\$env:CI = 'true'"
        $script | Should -Match 'playwright install chromium'
    }

    It "public route verifier temporarily disables Access during checks" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\cloudflared\verify-public-routes.ps1") -Raw
        # One temp reusable everyone-bypass attached to each app, then the canonical gate restored.
        $script | Should -Match 'New-CloudflareReusablePolicy'
        $script | Should -Match 'everyone = @\{\}'
        $script | Should -Match 'Restore-CanonicalGate'
        $script | Should -Match 'Start-Sleep -Seconds 60'
        $script | Should -Match 'finally'
    }

    It "public route verifier rejects Cloudflare Access login pages" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\cloudflared\verify-public-routes.mjs") -Raw
        $script | Should -Match 'isCloudflareAccessLoginUrl'
        $script | Should -Match 'hitAccessLogin'
        $script | Should -Match 'Cloudflare Access login page'
    }

    It "public route verifier exercises code-server folder switching" {
        $script = Get-Content (Join-Path $PSScriptRoot "..\cloudflared\verify-public-routes.mjs") -Raw
        $script | Should -Match 'codeFolderChecks'
        $script | Should -Match 'code\.ffxiv\.be folder switch PCSetup'
        $script | Should -Match 'folder=/mnt/z/Users/Heiner/Documents/PCSetup'
        $script | Should -Match 'failOnSubresourceErrors'
        $script | Should -Match 'subresource 5xx'
        $script | Should -Match 'expected folder content missing'
        $script | Should -Match "name === 'code\.ffxiv\.be' && lastResult\.Passed"
    }

    # Needs the Cloudflare API credentials in .secrets (repo root or its parent); a freshly
    # formatted machine has none until the secrets are synced, which is not a setup failure.
    # It WRITES to Cloudflare: verify-public-routes.ps1 opens all six Access apps to everyone for
    # the route check and then restores the gate. So it runs only when asked for with
    # PCSETUP_TEST_LIVE_ACCESS=1, never as a side effect of a normal test run (2026-12-02).
    It "public installable endpoints pass full verifier" -Skip:($env:PCSETUP_TEST_LIVE_ACCESS -ne '1' -or $IsCI -or -not ((Test-Path (Join-Path $PSScriptRoot '..\.secrets')) -or (Test-Path (Join-Path $PSScriptRoot '..\..\.secrets')))) {
        $routes = @(Get-CloudflaredPublicRoutes)
        $routes.Count | Should -BeGreaterThan 0

        $reportDir = Join-Path $env:TEMP ("pcsetup-public-routes-" + [Guid]::NewGuid().ToString('N'))
        $verifier = Join-Path $PSScriptRoot "..\cloudflared\verify-public-routes.ps1"
        $output = & powershell -NoProfile -ExecutionPolicy Bypass -File $verifier -ReportDir $reportDir 2>&1 | Out-String
        $exitCode = $LASTEXITCODE

        $latestJson = Join-Path $reportDir 'public-routes-latest.json'
        if (Test-Path $latestJson) {
            $result = Get-Content $latestJson -Raw | ConvertFrom-Json
            $failures = @($result.Results | Where-Object { -not $_.Passed } | ForEach-Object {
                '{0}: {1}' -f $_.Name, $_.Detail
            })
            @($failures) | Should -BeNullOrEmpty
        }

        $output | Should -Not -Match 'Cloudflare Access login page'
        $output | Should -Not -Match 'Error\s*1103|cloudflare tunnel error|bad gateway|gateway timeout|host error'
        $exitCode | Should -Be 0
    }
}

Describe "no UAC prompt once the run has started" {
    # Owner's rule (2026-12-01): the run elevates once at the start; everything after that uses
    # those rights. Anything that drops to an unelevated process to install or uninstall can raise
    # a UAC prompt (WinSCP's uninstaller did, from an unelevated "winget uninstall --scope user"),
    # which stops an unattended run.
    BeforeAll {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        $script:codeFiles = @(Get-ChildItem -LiteralPath $repoRoot -Recurse -File -Include '*.ps1', '*.bat' |
            Where-Object { $_.FullName -notmatch '\\(tests|GPU Fixes|\.git)\\' })
    }
    It "never registers an unelevated (RunLevel Limited) task" {
        $hits = @($script:codeFiles | Select-String -Pattern 'RunLevel\s+Limited' | ForEach-Object { "$($_.Path):$($_.LineNumber)" })
        $hits | Should -BeNullOrEmpty
    }
    It "never runs 'winget uninstall --scope user' (winget refuses it elevated; unelevated it can prompt)" {
        $hits = @($script:codeFiles | Select-String -Pattern 'winget(\.exe)?["'']?\s*(-ArgumentList\s*)?["'']?uninstall.*--scope.*user' |
            Where-Object { $_.Line -notmatch '^\s*(>>"%SCRIPT%" echo\s*)?#' } | ForEach-Object { "$($_.Path):$($_.LineNumber): $($_.Line.Trim())" })
        $hits | Should -BeNullOrEmpty
    }
    It "removes a per-user copy with the app's own silent uninstaller, from the elevated process" {
        $ws = Get-Content (Join-Path $repoRoot 'sources\winget-scope.ps1') -Raw
        $ws | Should -Match 'function Invoke-UserUninstall'
        $ws | Should -Match "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART"
        $ws | Should -Match "'--uninstall -s'"
        $ws | Should -Not -Match 'Invoke-WingetUnelevated'
        foreach ($f in '6-setup-games.bat', 'optional\setup-work.bat') {
            (Get-Content (Join-Path $repoRoot $f) -Raw) | Should -Match 'Invoke-UserUninstall \$e'
        }
    }
}

Describe "step 0 retires what the setup no longer uses" {
    It "removes a Chocolatey that holds nothing but itself, and the .NET 6 runtime, from the elevated script" {
        $p = Get-Content (Join-Path (Split-Path -Parent $PSScriptRoot) 'sources\init-prereqs.ps1') -Raw
        $p | Should -Match 'function Remove-UnusedChocolatey'
        $p | Should -Match ([regex]::Escape('Remove-PathEntries -Scope Machine -Match { param($k) $k -like "$rootKey*" }'))
        $p | Should -Match "'uninstall', '--id', 'Microsoft\.DotNet\.DesktopRuntime\.6'"
        $p | Should -Not -Match "Microsoft-Hyper-V-All'\)"
    }
    It "Chocolatey and .NET 6 are gone from this PC" -Skip:($IsCI) {
        Test-Path (Join-Path $env:ProgramData 'chocolatey\bin\choco.exe') | Should -BeFalse
        [Environment]::GetEnvironmentVariable('ChocolateyInstall', 'Machine') | Should -BeNullOrEmpty
        (dotnet --list-runtimes 2>&1 | Out-String) | Should -Not -Match 'Microsoft\.WindowsDesktop\.App 6\.'
    }
}
