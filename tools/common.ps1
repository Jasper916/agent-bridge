# agent-bridge common v2.1.3 - config, allowlist, confirm tokens, audit log.
# Requires Windows PowerShell 5.1 (powershell.exe); pwsh 7 is not tested
# (UI Automation / scheduled-task cmdlets differ).
# Dot-sourced by every tool. No personal paths here: all roots come from
# config.json next to the tools (copy config.example.json and edit).
#
# Honest scope: this layer is orchestration discipline / mistake-proofing,
# NOT a security boundary. Whoever holds the SSH key can run arbitrary
# commands as that Windows user and bypass every check below. See README
# "security model" for the threat model and the ForceCommand roadmap item.
$script:BridgeVersion = '2.1.3'
$script:LastAuditOk = $true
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
  return $cfg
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
    ((ConvertTo-PsSingleQuoted "a'b") -eq "'a''b'")
}

function Get-BridgeStateDir {
  $dir = Join-Path $PSScriptRoot '.state'
  if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  return $dir
}

function Test-StatePath([string]$path) {
  # True only for paths strictly inside the tools' .state directory.
  # Used to confine the hidden -ResultPath/-ArgsFile parameters so they
  # cannot be pointed at arbitrary files. Lexical check (see above).
  if ([string]::IsNullOrWhiteSpace($path)) { return $false }
  $state = ConvertTo-NormalPath (Join-Path $PSScriptRoot '.state')
  $target = ConvertTo-NormalPath $path
  return $target.StartsWith($state + '\', [StringComparison]::OrdinalIgnoreCase)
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
  if (-not (Test-StatePath $argsFile)) { return $null }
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
    Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false `
      -ErrorAction SilentlyContinue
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
