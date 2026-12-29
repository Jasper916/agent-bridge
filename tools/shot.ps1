# agent-bridge shot v2.2.0 - on-demand screenshot to a new temp PNG inside
# the allowlisted writeRoots, for visual acceptance only. Pull it back with
# the chunked transfer, verify, then delete the temp file via fileops
# (confirm gate). Never keep screenshots long-term by default.
# Sensitive read: this captures real screen pixels (window or full screen)
# and is NOT bounded by readRoots; there is no human-confirmation gate in
# the tool - the orchestrator must only call it when a human asked for or
# agreed to visual acceptance. See README "security model".
# Like uitree, Session 0 (SSH) dispatches into the interactive session via
# a one-time scheduled task; arguments travel in a JSON file under .state,
# never spliced into a command line. Select window by
# -ProcessName/-WindowTitle, or -FullScreen for the primary display. Note:
# a window capture copies screen pixels, so occluding windows will appear
# in the image; the tool never brings windows to the front.
# Default -OutPath: <first writeRoot>\.agent-bridge-tmp\shot-<id>.png.
# An explicit -OutPath that already exists is refused (no silent overwrite;
# delete via fileops first or pick a new path).
param(
  [string]$ProcessName = '',
  [string]$WindowTitle = '',
  [switch]$FullScreen,
  [string]$OutPath = '',
  [switch]$SelfTest,
  [switch]$Inner,
  [string]$ResultPath = '',
  [string]$ArgsFile = ''
)
. (Join-Path $PSScriptRoot 'common.ps1')
$Version = $script:BridgeVersion
$ErrorActionPreference = 'Stop'
$dispatched = $false
function Fail-Shot([string]$code, [string]$message, [string]$auditResult,
    [hashtable]$auditParams = @{}) {
  # Early-exit path that still honours the dispatch contract: a
  # dispatched inner run must write the result file, otherwise the
  # outer process waits the full 60s and reports a misleading
  # dispatch_timeout for what was really e.g. config_missing.
  $json = Out-Json ([ordered]@{tool='shot'; version=$Version; ok=$false;
    error=$code; message=$message})
  $wrote = $false
  if ($ResultPath -and (Test-ResultPath $ResultPath 'shot')) {
    Write-ResultJson $ResultPath $json; $wrote = $true
  } else { $json }
  # Dispatched runs are audited by the outer process with the result
  # tag; audit here only when no result file carries the outcome.
  if (-not $dispatched -or -not $wrote) {
    Write-Audit 'shot' 'capture' $auditParams $auditResult
  }
  exit 1
}
trap {
  $msg = $_.Exception.Message
  $json = Out-Json ([ordered]@{tool='shot'; version=$Version; ok=$false;
    error='internal_error'; message=$msg})
  $wrote = $false
  if ($ResultPath -and (Test-ResultPath $ResultPath 'shot')) {
    try { Write-ResultJson $ResultPath $json; $wrote = $true } catch { }
  }
  if (-not $wrote) { $json }
  if (-not $dispatched -or -not $wrote) {
    Write-Audit 'shot' 'capture' @{} 'error:internal_error'
  }
  exit 1
}
if ($SelfTest) { Out-SelfTest 'shot' }
if ($ArgsFile) {
  $a = Read-DispatchArgs $ArgsFile
  if (-not $a) {
    Fail-Shot 'bad_args_path' 'args file must be a readable JSON file inside .state' 'denied:bad_args_path'
  }
  $dispatched = $true
  try {
    if ($a.PSObject.Properties.Name -contains 'ResultPath') { $ResultPath = [string]$a.ResultPath }
    if ($a.PSObject.Properties.Name -contains 'ProcessName') { $ProcessName = [string]$a.ProcessName }
    if ($a.PSObject.Properties.Name -contains 'WindowTitle') { $WindowTitle = [string]$a.WindowTitle }
    # Strict bool: [bool]"false" is $true in PowerShell; a tampered or
    # hand-written args file must not turn a window shot into full screen.
    if ($a.PSObject.Properties.Name -contains 'FullScreen') {
      $FullScreen = ($a.FullScreen -is [bool]) -and $a.FullScreen
    }
    if ($a.PSObject.Properties.Name -contains 'OutPath') { $OutPath = [string]$a.OutPath }
  } catch { Fail-Shot 'bad_args' "dispatch args invalid: $($_.Exception.Message)" 'denied:bad_args' }
}
if ($ResultPath -and -not (Test-ResultPath $ResultPath 'shot')) {
  Fail-Shot 'bad_result_path' 'result path must be a tool-owned shot-<32hex>.json directly inside .state (ledger/state names are refused)' 'denied:bad_result_path'
}
$cfg = Get-BridgeConfig
if (-not $cfg) {
  Fail-Shot 'config_missing' 'config.json missing/invalid next to tools (roots must be absolute paths)' 'error:config_missing'
}
if (-not $OutPath) {
  $roots = @($cfg.writeRoots)
  if ($roots.Count -eq 0 -or -not $roots[0]) {
    Fail-Shot 'no_write_root' 'config writeRoots is empty; cannot place default screenshot' 'error:no_write_root'
  }
  $tmpDir = Join-Path ([string]$roots[0]) '.agent-bridge-tmp'
  $OutPath = Join-Path $tmpDir ("shot-" + [guid]::NewGuid().ToString('N') + '.png')
}
if (-not (Test-PathAllowed $OutPath $cfg.writeRoots)) {
  Fail-Shot 'not_allowlisted' "path is outside writeRoots: $OutPath" 'denied:not_allowlisted' @{path=$OutPath}
}
$OutPath = ConvertTo-NormalPath $OutPath
if ($OutPath -notmatch '\.png\z') {
  Fail-Shot 'bad_extension' "OutPath must end in .png (content is always PNG): $OutPath" 'denied:bad_extension' @{path=$OutPath}
}
if (Test-Path -LiteralPath $OutPath) {
  Fail-Shot 'already_exists' "refusing to overwrite existing file: $OutPath (delete via fileops first or choose a new path)" 'denied:already_exists' @{path=$OutPath}
}

