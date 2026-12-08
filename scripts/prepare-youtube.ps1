param([Parameter(Mandatory)][string]$Destination)

$ErrorActionPreference = 'Stop'
$project = Split-Path $PSScriptRoot -Parent
$cache = Join-Path $project '.tools/youtube/windows-x64'
$null = New-Item -ItemType Directory -Force -Path $cache, $Destination
$Destination = (Resolve-Path -LiteralPath $Destination).ProviderPath

function Get-VerifiedDownload {
    param([string]$Url, [string]$Name, [string]$Checksum)

    $file = Join-Path $cache $Name
    if ((Test-Path -LiteralPath $file -PathType Leaf) -and
        (Get-FileHash -LiteralPath $file).Hash -eq $Checksum) {
        return $file
    }

    $temporary = "$file.$PID.download"
    try {
        & curl.exe --fail --location --silent --show-error --retry 2 --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 240 $Url --output $temporary
        if ($LASTEXITCODE -ne 0) { throw "Could not download $Name" }
        if ((Get-FileHash -LiteralPath $temporary).Hash -ne $Checksum) {
            throw "SHA-256 verification failed for $Name"
        }
        Move-Item -LiteralPath $temporary -Destination $file -Force
        return $file
    } finally {
        if (Test-Path -LiteralPath $temporary -PathType Leaf) {
            Remove-Item -LiteralPath $temporary -Force
        }
    }
}

# Published checksums for the Windows x64 release files.
$ytDlpVersion = '2026.11.23'
$ytDlpRelease = "https://github.com/yt-dlp/yt-dlp/releases/download/$ytDlpVersion"
$ytDlpSource = "https://raw.githubusercontent.com/yt-dlp/yt-dlp/$ytDlpVersion"
$ytDlp = Get-VerifiedDownload "$ytDlpRelease/yt-dlp.exe" "yt-dlp-$ytDlpVersion.exe" '622ED48023CAC1DAA52A3BF3A6AC38F03514DE214B5F0FA069389FD0F6D17E5C'
$ytDlpLicense = Get-VerifiedDownload "$ytDlpSource/LICENSE" "yt-dlp-$ytDlpVersion-LICENSE.txt" '7E12E5DF4BAE12CB21581BA157CED20E1986A0508DD10D0E8A4AB9A4CF94E85C'
$ytDlpNotices = Get-VerifiedDownload "$ytDlpSource/THIRD_PARTY_LICENSES.txt" "yt-dlp-$ytDlpVersion-THIRD-PARTY-LICENSES.txt" '510233B06AB5222B087D3384AC82EE3F369FDE9991FB71E08175D88B72383584'

$nodeVersion = '22.23.5'
$nodeDirectory = "node-v$nodeVersion-win-x64"
$nodeArchive = Get-VerifiedDownload "https://nodejs.org/dist/v$nodeVersion/$nodeDirectory.zip" "$nodeDirectory.zip" '4A191082E9706866830379D577D2CC8A50C776FCD9436A8D061B063ED0D9A0E3'

Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [IO.Compression.ZipFile]::OpenRead($nodeArchive)
try {
    foreach ($file in @{ 'node.exe' = 'node.exe'; 'LICENSE' = 'Node-LICENSE.txt' }.GetEnumerator()) {
        $entry = $zip.GetEntry("$nodeDirectory/$($file.Key)")
        if (!$entry) { throw "Missing Node.js release file: $($file.Key)" }
        [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, (Join-Path $Destination $file.Value), $true)
    }
} finally {
    $zip.Dispose()
}

Copy-Item -LiteralPath $ytDlp -Destination (Join-Path $Destination 'yt-dlp.exe') -Force
Copy-Item -LiteralPath $ytDlpLicense -Destination (Join-Path $Destination 'yt-dlp-LICENSE.txt') -Force
Copy-Item -LiteralPath $ytDlpNotices -Destination (Join-Path $Destination 'yt-dlp-THIRD-PARTY-LICENSES.txt') -Force
