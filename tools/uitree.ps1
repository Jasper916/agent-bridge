# agent-bridge uitree v2.1.0 - read a window's UI Automation control tree
# as structured JSON (read-only). Replaces most screenshots for acceptance.
# SSH sessions live in Session 0 and cannot see the desktop, so when run
# from Session 0 this tool dispatches itself into the interactive session
# via a one-time scheduled task (removed right after) and relays the JSON.
# Select window by -ProcessName and/or -WindowTitle (substring); default is
# the foreground window. Depth/node caps prevent runaway trees.
param(
  [string]$ProcessName = '',
  [string]$WindowTitle = '',
  [int]$MaxDepth = 6,
  [int]$MaxNodes = 500,
  [switch]$SelfTest,
  [switch]$Inner,
  [string]$ResultPath = ''
)
. (Join-Path $PSScriptRoot 'common.ps1')
$Version = $script:BridgeVersion
if ($SelfTest) { Out-Json @{tool='uitree'; version=$Version; ok=$true}; exit 0 }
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
      if ($WindowTitle -and $name -notlike "*$WindowTitle*") { continue }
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
    $node = [ordered]@{
      type = ($cur.ControlType.ProgrammaticName -replace '^ControlType\.','')
      name = $name
      automationId = [string]$cur.AutomationId
      className = [string]$cur.ClassName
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
  $result = Invoke-UiTree
  if ($ResultPath) {
    $result | ConvertTo-Json -Compress -Depth 30 |
      Set-Content -LiteralPath $ResultPath -Encoding UTF8
  } else { Out-Json $result 30 }
  exit 0
}
# Session 0: dispatch into the interactive session and relay the result.
$cfg = Get-BridgeConfig
if (-not $cfg) { Out-Error 'uitree' 'config_missing' 'config.json not found next to tools'; exit 1 }
$jobId = [guid]::NewGuid().ToString('N').Substring(0,8)
$stateDir = Join-Path $PSScriptRoot '.state'
if (-not (Test-Path $stateDir)) { New-Item -ItemType Directory -Force -Path $stateDir | Out-Null }
$resultFile = Join-Path $stateDir "uitree-$jobId.json"
$self = Join-Path $PSScriptRoot 'uitree.ps1'
$argLine = "-Inner -ResultPath `"$resultFile`" -MaxDepth $MaxDepth -MaxNodes $MaxNodes"
if ($ProcessName) { $argLine += " -ProcessName `"$ProcessName`"" }
if ($WindowTitle) { $argLine += " -WindowTitle `"$WindowTitle`"" }
$ok = Invoke-InteractiveDispatch "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$self`" $argLine" $resultFile 60
if (-not $ok) {
  Write-Audit 'uitree' 'query' @{process=$ProcessName; title=$WindowTitle} 'error:dispatch_timeout'
  Out-Error 'uitree' 'dispatch_timeout' 'interactive dispatch produced no result in 60s'; exit 1
}
$json = Get-Content -LiteralPath $resultFile -Raw -Encoding UTF8
Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue
Write-Audit 'uitree' 'query' @{process=$ProcessName; title=$WindowTitle} 'ok'
$json.Trim()
