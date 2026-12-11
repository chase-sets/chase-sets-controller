[CmdletBinding()]param()
$ErrorActionPreference='Stop';$root=Join-Path ([IO.Path]::GetTempPath()) ('digest-test-'+[guid]::NewGuid().ToString('N'))
function Assert-Digest([bool]$c,[string]$m){if(-not$c){throw "ASSERTION FAILED: $m"}}
function Get-DigestHeaderStamp([string]$Body){
  $header=[regex]::Match($Body,'\A\*\*Cycle digest \u2014 (?<stamp>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)\*\*\n')
  $parsed=[datetimeoffset]::MinValue
  if($header.Success -and [datetimeoffset]::TryParseExact($header.Groups['stamp'].Value,"yyyy-MM-dd'T'HH:mm:ss'Z'",[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::AssumeUniversal,[ref]$parsed)){
    return $header.Groups['stamp']
  }
}
function Test-SameDigestPublication([string]$DryBody,[string]$PostedBody,[string]$ReceiptStamp){
  $dryStamp=Get-DigestHeaderStamp $DryBody
  $postedStamp=Get-DigestHeaderStamp $PostedBody
  return ($null -ne $dryStamp -and $null -ne $postedStamp -and
    [string]::Equals($postedStamp.Value,$ReceiptStamp,[StringComparison]::Ordinal) -and
    [string]::Equals($DryBody.Remove($dryStamp.Index,$dryStamp.Length),$PostedBody.Remove($postedStamp.Index,$postedStamp.Length),[StringComparison]::Ordinal))
}
try{New-Item -ItemType Directory -Path $root|Out-Null;$log=Join-Path $root 'dispatch.jsonl';$cost=Join-Path $root 'cost.jsonl';$now=[datetimeoffset]::UtcNow
  $rows=@(
    [ordered]@{ts=$now.AddMinutes(-5).ToString('o');kind='dispatch';issue=4388;lane='lane-a'},
    [ordered]@{ts=$now.AddMinutes(-4).ToString('o');kind='enqueue';pr=9001},
    [ordered]@{ts=$now.AddMinutes(-3).ToString('o');kind='breaker-open';issue=1;pr=2},
    [ordered]@{ts=$now.AddMinutes(-2).ToString('o');kind='decision-filed';issue=4388},
    [ordered]@{ts=$now.AddSeconds(-90).ToString('o');kind='decision-filed';pr=9001},
    [ordered]@{ts=$now.AddMinutes(-1).ToString('o');kind='deploy-verified';outcome='PASS'}
  );[IO.File]::WriteAllLines($log,@($rows|ForEach-Object{$_|ConvertTo-Json -Compress}),[Text.UTF8Encoding]::new($false));[IO.File]::WriteAllText($cost,([ordered]@{ts=$now.ToString('o');transcript='synthetic-a';usd=12.5;costSource='stream-json'}|ConvertTo-Json -Compress)+"`n",[Text.UTF8Encoding]::new($false))
  $waiting=Join-Path $root 'waiting-on-todd.psd1';[IO.File]::WriteAllText($waiting,"@{ Repo = 'synthetic/chase-sets'; PinnedIssue = 909229; Assignee = 'synthetic-todd'; DoneWindowDays = 7 }",[Text.UTF8Encoding]::new($false))
  # Keep the canonical classifier but replace census collection with fixtures.
  $publisher=Join-Path $root 'digest-publish.ps1'
  Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'digest-publish.ps1') -Destination $publisher
  Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'codex-launch-boundary.psm1') -Destination $root
  $readStub=Join-Path $root 'fake-delivery.ps1'
  @'
$fixture=if ($args[0] -ceq 'api' -and $args[1] -ceq 'graphql' -and
    $args -ccontains 'owner=synthetic' -and $args -ccontains 'name=chase-sets' -and
    ($args -clike 'query=*mergeQueue(branch:"main")*totalCount*hasNextPage*title*').Count -eq 1) { 'queue' }
elseif ($args[0] -ceq 'run' -and $args[1] -ceq 'list' -and
    ($args[2..11] -join '|') -ceq '-R|synthetic/chase-sets|--workflow|Platform Deploy|--event|workflow_dispatch|--branch|main|--limit|20') { 'runs' }
