param(
    [Parameter(Mandatory=$true)][int]$ParentPid,
    [Parameter(Mandatory=$true)][int]$EnginePid,
    [Parameter(Mandatory=$true)][int]$Port,
    [Parameter(Mandatory=$true)][string]$Secret
)
$ErrorActionPreference = 'Stop'
while (Get-Process -Id $ParentPid -ErrorAction SilentlyContinue) {
    Start-Sleep -Milliseconds 500
}
$engine = Get-Process -Id $EnginePid -ErrorAction SilentlyContinue
if (!$engine) { exit 0 }
try {
    $body = @{ jsonrpc = '2.0'; id = 'shutdown'; method = 'clear.shutdown'; params = @("token:$Secret") } | ConvertTo-Json -Compress
    $null = Invoke-RestMethod "http://127.0.0.1:$Port/jsonrpc" -Method Post -ContentType application/json -Body $body -TimeoutSec 3
    if (!$engine.WaitForExit(5000)) { Stop-Process -Id $EnginePid }
} catch {
    Stop-Process -Id $EnginePid -ErrorAction SilentlyContinue
}
