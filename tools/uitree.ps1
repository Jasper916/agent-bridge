# agent-bridge uitree v2.2.0 - read a window's UI Automation control tree
# as structured JSON (read-only). Replaces most screenshots for acceptance.
# Sensitive read: returns control names/titles of arbitrary windows and is
# NOT bounded by readRoots; there is no human-confirmation gate in the
# tool - the orchestrator must only call it when a human asked for or
# agreed to UI inspection. See README "security model".
# SSH sessions live in Session 0 and cannot see the desktop, so when run
# from Session 0 this tool dispatches itself into the interactive session
# via a one-time scheduled task (removed right after) and relays the JSON.
# Arguments travel in a JSON file under .state, never spliced into a
# command line. Select window by -ProcessName and/or -WindowTitle
# (substring); default is the foreground window. Depth/node caps prevent
# runaway trees.
param(
  [string]$ProcessName = '',
  [string]$WindowTitle = '',
  [int]$MaxDepth = 6,
  [int]$MaxNodes = 500,
  [switch]$SelfTest,
  [switch]$Inner,
  [string]$ResultPath = '',
  [string]$ArgsFile = ''
)
. (Join-Path $PSScriptRoot 'common.ps1')
$Version = $script:BridgeVersion
$ErrorActionPreference = 'Stop'
$dispatched = $false
function Fail-Uitree([string]$code, [string]$message, [string]$auditResult,
    [hashtable]$auditParams = @{}) {
  # Early-exit path that still honours the dispatch contract: a
  # dispatched inner run must write the result file, otherwise the
  # outer process waits the full 60s and reports a misleading
  # dispatch_timeout for what was really e.g. config_missing.
  $json = Out-Json ([ordered]@{tool='uitree'; version=$Version; ok=$false;
    error=$code; message=$message})
  $wrote = $false
  if ($ResultPath -and (Test-ResultPath $ResultPath 'uitree')) {
    Write-ResultJson $ResultPath $json; $wrote = $true
  } else { $json }
  # Dispatched runs are audited by the outer process with the result
  # tag; audit here only when no result file carries the outcome.
  if (-not $dispatched -or -not $wrote) {
    Write-Audit 'uitree' 'query' $auditParams $auditResult
  }
  exit 1
}
trap {
  $msg = $_.Exception.Message
  $json = Out-Json ([ordered]@{tool='uitree'; version=$Version; ok=$false;
    error='internal_error'; message=$msg})
  $wrote = $false
  if ($ResultPath -and (Test-ResultPath $ResultPath 'uitree')) {
    try { Write-ResultJson $ResultPath $json; $wrote = $true } catch { }
  }
  if (-not $wrote) { $json }
  if (-not $dispatched -or -not $wrote) {
    Write-Audit 'uitree' 'query' @{} 'error:internal_error'
  }
  exit 1
}
if ($SelfTest) { Out-SelfTest 'uitree' }
if ($ArgsFile) {
  $a = Read-DispatchArgs $ArgsFile
  if (-not $a) {
    Fail-Uitree 'bad_args_path' 'args file must be a readable JSON file inside .state' 'denied:bad_args_path'
  }
  $dispatched = $true
  try {
    if ($a.PSObject.Properties.Name -contains 'ResultPath') { $ResultPath = [string]$a.ResultPath }
    if ($a.PSObject.Properties.Name -contains 'ProcessName') { $ProcessName = [string]$a.ProcessName }
    if ($a.PSObject.Properties.Name -contains 'WindowTitle') { $WindowTitle = [string]$a.WindowTitle }
    if ($a.PSObject.Properties.Name -contains 'MaxDepth') { $MaxDepth = [int]$a.MaxDepth }
    if ($a.PSObject.Properties.Name -contains 'MaxNodes') { $MaxNodes = [int]$a.MaxNodes }
  } catch { Fail-Uitree 'bad_args' "dispatch args invalid: $($_.Exception.Message)" 'denied:bad_args' }
}
if ($ResultPath -and -not (Test-ResultPath $ResultPath 'uitree')) {
  Fail-Uitree 'bad_result_path' 'result path must be a tool-owned uitree-<32hex>.json directly inside .state (ledger/state names are refused)' 'denied:bad_result_path'
}
$cfg = Get-BridgeConfig
if (-not $cfg) {
  Fail-Uitree 'config_missing' 'config.json missing/invalid next to tools (roots must be absolute paths)' 'error:config_missing'
}
if ($MaxDepth -lt 1) { $MaxDepth = 1 }; if ($MaxDepth -gt 12) { $MaxDepth = 12 }
if ($MaxNodes -lt 1) { $MaxNodes = 1 }; if ($MaxNodes -gt 5000) { $MaxNodes = 5000 }