elseif ($args[0] -ceq 'api' -and $args[1] -cmatch '^/repos/synthetic/chase-sets/actions/runs/([0-9]+)/attempts/([0-9]+)/jobs\?per_page=100$') {
  "jobs-$($Matches[1])-$($Matches[2])"
} elseif ($args[0] -ceq 'api' -and $args[1] -cmatch '^/repos/synthetic/chase-sets/actions/runs/([0-9]+)/attempts/([0-9]+)$') {
  "attempt-$($Matches[1])-$($Matches[2])"
} else { exit 65 }
$timeoutPath=Join-Path $PSScriptRoot "timeout-$fixture.json"
$timeoutMarker=Join-Path $PSScriptRoot 'simulate-timeout'
if (Test-Path -LiteralPath $timeoutMarker) {
  $mode=[IO.File]::ReadAllText($timeoutMarker)
  $start=[Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME $(if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' })))
  $start.UseShellExecute=$false
  $start.CreateNoWindow=$true
  foreach ($arg in @('-NoProfile','-NonInteractive','-Command','Start-Sleep -Seconds 60')) { $start.ArgumentList.Add($arg) }
  # Leave stdout and stderr inherited so the descendant holds the digest pipes.
  $child=[Diagnostics.Process]::Start($start)
  $owners=@([Diagnostics.Process]::GetCurrentProcess(),$child)
  $identities=@($owners | ForEach-Object { @{id=$_.Id;ticks=$_.StartTime.ToUniversalTime().Ticks} })
  [IO.File]::WriteAllText($timeoutPath,(ConvertTo-Json -InputObject $identities -Compress))
  if ($mode -ceq 'exit-root') { exit 0 }
  Start-Sleep -Seconds 60
  exit 67
}
$path=Join-Path $PSScriptRoot "$fixture.json"
if (-not (Test-Path -LiteralPath $path)) { exit 66 }
Get-Content -LiteralPath $path -Raw
exit 0
'@ | Set-Content -LiteralPath $readStub
  $readArgs=@{Repo='synthetic/chase-sets';GhCommand=(Join-Path $root 'absent-gh.exe')}
  $reducer=Join-Path $root 'dispatch-ownership.ps1'
  Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'dispatch-ownership.ps1') -Destination $reducer
  @'

function Get-LiveDispatchOwnership {
  param($RuntimeRoot,$ContainerRoot,$TempRoot,$DeadlineMs,[switch]$IncludeAttachedProduct)
  if($RuntimeRoot -cne $PSScriptRoot -or $ContainerRoot -cne (Split-Path -Parent $PSScriptRoot) -or $TempRoot -cne [IO.Path]::GetTempPath()){throw 'unexpected census roots'}
  if($DeadlineMs -ne (Get-DispatchFleetCensusDeadlineMs)){throw 'digest must use the shared fleet census deadline'}
  if($IncludeAttachedProduct -ne ($repo -ieq 'chase-sets/chase-sets')){throw 'attached proof is required only for the product digest'}
  [IO.File]::AppendAllText((Join-Path $PSScriptRoot 'census-calls'),"called`n")
  $fixture=Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'census.json')|ConvertFrom-Json
  if($fixture.fail){throw 'synthetic census probe failure'}
  if($fixture.extraOutput){'unexpected ownership output'}
  $fixture
}
'@ | Add-Content -LiteralPath $reducer -Encoding utf8
  '{}' | Set-Content -LiteralPath (Join-Path $root 'census.json')
  $body=& $publisher @readArgs -Tracking 4388 -DryRun -DispatchLog $log -CostLedger $cost -WaitingOnToddConfig $waiting|Out-String
  Assert-Digest ($body.Contains('**Waiting on Todd:** #909229 lists every packaged operator action') -and -not $body.Contains('Open for Todd')) 'digest does not link the synthetic pinned Waiting-on-Todd issue'
  # SYNTHETIC refused-sync and absent-assignment controls (#9228 F1): the digest
  # carries no synchronization evidence, so it links the pinned issue but never
  # asserts that Todd is assigned. A read-only stub stands in for GitHub.
  $stub=Join-Path $root 'fake-gh.ps1';[IO.File]::WriteAllText($stub,'if($args.Count -ne 2 -or $args[0] -cne ''api''){exit 1};[ordered]@{number=[int](($args[1] -split ''/'')[-1]);body=''SYNTHETIC hand-written Waiting-on-Todd body'';assignees=@()}|ConvertTo-Json -Compress',[Text.UTF8Encoding]::new($false))
  $sync=@{Config=$waiting;StatePath=(Join-Path $root 'state/waiting-on-todd.json');GhCommand=$stub;DryRun=$true};$refusal=$null
  try{& (Join-Path $PSScriptRoot 'waiting-on-todd.ps1') @sync -DispatchLog $log|Out-Null}catch{$refusal=$_.Exception.Message}
  Assert-Digest ("$refusal".StartsWith('WAITING_ON_TODD_UNSEEDED') -and -not(Test-Path -LiteralPath (Join-Path $root 'state'))) "synthetic unseeded sync was not refused: '$refusal'"
  $absent=Join-Path $root 'absent-assignment.jsonl';Copy-Item -LiteralPath $log -Destination $absent
  & (Join-Path $PSScriptRoot 'log-event.ps1') -Log dispatch -Kind todd-action -ActionId 'synthetic-absent-assignment' -Issue 909232 -ActionState now -Action 'SYNTHETIC step whose assignment is absent' -ActionTime 'synthetic minutes' -Unblocks '#909233' -OutFile $absent -NoBoard|Out-Null
  $planned=(& (Join-Path $PSScriptRoot 'waiting-on-todd.ps1') @sync -DispatchLog $absent|Out-String)|ConvertFrom-Json
  Assert-Digest ((@($planned.adds)-join',') -ceq '909232' -and $planned.dryRun) 'synthetic Now issue was not left unassigned by the dry-run sync'
  $absentBody=& $publisher @readArgs -Tracking 4388 -DryRun -DispatchLog $absent -CostLedger $cost -WaitingOnToddConfig $waiting|Out-String
  foreach($control in @(@{name='refused-sync';text=$body},@{name='absent-assignment';text=$absentBody})){
    Assert-Digest ($control.text.Contains('**Waiting on Todd:** #909229 lists every packaged operator action.') -and $control.text -notmatch '(?i)assign') "$($control.name) digest asserts an assignment no synchronization evidence supports"
  }
  foreach($bad in @((Join-Path $root 'absent.psd1'),$cost)){$refused=$false;try{& $publisher @readArgs -Tracking 4388 -DryRun -DispatchLog $log -CostLedger $cost -WaitingOnToddConfig $bad|Out-Null}catch{$refused=$true};Assert-Digest $refused 'digest rendered without a pinned Waiting-on-Todd issue'}
  $spendUnknown='| Spend today | unknown (daily completeness unavailable) |'
  Assert-Digest ($body.Contains($spendUnknown) -and $body.Contains('| Recorded cost, partial | USD 12.50 (stream-reported) |')) 'a cost row is partial evidence, not complete daily spend'
  $breakerUnknown='| Open breakers | unknown (no current breaker snapshot) |'
  $decisionUnknown='**Open decisions:** unknown (no current decision snapshot).'
  Assert-Digest ($body.Contains($breakerUnknown)) 'an in-tail breaker-open event is not current breaker authority'
  Assert-Digest ($body.Contains($decisionUnknown) -and -not $body.Contains('#4388')) 'identified and unidentified decision filings are not current operator tasks'
  $deployUnknown='| Real deploy | unknown (Platform Deploy run list request failed) |'
  $queueUnknown='| Merge queue | unknown (merge queue request failed) |'
  Assert-Digest ($body.Contains($queueUnknown)) 'a literal enqueue receipt does not establish current queue occupancy'
  $ownershipLog=Join-Path $root 'historical-dispatch.jsonl'
  [IO.File]::WriteAllLines($ownershipLog,@(1..105|ForEach-Object{[ordered]@{kind='dispatch';lane="historic-$_";ts=$now.ToString('o')}|ConvertTo-Json -Compress}))
  # Confirmed exact-head fallback receipts lack a literal enqueue row, but
  # counting either kind cannot establish current membership from a tail.
  foreach($pr in 9002,9003) {
    $head=[string]($pr-9000)*40
    $receipt=[ordered]@{kind='landing-stall';landingStallSchema='landing-stall/v1';ts=$now.ToString('o');pr=$pr;head=$head
      refusalReason='HISTORY_TRUNCATED';passReceiptIdentity=('c'*64)
      enqueue=@{attempted=$true;result='confirmed';reason='DIRECT_ENQUEUE_CONFIRMED';entryId="MQE_SYNTHETIC_$pr";expectedHeadOid=$head;jump=$false}}
    [IO.File]::AppendAllText($ownershipLog,($receipt|ConvertTo-Json -Compress)+"`n")
  }
  $counts=[ordered]@{candidates=4;examined=4;active=4;inactive=0;legacyLiveOwners=0;lingeringAttempts=0;rejected=0;probeFailures=0;truncated=0}
  $census=[ordered]@{activeLanes=@(1..4|ForEach-Object{@{lane="live-$_";launchId="00000000-0000-0000-0000-00000000000$_"}});health=@{status='ok';counts=$counts;diagnostics=@()}}
  function Assert-CensusDigest($Fixture,[string]$Expected,[bool]$Called=$true){
    ConvertTo-Json -InputObject $Fixture -Depth 6 | Set-Content -LiteralPath (Join-Path $root 'census.json')
    $trace=Join-Path $root 'census-calls'
    $before=if(Test-Path -LiteralPath $trace){@(Get-Content -LiteralPath $trace).Count}else{0}
    $render=& $publisher @readArgs -Tracking 4388 -DryRun -DispatchLog $ownershipLog -CostLedger $cost -WaitingOnToddConfig $waiting|Out-String
    Assert-Digest ($render.Contains($queueUnknown)) 'confirmed fallback receipts are not a current queue count'
    Assert-Digest ($render.Contains($breakerUnknown) -and $render.Contains($decisionUnknown)) 'no breaker or decision rows in the tail does not prove zero'
    Assert-Digest ($render.Contains("| Lanes | $Expected |")) "expected lane cell '$Expected', got '$(@($render -split '\r?\n' -match '^\| Lanes')[0])'"
    $after=if(Test-Path -LiteralPath $trace){@(Get-Content -LiteralPath $trace).Count}else{0}
    Assert-Digest (($after-$before) -eq [int]$Called) 'expected exactly one canonical ownership query when the reducer is present'
  }
  Assert-CensusDigest $census '4 active'
  $readArgs.Repo='chase-sets/chase-sets'
  Assert-CensusDigest $census '4 active'
  $readArgs.Repo='synthetic/chase-sets'
  $census.activeLanes[1].lane='live-1'
  Assert-CensusDigest $census '4 active'
  $savedId=$census.activeLanes[1].launchId
  $census.activeLanes[1].launchId=$census.activeLanes[0].launchId
  Assert-CensusDigest $census 'unknown (ownership census incomplete: duplicate launch identity)'
  $census.activeLanes[1].launchId=$null
  Assert-CensusDigest $census 'unknown (ownership census incomplete: invalid launch identity)'
  $census.activeLanes[1].launchId=$savedId
  foreach($code in 'duplicate-live-ownership','future-unclassified-diagnostic') {
    $census.health.diagnostics=@(@{code=$code;lane='synthetic private lane';path='C:/synthetic/private'})
    $reason=if($code -ceq 'duplicate-live-ownership'){$code}else{'unclassified-diagnostic'}
    Assert-CensusDigest $census "unknown (ownership census incomplete: $reason)"
  }
  $census.health.diagnostics=$null
  Assert-CensusDigest $census 'unknown (ownership census incomplete)'
  $census.health.diagnostics=@()
  Assert-CensusDigest $census '4 active'
  $costFixture=Join-Path $root 'cost-controls.jsonl'
  $costToday=$now.ToString('o')
  $costYesterday=$now.AddDays(-1).ToString('o')
  $costTodayAtNegativeOffset=([datetimeoffset]::new($now.UtcDateTime.Date,[TimeSpan]::Zero)).ToOffset([TimeSpan]::FromHours(-2)).ToString('o')
  function Assert-CostDigest([string]$Expected){
    $render=& $publisher @readArgs -Tracking 4388 -DryRun -DispatchLog $ownershipLog -CostLedger $costFixture -WaitingOnToddConfig $waiting|Out-String
    $actual=@(($render -split '\r?\n') -match '^\| Recorded cost, partial \|')
    Assert-Digest ($render.Contains($spendUnknown) -and $render.Contains("| Recorded cost, partial | $Expected |")) "expected partial cost '$Expected' without claiming complete spend, got '$actual'"
    Assert-Digest ($render.Contains('| Lanes | 4 active |')) 'missing or degraded cost suppressed healthy independent ownership'
  }
  Assert-CostDigest 'unknown (cost telemetry unavailable)'
  [IO.File]::WriteAllText($costFixture,'')
  Assert-CostDigest 'unknown (no valid cost rows for UTC day)'
  $badCostRows=@(
    @{transcript='null';ts=$costToday;usd=$null;usdCurrent=99;costSource='stream-json'},
    @{transcript='negative';ts=$costToday;usd=-1;costSource='stream-json'},
    @{transcript='string';ts=$costToday;usd='9';costSource='stream-json'},
    @{transcript='unknown';ts=$costToday;usd=1;costSource='unexpected'},
    @{transcript='date-only';ts=$now.ToString('yyyy-MM-dd');usd=5;costSource='stream-json'},
    @{ts=$costToday;usd=11;costSource='stream-json'},
    @{transcript='utc-rollover';ts=$costYesterday;usd=17;costSource='stream-json'}
  )
  [IO.File]::WriteAllLines($costFixture,@($badCostRows|ForEach-Object{$_|ConvertTo-Json -Compress}))
  Assert-CostDigest 'unknown (no valid cost rows for UTC day)'
  $validCostRows=@(
    @{transcript='estimate';ts=$costToday;usd=20;costSource='stream-json'},
    @{transcript='estimate';ts=$costToday;usd=2.50;usdCurrent=88;costSource='token-derived-short-exact'},
    @{transcript='rolled-back';ts=$costToday;usd=30;costSource='stream-json'},
    @{transcript='rolled-back';ts=$costYesterday;usd=30;costSource='stream-json'},
    @{transcript='superseded-by-null';ts=$costToday;usd=30;costSource='stream-json'},
    @{transcript='superseded-by-null';ts=$costToday;usd=$null;costSource='none'},
    @{transcript='upper';ts=$costTodayAtNegativeOffset;usd=1.25;costSource='token-derived-long-upper-bound'}
  )
  [IO.File]::AppendAllLines($costFixture,([string[]]@($validCostRows|ForEach-Object{$_|ConvertTo-Json -Compress})))
  Assert-CostDigest 'USD 3.75 (token-derived estimate, token-derived upper bound)'
  function New-ObservedCostRow($Name,$When,$Usd,$Bytes,$Source='stream-json',$Model='fixture-model') {
    @{transcript=$Name;ts=([datetimeoffset]$When).AddDays(-2).ToString('o');recordedAt=$When;usd=$Usd;bytes=$Bytes;costSource=$Source;model=$Model
      dispatchBindingIdentity=('a'*64);routingPricingIdentity=('b'*64);transcriptSeriesIdentity=('d'*64)}
  }
  $observedCostRows=@(
    (New-ObservedCostRow 'delta' $costYesterday 8 100),
    (New-ObservedCostRow 'delta' $costToday 9 200),
    (New-ObservedCostRow 'delta' $costToday 10 300),
    (New-ObservedCostRow 'unpriced' $costYesterday $null 100),
    (New-ObservedCostRow 'unpriced' $costToday 40 200),
    (New-ObservedCostRow 'first-backfill' $costToday 70 300),
    (New-ObservedCostRow 'repeat' $costYesterday 99 100),
    (New-ObservedCostRow 'repeat' $costToday 99 100),
    (New-ObservedCostRow 'repriced' $costYesterday 20 100),
    (New-ObservedCostRow 'repriced' $costToday 30 100),
    (New-ObservedCostRow 'correction' $costYesterday 20 100),
    (New-ObservedCostRow 'correction' $costToday 19 200),
    (New-ObservedCostRow 'source-switch' $costYesterday 9 100),
    (New-ObservedCostRow 'source-switch' $costToday 40 200 'token-derived-short-exact'),
    @{transcript='legacy-today';ts=$costToday;usd=3;costSource='stream-json'}
  )
  [IO.File]::WriteAllLines($costFixture,([string[]]@($observedCostRows|ForEach-Object{$_|ConvertTo-Json -Compress})))
  Assert-CostDigest 'USD 5.00 (stream-reported; net newly recorded changes and legacy transcript-date amounts; some changes not provable)'
  [IO.File]::WriteAllLines($costFixture,([string[]]@($observedCostRows[5]|ConvertTo-Json -Compress)))
  Assert-CostDigest 'unknown (no comparable prior UTC-day cost baseline)'
  $badObserved=New-ObservedCostRow 'invalid-clock' $costToday 9 100
  $badObserved.recordedAt='not-a-timestamp'
  $badObserved.ts=$costToday
  [IO.File]::WriteAllLines($costFixture,([string[]]@($badObserved|ConvertTo-Json -Compress)))
  Assert-CostDigest 'unknown (malformed recorded cost timestamp)'
  $seriesCases=@(
    @{name='same transcript series with growing usage';edit={};expected='USD 1.00 (token-derived estimate; net newly recorded changes)'},
    @{name='different native launches, same transcript label and binding';edit={$latest.transcriptSeriesIdentity='e'*64}},
    @{name='historical baseline has no transcript series';edit={$prior.Remove('transcriptSeriesIdentity')}},
    @{name='invalid transcript series';edit={$latest.transcriptSeriesIdentity='not-a-series'}},
    @{name='binding changed';edit={$latest.dispatchBindingIdentity='c'*64}},
    @{name='pricing authority changed';edit={$latest.routingPricingIdentity='c'*64}},
    @{name='cumulative input reset';edit={$prior.cachedInputTokens=$latest.cachedInputTokens=0L;$prior.cacheWriteInputTokens=$latest.cacheWriteInputTokens=0L;$latest.inputTokens=0L}},
    @{name='cumulative cache-write reset';edit={$latest.cacheWriteInputTokens=0L}},
    @{name='unknown cumulative component';edit={$latest.reasoningOutputTokens=$null}},
    @{name='uncached input declined';edit={$latest.cachedInputTokens=105020L}},
    @{name='transcript observation moved backwards';edit={$latest.ts=$costYesterday; $prior.ts=$costToday}},
    @{name='same transcript time with new cost';edit={$latest.ts=$prior.ts}},
    @{name='binding missing';edit={$latest.Remove('dispatchBindingIdentity')}},
    @{name='producer observed no binding';edit={$prior.dispatchBindingIdentity=$latest.dispatchBindingIdentity='74234e98afe7498fb5daf1f36ac2d78acc339464f950703b8c019892f982b90b'}}
  )
  $seriesFailures=@()
  foreach($case in $seriesCases) {
    $prior=New-ObservedCostRow 'series' $costYesterday 1 100 'token-derived-short-exact'
    $latest=New-ObservedCostRow 'series' $costToday 2 200 'token-derived-short-exact'
    foreach($row in $prior,$latest) {
      $row.billedPriceEffectiveUtc='2026-01-01T00:00:00Z'
      $row.billedPriceInPerM=2
      $row.billedPriceOutPerM=10
      $row.pricingContextTier='short-exact'
      $row.pricingContextThresholdInputTokens=272000
      $row.inputTokens=200000L
      $row.outputTokens=100L
      $row.cachedInputTokens=100000L
      $row.cacheWriteInputTokens=1000L
      $row.reasoningOutputTokens=50L
    }
    $latest.inputTokens=205000L
    $latest.outputTokens=500100L
    $latest.reasoningOutputTokens=100L
    . $case.edit
    [IO.File]::WriteAllLines($costFixture,([string[]]@($prior,$latest|ForEach-Object{$_|ConvertTo-Json -Compress})))
    try { Assert-CostDigest ($case.expected ?? 'unknown (no comparable prior UTC-day cost baseline)') }
    catch { $seriesFailures+="$($case.name): $($_.Exception.Message)" }
  }
  Assert-Digest ($seriesFailures.Count -eq 0) ($seriesFailures -join "`n")
  $oldLine=@{transcript='old';ts=$costYesterday;usd=97;costSource='stream-json'}|ConvertTo-Json -Compress
  [IO.File]::WriteAllLines($costFixture,([string[]](@($oldLine)*5001)))
  [IO.File]::AppendAllLines($costFixture,([string[]]@($validCostRows|ForEach-Object{$_|ConvertTo-Json -Compress})))
  Assert-CostDigest 'USD 3.75 (token-derived estimate, token-derived upper bound)'
  $zeroLine=@{transcript='zero';ts=$costToday;usd=0;costSource='stream-json'}|ConvertTo-Json -Compress
  [IO.File]::WriteAllLines($costFixture,([string[]](@($zeroLine)*5000)))
  Assert-CostDigest 'USD 0.00 (stream-reported)'
  [IO.File]::AppendAllText($costFixture,"$zeroLine`n")
  Assert-CostDigest 'unknown (UTC-day cost exceeds 5,000 rows)'
  $largeDayRow=@{transcript='oversize';ts=$costToday;note=('x' * 8MB);usd=1;costSource='stream-json'}|ConvertTo-Json -Compress
  [IO.File]::WriteAllText($costFixture,"$largeDayRow`n")
  Assert-CostDigest 'unknown (UTC-day cost exceeds 8 MiB)'
  $largeDayRow=$null
  [IO.File]::WriteAllText($costFixture,('x' * 16MB)+"`n")
  [IO.File]::AppendAllLines($costFixture,([string[]]@($validCostRows|ForEach-Object{$_|ConvertTo-Json -Compress})))
  Assert-CostDigest 'USD 3.75 (token-derived estimate, token-derived upper bound; bounded ledger tail)'
  [IO.File]::AppendAllText($costFixture,"{malformed`n")
  Assert-CostDigest 'unknown (malformed cost history)'
  [IO.File]::WriteAllText($costFixture,$zeroLine)
  Assert-CostDigest 'unknown (unterminated cost history)'
  [IO.File]::WriteAllText($costFixture,"{malformed`n")
  $deployLog=Join-Path $root 'deploy-history.jsonl'
  foreach($case in @(
    @{name='staging-only';rows=$rows+@{ts=$now.ToString('o');kind='deploy-verified';outcome='PASS';note='SYNTHETIC staging-only smoke; actual deployment not checked'}},
    @{name='absent';rows=@($rows[0])},
    @{name='missing';rows=$rows+@{ts=$now.ToString('o');kind='deploy-verified'}},
    @{name='blank';rows=$rows+@{ts=$now.ToString('o');kind='deploy-verified';outcome='  '}}
  )){
    [IO.File]::WriteAllLines($deployLog,@($case.rows|ForEach-Object{$_|ConvertTo-Json -Compress}))
    $render=& $publisher @readArgs -Tracking 4388 -DryRun -DispatchLog $deployLog -CostLedger $cost -WaitingOnToddConfig $waiting|Out-String
    Assert-Digest ($render.Contains($deployUnknown)) "$($case.name) must report Real deploy unknown without an unbound historical outcome"
    Assert-Digest ($render.Contains('| Lanes | 4 active |')) "$($case.name) deploy evidence suppressed healthy independent ownership"
  }
  foreach($case in @(
    @{name='absent';content=$null},
    @{name='empty';content=''},
    @{name='malformed';content='{malformed'},
    @{name='invalid-time';content='{"ts":"not-an-instant","kind":"enqueue"}'},
    @{name='stale';content='{"ts":"2000-01-01T00:00:00Z","kind":"enqueue"}'}
  )){
    $lifecycleFixture=Join-Path $root "lifecycle-$($case.name).jsonl"
    if($null -ne $case.content){[IO.File]::WriteAllText($lifecycleFixture,$case.content)}
    $before=[datetimeoffset]::UtcNow.ToUnixTimeSeconds()
    $render=& $publisher @readArgs -Tracking 4388 -DryRun -DispatchLog $lifecycleFixture -CostLedger $cost -WaitingOnToddConfig $waiting|Out-String
    $after=[datetimeoffset]::UtcNow.ToUnixTimeSeconds()
    Assert-Digest ($render.Contains('| Lanes | 4 active |') -and $render.Contains($deployUnknown)) "$($case.name) history suppressed healthy lanes or supplied current deploy authority"
    $headerStamp=Get-DigestHeaderStamp $render
    Assert-Digest ($null -ne $headerStamp) "$($case.name) missing observation time"
    $observed=[datetimeoffset]::Parse($headerStamp.Value).ToUnixTimeSeconds()
    Assert-Digest ($observed -ge $before -and $observed -le $after) "$($case.name) header time is not the render's observation time"
  }
  $census.extraOutput=$true
  Assert-CensusDigest $census 'unknown (ownership census incomplete)'
  $census.Remove('extraOutput')
  $census.health.status='partial'
  Assert-CensusDigest $census 'unknown (ownership census incomplete: partial status)'
  $census.health.status='ok'
  $counts.active=3
  Assert-CensusDigest $census 'unknown (ownership census incomplete)'
  $counts.active=4
  foreach($field in 'legacyLiveOwners','lingeringAttempts','rejected','probeFailures','truncated'){
    $counts[$field]=1
    Assert-CensusDigest $census "unknown (ownership census incomplete: $field)"
    $counts[$field]=0
  }
  $counts.examined=3
  Assert-CensusDigest $census 'unknown (ownership census incomplete)'
  $counts.examined=4
  $counts.inactive='0'
  Assert-CensusDigest $census 'unknown (ownership census incomplete)'
  $counts.inactive=4
  $counts.active=0
  $census.activeLanes=@()
  $census.health.diagnostics=@(@{code='dispatch-owner-exited'})
  Assert-CensusDigest $census '0 active'
  $census.health.status='partial'
  $census.health.diagnostics+=@{code='worktree-outside-container';lane='synthetic private lane';path='C:/synthetic/private'}
  Assert-CensusDigest $census 'unknown (ownership census incomplete: worktree-outside-container)'
  Assert-CensusDigest @{fail=$true} 'unknown (ownership census unavailable)'
  Assert-CensusDigest @{} 'unknown (ownership census incomplete)'
  Rename-Item -LiteralPath (Join-Path $root 'dispatch-ownership.ps1') -NewName 'dispatch-ownership.missing'
  Assert-CensusDigest $census 'unknown (ownership census unavailable)' $false
  $readArgs.GhCommand=$readStub

  function Save-DeliveryFixture([string]$Name, $Value) {
    ConvertTo-Json -InputObject $Value -Depth 12 | Set-Content -LiteralPath (Join-Path $root "$Name.json")
  }
  function Get-DeliveryRows {
    (& $publisher @readArgs -Tracking 4388 -DryRun -DispatchLog $log -CostLedger $cost -WaitingOnToddConfig $waiting) -split '\r?\n' |
      Where-Object { $_ -match '^\| (Merge queue|Real deploy) \|' }
  }
  $entries=@{totalCount=0;pageInfo=@{hasNextPage=$false};nodes=@()}
  $queue=@{data=@{repository=@{nameWithOwner='synthetic/chase-sets';mergeQueue=@{entries=$entries}}}}
  Save-DeliveryFixture queue $queue
  $queueRow,$deployRow=Get-DeliveryRows
  Assert-Digest ($queueRow -ceq '| Merge queue | empty (observed) |' -and $deployRow -ceq $deployUnknown) 'a complete empty queue is not unknown, even with no deploy evidence'
  $entries.nodes=@(
    @{id='second';position=2;state='QUEUED';pullRequest=@{number=909242;title='Another change'}},
    @{id='first';position=1;state='AWAITING_CHECKS';pullRequest=@{number=909241;title="Fix [preview] | `n @team"}}
  )
  $entries.totalCount=2
  Save-DeliveryFixture queue $queue
  $queueRow,$deployRow=Get-DeliveryRows
  Assert-Digest ($queueRow -ceq '| Merge queue | 1. [#909241 Fix &#91;preview&#93; &#124; &#64;team](https://github.com/synthetic/chase-sets/pull/909241) (AWAITING_CHECKS)<br>2. [#909242 Another change](https://github.com/synthetic/chase-sets/pull/909242) (QUEUED) |') 'complete queue includes sorted positions, escaped titles, exact PR links and provider states'
  $entries.pageInfo.hasNextPage=$true
  Save-DeliveryFixture queue $queue
  Assert-Digest ((Get-DeliveryRows)[0] -ceq '| Merge queue | unknown (incomplete merge queue census) |') 'partial queue did not render any entries'
  $entries.pageInfo.hasNextPage=$false
  $entries.totalCount=3
  Save-DeliveryFixture queue $queue
  Assert-Digest ((Get-DeliveryRows)[0] -ceq '| Merge queue | unknown (incomplete merge queue census) |') 'a count mismatch did not establish queue completeness'
  $entries.totalCount=2
  $entries.nodes[0].position=1
  Save-DeliveryFixture queue $queue
  Assert-Digest ((Get-DeliveryRows)[0] -ceq '| Merge queue | unknown (invalid or duplicate merge queue entry) |') 'duplicate position was not a valid queue'
  $entries.nodes=@()
  $entries.totalCount='0'
  Save-DeliveryFixture queue $queue
  Assert-Digest ((Get-DeliveryRows)[0] -ceq '| Merge queue | unknown (malformed merge queue census) |') 'string count did not establish observed empty'
  $entries.totalCount=0
  $queue.errors=@(@{message='synthetic partial GraphQL response'})
  Save-DeliveryFixture queue $queue
  Assert-Digest ((Get-DeliveryRows)[0] -ceq '| Merge queue | unknown (native main merge queue unavailable) |') 'GraphQL errors did not become observed empty'
  $queue.Remove('errors')
  '{malformed' | Set-Content -LiteralPath (Join-Path $root 'queue.json')
  Assert-Digest ((Get-DeliveryRows)[0] -ceq '| Merge queue | unknown (merge queue malformed response) |') 'invalid GraphQL JSON did not become observed empty'
  Save-DeliveryFixture queue $queue

  function New-DeployRun([long]$Id,[int]$Second,[string]$Head,[string]$Conclusion='success',[string]$Status='completed',[int]$Attempt=1) {
    @{databaseId=$Id;attempt=$Attempt;headBranch='main';headSha=$Head;status=$Status;conclusion=$Conclusion;createdAt=('2026-12-08T15:51:{0:00}Z' -f $Second)}
  }
  function Save-DeployJobs([hashtable]$Run,[string]$Staging,[string]$Production) {
    $jobs = @(
      @{id=($Run.databaseId * 10 + 1);name='Deploy Staging';conclusion=$Staging},
      @{id=($Run.databaseId * 10 + 2);name='Deploy Production';conclusion=$Production}
    )
    foreach ($job in $jobs) {
      $job.run_id=$Run.databaseId; $job.run_attempt=$Run.attempt; $job.head_sha=$Run.headSha; $job.status='completed'
      $job.steps=@()
      if ($job.conclusion -cne 'skipped') {
        $job.steps=@(
          @{name='Set up job';status='completed';conclusion='success'},
          @{name="Deploy $($job.name.Split(' ')[1].ToLowerInvariant()) Kubernetes release";status='completed';conclusion=$job.conclusion}
        )
      }
    }
    $inventory=@{total_count=$jobs.Count;jobs=$jobs}
    Save-DeliveryFixture "jobs-$($Run.databaseId)-$($Run.attempt)" $inventory
    return $inventory
  }
  $green=New-DeployRun 9100 0 ('a'*40) -Attempt 2
  $null=Save-DeployJobs $green success success
  Save-DeliveryFixture runs @($green)
  $queueRow,$deployRow=Get-DeliveryRows
  $actions='https://github.com/synthetic/chase-sets/actions/runs'
  Assert-Digest ($queueRow -ceq '| Merge queue | empty (observed) |' -and
    $deployRow -ceq "| Real deploy | [run 9100 attempt 2]($actions/9100/attempts/2) (workflow head $($green.headSha); deployed commit unknown): [Deploy Staging]($actions/9100/job/91001): success; [Deploy Production]($actions/9100/job/91002): success |") 'executed jobs link to the exact run, attempt and workflow head without claiming the deployed commit'
  $red=New-DeployRun 9101 1 ('b'*40) failure -Attempt 2
  $redJobs=Save-DeployJobs $red success failure
  Save-DeliveryFixture runs @($red,$green)
  $deployRow=(Get-DeliveryRows)[1]
  Assert-Digest ($deployRow.Contains($red.headSha) -and $deployRow.Contains("[Deploy Production]($actions/9101/job/91012): failure") -and
    -not $deployRow.Contains($green.headSha)) 'a newer actual production failure is not hidden behind the prior green'
  Save-DeliveryFixture runs @($green,$red)
  Assert-Digest ((Get-DeliveryRows)[1] -ceq '| Real deploy | unknown (invalid Platform Deploy run identity or order) |') 'disordered completed runs must not yield an older green'
  $pending=New-DeployRun 9102 2 ('c'*40) '' in_progress
  Save-DeliveryFixture runs @($pending,$red,$green)
  $deployRow=(Get-DeliveryRows)[1]
  Assert-Digest ($deployRow.Contains($red.headSha) -and $deployRow.Contains(': failure; newer:') -and
    $deployRow.Contains("[run 9102 attempt 1]($actions/9102/attempts/1) in flight") -and -not $deployRow.Contains($pending.headSha)) 'in-flight successor does not replace a completed red'
  $retry=$red.Clone()
  $retry.attempt=3; $retry.status='in_progress'; $retry.conclusion=''
  Save-DeliveryFixture runs @($retry,$green)
  $deployRow=(Get-DeliveryRows)[1]
  Assert-Digest ($deployRow.StartsWith('| Real deploy | unknown (prior deploy attempt request failed') -and
    -not $deployRow.Contains($green.headSha)) 'an unavailable earlier attempt cannot reveal older green as current'
  Save-DeliveryFixture attempt-9101-2 @{id=9101;run_attempt=2;head_branch='main';head_sha=$red.headSha;status='completed';conclusion='failure'}
  $deployRow=(Get-DeliveryRows)[1]
  Assert-Digest ($deployRow.Contains("[run 9101 attempt 2]($actions/9101/attempts/2)") -and
    $deployRow.Contains("[run 9101 attempt 3]($actions/9101/attempts/3) in flight") -and
    $deployRow.Contains("[Deploy Production]($actions/9101/job/91012): failure") -and
    -not $deployRow.Contains($green.headSha)) 'an in-flight retry must not hide a completed red from the same run'
  $skips=@(3..5 | ForEach-Object {
    $skip=New-DeployRun (9100+$_) $_ ('d'*40)
    $null=Save-DeployJobs $skip skipped skipped
    $skip
  } | Sort-Object databaseId -Descending)
  Save-DeliveryFixture runs ($skips + @($green))
  $deployRow=(Get-DeliveryRows)[1]
  Assert-Digest ($deployRow.Contains($green.headSha) -and ($deployRow.Split('no deploy needed').Count-1) -eq 3 -and
    -not $deployRow.Contains($skips[0].headSha)) 'three newer skip-only runs do not hide an older actual deploy or imply digest equality'
  $superseded=New-DeployRun 9108 8 ('c'*40)
  $supersededJobs=Save-DeployJobs $superseded success success
  foreach ($job in $supersededJobs.jobs) { $job.steps[1].conclusion='skipped' }
  Save-DeliveryFixture jobs-9108-1 $supersededJobs
  Save-DeliveryFixture runs @($superseded,$green)
  $deployRow=(Get-DeliveryRows)[1]
  Assert-Digest ($deployRow.Contains($green.headSha) -and $deployRow.Contains('no deploy needed (both mutations skipped)') -and
    -not $deployRow.Contains($superseded.headSha)) 'successful setup does not turn skipped deploy mutations into a real deploy'
  $supersededJobs.jobs[1].conclusion='failure'
  Save-DeliveryFixture jobs-9108-1 $supersededJobs
  $superseded.conclusion='failure'
  Save-DeliveryFixture runs @($superseded,$green)
  $deployRow=(Get-DeliveryRows)[1]
  Assert-Digest ($deployRow.Contains($green.headSha) -and
    $deployRow.Contains("[Deploy Production]($actions/9108/job/91082): failure (mutation step skipped)") -and
    -not $deployRow.Contains($superseded.headSha)) 'a failed deploy job with a skipped mutation stays visibly failed without replacing the latest actual deploy'
  $supersededJobs.jobs[1].conclusion='success'
  $supersededJobs.jobs[1].steps=@($supersededJobs.jobs[1].steps[0])
  Save-DeliveryFixture jobs-9108-1 $supersededJobs
  Assert-Digest ((Get-DeliveryRows)[1].StartsWith('| Real deploy | unknown (deploy mutation step missing')) 'setup without a known mutation step is not green'
  $failedBeforeDeploy=New-DeployRun 9106 6 ('e'*40) failure
  $null=Save-DeployJobs $failedBeforeDeploy skipped skipped
  Save-DeliveryFixture runs @($failedBeforeDeploy,$green)
  $deployRow=(Get-DeliveryRows)[1]
  Assert-Digest ($deployRow.Contains($green.headSha) -and $deployRow.Contains('no deploy jobs executed (workflow failure)') -and
    -not $deployRow.Contains('no deploy needed')) 'a failed workflow with skipped jobs is not a successful no-deploy-needed decision'
  $unavailable=New-DeployRun 9107 7 ('f'*40)
  Save-DeliveryFixture runs @($unavailable,$green)
  $deployRow=(Get-DeliveryRows)[1]
  Assert-Digest ($deployRow.StartsWith('| Real deploy | unknown (deploy job list request failed') -and
    -not $deployRow.Contains($green.headSha)) 'an unreadable newer completed run cannot silently fall back to older green'
  Save-DeliveryFixture runs @($red,$green)
  $redJobs.jobs[1].run_attempt=1
  Save-DeliveryFixture jobs-9101-2 $redJobs
  $deployRow=(Get-DeliveryRows)[1]
  Assert-Digest ($deployRow.StartsWith('| Real deploy | unknown (invalid or ambiguous deploy job evidence') -and
    -not $deployRow.Contains($green.headSha)) 'cross-attempt evidence does not grant current success or reveal older green as current'
  $redJobs.jobs=@($redJobs.jobs[0])
  $redJobs.total_count=1
  Save-DeliveryFixture jobs-9101-2 $redJobs
  $deployRow=(Get-DeliveryRows)[1]
  Assert-Digest ($deployRow.Contains('Deploy Production unknown (job missing)') -and -not $deployRow.Contains($green.headSha)) 'unobservable production cannot be inferred from executed staging'
  $redJobs.total_count=2
  Save-DeliveryFixture jobs-9101-2 $redJobs
  Assert-Digest ((Get-DeliveryRows)[1].StartsWith('| Real deploy | unknown (incomplete deploy job list')) 'partial job list cannot establish a deploy verdict'
  $greenJobs=Save-DeployJobs $green success success
  $greenJobs.jobs[1].steps=@($null)
  Save-DeliveryFixture jobs-9100-2 $greenJobs
  Save-DeliveryFixture runs @($green)
  Assert-Digest ((Get-DeliveryRows)[1].StartsWith('| Real deploy | unknown (invalid deploy step evidence')) 'a nonempty but malformed step list is not execution evidence'
  $null=Save-DeployJobs $green success success

  $timeoutMarker=Join-Path $root 'simulate-timeout'
  foreach ($mode in 'keep-root','exit-root') {
    [IO.File]::WriteAllText($timeoutMarker,$mode)
    try {
      $timer=[Diagnostics.Stopwatch]::StartNew()
      $timed=& $publisher @readArgs -Tracking 4388 -DryRun -DispatchLog $log -CostLedger $cost -WaitingOnToddConfig $waiting -GhReadTimeoutSeconds 3
      Assert-Digest ($timer.Elapsed.TotalSeconds -lt 20 -and $timed.Contains('| Merge queue | unknown (merge queue request timed out) |') -and
        $timed.Contains('| Real deploy | unknown (Platform Deploy run list request timed out) |') -and
        $timed.Contains('| Recorded cost, partial | USD 12.50 (stream-reported) |') -and
        $timed.Contains('**Waiting on Todd:** #909229')) "$mode GitHub observation timeouts must be bounded and not suppress other digest rows"
      foreach ($source in 'queue','runs') {
        $owners=Get-Content -Raw -LiteralPath (Join-Path $root "timeout-$source.json") | ConvertFrom-Json
        Assert-Digest ($owners.Count -eq 2) "$mode/$source timeout control did not start both owned processes"
        foreach ($owner in $owners) {
          $current=Get-Process -Id $owner.id -ErrorAction SilentlyContinue
          Assert-Digest ($null -eq $current -or $current.StartTime.ToUniversalTime().Ticks -ne $owner.ticks) "$mode/$source timeout left an exact fixture process alive"
        }
      }
    } finally {
      Remove-Item -LiteralPath $timeoutMarker -Force
      foreach ($file in (Get-ChildItem -LiteralPath $root -Filter 'timeout-*.json')) {
        foreach ($owner in (Get-Content -Raw -LiteralPath $file.FullName | ConvertFrom-Json)) {
          $current=Get-Process -Id $owner.id -ErrorAction SilentlyContinue
          if ($null -ne $current -and $current.StartTime.ToUniversalTime().Ticks -eq $owner.ticks) { $current.Kill($true) }
        }
        Remove-Item -LiteralPath $file.FullName -Force
      }
    }
  }

  # Synthetic capture only: never call the real GitHub CLI in this control.
  $postStub=Join-Path $root 'fake-publish.ps1'
  @'
