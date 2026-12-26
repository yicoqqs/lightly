param(
    [switch]$SkipBuild,
    [switch]$BuildOnly
)

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path $PSScriptRoot -Parent
$buildRoot = Join-Path $projectRoot 'build/windows'
$localRun = Join-Path $buildRoot 'local-run'
$app = Join-Path $localRun 'lightly.exe'
$legacyAppFiles = 'clear_download.exe', 'clear_download.dll', 'clear_download_cleanup.exe'
$videoToolFiles = 'yt-dlp.exe', 'node.exe', 'ffmpeg.exe', 'ffprobe.exe', 'ffmpeg-dovi.exe'

function Assert-LocalBuild([string]$directory, [switch]$AllowLegacyName) {
    $appFiles = if ($AllowLegacyName -and
        !(Test-Path -LiteralPath (Join-Path $directory 'lightly.exe') -PathType Leaf)) {
        'clear_download.exe', 'clear_download.dll'
    } else {
        'lightly.exe', 'lightly.dll', 'lightly_cleanup.exe'
    }
    foreach ($file in @(
        $appFiles
        'libcef.dll',
        'flutter_windows.dll', 'data/app.so', 'data/icudtl.dat',
        'data/flutter_assets/AssetManifest.bin', 'locales/en-US.pak',
        'clear_http_engine.exe'
    )) {
        if (!(Test-Path -LiteralPath (Join-Path $directory $file) -PathType Leaf)) {
            throw "Incomplete Windows build: missing $file in $directory."
        }
    }
}

function Remove-BuildTemporaryDirectory([string]$directory) {
    if (!(Test-Path -LiteralPath $directory)) { return }
    $item = Get-Item -LiteralPath $directory -Force
    if (!$item.PSIsContainer -or $item.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint) -or
        (Split-Path $item.FullName -Parent) -ne (Resolve-Path -LiteralPath $buildRoot).Path -or
        $item.Name -notin @('.local-run-staging', '.local-run-previous')) {
        throw "Unexpected temporary build directory: $directory."
    }
    Remove-Item -LiteralPath $item.FullName -Recurse -Force
}

