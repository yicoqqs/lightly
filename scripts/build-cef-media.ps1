param(
    [string]$DownloadDirectory = (Join-Path (Split-Path $PSScriptRoot -Parent) '.tools/cef-media')
)

$ErrorActionPreference = 'Stop'
$branch = '8078'
$commit = '57389f0'
$kits = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows Kits\Installed Roots' -Name KitsRoot10).KitsRoot10
$sdk = Get-ChildItem (Join-Path $kits 'Include') -Directory |
    Where-Object { [version]$_.Name -ge [version]'10.0.28000.0' } |
    Select-Object -First 1
if (!$sdk) {
    throw 'CEF 8078 source builds require Windows SDK 10.0.28000.2270 or newer.'
}

$work = (New-Item -ItemType Directory -Path $DownloadDirectory -Force).FullName
$automate = Join-Path $work "automate-git-$commit.py"
$url = "https://raw.githubusercontent.com/chromiumembedded/cef/$commit/tools/automate/automate-git.py"
if (!(Test-Path -LiteralPath $automate)) {
    $partial = "$automate.part"
    & curl.exe --fail --location --silent --show-error $url --output $partial
    if ($LASTEXITCODE -ne 0) { throw 'Could not download the official CEF build script.' }
    Move-Item -LiteralPath $partial -Destination $automate
}

$env:DEPOT_TOOLS_WIN_TOOLCHAIN = '0'
$env:GN_DEFINES = 'is_official_build=true proprietary_codecs=true ffmpeg_branding=Chrome'
& python $automate "--download-dir=$work" "--branch=$branch" "--checkout=$commit" --x64-build --no-chromium-history --no-debug-build --minimal-distrib-only
if ($LASTEXITCODE -ne 0) { throw 'CEF media build failed.' }

$distributions = Join-Path $work 'chromium/src/cef/binary_distrib'
$sdkPaths = @(Get-ChildItem -LiteralPath $distributions -Directory -Filter '*windows64_minimal' |
    Where-Object { Test-Path (Join-Path $_.FullName 'Release/bootstrap.exe') })
if ($sdkPaths.Count -eq 0) { throw 'The build did not produce a complete CEF SDK.' }
$sdkPaths | Select-Object -ExpandProperty FullName
