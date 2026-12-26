# agent-bridge recv v2.1.3 - chunked resumable receiver (push target).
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
  [string]$ChunkHashesFile = '',
  [string]$ConfirmToken = ''
)
. (Join-Path $PSScriptRoot 'common.ps1')
$Version = $script:BridgeVersion
$ErrorActionPreference = 'Stop'
trap { Write-Audit 'recv' $Mode @{} 'error:internal_error'
  Out-Error 'recv' 'internal_error' $_.Exception.Message; exit 1 }
if ($Mode -eq 'SelfTest') { Out-SelfTest 'recv' }
$cfg = Get-BridgeConfig
if (-not $cfg) {
  Write-Audit 'recv' $Mode @{} 'error:config_missing'
  Out-Error 'recv' 'config_missing' 'config.json missing/invalid next to tools (roots must be absolute paths)'; exit 1
}
# Id becomes a staging directory name and Finalize recursively deletes it,
# so it must be exactly a lowercase sha256 hex string (\z, not $, so a
# trailing newline cannot sneak past). Anything else - empty, .. segments,
# separators - is refused before any path is built from it.
if ($Id -notmatch '^[0-9a-f]{64}\z') {
  Write-Audit 'recv' $Mode @{} 'denied:bad_id'
  Out-Error 'recv' 'bad_id' 'id must be a sha256 hex string'; exit 1
}
$stageRoot = Join-Path $PSScriptRoot '.staging'
$stage = Join-Path $stageRoot $Id

function Get-ChunkCount([long]$size,[int]$cs) { if ($size -eq 0) { 0 } else { [int][math]::Ceiling($size / $cs) } }
function Test-TransferParams([long]$size,[int]$cs,[string]$sha) {
  # Shared Query/Finalize(meta) validation. ChunkSize is capped so a
  # bogus meta cannot make Finalize allocate unbounded buffers.
  # Chunk count cap: chunk names are chunk-%06d and Get-Existing only
  # recognises 6 digits, so >999999 chunks could never finalize; refuse
  # up front instead of after a multi-GB transfer. The cap also keeps
  # Get-ChunkCount's [int] cast from overflowing on a huge Size.
  return ($size -ge 0 -and $cs -ge 1024 -and $cs -le 16777216 -and
          $sha -match '^[0-9a-f]{64}\z' -and $size -le ([long]999999 * $cs))
}
function Get-Existing($meta) {
  if (-not (Test-Path $stage)) { return @() }
  $hashes = @($meta.chunkHashes)
  $count = Get-ChunkCount ([long]$meta.size) ([int]$meta.chunkSize)
  # No registered hashes => nothing counts as existing. (Length-only
  # "existing" would let a corrupted chunk through to Finalize; the
  # plan-only first Query reports existing=[] until hashes arrive.)
  if ($count -gt 0 -and $hashes.Count -ne $count) { return @() }
  @(Get-ChildItem $stage -Filter 'chunk-*' -File -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match '^chunk-(\d{6})\z' } |
    Where-Object {
      $idx = [int]($_.Name -replace 'chunk-','')
      if ($idx -ge $count) { return $false }
      $expect = [math]::Min([long]$meta.chunkSize, [long]$meta.size - [long]$idx * $meta.chunkSize)
      if ($_.Length -ne $expect) { return $false }
      $h = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLower()
      return ($h -eq ([string]$hashes[$idx]).ToLower())
    } |
    ForEach-Object { [int]($_.Name -replace 'chunk-','') } | Sort-Object)
}

