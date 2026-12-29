# agent-bridge common v2.2.0 - config, allowlist, confirm tokens, audit log.
# Requires Windows PowerShell 5.1 (powershell.exe); pwsh 7 is not tested
# (UI Automation / scheduled-task cmdlets differ).
# Dot-sourced by every tool. No personal paths here: all roots come from
# config.json next to the tools (copy config.example.json and edit).
#
# Honest scope: this layer is orchestration discipline / mistake-proofing,
# NOT a security boundary. Whoever holds the SSH key can run arbitrary
# commands as that Windows user and bypass every check below. See README
# "security model" for the threat model and the ForceCommand roadmap item.
$script:BridgeVersion = '2.2.0'
$script:LastAuditOk = $true
$script:ConfigWarningsShown = @{}
[Console]::OutputEncoding = [Text.Encoding]::UTF8

function Get-BridgeConfig {
  # Returns the parsed config, or $null when config.json is missing,
  # unparseable, or structurally invalid (callers report config_missing;
  # the message tells the user to check all three). Roots must be
  # non-empty arrays of ABSOLUTE paths: a relative root would resolve
  # against the sshd session's working directory, and an empty-string
  # root would make an empty target compare equal. Numeric knobs are
  # clamped to sane ranges so a typo cannot rotate the audit log on
  # every call or mint already-expired tokens.
  $path = Join-Path $PSScriptRoot 'config.json'
  if (-not (Test-Path -LiteralPath $path)) { return $null }
  try { $cfg = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json }
  catch { return $null }
  foreach ($field in @('readRoots','writeRoots')) {
    $roots = @($cfg.$field)
    if ($roots.Count -eq 0) { return $null }
    foreach ($r in $roots) {
      if ([string]::IsNullOrWhiteSpace([string]$r) -or
          -not [IO.Path]::IsPathRooted([string]$r)) { return $null }
    }
  }
  $ttl = 600
  try { if ($cfg.confirmTokenTtlSec) { $ttl = [int]$cfg.confirmTokenTtlSec } } catch { }
  if ($ttl -lt 30) { $ttl = 30 }; if ($ttl -gt 86400) { $ttl = 86400 }
  $cfg | Add-Member -NotePropertyName confirmTokenTtlSec -NotePropertyValue $ttl -Force
  $maxBytes = 5MB
  try { if ($cfg.auditMaxBytes) { $maxBytes = [long]$cfg.auditMaxBytes } } catch { }
  if ($maxBytes -lt 65536) { $maxBytes = 65536 }
  $cfg | Add-Member -NotePropertyName auditMaxBytes -NotePropertyValue $maxBytes -Force
  $retention = 30
  try { if ($cfg.auditRetentionDays) { $retention = [int]$cfg.auditRetentionDays } } catch { }
  if ($retention -lt 1) { $retention = 1 }; if ($retention -gt 3650) { $retention = 3650 }
  $cfg | Add-Member -NotePropertyName auditRetentionDays -NotePropertyValue $retention -Force
  # Invalid mode values fail safe (grant/approval -> 'off', evidence
  # -> 'on') so a typo cannot brick writes, but they must NOT fail
  # silently: a misspelled 'required' would otherwise quietly drop
  # the protection the user thought they enabled. Each invalid value
  # is collected into $cfg.configWarnings, echoed once per process on
  # stderr (stdout stays pure JSON), and surfaced in write/delete
  # receipts as configWarnings. The raw value is only echoed when it
  # is a short plain token, so a crafted config cannot inject log
  # lines or leak arbitrary text into stderr/receipts.
  $configWarnings = @()
  $warnMode = {
    param($field, $raw, $fallback, $valid)
    $shown = if ([string]$raw -match '^[A-Za-z0-9_-]{1,32}\z') {
      [string]$raw } else { '<invalid>' }
    return ("$field '$shown' is not one of $($valid -join '/'); " +
      "using '$fallback' (fail-safe) - fix config.json")
  }
  # grantMode: 'off' (default; grant checked only when presented) or
  # 'required' (write/delete refuse without a valid grant).
  $gm = 'off'
  if ($null -ne $cfg.PSObject.Properties['grantMode'] -and
      $null -ne $cfg.grantMode -and [string]$cfg.grantMode -ne '') {
    if ([string]$cfg.grantMode -in @('off','required')) {
      $gm = ([string]$cfg.grantMode).ToLower()
    } else {
      $configWarnings += (& $warnMode 'grantMode' $cfg.grantMode 'off' @('off','required'))
    }
  }
  $cfg | Add-Member -NotePropertyName grantMode -NotePropertyValue $gm -Force
  # evidenceMode: 'on' (default; write/delete receipts carry a Git
  # evidence summary when the target is in a repo) or 'off'.
  # evidenceTimeoutSec bounds the whole collection; evidenceDiffMaxChars
  # caps optional diff body (0 = stat only, the desensitized default;
  # diff bodies can contain secrets, opt in deliberately).
  $em = 'on'
  if ($null -ne $cfg.PSObject.Properties['evidenceMode'] -and
      $null -ne $cfg.evidenceMode -and [string]$cfg.evidenceMode -ne '') {
    if ([string]$cfg.evidenceMode -in @('on','off')) {
      $em = ([string]$cfg.evidenceMode).ToLower()
    } else {
      $configWarnings += (& $warnMode 'evidenceMode' $cfg.evidenceMode 'on' @('on','off'))
    }
  }
  $cfg | Add-Member -NotePropertyName evidenceMode -NotePropertyValue $em -Force
  $eto = 5
  try { if ($cfg.evidenceTimeoutSec) { $eto = [int]$cfg.evidenceTimeoutSec } } catch { }
  if ($eto -lt 1) { $eto = 1 }; if ($eto -gt 30) { $eto = 30 }
  $cfg | Add-Member -NotePropertyName evidenceTimeoutSec -NotePropertyValue $eto -Force
  $edc = 0
  try { if ($null -ne $cfg.evidenceDiffMaxChars) { $edc = [int]$cfg.evidenceDiffMaxChars } } catch { }
  if ($edc -lt 0) { $edc = 0 }; if ($edc -gt 20000) { $edc = 20000 }
  $cfg | Add-Member -NotePropertyName evidenceDiffMaxChars -NotePropertyValue $edc -Force
  # approvalMode (out-of-band approval, stage1 step 4): 'off' default
  # (no behavior change), 'shadow' (audit would-prompt, never prompt),
  # 'required' (desktop popup must approve delete/overwrite; timeout
  # or dispatch failure = refuse). Unknown values fall back to 'off'
  # rather than bricking writes on a typo - shadow first, then required.
  $am = 'off'
  if ($null -ne $cfg.PSObject.Properties['approvalMode'] -and
      $null -ne $cfg.approvalMode -and [string]$cfg.approvalMode -ne '') {
    if ([string]$cfg.approvalMode -in @('off','shadow','required')) {
      $am = ([string]$cfg.approvalMode).ToLower()
    } else {
      $configWarnings += (& $warnMode 'approvalMode' $cfg.approvalMode 'off' @('off','shadow','required'))
    }
  }
  $cfg | Add-Member -NotePropertyName approvalMode -NotePropertyValue $am -Force
  $cfg | Add-Member -NotePropertyName configWarnings `
    -NotePropertyValue @($configWarnings) -Force
  foreach ($w in $configWarnings) {
    if (-not $script:ConfigWarningsShown.ContainsKey($w)) {
      $script:ConfigWarningsShown[$w] = $true
      [Console]::Error.WriteLine("[agent-bridge] config_warning $w")
    }
  }
  $ato = 60
  try { if ($cfg.approvalTimeoutSec) { $ato = [int]$cfg.approvalTimeoutSec } } catch { }
  if ($ato -lt 5) { $ato = 5 }; if ($ato -gt 300) { $ato = 300 }
  $cfg | Add-Member -NotePropertyName approvalTimeoutSec -NotePropertyValue $ato -Force
  return $cfg
}

function Add-ConfigWarnings($receipt, $cfg) {
  # Attach configWarnings to a receipt ordered-hashtable only when
  # non-empty, so the normal receipt shape is unchanged.
  if ($cfg -and @($cfg.configWarnings).Count -gt 0) {
    $receipt['configWarnings'] = @($cfg.configWarnings)
  }
  return $receipt
}

function ConvertTo-NormalPath([string]$p) {
  # '' for empty/invalid input (illegal characters make GetFullPath throw;
  # callers must treat '' as never-allowed, see Test-PathAllowed).
  if ([string]::IsNullOrWhiteSpace($p)) { return '' }
  try { $full = [IO.Path]::GetFullPath($p) } catch { return '' }
  return $full.TrimEnd('\')
}

function Test-PathAllowed([string]$path, $roots) {
  # True when $path equals a root or lives under it (case-insensitive).
  # GetFullPath collapses .. segments first, so lexical traversal cannot
  # escape. Junctions/symlinks inside a root are NOT resolved.
  # Target and roots must be absolute: relative paths resolve against an
  # unpredictable sshd working directory and are refused outright.
  if (-not $roots -or @($roots).Count -eq 0) { return $false }
  if ([string]::IsNullOrWhiteSpace($path) -or
      -not [IO.Path]::IsPathRooted($path)) { return $false }
  $target = ConvertTo-NormalPath $path
  if (-not $target) { return $false }
  foreach ($r in @($roots)) {
    if ([string]::IsNullOrWhiteSpace([string]$r) -or
        -not [IO.Path]::IsPathRooted([string]$r)) { continue }
    $root = ConvertTo-NormalPath ([string]$r)
    if (-not $root) { continue }
    if ($target.Equals($root, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($target.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    # Also accept the host separator so the logic is testable under
    # pwsh on Linux; on Windows this is the same '\' check.
    $sep = [IO.Path]::DirectorySeparatorChar
    if ($target.StartsWith($root + $sep, [StringComparison]::OrdinalIgnoreCase)) { return $true }
  }
  return $false
}

function Write-Utf8NoBom([string]$path, [string]$text) {
  # PS 5.1 Set-Content -Encoding UTF8 writes a BOM, which pollutes the
  # first line of JSONL / strict JSON parsers. Write BOM-less UTF-8.
  [IO.File]::WriteAllText($path, $text, (New-Object Text.UTF8Encoding($false)))
}

function Test-BridgeLogic {
  # Config-independent logic checks shared by every tool's SelfTest.
  # SelfTest proves the script loads and these invariants hold; it does
  # NOT prove config, desktop dispatch, or transfer end-to-end (see
  # docs/setup.md acceptance checklist for the real checks).
  $state = Join-Path $PSScriptRoot '.state'
  return (Test-PathAllowed 'C:\allowed\sub\f.txt' @('C:\allowed')) -and
    (-not (Test-PathAllowed 'C:\allowed\..\secret.txt' @('C:\allowed'))) -and
    (-not (Test-PathAllowed 'C:\other\f.txt' @('C:\allowed'))) -and
    (-not (Test-PathAllowed '' @(''))) -and
    (-not (Test-PathAllowed 'relative\f.txt' @('C:\allowed'))) -and
    (Test-StatePath (Join-Path $state 'x.json')) -and
    (-not (Test-StatePath 'C:\allowed\x.json')) -and
    (Test-ResultPath (Join-Path $state ('shot-' + ('a' * 32) + '.json')) 'shot') -and
    (-not (Test-ResultPath (Join-Path $state 'grants.json') 'shot')) -and
    (-not (Test-ResultPath (Join-Path $state 'confirm-tokens.json') 'uitree')) -and
    (-not (Test-ResultPath (Join-Path $state 'approvals.json') 'approval')) -and
    (-not (Test-ResultPath (Join-Path $state ('uitree-' + ('a' * 32) + '.json')) 'shot')) -and
    (Test-DispatchArgsPath (Join-Path $state ('dispatch-' + ('b' * 32) + '.json'))) -and
    (-not (Test-DispatchArgsPath (Join-Path $state 'grants.json'))) -and
    ((ConvertTo-PsSingleQuoted "a'b") -eq "'a''b'") -and
    ((ConvertTo-GitArg 'a b') -eq '"a b"') -and
    ((ConvertTo-GitArg 'plain') -eq 'plain') -and
    ((Protect-EvidenceDiff '+token = abc123') -notmatch 'abc123') -and
    ((Protect-ApprovalText "a`r`nb`t c") -eq 'a b c') -and
    ((Get-ApprovalSummaryHash 'delete' 'C:\x' 'd') -match '^[0-9a-f]{64}\z')
}