function Stop-LocalBuildProcesses([string[]]$directories) {
    $prefixes = foreach ($directory in $directories) {
        [IO.Path]::GetFullPath($directory).TrimEnd('\') + '\'
    }
    foreach ($process in Get-Process) {
        $path = $process.Path
        if (!$path) { continue }
        foreach ($prefix in $prefixes) {
            if (!$path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { continue }
            if (!$process.HasExited) {
                Write-Host "Stopping $($process.ProcessName) (PID $($process.Id)) before rebuild..."
                try {
                    Stop-Process -InputObject $process -Force
                } catch {
                    if (!$process.HasExited) { throw }
                }
                if (!$process.WaitForExit(10000)) {
                    throw "Timed out stopping local build process $($process.Id)."
                }
            }
            break
        }
    }
}

function Add-LocalVideoTools([string]$directory) {
    & (Join-Path $PSScriptRoot 'prepare-youtube.ps1') -Destination $directory
    & (Join-Path $PSScriptRoot 'prepare-ffmpeg.ps1') -Destination $directory
}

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
    $staging = Join-Path $buildRoot '.local-run-staging'
    $previous = Join-Path $buildRoot '.local-run-previous'
    $buildLock = $null
    Push-Location -LiteralPath $asciiRoot
    try {
        $null = New-Item -ItemType Directory -Force -Path $buildRoot
        if ((Resolve-Path -LiteralPath $buildRoot).Path -ne $buildRoot -or
            (Get-Item -LiteralPath $buildRoot -Force).Attributes.HasFlag([IO.FileAttributes]::ReparsePoint) -or
            (Get-Item -LiteralPath (Split-Path $buildRoot -Parent) -Force).Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
            throw "Unexpected Windows build root: $buildRoot."
        }
        $buildLock = [IO.File]::Open((Join-Path $buildRoot '.local-run.lock'),
            [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::Write, [IO.FileShare]::None)
        if ((Test-Path -LiteralPath $previous) -and !(Test-Path -LiteralPath $localRun)) {
            Assert-LocalBuild $previous -AllowLegacyName
            [IO.Directory]::Move($previous, $localRun)
        }
        Remove-BuildTemporaryDirectory $previous
        Remove-BuildTemporaryDirectory $staging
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
            & $cmake --build $ninjaBuild --target lightly_runtime
            if ($LASTEXITCODE -ne 0) { throw 'Windows application build failed.' }
            $data = Join-Path $staging 'data'
            $null = New-Item -ItemType Directory -Force -Path $data
            Get-ChildItem -LiteralPath "$ninjaBuild/runner" -File |
                Where-Object { $_.Extension -in '.dll', '.exe', '.bin', '.dat', '.json', '.pak', '.txt', '.html' } |
                Copy-Item -Destination $staging
            $locales = (New-Item -ItemType Directory -Force (Join-Path $staging 'locales')).FullName
            Get-ChildItem -LiteralPath "$ninjaBuild/runner/locales" -File |
                Copy-Item -Destination $locales -Force
            Copy-Item -LiteralPath 'windows/flutter/ephemeral/flutter_windows.dll' -Destination $staging -Force
            Copy-Item -LiteralPath 'windows/flutter/ephemeral/icudtl.dat', 'build/windows/app.so' -Destination $data -Force
            & $cmake -E copy_directory 'build/flutter_assets' (Join-Path $data 'flutter_assets')
            if ($LASTEXITCODE -ne 0) { throw 'Copying Flutter assets failed.' }
        } else {
            & (Join-Path $flutter 'bin/flutter.bat') build windows --release
            if ($LASTEXITCODE -ne 0) { throw 'Windows application build failed.' }
            $null = New-Item -ItemType Directory -Force -Path $staging
            & $cmake -E copy_directory 'build/windows/x64/runner/Release' $staging
            if ($LASTEXITCODE -ne 0) { throw 'Copying Windows build output failed.' }
        }
        foreach ($file in $legacyAppFiles) {
            $staleFile = Join-Path $staging $file
            if (Test-Path -LiteralPath $staleFile -PathType Leaf) {
                Remove-Item -LiteralPath $staleFile
            }
        }
        Copy-Item -LiteralPath 'rust-http-engine/target/release/clear_http_engine.exe' -Destination $staging -Force
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'engine-watchdog.ps1'), (Join-Path $PSScriptRoot 'start-engine-watchdog.ps1') -Destination $staging -Force
        Add-LocalVideoTools $staging

        Assert-LocalBuild $staging
        Stop-LocalBuildProcesses @($localRun, (Join-Path $asciiRoot 'build/windows/local-run'))
        if (Test-Path -LiteralPath $localRun) {
            if ((Get-Item -LiteralPath $localRun -Force).Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
                throw "Unexpected local build directory link: $localRun."
            }
            [IO.Directory]::Move($localRun, $previous)
        }
        try {
            [IO.Directory]::Move($staging, $localRun)
        } catch {
            if (Test-Path -LiteralPath $previous) {
                [IO.Directory]::Move($previous, $localRun)
            }
            throw
        }
        Remove-BuildTemporaryDirectory $previous
    } finally {
        try {
            if ($buildLock) {
                try {
                    Remove-BuildTemporaryDirectory $staging
                } finally {
                    $buildLock.Dispose()
                }
            }
        } finally {
            Pop-Location
            foreach ($name in $envNames) { [Environment]::SetEnvironmentVariable($name, $original[$name], 'Process') }
        }
    }
}

Assert-LocalBuild $localRun
if ($SkipBuild -and ($videoToolFiles | Where-Object {
    !(Test-Path -LiteralPath (Join-Path $localRun $_) -PathType Leaf)
})) {
    if ((Get-Item -LiteralPath $localRun -Force).Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)) {
        throw "Unexpected local build directory link: $localRun."
    }
    Add-LocalVideoTools $localRun
}
if ($BuildOnly) {
    Write-Host $app
} else {
    Start-Process -FilePath $app -WorkingDirectory $localRun -WindowStyle Normal
}
