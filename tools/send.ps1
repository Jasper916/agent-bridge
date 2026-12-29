# agent-bridge send v2.2.0 - split a file into staging chunks for pull.
# Source must be inside config readRoots. Returns per-chunk SHA256 list so
# the pulling side can verify each chunk and re-fetch only bad ones.
# Modes: Split | Hash (sha/size only, incremental skip check) |
#        Cleanup (staging only) | SelfTest
param(
  [Parameter(Mandatory=$true)][ValidateSet('Split','Hash','Cleanup','SelfTest')][string]$Mode,
  [string]$Path = '',
  [string]$Id = '',
  [int]$ChunkSize = 131072,
  [int]$Compress = 0
)
. (Join-Path $PSScriptRoot 'common.ps1')
$Version = $script:BridgeVersion
$ErrorActionPreference = 'Stop'
trap { Write-Audit 'send' $Mode @{} 'error:internal_error'
  Out-Error 'send' 'internal_error' $_.Exception.Message; exit 1 }
if ($Mode -eq 'SelfTest') { Out-SelfTest 'send' }
$cfg = Get-BridgeConfig
if (-not $cfg) {
  Write-Audit 'send' $Mode @{} 'error:config_missing'
  Out-Error 'send' 'config_missing' 'config.json missing/invalid next to tools (roots must be absolute paths)'; exit 1
}
if ($ChunkSize -lt 1024 -or $ChunkSize -gt 16777216) {
  Write-Audit 'send' $Mode @{} 'denied:bad_params'
  Out-Error 'send' 'bad_params' 'ChunkSize must be 1024..16777216'; exit 1
}
$stageRoot = Join-Path $PSScriptRoot '.staging'

if ($Mode -eq 'Cleanup') {
  if ($Id -notmatch '^[0-9a-f]{64}\z') {
    Write-Audit 'send' 'Cleanup' @{} 'denied:bad_id'
    Out-Error 'send' 'bad_id' 'id must be a sha256 hex string'; exit 1
  }
  $stage = Join-Path $stageRoot $Id
  # Never clean through a link: a junction at the .staging root
  # would aim the recursive delete at its target; a link at <id> or
  # inside it is removed link-only by Remove-StagingTree, which
  # re-checks for links immediately before recursing.
  if (Test-ReparsePoint $stageRoot) {
    Write-Audit 'send' 'Cleanup' @{id=$Id} 'denied:staging_link'
    Out-Error 'send' 'staging_link' 'staging root is a symlink/junction; refusing to clean through it (remove the link manually)'; exit 1
  }
  $cleaned = Remove-StagingTree $stage
  if (-not $cleaned) {
    Write-Audit 'send' 'Cleanup' @{id=$Id} 'error:staging_link_left'
    Out-Error 'send' 'staging_link_left' 'staging cleanup refused to recurse through a symlink/junction; leftover remains for manual removal'; exit 1
  }
  Write-Audit 'send' 'Cleanup' @{id=$Id} 'ok'
  Out-Json ([ordered]@{tool='send'; version=$Version; ok=$true; cleaned=$Id})
  exit 0
}

if (-not (Test-PathAllowed $Path $cfg.readRoots)) {
  Write-Audit 'send' 'Split' @{path=$Path} 'denied:not_allowlisted'
  Out-Error 'send' 'not_allowlisted' "path is outside readRoots: $Path"; exit 1
}
$item = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
if (-not $item) {
  Write-Audit 'send' 'Split' @{path=$Path} 'error:not_found'
  Out-Error 'send' 'not_found' "not found: $Path"; exit 1
}
if ($item.PSIsContainer) {
  Write-Audit 'send' 'Split' @{path=$Path} 'error:is_directory'
  Out-Error 'send' 'is_directory' 'path is a directory, not a file'; exit 1
}
$hash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLower()
if ($Mode -eq 'Hash') {
  Write-Audit 'send' 'Hash' @{path=$item.FullName; size=$item.Length} 'ok'
  Out-Json ([ordered]@{tool='send'; version=$Version; ok=$true;
    path=$item.FullName; size=$item.Length; sha256=$hash})
  exit 0
}
# Compression: gzip whole file into staging when it clearly pays
# (>=64KB, not an already-compressed extension, payload <90% of orig).
# Payload chunks/hash are what crosses the link; origSize/origSha256 let
# the driver decompress with an exact-size bomb cap and verify.
$encoding = 'none'; $origSize = $item.Length; $origHash = $hash
$srcPath = $item.FullName; $srcLen = $item.Length
$incompressible = @('.zip','.gz','.tgz','.bz2','.xz','.7z','.rar','.zst','.lz4',
  '.jpg','.jpeg','.png','.gif','.webp','.mp3','.mp4','.mkv','.avi','.mov',
  '.pdf','.docx','.xlsx','.pptx','.jar','.whl')
