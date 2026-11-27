@echo off
setlocal
call "%~dp0scripts\package-windows-installer.cmd" -SkipBuild
set "run_exit=%ERRORLEVEL%"
if "%run_exit%"=="0" pause
exit /b %run_exit%
