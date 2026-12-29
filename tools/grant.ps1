# agent-bridge grant v2.2.0 - quota token issuance (stage 1, step 1).
# Modes: PlanGrant (validate scope, return plan + one-time confirmToken)
#        IssueGrant -ConfirmToken <token> (mint grant, plaintext once)
#        Revoke -GrantToken <token> | List (metadata only) | SelfTest
# Issuance goes through the existing confirmToken two-step gate. This
# is mistake-proofing / quota discipline, NOT a security boundary:
# issuance and use share the execution channel and Windows user (see
# common.ps1 grant section). Scope must be a subset of writeRoots and
# can never reach the tools directory; out-of-allowlist stays refused.
param(
  [Parameter(Mandatory=$true)]
  [ValidateSet('PlanGrant','IssueGrant','Revoke','List','SelfTest')][string]$Mode,
  [string]$Actions = 'write,delete',
  [string]$ScopeRoots = '',
  [int]$TtlSec = 3600,
  [int]$MaxUses = 20,
  [ValidateSet('each','first')][string]$ApprovalMode = 'each',
  [string]$ConfirmToken = '',
  [string]$GrantToken = ''
)
. (Join-Path $PSScriptRoot 'common.ps1')
$Version = $script:BridgeVersion
$ErrorActionPreference = 'Stop'
trap { Write-Audit 'grant' $Mode @{} 'error:internal_error'
  Out-Error 'grant' 'internal_error' $_.Exception.Message; exit 1 }
if ($Mode -eq 'SelfTest') { Out-SelfTest 'grant' }
$cfg = Get-BridgeConfig
if (-not $cfg) {
  Write-Audit 'grant' $Mode @{} 'error:config_missing'
  Out-Error 'grant' 'config_missing' 'config.json missing/invalid next to tools (roots must be absolute paths)'; exit 1
}

if ($Mode -eq 'List') {
  $now = Get-Date
  $live = @(Read-GrantStore | Where-Object {
    try { [datetime]$_.expires -gt $now } catch { $false } } |
    ForEach-Object { [ordered]@{ actions = @($_.actions);
      scopeRoots = @($_.scopeRoots); approvalMode = $_.approvalMode;
      uses = $_.uses; maxUses = $_.maxUses; expires = $_.expires } })
  Write-Audit 'grant' 'List' @{} "ok:count=$($live.Count)"
  Out-Json ([ordered]@{tool='grant'; version=$Version; ok=$true; grants=$live})
  exit 0
}
if ($Mode -eq 'Revoke') {
  if ([string]::IsNullOrWhiteSpace($GrantToken)) {
    Out-Error 'grant' 'grant_required' 'pass -GrantToken to revoke'; exit 1
  }
  $hash = Get-TokenHash $GrantToken
  $lock = Enter-GrantLock
  if (-not $lock) { Out-Error 'grant' 'grant_busy' 'grant store busy; retry'; exit 1 }
  try {
    $items = @(Read-GrantStore)
    $kept = @($items | Where-Object { $_.tokenHash -ne $hash })
    Save-GrantStore $kept
    $removed = $items.Count - $kept.Count
  } finally { $lock.Dispose() }
  Write-Audit 'grant' 'Revoke' @{} "ok:removed=$removed"
  Out-Json ([ordered]@{tool='grant'; version=$Version; ok=$true; removed=$removed})
  exit 0
}

# PlanGrant / IssueGrant share spec validation. The confirmToken binds
# the full spec digest, so swapping scope/TTL/uses after planning
# invalidates issuance (same TOCTOU guard as delete/write plans).
$actionList = @(($Actions -split ',') | ForEach-Object { $_.Trim() } |
  Where-Object { $_ })
$badAction = @($actionList | Where-Object { $_ -notin @('write','delete') })
$scopeList = @(($ScopeRoots -split ';') | ForEach-Object { $_.Trim() } |
  Where-Object { $_ })
if ($actionList.Count -eq 0 -or $badAction.Count -gt 0 -or
    $scopeList.Count -eq 0 -or $TtlSec -lt 60 -or $TtlSec -gt 86400 -or
    $MaxUses -lt 1 -or $MaxUses -gt 10000) {
  Write-AuditDenied 'grant' $Mode @{} 'bad_grant_spec'
  Out-Error 'grant' 'bad_grant_spec' 'need Actions subset of write,delete; non-empty ScopeRoots (; separated); 60<=TtlSec<=86400; 1<=MaxUses<=10000'; exit 1
}
foreach ($root in $scopeList) {
  if (-not (Test-GrantScopeRoot $root $cfg)) {
    Write-AuditDenied 'grant' $Mode @{scope=$root} 'grant_out_of_scope'
    Out-Error 'grant' 'grant_out_of_scope' "scope root must be inside writeRoots and outside the tools directory: $root"; exit 1
  }
}
$specDigest = (@($actionList | Sort-Object) -join ',') + '|' +
  (@($scopeList | ForEach-Object { ConvertTo-NormalPath $_ } | Sort-Object) -join ';') +
  "|$TtlSec|$MaxUses|$ApprovalMode"
if ($Mode -eq 'PlanGrant') {
  $token = New-ConfirmToken 'grant' 'grant-issue' $specDigest
  Write-Audit 'grant' 'PlanGrant' @{actions=($actionList -join ',');
    scopeRoots=($scopeList -join ';'); ttlSec=$TtlSec; maxUses=$MaxUses;
    approvalMode=$ApprovalMode} 'ok:plan'
  Out-Json ([ordered]@{tool='grant'; version=$Version; ok=$true; plan='grant';
    actions=$actionList; scopeRoots=$scopeList; ttlSec=$TtlSec;
    maxUses=$MaxUses; approvalMode=$ApprovalMode; confirmToken=$token})
  exit 0
}
# IssueGrant
if (-not (Test-ConfirmToken $ConfirmToken 'grant' 'grant-issue' $specDigest)) {
  Write-AuditDenied 'grant' 'IssueGrant' @{} 'confirm_required'
  Out-Error 'grant' 'confirm_required' 'run PlanGrant first and pass its confirmToken (spec changed since plan also invalidates it)'; exit 1
}
$grantToken = New-Grant $cfg $actionList $scopeList $TtlSec $MaxUses $ApprovalMode
Write-Audit 'grant' 'IssueGrant' @{actions=($actionList -join ',');
  scopeRoots=($scopeList -join ';'); ttlSec=$TtlSec; maxUses=$MaxUses;
  approvalMode=$ApprovalMode} 'ok:issued'
Out-Json ([ordered]@{tool='grant'; version=$Version; ok=$true;
  grantToken=$grantToken; actions=$actionList; scopeRoots=$scopeList;
  ttlSec=$TtlSec; maxUses=$MaxUses; approvalMode=$ApprovalMode})
