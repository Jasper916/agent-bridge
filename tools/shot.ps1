# agent-bridge shot v2.1.0 - on-demand screenshot to a temp PNG inside the
# allowlisted writeRoots, for visual acceptance only. Pull it back with the
# chunked transfer, verify, then delete the temp file via fileops (confirm
# gate). Never keep screenshots long-term by default.
# Like uitree, Session 0 (SSH) dispatches into the interactive session via
# a one-time scheduled task. Select window by -ProcessName/-WindowTitle,
# or -FullScreen for the primary display. Note: a window capture copies
# screen pixels, so occluding windows will appear in the image; the tool
# never brings windows to the front (no disturbing the user).
param(
  [string]$ProcessName = '',
  [string]$WindowTitle = '',
  [switch]$FullScreen,
  [string]$OutPath = '',
  [switch]$SelfTest,
  [switch]$Inner,
  [string]$ResultPath = ''
)
. (Join-Path $PSScriptRoot 'common.ps1')
$Version = $script:BridgeVersion
if ($SelfTest) { Out-Json @{tool='shot'; version=$Version; ok=$true}; exit 0 }
$cfg = Get-BridgeConfig
if (-not $cfg) { Out-Error 'shot' 'config_missing' 'config.json not found next to tools'; exit 1 }
if (-not $OutPath) {
  $stateDir = Join-Path $PSScriptRoot '.state'
  if (-not (Test-Path $stateDir)) { New-Item -ItemType Directory -Force -Path $stateDir | Out-Null }
  $OutPath = Join-Path $stateDir ("shot-" + [guid]::NewGuid().ToString('N').Substring(0,8) + '.png')
}
if (-not (Test-PathAllowed $OutPath $cfg.writeRoots)) {
  Write-Audit 'shot' 'capture' @{path=$OutPath} 'denied:not_allowlisted'
  Out-Error 'shot' 'not_allowlisted' "path is outside writeRoots: $OutPath"; exit 1
}
$OutPath = ConvertTo-NormalPath $OutPath

function Invoke-Shot {
  Add-Type -AssemblyName System.Drawing
  Add-Type -AssemblyName System.Windows.Forms
  $rect = $null
  if ($FullScreen) {
    $rect = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
  } else {
    Add-Type -AssemblyName UIAutomationClient
    Add-Type -AssemblyName UIAutomationTypes
    $AE = [System.Windows.Automation.AutomationElement]
    $windows = $AE::RootElement.FindAll(
      [System.Windows.Automation.TreeScope]::Children,
      [System.Windows.Automation.Condition]::TrueCondition)
    foreach ($w in $windows) {
      $name = [string]$w.Current.Name
      $proc = ''
      try { $proc = (Get-Process -Id $w.Current.ProcessId -ErrorAction Stop).ProcessName } catch { }
      if ($ProcessName -and $proc -ne $ProcessName) { continue }
      if ($WindowTitle -and $name -notlike "*$WindowTitle*") { continue }
      $r = $w.Current.BoundingRectangle
      $rect = New-Object System.Drawing.Rectangle(
        [int]$r.X, [int]$r.Y, [int]$r.Width, [int]$r.Height)
      break
    }
    if (-not $rect -or $rect.Width -le 0 -or $rect.Height -le 0) {
      return [ordered]@{tool='shot'; version=$Version; ok=$false;
        error='window_not_found'; message='no matching top-level window'}
    }
  }
  $bmp = New-Object System.Drawing.Bitmap($rect.Width, $rect.Height)
  $gfx = [System.Drawing.Graphics]::FromImage($bmp)
  try {
    $gfx.CopyFromScreen($rect.Location, [System.Drawing.Point]::Empty, $rect.Size)
    $dir = Split-Path -Parent $OutPath
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $bmp.Save($OutPath, [System.Drawing.Imaging.ImageFormat]::Png)
  } finally { $gfx.Dispose(); $bmp.Dispose() }
  $item = Get-Item -LiteralPath $OutPath
  $hash = (Get-FileHash -LiteralPath $OutPath -Algorithm SHA256).Hash.ToLower()
  return [ordered]@{tool='shot'; version=$Version; ok=$true; path=$OutPath
    size=$item.Length; sha256=$hash; width=$rect.Width; height=$rect.Height}
}

$session = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
if ($Inner -or $session -ne 0) {
  $result = Invoke-Shot
  if ($ResultPath) {
    $result | ConvertTo-Json -Compress -Depth 5 |
      Set-Content -LiteralPath $ResultPath -Encoding UTF8
  } else { Out-Json $result }
  exit 0
}
$jobId = [guid]::NewGuid().ToString('N').Substring(0,8)
$stateDir = Join-Path $PSScriptRoot '.state'
if (-not (Test-Path $stateDir)) { New-Item -ItemType Directory -Force -Path $stateDir | Out-Null }
$resultFile = Join-Path $stateDir "shot-$jobId.json"
$self = Join-Path $PSScriptRoot 'shot.ps1'
$argLine = "-Inner -ResultPath `"$resultFile`" -OutPath `"$OutPath`""
if ($FullScreen) { $argLine += ' -FullScreen' }
if ($ProcessName) { $argLine += " -ProcessName `"$ProcessName`"" }
if ($WindowTitle) { $argLine += " -WindowTitle `"$WindowTitle`"" }
$ok = Invoke-InteractiveDispatch "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$self`" $argLine" $resultFile 60
if (-not $ok) {
  Write-Audit 'shot' 'capture' @{path=$OutPath} 'error:dispatch_timeout'
  Out-Error 'shot' 'dispatch_timeout' 'interactive dispatch produced no result in 60s'; exit 1
}
$json = Get-Content -LiteralPath $resultFile -Raw -Encoding UTF8
Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue
Write-Audit 'shot' 'capture' @{path=$OutPath; process=$ProcessName} 'ok'
$json.Trim()
