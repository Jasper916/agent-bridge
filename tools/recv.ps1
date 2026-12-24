# agent-bridge recv v2.0.0 - chunked resumable receiver (push target).
# Modes: Query (plan: validate dest allowlist, register per-chunk hashes,
#               report valid existing chunks, mint confirm token)
#        Finalize -ConfirmToken <token> (assemble+verify+cleanup)
#        SelfTest
# A chunk counts as existing only when length AND SHA256 match, so a
# corrupted chunk is simply re-sent. Dest must be inside writeRoots.
param(
  [Parameter(Mandatory=$true)][ValidateSet('Query','Finalize','SelfTest')][string]$Mode,
  [string]$Id = '',
  [string]$Dest = '',
  [long]$Size = 0,
  [int]$ChunkSize = 131072,
  [string]$Sha256 = '',
  [string]$ChunkHashes = '',
  [string]$ConfirmToken = ''
)
. (Join-Path $PSScriptRoot 'common.ps1')
$Version = $script:BridgeVersion
$ErrorActionPreference = 'Stop'
if ($Mode -eq 'SelfTest') { Out-Json @{tool='recv'; version=$Version; ok=$true}; exit 0 }
$cfg = Get-BridgeConfig
if (-not $cfg) { Out-Error 'recv' 'config_missing' 'config.json not found next to tools'; exit 1 }
$stageRoot = Join-Path $PSScriptRoot '.staging'
$stage = Join-Path $stageRoot $Id

function Get-ChunkCount([long]$size,[int]$cs) { if ($size -eq 0) { 0 } else { [int][math]::Ceiling($size / $cs) } }
function Get-Existing($meta) {
  if (-not (Test-Path $stage)) { return @() }
  $hashes = @($meta.chunkHashes)
  @(Get-ChildItem $stage -Filter 'chunk-*' -File -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -notlike '*.tmp' } |
    Where-Object {
      $idx = [int]($_.Name -replace 'chunk-','')
      $expect = [math]::Min([long]$meta.chunkSize, [long]$meta.size - [long]$idx * $meta.chunkSize)
      if ($_.Length -ne $expect) { return $false }
      if ($hashes.Count -gt $idx -and $hashes[$idx]) {
        $h = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLower()
        return ($h -eq ([string]$hashes[$idx]).ToLower())
      }
      return $true
    } |
    ForEach-Object { [int]($_.Name -replace 'chunk-','') } | Sort-Object)
}

if ($Mode -eq 'Query') {
  if (-not (Test-PathAllowed $Dest $cfg.writeRoots)) {
    Write-Audit 'recv' 'Query' @{dest=$Dest; size=$Size} 'denied:not_allowlisted'
    Out-Error 'recv' 'not_allowlisted' "dest is outside writeRoots: $Dest"; exit 1
  }
  New-Item -ItemType Directory -Force -Path $stage | Out-Null
  $hashList = if ($ChunkHashes) { @($ChunkHashes -split ',') } else { @() }
  $meta = @{dest=$Dest; size=$Size; chunkSize=$ChunkSize; sha256=$Sha256;
            chunkHashes=$hashList; version=$Version}
  $meta | ConvertTo-Json -Compress -Depth 4 |
    Set-Content -LiteralPath (Join-Path $stage 'meta.json') -Encoding UTF8
  $existing = @(Get-Existing ([pscustomobject]$meta))
  $token = New-ConfirmToken 'write' $Dest
  $overwrite = Test-Path -LiteralPath $Dest
  Write-Audit 'recv' 'Query' @{dest=$Dest; size=$Size; overwrite=$overwrite} "ok:existing=$($existing.Count)"
  Out-Json ([ordered]@{tool='recv'; version=$Version; ok=$true; id=$Id;
    chunks=(Get-ChunkCount $Size $ChunkSize); existing=$existing;
    overwrite=$overwrite; confirmToken=$token})
  exit 0
}

if ($Mode -eq 'Finalize') {
  if (-not (Test-Path (Join-Path $stage 'meta.json'))) {
    Out-Error 'recv' 'no_plan' 'no Query plan found for this id (already finalized?)'; exit 1
  }
  $meta = Get-Content -LiteralPath (Join-Path $stage 'meta.json') -Raw -Encoding UTF8 | ConvertFrom-Json
  if (-not (Test-PathAllowed $meta.dest $cfg.writeRoots)) {
    Write-Audit 'recv' 'Finalize' @{dest=$meta.dest} 'denied:not_allowlisted'
    Out-Error 'recv' 'not_allowlisted' "dest is outside writeRoots: $($meta.dest)"; exit 1
  }
  $count = Get-ChunkCount $meta.size $meta.chunkSize
  $existing = @(Get-Existing $meta)
  if ($existing.Count -ne $count) {
    Write-Audit 'recv' 'Finalize' @{dest=$meta.dest} "error:missing_chunks $($existing.Count)/$count"
    Out-Json ([ordered]@{tool='recv'; version=$Version; ok=$false; error='missing_chunks';
      have=$existing.Count; need=$count}); exit 1
  }
  if (-not (Test-ConfirmToken $ConfirmToken 'write' $meta.dest)) {
    Write-Audit 'recv' 'Finalize' @{dest=$meta.dest} 'denied:confirm_required'
    Out-Error 'recv' 'confirm_required' 'run Query (plan) first and pass its confirmToken'; exit 1
  }
  $destDir = Split-Path -Parent $meta.dest
  if ($destDir -and -not (Test-Path $destDir)) { New-Item -ItemType Directory -Force -Path $destDir | Out-Null }
  $tmpDest = $meta.dest + '.bridge-tmp'
  $out = [IO.File]::Create($tmpDest)
  try {
    for ($i = 0; $i -lt $count; $i++) {
      $bytes = [IO.File]::ReadAllBytes((Join-Path $stage ("chunk-{0:D6}" -f $i)))
      $out.Write($bytes, 0, $bytes.Length)
    }
  } finally { $out.Close() }
  $hash = (Get-FileHash -LiteralPath $tmpDest -Algorithm SHA256).Hash.ToLower()
  if ($hash -ne $meta.sha256.ToLower()) {
    Remove-Item -LiteralPath $tmpDest -Force
    Write-Audit 'recv' 'Finalize' @{dest=$meta.dest} 'error:sha256_mismatch'
    Out-Json ([ordered]@{tool='recv'; version=$Version; ok=$false; error='sha256_mismatch';
      expected=$meta.sha256; actual=$hash}); exit 1
  }
  Move-Item -LiteralPath $tmpDest -Destination $meta.dest -Force
  Remove-Item -LiteralPath $stage -Recurse -Force
  Write-Audit 'recv' 'Finalize' @{dest=$meta.dest; size=$meta.size} 'ok:written'
  Out-Json ([ordered]@{tool='recv'; version=$Version; ok=$true; dest=$meta.dest;
    size=$meta.size; sha256=$hash})
  exit 0
}