function Get-BridgeStateDir {
  $dir = Join-Path $PSScriptRoot '.state'
  if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  return $dir
}

function Test-StatePath([string]$path) {
  # True only for paths strictly inside the tools' .state directory.
  # Lexical check. NOTE: inside .state is necessary but NOT
  # sufficient for -ResultPath/-ArgsFile: the ledgers (grants.json,
  # confirm-tokens.json, approvals.json, lock/count files) also live
  # there, and a result write pointed at one would clobber it. Those
  # parameters must pass Test-ResultPath / Test-DispatchArgsPath,
  # which additionally require the tool-owned naming pattern.
  if ([string]::IsNullOrWhiteSpace($path)) { return $false }
  $state = ConvertTo-NormalPath (Join-Path $PSScriptRoot '.state')
  $target = ConvertTo-NormalPath $path
  if (-not $target) { return $false }
  $sep = [IO.Path]::DirectorySeparatorChar
  return ($target.StartsWith($state + '\', [StringComparison]::OrdinalIgnoreCase) -or
          $target.StartsWith($state + $sep, [StringComparison]::OrdinalIgnoreCase))
}

function Test-ResultPath([string]$path, [string]$tool) {
  # Result files are tool-owned: exactly '<tool>-<32 hex>.json'
  # directly inside .state (the shape the dispatchers generate).
  # Anything else - ledger names (grants/confirm-tokens/approvals),
  # lock files, subdirectories, caller-chosen names - is refused, so
  # a crafted -ResultPath or dispatch-args ResultPath cannot be used
  # to overwrite state ledgers through the inner result write.
  if ($tool -notin @('shot','uitree','approval')) { return $false }
  if (-not (Test-StatePath $path)) { return $false }
  $target = ConvertTo-NormalPath $path
  $state = ConvertTo-NormalPath (Join-Path $PSScriptRoot '.state')
  $parent = Split-Path -Parent $target
  if (-not $parent.Equals($state, [StringComparison]::OrdinalIgnoreCase)) {
    return $false
  }
  return ((Split-Path -Leaf $target) -match "^$tool-[0-9a-f]{32}\.json\z")
}

function Test-DispatchArgsPath([string]$path) {
  # Dispatch argument files are tool-owned too:
  # 'dispatch-<32 hex>.json' directly inside .state.
  if (-not (Test-StatePath $path)) { return $false }
  $target = ConvertTo-NormalPath $path
  $state = ConvertTo-NormalPath (Join-Path $PSScriptRoot '.state')
  $parent = Split-Path -Parent $target
  if (-not $parent.Equals($state, [StringComparison]::OrdinalIgnoreCase)) {
    return $false
  }
  return ((Split-Path -Leaf $target) -match '^dispatch-[0-9a-f]{32}\.json\z')
}

function Test-ReparsePoint([string]$path) {
  # True when $path exists and is a symlink/junction (reparse point).
  $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
  if (-not $item) { return $false }
  return [bool]($item.Attributes -band [IO.FileAttributes]::ReparsePoint)
}

function Remove-LinkOnly([string]$path) {
  # Delete a reparse point itself without following it to its target.
  # [IO.Directory]::Delete(path, $false) / [IO.File]::Delete remove
  # the link, never the target tree; Remove-Item -Recurse on a
  # junction could walk into the target on some hosts.
  $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
  if (-not $item) { return }
  if ($item.PSIsContainer) { [IO.Directory]::Delete($path, $false) }
  else { [IO.File]::Delete($path) }
}

function Test-StagingLinkFree([string]$stageRoot, [string]$stage) {
  # Staging must contain no reparse points at any level the tools
  # touch: the .staging root itself, the <id> directory, and every
  # entry inside it (chunk-*, meta.json, payload.gz, chunk-hashes*).
  # A planted link would redirect chunk/meta writes (which follow
  # links) or a recursive cleanup outside staging. Callers refuse
  # with staging_link instead of writing through it. Non-existing
  # paths are fine (they are created as real directories).
  if (Test-ReparsePoint $stageRoot) { return $false }
  if (Test-ReparsePoint $stage) { return $false }
  $stageItem = Get-Item -LiteralPath $stage -Force -ErrorAction SilentlyContinue
  if ($stageItem -and -not $stageItem.PSIsContainer) { return $false }
  if ($stageItem) {
    $linked = @(Get-ChildItem -LiteralPath $stage -Recurse -Force `
      -ErrorAction SilentlyContinue |
      Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint })
    if ($linked.Count -gt 0) { return $false }
  }
  return $true
}

function Remove-StagingTree([string]$stage) {
  # Delete a staging directory without ever recursing through a
  # reparse point. The stage dir itself being a link deletes only
  # the link. Links inside are removed link-only (deepest first),
  # then the tree is re-checked immediately before the recursive
  # delete; if any link remains (or appeared), the recursive delete
  # is refused and $false is returned so the caller can report the
  # leftover instead of following it.
  $item = Get-Item -LiteralPath $stage -Force -ErrorAction SilentlyContinue
  if (-not $item) { return $true }
  try {
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
      Remove-LinkOnly $stage
      return $true
    }
    if (-not $item.PSIsContainer) {
      Remove-Item -LiteralPath $stage -Force
      return $true
    }
    $links = @(Get-ChildItem -LiteralPath $stage -Recurse -Force `
      -ErrorAction SilentlyContinue |
      Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint } |
      Sort-Object { $_.FullName.Length } -Descending)
    foreach ($l in $links) { Remove-LinkOnly $l.FullName }
    $still = @(Get-ChildItem -LiteralPath $stage -Recurse -Force `
      -ErrorAction SilentlyContinue |
      Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint })
    if ((Test-ReparsePoint $stage) -or $still.Count -gt 0) { return $false }
    Remove-Item -LiteralPath $stage -Recurse -Force
    return $true
  } catch { return $false }
}

function ConvertTo-PsSingleQuoted([string]$s) {
  # PowerShell single-quoted literal: the only escape is '' for a quote.
  # $, `, ", ;, & inside are inert.
  return "'" + ($s -replace "'", "''") + "'"
}

function Write-Audit([string]$tool, [string]$action, [hashtable]$params, [string]$result) {
  # One JSON line per audited call. Never logs file contents or credentials.
  # Best effort by design: a failed audit write must not break the tool
  # call, but it is NOT silent - it goes to stderr and clears
  # $script:LastAuditOk. Stdout stays pure JSON for the caller.
  try {
    $cfg = Get-BridgeConfig
    $rel = if ($cfg -and $cfg.auditLog) { [string]$cfg.auditLog } else { 'logs\audit.jsonl' }
    $logPath = if ([IO.Path]::IsPathRooted($rel)) { $rel } else { Join-Path $PSScriptRoot $rel }
    $dir = Split-Path -Parent $logPath
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $maxBytes = if ($cfg -and $cfg.auditMaxBytes) { [long]$cfg.auditMaxBytes } else { 5MB }
    $retention = if ($cfg -and $cfg.auditRetentionDays) { [int]$cfg.auditRetentionDays } else { 30 }
    if ((Test-Path $logPath) -and (Get-Item $logPath).Length -gt $maxBytes) {
      # Guid suffix: two rotations in the same second must not overwrite.
      $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss') + '-' +
        [guid]::NewGuid().ToString('N').Substring(0,8)
      Move-Item -LiteralPath $logPath -Destination ($logPath + '.' + $stamp) -Force
    }
    # Prune rotated copies by age AND count (keep newest 5), so a small
    # auditMaxBytes cannot accumulate rotations without bound. Only
    # files matching our rotation suffix are touched, never siblings
    # like audit.jsonl.bak that a human kept on purpose.
    $leaf = Split-Path -Leaf $logPath
    $rotated = @(Get-ChildItem -Path $dir -Filter ($leaf + '.*') -File -ErrorAction SilentlyContinue |
      Where-Object { $_.Name -match ('^' + [regex]::Escape($leaf) + '\.\d{8}-\d{6}(-[0-9a-f]{8})?$') })
    $rotated |
      Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-$retention) } |
      Remove-Item -Force -ErrorAction SilentlyContinue
    $rotated | Sort-Object LastWriteTime, Name -Descending |
      Select-Object -Skip 5 |
      Remove-Item -Force -ErrorAction SilentlyContinue
    $entry = [ordered]@{
      ts = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK')
      tool = $tool; action = $action; params = $params; result = $result
    }
    # Append BOM-less (Add-Content -Encoding UTF8 would BOM a new file).
    # Params may contain paths and window titles: the audit log is
    # sensitive operational data, keep it local (see README).
    [IO.File]::AppendAllText($logPath,
      (($entry | ConvertTo-Json -Compress -Depth 4) + "`n"),
      (New-Object Text.UTF8Encoding($false)))
    $script:LastAuditOk = $true
  } catch {
    $script:LastAuditOk = $false
    [Console]::Error.WriteLine("[agent-bridge] audit_failed tool=$tool action=$action error=$($_.Exception.Message)")
  }
}