function Invoke-Shot {
  Add-Type -AssemblyName System.Drawing
  Add-Type -AssemblyName System.Windows.Forms
  $rect = $null
  if ($FullScreen) {
    # Primary display only (multi-monitor: select a window instead).
    $rect = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
  } else {
    Add-Type -AssemblyName UIAutomationClient
    Add-Type -AssemblyName UIAutomationTypes
    $AE = [System.Windows.Automation.AutomationElement]
    $target = $null
    if (-not $ProcessName -and -not $WindowTitle) {
      # No selector = foreground window, same default as uitree.
      # (Previously this silently captured the first top-level window.)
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
      $windows = $AE::RootElement.FindAll(
        [System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition)
      foreach ($w in $windows) {
        $name = [string]$w.Current.Name
        $proc = ''
        try { $proc = (Get-Process -Id $w.Current.ProcessId -ErrorAction Stop).ProcessName } catch { }
        if ($ProcessName -and $proc -ne $ProcessName) { continue }
        # Plain substring, NOT -like (wildcard chars in a title must not
        # match a different window).
        if ($WindowTitle -and $name.IndexOf($WindowTitle,
            [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
        $target = $w; break
      }
    }
    if ($target) {
      $r = $target.Current.BoundingRectangle
      $rect = New-Object System.Drawing.Rectangle(
        [int]$r.X, [int]$r.Y, [int]$r.Width, [int]$r.Height)
    }
    # Minimized windows report a rect around (-32000,-32000); capturing
    # that yields a black/garbage image reported as ok. Refuse instead.
    # DPI scaling can also offset rects on mixed-DPI multi-monitor
    # setups; the tool does not correct for it (documented).
    if (-not $rect -or $rect.Width -le 0 -or $rect.Height -le 0 -or
        $rect.X -lt -10000 -or $rect.Y -lt -10000) {
      return [ordered]@{tool='shot'; version=$Version; ok=$false;
        error='window_not_found'; message='no matching visible top-level window (minimized windows cannot be captured)'}
    }
  }
  $bmp = New-Object System.Drawing.Bitmap($rect.Width, $rect.Height)
  $gfx = [System.Drawing.Graphics]::FromImage($bmp)
  try {
    $gfx.CopyFromScreen($rect.Location, [System.Drawing.Point]::Empty, $rect.Size)
    $dir = Split-Path -Parent $OutPath
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    # CreateNew: never overwrite, even if the file appeared after the
    # outer check (dispatch delay / race). A check-then-Save(path)
    # would still clobber a file created between check and save.
    try {
      $fs = [IO.File]::Open($OutPath, [IO.FileMode]::CreateNew,
        [IO.FileAccess]::Write, [IO.FileShare]::None)
    } catch [IO.IOException] {
      return [ordered]@{tool='shot'; version=$Version; ok=$false;
        error='already_exists'; message="refusing to overwrite existing file: $OutPath"}
    }
    try { $bmp.Save($fs, [System.Drawing.Imaging.ImageFormat]::Png) }
    finally { $fs.Close() }
  } finally { $gfx.Dispose(); $bmp.Dispose() }
  $item = Get-Item -LiteralPath $OutPath
  $hash = (Get-FileHash -LiteralPath $OutPath -Algorithm SHA256).Hash.ToLower()
  return [ordered]@{tool='shot'; version=$Version; ok=$true; path=$OutPath
    size=$item.Length; sha256=$hash; width=$rect.Width; height=$rect.Height}
}

$session = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
if ($Inner -or $session -ne 0) {
  try { $result = Invoke-Shot }
  catch {
    $result = [ordered]@{tool='shot'; version=$Version; ok=$false;
      error='capture_failed'; message=$_.Exception.Message}
  }
  $json = $result | ConvertTo-Json -Compress -Depth 5
  if ($ResultPath) {
    Write-ResultJson $ResultPath $json
  } else { $json }
  # A dispatched inner run is audited by the outer process with the actual
  # result; a direct/manual run audits itself here.
  if (-not $dispatched) {
    Write-Audit 'shot' 'capture' @{path=$OutPath; process=$ProcessName} (Get-ResultAuditTag $json)
  }
  if ($result.ok) { exit 0 } else { exit 1 }
}
$resultFile = Join-Path (Get-BridgeStateDir) ("shot-" + [guid]::NewGuid().ToString('N') + '.json')
Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue
$self = Join-Path $PSScriptRoot 'shot.ps1'
$dispatchArgs = @{
  ProcessName = $ProcessName; WindowTitle = $WindowTitle
  FullScreen = [bool]$FullScreen; OutPath = $OutPath; ResultPath = $resultFile
}
$ok = Invoke-InteractiveDispatch $self $dispatchArgs $resultFile 60
if (-not $ok) {
  Write-Audit 'shot' 'capture' @{path=$OutPath} 'error:dispatch_timeout'
  Out-Error 'shot' 'dispatch_timeout' 'interactive dispatch produced no result in 60s'; exit 1
}
$json = (Get-Content -LiteralPath $resultFile -Raw -Encoding UTF8).Trim()
Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue
$tag = Get-ResultAuditTag $json
Write-Audit 'shot' 'capture' @{path=$OutPath; process=$ProcessName} $tag
$json
if ($tag -ne 'ok') { exit 1 }
