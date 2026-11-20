$manifest = Join-Path (Split-Path $PSScriptRoot -Parent) 'pubspec.yaml'
$versionLine = Select-String -LiteralPath $manifest -Pattern '^version:\s*(\d+\.\d+\.\d+\+\d+)\s*$'
if (!$versionLine) { throw 'Expected a version such as 0.4.3+19 in pubspec.yaml.' }
$versionLine.Matches[0].Groups[1].Value
