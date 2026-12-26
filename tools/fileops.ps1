# agent-bridge fileops v2.1.3 - guarded delete with two-step confirm gate.
# Modes: PlanDelete (returns plan + one-time confirmToken, deletes nothing)
#        Delete -ConfirmToken <token> (executes only with a valid token)
# Target must be inside config writeRoots. Directories are refused.
param(
  [Parameter(Mandatory=$true)][ValidateSet('PlanDelete','Delete','SelfTest')][string]$Mode,
  [string]$Path = '',
  [string]$ConfirmToken = ''
)
. (Join-Path $PSScriptRoot 'common.ps1')
$Version = $script:BridgeVersion
$ErrorActionPreference = 'Stop'
trap { Write-Audit 'fileops' $Mode @{} 'error:internal_error'
  Out-Error 'fileops' 'internal_error' $_.Exception.Message; exit 1 }
if ($Mode -eq 'SelfTest') { Out-SelfTest 'fileops' }
$cfg = Get-BridgeConfig
if (-not $cfg) {
  Write-Audit 'fileops' $Mode @{} 'error:config_missing'
  Out-Error 'fileops' 'config_missing' 'config.json missing/invalid next to tools (roots must be absolute paths)'; exit 1
}
if (-not (Test-PathAllowed $Path $cfg.writeRoots)) {
  Write-Audit 'fileops' $Mode @{path=$Path} 'denied:not_allowlisted'
  Out-Error 'fileops' 'not_allowlisted' "path is outside writeRoots: $Path"; exit 1
}
$item = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
if (-not $item) {
  Write-Audit 'fileops' $Mode @{path=$Path} 'error:not_found'
  Out-Error 'fileops' 'not_found' "not found: $Path"; exit 1
}
if ($item.PSIsContainer) {
  Write-Audit 'fileops' $Mode @{path=$Path} 'error:is_directory'
  Out-Error 'fileops' 'is_directory' 'directory delete is refused'; exit 1
}

# Plan digest binds size+mtime: if the file is replaced or edited after
# PlanDelete, the old token no longer deletes the new content.
$digest = "$($item.Length)|$($item.LastWriteTimeUtc.Ticks)"
if ($Mode -eq 'PlanDelete') {
  $token = New-ConfirmToken 'delete' $item.FullName $digest
  Write-Audit 'fileops' 'PlanDelete' @{path=$item.FullName; size=$item.Length} 'ok:plan'
  Out-Json ([ordered]@{tool='fileops'; version=$Version; ok=$true; plan='delete';
    path=$item.FullName; size=$item.Length;
    modified=$item.LastWriteTime.ToString('yyyy-MM-ddTHH:mm:ssK');
    confirmToken=$token})
  exit 0
}
# Delete
if (-not (Test-ConfirmToken $ConfirmToken 'delete' $item.FullName $digest)) {
  Write-Audit 'fileops' 'Delete' @{path=$item.FullName} 'denied:confirm_required'
  Out-Error 'fileops' 'confirm_required' 'run PlanDelete first and pass its confirmToken (file changed since plan also invalidates it)'; exit 1
}
$sizeBefore = $item.Length
try {
  Remove-Item -LiteralPath $item.FullName -Force -ErrorAction Stop
} catch {
  # Never report ok:deleted for a delete that did not happen (locked /
  # read-only / permission). The token is already consumed; re-plan.
  Write-Audit 'fileops' 'Delete' @{path=$item.FullName} 'error:delete_failed'
  Out-Error 'fileops' 'delete_failed' $_.Exception.Message; exit 1
}
Write-Audit 'fileops' 'Delete' @{path=$item.FullName; size=$sizeBefore} 'ok:deleted'
Out-Json ([ordered]@{tool='fileops'; version=$Version; ok=$true; deleted=$item.FullName})
