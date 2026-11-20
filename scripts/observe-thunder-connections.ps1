param([ValidateRange(1,600)][int]$Seconds=15, [string]$OutputDirectory=$PSScriptRoot)
$ErrorActionPreference='Stop'
$records=@{}
$start=Get-Date
while (((Get-Date)-$start).TotalSeconds -lt $Seconds) {
    $processes=@(Get-CimInstance Win32_Process | Where-Object { $_.Name -match 'thunder|xunlei' -or $_.ExecutablePath -match '\\Thunder\\|\\Xunlei\\|迅雷' })
    $names=@{}
    foreach($process in $processes){$names[[int]$process.ProcessId]=$process.Name}
    if($names.Count -gt 0){
        foreach($connection in @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue | Where-Object {$names.ContainsKey([int]$_.OwningProcess)})){
            $key="$($connection.OwningProcess)|$($connection.RemoteAddress)|$($connection.RemotePort)"
            if(!$records.ContainsKey($key)){
                $records[$key]=[ordered]@{process=$names[[int]$connection.OwningProcess];pid=$connection.OwningProcess;remoteAddress=$connection.RemoteAddress;remotePort=$connection.RemotePort;firstSeen=(Get-Date).ToString('o');lastSeen='';observations=0;loopback=($connection.RemoteAddress -in @('127.0.0.1','::1'))}
            }
            $records[$key].lastSeen=(Get-Date).ToString('o')
            $records[$key].observations++
        }
    }
    Start-Sleep -Milliseconds 1000
}
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$outputFile=Join-Path $OutputDirectory ('thunder-connections-'+(Get-Date -Format 'yyyyMMdd-HHmmss')+'.json')
[ordered]@{capturedAt=(Get-Date).ToString('o');scope='Observed TCP peers only. May include control, proxy and loopback traffic. Not a download URL list; no per-peer transfer speeds measured.';connections=@($records.Values)} | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $outputFile -Encoding utf8
Write-Output "Saved: $outputFile"
$records.Values | ForEach-Object { [pscustomobject]$_ } | Format-Table process,pid,remoteAddress,remotePort,observations,loopback
