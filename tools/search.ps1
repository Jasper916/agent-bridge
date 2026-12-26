# agent-bridge search v2.1.3 - file search inside allowlisted read roots (read-only)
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
$ErrorActionPreference = 'Stop'
trap { Write-Audit 'search' 'query' @{} 'error:internal_error'
  Out-Error 'search' 'internal_error' $_.Exception.Message; exit 1 }
if ($SelfTest) { Out-SelfTest 'search' }
$cfg = Get-BridgeConfig
if (-not $cfg) {
  Write-Audit 'search' 'query' @{} 'error:config_missing'
  Out-Error 'search' 'config_missing' 'config.json missing/invalid next to tools (copy config.example.json; roots must be absolute paths)'; exit 1
}
if ($Max -lt 1) { $Max = 1 }; if ($Max -gt 10000) { $Max = 10000 }
if (-not $Root) { $Root = [string](@($cfg.readRoots)[0]) }
if (-not (Test-PathAllowed $Root $cfg.readRoots)) {
  Write-Audit 'search' 'query' @{root=$Root; pattern=$Pattern} 'denied:not_allowlisted'
  Out-Error 'search' 'not_allowlisted' "root is outside readRoots: $Root"; exit 1
}
if (-not (Test-Path -LiteralPath $Root)) {
  Write-Audit 'search' 'query' @{root=$Root; pattern=$Pattern} 'error:root_not_found'
  Out-Error 'search' 'root_not_found' "root not found: $Root"; exit 1
}
# -Force includes hidden/system files inside the allowlisted root.
# Fetch Max+1 as a sentinel so truncation is reported, never silent.
# Text search scans ALL matching files (not just the first Max files)
# and stops after Max+1 hits; count is the returned count, and
# truncated=true means more exist. Hit text is capped at 500 chars.
if ($Text) {
  $raw = @(Get-ChildItem -LiteralPath $Root -Recurse -File -Force -Filter $Pattern -ErrorAction SilentlyContinue |
    Select-String -Pattern $Text -SimpleMatch -ErrorAction SilentlyContinue |
    Select-Object -First ($Max + 1))
  $truncated = $raw.Count -gt $Max
  $hits = @($raw | Select-Object -First $Max | ForEach-Object {
    $line = $_.Line.Trim()
    if ($line.Length -gt 500) { $line = $line.Substring(0,500) }
    @{path=$_.Path; line=$_.LineNumber; text=$line} })
  Write-Audit 'search' 'query' @{root=$Root; pattern=$Pattern; text=$true} "ok:$($hits.Count)"
  Out-Json ([ordered]@{tool='search'; version=$Version; ok=$true; root=$Root; pattern=$Pattern;
    count=$hits.Count; truncated=$truncated; hits=$hits})
} else {
  $raw = @(Get-ChildItem -LiteralPath $Root -Recurse -File -Force -Filter $Pattern -ErrorAction SilentlyContinue |
    Select-Object -First ($Max + 1))
  $truncated = $raw.Count -gt $Max
  $items = @($raw | Select-Object -First $Max | ForEach-Object {
    @{path=$_.FullName; size=$_.Length; modified=$_.LastWriteTime.ToString('yyyy-MM-ddTHH:mm:ssK')} })
  Write-Audit 'search' 'query' @{root=$Root; pattern=$Pattern} "ok:$($items.Count)"
  Out-Json ([ordered]@{tool='search'; version=$Version; ok=$true; root=$Root; pattern=$Pattern;
    count=$items.Count; truncated=$truncated; files=$items})
}