function Get-ResultAuditTag([string]$jsonText) {
  # Audit result tag from a tool's own JSON output, so a dispatched inner
  # failure (e.g. window_not_found) is not recorded as ok.
  try {
    $obj = $jsonText | ConvertFrom-Json
    if ($obj.ok -eq $true) { return 'ok' }
    $code = [string]$obj.error
    if ($code -match '^[a-z][a-z0-9_]*\z') { return "error:$code" }
    return 'error:unknown'
  } catch { return 'error:bad_result' }
}

function Get-TokenStorePath {
  return (Join-Path (Get-BridgeStateDir) 'confirm-tokens.json')
}

function Read-TokenStore {
  $path = Get-TokenStorePath
  if (-not (Test-Path $path)) { return @() }
  try { return @((Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json)) }
  catch { return @() }
}

function Save-TokenStore($items) {
  $path = Get-TokenStorePath
  # -InputObject keeps a 0/1-element store a JSON array (pipeline input
  # would unroll a single token to a bare object). Atomic publish: a
  # crash mid-write must not corrupt the store and burn every live token.
  Write-AtomicText $path (ConvertTo-Json -InputObject @($items) -Compress -Depth 4)
}

function Test-TokenLive($item, [datetime]$now) {
  # One malformed entry (hand-edited / torn store) must not throw and
  # take down minting and consuming for every other token.
  try { return ([datetime]$item.expires -gt $now) } catch { return $false }
}