if ($args[0] -cin @('api','run')) {
  & (Join-Path $PSScriptRoot 'fake-delivery.ps1') @args
  exit $LASTEXITCODE
}
if($args.Count -ne 7 -or ($args[0..5] -join ' ') -cne 'issue comment 909230 --repo synthetic/chase-sets --body-file'){exit 64}
$bodyPath=$args[6]
[IO.File]::AppendAllLines((Join-Path $PSScriptRoot 'post-calls'),[string[]]@($bodyPath))
[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'posted-body'),[IO.File]::ReadAllText($bodyPath))
if(Test-Path -LiteralPath (Join-Path $PSScriptRoot 'reject-post')){Write-Output 'synthetic publish rejected';exit 71}
exit 0
'@ | Set-Content -LiteralPath $postStub
  $publishArgs=@{Tracking=909230;Repo='synthetic/chase-sets';DispatchLog=$ownershipLog;CostLedger=$costFixture;WaitingOnToddConfig=$waiting;GhCommand=$postStub}
  $postCalls=Join-Path $root 'post-calls'
  $postedBody=Join-Path $root 'posted-body'
  $inputHashes=(Get-FileHash -LiteralPath @($ownershipLog,$costFixture,$waiting)).Hash -join ','
  $dryBody=& $publisher @publishArgs -DryRun
  Assert-Digest (-not (Test-Path -LiteralPath $postCalls) -and -not (Test-Path -LiteralPath $postedBody)) 'digest DryRun invoked the publisher'
  Assert-Digest (((Get-FileHash -LiteralPath @($ownershipLog,$costFixture,$waiting)).Hash -join ',') -ceq $inputHashes) 'digest DryRun changed its input files'
  $postResult=(& $publisher @publishArgs|Out-String)|ConvertFrom-Json -DateKind String
  Assert-Digest ($postResult.ok -eq $true -and $postResult.tracking -eq 909230) 'accepted synthetic publication did not report success'
  $actualPost=[IO.File]::ReadAllText($postedBody)
  Assert-Digest (Test-SameDigestPublication $dryBody $actualPost $postResult.ts) 'normal digest differed beyond observation time or did not match its receipt'
  Assert-Digest ($actualPost.Contains('| Merge queue | empty (observed) |') -and
    $actualPost.Contains("[Deploy Production]($actions/9100/job/91002): success")) 'normal publication did not contain both observed delivery cells'
  $stamp=Get-DigestHeaderStamp $actualPost
  $otherStamp=if($stamp.Value -ceq '2000-01-01T00:00:00Z'){'2000-01-01T00:00:01Z'}else{'2000-01-01T00:00:00Z'}
  $laterPost=$actualPost.Remove($stamp.Index,$stamp.Length).Insert($stamp.Index,$otherStamp)
  Assert-Digest (Test-SameDigestPublication $dryBody $laterPost $otherStamp) 'distinct valid observation time should not change the generated comparison'
  Assert-Digest (-not (Test-SameDigestPublication $dryBody $laterPost $postResult.ts)) 'mismatched post receipt accepted'
  $invisible=[char]0x200B
  Assert-Digest (-not (Test-SameDigestPublication $dryBody ($laterPost+$invisible) $otherStamp)) 'different body bytes accepted under linguistic equality'
  Assert-Digest (-not (Test-SameDigestPublication $dryBody $laterPost ($otherStamp+$invisible))) 'different receipt bytes accepted under linguistic equality'
  Assert-Digest (-not (Test-SameDigestPublication $dryBody $actualPost.Replace('Cycle digest','Synthetic wrong title') $postResult.ts)) 'changed header title accepted'
  $badStamp='2026-02-31T00:00:00Z'
  $invalidPost=$actualPost.Remove($stamp.Index,$stamp.Length).Insert($stamp.Index,$badStamp)
  Assert-Digest (-not (Test-SameDigestPublication $dryBody $invalidPost $badStamp)) 'invalid observation time accepted even with matching receipt'
  $calls=@(Get-Content -LiteralPath $postCalls)
  Assert-Digest ($calls.Count -eq 1 -and -not (Test-Path -LiteralPath $calls[0])) 'successful publication did not invoke once and remove its temporary body'
  New-Item -ItemType File -Path (Join-Path $root 'reject-post')|Out-Null
  $postFailure=$null
  $failureOutput=[Collections.Generic.List[object]]::new()
  try{& $publisher @publishArgs|ForEach-Object{$failureOutput.Add($_)}}catch{$postFailure=$_.Exception.Message}
  $calls=@(Get-Content -LiteralPath $postCalls)
  Assert-Digest ($postFailure -eq 'digest post failed: synthetic publish rejected' -and $failureOutput.Count -eq 0 -and $calls.Count -eq 2 -and -not (Test-Path -LiteralPath $calls[1])) 'failed publication was hidden, retried, or left its temporary body'

  Write-Output 'PASS digest renders native merge queue and exact deploy jobs, canonical ownership and partial spend without inferring current state from lifecycle history'
}finally{if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}}
