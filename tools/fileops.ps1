# agent-bridge fileops v2.2.0 - guarded delete with two-step confirm gate.
# Modes: PlanDelete (returns plan + one-time confirmToken, deletes nothing)
#        Delete -ConfirmToken <token> (executes only with a valid token)
# Target must be inside config writeRoots. Directories are refused.
param(
  [Parameter(Mandatory=$true)][ValidateSet('PlanDelete','Delete','SelfTest')][string]$Mode,
  [string]$Path = '',
  [string]$ConfirmToken = '',
  [string]$GrantToken = ''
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
  Out-Json (Add-ConfigWarnings ([ordered]@{tool='fileops'; version=$Version; ok=$true; plan='delete';
    path=$item.FullName; size=$item.Length;
    modified=$item.LastWriteTime.ToString('yyyy-MM-ddTHH:mm:ssK');
    confirmToken=$token}) $cfg)
  exit 0
}
# Delete. Grant is the OUTER quota (checked whenever presented, and
# required when config grantMode=required); confirmToken is the INNER
# one-time confirmation. Approval 'each' needs the inner token every
# use; 'first' needs it only on the grant's first use. Grant use is
# consumed immediately before the delete (late binding vs TOCTOU);
# a failed delete still consumes the use (fail-closed quota).
$grantPeek = $null
if ($GrantToken -or $cfg.grantMode -eq 'required') {
  $grantPeek = Test-GrantUse $GrantToken 'delete' $item.FullName $false
  if (-not $grantPeek.ok) {
    Write-AuditDenied 'fileops' 'Delete' @{path=$item.FullName} $grantPeek.code
    Out-Error 'fileops' $grantPeek.code 'grant missing/invalid/expired/exceeded or target out of grant scope; issue a grant via grant.ps1 (do not auto-retry human-denied approvals)'; exit 1
  }
}
# Out-of-band approval (delete is high-risk). Runs before any token is
# consumed, so denial/timeout burns neither confirmToken nor grant.
$approval = Invoke-OutOfBandApproval 'fileops' 'delete' $item.FullName $digest `
  "删除文件：$($item.FullName)（$($item.Length) 字节）" $cfg
if (-not $approval.ok) {
  Out-Json ([ordered]@{tool='fileops'; version=$Version; ok=$false;
    error=$approval.code; wechatNotify=[bool]$approval.wechatNotify;
    message='out-of-band approval not granted; do not auto-retry or re-prompt a human denial'})
  exit 1
}
$needInner = (-not $grantPeek) -or $grantPeek.approvalMode -eq 'each' -or $grantPeek.uses -eq 0
if ($needInner -and -not (Test-ConfirmToken $ConfirmToken 'delete' $item.FullName $digest)) {
  Write-Audit 'fileops' 'Delete' @{path=$item.FullName} 'denied:confirm_required'
  Out-Error 'fileops' 'confirm_required' 'run PlanDelete first and pass its confirmToken (file changed since plan also invalidates it)'; exit 1
}
if ($grantPeek) {
  $grantUse = Test-GrantUse $GrantToken 'delete' $item.FullName $true
  if (-not $grantUse.ok) {
    Write-AuditDenied 'fileops' 'Delete' @{path=$item.FullName} $grantUse.code
    Out-Error 'fileops' $grantUse.code 'grant quota consumed by a parallel use or expired; re-plan'; exit 1
  }
}
# TOCTOU re-verify: file must still match the approved plan digest.
$itemNow = Get-Item -LiteralPath $item.FullName -ErrorAction SilentlyContinue
if (-not $itemNow -or "$($itemNow.Length)|$($itemNow.LastWriteTimeUtc.Ticks)" -ne $digest) {
  Write-Audit 'fileops' 'Delete' @{path=$item.FullName} 'denied:plan_changed'
  Out-Error 'fileops' 'plan_changed' 'file changed after approval; re-plan'; exit 1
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
$evidence = Get-GitEvidence $item.FullName $cfg
Write-Audit 'fileops' 'Delete' @{path=$item.FullName; size=$sizeBefore;
  evidence=$evidence.status} 'ok:deleted'
Out-Json (Add-ConfigWarnings ([ordered]@{tool='fileops'; version=$Version; ok=$true;
  deleted=$item.FullName; evidence=$evidence;
  approval=@{mode=$approval.mode; decision=$approval.decision}}) $cfg)
