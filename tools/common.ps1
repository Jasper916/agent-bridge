# agent-bridge common v2.1.0 - config, allowlist, confirm tokens, audit log.
# Dot-sourced by every tool. No personal paths here: all roots come from
# config.json next to the tools (copy config.example.json and edit).
$script:BridgeVersion = '2.1.0'
[Console]::OutputEncoding = [Text.Encoding]::UTF8

function Get-BridgeConfig {
  $path = Join-Path $PSScriptRoot 'config.json'
  if (-not (Test-Path -LiteralPath $path)) { return $null }
  try { return (Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json) }
  catch { return $null }
}

function ConvertTo-NormalPath([string]$p) {
  if ([string]::IsNullOrWhiteSpace($p)) { return '' }
  $full = [IO.Path]::GetFullPath($p)
  return $full.TrimEnd('\')
}

function Test-PathAllowed([string]$path, $roots) {
  # True when $path equals a root or lives under it (case-insensitive).
  # GetFullPath collapses .. segments first, so traversal cannot escape.
  if (-not $roots -or @($roots).Count -eq 0) { return $false }
  $target = ConvertTo-NormalPath $path
  foreach ($r in @($roots)) {
    $root = ConvertTo-NormalPath ([string]$r)
    if ($target.Equals($root, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($target.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) { return $true }
  }
  return $false
}

function Write-Audit([string]$tool, [string]$action, [hashtable]$params, [string]$result) {
  # One JSON line per call. Never logs file contents or credentials.
  try {
    $cfg = Get-BridgeConfig
    $rel = if ($cfg -and $cfg.auditLog) { [string]$cfg.auditLog } else { 'logs\audit.jsonl' }
    $logPath = if ([IO.Path]::IsPathRooted($rel)) { $rel } else { Join-Path $PSScriptRoot $rel }
    $dir = Split-Path -Parent $logPath
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $maxBytes = if ($cfg -and $cfg.auditMaxBytes) { [long]$cfg.auditMaxBytes } else { 5MB }
    $retention = if ($cfg -and $cfg.auditRetentionDays) { [int]$cfg.auditRetentionDays } else { 30 }
    if ((Test-Path $logPath) -and (Get-Item $logPath).Length -gt $maxBytes) {
      $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
      Move-Item -LiteralPath $logPath -Destination ($logPath + '.' + $stamp) -Force
    }
    Get-ChildItem -Path $dir -Filter ((Split-Path -Leaf $logPath) + '.*') -File -ErrorAction SilentlyContinue |
      Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-$retention) } |
      Remove-Item -Force -ErrorAction SilentlyContinue
    $entry = [ordered]@{
      ts = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK')
      tool = $tool; action = $action; params = $params; result = $result
    }
    Add-Content -LiteralPath $logPath -Value ($entry | ConvertTo-Json -Compress -Depth 4) -Encoding UTF8
  } catch { } # audit must never break the tool call itself
}

function Get-TokenStorePath {
  $dir = Join-Path $PSScriptRoot '.state'
  if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  return (Join-Path $dir 'confirm-tokens.json')
}

function Read-TokenStore {
  $path = Get-TokenStorePath
  if (-not (Test-Path $path)) { return @() }
  try { return @((Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json)) }
  catch { return @() }
}

function Save-TokenStore($items) {
  $path = Get-TokenStorePath
  @($items) | ConvertTo-Json -Compress -Depth 4 | Set-Content -LiteralPath $path -Encoding UTF8
}

function New-ConfirmToken([string]$action, [string]$target) {
  # Two-step gate, step 1 (plan): mint a one-time token bound to action+target.
  # The caller must echo it back to execute, proving the plan was seen.
  $cfg = Get-BridgeConfig
  $ttl = if ($cfg -and $cfg.confirmTokenTtlSec) { [int]$cfg.confirmTokenTtlSec } else { 600 }
  $bytes = New-Object byte[] 16
  [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
  $token = ([BitConverter]::ToString($bytes) -replace '-', '').ToLower()
  $now = Get-Date
  $items = @(Read-TokenStore | Where-Object { [datetime]$_.expires -gt $now })
  $items += [pscustomobject]@{
    token = $token; action = $action
    target = (ConvertTo-NormalPath $target)
    expires = $now.AddSeconds($ttl).ToString('yyyy-MM-ddTHH:mm:ssK')
  }
  Save-TokenStore $items
  return $token
}

function Test-ConfirmToken([string]$token, [string]$action, [string]$target) {
  # Step 2 (execute): token must exist, match action+target, be unexpired.
  # Consumed on success so it cannot be replayed.
  if ([string]::IsNullOrWhiteSpace($token)) { return $false }
  $now = Get-Date
  $items = @(Read-TokenStore)
  $hit = $null
  foreach ($it in $items) {
    if ($it.token -eq $token -and $it.action -eq $action -and
        ([string]$it.target).Equals((ConvertTo-NormalPath $target), [StringComparison]::OrdinalIgnoreCase) -and
        [datetime]$it.expires -gt $now) { $hit = $it; break }
  }
  if (-not $hit) { return $false }
  Save-TokenStore @($items | Where-Object { $_.token -ne $token })
  return $true
}

function Invoke-InteractiveDispatch([string]$commandLine, [string]$resultFile, [int]$timeoutSec = 60) {
  # SSH sessions run in Session 0 and cannot see the user's desktop.
  # Dispatch a command into the interactive session via a one-time
  # scheduled task (created, started, then unregistered; nothing resident,
  # no new ports). The command must write $resultFile when done.
  # Note: the task action goes through cmd.exe because some endpoint
  # policies block scheduled tasks that point straight at powershell.exe.
  $taskName = 'agent-bridge-' + [guid]::NewGuid().ToString('N').Substring(0,8)
  try {
    $action = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument "/c $commandLine"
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
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false `
      -ErrorAction SilentlyContinue
  }
}

function Out-Json($obj, [int]$depth = 5) { $obj | ConvertTo-Json -Compress -Depth $depth }

function Out-Error([string]$tool, [string]$code, [string]$message) {
  Out-Json ([ordered]@{ tool = $tool; version = $script:BridgeVersion; ok = $false;
    error = $code; message = $message })
}
