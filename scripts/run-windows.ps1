param(
    [switch]$SkipBuild,
    [switch]$BuildOnly,
    [ValidatePattern('^[a-zA-Z0-9-]+$')]
    [string]$OutputSuffix
)

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path $PSScriptRoot -Parent
$buildVersion = & (Join-Path $PSScriptRoot 'windows-build-version.ps1')
if ($OutputSuffix) { $buildVersion += "-$OutputSuffix" }
$localRun = Join-Path $projectRoot "build/windows/$buildVersion"
$app = Join-Path $localRun 'clear_download.exe'

if (!$SkipBuild) {
    $aliasParent = Join-Path $env:LOCALAPPDATA 'ClearDownloadDev'
    $asciiRoot = Join-Path $aliasParent 'workspace'
    if (Test-Path -LiteralPath $asciiRoot) {
        $existing = Get-Item -LiteralPath $asciiRoot -Force
        if ($existing.LinkType -ne 'Junction' -or ($existing.Target | Select-Object -First 1) -ne $projectRoot) {
            throw 'ClearDownloadDev/workspace points to another project.'
        }
    } else {
        $null = New-Item -ItemType Directory -Force -Path $aliasParent
        $null = New-Item -ItemType Junction -Path $asciiRoot -Target $projectRoot
    }

    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio/Installer/vswhere.exe'
    $vs = if (Test-Path -LiteralPath $vswhere) {
        & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    }
    if (!$vs) {
        $vsRoot = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio'
        $vs = Get-ChildItem -LiteralPath $vsRoot -Directory -ErrorAction SilentlyContinue |
            ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -Directory } |
            Where-Object { Test-Path (Join-Path $_.FullName 'VC/Auxiliary/Build/Microsoft.VCToolsVersion.default.txt') } |
            Sort-Object FullName -Descending | Select-Object -First 1 -ExpandProperty FullName
    }
    if (!$vs) { throw 'Visual Studio C++ Build Tools are required.' }
    $version = (Get-Content -LiteralPath (Join-Path $vs 'VC/Auxiliary/Build/Microsoft.VCToolsVersion.default.txt') -Raw).Trim()
    $vc = Join-Path $vs "VC/Tools/MSVC/$version"
    $kits = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows Kits\Installed Roots' -Name KitsRoot10 -ErrorAction SilentlyContinue).KitsRoot10
    if (!$kits) { $kits = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits/10' }
    $sdk = Get-ChildItem -LiteralPath (Join-Path $kits 'Include') -Directory |
        Where-Object { (Test-Path (Join-Path $_.FullName 'winrt/EventToken.h')) -and (Test-Path (Join-Path $kits "Lib/$($_.Name)/um/x64")) } |
        Sort-Object { [version]$_.Name } -Descending | Select-Object -First 1 -ExpandProperty Name
    if (!$sdk) { throw 'A Windows SDK with C++ and WinRT headers is required.' }

    $envNames = 'PATH', 'LIB', 'INCLUDE', 'CARGO_HOME', 'RUSTUP_HOME', 'FLUTTER_ROOT', 'FLUTTER_SUPPRESS_ANALYTICS', 'TEMP', 'TMP'
    $original = @{}
    foreach ($name in $envNames) { $original[$name] = [Environment]::GetEnvironmentVariable($name, 'Process') }
    Push-Location -LiteralPath $asciiRoot
    try {
        $env:Path = "$vc/bin/Hostx64/x64;$kits/bin/$sdk/x64;$env:Path"
        $env:LIB = "$vc/lib/x64;$kits/Lib/$sdk/ucrt/x64;$kits/Lib/$sdk/um/x64"
        $env:INCLUDE = "$vc/include;$kits/Include/$sdk/ucrt;$kits/Include/$sdk/shared;$kits/Include/$sdk/um;$kits/Include/$sdk/winrt"
        $env:CARGO_HOME = Join-Path $projectRoot '.tools/cargo-home'
        $env:RUSTUP_HOME = Join-Path $projectRoot '.tools/rustup-home'
        $env:FLUTTER_SUPPRESS_ANALYTICS = 'true'
        $flutter = @('.tools/source/flutter-stable', '.tools/flutter', '.tools/flutter-clean') |
            ForEach-Object { Join-Path $asciiRoot $_ } |
            Where-Object { Test-Path (Join-Path $_ 'bin/flutter.bat') } |
            Select-Object -First 1
        $cargo = Join-Path $env:CARGO_HOME 'bin/cargo.exe'
        if (!$flutter -or !(Test-Path -LiteralPath $cargo)) { throw 'Flutter or Rust is missing from .tools.' }
        $env:FLUTTER_ROOT = $flutter

        Write-Host 'Building Rust download engine...'
        & $cargo build --release --locked --manifest-path (Join-Path $projectRoot 'rust-http-engine/Cargo.toml')
        if ($LASTEXITCODE -ne 0) { throw 'Rust download engine build failed.' }

        Write-Host 'Building Windows application...'
        $env:TEMP = (New-Item -ItemType Directory -Force -Path (Join-Path $projectRoot 'build/windows/local-temp')).FullName
        $env:TMP = $env:TEMP
        $ninjaBuild = 'build/windows/ninja-release'
        $ninjaCache = Join-Path $ninjaBuild 'CMakeCache.txt'
        $cmake = Join-Path $vs 'Common7/IDE/CommonExtensions/Microsoft/CMake/CMake/bin/cmake.exe'
        if ((Test-Path $ninjaCache) -and (Test-Path $cmake)) {
            & $cmake --build $ninjaBuild --target clear_download_runtime
            if ($LASTEXITCODE -ne 0) { throw 'Windows application build failed.' }
            $data = Join-Path $localRun 'data'
            $null = New-Item -ItemType Directory -Force -Path $data
            Get-ChildItem -LiteralPath "$ninjaBuild/runner" -File |
                Where-Object { $_.Extension -in '.dll', '.exe', '.bin', '.dat', '.json', '.pak', '.txt', '.html' } |
                Copy-Item -Destination $localRun -Force
            $locales = (New-Item -ItemType Directory -Force (Join-Path $localRun 'locales')).FullName
            Get-ChildItem -LiteralPath "$ninjaBuild/runner/locales" -File |
                Copy-Item -Destination $locales -Force
            Copy-Item -LiteralPath 'windows/flutter/ephemeral/flutter_windows.dll' -Destination $localRun -Force
            Copy-Item -LiteralPath 'windows/flutter/ephemeral/icudtl.dat', 'build/windows/app.so' -Destination $data -Force
            & $cmake -E copy_directory 'build/flutter_assets' (Join-Path $data 'flutter_assets')
            if ($LASTEXITCODE -ne 0) { throw 'Copying Flutter assets failed.' }
        } else {
            & (Join-Path $flutter 'bin/flutter.bat') build windows --release
            if ($LASTEXITCODE -ne 0) { throw 'Windows application build failed.' }
            $null = New-Item -ItemType Directory -Force -Path $localRun
            & $cmake -E copy_directory 'build/windows/x64/runner/Release' $localRun
            if ($LASTEXITCODE -ne 0) { throw 'Copying Windows build output failed.' }
        }
        Copy-Item -LiteralPath 'rust-http-engine/target/release/clear_http_engine.exe' -Destination $localRun -Force
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'engine-watchdog.ps1'), (Join-Path $PSScriptRoot 'start-engine-watchdog.ps1') -Destination $localRun -Force

    } finally {
        Pop-Location
        foreach ($name in $envNames) { [Environment]::SetEnvironmentVariable($name, $original[$name], 'Process') }
    }
}

if (!(Test-Path -LiteralPath $app) -or
    !(Test-Path -LiteralPath (Join-Path $localRun 'clear_download.dll')) -or
    !(Test-Path -LiteralPath (Join-Path $localRun 'libcef.dll')) -or
    !(Test-Path -LiteralPath (Join-Path $localRun 'flutter_windows.dll') -PathType Leaf) -or
    !(Test-Path -LiteralPath (Join-Path $localRun 'data/app.so') -PathType Leaf) -or
    !(Test-Path -LiteralPath (Join-Path $localRun 'data/icudtl.dat') -PathType Leaf) -or
    !(Test-Path -LiteralPath (Join-Path $localRun 'data/flutter_assets/AssetManifest.bin') -PathType Leaf) -or
    !(Test-Path -LiteralPath (Join-Path $localRun 'locales/en-US.pak')) -or
    !(Test-Path -LiteralPath (Join-Path $localRun 'clear_http_engine.exe'))) {
    throw 'Local build is missing. Run without -SkipBuild first.'
}
if ($BuildOnly) {
    Write-Host $app
} else {
    Start-Process -FilePath $app -WorkingDirectory $localRun -WindowStyle Normal
}
