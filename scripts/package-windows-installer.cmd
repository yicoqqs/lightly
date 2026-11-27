@echo off
setlocal
pushd "%~dp0.." || exit /b 1
title Lightly - Windows Installer

if not "%~2"=="" goto usage
if not "%~1"=="" if /i not "%~1"=="-SkipBuild" goto usage
if not exist ".tools\inno-7.1.1\ISCC.exe" goto missing_inno

rem Let Windows PowerShell initialize its module path when launched from pwsh.
set "PSModulePath="
if /i "%~1"=="-SkipBuild" goto use_existing

set "total_steps=3"
set "package_step=2"
set "installer_step=3"
echo [1/3] Building the Windows application...
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\scripts\run-windows.ps1" -BuildOnly
if not "%ERRORLEVEL%"=="0" goto failed
goto package

:use_existing
set "total_steps=2"
set "package_step=1"
set "installer_step=2"
echo Using the existing Windows build.

:package
echo [%package_step%/%total_steps%] Preparing the installer files...
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\scripts\package-windows.ps1" -UseLocalBuild
if not "%ERRORLEVEL%"=="0" goto failed

echo [%installer_step%/%total_steps%] Compressing files and creating the installer...
".\.tools\inno-7.1.1\ISCC.exe" --quiet-progress ".\scripts\installer-windows.iss"
if not "%ERRORLEVEL%"=="0" goto failed

echo(
echo Packaging complete. Installer: "%CD%\dist\lightly-Setup-x64.exe"
set "run_exit=0"
goto finish

:usage
echo Supported option: -SkipBuild
set "run_exit=2"
goto finish

:missing_inno
echo Inno Setup compiler not found: .tools\inno-7.1.1\ISCC.exe
set "run_exit=1"
goto finish

:failed
set "run_exit=%ERRORLEVEL%"
echo(
echo Packaging failed with exit code %run_exit%.

:finish
popd
if not "%run_exit%"=="0" pause
if "%run_exit%"=="0" if /i not "%~1"=="-SkipBuild" pause
exit /b %run_exit%
