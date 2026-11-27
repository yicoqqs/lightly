@echo off
call "%~dp0scripts\package-windows-installer.cmd" %*
exit /b %ERRORLEVEL%
