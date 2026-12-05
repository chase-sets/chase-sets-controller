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
  Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'dispatch-ledger-reader.psm1') -Destination $root
  $reducer=Join-Path $root 'dispatch-ownership.ps1'
  Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'dispatch-ownership.ps1') -Destination $reducer
  @'

function Get-LiveDispatchOwnership {
  param($RuntimeRoot,$ContainerRoot,$TempRoot)
  if($RuntimeRoot -cne $PSScriptRoot -or $ContainerRoot -cne (Split-Path -Parent $PSScriptRoot) -or $TempRoot -cne [IO.Path]::GetTempPath()){throw 'unexpected census roots'}
  [IO.File]::AppendAllText((Join-Path $PSScriptRoot 'census-calls'),"called`n")
  $fixture=Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'census.json')|ConvertFrom-Json
  if($fixture.fail){throw 'synthetic census probe failure'}
  if($fixture.extraOutput){'unexpected ownership output'}
  $fixture
}
'@ | Add-Content -LiteralPath $reducer -Encoding utf8
  '{}' | Set-Content -LiteralPath (Join-Path $root 'census.json')
  $body=& $publisher -Tracking 4388 -DryRun -DispatchLog $log -CostLedger $cost -WaitingOnToddConfig $waiting|Out-String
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
  $absentBody=& $publisher -Tracking 4388 -DryRun -DispatchLog $absent -CostLedger $cost -WaitingOnToddConfig $waiting|Out-String
  foreach($control in @(@{name='refused-sync';text=$body},@{name='absent-assignment';text=$absentBody})){
    Assert-Digest ($control.text.Contains('**Waiting on Todd:** #909229 lists every packaged operator action.') -and $control.text -notmatch '(?i)assign') "$($control.name) digest asserts an assignment no synchronization evidence supports"
  }
  foreach($bad in @((Join-Path $root 'absent.psd1'),$cost)){$refused=$false;try{& $publisher -Tracking 4388 -DryRun -DispatchLog $log -CostLedger $cost -WaitingOnToddConfig $bad|Out-Null}catch{$refused=$true};Assert-Digest $refused 'digest rendered without a pinned Waiting-on-Todd issue'}
  $spendUnknown='| Spend today | unknown (daily completeness unavailable) |'
  Assert-Digest ($body.Contains($spendUnknown) -and $body.Contains('| Recorded cost, partial | USD 12.50 (stream-reported) |')) 'a cost row is partial evidence, not complete daily spend'
  $breakerUnknown='| Open breakers | unknown (no current breaker snapshot) |'
  $decisionUnknown='**Open decisions:** unknown (no current decision snapshot).'
  Assert-Digest ($body.Contains($breakerUnknown)) 'an in-tail breaker-open event is not current breaker authority'
  Assert-Digest ($body.Contains($decisionUnknown) -and -not $body.Contains('#4388')) 'identified and unidentified decision filings are not current operator tasks'
  $deployUnknown='| Real deploy | unknown (no current deploy snapshot) |'
  $queueUnknown='| Merge queue | unknown (no current queue snapshot) |'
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
  $census=[ordered]@{activeLanes=@(1..4|ForEach-Object{@{lane="live-$_"}});health=@{status='ok';counts=$counts;diagnostics=@()}}
  function Assert-CensusDigest($Fixture,[string]$Expected,[bool]$Called=$true){
    ConvertTo-Json -InputObject $Fixture -Depth 6 | Set-Content -LiteralPath (Join-Path $root 'census.json')
    $trace=Join-Path $root 'census-calls'
    $before=if(Test-Path -LiteralPath $trace){@(Get-Content -LiteralPath $trace).Count}else{0}
    $render=& $publisher -Tracking 4388 -DryRun -DispatchLog $ownershipLog -CostLedger $cost -WaitingOnToddConfig $waiting|Out-String
    Assert-Digest ($render.Contains($queueUnknown)) 'confirmed fallback receipts are not a current queue count'
    Assert-Digest ($render.Contains($breakerUnknown) -and $render.Contains($decisionUnknown)) 'no breaker or decision rows in the tail does not prove zero'
    Assert-Digest ($render.Contains("| Lanes | $Expected |")) "expected lane cell '$Expected', got '$(@($render -split '\r?\n' -match '^\| Lanes')[0])'"
    $after=if(Test-Path -LiteralPath $trace){@(Get-Content -LiteralPath $trace).Count}else{0}
    Assert-Digest (($after-$before) -eq [int]$Called) 'expected exactly one canonical ownership query when the reducer is present'
  }
  Assert-CensusDigest $census '4 active'
  $savedLanes=$census.activeLanes
  $census.activeLanes=@(@{lane='live-1'},@{lane='LIVE-1'},@{lane='live-3'},@{lane='live-4'})
  Assert-CensusDigest $census 'unknown (ownership census incomplete)'
  $census.activeLanes=$savedLanes
  foreach($code in 'duplicate-live-ownership','future-unclassified-diagnostic') {
    $census.health.diagnostics=@(@{code=$code})
    Assert-CensusDigest $census 'unknown (ownership census incomplete)'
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
    $render=& $publisher -Tracking 4388 -DryRun -DispatchLog $ownershipLog -CostLedger $costFixture -WaitingOnToddConfig $waiting|Out-String
    Assert-Digest ($render.Contains($spendUnknown) -and $render.Contains("| Recorded cost, partial | $Expected |")) "expected partial cost '$Expected' without claiming complete spend"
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
  $zeroLine=@{transcript='zero';ts=$costToday;usd=0;costSource='stream-json'}|ConvertTo-Json -Compress
  [IO.File]::WriteAllLines($costFixture,([string[]](@($zeroLine)*5000)))
  Assert-CostDigest 'USD 0.00 (stream-reported)'
  $dispatchAsCost=Join-Path $root 'dispatch-log.jsonl'
  [IO.File]::WriteAllText($dispatchAsCost,"$zeroLine`n")
  $wrongOwner=& $publisher -Tracking 4388 -DryRun -DispatchLog $ownershipLog -CostLedger $dispatchAsCost -WaitingOnToddConfig $waiting|Out-String
  Assert-Digest ($wrongOwner.Contains('| Recorded cost, partial | unknown (cost telemetry unavailable) |') -and $wrongOwner.Contains('| Lanes | 4 active |')) 'cost reader used dispatch history or hid healthy live ownership'
  [IO.File]::AppendAllText($costFixture,"$zeroLine`n")
  Assert-CostDigest 'unknown (cost history exceeds 5,000 rows)'
  [IO.File]::WriteAllText($costFixture,'{malformed')
  Assert-CostDigest 'unknown (malformed cost history)'
  $deployLog=Join-Path $root 'deploy-history.jsonl'
  foreach($case in @(
    @{name='staging-only';rows=$rows+@{ts=$now.ToString('o');kind='deploy-verified';outcome='PASS';note='SYNTHETIC staging-only smoke; actual deployment not checked'}},
    @{name='absent';rows=@($rows[0])},
    @{name='missing';rows=$rows+@{ts=$now.ToString('o');kind='deploy-verified'}},
    @{name='blank';rows=$rows+@{ts=$now.ToString('o');kind='deploy-verified';outcome='  '}}
  )){
    [IO.File]::WriteAllLines($deployLog,@($case.rows|ForEach-Object{$_|ConvertTo-Json -Compress}))
    $render=& $publisher -Tracking 4388 -DryRun -DispatchLog $deployLog -CostLedger $cost -WaitingOnToddConfig $waiting|Out-String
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
    $render=& $publisher -Tracking 4388 -DryRun -DispatchLog $lifecycleFixture -CostLedger $cost -WaitingOnToddConfig $waiting|Out-String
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
  Assert-CensusDigest $census 'unknown (ownership census incomplete)'
  $census.health.status='ok'
  $counts.active=3
  Assert-CensusDigest $census 'unknown (ownership census incomplete)'
  $counts.active=4
  foreach($field in 'legacyLiveOwners','lingeringAttempts','rejected','probeFailures','truncated'){
    $counts[$field]=1
    Assert-CensusDigest $census 'unknown (ownership census incomplete)'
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
  Assert-CensusDigest @{fail=$true} 'unknown (ownership census unavailable)'
  Assert-CensusDigest @{} 'unknown (ownership census incomplete)'
  Rename-Item -LiteralPath (Join-Path $root 'dispatch-ownership.ps1') -NewName 'dispatch-ownership.missing'
  Assert-CensusDigest $census 'unknown (ownership census unavailable)' $false

  # Synthetic capture only: never call the real GitHub CLI in this control.
  $postStub=Join-Path $root 'fake-publish.ps1'
  @'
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

  Write-Output 'PASS digest renders canonical ownership or unknown independently of lifecycle history and preserves spend and Waiting-on-Todd evidence'
}finally{if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}}
