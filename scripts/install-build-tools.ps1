$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path $PSScriptRoot -Parent
$installer = Join-Path $projectRoot '.tools/vs_buildtools.exe'
if (!(Test-Path $installer)) { throw '缺少微软 Visual Studio Build Tools 安装器' }
$signature = Get-AuthenticodeSignature -LiteralPath $installer
if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'Microsoft Corporation') { throw '安装器签名验证失败' }
# The installer needs an administrator token and will display Windows UAC.
$arguments = '--passive --wait --norestart --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended'
$process = Start-Process -FilePath $installer -Verb RunAs -ArgumentList $arguments -Wait -PassThru
if ($process.ExitCode -notin @(0, 3010)) { throw "安装失败，退出码 $($process.ExitCode)" }
Write-Output '安装完成。若提示重启，请重启 Windows 后运行 scripts/check-environment.ps1。'
