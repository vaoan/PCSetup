param([string]$Path)

# Auto-elevate to Administrator (after param(): PowerShell requires param() to be the first statement)
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $fwd = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    if ($Path) { $fwd += " -Path `"$Path`"" }
    Start-Process PowerShell -ArgumentList $fwd -Verb RunAs
    exit
}

# unlock-pdf.ps1 - Windows setup for the Unlock PDF app (run through unlock-pdf.bat).
#
# The app itself is unlock-pdf\dist\unlock-pdf.jar: a Java window you drop PDFs into, type the
# password once, and get "name (unlocked).pdf" copies. It runs on any OS with Java 8+; this script
# only wires it into Windows:
#   1. builds the jar (unlock-pdf\build.ps1) if it is missing or older than its source;
#   2. creates "Unlock PDF" shortcuts (padlock icon) on the Desktop and in the Start menu, pointing
#      at '%JAVA_HOME%\bin\javaw.exe' (kept unexpanded in the .lnk) so a Java update does not
#      break them: Temurin's MSI installs into a versioned folder and moves JAVA_HOME along;
#   3. opens the app NOT elevated (through explorer.exe): Windows blocks drag-and-drop from
#      Explorer into an elevated window (UIPI), so an app started from this elevated script
#      directly would accept no drops at all. A file dropped on the .bat is handed to the app.
#
# Test hook: PCSETUP_UNLOCK_NO_LAUNCH=1 does everything except opening the window.

$ErrorActionPreference = 'Continue'
$Host.UI.RawUI.WindowTitle = 'Unlock PDF setup'

$appDir = Join-Path $PSScriptRoot 'unlock-pdf'
$jar    = Join-Path $appDir 'dist\unlock-pdf.jar'
$failures = New-Object System.Collections.Generic.List[string]

function Write-Ok([string]$t)  { Write-Host "  OK  $t" -ForegroundColor Green }
function Write-Bad([string]$t) { Write-Host "  XX  $t" -ForegroundColor Red }

# --- Java: the app runs on Java 8+. Java belongs to 0-init-prereqs.bat: Temurin 8 and 17 for all
# users, Java 8 owning the machine JAVA_HOME (its MSI moves it on every update). The shortcut keeps
# '%JAVA_HOME%\bin\javaw.exe' unexpanded, so it survives those updates. No Scoop JDK and no "any
# javaw on PATH" fallback any more: a missing machine JAVA_HOME is step 0's to fix.
$javaw = $null
$machineHome = [Environment]::GetEnvironmentVariable('JAVA_HOME', 'Machine')
if ($machineHome -and (Test-Path -LiteralPath (Join-Path $machineHome 'bin\javaw.exe'))) { $env:JAVA_HOME = $machineHome; $javaw = '%JAVA_HOME%\bin\javaw.exe' }
if (-not $javaw) { Write-Bad "Java is missing: the machine JAVA_HOME ('$machineHome') has no bin\javaw.exe. 0-init-prereqs.bat installs Temurin for all users - run that first."; exit 1 }
# Prove it runs (java.exe next to javaw.exe; javaw has no console output).
$javaExe = Join-Path $machineHome 'bin\java.exe'
$javaVer = (& $javaExe -version 2>&1 | Out-String).Trim()
if ($LASTEXITCODE -ne 0 -or $javaVer -notmatch 'version') { Write-Bad "Java at $machineHome does not run: $javaVer"; exit 1 }
Write-Ok "Java: $javaw ($machineHome; $(($javaVer -split "`r?`n")[0]))"

# --- 1. Build when needed -------------------------------------------------------------------------
$newestSource = Get-ChildItem -LiteralPath (Join-Path $appDir 'src') -Recurse -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1
$stale = (-not (Test-Path -LiteralPath $jar)) -or ($newestSource -and $newestSource.LastWriteTime -gt (Get-Item -LiteralPath $jar).LastWriteTime)
if ($stale) {
    Write-Host '      building unlock-pdf.jar...' -ForegroundColor Gray
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $appDir 'build.ps1')
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $jar)) { Write-Bad 'build failed'; exit 1 }
}
Write-Ok "app: $jar"

# --- 2. Shortcuts: Desktop (drop target) and Start menu ------------------------------------------
$ws = New-Object -ComObject WScript.Shell
$targets = @(
    (Join-Path ([Environment]::GetFolderPath('Desktop')) 'Unlock PDF.lnk'),
    (Join-Path ([Environment]::GetFolderPath('Programs')) 'Unlock PDF.lnk')
)
# Per-user shortcuts on purpose (not the all-users Start menu / Public Desktop): the jar lives in
# this repo under this account's Documents, which 5-move-profile-folders.bat makes private
# (SYSTEM, Administrators and this account only). Another account could not read the jar, so an
# all-users shortcut would be a broken icon for everyone else.
# No user name in the shortcut, so it (and a Start pin bound to it, backed up by
# setup-start-menu.bat) still works on a machine with another account name: the jar is anchored
# on %PCSETUP_DOCUMENTS% and javaw on %JAVA_HOME%.
$docs = [Environment]::GetFolderPath('MyDocuments').TrimEnd('\')
# PCSETUP_DOCUMENTS belongs to 5-move-profile-folders.bat: set here only when it is absent. When it
# points elsewhere, the shortcut gets the absolute path (works now) and script 5 is named as the fix.
$docsVar = [Environment]::GetEnvironmentVariable('PCSETUP_DOCUMENTS', 'User')
if (-not $docsVar) { [Environment]::SetEnvironmentVariable('PCSETUP_DOCUMENTS', $docs, 'User'); $docsVar = $docs }
$useDocsVar = ($docsVar.TrimEnd('\') -ieq $docs)
if (-not $useDocsVar) { Write-Host "  !!  PCSETUP_DOCUMENTS is $docsVar, not $docs - run 5-move-profile-folders.bat; the shortcuts use the full path meanwhile." -ForegroundColor Yellow }
function ConvertTo-PortablePath([string]$p) {
    if ($useDocsVar -and $p.StartsWith($docs + '\', [StringComparison]::OrdinalIgnoreCase)) { return '%PCSETUP_DOCUMENTS%' + $p.Substring($docs.Length) }
    $up = $env:USERPROFILE.TrimEnd('\')
    if ($p.StartsWith($up + '\', [StringComparison]::OrdinalIgnoreCase)) { return '%USERPROFILE%' + $p.Substring($up.Length) }
    return $p
}
foreach ($lnkPath in $targets) {
    # A new file: re-saving keeps the old link-tracking data (old absolute path).
    Remove-Item -LiteralPath $lnkPath -Force -ErrorAction SilentlyContinue
    $lnk = $ws.CreateShortcut($lnkPath)
    $lnk.TargetPath = ConvertTo-PortablePath $javaw
    $lnk.Arguments = "-jar `"$(ConvertTo-PortablePath $jar)`""
    $lnk.WorkingDirectory = ConvertTo-PortablePath (Split-Path -Parent $jar)
    $lnk.IconLocation = "$env:SystemRoot\System32\imageres.dll,54"   # the gold padlock
    $lnk.Description = 'Unlock PDF - drop password-protected PDFs, type the password, get copies without it'
    $lnk.Save()
    $check = $ws.CreateShortcut($lnkPath)
    if ((Test-Path -LiteralPath $lnkPath) -and $check.TargetPath -eq [Environment]::ExpandEnvironmentVariables($javaw) -and $check.Arguments -like "*unlock-pdf.jar*") { Write-Ok "shortcut: $lnkPath" }
    else { $failures.Add("shortcut not written: $lnkPath"); Write-Bad "shortcut not written: $lnkPath" }
}

# --- 3. Open the app, not elevated ---------------------------------------------------------------
if ($env:PCSETUP_UNLOCK_NO_LAUNCH -ne '1') {
    $desktopLnk = $targets[0]
    if ($Path) {
        # explorer.exe cannot pass arguments, so a file dropped on the .bat goes through a one-off
        # shortcut that carries it; it is removed after launch.
        $once = Join-Path $env:TEMP 'Unlock PDF (open file).lnk'
        $l = $ws.CreateShortcut($once)
        $l.TargetPath = $javaw
        $l.Arguments = "-jar `"$jar`" `"$Path`""
        $l.WorkingDirectory = Split-Path -Parent $jar
        $l.Save()
        Start-Process explorer.exe "`"$once`""
        Start-Sleep -Seconds 3
        Remove-Item -LiteralPath $once -Force -ErrorAction SilentlyContinue
    } else {
        Start-Process explorer.exe "`"$desktopLnk`""
    }
    Write-Ok 'Unlock PDF opened'
}

if ($failures.Count -gt 0) { exit 1 }
Write-Host ''
Write-Host '  From now on just open "Unlock PDF" from the Desktop or Start, or drop PDFs on its icon.' -ForegroundColor Cyan
Start-Sleep -Seconds 3
exit 0
