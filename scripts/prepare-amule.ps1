param([Parameter(Mandatory)][string]$Destination)

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path $PSScriptRoot -Parent
$cache = Join-Path $projectRoot '.tools/ed2k-comparison'
$archive = Join-Path $cache 'amule.zip'
$checksum = '9B5A6A17A1039C5B1D6EA15ADB471BF5495691D73C57A5EDA54D696E03F7C299'
$url = 'https://github.com/amule-project/amule/releases/download/3.0.0/aMule-3.0.0-Windows-x64.zip'
$null = New-Item -ItemType Directory -Force -Path $cache
if (!(Test-Path -LiteralPath $archive) -or (Get-FileHash -LiteralPath $archive).Hash -ne $checksum) {
    & curl.exe --fail --location --retry 2 --silent --show-error $url --output $archive
    if ($LASTEXITCODE -ne 0 -or (Get-FileHash -LiteralPath $archive).Hash -ne $checksum) {
        throw '无法下载或校验 aMule 内核'
    }
}
$extract = Join-Path $cache 'verified'
Expand-Archive -LiteralPath $archive -DestinationPath $extract -Force
$bundle = Join-Path $extract 'amule-portable-x64'
$bin = Join-Path $bundle 'bin'
if (!(Test-Path -LiteralPath (Join-Path $bin 'amuled.exe'))) { throw 'aMule 后台引擎不存在' }
$target = Join-Path $Destination 'amule'
$targetBin = Join-Path $target 'bin'
$null = New-Item -ItemType Directory -Force -Path $targetBin
Get-ChildItem -LiteralPath $bin -File | Where-Object {
    $_.Extension -eq '.dll' -or $_.Name -in 'amuled.exe', 'amulecmd.exe', 'ca-bundle.crt'
} | Copy-Item -Destination $targetBin -Force
Copy-Item -LiteralPath (Join-Path $bundle 'share') -Destination $target -Recurse -Force
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'licenses/aMule-LICENSE.txt') -Destination $target -Force
@(
    'aMule 3.0.0, GPL-2.0.'
    'Corresponding source: https://github.com/amule-org/amule/tree/3.0.0'
    'Windows build: https://github.com/amule-project/amule/releases/tag/3.0.0'
) | Set-Content -LiteralPath (Join-Path $target 'aMule-SOURCE.txt') -Encoding utf8
