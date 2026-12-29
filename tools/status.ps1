# agent-bridge status v2.2.0 - structured system status as JSON (read-only).
# Sensitive read: exposes hostname and listening ports; see README.
param([switch]$SelfTest)
. (Join-Path $PSScriptRoot 'common.ps1')
$Version = $script:BridgeVersion
$ErrorActionPreference = 'Stop'
trap { Write-Audit 'status' 'query' @{} 'error:internal_error'
  Out-Error 'status' 'internal_error' $_.Exception.Message; exit 1 }
if ($SelfTest) { Out-SelfTest 'status' }
$cfg = Get-BridgeConfig
if (-not $cfg) {
  Write-Audit 'status' 'query' @{} 'error:config_missing'
  Out-Error 'status' 'config_missing' 'config.json missing/invalid next to tools (roots must be absolute paths)'; exit 1
}
$os = Get-CimInstance Win32_OperatingSystem
$cpu = (Get-CimInstance Win32_Processor | Measure-Object -Property LoadPercentage -Average).Average
$disks = @(Get-PSDrive -PSProvider FileSystem | ForEach-Object {
  # Used/Free are $null for some network/removable drives.
  @{drive=$_.Name
    usedGB=$(if ($null -ne $_.Used) { [math]::Round($_.Used/1GB,2) } else { $null })
    freeGB=$(if ($null -ne $_.Free) { [math]::Round($_.Free/1GB,2) } else { $null })} })
$listen = @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
  Select-Object -ExpandProperty LocalPort -Unique | Sort-Object)
$listenUdp = @(Get-NetUDPEndpoint -ErrorAction SilentlyContinue |
  Select-Object -ExpandProperty LocalPort -Unique | Sort-Object)
$svcs = @{}
foreach ($n in @('sshd','Tailscale')) {
  $s = Get-Service -Name $n -ErrorAction SilentlyContinue
  $svcs[$n] = if ($s) { $s.Status.ToString() } else { 'not-found' }
}
Write-Audit 'status' 'query' @{} 'ok'
Out-Json (Add-ConfigWarnings ([ordered]@{
  tool='status'; version=$Version; ok=$true
  hostname=$env:COMPUTERNAME
  time=(Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK')
  uptimeHours=[math]::Round(((Get-Date)-$os.LastBootUpTime).TotalHours,2)
  cpuPct=$cpu
  memTotalGB=[math]::Round($os.TotalVisibleMemorySize/1MB,2)
  memFreeGB=[math]::Round($os.FreePhysicalMemory/1MB,2)
  disks=$disks
  processCount=@(Get-Process).Count
  listeningPorts=$listen
  listeningUdpPorts=$listenUdp
  services=$svcs
}) $cfg)