function Enter-TokenLock {
  # Exclusive lock file around token-store read-modify-write, so parallel
  # tool calls cannot lose each other's tokens or both consume one token.
  # Returns the lock stream (caller must Dispose), or $null after ~5s.
  # Callers fail closed on $null (mint throws, consume returns $false):
  # proceeding unlocked could let two parallel consumes both succeed,
  # which is exactly the replay this lock exists to prevent.
  # Tokens are plaintext in .state: anyone
  # who can read .state can replay a live token, which is one more
  # reason this layer is discipline, not a boundary.
  $lockPath = Join-Path (Get-BridgeStateDir) 'confirm-tokens.lock'
  for ($i = 0; $i -lt 50; $i++) {
    try {
      return [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate,
        [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    } catch { Start-Sleep -Milliseconds 100 }
  }
  return $null
}

function New-ConfirmToken([string]$action, [string]$target, [string]$digest = '') {
  # Two-step gate, step 1 (plan): mint a one-time token bound to
  # action+target+plan digest (size/hash/overwrite for writes,
  # size+mtime for deletes), so swapping the file or the plan after
  # step 1 invalidates the token. The caller must echo it back to
  # execute, proving the calling PROGRAM saw the plan. It does not prove
  # a human approved anything: orchestrators must surface
  # overwrite/delete plans to a human before step 2.
  $cfg = Get-BridgeConfig
  $ttl = if ($cfg -and $cfg.confirmTokenTtlSec) { [int]$cfg.confirmTokenTtlSec } else { 600 }
  $bytes = New-Object byte[] 16
  [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
  $token = ([BitConverter]::ToString($bytes) -replace '-', '').ToLower()
  $now = Get-Date
  $lock = Enter-TokenLock
  if (-not $lock) { throw 'confirm token store busy (lock timeout); retry' }
  try {
    $items = @(Read-TokenStore | Where-Object { Test-TokenLive $_ $now })
    $items += [pscustomobject]@{
      token = $token; action = $action
      target = (ConvertTo-NormalPath $target)
      digest = $digest
      expires = $now.AddSeconds($ttl).ToString('yyyy-MM-ddTHH:mm:ssK')
    }
    Save-TokenStore $items
  } finally { if ($lock) { $lock.Dispose() } }
  return $token
}

function Test-ConfirmToken([string]$token, [string]$action, [string]$target,
    [string]$digest = '') {
  # Step 2 (execute): token must exist, match action+target+digest, be
  # unexpired. Consumed on success so it cannot be replayed.
  if ([string]::IsNullOrWhiteSpace($token)) { return $false }
  $now = Get-Date
  $lock = Enter-TokenLock
  if (-not $lock) { return $false }
  try {
    $items = @(Read-TokenStore)
    $hit = $null
    foreach ($it in $items) {
      if ($it.token -eq $token -and $it.action -eq $action -and
          ([string]$it.target).Equals((ConvertTo-NormalPath $target), [StringComparison]::OrdinalIgnoreCase) -and
          [string]$it.digest -eq $digest -and
          (Test-TokenLive $it $now)) { $hit = $it; break }
    }
    if (-not $hit) { return $false }
    Save-TokenStore @($items | Where-Object { $_.token -ne $token })
    return $true
  } finally { if ($lock) { $lock.Dispose() } }
}

function Read-DispatchArgs([string]$argsFile) {
  # Read a dispatch argument file written by Invoke-InteractiveDispatch.
  # Returns the parsed object, or $null when the path is outside .state
  # or the file is unreadable/invalid. Caller-supplied values such as
  # window titles travel as JSON data, never as command-line text.
  if (-not (Test-DispatchArgsPath $argsFile)) { return $null }
  if (Test-ReparsePoint $argsFile) { return $null }
  try { return (Get-Content -LiteralPath $argsFile -Raw -Encoding UTF8 | ConvertFrom-Json) }
  catch { return $null }
}

function Invoke-InteractiveDispatch([string]$scriptPath, [hashtable]$dispatchArgs,
    [string]$resultFile, [int]$timeoutSec = 60) {
  # SSH sessions run in Session 0 and cannot see the user's desktop.
  # Dispatch a tool into the interactive session via a one-time scheduled
  # task (created, started, then unregistered; nothing resident, no new
  # ports). The inner run must write $resultFile when done.
  #
  # Injection safety: no caller data is spliced into a command line.
  # Arguments go into a JSON file under .state; the task action is
  # powershell.exe -File "<script>" -Inner -ArgsFile "<args file>", where
  # both paths are tool-controlled (never caller-supplied) and quoted.
  # Windows filenames cannot contain a double quote, so quoting cannot be
  # broken out of; &, %, $ and spaces inside the quoted paths are inert
  # because no cmd.exe is involved.
  # History: this used cmd.exe + -EncodedCommand. On the author's machine
  # that combination silently exited 1 in the interactive session (no
  # stderr, no result file) while the same encoded command ran fine over
  # SSH - endpoint policy/AV treating encoded commands from scheduled
  # tasks as suspicious. Direct -File dispatch verified working there.
  $taskName = 'agent-bridge-' + [guid]::NewGuid().ToString('N').Substring(0,8)
  $argsFile = Join-Path (Get-BridgeStateDir) ("dispatch-" + [guid]::NewGuid().ToString('N') + '.json')
  try {
    Write-Utf8NoBom $argsFile ($dispatchArgs | ConvertTo-Json -Compress -Depth 4)
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument (
      '-NoProfile -ExecutionPolicy Bypass -File "' + $scriptPath +
      '" -Inner -ArgsFile "' + $argsFile + '"')
    $principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME `
      -LogonType Interactive -RunLevel Limited
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddYears(1)
    Register-ScheduledTask -TaskName $taskName -Action $action `
      -Principal $principal -Trigger $trigger -Force -ErrorAction Stop | Out-Null
    Start-ScheduledTask -TaskName $taskName
    $deadline = (Get-Date).AddSeconds($timeoutSec)
    while ((Get-Date) -lt $deadline) {
      if (Test-Path -LiteralPath $resultFile) {
        Start-Sleep -Milliseconds 200  # let the writer finish flushing
        return $true
      }
      Start-Sleep -Milliseconds 500
    }
    return $false
  } catch { return $false }
  finally {
    # Stop before unregistering: on timeout the inner run may still be
    # alive, and a late screenshot after the caller was told "timeout"
    # would be a sensitive read nobody is waiting for. Stop is best
    # effort (a task that already finished ignores it).
    # try/catch each: a missing cmdlet (non-Windows) or vanished task
    # must not throw out of finally and mask the dispatch result.
    try { Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue } catch { }
    try { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false `
      -ErrorAction SilentlyContinue } catch { }
    Remove-Item -LiteralPath $argsFile -Force -ErrorAction SilentlyContinue
  }
}

function Write-AtomicText([string]$path, [string]$text) {
  # Write a temp sibling, then rename over the target, so a concurrent
  # reader (or a crash) never observes a half-written file.
  $tmp = $path + '.tmp-' + [guid]::NewGuid().ToString('N')
  try {
    Write-Utf8NoBom $tmp $text
    Move-Item -LiteralPath $tmp -Destination $path -Force
  } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

function Write-ResultJson([string]$resultPath, [string]$json) {
  # Atomic result publish (see Write-AtomicText): the dispatching outer
  # process polls for existence, so the file must appear complete.
  # Last-line guard: only tool-owned result names may be written,
  # whatever the caller checked - a ledger path here throws instead
  # of being clobbered. A pre-planted link at the result name is
  # removed link-only first so the write cannot follow it.
  $leaf = Split-Path -Leaf $resultPath
  $tool = $null
  foreach ($t in @('shot','uitree','approval')) {
    if ($leaf -match "^$t-[0-9a-f]{32}\.json\z") { $tool = $t }
  }
  if (-not $tool -or -not (Test-ResultPath $resultPath $tool)) {
    throw "refusing to write result to non-tool-owned path: $resultPath"
  }
  if (Test-ReparsePoint $resultPath) { Remove-LinkOnly $resultPath }
  Write-AtomicText $resultPath $json
}

function Out-Json($obj, [int]$depth = 5) { $obj | ConvertTo-Json -Compress -Depth $depth }

function Out-Error([string]$tool, [string]$code, [string]$message) {
  Out-Json ([ordered]@{ tool = $tool; version = $script:BridgeVersion; ok = $false;
    error = $code; message = $message })
}

function Out-SelfTest([string]$tool) {
  # Single SelfTest exit path for every tool: JSON on stdout, and the
  # process exit code MUST agree with ok (ok:false -> exit 1), so CI
  # and callers can trust $? / $LASTEXITCODE, not just parse the JSON.
  $ok = [bool](Test-BridgeLogic)
  Out-Json ([ordered]@{ tool = $tool; version = $script:BridgeVersion; ok = $ok })
  if ($ok) { exit 0 } else { exit 1 }
}

# ---- grant quota tokens (stage 1, step 1) ----
# A grant is an OUTER quota wrapped around the existing inner one-time
# confirmToken: scope (subset of writeRoots) + expiry (default 1h) +
# max uses + approval mode (each|first; no no-approval mode). Both
# layers are checked: 'each' needs a fresh confirmToken every use;
# 'first' needs it only on the first use, later uses ride the grant.
# Issuance itself goes through the confirmToken two-step gate
# (grant.ps1 PlanGrant -> IssueGrant).
# HONEST SCOPE: issuance and use travel the same execution channel and
# run as the same Windows user, so this is mistake-proofing / quota
# discipline, NOT a security boundary against a malicious or injected
# agent. Out-of-allowlist paths stay hard-refused; no grant widens
# writeRoots. Audit cannot be disabled by a grant.
# Ledger stores only SHA256 hashes of grant tokens; plaintext is shown
# once at issuance and never logged.

function Get-GrantStorePath {
  return (Join-Path (Get-BridgeStateDir) 'grants.json')
}

function Get-TokenHash([string]$token) {
  $sha = [Security.Cryptography.SHA256]::Create()
  try {
    $bytes = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($token))
    return ([BitConverter]::ToString($bytes) -replace '-', '').ToLower()
  } finally { $sha.Dispose() }
}

function Read-GrantStore {
  $path = Get-GrantStorePath
  if (-not (Test-Path $path)) { return @() }
  try { return @((Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json)) }
  catch { return @() }
}

function Save-GrantStore($items) {
  Write-AtomicText (Get-GrantStorePath) `
    (ConvertTo-Json -InputObject @($items) -Compress -Depth 5)
}

function Enter-GrantLock {
  # Same pattern as Enter-TokenLock, separate lock file: grant
  # read-modify-write (especially use-count decrement) must be atomic
  # so parallel presentations cannot exceed maxUses.
  $lockPath = Join-Path (Get-BridgeStateDir) 'grants.lock'
  for ($i = 0; $i -lt 50; $i++) {
    try {
      return [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate,
        [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    } catch { Start-Sleep -Milliseconds 100 }
  }
  return $null
}

function Resolve-LinkChain([string]$path) {
  # Resolve symlinks/junctions component by component (best effort on
  # PS 5.1, where FileInfo.LinkTarget does not exist). Every existing
  # component is checked, not just the longest existing prefix: a file
  # reached THROUGH a link exists, so prefix-only probing would return
  # the lexical path and miss the escape. Non-existing tail components
  # stay lexical under the resolved parent. '' on link cycle/invalid.
  if ([string]::IsNullOrWhiteSpace($path)) { return '' }
  $current = ConvertTo-NormalPath $path
  if (-not $current) { return '' }
  $sep = [IO.Path]::DirectorySeparatorChar
  for ($hop = 0; $hop -lt 16; $hop++) {
    $root = [IO.Path]::GetPathRoot($current)
    $rest = $current.Substring($root.Length)
    $parts = @($rest -split '[\\/]' | Where-Object { $_ })
    $built = $root; $jumped = $false
    for ($i = 0; $i -lt $parts.Count; $i++) {
      $built = if ($built.EndsWith($sep) -or $built.EndsWith('\')) {
        $built + $parts[$i] } else { $built + $sep + $parts[$i] }
      $item = Get-Item -LiteralPath $built -Force -ErrorAction SilentlyContinue
      if ($item -and $item.LinkType) {
        $target = @($item.Target)[0]
        if (-not $target) { return '' }
        if (-not [IO.Path]::IsPathRooted([string]$target)) {
          $target = Join-Path (Split-Path -Parent $built) ([string]$target)
        }
        $tail = @($parts[($i + 1)..($parts.Count - 1)]) -join $sep
        $current = ConvertTo-NormalPath $(if ($tail -and $i + 1 -lt $parts.Count) {
          ([string]$target) + $sep + $tail } else { [string]$target })
        if (-not $current) { return '' }
        $jumped = $true; break
      }
    }
    if (-not $jumped) { return $current }
  }
  return ''  # link cycle: refuse
}

function Test-GrantPathInRoots([string]$path, $roots) {
  # Like Test-PathAllowed but separator-agnostic (also testable under
  # pwsh on Linux) and applied to the link-resolved path by callers.
  if (-not $roots -or @($roots).Count -eq 0) { return $false }
  if ([string]::IsNullOrWhiteSpace($path)) { return $false }
  $sep = [IO.Path]::DirectorySeparatorChar
  $target = (ConvertTo-NormalPath $path)
  if (-not $target) { return $false }
  $target = $target.TrimEnd($sep)
  foreach ($r in @($roots)) {
    $root = (ConvertTo-NormalPath ([string]$r)).TrimEnd($sep)
    if (-not $root) { continue }
    if ($target.Equals($root, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($target.StartsWith($root + $sep, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($target.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) { return $true }
  }
  return $false
}

function Test-GrantScopeRoot([string]$root, $cfg) {
  # A grant scope root must sit inside writeRoots (never widen them)
  # and must not reach the tools' own directory (config/.state/ledger).
  if (-not (Test-PathAllowed $root $cfg.writeRoots) -and
      -not (Test-GrantPathInRoots $root $cfg.writeRoots)) { return $false }
  $tools = ConvertTo-NormalPath $PSScriptRoot
  $resolved = Resolve-LinkChain $root
  if (-not $resolved) { return $false }
  if (Test-GrantPathInRoots $resolved @($tools)) { return $false }
  if (Test-GrantPathInRoots $tools @($resolved)) { return $false }
  return $true
}

function New-Grant($cfg, [string[]]$actions, [string[]]$scopeRoots,
    [int]$ttlSec, [int]$maxUses, [string]$approvalMode) {
  # Mint a grant. Caller (grant.ps1 IssueGrant) must already have
  # consumed the issuance confirmToken. Returns plaintext token once.
  if ($ttlSec -lt 60) { $ttlSec = 60 }; if ($ttlSec -gt 86400) { $ttlSec = 86400 }
  if ($maxUses -lt 1) { $maxUses = 1 }; if ($maxUses -gt 10000) { $maxUses = 10000 }
  $bytes = New-Object byte[] 32
  [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
  $token = ([BitConverter]::ToString($bytes) -replace '-', '').ToLower()
  $now = Get-Date
  $lock = Enter-GrantLock
  if (-not $lock) { throw 'grant store busy (lock timeout); retry' }
  try {
    $items = @(Read-GrantStore | Where-Object {
      try { [datetime]$_.expires -gt $now } catch { $false } })
    $items += [pscustomobject]@{
      tokenHash = (Get-TokenHash $token)
      actions = @($actions); scopeRoots = @($scopeRoots)
      approvalMode = $approvalMode
      maxUses = $maxUses; uses = 0
      issued = $now.ToString('yyyy-MM-ddTHH:mm:ssK')
      expires = $now.AddSeconds($ttlSec).ToString('yyyy-MM-ddTHH:mm:ssK')
    }
    Save-GrantStore $items
  } finally { if ($lock) { $lock.Dispose() } }
  return $token
}

function Test-GrantUse([string]$token, [string]$action, [string]$target,
    [bool]$consume) {
  # Validate a grant presentation; when $consume, decrement atomically
  # under the grant lock (check-and-count in one critical section, so
  # parallel uses cannot exceed maxUses). Returns a hashtable:
  # @{ ok; code; approvalMode; uses; maxUses } with code one of
  # ok/grant_required/grant_invalid/grant_expired/grant_exceeded/
  # grant_out_of_scope/grant_busy. Scope is checked on the
  # link-resolved target (TOCTOU: callers consume as late as possible,
  # immediately before the guarded action).
  $deny = { param($c) @{ ok = $false; code = $c; approvalMode = '';
                         uses = 0; maxUses = 0 } }
  if ([string]::IsNullOrWhiteSpace($token)) { return (& $deny 'grant_required') }
  $hash = Get-TokenHash $token
  $resolved = Resolve-LinkChain $target
  if (-not $resolved) { return (& $deny 'grant_out_of_scope') }
  $tools = ConvertTo-NormalPath $PSScriptRoot
  if (Test-GrantPathInRoots $resolved @($tools)) {
    return (& $deny 'grant_out_of_scope')
  }
  $lock = Enter-GrantLock
  if (-not $lock) { return (& $deny 'grant_busy') }
  try {
    $items = @(Read-GrantStore)
    $hit = $null
    foreach ($it in $items) { if ($it.tokenHash -eq $hash) { $hit = $it; break } }
    if (-not $hit) { return (& $deny 'grant_invalid') }
    $now = Get-Date
    try { $live = ([datetime]$hit.expires -gt $now) } catch { $live = $false }
    if (-not $live) { return (& $deny 'grant_expired') }
    if (@($hit.actions) -notcontains $action -or
        -not (Test-GrantPathInRoots $resolved @($hit.scopeRoots))) {
      return (& $deny 'grant_out_of_scope')
    }
    if ([int]$hit.uses -ge [int]$hit.maxUses) {
      return (& $deny 'grant_exceeded')
    }
    if ($consume) {
      $hit.uses = [int]$hit.uses + 1
      Save-GrantStore $items
    }
    return @{ ok = $true; code = 'ok'; approvalMode = [string]$hit.approvalMode
              uses = [int]$hit.uses; maxUses = [int]$hit.maxUses }
  } finally { if ($lock) { $lock.Dispose() } }
}

function Write-AuditDenied([string]$tool, [string]$action,
    [hashtable]$params, [string]$code) {
  # Denials are always audited; suppression only merges repeats: first
  # denial and every 50th are written in full, repeats in between bump
  # a counter file (never silently dropped, audit cannot be disabled).
  $count = 1
  try {
    $path = Join-Path (Get-BridgeStateDir) 'audit-denied-counts.json'
    $lock = Enter-GrantLock
    if ($lock) {
      try {
        $map = @{}
        if (Test-Path $path) {
          $obj = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
          foreach ($p in $obj.PSObject.Properties) { $map[$p.Name] = [int]$p.Value }
        }
        $key = "$tool|$action|$code"
        $count = 1 + $(if ($map.ContainsKey($key)) { $map[$key] } else { 0 })
        $map[$key] = $count
        Write-AtomicText $path ($map | ConvertTo-Json -Compress)
      } finally { $lock.Dispose() }
    }
  } catch { $count = 1 }
  if ($count -eq 1 -or ($count % 50) -eq 0) {
    $p = @{}; foreach ($k in $params.Keys) { $p[$k] = $params[$k] }
    $p['deniedCount'] = $count
    Write-Audit $tool $action $p "denied:$code"
  }
}

# --- Git evidence (stage1 step 3) -------------------------------------
# After a write/delete lands, collect an objective summary from Git
# itself (not the caller's self-report): repo-relative path, HEAD,
# target porcelain status, diff --stat, changed-file list (capped).
# Collection NEVER blocks or fails the write: non-repo, missing git,
# timeout, or any error degrades honestly with a reason code and
# status != 'complete', so acceptance can tell evidence from absence.
# Desensitization: paths are repo-relative; diff body is off by
# default (evidenceDiffMaxChars=0) and secret-looking lines are
# redacted when opted in. Git is invoked with fixed argument arrays
# (no shell), --no-optional-locks, fsmonitor/hooks neutralized, and
# a hard timeout with process kill.

function ConvertTo-GitArg([string]$a) {
  # Quote one argument for ProcessStartInfo.Arguments (no ArgumentList
  # on .NET Framework / PS 5.1). Standard Windows quoting rules.
  if ($a -notmatch '[\s"]') { return $a }
  return '"' + ($a -replace '(\\*)"', '$1$1\"' -replace '(\\+)\z', '$1$1') + '"'
}

function Invoke-GitCapture([string]$workDir, [string[]]$gitArgs,
    [datetime]$deadline) {
  # Returns @{ok; exitCode; stdout; reason}. reason: '' | git_missing |
  # timeout | git_error. Output capped at 256KB to bound memory.
  $git = Get-Command git.exe -ErrorAction SilentlyContinue
  if (-not $git) { $git = Get-Command git -ErrorAction SilentlyContinue }
  if (-not $git) { return @{ok=$false; exitCode=-1; stdout=''; reason='git_missing'} }
  $psi = New-Object Diagnostics.ProcessStartInfo
  $psi.FileName = $git.Source
  $all = @('--no-pager','--no-optional-locks','-c','core.fsmonitor=false',
           '-c','diff.external=',
           '-c','core.hooksPath=','-c','core.quotepath=false') + $gitArgs
  $psi.Arguments = (($all | ForEach-Object { ConvertTo-GitArg $_ }) -join ' ')
  $psi.WorkingDirectory = $workDir
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.CreateNoWindow = $true
  $psi.EnvironmentVariables['GIT_TERMINAL_PROMPT'] = '0'
  $psi.EnvironmentVariables['GIT_CONFIG_NOSYSTEM'] = '1'
  $proc = $null
  try {
    $proc = [Diagnostics.Process]::Start($psi)
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    $remainMs = [int]($deadline - (Get-Date)).TotalMilliseconds
    if ($remainMs -lt 50) { $remainMs = 50 }
    if (-not $proc.WaitForExit($remainMs)) {
      try { $proc.Kill() } catch { }
      return @{ok=$false; exitCode=-1; stdout=''; reason='timeout'}
    }
    $stdout = ''
    try { $stdout = $outTask.Result } catch { }
    if ($stdout.Length -gt 262144) { $stdout = $stdout.Substring(0,262144) }
    if ($proc.ExitCode -ne 0) {
      return @{ok=$false; exitCode=$proc.ExitCode; stdout=$stdout; reason='git_error'}
    }
    return @{ok=$true; exitCode=0; stdout=$stdout; reason=''}
  } catch {
    return @{ok=$false; exitCode=-1; stdout=''; reason='git_error'}
  } finally {
    if ($proc) { try { $proc.Dispose() } catch { } }
  }
}

function Protect-EvidenceDiff([string]$text) {
  # Redact secret-looking assignment lines in opt-in diff bodies.
  $lines = $text -split "`n"
  $out = foreach ($l in $lines) {
    if ($l -match '(?i)(password|passwd|secret|token|api[_-]?key|private[_-]?key|authorization)\s*[:=]') {
      ($l -replace '([:=]).*', '$1 [redacted]')
    } else { $l }
  }
  return ($out -join "`n")
}

function Get-GitEvidence([string]$target, $cfg) {
  $ev = [ordered]@{ status='degraded'; reason=''; repoRelativePath=$null;
    head=$null; fileStatus=$null; diffStat=$null; changedFiles=@();
    changedCount=0; changedTruncated=$false; worktreeClean=$null;
    targetIgnored=$false; diff=$null; diffTruncated=$false }
  try {
    if ($cfg.evidenceMode -eq 'off') {
      $ev.status = 'disabled'; $ev.reason = 'config_off'; return $ev
    }
    $deadline = (Get-Date).AddSeconds([int]$cfg.evidenceTimeoutSec)
    $full = ConvertTo-NormalPath $target
    if (-not $full) { $ev.reason = 'bad_target'; return $ev }
    $dir = Split-Path -Parent $full
    if (-not $dir -or -not (Test-Path -LiteralPath $dir)) {
      $ev.status = 'not_repo'; $ev.reason = 'target_dir_missing'; return $ev
    }
    $top = Invoke-GitCapture $dir @('rev-parse','--show-toplevel') $deadline
    if (-not $top.ok) {
      if ($top.reason -eq 'git_missing' -or $top.reason -eq 'timeout') {
        $ev.reason = $top.reason
      } else { $ev.status = 'not_repo'; $ev.reason = 'not_a_git_repo' }
      return $ev
    }
    $root = ConvertTo-NormalPath ($top.stdout.Trim())
    if (-not $root -or -not ($full.Equals($root, [StringComparison]::OrdinalIgnoreCase) -or
        $full.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase) -or
        $full.StartsWith($root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase))) {
      $ev.reason = 'target_outside_repo'; return $ev
    }
    $resolvedDir = Resolve-LinkChain $dir
    if (-not $resolvedDir -or -not ($resolvedDir.Equals($root, [StringComparison]::OrdinalIgnoreCase) -or
        $resolvedDir.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase))) {
      $ev.reason = 'target_outside_repo'; return $ev
    }
    $rel = $full.Substring($root.Length).TrimStart('\','/') -replace '\\','/'
    $ev.repoRelativePath = $rel
    # Literal pathspec: glob/magic characters in a filename must not
    # make diff/check-ignore match a different file.
    $relSpec = ':(literal)' + $rel
    $head = Invoke-GitCapture $root @('rev-parse','HEAD') $deadline
    if ($head.ok) { $ev.head = $head.stdout.Trim() }
    elseif ($head.reason -eq 'timeout') { $ev.reason = 'timeout'; return $ev }
    else { $ev.reason = 'no_head' }
    # --untracked-files=all: 'normal' collapses an untracked
    # directory to one '?? dir/' line, hiding how many files (and
    # whether the target is among them) - evidence must list files.
    $st = Invoke-GitCapture $root @('status','--porcelain=v1','--untracked-files=all') $deadline
    if (-not $st.ok) {
      if (-not $ev.reason) { $ev.reason = $st.reason }
      return $ev
    }
    $lines = @($st.stdout -split "`r?`n" | Where-Object { $_ -match '\S' })
    $ev.changedCount = $lines.Count
    $ev.worktreeClean = ($lines.Count -eq 0)
    # Invoke-GitCapture caps stdout at 256KB; hitting the cap means
    # the line list (and changedCount) is a floor, not the truth.
    $ev.changedTruncated = ($lines.Count -gt 50 -or
      $st.stdout.Length -ge 262144)
    $ev.changedFiles = @($lines | Select-Object -First 50 | ForEach-Object {
      $p = $_.Substring([math]::Min(3, $_.Length)).Trim()
      if ($p -match ' -> ') { $p = ($p -split ' -> ')[-1] }
      $p.Trim('"')
    })
    $targetLine = $lines | Where-Object {
      $p = $_.Substring([math]::Min(3, $_.Length)).Trim().Trim('"')
      $p -eq $rel -or $p.EndsWith(' -> ' + $rel)
    } | Select-Object -First 1
    $ev.fileStatus = if ($targetLine) { $targetLine.Substring(0,2) } else { 'clean' }
    # Ignored files never appear in porcelain output, so an ignored
    # target would otherwise read as fileStatus=clean +
    # worktreeClean=true - a false clean. check-ignore exit 0 means
    # ignored, 1 means not ignored; anything else (timeout/error)
    # degrades instead of guessing.
    $ig = Invoke-GitCapture $root @('check-ignore','-q','--',$relSpec) $deadline
    if ($ig.exitCode -eq 0) {
      $ev.targetIgnored = $true
      if (-not $targetLine) { $ev.fileStatus = 'ignored' }
      $ev.worktreeClean = $false
    } elseif ($ig.exitCode -ne 1) {
      if (-not $ev.reason) {
        $ev.reason = if ($ig.reason -eq 'timeout') { 'timeout' }
                     else { 'check_ignore_failed' }
      }
      return $ev
    }
    if ($ev.head) {
      $ds = Invoke-GitCapture $root @('diff','--no-ext-diff','--no-textconv','--stat','HEAD','--',$relSpec) $deadline
      if ($ds.ok) { $ev.diffStat = $ds.stdout.Trim() }
      else {
        # A failed diff must degrade the evidence, never let it
        # report status=complete with a silently missing diffStat.
        $ev.reason = if ($ds.reason -eq 'timeout') { 'timeout' }
                     else { 'diff_failed' }
        return $ev
      }
      if ([int]$cfg.evidenceDiffMaxChars -gt 0) {
        $df = Invoke-GitCapture $root @('diff','--no-ext-diff','--no-textconv','HEAD','--',$relSpec) $deadline
        if ($df.ok) {
          $body = Protect-EvidenceDiff $df.stdout
          if ($body.Length -gt [int]$cfg.evidenceDiffMaxChars) {
            $body = $body.Substring(0, [int]$cfg.evidenceDiffMaxChars)
            $ev.diffTruncated = $true
          }
          $ev.diff = $body
        } else {
          $ev.reason = if ($df.reason -eq 'timeout') { 'timeout' }
                       else { 'diff_failed' }
          return $ev
        }
      }
    }
    if (-not $ev.reason) { $ev.status = 'complete' }
    return $ev
  } catch {
    $ev.status = 'degraded'; $ev.reason = 'evidence_error'; return $ev
  }
}

# --- Out-of-band approval (stage1 step 4) -----------------------------
# Optional desktop-popup confirmation for high-risk landing actions
# (delete, overwrite-write). approvalMode: off (default, unchanged) |
# shadow (audit would-prompt only) | required (popup must approve).
# HONEST SCOPE (Jasper approved 2026-12-28): SSH session and desktop
# share one Windows user, so a determined/injected execution channel
# can forge the popup or its result file. This is mistake-proofing
# against accidental/unreviewed actions, NOT a security boundary;
# true isolation (separate user + ACL) is a stage-2 item.
# Result codes: ok | approval_denied | approval_timeout |
# approval_unavailable | approval_denied_cooldown. Human denial is
# never auto-retried: the same summaryHash is cooldown-blocked from
# re-prompting for 120s. Timeout/unavailable set wechatNotify so the
# orchestrator (which owns the WeChat bridge; the PC tool cannot send
# WeChat) can alert the human - approval itself never happens in
# WeChat. Out-of-allowlist targets never reach here (hard refusal
# upstream). Audit cannot be disabled.

function Protect-ApprovalText([string]$text) {
  # Sanitize popup text: strip control chars/newlines (a crafted path
  # must not fake extra dialog lines), collapse whitespace, cap length.
  if ($null -eq $text) { return '' }
  $t = $text -replace '[\x00-\x1F\x7F]', ' '
  $t = ($t -replace '\s+', ' ').Trim()
  if ($t.Length -gt 240) { $t = $t.Substring(0,240) + '...' }
  return $t
}

function Get-ApprovalSummaryHash([string]$action, [string]$target,
    [string]$digest) {
  # Binds approval to the exact plan (action+target+plan digest, same
  # digest the confirmToken binds). Any plan change => different hash
  # => approval does not carry over (TOCTOU guard; callers also
  # re-verify the digest immediately before executing).
  return (Get-TokenHash "$action|$((ConvertTo-NormalPath $target).ToLower())|$digest")
}

function Get-ApprovalLedgerPath {
  return (Join-Path (Get-BridgeStateDir) 'approvals.json')
}

function Test-ApprovalCooldown([string]$summaryHash) {
  # True when this exact plan was human-denied <120s ago: refuse
  # without re-prompting (no popup spam / denial grinding).
  try {
    $path = Get-ApprovalLedgerPath
    if (-not (Test-Path $path)) { return $false }
    $items = @((Get-Content -LiteralPath $path -Raw -Encoding UTF8 |
      ConvertFrom-Json))
    foreach ($it in $items) {
      if ($it.summaryHash -eq $summaryHash -and $it.decision -eq 'denied') {
        $age = ((Get-Date) - [datetime]$it.ts).TotalSeconds
        if ($age -ge 0 -and $age -lt 120) { return $true }
      }
    }
  } catch { }
  return $false
}

function Save-ApprovalRecord([string]$summaryHash, [string]$decision) {
  # Ledger keeps only summary hashes + decision + time (no paths, no
  # tokens). Pruned to 24h. Best effort: failure never approves.
  try {
    $lock = Enter-GrantLock
    if (-not $lock) { return }
    try {
      $path = Get-ApprovalLedgerPath
      $items = @()
      if (Test-Path $path) {
        try { $items = @((Get-Content -LiteralPath $path -Raw -Encoding UTF8 |
          ConvertFrom-Json)) } catch { $items = @() }
      }
      $cutoff = (Get-Date).AddHours(-24)
      $items = @($items | Where-Object {
        try { [datetime]$_.ts -gt $cutoff } catch { $false } })
      $items += [pscustomobject]@{ summaryHash=$summaryHash;
        decision=$decision; ts=(Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK') }
      Write-AtomicText $path (ConvertTo-Json -InputObject @($items) -Compress)
    } finally { $lock.Dispose() }
  } catch { }
}

function Invoke-OutOfBandApproval([string]$tool, [string]$action,
    [string]$target, [string]$digest, [string]$summary, $cfg) {
  # Returns @{ok; code; mode; decision; summaryHash; wechatNotify}.
  $hash = Get-ApprovalSummaryHash $action $target $digest
  $base = @{ ok=$true; code='ok'; mode=[string]$cfg.approvalMode;
             decision='not_required'; summaryHash=$hash; wechatNotify=$false }
  if ($cfg.approvalMode -eq 'off') { return $base }
  if ($cfg.approvalMode -eq 'shadow') {
    $base.decision = 'would_prompt'
    Write-Audit $tool 'approval' @{action=$action; target=$target;
      summaryHash=$hash.Substring(0,16)} 'ok:approval_shadow'
    return $base
  }
  # required
  if (Test-ApprovalCooldown $hash) {
    Write-AuditDenied $tool 'approval' @{action=$action; target=$target;
      summaryHash=$hash.Substring(0,16)} 'approval_denied_cooldown'
    return @{ ok=$false; code='approval_denied_cooldown'; mode='required';
      decision='denied'; summaryHash=$hash; wechatNotify=$false }
  }
  $nonce = [guid]::NewGuid().ToString('N')
  $resultFile = Join-Path (Get-BridgeStateDir) ("approval-" + $nonce + '.json')
  $timeout = [int]$cfg.approvalTimeoutSec
  $dispatchArgs = @{
    Summary = (Protect-ApprovalText $summary)
    Action = $action; SummaryHash = $hash; Nonce = $nonce
    TimeoutSec = $timeout; ResultPath = $resultFile; TestAutoCloseSec = 0
  }
  $script = Join-Path $PSScriptRoot 'approval.ps1'
  # Dispatch wait = popup timeout + slack for task start/flush.
  $dispatched = Invoke-InteractiveDispatch $script $dispatchArgs `
    $resultFile ($timeout + 30)
  $decision = $null
  if ($dispatched -and (Test-Path -LiteralPath $resultFile)) {
    try {
      $r = Get-Content -LiteralPath $resultFile -Raw -Encoding UTF8 |
        ConvertFrom-Json
      # Result must echo this request's nonce + summary hash; a stale
      # or mismatched file is not an approval (same-user forgery is
      # still possible - see honest scope above).
      if ($r.nonce -eq $nonce -and $r.summaryHash -eq $hash -and
          $r.decision -in @('approved','denied','timeout')) {
        $decision = [string]$r.decision
      }
    } catch { }
  }
  Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue
  if ($decision -eq 'approved') {
    Save-ApprovalRecord $hash 'approved'
    Write-Audit $tool 'approval' @{action=$action; target=$target;
      summaryHash=$hash.Substring(0,16)} 'ok:approval_approved'
    $base.decision = 'approved'; return $base
  }
  if ($decision -eq 'denied') {
    Save-ApprovalRecord $hash 'denied'
    Write-AuditDenied $tool 'approval' @{action=$action; target=$target;
      summaryHash=$hash.Substring(0,16)} 'approval_denied'
    return @{ ok=$false; code='approval_denied'; mode='required';
      decision='denied'; summaryHash=$hash; wechatNotify=$false }
  }
  $code = if ($decision -eq 'timeout') { 'approval_timeout' }
          else { 'approval_unavailable' }
  Save-ApprovalRecord $hash $code
  Write-AuditDenied $tool 'approval' @{action=$action; target=$target;
    summaryHash=$hash.Substring(0,16)} $code
  return @{ ok=$false; code=$code; mode='required';
    decision=$code; summaryHash=$hash; wechatNotify=$true }
}
