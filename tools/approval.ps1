# agent-bridge approval v2.2.0 - out-of-band approval popup (stage1 step 4).
# Inner-only tool: dispatched into the interactive session by
# Invoke-OutOfBandApproval (common.ps1) via Invoke-InteractiveDispatch.
# Popup UI text is Simplified Chinese; this file is UTF-8 with BOM
# so Windows PowerShell 5.1 decodes it correctly (no mojibake).
# Shows a sanitized summary with Approve/Reject; Reject is the default
# focus, Approve is disabled for the first second (anti-misclick),
# Esc/close/timeout all mean NOT approved. Writes the decision JSON to
# the .state result path echoing nonce + summaryHash.
# HONEST SCOPE: same Windows user as the execution channel - this is
# mistake-proofing, not a security boundary (see common.ps1).
# -Mode TestPopup: one clearly-labelled test popup. From Session 0
# (SSH) it dispatches into the interactive session and auto-closes
# (decision 'timeout', Approve stays disabled) so dispatch can be
# verified without blocking the human on a click. Run manually in an
# interactive desktop session it shows the popup directly instead -
# dispatching from the desktop via a scheduled task is pointless and
# terminal policy may block task creation. -Mode TestPopupDirect
# forces the direct popup (Approve/Reject clickable, auto-timeout);
# it verifies the popup itself, NOT the dispatch channel. Neither
# test mode ever approves a real action.
param(
  [ValidateSet('Popup','TestPopup','TestPopupDirect','SelfTest')][string]$Mode = 'Popup',
  [switch]$Inner,
  [string]$ArgsFile = ''
)
. (Join-Path $PSScriptRoot 'common.ps1')
$Version = $script:BridgeVersion
$ErrorActionPreference = 'Stop'
if ($Mode -eq 'SelfTest') { Out-SelfTest 'approval' }

function Show-ApprovalPopup([string]$summary, [string]$action,
    [string]$summaryHash, [int]$timeoutSec, [int]$testAutoCloseSec,
    [bool]$allowApprove = $true) {
  Add-Type -AssemblyName System.Windows.Forms
  Add-Type -AssemblyName System.Drawing
  $form = New-Object Windows.Forms.Form
  $isTest = ($testAutoCloseSec -gt 0)
  $form.Text = if ($isTest) { 'agent-bridge 测试弹窗（自动关闭）' }
               else { 'agent-bridge 需要批准' }
  $form.Size = New-Object Drawing.Size(560, 260)
  $form.StartPosition = 'CenterScreen'
  $form.TopMost = $true
  $form.FormBorderStyle = 'FixedDialog'
  $form.MaximizeBox = $false; $form.MinimizeBox = $false
  $label = New-Object Windows.Forms.Label
  $label.Location = New-Object Drawing.Point(16, 16)
  $label.Size = New-Object Drawing.Size(520, 120)
  $prefix = if ($isTest -and $allowApprove) {
    "仅测试——不会执行任何操作。点击「批准」或「拒绝」验证；$testAutoCloseSec 秒后自动超时。`r`n`r`n"
  } elseif ($isTest) {
    "仅测试——不会执行任何操作。此弹窗将在 $testAutoCloseSec 秒后自动关闭。`r`n`r`n"
  } else { '' }
  $actionText = switch ($action) {
    'delete' { '删除文件' }
    'overwrite' { '覆盖文件' }
    'test' { '测试' }
    default { Protect-ApprovalText $action }
  }
  $label.Font = New-Object Drawing.Font('Microsoft YaHei UI', 10)
  $label.Text = $prefix + (Protect-ApprovalText $summary) +
    "`r`n`r`n操作：" + $actionText +
    "`r`n计划哈希：" + $summaryHash.Substring(0, [math]::Min(16, $summaryHash.Length)) +
    "`r`n超时：$timeoutSec 秒（不作答＝拒绝）"
  $form.Controls.Add($label)
  $script:decision = 'timeout'
  $approve = New-Object Windows.Forms.Button
  $approve.Text = '批准'
  $approve.Font = New-Object Drawing.Font('Microsoft YaHei UI', 10)
  $approve.Location = New-Object Drawing.Point(320, 170)
  $approve.Size = New-Object Drawing.Size(100, 36)
  $approve.Enabled = $false  # anti-misclick: enabled after 1s
  $approve.Add_Click({ $script:decision = 'approved'; $form.Close() })
  $reject = New-Object Windows.Forms.Button
  $reject.Text = '拒绝'
  $reject.Font = New-Object Drawing.Font('Microsoft YaHei UI', 10)
  $reject.Location = New-Object Drawing.Point(436, 170)
  $reject.Size = New-Object Drawing.Size(100, 36)
  $reject.Add_Click({ $script:decision = 'denied'; $form.Close() })
  $form.Controls.Add($approve); $form.Controls.Add($reject)
  $form.CancelButton = $reject
  $form.AcceptButton = $null  # Enter must never approve
  $enableTimer = New-Object Windows.Forms.Timer
  $enableTimer.Interval = 1000
  $enableTimer.Add_Tick({ $approve.Enabled = $allowApprove; $enableTimer.Stop() })
  $enableTimer.Start()
  $closeAfter = if ($isTest) { $testAutoCloseSec } else { $timeoutSec }
  $timeoutTimer = New-Object Windows.Forms.Timer
  $timeoutTimer.Interval = [math]::Max(1, $closeAfter) * 1000
  $timeoutTimer.Add_Tick({ $timeoutTimer.Stop(); $form.Close() })
  $timeoutTimer.Start()
  $form.Add_Shown({ $reject.Focus() })
  [void]$form.ShowDialog()
  $enableTimer.Dispose(); $timeoutTimer.Dispose(); $form.Dispose()
  return $script:decision
}

