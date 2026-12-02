@echo off
if /I "%PCSETUP_CI%"=="1" goto :after_admin_check
:: Auto-elevate to Administrator
powershell -NoProfile -ExecutionPolicy Bypass -Command "$p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent()); if ($p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { exit 0 } else { exit 1 }" >nul 2>&1
if %errorlevel% neq 0 (
    rem The branch is forwarded: without it the elevated copy tested main whatever was asked for.
    rem Only when there is one - Start-Process rejects an empty -ArgumentList.
    if "%~1"=="" (
        powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process '%~f0' -Verb RunAs"
    ) else (
        powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process '%~f0' -ArgumentList '%~1' -Verb RunAs"
    )
    exit /b
)
:after_admin_check

setlocal
set "PSModulePath="

:: Run the Docker-based setup test in a clean Windows Server Core container
:: Requires: Docker Desktop in Windows containers mode (right-click tray - Switch to Windows containers)

:: docker build reads Dockerfile.test and the build context (.) from the current folder. An elevated
:: copy starts in C:\Windows\System32, and a run from any other folder has the same problem, so the
:: build failed with "Dockerfile.test: no such file" unless it was started from the repo folder.
cd /d "%~dp0"

set "BRANCH=main"
if not "%~1"=="" set "BRANCH=%~1"

echo.
echo ========================================
echo   PCSetup Docker Test
echo   Branch: %BRANCH%
echo ========================================
echo.

docker build --build-arg BRANCH=%BRANCH% -f Dockerfile.test . --progress=plain
set "DOCKER_EXIT=%errorlevel%"
if %DOCKER_EXIT% equ 0 (
    echo.
    echo ========================================
    echo   ALL TESTS PASSED
    echo ========================================
) else (
    echo.
    echo ========================================
    echo   TESTS FAILED - docker build exit code %DOCKER_EXIT%
    echo ========================================
)
endlocal & exit /b %DOCKER_EXIT%
