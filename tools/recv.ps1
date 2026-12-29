# agent-bridge recv v2.2.0 - chunked resumable receiver (push target).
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
  [ValidateSet('none','gzip')][string]$Encoding = 'none',
  [long]$OrigSize = -1,
  [string]$OrigSha256 = '',
  [string]$ConfirmToken = '',
  [string]$GrantToken = ''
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
  @(Get-ChildItem $stage -Filter 'chunk-*' -File -Force -ErrorAction SilentlyContinue |
    Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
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
  # Encoding contract: plain => Id == Sha256 (payload is the file).
  # gzip => -Size/-Sha256 describe the compressed payload, Id ==
  # -OrigSha256 and -OrigSize is the exact size Finalize must reproduce
  # (bomb cap: decompression aborts past OrigSize, hash verifies after).
  $encOk = if ($Encoding -eq 'gzip') {
    ($Id -eq $OrigSha256 -and $OrigSize -ge 0 -and
     $OrigSize -le ([long]999999 * $ChunkSize) -and $Size -le $OrigSize)
  } else { ($Id -eq $Sha256) }
  if (-not (Test-TransferParams $Size $ChunkSize $Sha256) -or -not $encOk) {
    Write-Audit 'recv' 'Query' @{dest=$Dest; size=$Size} 'denied:bad_params'
    Out-Error 'recv' 'bad_params' 'need Size>=0, 1024<=ChunkSize<=16777216, at most 999999 chunks, Sha256 hex64, Id == Sha256 (plain) or Id == OrigSha256 with 0<=Size<=OrigSize (gzip)'; exit 1
  }
  if ($Encoding -eq 'none') { $OrigSize = $Size; $OrigSha256 = $Sha256 }
  $destItem = Get-Item -LiteralPath $Dest -ErrorAction SilentlyContinue
  if ($destItem -and $destItem.PSIsContainer) {
    Write-Audit 'recv' 'Query' @{dest=$Dest} 'denied:is_directory'
    Out-Error 'recv' 'is_directory' "dest is an existing directory: $Dest"; exit 1
  }
  # Staging link guard: .staging root, the <id> dir, and anything
  # already inside it (chunk-*/meta.json/chunk-hashes*) must not be
  # a reparse point - meta/hashes writes and the driver's chunk scp
  # follow links and would land outside staging. Refuse before
  # creating or writing anything; the operator removes the link.
  if (-not (Test-StagingLinkFree $stageRoot $stage)) {
    Write-Audit 'recv' 'Query' @{dest=$Dest} 'denied:staging_link'
    Out-Error 'recv' 'staging_link' 'staging root/dir or a file inside it is a symlink/junction; refusing to write through it (remove the link and re-run)'; exit 1
  }
  New-Item -ItemType Directory -Force -Path $stage | Out-Null
  if (-not (Test-StagingLinkFree $stageRoot $stage)) {
    Write-Audit 'recv' 'Query' @{dest=$Dest} 'denied:staging_link'
    Out-Error 'recv' 'staging_link' 'staging became a symlink/junction during setup; refusing'; exit 1
  }
  # Chunk hashes arrive either inline (-ChunkHashes, small files / manual
  # use) or as a staging file (-ChunkHashesFile chunk-hashes.txt, the
  # driver's path: inline hashes blow the Windows command-line limit at
  # ~24MB payload). The file name is fixed inside this Id's staging dir.
  $hashList = @()
  if ($ChunkHashesFile) {
    # Two fixed names only (no caller-chosen path ever reaches the FS):
    # 'chunk-hashes.txt' inside this Id's staging dir (two-Query flow),
    # or 'chunk-hashes-<Id>-<Sha256>.txt' in the staging root (merged plan: the
    # driver drops hashes before the single Query creates the stage dir;
    # Query consumes it into the stage dir). A reparse point at either
    # location is refused, so a planted link cannot redirect the read.
    $hashesPath = $null
    if ($ChunkHashesFile -eq 'chunk-hashes.txt') {
      $hashesPath = Join-Path $stage 'chunk-hashes.txt'
    } elseif ($ChunkHashesFile -match "^chunk-hashes-$Id-$Sha256-[0-9a-f]{16}\.txt\z") {
      $hashesPath = Join-Path $stageRoot $ChunkHashesFile
    }
    $hashesItem = if ($hashesPath) {
      Get-Item -LiteralPath $hashesPath -ErrorAction SilentlyContinue }
    if (-not $hashesItem -or $hashesItem.PSIsContainer -or
        ($hashesItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
      Write-Audit 'recv' 'Query' @{dest=$Dest} 'denied:bad_hashes_file'
      Out-Error 'recv' 'bad_hashes_file' 'chunk hashes file must be chunk-hashes.txt in staging or chunk-hashes-<id>-<payloadSha>.txt in staging root (regular file, no links)'; exit 1
    }
    $hashList = @(Get-Content -LiteralPath $hashesPath |
      Where-Object { $_ -match '\S' } | ForEach-Object { $_.Trim().ToLower() })
    if ($ChunkHashesFile -ne 'chunk-hashes.txt') {
      Move-Item -LiteralPath $hashesPath `
        -Destination (Join-Path $stage 'chunk-hashes.txt') -Force
    }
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
            encoding=$Encoding; origSize=$OrigSize; origSha256=$OrigSha256;
            chunkHashes=$hashList; version=$Version}
  Write-Utf8NoBom (Join-Path $stage 'meta.json') `
    ($meta | ConvertTo-Json -Compress -Depth 4)
  $existing = @(Get-Existing ([pscustomobject]$meta))
  $overwrite = [bool]$destItem
  # Token binds the plan: size + content hash + overwrite flag. If the
  # destination appears/disappears after planning, Finalize refuses and
  # the caller must re-plan (re-surface to a human if now overwriting).
  $token = New-ConfirmToken 'write' $Dest "$OrigSize|$OrigSha256|$overwrite"
  $destSha = $null
  if ($destItem -and -not $destItem.PSIsContainer -and $destItem.Length -eq $OrigSize) {
    $destSha = (Get-FileHash -LiteralPath $Dest -Algorithm SHA256).Hash.ToLower()
  }
  Write-Audit 'recv' 'Query' @{dest=$Dest; size=$Size; overwrite=$overwrite} "ok:existing=$($existing.Count)"
  Out-Json (Add-ConfigWarnings ([ordered]@{tool='recv'; version=$Version; ok=$true; id=$Id;
    chunks=$count; existing=$existing; hashesRegistered=($hashList.Count -eq $count);
    overwrite=$overwrite; destSha256=$destSha; confirmToken=$token}) $cfg)
  exit 0
}

if ($Mode -eq 'Finalize') {
  # Same staging link guard as Query, before meta/chunks are read:
  # a link planted after Query must not redirect assembly reads or
  # the post-write recursive cleanup outside staging.
  if (-not (Test-StagingLinkFree $stageRoot $stage)) {
    Write-Audit 'recv' 'Finalize' @{id=$Id} 'denied:staging_link'
    Out-Error 'recv' 'staging_link' 'staging root/dir or a file inside it is a symlink/junction; refusing to read or clean through it (remove the link and re-run Query)'; exit 1
  }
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
  $metaEnc = if ($meta.encoding) { [string]$meta.encoding } else { 'none' }
  $metaOrigSize = $metaSize; $metaOrigSha = [string]$meta.sha256
  if ($metaEnc -eq 'gzip') {
    try { $metaOrigSize = [long]$meta.origSize } catch { $metaOrigSize = -1 }
    $metaOrigSha = [string]$meta.origSha256
  }
  $metaEncOk = ($metaEnc -in @('none','gzip')) -and
    ($Id -eq $metaOrigSha) -and ($metaOrigSha -match '^[0-9a-f]{64}\z') -and
    ($metaOrigSize -ge 0) -and ($metaOrigSize -le ([long]999999 * $metaCs)) -and
    ($metaSize -le $metaOrigSize)
  if (-not (Test-TransferParams $metaSize $metaCs ([string]$meta.sha256)) -or
      -not $metaEncOk) {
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
        $chunkPath = Join-Path $stage ("chunk-{0:D6}" -f $i)
        if (Test-ReparsePoint $chunkPath) {
          throw "staging chunk $i is a symlink/junction; refusing to read through it"
        }
        $bytes = [IO.File]::ReadAllBytes($chunkPath)
        $out.Write($bytes, 0, $bytes.Length)
      }
    } finally { $out.Close() }
    $hash = (Get-FileHash -LiteralPath $tmpDest -Algorithm SHA256).Hash.ToLower()
    if ($hash -ne ([string]$meta.sha256).ToLower()) {
      Write-Audit 'recv' 'Finalize' @{dest=$meta.dest} 'error:sha256_mismatch'
      Out-Json ([ordered]@{tool='recv'; version=$Version; ok=$false; error='sha256_mismatch';
        expected=$meta.sha256; actual=$hash}); exit 1
    }
    if ($metaEnc -eq 'gzip') {
      # Decompress assembled payload with exact-size bomb cap, then
      # verify the ORIGINAL hash; only then may dest be replaced.
      $plainDest = $tmpDest + '.plain'
      try {
        $rawIn = [IO.File]::OpenRead($tmpDest)
        $gz = New-Object IO.Compression.GZipStream($rawIn, [IO.Compression.CompressionMode]::Decompress)
        $plainOut = [IO.File]::Create($plainDest)
        $buf = New-Object byte[] 1048576; $written = 0L
        try {
          while (($r = $gz.Read($buf, 0, $buf.Length)) -gt 0) {
            $written += $r
            if ($written -gt $metaOrigSize) { throw 'decompressed output exceeds claimed original size (bomb cap)' }
            $plainOut.Write($buf, 0, $r)
          }
        } finally { $plainOut.Close(); $gz.Close(); $rawIn.Close() }
        if ($written -ne $metaOrigSize) { throw "decompressed size $written != claimed $metaOrigSize" }
        $hash = (Get-FileHash -LiteralPath $plainDest -Algorithm SHA256).Hash.ToLower()
        if ($hash -ne $metaOrigSha.ToLower()) {
          Write-Audit 'recv' 'Finalize' @{dest=$meta.dest} 'error:sha256_mismatch'
          Out-Json ([ordered]@{tool='recv'; version=$Version; ok=$false; error='sha256_mismatch';
            expected=$metaOrigSha; actual=$hash}); exit 1
        }
        Move-Item -LiteralPath $plainDest -Destination $tmpDest -Force
      } finally {
        Remove-Item -LiteralPath $plainDest -Force -ErrorAction SilentlyContinue
      }
    }
    $overwriteNow = [bool](Get-Item -LiteralPath $meta.dest -ErrorAction SilentlyContinue)
    # Grant OUTER quota + confirmToken INNER confirmation (see
    # fileops.ps1). Checked here, after assembly+hash verify, so a
    # failed transfer never burns grant quota; consumed immediately
    # before the dest replace.
    $grantPeek = $null
    if ($GrantToken -or $cfg.grantMode -eq 'required') {
      $grantPeek = Test-GrantUse $GrantToken 'write' $meta.dest $false
      if (-not $grantPeek.ok) {
        Write-AuditDenied 'recv' 'Finalize' @{dest=$meta.dest} $grantPeek.code
        Out-Error 'recv' $grantPeek.code 'grant missing/invalid/expired/exceeded or dest out of grant scope; issue a grant via grant.ps1 (do not auto-retry human-denied approvals)'; exit 1
      }
    }
    # Out-of-band approval only for overwrite (new-file writes are not
    # high-risk). Before token consumption; denial burns nothing.
    $approval = @{ ok=$true; mode=[string]$cfg.approvalMode;
                   decision='not_required'; wechatNotify=$false }
    if ($overwriteNow) {
      $approval = Invoke-OutOfBandApproval 'recv' 'overwrite' $meta.dest `
        "$metaOrigSize|$metaOrigSha|$overwriteNow" `
        "覆盖文件：$($meta.dest)，新内容 $metaOrigSize 字节" $cfg
      if (-not $approval.ok) {
        Out-Json ([ordered]@{tool='recv'; version=$Version; ok=$false;
          error=$approval.code; wechatNotify=[bool]$approval.wechatNotify;
          message='out-of-band approval not granted; do not auto-retry or re-prompt a human denial'})
        exit 1
      }
      # TOCTOU re-verify overwrite state still matches approved plan.
      $overwriteAfter = [bool](Get-Item -LiteralPath $meta.dest -ErrorAction SilentlyContinue)
      if ($overwriteAfter -ne $overwriteNow) {
        Write-Audit 'recv' 'Finalize' @{dest=$meta.dest} 'denied:plan_changed'
        Out-Error 'recv' 'plan_changed' 'dest changed after approval; re-run Query'; exit 1
      }
    }
    $needInner = (-not $grantPeek) -or $grantPeek.approvalMode -eq 'each' -or $grantPeek.uses -eq 0
    if ($needInner -and -not (Test-ConfirmToken $ConfirmToken 'write' $meta.dest `
        "$metaOrigSize|$metaOrigSha|$overwriteNow")) {
      Write-Audit 'recv' 'Finalize' @{dest=$meta.dest} 'denied:confirm_required'
      Out-Error 'recv' 'confirm_required' 'token missing/expired, or plan changed since Query (dest appeared/disappeared); re-run Query and re-confirm overwrite with a human if needed'; exit 1
    }
    if ($grantPeek) {
      $grantUse = Test-GrantUse $GrantToken 'write' $meta.dest $true
      if (-not $grantUse.ok) {
        Write-AuditDenied 'recv' 'Finalize' @{dest=$meta.dest} $grantUse.code
        Out-Error 'recv' $grantUse.code 'grant quota consumed by a parallel use or expired; re-run Query'; exit 1
      }
    }
    Move-Item -LiteralPath $tmpDest -Destination $meta.dest -Force
  } catch {
    Write-Audit 'recv' 'Finalize' @{dest=$meta.dest} 'error:finalize_failed'
    Out-Error 'recv' 'finalize_failed' $_.Exception.Message; exit 1
  } finally {
    Remove-Item -LiteralPath $tmpDest -Force -ErrorAction SilentlyContinue
  }
  # Cleanup never recurses through a link: Remove-StagingTree
  # deletes links link-only and re-checks before the recursive
  # delete. The file is already landed and verified, so a cleanup
  # refusal is reported in the receipt, not as a write failure.
  $stagingCleaned = Remove-StagingTree $stage
  $evidence = Get-GitEvidence $meta.dest $cfg
  Write-Audit 'recv' 'Finalize' @{dest=$meta.dest; size=$meta.size;
    evidence=$evidence.status; stagingCleaned=$stagingCleaned} 'ok:written'
  Out-Json (Add-ConfigWarnings ([ordered]@{tool='recv'; version=$Version; ok=$true; dest=$meta.dest;
    size=$metaOrigSize; sha256=$hash; encoding=$metaEnc; evidence=$evidence;
    stagingCleaned=[bool]$stagingCleaned;
    approval=@{mode=$approval.mode; decision=$approval.decision}}) $cfg)
  exit 0
}
