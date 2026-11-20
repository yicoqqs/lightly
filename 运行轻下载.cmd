@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\run-windows.ps1" %*
set "run_exit=%ERRORLEVEL%"
if not "%run_exit%"=="0" pause
exit /b %run_exit%
