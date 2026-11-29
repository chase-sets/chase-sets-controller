[CmdletBinding()]param()
$ErrorActionPreference='Stop';$root=Join-Path ([IO.Path]::GetTempPath()) ('digest-test-'+[guid]::NewGuid().ToString('N'))
function Assert-Digest([bool]$c,[string]$m){if(-not$c){throw "ASSERTION FAILED: $m"}}
try{New-Item -ItemType Directory -Path $root|Out-Null;$log=Join-Path $root 'dispatch.jsonl';$cost=Join-Path $root 'cost.jsonl';$now=[datetimeoffset]::UtcNow
  $rows=@(
    [ordered]@{ts=$now.AddMinutes(-5).ToString('o');kind='dispatch';issue=4388;lane='lane-a'},
    [ordered]@{ts=$now.AddMinutes(-4).ToString('o');kind='enqueue';pr=9001},
    [ordered]@{ts=$now.AddMinutes(-3).ToString('o');kind='breaker-open';issue=1;pr=2},
    [ordered]@{ts=$now.AddMinutes(-2).ToString('o');kind='decision-filed';issue=4388},
    [ordered]@{ts=$now.AddSeconds(-90).ToString('o');kind='decision-filed';pr=9001},
    [ordered]@{ts=$now.AddMinutes(-1).ToString('o');kind='deploy-verified';outcome='PASS'}
  );[IO.File]::WriteAllLines($log,@($rows|ForEach-Object{$_|ConvertTo-Json -Compress}),[Text.UTF8Encoding]::new($false));[IO.File]::WriteAllText($cost,([ordered]@{ts=$now.ToString('o');usd=12.5}|ConvertTo-Json -Compress)+"`n",[Text.UTF8Encoding]::new($false))
  $waiting=Join-Path $root 'waiting-on-todd.psd1';[IO.File]::WriteAllText($waiting,"@{ Repo = 'synthetic/chase-sets'; PinnedIssue = 909229; Assignee = 'synthetic-todd'; DoneWindowDays = 7 }",[Text.UTF8Encoding]::new($false))
  $body=&(Join-Path $PSScriptRoot 'digest-publish.ps1') -Tracking 4388 -DryRun -DispatchLog $log -CostLedger $cost -WaitingOnToddConfig $waiting|Out-String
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
  $absentBody=&(Join-Path $PSScriptRoot 'digest-publish.ps1') -Tracking 4388 -DryRun -DispatchLog $absent -CostLedger $cost -WaitingOnToddConfig $waiting|Out-String
  foreach($control in @(@{name='refused-sync';text=$body},@{name='absent-assignment';text=$absentBody})){
    Assert-Digest ($control.text.Contains('**Waiting on Todd:** #909229 lists every packaged operator action.') -and $control.text -notmatch '(?i)assign') "$($control.name) digest asserts an assignment no synchronization evidence supports"
  }
  foreach($bad in @((Join-Path $root 'absent.psd1'),$cost)){$refused=$false;try{& (Join-Path $PSScriptRoot 'digest-publish.ps1') -Tracking 4388 -DryRun -DispatchLog $log -CostLedger $cost -WaitingOnToddConfig $bad|Out-Null}catch{$refused=$true};Assert-Digest $refused 'digest rendered without a pinned Waiting-on-Todd issue'}
  Assert-Digest ($body-match'12\.50') 'digest omitted bounded spend evidence'
  $breakerUnknown='| Open breakers | unknown (no current breaker snapshot) |'
  $decisionUnknown='**Open decisions:** unknown (no current decision snapshot).'
  Assert-Digest ($body.Contains($breakerUnknown)) 'an in-tail breaker-open event is not current breaker authority'
  Assert-Digest ($body.Contains($decisionUnknown) -and -not $body.Contains('#4388')) 'identified and unidentified decision filings are not current operator tasks'
  $deployUnknown='| Real deploy | unknown (no current deploy snapshot)'
  $deployStamp=$now.AddMinutes(-1).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ')
  Assert-Digest ($body.Contains("$deployUnknown; last recorded verification: PASS at $deployStamp |")) 'a recorded deploy outcome must be timestamped history, not current deploy health'
  $queueUnknown='| Merge queue | unknown (no current queue snapshot) |'
  Assert-Digest ($body.Contains($queueUnknown)) 'a literal enqueue receipt does not establish current queue occupancy'
  # Copy the real renderer beside a synthetic reducer, isolated from live ownership records.
  $publisher=Join-Path $root 'digest-publish.ps1'
  Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'digest-publish.ps1') -Destination $publisher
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
'@ | Set-Content -LiteralPath (Join-Path $root 'dispatch-ownership.ps1')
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
  $deployLog=Join-Path $root 'deploy-history.jsonl'
  foreach($case in @(
    @{name='absent';rows=@($rows[0]);expected="$deployUnknown |"},
    @{name='missing';rows=$rows+@{ts=$now.ToString('o');kind='deploy-verified'}},
    @{name='blank';rows=$rows+@{ts=$now.ToString('o');kind='deploy-verified';outcome='  '}}
  )){
    [IO.File]::WriteAllLines($deployLog,@($case.rows|ForEach-Object{$_|ConvertTo-Json -Compress}))
    $render=& $publisher -Tracking 4388 -DryRun -DispatchLog $deployLog -CostLedger $cost -WaitingOnToddConfig $waiting|Out-String
    $expected=if($case.expected){$case.expected}else{"$deployUnknown; last recorded verification: outcome not recorded at $($now.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ')) |"}
    Assert-Digest ($render.Contains($expected)) "$($case.name) deploy evidence must not yield a blank cell or fall back to an older outcome"
    Assert-Digest ($render.Contains('| Lanes | 4 active |')) "$($case.name) deploy evidence suppressed healthy independent ownership"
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
  Assert-CensusDigest $census '0 active'
  Assert-CensusDigest @{fail=$true} 'unknown (ownership census unavailable)'
  Assert-CensusDigest @{} 'unknown (ownership census incomplete)'
  Rename-Item -LiteralPath (Join-Path $root 'dispatch-ownership.ps1') -NewName 'dispatch-ownership.missing'
  Assert-CensusDigest $census 'unknown (ownership census unavailable)' $false
  [IO.File]::AppendAllText($log,'{malformed'+"`n",[Text.UTF8Encoding]::new($false));$failed=$false;try{& (Join-Path $PSScriptRoot 'digest-publish.ps1') -Tracking 4388 -DryRun -DispatchLog $log -CostLedger $cost -WaitingOnToddConfig $waiting|Out-Null}catch{$failed=$true};Assert-Digest $failed 'malformed lifecycle history was rendered as success'
  Write-Output 'PASS digest renders canonical ownership or unknown and preserves bounded lifecycle, spend and Waiting-on-Todd evidence'
}finally{if(Test-Path -LiteralPath $root){Remove-Item -LiteralPath $root -Recurse -Force}}
