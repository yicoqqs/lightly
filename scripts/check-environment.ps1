$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path $PSScriptRoot -Parent
$flutter = Join-Path $projectRoot '.tools/flutter/bin/flutter.bat'
if (!(Test-Path $flutter)) { $flutter = Join-Path $projectRoot '.tools/source/flutter-stable/bin/flutter.bat' }
if (!(Test-Path $flutter)) { $flutter = Join-Path $projectRoot '.tools/flutter-clean/bin/flutter.bat' }
if (!(Test-Path $flutter)) { throw 'Flutter SDK 尚未安装完成' }
$report = & $flutter doctor -v
$report
if ($LASTEXITCODE -ne 0 -or ($report -join "`n") -match '\[X\] Visual Studio') { throw 'Windows 构建需要 Visual Studio 的 Desktop development with C++ 工作负载' }
