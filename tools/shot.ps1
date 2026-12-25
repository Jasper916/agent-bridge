# agent-bridge shot v2.1.2 - on-demand screenshot to a new temp PNG inside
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
if ($SelfTest) { Out-SelfTest 'shot' }
$cfg = Get-BridgeConfig
if (-not $cfg) {
  Write-Audit 'shot' 'capture' @{} 'error:config_missing'
  Out-Error 'shot' 'config_missing' 'config.json missing/invalid next to tools (roots must be absolute paths)'; exit 1
}
$dispatched = $false
if ($ArgsFile) {
  $a = Read-DispatchArgs $ArgsFile
  if (-not $a) {
    Write-Audit 'shot' 'capture' @{} 'denied:bad_args_path'
    Out-Error 'shot' 'bad_args_path' 'args file must be a readable JSON file inside .state'; exit 1
  }
  $dispatched = $true
  if ($a.PSObject.Properties.Name -contains 'ProcessName') { $ProcessName = [string]$a.ProcessName }
  if ($a.PSObject.Properties.Name -contains 'WindowTitle') { $WindowTitle = [string]$a.WindowTitle }
  if ($a.PSObject.Properties.Name -contains 'FullScreen') { $FullScreen = [bool]$a.FullScreen }
  if ($a.PSObject.Properties.Name -contains 'OutPath') { $OutPath = [string]$a.OutPath }
  if ($a.PSObject.Properties.Name -contains 'ResultPath') { $ResultPath = [string]$a.ResultPath }
}
if ($ResultPath -and -not (Test-StatePath $ResultPath)) {
  Write-Audit 'shot' 'capture' @{} 'denied:bad_result_path'
  Out-Error 'shot' 'bad_result_path' 'result path must be inside .state'; exit 1
}
if (-not $OutPath) {
  $roots = @($cfg.writeRoots)
  if ($roots.Count -eq 0 -or -not $roots[0]) {
    Write-Audit 'shot' 'capture' @{} 'error:no_write_root'
    Out-Error 'shot' 'no_write_root' 'config writeRoots is empty; cannot place default screenshot'; exit 1
  }
  $tmpDir = Join-Path ([string]$roots[0]) '.agent-bridge-tmp'
  $OutPath = Join-Path $tmpDir ("shot-" + [guid]::NewGuid().ToString('N').Substring(0,8) + '.png')
}
if (-not (Test-PathAllowed $OutPath $cfg.writeRoots)) {
  Write-Audit 'shot' 'capture' @{path=$OutPath} 'denied:not_allowlisted'
  Out-Error 'shot' 'not_allowlisted' "path is outside writeRoots: $OutPath"; exit 1
}
$OutPath = ConvertTo-NormalPath $OutPath
if ($OutPath -notmatch '\.png\z') {
  Write-Audit 'shot' 'capture' @{path=$OutPath} 'denied:bad_extension'
  Out-Error 'shot' 'bad_extension' "OutPath must end in .png (content is always PNG): $OutPath"; exit 1
}
if (Test-Path -LiteralPath $OutPath) {
  Write-Audit 'shot' 'capture' @{path=$OutPath} 'denied:already_exists'
  Out-Error 'shot' 'already_exists' "refusing to overwrite existing file: $OutPath (delete via fileops first or choose a new path)"; exit 1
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
    # Re-check right before saving: never overwrite, even if the file
    # appeared after the outer check (dispatch delay / race).
    if (Test-Path -LiteralPath $OutPath) {
      return [ordered]@{tool='shot'; version=$Version; ok=$false;
        error='already_exists'; message="refusing to overwrite existing file: $OutPath"}
    }
    $bmp.Save($OutPath, [System.Drawing.Imaging.ImageFormat]::Png)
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
$jobId = [guid]::NewGuid().ToString('N').Substring(0,8)
$resultFile = Join-Path (Get-BridgeStateDir) "shot-$jobId.json"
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
