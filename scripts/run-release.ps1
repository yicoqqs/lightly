$ErrorActionPreference = 'Stop'
$appRoot = $PSScriptRoot
$app = Join-Path $appRoot 'clear_download.exe'
$rust = Join-Path $appRoot 'clear_http_engine.exe'
if (!(Test-Path $app) -or !(Test-Path $rust)) { throw '安装目录缺少程序或 Rust 下载引擎' }
$program = Start-Process -FilePath $app -WorkingDirectory $appRoot -Wait -PassThru
if ($program.ExitCode -ne 0) { throw "程序退出码 $($program.ExitCode)" }
