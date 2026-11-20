$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path $PSScriptRoot -Parent
$binary = Join-Path $projectRoot 'rust-http-engine/target/release/clear_http_engine.exe'
if (!(Test-Path $binary)) { throw '请先构建 Rust 引擎' }
$testDir = Join-Path $projectRoot ('.tools/rust-bt-smoke/' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $testDir | Out-Null
$secret = [Guid]::NewGuid().ToString('N')
$listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
$listener.Start()
$port = $listener.LocalEndpoint.Port
$listener.Stop()
$engine = Start-Process -FilePath $binary -ArgumentList @($port, $secret, $testDir) -WindowStyle Hidden -PassThru
function Invoke-Engine($method, $parameters = @()) {
    $body = @{ jsonrpc = '2.0'; id = 'smoke'; method = "clear.$method"; params = @("token:$secret") + $parameters } | ConvertTo-Json -Depth 10 -Compress
    $response = Invoke-RestMethod "http://127.0.0.1:$port/jsonrpc" -Method Post -ContentType application/json -Body $body -TimeoutSec 10
    if ($response.error) { throw $response.error.message }
    return $response.result
}
try {
    $ready = $false
    for ($i = 0; $i -lt 40; $i++) {
        try { $version = Invoke-Engine 'getVersion'; $ready = $true; break } catch { Start-Sleep -Milliseconds 200 }
    }
    if (!$ready -or !($version.features -contains 'bt')) { throw 'Rust BT 引擎未启动' }
    $torrent = 'ZDg6YW5ub3VuY2UyNzpodHRwOi8vMTI3LjAuMC4xOjEvYW5ub3VuY2U0OmluZm9kNjpsZW5ndGhpMTJlNDpuYW1lOTpoZWxsby50eHQxMjpwaWVjZSBsZW5ndGhpMTYzODRlNjpwaWVjZXMyMDoiWWNjs95AsG+YH7hdgjEujA7VEWVl'
    $gid = Invoke-Engine 'addTorrent' @($torrent, @(), @{ dir = $testDir })
    if (!$gid.StartsWith('bt-')) { throw '种子任务未进入 Rust 引擎' }
    $status = Invoke-Engine 'tellStatus' @($gid)
    if ($status.status -eq 'error') { throw "种子解析失败：$($status.errorMessage)" }
    $null = Invoke-Engine 'pause' @($gid)
    $status = Invoke-Engine 'tellStatus' @($gid)
    if ($status.status -ne 'paused') { throw '暂停失败' }
    $null = Invoke-Engine 'shutdown'
    if (!$engine.WaitForExit(10000)) { throw '引擎未正常退出' }
    $engine = Start-Process -FilePath $binary -ArgumentList @($port, $secret, $testDir) -WindowStyle Hidden -PassThru
    $ready = $false
    for ($i = 0; $i -lt 40; $i++) {
        try { $null = Invoke-Engine 'getVersion'; $ready = $true; break } catch { Start-Sleep -Milliseconds 200 }
    }
    if (!$ready) { throw '重启后引擎未启动' }
    $status = Invoke-Engine 'tellStatus' @($gid)
    if ($status.status -ne 'paused') { throw '重启后任务未恢复' }
    $null = Invoke-Engine 'unpause' @($gid)
    $null = Invoke-Engine 'remove' @($gid)
    Write-Output 'PASS: Rust BT RPC, torrent parsing, pause, restart, resume, remove'
} finally {
    try { $null = Invoke-Engine 'shutdown' } catch {}
    if (!$engine.HasExited) { Stop-Process -Id $engine.Id -ErrorAction SilentlyContinue }
}
