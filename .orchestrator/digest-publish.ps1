<# Render bounded lifecycle evidence as the generated controller digest. #>
[CmdletBinding()]
param([Parameter(Mandatory)][int]$Tracking,[string]$Repo='chase-sets/chase-sets',[switch]$DryRun,[string]$DispatchLog,[string]$CostLedger,[string]$GhCommand='gh',[string]$WaitingOnToddConfig)
$ErrorActionPreference='Stop'
$dispatchPath=if($DispatchLog){$DispatchLog}else{Join-Path $PSScriptRoot 'dispatch-log.jsonl'}
$costPath=if($CostLedger){$CostLedger}else{Join-Path $PSScriptRoot 'cost-ledger.jsonl'}
if(-not(Test-Path -LiteralPath $dispatchPath -PathType Leaf)){throw "no lifecycle log at $dispatchPath"}
# Packaged operator actions are linked, never listed inline (SKILL.md §11, #9228).
$waitingPath=if($WaitingOnToddConfig){$WaitingOnToddConfig}else{Join-Path $PSScriptRoot 'waiting-on-todd.psd1'}
$waitingIssue=if(Test-Path -LiteralPath $waitingPath -PathType Leaf){(Import-PowerShellDataFile -LiteralPath $waitingPath).PinnedIssue}
if($waitingIssue -isnot [int] -or $waitingIssue -lt 1){throw "no pinned Waiting-on-Todd issue in $waitingPath"}
function Read-DigestRows([string]$Path,[int]$Tail){if(-not(Test-Path -LiteralPath $Path -PathType Leaf)){return @()};$rows=@();foreach($line in Get-Content -LiteralPath $Path -Tail $Tail){if(-not"$line".Trim()){continue};try{$rows+=($line|ConvertFrom-Json -DateKind String)}catch{throw "malformed lifecycle row in $Path"}};@($rows)}
function Get-DigestLaneText {
  try {
    . (Join-Path $PSScriptRoot 'dispatch-ownership.ps1')
    $census = Get-LiveDispatchOwnership -RuntimeRoot $PSScriptRoot -ContainerRoot (Split-Path -Parent $PSScriptRoot) -TempRoot ([IO.Path]::GetTempPath())
  } catch {
    return 'unknown (ownership census unavailable)'
  }
  $unknown = 'unknown (ownership census incomplete)'
  if ($census -isnot [pscustomobject] -or $census.health.status -isnot [string] -or
      $census.health.status -cne 'ok' -or $census.activeLanes -isnot [array]) { return $unknown }
  $counts = $census.health.counts
  $unresolved = @('legacyLiveOwners', 'lingeringAttempts', 'rejected', 'probeFailures', 'truncated')
  foreach ($name in @('candidates', 'examined', 'active', 'inactive') + $unresolved) {
    $value = $counts.$name
    if (($value -isnot [int] -and $value -isnot [long]) -or $value -lt 0) { return $unknown }
    if ($name -cin $unresolved -and $value -ne 0) { return $unknown }
  }
  if ($counts.candidates -ne $counts.examined -or $counts.examined -ne ($counts.active + $counts.inactive) -or
      $counts.active -ne $census.activeLanes.Count) { return $unknown }
  foreach ($owner in $census.activeLanes) {
    if ($owner.lane -isnot [string] -or [string]::IsNullOrWhiteSpace($owner.lane)) { return $unknown }
  }
  return "$($counts.active) active"
}
function Get-DigestRecordedCost([string]$Path, [datetime]$UtcDay) {
  try {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return 'unknown (cost telemetry unavailable)' }
    $lines = @(Get-Content -LiteralPath $Path -Tail 5001 -ErrorAction Stop)
  } catch {
    return 'unknown (cost telemetry unavailable)'
  }
  if ($lines.Count -eq 5001) { return 'unknown (cost history exceeds 5,000 rows)' }

  $latestByTranscript = @{}
  foreach ($line in $lines) {
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    try { $row = ConvertFrom-Json -InputObject $line -AsHashtable -NoEnumerate -DateKind String -ErrorAction Stop }
    catch { return 'unknown (malformed cost history)' }
    if ($row -isnot [System.Collections.IDictionary] -or $row.transcript -isnot [string] -or
        [string]::IsNullOrWhiteSpace($row.transcript)) { continue }
    # Match the cost producer's final append per transcript, even across UTC days.
    $latestByTranscript[$row.transcript] = $row
  }

  $sourceLabels = [ordered]@{
    'stream-json' = 'stream-reported'
    'token-derived-short-exact' = 'token-derived estimate'
    'token-derived-long-upper-bound' = 'token-derived upper bound'
  }
  $usedSources = @{}
  $culture = [Globalization.CultureInfo]::InvariantCulture
  $subtotal = 0.0
  foreach ($row in $latestByTranscript.Values) {
    $instant = [datetimeoffset]::MinValue
    if ($row.ts -isnot [string] -or $row.ts -cnotmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,7})?(Z|[+-]\d{2}:\d{2})$' -or
        -not [datetimeoffset]::TryParse($row.ts, $culture, [Globalization.DateTimeStyles]::None, [ref]$instant) -or
        $instant.UtcDateTime.Date -ne $UtcDay) { continue }
    $source = $row.costSource
    if ($source -isnot [string] -or $source -cnotin $sourceLabels.Keys) { continue }
    $usd = $row.usd
    if ($usd -isnot [int] -and $usd -isnot [long] -and $usd -isnot [double] -and
        $usd -isnot [decimal] -and $usd -isnot [bigint]) { continue }
    $amount = [double]$usd
    if (-not [double]::IsFinite($amount) -or $amount -lt 0) { continue }
    $subtotal += $amount
    $usedSources[$source] = $true
  }
  if ($usedSources.Count -eq 0) { return 'unknown (no valid cost rows for UTC day)' }
  if (-not [double]::IsFinite($subtotal)) { return 'unknown (cost subtotal out of range)' }
  $labels = @($sourceLabels.Keys | Where-Object { $usedSources.ContainsKey($_) } | ForEach-Object { $sourceLabels[$_] })
  return "USD $($subtotal.ToString('N2', $culture)) ($($labels -join ', '))"
}
$rows=Read-DigestRows $dispatchPath 500
if($rows.Count-eq0){throw 'lifecycle log has no rows'}
$latest=@($rows|Sort-Object{[datetimeoffset]::Parse([string]$_.ts)}-Descending|Select-Object -First 1)[0]
$laneText=Get-DigestLaneText
$deploy=@($rows|Where-Object{[string]$_.kind-ceq'deploy-verified'}|Sort-Object{[datetimeoffset]::Parse([string]$_.ts)}-Descending|Select-Object -First 1)
$deployText='unknown (no current deploy snapshot)'
if($deploy.Count){
  $deployStamp=[datetimeoffset]::Parse([string]$deploy[0].ts).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
  $outcome=$deploy[0].outcome
  if($outcome -isnot [string] -or [string]::IsNullOrWhiteSpace($outcome)){$outcome='outcome not recorded'}
  $deployText+="; last recorded verification: $outcome at $deployStamp"
}
$recordedCost=Get-DigestRecordedCost $costPath ([datetimeoffset]::UtcNow.UtcDateTime.Date)
$stamp=[datetimeoffset]::Parse([string]$latest.ts).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
$body=@(
  "**Cycle digest — $stamp**",'', '| | |','|---|---|',
  '| Merge queue | unknown (no current queue snapshot) |',
  "| Lanes | $laneText |",
  "| Real deploy | $deployText |",
  '| Open breakers | unknown (no current breaker snapshot) |',
  '| Spend today | unknown (daily completeness unavailable) |',
  "| Recorded cost, partial | $recordedCost |",'',
  '**Open decisions:** unknown (no current decision snapshot).','',
  "**Waiting on Todd:** #$waitingIssue lists every packaged operator action.",'',
  '<sub>Generated by `.orchestrator/digest-publish.ps1` from live ownership, bounded lifecycle and daily cost telemetry.</sub>'
) -join"`n"
if($DryRun){Write-Output $body;return}
$tmp=Join-Path ([IO.Path]::GetTempPath()) ('digest-'+[guid]::NewGuid().ToString('N')+'.md')
try{[IO.File]::WriteAllText($tmp,$body,[Text.UTF8Encoding]::new($false));$out=&$GhCommand issue comment $Tracking --repo $Repo --body-file $tmp 2>&1;if($LASTEXITCODE-ne0){throw "digest post failed: $out"};[ordered]@{ok=$true;tracking=$Tracking;ts=$stamp}|ConvertTo-Json -Compress}finally{Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue}
