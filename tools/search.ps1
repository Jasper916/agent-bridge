# agent-bridge search v2.0.0 - file search inside allowlisted read roots (read-only)
# Root must be inside config readRoots, otherwise structured refusal.
param(
  [string]$Root = '',
  [string]$Pattern = '*',
  [string]$Text = '',
  [int]$Max = 200,
  [switch]$SelfTest
)
. (Join-Path $PSScriptRoot 'common.ps1')
$Version = $script:BridgeVersion
if ($SelfTest) {
  $ok = (Test-PathAllowed 'C:\allowed\sub\f.txt' @('C:\allowed')) -and
        (-not (Test-PathAllowed 'C:\allowed\..\secret.txt' @('C:\allowed'))) -and
        (-not (Test-PathAllowed 'C:\other\f.txt' @('C:\allowed')))
  Out-Json @{tool='search'; version=$Version; ok=$ok}; exit 0
}
$cfg = Get-BridgeConfig
if (-not $cfg) { Out-Error 'search' 'config_missing' 'config.json not found next to tools; copy config.example.json'; exit 1 }
if (-not $Root) { $Root = [string](@($cfg.readRoots)[0]) }
if (-not (Test-PathAllowed $Root $cfg.readRoots)) {
  Write-Audit 'search' 'query' @{root=$Root; pattern=$Pattern} 'denied:not_allowlisted'
  Out-Error 'search' 'not_allowlisted' "root is outside readRoots: $Root"; exit 1
}
if (-not (Test-Path -LiteralPath $Root)) {
  Write-Audit 'search' 'query' @{root=$Root; pattern=$Pattern} 'error:root_not_found'
  Out-Error 'search' 'root_not_found' "root not found: $Root"; exit 1
}
$files = @(Get-ChildItem -LiteralPath $Root -Recurse -File -Filter $Pattern -ErrorAction SilentlyContinue |
  Select-Object -First $Max)
if ($Text) {
  $hits = @($files | Select-String -Pattern $Text -SimpleMatch -ErrorAction SilentlyContinue |
    Select-Object -First $Max | ForEach-Object {
      @{path=$_.Path; line=$_.LineNumber; text=$_.Line.Trim()} })
  Write-Audit 'search' 'query' @{root=$Root; pattern=$Pattern; text=$true} "ok:$($hits.Count)"
  Out-Json ([ordered]@{tool='search'; version=$Version; ok=$true; root=$Root; pattern=$Pattern;
    count=$hits.Count; hits=$hits})
} else {
  $items = @($files | ForEach-Object {
    @{path=$_.FullName; size=$_.Length; modified=$_.LastWriteTime.ToString('yyyy-MM-ddTHH:mm:ss')} })
  Write-Audit 'search' 'query' @{root=$Root; pattern=$Pattern} "ok:$($items.Count)"
  Out-Json ([ordered]@{tool='search'; version=$Version; ok=$true; root=$Root; pattern=$Pattern;
    count=$items.Count; files=$items})
}