if ($Mode -eq 'Query') {
  if (-not (Test-PathAllowed $Dest $cfg.writeRoots)) {
    Write-Audit 'recv' 'Query' @{dest=$Dest; size=$Size} 'denied:not_allowlisted'
    Out-Error 'recv' 'not_allowlisted' "dest is outside writeRoots: $Dest"; exit 1
  }
  if (-not (Test-TransferParams $Size $ChunkSize $Sha256) -or $Id -ne $Sha256) {
    Write-Audit 'recv' 'Query' @{dest=$Dest; size=$Size} 'denied:bad_params'
    Out-Error 'recv' 'bad_params' 'need Size>=0, 1024<=ChunkSize<=16777216, at most 999999 chunks, Sha256 hex64, Id == Sha256'; exit 1
  }
  $destItem = Get-Item -LiteralPath $Dest -ErrorAction SilentlyContinue
  if ($destItem -and $destItem.PSIsContainer) {
    Write-Audit 'recv' 'Query' @{dest=$Dest} 'denied:is_directory'
    Out-Error 'recv' 'is_directory' "dest is an existing directory: $Dest"; exit 1
  }
  New-Item -ItemType Directory -Force -Path $stage | Out-Null
  # Chunk hashes arrive either inline (-ChunkHashes, small files / manual
  # use) or as a staging file (-ChunkHashesFile chunk-hashes.txt, the
  # driver's path: inline hashes blow the Windows command-line limit at
  # ~24MB payload). The file name is fixed inside this Id's staging dir.
  $hashList = @()
  if ($ChunkHashesFile) {
    if ($ChunkHashesFile -ne 'chunk-hashes.txt' -or
        -not (Test-Path -LiteralPath (Join-Path $stage 'chunk-hashes.txt'))) {
      Write-Audit 'recv' 'Query' @{dest=$Dest} 'denied:bad_hashes_file'
      Out-Error 'recv' 'bad_hashes_file' 'chunk hashes file must be chunk-hashes.txt inside staging'; exit 1
    }
    $hashList = @(Get-Content -LiteralPath (Join-Path $stage 'chunk-hashes.txt') |
      Where-Object { $_ -match '\S' } | ForEach-Object { $_.Trim().ToLower() })
  } elseif ($ChunkHashes) {
    $hashList = @(($ChunkHashes -split ',') | ForEach-Object { $_.Trim().ToLower() })
  }
  $count = Get-ChunkCount $Size $ChunkSize
  $hashesOk = ($hashList.Count -eq 0 -and $count -gt 0) -or
    ($hashList.Count -eq $count -and
     -not @($hashList | Where-Object { $_ -notmatch '^[0-9a-f]{64}\z' }).Count)
  if (-not $hashesOk) {
    Write-Audit 'recv' 'Query' @{dest=$Dest; size=$Size} 'denied:bad_chunk_hashes'
    Out-Error 'recv' 'bad_chunk_hashes' "chunk hash count/format mismatch (need $count hex64 hashes, or none for plan-only)"; exit 1
  }
  $meta = @{dest=$Dest; size=$Size; chunkSize=$ChunkSize; sha256=$Sha256;
            chunkHashes=$hashList; version=$Version}
  Write-Utf8NoBom (Join-Path $stage 'meta.json') `
    ($meta | ConvertTo-Json -Compress -Depth 4)
  $existing = @(Get-Existing ([pscustomobject]$meta))
  $overwrite = [bool]$destItem
  # Token binds the plan: size + content hash + overwrite flag. If the
  # destination appears/disappears after planning, Finalize refuses and
  # the caller must re-plan (re-surface to a human if now overwriting).
  $token = New-ConfirmToken 'write' $Dest "$Size|$Sha256|$overwrite"
  Write-Audit 'recv' 'Query' @{dest=$Dest; size=$Size; overwrite=$overwrite} "ok:existing=$($existing.Count)"
  Out-Json ([ordered]@{tool='recv'; version=$Version; ok=$true; id=$Id;
    chunks=$count; existing=$existing; hashesRegistered=($hashList.Count -eq $count);
    overwrite=$overwrite; confirmToken=$token})
  exit 0
}

if ($Mode -eq 'Finalize') {
  if (-not (Test-Path (Join-Path $stage 'meta.json'))) {
    Write-Audit 'recv' 'Finalize' @{id=$Id} 'error:no_plan'
    Out-Error 'recv' 'no_plan' 'no Query plan found for this id (already finalized?)'; exit 1
  }
  try { $meta = Get-Content -LiteralPath (Join-Path $stage 'meta.json') -Raw -Encoding UTF8 | ConvertFrom-Json }
  catch {
    Write-Audit 'recv' 'Finalize' @{id=$Id} 'error:bad_plan'
    Out-Error 'recv' 'bad_plan' 'staging meta.json is unreadable; re-run Query'; exit 1
  }
  if (-not (Test-PathAllowed $meta.dest $cfg.writeRoots)) {
    Write-Audit 'recv' 'Finalize' @{dest=$meta.dest} 'denied:not_allowlisted'
    Out-Error 'recv' 'not_allowlisted' "dest is outside writeRoots: $($meta.dest)"; exit 1
  }
  $metaSize = -1L; $metaCs = 0
  try { $metaSize = [long]$meta.size; $metaCs = [int]$meta.chunkSize } catch { }
  if (-not (Test-TransferParams $metaSize $metaCs ([string]$meta.sha256)) -or
      $Id -ne [string]$meta.sha256) {
    Write-Audit 'recv' 'Finalize' @{dest=$meta.dest} 'denied:bad_plan'
    Out-Error 'recv' 'bad_plan' 'staging meta.json failed validation; re-run Query'; exit 1
  }
  $destItem = Get-Item -LiteralPath $meta.dest -ErrorAction SilentlyContinue
  if ($destItem -and $destItem.PSIsContainer) {
    Write-Audit 'recv' 'Finalize' @{dest=$meta.dest} 'denied:is_directory'
    Out-Error 'recv' 'is_directory' "dest is an existing directory: $($meta.dest)"; exit 1
  }
  $count = Get-ChunkCount $meta.size $meta.chunkSize
  $existing = @(Get-Existing $meta)
  if ($existing.Count -ne $count) {
    Write-Audit 'recv' 'Finalize' @{dest=$meta.dest} "error:missing_chunks $($existing.Count)/$count"
    Out-Json ([ordered]@{tool='recv'; version=$Version; ok=$false; error='missing_chunks';
      have=$existing.Count; need=$count}); exit 1
  }
  $destDir = Split-Path -Parent $meta.dest
  if ($destDir -and -not (Test-Path $destDir)) { New-Item -ItemType Directory -Force -Path $destDir | Out-Null }
  # Assemble to a unique temp sibling first and verify the whole-file
  # hash BEFORE consuming the token or touching the destination: a
  # predictable '<dest>.bridge-tmp' would truncate a pre-existing file
  # of that name, and consuming the token before assembly would burn
  # the plan on any mid-assembly failure.
  $tmpDest = $meta.dest + '.bridge-tmp-' + [guid]::NewGuid().ToString('N').Substring(0,8)
  try {
    $out = [IO.File]::Create($tmpDest)
    try {
      for ($i = 0; $i -lt $count; $i++) {
        $bytes = [IO.File]::ReadAllBytes((Join-Path $stage ("chunk-{0:D6}" -f $i)))
        $out.Write($bytes, 0, $bytes.Length)
      }
    } finally { $out.Close() }
    $hash = (Get-FileHash -LiteralPath $tmpDest -Algorithm SHA256).Hash.ToLower()
    if ($hash -ne ([string]$meta.sha256).ToLower()) {
      Write-Audit 'recv' 'Finalize' @{dest=$meta.dest} 'error:sha256_mismatch'
      Out-Json ([ordered]@{tool='recv'; version=$Version; ok=$false; error='sha256_mismatch';
        expected=$meta.sha256; actual=$hash}); exit 1
    }
    $overwriteNow = [bool](Get-Item -LiteralPath $meta.dest -ErrorAction SilentlyContinue)
    if (-not (Test-ConfirmToken $ConfirmToken 'write' $meta.dest `
        "$($meta.size)|$($meta.sha256)|$overwriteNow")) {
      Write-Audit 'recv' 'Finalize' @{dest=$meta.dest} 'denied:confirm_required'
      Out-Error 'recv' 'confirm_required' 'token missing/expired, or plan changed since Query (dest appeared/disappeared); re-run Query and re-confirm overwrite with a human if needed'; exit 1
    }
    Move-Item -LiteralPath $tmpDest -Destination $meta.dest -Force
  } catch {
    Write-Audit 'recv' 'Finalize' @{dest=$meta.dest} 'error:finalize_failed'
    Out-Error 'recv' 'finalize_failed' $_.Exception.Message; exit 1
  } finally {
    Remove-Item -LiteralPath $tmpDest -Force -ErrorAction SilentlyContinue
  }
  Remove-Item -LiteralPath $stage -Recurse -Force
  Write-Audit 'recv' 'Finalize' @{dest=$meta.dest; size=$meta.size} 'ok:written'
  Out-Json ([ordered]@{tool='recv'; version=$Version; ok=$true; dest=$meta.dest;
    size=$meta.size; sha256=$hash})
  exit 0
}
