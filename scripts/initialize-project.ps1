$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path $PSScriptRoot -Parent
Set-Location -LiteralPath $projectRoot
$flutter = Join-Path $projectRoot '.tools/flutter/bin/flutter.bat'
if (!(Test-Path $flutter)) { $flutter = Join-Path $projectRoot '.tools/source/flutter-stable/bin/flutter.bat' }
if (!(Test-Path $flutter)) { $flutter = Join-Path $projectRoot '.tools/flutter-clean/bin/flutter.bat' }
if (!(Test-Path $flutter)) { throw 'Flutter SDK 尚未安装完成' }
# Generate platform scaffolding separately so authored sources remain untouched.
$staging = Join-Path $projectRoot '.tools/scaffold'
if (!(Test-Path (Join-Path $projectRoot 'windows')) -or !(Test-Path (Join-Path $projectRoot 'android'))) {
    if (!(Test-Path $staging)) {
        & $flutter create --platforms=windows,android --project-name clear_download $staging
        if ($LASTEXITCODE -ne 0) { throw '平台初始化失败' }
    }
    foreach ($platform in @('windows', 'android')) {
        if (!(Test-Path (Join-Path $projectRoot $platform))) {
            if (!(Test-Path (Join-Path $staging $platform))) { throw "暂存目录缺少 $platform 平台文件" }
            Copy-Item -LiteralPath (Join-Path $staging $platform) -Destination $projectRoot -Recurse
        }
    }
}
& $flutter pub get
if ($LASTEXITCODE -ne 0) { throw '依赖安装失败' }
$dart = Join-Path (Split-Path $flutter -Parent) 'cache/dart-sdk/bin/dart.exe'
& $dart analyze lib test
if ($LASTEXITCODE -ne 0) { throw '静态检查未通过' }
