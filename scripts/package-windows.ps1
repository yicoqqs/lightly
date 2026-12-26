param(
    [ValidatePattern('^(?:lightly|clear-download)-[a-z0-9.-]+$')]
    [string]$StageName = 'lightly-1.0.12-cef-windows',
    [switch]$UseLocalBuild
)

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path $PSScriptRoot -Parent
$release = Join-Path $projectRoot $(if ($UseLocalBuild) { 'build/windows/local-run' } else { 'build/windows/x64/runner/Release' })
$cargo = Join-Path $projectRoot '.tools/cargo-home/bin/cargo.exe'
$rustManifest = Join-Path $projectRoot 'rust-http-engine/Cargo.toml'
$rustBinary = if ($UseLocalBuild) {
    Join-Path $release 'clear_http_engine.exe'
} else {
    Join-Path $projectRoot 'rust-http-engine/target/release/clear_http_engine.exe'
}
$package = Join-Path (Join-Path $projectRoot 'dist') $StageName
foreach ($file in 'lightly.exe', 'lightly.dll', 'lightly_cleanup.exe', 'clear_video_player.dll', 'libmpv-2.dll', 'flutter_windows.dll', 'data/app.so', 'data/icudtl.dat', 'data/flutter_assets/assets/video_temperature.glsl', 'libcef.dll', 'icudtl.dat', 'resources.pak', 'locales/en-US.pak', 'CEF-LICENSE.txt', 'CEF-CREDITS.html') {
    if (!(Test-Path -LiteralPath (Join-Path $release $file))) {
        throw "Missing Windows build output: $file"
    }
}
if (!$UseLocalBuild -and !(Test-Path $cargo)) { throw 'Rust 工具链缺失，请先安装 Rust' }
if (!$UseLocalBuild) {
    $env:CARGO_HOME = Join-Path $projectRoot '.tools/cargo-home'
    $env:RUSTUP_HOME = Join-Path $projectRoot '.tools/rustup-home'
    & $cargo build --release --locked --manifest-path $rustManifest
    if ($LASTEXITCODE -ne 0) { throw 'Rust 下载引擎构建失败' }
}
if (!(Test-Path -LiteralPath $rustBinary)) { throw '找不到已构建的 Rust 下载引擎' }
if (Test-Path $package) {
    if (!(Test-Path (Join-Path $package 'start.cmd'))) { throw '发布目录存在但不是已生成的安装包' }
} else {
    New-Item -ItemType Directory -Force -Path $package | Out-Null
}
$obsoleteFiles = 'gopeed.exe', 'Gopeed-SOURCE.txt', 'Gopeed-LICENSE.txt',
    'clear_download.exe', 'clear_download.dll', 'clear_download_cleanup.exe'
foreach ($file in $obsoleteFiles) {
    $staleFile = Join-Path $package $file
    if (Test-Path -LiteralPath $staleFile -PathType Leaf) {
        Remove-Item -LiteralPath $staleFile
    }
}
$releaseFiles = Get-ChildItem -LiteralPath $release -Force | Where-Object {
    $_.Name -notin $obsoleteFiles -and
    $_.Name -notin 'webview2-runtime', 'amule',
        'ffmpeg.exe', 'ffprobe.exe', 'ffmpeg-dovi.exe', 'FFmpeg-DOVI-SOURCE.txt',
        'FFmpeg-LICENSE.txt', 'FFmpeg-SOURCE.txt', 'set_bootstrap_icon.exe', 'windows_cleanup_test.exe' -and
    $_.Name -notin 'yt-dlp.exe', 'yt-dlp-LICENSE.txt', 'yt-dlp-THIRD-PARTY-LICENSES.txt', 'node.exe', 'Node-LICENSE.txt' -and
        $_.Name -notlike '*.previous-*' -and $_.Name -notlike '*.pdb'
}
# Bundle the official app-local VC++ runtime, so a clean Windows machine does
# not need Visual Studio or an independently installed redistributable.
$vsRoot = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio'
$crt = Get-ChildItem -LiteralPath $vsRoot -Directory -ErrorAction SilentlyContinue |
    ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -Directory } |
    ForEach-Object {
        Get-ChildItem -LiteralPath (Join-Path $_.FullName 'VC/Redist/MSVC') -Directory -ErrorAction SilentlyContinue
    } |
    Where-Object { $_.Name -match '^\d+\.\d+\.\d+$' } |
    Sort-Object { [version]$_.Name } -Descending |
    ForEach-Object { Join-Path $_.FullName 'x64/Microsoft.VC143.CRT' } |
    Where-Object { Test-Path -LiteralPath (Join-Path $_ 'vcruntime140_1.dll') } |
    Select-Object -First 1
if (!$crt) { throw '找不到可分发的 x64 VC++ 运行库，请安装 Visual Studio C++ Build Tools' }
Get-ChildItem -LiteralPath $crt -Filter '*.dll' -File | Copy-Item -Destination $package -Force
$releaseFiles | ForEach-Object {
    if ($_.PSIsContainer) { Get-ChildItem -LiteralPath $_.FullName -File -Recurse -Force } else { $_ }
} | ForEach-Object {
    $relative = $_.FullName.Substring($release.Length).TrimStart('\', '/')
    $target = Join-Path $package $relative
    $targetDirectory = Split-Path $target -Parent
    if (!(Test-Path -LiteralPath $targetDirectory)) {
        New-Item -ItemType Directory -Force -Path $targetDirectory | Out-Null
    }
    if (!(Test-Path -LiteralPath $target) -or (Get-FileHash -LiteralPath $_.FullName).Hash -ne (Get-FileHash -LiteralPath $target).Hash) {
        Copy-Item -LiteralPath $_.FullName -Destination $target -Force
    }
}
$targetRust = Join-Path $package 'clear_http_engine.exe'
if (!(Test-Path $targetRust) -or (Get-FileHash $rustBinary).Hash -ne (Get-FileHash $targetRust).Hash) {
    Copy-Item -LiteralPath $rustBinary -Destination $targetRust -Force
}
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'run-release.ps1') -Destination $package -Force
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'engine-watchdog.ps1') -Destination $package -Force
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'start-engine-watchdog.ps1') -Destination $package -Force
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'start.cmd') -Destination $package -Force
& (Join-Path $PSScriptRoot 'prepare-amule.ps1') -Destination $package
& (Join-Path $PSScriptRoot 'prepare-ffmpeg.ps1') -Destination $package
& (Join-Path $PSScriptRoot 'prepare-youtube.ps1') -Destination $package
Write-Output "已打包：$package"
