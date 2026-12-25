# agent-bridge status v2.1.0 - structured system status as JSON (read-only)
param([switch]$SelfTest)
. (Join-Path $PSScriptRoot 'common.ps1')
$Version = $script:BridgeVersion
if ($SelfTest) { Out-Json @{tool='status'; version=$Version; ok=$true}; exit 0 }
$os = Get-CimInstance Win32_OperatingSystem
$cpu = (Get-CimInstance Win32_Processor | Measure-Object -Property LoadPercentage -Average).Average
$disks = @(Get-PSDrive -PSProvider FileSystem | ForEach-Object {
  @{drive=$_.Name; usedGB=[math]::Round($_.Used/1GB,2); freeGB=[math]::Round($_.Free/1GB,2)} })
$listen = @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
  Select-Object -ExpandProperty LocalPort -Unique | Sort-Object)
$svcs = @{}
foreach ($n in @('sshd','Tailscale')) {
  $s = Get-Service -Name $n -ErrorAction SilentlyContinue
  $svcs[$n] = if ($s) { $s.Status.ToString() } else { 'not-found' }
}
Write-Audit 'status' 'query' @{} 'ok'
Out-Json ([ordered]@{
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
  services=$svcs
})
