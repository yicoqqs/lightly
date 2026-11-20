param(
    [Parameter(Mandatory=$true)][int]$ParentPid,
    [Parameter(Mandatory=$true)][int]$EnginePid,
    [Parameter(Mandatory=$true)][int]$Port,
    [Parameter(Mandatory=$true)][string]$Secret
)
$ErrorActionPreference = 'Stop'
$powershell = Join-Path $env:WINDIR 'System32/WindowsPowerShell/v1.0/powershell.exe'
$watchdog = Join-Path $PSScriptRoot 'engine-watchdog.ps1'
if (!(Test-Path -LiteralPath $watchdog)) { throw '缺少 engine-watchdog.ps1' }
$arguments = @('-NoProfile', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass', '-File', "`"$watchdog`"", '-ParentPid', $ParentPid, '-EnginePid', $EnginePid, '-Port', $Port, '-Secret', $Secret)
$process = Start-Process -FilePath $powershell -ArgumentList $arguments -WindowStyle Hidden -PassThru
if (!$process) { throw '无法启动引擎守护进程' }
