param([Parameter(Mandatory)][string]$Destination)

$ErrorActionPreference = 'Stop'
$project = Split-Path $PSScriptRoot -Parent
$version = '7.0.2'
$name = "ffmpeg-$version-essentials_build"
$checksums = @{
    'ffmpeg.exe' = '33CF0D2A42486A59F74F3B3741D8FF71BED82169DB7125E91804CF264B365A4A'
    'ffprobe.exe' = 'AF3C38D4A25ACF3BF0F16C3E36B7F0700BBF8FC1159057186A6F3F1FE7CD1611'
}

function Test-VideoTools([string]$Directory) {
    foreach ($file in $checksums.Keys) {
        $path = Join-Path $Directory $file
        if (!(Test-Path -LiteralPath $path -PathType Leaf) -or
            (Get-FileHash -LiteralPath $path).Hash -ne $checksums[$file]) {
            return $false
        }
    }
    return $true
}

$engine = Get-Command ffmpeg.exe -ErrorAction SilentlyContinue | Select-Object -First 1
$installed = if ($engine) { Split-Path -Parent $engine.Source }
$cache = Join-Path $project '.tools/ffmpeg'
$root = Join-Path $cache $name
$bin = Join-Path $root 'bin'
if ($installed -and (Test-VideoTools $installed)) {
    $bin = $installed
    $root = Split-Path -Parent $bin
} elseif (!(Test-VideoTools $bin)) {
    $null = New-Item -ItemType Directory -Force -Path $cache
    $archive = Join-Path $cache "$name.zip"
    $url = "https://github.com/GyanD/codexffmpeg/releases/download/$version/$name.zip"
    & curl.exe --fail --location --retry 2 --silent --show-error $url --output $archive
    if ($LASTEXITCODE -ne 0) { throw '无法下载 FFmpeg 合轨工具' }
    Expand-Archive -LiteralPath $archive -DestinationPath $cache -Force
    if (!(Test-VideoTools $bin)) { throw 'FFmpeg 视频工具校验失败' }
}
$null = New-Item -ItemType Directory -Force -Path $Destination
foreach ($file in $checksums.Keys) {
    Copy-Item -LiteralPath (Join-Path $bin $file) -Destination $Destination -Force
}
Copy-Item -LiteralPath (Join-Path $root 'LICENSE') -Destination (Join-Path $Destination 'FFmpeg-LICENSE.txt') -Force
Copy-Item -LiteralPath (Join-Path $root 'README.txt') -Destination (Join-Path $Destination 'FFmpeg-SOURCE.txt') -Force
