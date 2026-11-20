$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path $PSScriptRoot -Parent
$dart = Join-Path $projectRoot '.tools/source/flutter-stable/bin/cache/dart-sdk/bin/dart.exe'
$rust = Join-Path $projectRoot 'rust-http-engine/target/release/clear_http_engine.exe'
$testDir = Join-Path $projectRoot ('.tools/dart-rpc-smoke/' + [Guid]::NewGuid().ToString('N'))
if (!(Test-Path $rust) -or !(Test-Path $dart)) { throw '测试依赖缺失' }
New-Item -ItemType Directory -Force -Path $testDir | Out-Null
$env:CLEAR_DOWNLOAD_TEST_DIR = $testDir
$env:CLEAR_DOWNLOAD_HTTP_ENGINE_PATH = $rust
$env:CLEAR_DOWNLOAD_HTTP_STATE_DIR = Join-Path $testDir 'http-tasks'
try {
    & $dart (Join-Path $PSScriptRoot 'engine_rpc_smoke.dart')
    if ($LASTEXITCODE -ne 0) { throw 'Rust HTTP 下载测试失败' }
} finally {
    Remove-Item Env:CLEAR_DOWNLOAD_TEST_DIR,Env:CLEAR_DOWNLOAD_HTTP_ENGINE_PATH,Env:CLEAR_DOWNLOAD_HTTP_STATE_DIR -ErrorAction SilentlyContinue
}
