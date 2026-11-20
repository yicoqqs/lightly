param([Parameter(Mandatory)][string]$Destination)

$ErrorActionPreference = 'Stop'
$project = Split-Path $PSScriptRoot -Parent
$version = '7.0.2'
$name = "ffmpeg-$version-essentials_build"
$checksum = '33CF0D2A42486A59F74F3B3741D8FF71BED82169DB7125E91804CF264B365A4A'
$engine = Get-Command ffmpeg.exe -ErrorAction SilentlyContinue | Select-Object -First 1
$installed = if ($engine) { $engine.Source }
$cache = Join-Path $project '.tools/ffmpeg'
$root = Join-Path $cache $name
$binary = Join-Path $root 'bin/ffmpeg.exe'
if ($installed -and (Get-FileHash -LiteralPath $installed).Hash -eq $checksum) {
    $binary = $installed
    $root = Split-Path -Parent (Split-Path -Parent $binary)
} elseif (!(Test-Path -LiteralPath $binary) -or (Get-FileHash -LiteralPath $binary).Hash -ne $checksum) {
    $null = New-Item -ItemType Directory -Force -Path $cache
    $archive = Join-Path $cache "$name.zip"
    $url = "https://github.com/GyanD/codexffmpeg/releases/download/$version/$name.zip"
    & curl.exe --fail --location --retry 2 --silent --show-error $url --output $archive
    if ($LASTEXITCODE -ne 0) { throw '无法下载 FFmpeg 合轨工具' }
    Expand-Archive -LiteralPath $archive -DestinationPath $cache -Force
}
if (!(Test-Path -LiteralPath $binary) -or (Get-FileHash -LiteralPath $binary).Hash -ne $checksum) {
    throw 'FFmpeg 合轨工具校验失败'
}
$null = New-Item -ItemType Directory -Force -Path $Destination
Copy-Item -LiteralPath $binary -Destination (Join-Path $Destination 'ffmpeg.exe') -Force
Copy-Item -LiteralPath (Join-Path $root 'LICENSE') -Destination (Join-Path $Destination 'FFmpeg-LICENSE.txt') -Force
Copy-Item -LiteralPath (Join-Path $root 'README.txt') -Destination (Join-Path $Destination 'FFmpeg-SOURCE.txt') -Force