if ($Compress -eq 1 -and $item.Length -ge 65536 -and
    $incompressible -notcontains $item.Extension.ToLower()) {
  $gzStage = Join-Path $stageRoot $hash
  if (-not (Test-StagingLinkFree $stageRoot $gzStage)) {
    Write-Audit 'send' 'Split' @{path=$Path} 'denied:staging_link'
    Out-Error 'send' 'staging_link' 'staging root/dir or a file inside it is a symlink/junction; refusing to write through it (remove the link and re-run)'; exit 1
  }
  New-Item -ItemType Directory -Force -Path $gzStage | Out-Null
  $gzPath = Join-Path $gzStage 'payload.gz'
  if (Test-ReparsePoint $gzPath) {
    Write-Audit 'send' 'Split' @{path=$Path} 'denied:staging_link'
    Out-Error 'send' 'staging_link' 'staging payload.gz is a symlink/junction; refusing to write through it'; exit 1
  }
  $rawIn = [IO.File]::OpenRead($item.FullName)
  $rawOut = [IO.File]::Create($gzPath)
  $gz = New-Object IO.Compression.GZipStream($rawOut, [IO.Compression.CompressionMode]::Compress)
  try { $rawIn.CopyTo($gz) } finally { $gz.Close(); $rawOut.Close(); $rawIn.Close() }
  $gzLen = (Get-Item -LiteralPath $gzPath).Length
  if ($gzLen -lt $item.Length * 0.9) {
    $encoding = 'gzip'; $srcPath = $gzPath; $srcLen = $gzLen
    $hash = (Get-FileHash -LiteralPath $gzPath -Algorithm SHA256).Hash.ToLower()
  } else {
    if (Test-ReparsePoint $gzPath) { Remove-LinkOnly $gzPath }
    else { Remove-Item -LiteralPath $gzPath -Force -ErrorAction SilentlyContinue }
  }
}
$count = if ($srcLen -eq 0) { 0 } else { [math]::Ceiling($srcLen / $ChunkSize) }
if ($count -gt 999999) {
  # chunk-%06d naming / recv existing-check cap; see recv.ps1.
  Write-Audit 'send' 'Split' @{path=$Path; size=$srcLen} 'denied:too_many_chunks'
  Out-Error 'send' 'too_many_chunks' 'file needs more than 999999 chunks at this ChunkSize; use a larger ChunkSize'; exit 1
}
$count = [int]$count
$stage = Join-Path $stageRoot $hash
# Chunk writes follow links: refuse if the staging root, the <id>
# dir, or any existing entry inside it (chunk-*/payload.gz) is a
# reparse point, before creating or overwriting anything.
if (-not (Test-StagingLinkFree $stageRoot $stage)) {
  Write-Audit 'send' 'Split' @{path=$Path} 'denied:staging_link'
  Out-Error 'send' 'staging_link' 'staging root/dir or a file inside it is a symlink/junction; refusing to write through it (remove the link and re-run)'; exit 1
}
New-Item -ItemType Directory -Force -Path $stage | Out-Null
if (-not (Test-StagingLinkFree $stageRoot $stage)) {
  Write-Audit 'send' 'Split' @{path=$Path} 'denied:staging_link'
  Out-Error 'send' 'staging_link' 'staging became a symlink/junction during setup; refusing'; exit 1
}
$chunkHashes = @()
$fs = [IO.File]::OpenRead($srcPath)
$sha256 = [Security.Cryptography.SHA256]::Create()
try {
  for ($i = 0; $i -lt $count; $i++) {
    $len = [int][math]::Min([long]$ChunkSize, $srcLen - [long]$i * $ChunkSize)
    $buf = New-Object byte[] $len
    $read = 0
    while ($read -lt $len) { $n = $fs.Read($buf, $read, $len - $read); if ($n -le 0) { break }; $read += $n }
    if ($read -ne $len) {
      # Source shrank mid-split: never pad with zeros and call it a chunk.
      Write-Audit 'send' 'Split' @{path=$item.FullName} 'error:source_changed'
      Out-Error 'send' 'source_changed' 'source file changed size during Split; re-run'; exit 1
    }
    $cpath = Join-Path $stage ("chunk-{0:D6}" -f $i)
    if (Test-ReparsePoint $cpath) {
      Write-Audit 'send' 'Split' @{path=$item.FullName} 'denied:staging_link'
      Out-Error 'send' 'staging_link' "staging chunk $i is a symlink/junction; refusing to write through it"; exit 1
    }
    [IO.File]::WriteAllBytes($cpath, $buf)
    # Hash the in-memory buffer instead of re-reading the chunk file.
    $chunkHashes += ([BitConverter]::ToString($sha256.ComputeHash($buf)) -replace '-', '').ToLower()
  }
} finally { $fs.Close(); $sha256.Dispose() }
# Staging now holds a full copy of the source until Cleanup; the driver
# cleans up after a verified pull, abandoned pulls leave the copy behind
# (documented in README - delete .staging/<sha> manually if needed).
if ($encoding -eq 'gzip') {
  # Chunks now hold the payload; drop the intermediate .gz (its staging
  # dir is keyed by the ORIGINAL hash, Cleanup only knows the payload id).
  if (Test-ReparsePoint $srcPath) { Remove-LinkOnly $srcPath }
  else { Remove-Item -LiteralPath $srcPath -Force -ErrorAction SilentlyContinue }
  $gzParent = Split-Path -Parent $srcPath
  if (Test-ReparsePoint $gzParent) { Remove-LinkOnly $gzParent }
  else { Remove-Item -LiteralPath $gzParent -Force -ErrorAction SilentlyContinue }
}
Write-Audit 'send' 'Split' @{path=$item.FullName; size=$srcLen; encoding=$encoding} 'ok'
Out-Json ([ordered]@{tool='send'; version=$Version; ok=$true; path=$item.FullName;
  size=$srcLen; chunkSize=$ChunkSize; chunks=$count; sha256=$hash;
  encoding=$encoding; origSize=$origSize; origSha256=$origHash;
  chunkHashes=$chunkHashes})
