# agent-bridge fileops v2.0.0 - guarded delete with two-step confirm gate.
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
if ($Mode -eq 'SelfTest') { Out-Json @{tool='fileops'; version=$Version; ok=$true}; exit 0 }
$cfg = Get-BridgeConfig
if (-not $cfg) { Out-Error 'fileops' 'config_missing' 'config.json not found next to tools'; exit 1 }
if (-not (Test-PathAllowed $Path $cfg.writeRoots)) {
  Write-Audit 'fileops' $Mode @{path=$Path} 'denied:not_allowlisted'
  Out-Error 'fileops' 'not_allowlisted' "path is outside writeRoots: $Path"; exit 1
}
$item = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
if (-not $item) { Out-Error 'fileops' 'not_found' "not found: $Path"; exit 1 }
if ($item.PSIsContainer) { Out-Error 'fileops' 'is_directory' 'directory delete is refused'; exit 1 }

if ($Mode -eq 'PlanDelete') {
  $token = New-ConfirmToken 'delete' $item.FullName
  Write-Audit 'fileops' 'PlanDelete' @{path=$item.FullName; size=$item.Length} 'ok:plan'
  Out-Json ([ordered]@{tool='fileops'; version=$Version; ok=$true; plan='delete';
    path=$item.FullName; size=$item.Length; confirmToken=$token})
  exit 0
}
# Delete
if (-not (Test-ConfirmToken $ConfirmToken 'delete' $item.FullName)) {
  Write-Audit 'fileops' 'Delete' @{path=$item.FullName} 'denied:confirm_required'
  Out-Error 'fileops' 'confirm_required' 'run PlanDelete first and pass its confirmToken'; exit 1
}
$sizeBefore = $item.Length
Remove-Item -LiteralPath $item.FullName -Force
Write-Audit 'fileops' 'Delete' @{path=$item.FullName; size=$sizeBefore} 'ok:deleted'
Out-Json ([ordered]@{tool='fileops'; version=$Version; ok=$true; deleted=$item.FullName})
