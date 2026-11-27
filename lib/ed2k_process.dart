import 'dart:io';

Future<void> stopOrphanedEd2kProcesses({
  required String executable,
  required String storage,
}) async {
  final result = await Process.run(
    'powershell.exe',
    [
      '-NoProfile',
      '-NonInteractive',
      '-Command',
      r'''
$ErrorActionPreference = 'Stop'
$name = $env:CLEAR_DOWNLOAD_SIDECAR_NAME
$storage = [IO.Path]::GetFullPath($env:CLEAR_DOWNLOAD_SIDECAR_STORAGE)
$processes = Get-CimInstance Win32_Process -Filter "Name = '$name'"
foreach ($process in $processes) {
  if (!$process.ExecutablePath -or !$process.CommandLine) { continue }
  $bin = Split-Path -Parent $process.ExecutablePath
  $app = if ($name -eq 'amuled.exe') {
    Split-Path -Parent (Split-Path -Parent $bin)
  } else { $bin }
  if (!(Test-Path -LiteralPath (Join-Path $app 'lightly.exe')) -and
      !(Test-Path -LiteralPath (Join-Path $app 'clear_download.exe'))) { continue }
  $flag = if ($name -eq 'amuled.exe') { '--config-dir' } else { '-d' }
  $match = [regex]::Match($process.CommandLine, '(?:^|\s)' + $flag + '\s+(?:"([^"]+)"|(\S+))')
  if (!$match.Success) { continue }
  $path = if ($match.Groups[1].Success) { $match.Groups[1].Value } else { $match.Groups[2].Value }
  if (![string]::Equals([IO.Path]::GetFullPath($path), $storage, 'OrdinalIgnoreCase')) { continue }
  $parent = Get-Process -Id $process.ParentProcessId -ErrorAction SilentlyContinue
  if ($parent -and $parent.StartTime -le $process.CreationDate) { continue }
  $orphan = Get-Process -Id $process.ProcessId -ErrorAction SilentlyContinue
  if ($orphan -and $orphan.Path -eq $process.ExecutablePath -and
      [Math]::Abs(($orphan.StartTime - $process.CreationDate).TotalSeconds) -lt 1) {
    Stop-Process -InputObject $orphan
    $null = $orphan.WaitForExit(3000)
  }
}
''',
    ],
    environment: {
      'CLEAR_DOWNLOAD_SIDECAR_NAME': executable,
      'CLEAR_DOWNLOAD_SIDECAR_STORAGE': storage,
    },
  );
  if (result.exitCode != 0) {
    throw StateError('无法检查上次退出后残留的 ED2K 引擎');
  }
}