function Test-InteractiveSession {
  try {
    return ([Environment]::UserInteractive -and
      (Get-Process -Id $PID).SessionId -ne 0)
  } catch { return $false }
}

function Invoke-TestPopupDirect {
  # Direct test popup in the current desktop session; no scheduled
  # task dispatch. Approve/Reject clickable (Approve after 1s),
  # auto-timeout 30s. Verifies the popup itself only.
  $cfg = Get-BridgeConfig
  if (-not $cfg) {
    Out-Error 'approval' 'config_missing' 'config.json missing/invalid next to tools'; exit 1
  }
  $hash = Get-ApprovalSummaryHash 'test' 'test' 'test'
  $decision = 'timeout'
  try {
    $decision = Show-ApprovalPopup 'agent-bridge 审批弹窗直跑测试' `
      'test' $hash 30 30 $true
  } catch {
    Write-Audit 'approval' 'TestPopupDirect' @{} 'error:popup_failed'
    Out-Error 'approval' 'popup_failed' 'direct test popup failed to show'; exit 1
  }
  Write-Audit 'approval' 'TestPopupDirect' @{decision=$decision} 'ok:test_popup_direct'
  Out-Json ([ordered]@{ tool='approval'; version=$Version; ok=$true;
    mode='TestPopupDirect'; decision=$decision })
  exit 0
}

if ($Mode -eq 'TestPopupDirect' -and -not $Inner) { Invoke-TestPopupDirect }
if ($Mode -eq 'TestPopup' -and -not $Inner -and (Test-InteractiveSession)) {
  Invoke-TestPopupDirect
}

if ($Mode -eq 'TestPopup' -and -not $Inner) {
  # Outer test entry: dispatch one auto-closing labelled popup into the
  # interactive session and relay the result. Never approves anything.
  $cfg = Get-BridgeConfig
  if (-not $cfg) {
    Out-Error 'approval' 'config_missing' 'config.json missing/invalid next to tools'; exit 1
  }
  $nonce = [guid]::NewGuid().ToString('N')
  $hash = Get-ApprovalSummaryHash 'test' 'test' 'test'
  $resultFile = Join-Path (Get-BridgeStateDir) ("approval-" + $nonce + '.json')
  $dispatchArgs = @{ Summary='agent-bridge 审批派发测试';
    Action='test'; SummaryHash=$hash; Nonce=$nonce; TimeoutSec=10;
    ResultPath=$resultFile; TestAutoCloseSec=3 }
  $ok = Invoke-InteractiveDispatch (Join-Path $PSScriptRoot 'approval.ps1') `
    $dispatchArgs $resultFile 40
  if (-not $ok -or -not (Test-Path -LiteralPath $resultFile)) {
    Write-Audit 'approval' 'TestPopup' @{} 'error:dispatch_timeout'
    Out-Error 'approval' 'dispatch_timeout' 'test popup dispatch produced no result'; exit 1
  }
  $json = (Get-Content -LiteralPath $resultFile -Raw -Encoding UTF8).Trim()
  Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue
  Write-Audit 'approval' 'TestPopup' @{} 'ok:test_popup'
  $json
  exit 0
}

# Inner popup run (dispatched). Args travel as JSON in .state only.
$a = Read-DispatchArgs $ArgsFile
if (-not $a -or -not $a.ResultPath -or
    -not (Test-ResultPath ([string]$a.ResultPath) 'approval')) {
  Out-Error 'approval' 'bad_args_path' 'args must be dispatch-<32hex>.json and result approval-<32hex>.json, both directly inside .state (ledger/state names are refused)'; exit 1
}
$decision = 'timeout'
try {
  # Dispatched test popups keep Approve disabled (test isolation);
  # formal popups (TestAutoCloseSec=0) allow approving after 1s.
  $decision = Show-ApprovalPopup ([string]$a.Summary) ([string]$a.Action) `
    ([string]$a.SummaryHash) ([int]$a.TimeoutSec) ([int]$a.TestAutoCloseSec) `
    ([int]$a.TestAutoCloseSec -eq 0)
} catch { $decision = 'timeout' }
Write-ResultJson ([string]$a.ResultPath) (Out-Json ([ordered]@{
  tool='approval'; version=$Version; ok=$true; decision=$decision;
  nonce=[string]$a.Nonce; summaryHash=[string]$a.SummaryHash }))
