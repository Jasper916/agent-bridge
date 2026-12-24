# agent-bridge send v2.0.0 - split a file into staging chunks for pull.
# Source must be inside config readRoots. Returns per-chunk SHA256 list so
# the pulling side can verify each chunk and re-fetch only bad ones.
# Modes: Split | Cleanup (staging only) | SelfTest
param(
  [Parameter(Mandatory=$true)][ValidateSet('Split','Cleanup','SelfTest')][string]$Mode,
  [string]$Path = '',
  [string]$Id = '',
  [int]$ChunkSize = 131072
)
. (Join-Path $PSScriptRoot 'common.ps1')
$Version = $script:BridgeVersion
$ErrorActionPreference = 'Stop'
if ($Mode -eq 'SelfTest') { Out-Json @{tool='send'; version=$Version; ok=$true}; exit 0 }
$cfg = Get-BridgeConfig
if (-not $cfg) { Out-Error 'send' 'config_missing' 'config.json not found next to tools'; exit 1 }
$stageRoot = Join-Path $PSScriptRoot '.staging'

if ($Mode -eq 'Cleanup') {
  if ($Id -notmatch '^[0-9a-f]{64}$') { Out-Error 'send' 'bad_id' 'id must be a sha256 hex string'; exit 1 }
  $stage = Join-Path $stageRoot $Id
  if (Test-Path $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
  Write-Audit 'send' 'Cleanup' @{id=$Id} 'ok'
  Out-Json ([ordered]@{tool='send'; version=$Version; ok=$true; cleaned=$Id})
  exit 0
}

if (-not (Test-PathAllowed $Path $cfg.readRoots)) {
  Write-Audit 'send' 'Split' @{path=$Path} 'denied:not_allowlisted'
  Out-Error 'send' 'not_allowlisted' "path is outside readRoots: $Path"; exit 1
}
$item = Get-Item -LiteralPath $Path
$hash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLower()
$count = if ($item.Length -eq 0) { 0 } else { [int][math]::Ceiling($item.Length / $ChunkSize) }
$stage = Join-Path $stageRoot $hash
New-Item -ItemType Directory -Force -Path $stage | Out-Null
$chunkHashes = @()
$fs = [IO.File]::OpenRead($item.FullName)
try {
  for ($i = 0; $i -lt $count; $i++) {
    $len = [int][math]::Min([long]$ChunkSize, $item.Length - [long]$i * $ChunkSize)
    $buf = New-Object byte[] $len
    $read = 0
    while ($read -lt $len) { $n = $fs.Read($buf, $read, $len - $read); if ($n -le 0) { break }; $read += $n }
    $cpath = Join-Path $stage ("chunk-{0:D6}" -f $i)
    [IO.File]::WriteAllBytes($cpath, $buf)
    $chunkHashes += (Get-FileHash -LiteralPath $cpath -Algorithm SHA256).Hash.ToLower()
  }
} finally { $fs.Close() }
Write-Audit 'send' 'Split' @{path=$item.FullName; size=$item.Length} 'ok'
Out-Json ([ordered]@{tool='send'; version=$Version; ok=$true; path=$item.FullName;
  size=$item.Length; chunkSize=$ChunkSize; chunks=$count; sha256=$hash;
  chunkHashes=$chunkHashes})