function Invoke-UiTree {
  Add-Type -AssemblyName UIAutomationClient
  Add-Type -AssemblyName UIAutomationTypes
  $AE = [System.Windows.Automation.AutomationElement]
  $root = $AE::RootElement
  $windows = $root.FindAll([System.Windows.Automation.TreeScope]::Children,
    [System.Windows.Automation.Condition]::TrueCondition)
  $target = $null
  if (-not $ProcessName -and -not $WindowTitle) {
    if (-not ('BridgeWin32' -as [type])) {
      Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class BridgeWin32 {
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
}
'@
    }
    $hwnd = [BridgeWin32]::GetForegroundWindow()
    if ($hwnd -ne [IntPtr]::Zero) { $target = $AE::FromHandle($hwnd) }
  } else {
    foreach ($w in $windows) {
      $name = [string]$w.Current.Name
      $proc = ''
      try { $proc = (Get-Process -Id $w.Current.ProcessId -ErrorAction Stop).ProcessName } catch { }
      if ($ProcessName -and $proc -ne $ProcessName) { continue }
      # Plain substring, NOT -like: a title containing * ? [ ] must not
      # act as a wildcard and match a different (sensitive) window.
      if ($WindowTitle -and $name.IndexOf($WindowTitle,
          [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
      $target = $w; break
    }
  }
  if (-not $target) {
    return [ordered]@{tool='uitree'; version=$Version; ok=$false;
      error='window_not_found'; message='no matching top-level window'}
  }
  $script:nodeCount = 0
  $script:truncated = $false
  $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
  function Convert-Element($el, [int]$depth) {
    $script:nodeCount++
    $cur = $el.Current
    $name = [string]$cur.Name
    if ($name.Length -gt 200) { $name = $name.Substring(0,200) }
    $aid = [string]$cur.AutomationId
    if ($aid.Length -gt 200) { $aid = $aid.Substring(0,200) }
    $cls = [string]$cur.ClassName
    if ($cls.Length -gt 200) { $cls = $cls.Substring(0,200) }
    $node = [ordered]@{
      type = ($cur.ControlType.ProgrammaticName -replace '^ControlType\.','')
      name = $name
      automationId = $aid
      className = $cls
      enabled = [bool]$cur.IsEnabled
      offscreen = [bool]$cur.IsOffscreen
    }
    $rect = $cur.BoundingRectangle
    if (-not $rect.IsEmpty) {
      $node.rect = @{x=[int]$rect.X; y=[int]$rect.Y; w=[int]$rect.Width; h=[int]$rect.Height}
    }
    if ($depth -lt $MaxDepth) {
      $children = @()
      $child = $walker.GetFirstChild($el)
      while ($child) {
        if ($script:nodeCount -ge $MaxNodes) { $script:truncated = $true; break }
        $children += Convert-Element $child ($depth + 1)
        $child = $walker.GetNextSibling($child)
      }
      if ($children.Count -gt 0) { $node.children = $children }
    } elseif ($walker.GetFirstChild($el)) { $script:truncated = $true }
    return $node
  }
  $tree = Convert-Element $target 0
  $procName = ''
  try { $procName = (Get-Process -Id $target.Current.ProcessId -ErrorAction Stop).ProcessName } catch { }
  return [ordered]@{tool='uitree'; version=$Version; ok=$true
    process=$procName; windowTitle=[string]$target.Current.Name
    nodeCount=$script:nodeCount; truncated=$script:truncated; tree=$tree}
}

$session = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
if ($Inner -or $session -ne 0) {
  try { $result = Invoke-UiTree }
  catch {
    $result = [ordered]@{tool='uitree'; version=$Version; ok=$false;
      error='query_failed'; message=$_.Exception.Message}
  }
  $json = $result | ConvertTo-Json -Compress -Depth 30
  if ($ResultPath) {
    Write-ResultJson $ResultPath $json
  } else { $json }
  # A dispatched inner run is audited by the outer process with the actual
  # result; a direct/manual run audits itself here.
  if (-not $dispatched) {
    Write-Audit 'uitree' 'query' @{process=$ProcessName; title=$WindowTitle} (Get-ResultAuditTag $json)
  }
  if ($result.ok) { exit 0 } else { exit 1 }
}
# Session 0: dispatch into the interactive session and relay the result.
$resultFile = Join-Path (Get-BridgeStateDir) ("uitree-" + [guid]::NewGuid().ToString('N') + '.json')
Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue
$self = Join-Path $PSScriptRoot 'uitree.ps1'
$dispatchArgs = @{
  ProcessName = $ProcessName; WindowTitle = $WindowTitle
  MaxDepth = $MaxDepth; MaxNodes = $MaxNodes; ResultPath = $resultFile
}
$ok = Invoke-InteractiveDispatch $self $dispatchArgs $resultFile 60
if (-not $ok) {
  Write-Audit 'uitree' 'query' @{process=$ProcessName; title=$WindowTitle} 'error:dispatch_timeout'
  Out-Error 'uitree' 'dispatch_timeout' 'interactive dispatch produced no result in 60s'; exit 1
}
$json = (Get-Content -LiteralPath $resultFile -Raw -Encoding UTF8).Trim()
Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue
$tag = Get-ResultAuditTag $json
Write-Audit 'uitree' 'query' @{process=$ProcessName; title=$WindowTitle} $tag
$json
if ($tag -ne 'ok') { exit 1 }
