[CmdletBinding()]param([switch]$AuthorityOnly,[switch]$RetiredOnly,[switch]$StrictOnly,[switch]$CapacityOnly,[switch]$BoardOnly,[switch]$ToddActionOnly,[switch]$LandedOnly,[switch]$LandedSharingOnly,[switch]$NextWorkOnly)
if($CapacityOnly){& (Join-Path $PSScriptRoot 'dispatch-routing-data.test.ps1') -Case capacity-logger;return}
$ErrorActionPreference='Stop';$logger=Join-Path $PSScriptRoot 'log-event.ps1';$root=Join-Path ([IO.Path]::GetTempPath()) ('log-event-test-'+[guid]::NewGuid().ToString('N'))
. (Join-Path $PSScriptRoot 'routing-data-test-support.ps1')
$routingTestScope=Enter-RoutingDataTestScope
$oldBoardSync=$env:ORCH_BOARD_SYNC
$env:ORCH_BOARD_SYNC='1'
function Assert-Log([bool]$c,[string]$m){if(-not$c){throw "ASSERTION FAILED: $m"}}
function Assert-Refused([scriptblock]$Body,[string]$Pattern){$message='';try{&$Body}catch{$message=$_.Exception.Message};Assert-Log ($message-match$Pattern) "expected refusal $Pattern, observed $message"}
function Test-NextWorkSelectionPair {
  . (Join-Path $PSScriptRoot 'routing-data.ps1') -Library
  $route = Resolve-RoutingSelection -Row 4 -Harness codex -Model gpt-6.1-sol -Effort high -ReadOnly
  $pairPath = Join-Path $root 'next-work-pair.jsonl'
  $routeArgs = @{ Log='dispatch'; Kind='dispatch'; DispatchRoutingSchema='watchdog-dispatch-routing/v3'
    DispatchAttemptId='original-attempt'; DispatchLabel='test-next-work'; Issue=123; Lane='test-next-work'; LaneRole='implementation'
    Transcript='next-work.jsonl'; Harness='codex'; Model='gpt-6.1-sol'; Effort='high'; Row='4'; Placement='measured'
    DispatchWorktree=$root; DispatchBranch='synthetic/branch'; DispatchHead=('a'*40); PolicyGeneration=$route.policyGeneration
    RegistryAuthorityDigest=$route.registryAuthorityDigest; RoutingFamily=$route.family; RoutingSlot=$route.slot
    UsedLastKnownGood=$route.usedLastKnownGood; CapacityForecastStatus='not-evaluated'; CapacityDecisionDigest=$null
    CapacityFlip=$null; CapacityShadowFlip=$null; CapacityFlipSkip=$null; OutFile=$pairPath; NoBoard=$true }
  $sample = @{ enforcement='enforced'; laneClass='product'; action='implement'; frontierRank=2
    nextWorkGeneratedAt='2026-12-04T23:30:00.000Z'; nextWorkSha256=('b'*64); skippedAbove=@(90)
    outOfOrderReason='footprint-conflict'; outOfOrderEvidence='900001' }
  $routeArgs.NextWorkSelection = $sample | ConvertTo-Json -Compress
  $seed = '{"kind":"synthetic-prefix"}'
  [IO.File]::WriteAllLines($pairPath, [string[]]@($seed), [Text.UTF8Encoding]::new($false))
  $result = @(& $logger @routeArgs)
  $lines = [IO.File]::ReadAllLines($pairPath)
  Assert-Log ($lines.Length -eq 3 -and $lines[0] -ceq $seed -and $result.Count -eq 1 -and $result[0] -ceq $lines[1]) 'pair changes neither preceding bytes nor routing reply'
  $routingRow = $lines[1] | ConvertFrom-Json -DateKind String
  $selectionRow = $lines[2] | ConvertFrom-Json -DateKind String
  $expected = @('ts','kind','schema','attemptId','label','issue','laneRole') + @($sample.Keys) | Sort-Object -CaseSensitive
  $actual = @($selectionRow.PSObject.Properties.Name | Sort-Object -CaseSensitive)
  Assert-Log (($expected -join ',') -ceq ($actual -join ',')) 'selection row has exactly the closed fields'
  foreach ($name in @('ts','attemptId','label','issue','laneRole')) {
    Assert-Log ($selectionRow.$name -ceq $routingRow.$name) "selection $name is stamped from the routing identity"
  }
  Assert-Log ($selectionRow.schema -ceq 'next-work-selection/v1' -and $selectionRow.kind -ceq 'next-work-selection' -and
    $selectionRow.skippedAbove.Count -eq 1 -and $selectionRow.skippedAbove[0] -eq 90) 'adjacent selection retains exact schema and skip evidence'

  Import-Module (Join-Path $PSScriptRoot 'review-head-contract.psm1') -Force -DisableNameChecking
  $beforePairPath = Join-Path $root 'next-work-dispatch-only.jsonl'
  [IO.File]::WriteAllLines($beforePairPath, [string[]]@($lines[0], $lines[1]), [Text.UTF8Encoding]::new($false))
  $withoutSelection = Read-ExactHeadReviewHistory -Path $beforePairPath
  $withSelection = Read-ExactHeadReviewHistory -Path $pairPath
  Assert-Log ($withoutSelection.complete -and $withSelection.complete -and $withSelection.rows.Count -eq 3 -and
    $withSelection.rows[1].rawSha256 -ceq $withoutSelection.rows[1].rawSha256) 'selection preserves readable history and routing row identity'
  $query = Join-Path $PSScriptRoot 'dispatch-count-history.ps1'
  $attempts = & $query -DispatchIssue 123 -DispatchCandidateState open -DispatchAuthority clear -DispatchLogPath $pairPath | ConvertFrom-Json
  Assert-Log ($attempts.state -ceq 'BELOW_THRESHOLD' -and $attempts.dispatchCount -eq 1) 'selection is not a second dispatch attempt'
  $beforeReview = Reduce-ExactHeadReview -Pr 321 -CurrentHead ('a'*40) -History $withoutSelection
  $afterReview = Reduce-ExactHeadReview -Pr 321 -CurrentHead ('a'*40) -History $withSelection
  Assert-Log ($afterReview.state -ceq $beforeReview.state -and $afterReview.reason -ceq $beforeReview.reason -and
    $null -eq $afterReview.latest) 'selection does not acquire exact-head review authority'
  $beforeIntegration = Reduce-LandedIntegrationAuthority $withoutSelection 321 'synthetic/branch' ('a'*40)
  $afterIntegration = Reduce-LandedIntegrationAuthority $withSelection 321 'synthetic/branch' ('a'*40)
  Assert-Log ($afterIntegration.state -ceq $beforeIntegration.state -and $afterIntegration.reason -ceq $beforeIntegration.reason -and
    -not $afterIntegration.globalUnknown -and $afterIntegration.authorityRows.Count -eq 0) 'selection does not acquire integration authority'
  Write-Output 'PASS next-work reader compatibility: one dispatch and unchanged review and integration authority'

  $planning = $routeArgs.Clone(); $planning.LaneRole='planning'; $planning.Remove('Issue')
  $planningSelection = @{}; foreach ($field in $sample.Keys) {$planningSelection[$field]=$null}
  $planningSelection.enforcement='exempt:planning'; $planning.NextWorkSelection=$planningSelection|ConvertTo-Json -Compress
  & $logger @planning | Out-Null
  $planningRows = @(Get-Content -LiteralPath $pairPath -Tail 2 | ForEach-Object { $_ | ConvertFrom-Json -DateKind String })
  Assert-Log ($planningRows[0].kind -ceq 'dispatch' -and $planningRows[1].enforcement -ceq 'exempt:planning' -and
    $null -eq $planningRows[1].issue -and $null -eq $planningRows[1].skippedAbove) 'planning exemption has an adjacent row and explicit nulls'
  $structural = $sample.Clone(); $structural.skippedAbove=@(); $structural.outOfOrderReason='not-dispatchable'
  $structural.outOfOrderEvidence='90:STRUCTURAL_NOT_READY'
  $routeArgs.NextWorkSelection=$structural|ConvertTo-Json -Compress
  & $logger @routeArgs | Out-Null
  $recorded=Get-Content -LiteralPath $pairPath -Tail 1|ConvertFrom-Json -DateKind String
  Assert-Log ($recorded.outOfOrderReason -ceq 'not-dispatchable' -and $recorded.skippedAbove.Count -eq 0) 'structural exclusion is not an actionable skip'
  $program = $sample.Clone()
  $program.laneClass=$null; $program.action=$null; $program.frontierRank=$null; $program.skippedAbove=@()
  $program.outOfOrderReason='program-continuation'; $program.outOfOrderEvidence='program:corten-native'
  $routeArgs.NextWorkSelection=$program|ConvertTo-Json -Compress
  & $logger @routeArgs | Out-Null
  $recorded=Get-Content -LiteralPath $pairPath -Tail 1|ConvertFrom-Json -DateKind String
  Assert-Log ($recorded.kind -ceq 'next-work-selection' -and $null -eq $recorded.laneClass -and
    $recorded.outOfOrderReason -ceq 'program-continuation' -and $recorded.outOfOrderEvidence -ceq 'program:corten-native') 'unranked selection retains the exact program label'
  $unavailable = $planningSelection.Clone(); $unavailable.enforcement='unavailable'; $unavailable.producerExitCode=17
  $routeArgs.NextWorkSelection=$unavailable|ConvertTo-Json -Compress
  & $logger @routeArgs | Out-Null
  $recorded=Get-Content -LiteralPath $pairPath -Tail 1|ConvertFrom-Json -DateKind String
  Assert-Log ($recorded.enforcement -ceq 'unavailable' -and $recorded.producerExitCode -eq 17 -and
    $null -eq $recorded.outOfOrderEvidence) 'unavailable receipt records exit only'
  $repair=$planningSelection.Clone(); $repair.enforcement='exempt:pr-repair'; $repair.repairPr=321; $repair.repairPrHead='c'*40
  $routeArgs.NextWorkSelection=$repair|ConvertTo-Json -Compress
  & $logger @routeArgs | Out-Null
  $repairRows=@(Get-Content -LiteralPath $pairPath -Tail 2|ConvertFrom-Json -DateKind String)
  Assert-Log ($repairRows[0].kind -ceq 'dispatch' -and $repairRows[0].head -ceq ('a'*40) -and
    $repairRows[1].enforcement -ceq 'exempt:pr-repair' -and $repairRows[1].repairPr -eq 321 -and
    $repairRows[1].repairPrHead -ceq ('c'*40) -and $null -eq $repairRows[1].frontierRank) 'repair receipt preserves the PR head separately from local HEAD'
  $before = (Get-FileHash -LiteralPath $pairPath).Hash
  foreach ($edit in @(@{outOfOrderEvidence='program:Native'}, @{laneClass='product';action='implement';frontierRank=2;skippedAbove=@(90)})) {
    $bad=$program.Clone(); foreach ($field in $edit.Keys) {$bad[$field]=$edit[$field]}
    $routeArgs.NextWorkSelection=$bad|ConvertTo-Json -Compress
    Assert-Refused { & $logger @routeArgs | Out-Null } 'NEXT_WORK_SELECTION_INVALID'
  }
  foreach ($edit in @(@{repairPr='321'}, @{repairPr=123}, @{repairPr=0}, @{repairPrHead='invalid'},
      @{repairPrHead=$null}, @{enforcement='exempt:resume'}, @{frontierRank=1}, @{producerExitCode=17})) {
    $bad=$repair.Clone(); foreach ($field in $edit.Keys) {$bad[$field]=$edit[$field]}
    $routeArgs.NextWorkSelection=$bad|ConvertTo-Json -Compress
    Assert-Refused { & $logger @routeArgs | Out-Null } 'NEXT_WORK_SELECTION_INVALID'
  }
  $repair.Remove('repairPrHead')
  $routeArgs.NextWorkSelection=$repair|ConvertTo-Json -Compress
  Assert-Refused { & $logger @routeArgs | Out-Null } 'NEXT_WORK_SELECTION_INVALID'
  foreach ($code in @(0,'17',$null)) {
    $unavailable.producerExitCode=$code
    $routeArgs.NextWorkSelection=$unavailable|ConvertTo-Json -Compress
    Assert-Refused { & $logger @routeArgs | Out-Null } 'NEXT_WORK_SELECTION_INVALID'
  }
  $unavailable.Remove('producerExitCode')
  $routeArgs.NextWorkSelection=$unavailable|ConvertTo-Json -Compress
  Assert-Refused { & $logger @routeArgs | Out-Null } 'NEXT_WORK_SELECTION_INVALID'
  $structural.skippedAbove=@(89)
  $routeArgs.NextWorkSelection=$structural|ConvertTo-Json -Compress
  Assert-Refused { & $logger @routeArgs | Out-Null } 'NEXT_WORK_SELECTION_INVALID'
  foreach ($edit in @(@{untrustedExtra='value'}, @{frontierRank='2'}, @{skippedAbove=90}, @{skippedAbove=@(123)},
      @{outOfOrderEvidence=$null}, @{enforcement='enfor'+[char]0x00ad+'ced'}, @{nextWorkSha256='unbound'},
      @{frontierRank=1;skippedAbove=@()}, @{action='pr-open'})) {
    $bad = $sample.Clone(); foreach ($field in $edit.Keys) {$bad[$field]=$edit[$field]}
    $routeArgs.NextWorkSelection = $bad | ConvertTo-Json -Compress
    Assert-Refused { & $logger @routeArgs | Out-Null } 'NEXT_WORK_SELECTION_INVALID'
  }
  $routeArgs.NextWorkSelection = '{"enforcement":"enforced",' + (($sample | ConvertTo-Json -Compress).Substring(1))
  Assert-Refused { & $logger @routeArgs | Out-Null } 'NEXT_WORK_SELECTION_INVALID'
  $routeArgs.NextWorkSelection=$sample|ConvertTo-Json -Compress; $routeArgs.LaneRole='review'
  Assert-Refused { & $logger @routeArgs | Out-Null } 'NEXT_WORK_SELECTION_REQUIRES_ROUTING_PAIR'
  Assert-Refused { & $logger -Log dispatch -Kind next-work-selection -OutFile $pairPath -NoBoard | Out-Null } 'NEXT_WORK_SELECTION_REQUIRES_ROUTING_PAIR'
  Assert-Log ((Get-FileHash -LiteralPath $pairPath).Hash -ceq $before) 'refused selections leave both rows unwritten'
  Write-Output 'PASS next-work selection: exact adjacent routing pairs and zero-append refusal controls'
}
function Test-StrictControllerWriter {
  Import-Module (Join-Path $PSScriptRoot 'review-head-contract.psm1') -Force -DisableNameChecking
  $failures=[Collections.Generic.List[string]]::new()
  function Check-Strict([string]$Name,[scriptblock]$Body) {
    try { & $Body; Write-Output "PASS $Name" }
    catch { $failures.Add("${Name}: $($_.Exception.Message)"); Write-Output "FAIL ${Name}: $($_.Exception.Message)" }
  }
  $strictLog=Join-Path $root 'strict.jsonl'
  $seed=[Text.Encoding]::UTF8.GetBytes("{`"kind`":`"synthetic-history`"}`r`n`n")
  $base=@{Log='dispatch';Issue=908064;ControllerHead=('a'*40);Lane='synthetic-8064-review';LaneRole='review';Harness='codex';Model='gpt-6.1-sol';AuthorModel='gpt-6-astra';Effort='high';Row='11';Placement='provisional';Transcript='synthetic-8064.jsonl';ReviewerAttempt='synthetic-reviewer';AuthorAttempt='synthetic-author';ReviewAuthority='governing';OutFile=$strictLog;NoBoard=$true}
  $terminal=@{Outcome='PASS';ReviewContract='review-contract/v2';CompleteSweep=$true;Blocking=0;Candidates=0;NonBlocking=0}
  $templates=@{}
  foreach($kind in @('dispatch','review-complete')) {
    [IO.File]::WriteAllBytes($strictLog,$seed)
    $args=$base.Clone();$args.Kind=$kind
    if($kind-ceq'review-complete'){foreach($key in $terminal.Keys){$args[$key]=$terminal[$key]}}
    & $logger @args | Out-Null
    $templates[$kind]=(Get-Content $strictLog -Tail 1)|ConvertFrom-Json -DateKind String
    Assert-Log ((Get-ControllerReviewRowClassification $templates[$kind]).valid) 'synthetic baseline must classify valid'
  }
  foreach($kind in @('dispatch','review-complete')) {
    $historical=$templates[$kind].PSObject.Copy();$historical.effort='minimal'
    Assert-Log ((Get-ControllerReviewRowClassification $historical).valid) 'v2.86 minimal-effort controller evidence must remain readable'
    $historical.effort='ultra'
    Assert-Log (-not (Get-ControllerReviewRowClassification $historical).valid) 'controller evidence must refuse efforts outside the closed vocabulary'
  }
  # These writer-admitted values are red at the pinned baseline. Expected codes
  # come from the authoritative classifier applied to the same varied final row.
  $newCases=@(
    @{Field='Placement';Value='override-Todd'}, @{Field='Effort';Value='High'},
    @{Field='Row';Value='0'}, @{Field='Row';Value='16'}, @{Field='Row';Value='not-a-row'}, @{Field='Row';Value='2147483648'},
    @{Field='Harness';Value='Codex'}, @{Field='ReviewAuthority';Value='Governing'}, @{Field='ControllerHead';Value=('A'*40)},
    @{Field='Lane';Value="synthetic`nlane"}, @{Field='Lane';Value=('x'*1025)},
    @{Field='Transcript';Value="synthetic`rtranscript"}, @{Field='Transcript';Value=('x'*1025)}
  )
  foreach($kind in @('dispatch','review-complete')) {
    $label=if($kind-ceq'dispatch'){'strict-dispatch-refuses-classifier-invalid'}else{'strict-terminal-refuses-classifier-invalid'}
    $cases=@($newCases)
    if($kind-ceq'review-complete'){$cases+=@(@{Field='Outcome';Value='SKIP'},@{Field='Outcome';Value='pass'},@{Field='ReviewContract';Value='Review-contract/v2'})}
    foreach($case in $cases) {
      Check-Strict "$label/$($case.Field)/$($cases.IndexOf($case))" {
        $args=$base.Clone();$args.Kind=$kind
        if($kind-ceq'review-complete'){foreach($key in $terminal.Keys){$args[$key]=$terminal[$key]}}
        $args[$case.Field]=$case.Value
        $row=$templates[$kind]|ConvertTo-Json -Depth 20|ConvertFrom-Json -DateKind String
        $row.($case.Field)=$case.Value
        $expected=@((Get-ControllerReviewRowClassification $row).errors)
        Assert-Log ($expected.Count-gt0) 'matrix input is not classifier-invalid'
        [IO.File]::WriteAllBytes($strictLog,$seed)
        $message='';try{& $logger @args|Out-Null}catch{$message=$_.Exception.Message}
        foreach($code in $expected){Assert-Log ($message.Contains($code)) "expected-code=$code observed-message=$message"}
        Assert-Log ([Linq.Enumerable]::SequenceEqual($seed,[IO.File]::ReadAllBytes($strictLog))) 'refusal changed ledger bytes, length or newline'
        Write-Output "CONTROL $kind $($case.Field) expected-code=$($expected-join',') observed-code=$($expected-join',') bytes=$($seed.Length)"
      }
    }
  }
  # Already-refused controls exercise the existing parameter/preflight boundary,
  # not the new guard; retain its diagnostics rather than claiming baseline-red.
  $earlyCases=@(
    @{Field='Model';RowField='reviewerModel';Value='not-a-model';Pattern='exact selectable model'},
    @{Field='AuthorModel';RowField='authorModel';Value='not-a-model';Pattern='exact selectable model'},
    @{Field='ReviewerAttempt';RowField='reviewerAttempt';Value='bad attempt';Pattern='validate argument'},
    @{Field='AuthorAttempt';RowField='authorAttempt';Value='bad attempt';Pattern='validate argument'},
    @{Field='ReviewerAttempt';RowField='reviewerAttempt';Value='synthetic-author';Pattern='distinct attempts'},
    @{Field='ReviewAuthority';RowField='reviewAuthority';Value='unknown';Pattern='validate argument'},
    @{Field='Issue';RowField='issue';Value=0;Pattern='positive -Issue'}
  )
  foreach($kind in @('dispatch','review-complete')) {
    $cases=@($earlyCases)
    if($kind-ceq'review-complete'){$cases+=@(
      @{Field='ReviewContract';RowField='reviewContract';Value='invalid';Pattern='validate argument'},
      @{Field='CompleteSweep';RowField='completeSweep';Value=$false;Pattern='CompleteSweep'},
      @{Field='Candidates';RowField='findings.candidates';Value=10001;Pattern='bounded'},
      @{Field='NonBlocking';RowField='findings.nonBlocking';Value=-1;Pattern='bounded'},
      @{Field='FindingIds';RowField='findingIds';Value=@('bad');Pattern='stable uppercase'},
      @{Field='FindingIds';RowField='findingIds';Value=@('F1','F1');Pattern='duplicate'},
      @{Field='Outcome';RowField='outcome';Value='BLOCK_REPLAN';Pattern='one stable -FindingIds'}
    )}
    foreach($case in $cases){Check-Strict "already-refused/$kind/$($case.Field)/$($cases.IndexOf($case))" {
      $parameters=$base.Clone();$parameters.Kind=$kind
      if($kind-ceq'review-complete'){foreach($key in $terminal.Keys){$parameters[$key]=$terminal[$key]}}
      $parameters[$case.Field]=$case.Value
      $row=$templates[$kind]|ConvertTo-Json -Depth 20|ConvertFrom-Json -DateKind String
      if($case.RowField.StartsWith('findings.')){$row.findings.($case.RowField.Split('.')[1])=$case.Value}else{$row.($case.RowField)=$case.Value}
      $expected=@((Get-ControllerReviewRowClassification $row).errors)
      Assert-Log ($expected.Count-gt0) 'early-control field is not classifier-invalid'
      [IO.File]::WriteAllBytes($strictLog,$seed)
      Assert-Refused {& $logger @parameters|Out-Null} $case.Pattern
      Assert-Log ([Linq.Enumerable]::SequenceEqual($seed,[IO.File]::ReadAllBytes($strictLog))) 'early refusal changed ledger bytes'
      Write-Output "CONTROL already-refused classifier-code=$($expected-join',') existing-diagnostic=$($case.Pattern)"
    }}
  }
  foreach($placement in @('override-Todd','override-todd','measured','provisional')) {
    [IO.File]::WriteAllBytes($strictLog,$seed)
    $parameters=$base.Clone();$parameters.Placement=$placement
    foreach($kind in @('dispatch','review-complete')) {
      Check-Strict "strict-placement-case-controls/$kind/$placement" {
        $parameters.Kind=$kind
        if($kind-ceq'review-complete'){foreach($key in $terminal.Keys){$parameters[$key]=$terminal[$key]}}
        if($placement-ceq'override-Todd'){
          Assert-Refused {& $logger @parameters|Out-Null} 'INVALID_PLACEMENT'
          Assert-Log ([Linq.Enumerable]::SequenceEqual($seed,[IO.File]::ReadAllBytes($strictLog))) "$kind uppercase changed ledger"
        }else{
          & $logger @parameters|Out-Null
          $h=Read-ExactHeadReviewHistory $strictLog
          Assert-Log ((Get-ControllerReviewRowClassification $h.rows[-1]).valid) "$kind $placement invalid after append"
          $r=Reduce-ControllerReleaseReview -Issue $base.Issue -ControllerHead $base.ControllerHead -Mode strict-v1 -History $h
          Assert-Log ($r.state-ceq$(if($kind-ceq'dispatch'){'in-flight'}else{'authorized'})) "$kind $placement reduced to $($r.state)"
        }
      }
    }
  }
  Check-Strict 'ordinary-author-uppercase-preserved' {
    [IO.File]::WriteAllBytes($strictLog,$seed)
    & $logger -Log dispatch -Kind dispatch -Issue 908064 -Lane synthetic-author -LaneRole implementation -Harness codex -Model gpt-6-astra -Effort high -Row 7 -Placement override-Todd -Transcript synthetic-author.jsonl -OutFile $strictLog -NoBoard|Out-Null
    $row=(Get-Content $strictLog -Tail 1)|ConvertFrom-Json -DateKind String
    Assert-Log ($row.placement-ceq'override-Todd'-and$row.model-ceq'gpt-6-astra'-and$row.row-ceq'7'-and-not(Get-ControllerReviewRowClassification $row).strict) 'ordinary author tuple changed'
  }
  Check-Strict 'skip-strict-classifier-before-append' {
    $mutantRoot=Join-Path $root 'skip-strict-classifier-before-append';New-Item -ItemType Directory $mutantRoot|Out-Null
    foreach($file in @('log-event.ps1','orchestration-log-lock.psm1','review-head-contract.psm1','routing-data.ps1')){Copy-Item (Join-Path $PSScriptRoot $file) $mutantRoot}
    $mutant=Join-Path $mutantRoot 'log-event.ps1';$source=[IO.File]::ReadAllText($mutant)
    $anchor='if ($strictController -and -not $controllerCorrection) {'
    Assert-Log ($source.Split(@($anchor),[StringSplitOptions]::None).Count-eq2) 'strict classifier bypass anchor must occur exactly once'
    [IO.File]::WriteAllText($mutant,$source.Replace($anchor,'if ($false) {'))
    foreach($kind in @('dispatch','review-complete')) {
      foreach($case in @(@{Field='Placement';Value='override-Todd'},@{Field='Effort';Value='High'})) {
        $parameters=$base.Clone();$parameters.Kind=$kind;$parameters[$case.Field]=$case.Value
        if($kind-ceq'review-complete'){foreach($key in $terminal.Keys){$parameters[$key]=$terminal[$key]}}
        [IO.File]::WriteAllBytes($strictLog,$seed)
        & $mutant @parameters|Out-Null
        $h=Read-ExactHeadReviewHistory $strictLog
        Assert-Log ($h.rows.Count-eq2-and(Get-Content $strictLog).Count-eq3) 'bypass did not append exactly one row'
        $codes=@((Get-ControllerReviewRowClassification $h.rows[-1]).errors)
        Assert-Log ($codes.Count-eq1-and$codes[0]-ceq$(if($case.Field-ceq'Placement'){'INVALID_PLACEMENT'}else{'INVALID_EFFORT'})) 'bypass failed for unrelated input'
        $after=[IO.File]::ReadAllBytes($strictLog)
        Assert-Log ([Linq.Enumerable]::SequenceEqual($seed,[byte[]]$after[0..($seed.Length-1)])) 'bypass changed existing prefix'
        [IO.File]::WriteAllBytes($strictLog,$seed)
        Assert-Refused {& $logger @parameters|Out-Null} $codes[0]
        Assert-Log ([Linq.Enumerable]::SequenceEqual($seed,[IO.File]::ReadAllBytes($strictLog))) 'candidate changed same-input ledger'
        Write-Output "CONTROL skip-strict-classifier-before-append $kind $($case.Field): mutant appended=1; candidate=$($codes[0]) appended=0"
      }
    }
  }
  Assert-Log ($failures.Count-eq0) ($failures-join"`n")
}
function Test-BoardLogger {
  $entryBoardSync = $env:ORCH_BOARD_SYNC
  $env:ORCH_BOARD_SYNC = '1'
  try {
  . (Join-Path $PSScriptRoot 'board-reconcile.test.ps1') -FunctionsOnly
  foreach ($case in @('NoBoard','issue-less','disabled','failure')) {
    $caseRoot = Join-Path $root "board-bypass-$case"; [void][IO.Directory]::CreateDirectory($caseRoot)
    $caseLog = Join-Path $caseRoot 'dispatch.jsonl'
    $marker = Join-Path $caseRoot 'board-called'
    $failure = Join-Path $caseRoot 'board.ps1'
    [IO.File]::WriteAllText($failure, "[IO.File]::WriteAllText('$($marker.Replace("'","''"))','called'); throw 'synthetic board failure'")
    $parameters = @{ Log = 'dispatch'; Kind = 'lane-complete'; LaneRole = 'implementation'; OutFile = $caseLog; BoardScript = $failure }
    if ($case -ne 'issue-less') { $parameters.Issue = 908548 }
    if ($case -eq 'NoBoard') { $parameters.NoBoard = $true }
    $env:ORCH_BOARD_SYNC = if ($case -eq 'disabled') { '0' } else { '1' }
    $warnings = @()
    & $logger @parameters -WarningVariable warnings -WarningAction SilentlyContinue | Out-Null
    $rows = @(Get-Content $caseLog | ConvertFrom-Json)
    Assert-Log ($rows.Count -eq 1 -and $rows[0].kind -eq 'lane-complete') "$case committed append survives"
    Assert-Log ((Test-Path $marker) -eq ($case -eq 'failure')) "$case board invocation/zero-history bypass"
    Assert-Log (($warnings.Count -gt 0) -eq ($case -eq 'failure')) "$case fail-open warning"
    Write-Output "PASS board-bookkeeping-$case append=1"
  }
  $env:ORCH_BOARD_SYNC = '1'
  $forward = Join-Path $root 'forward.ps1'; $capture = Join-Path $root 'forward.json'
  [IO.File]::WriteAllText($forward, "param(`$Issue,`$EventKind,`$LaneRole,`$Outcome,`$ReviewAuthority,`$Pr)`n[IO.File]::WriteAllText('$($capture.Replace("'","''"))',(`$PSBoundParameters | ConvertTo-Json))")
  $forwardingBoardSync = $env:ORCH_BOARD_SYNC
  try {
    $env:ORCH_BOARD_SYNC = '0'
    $suppressedLog = Join-Path $root 'board-suppressed.jsonl'
    & $logger -Log dispatch -Kind lane-complete -Issue 908478 -LaneRole implementation -Pr 909478 -OutFile $suppressedLog -BoardScript $forward | Out-Null
    Assert-Log (-not (Test-Path $capture)) 'ORCH_BOARD_SYNC=0 suppresses board projection'
    $suppressedRows = @(Get-Content $suppressedLog | ConvertFrom-Json)
    Assert-Log ($suppressedRows.Count -eq 1 -and $suppressedRows[0].kind -eq 'lane-complete' -and $suppressedRows[0].pr -eq 909478) 'ORCH_BOARD_SYNC=0 preserves the event append'
    Write-Output 'PASS ORCH_BOARD_SYNC=0 suppresses projection and preserves append'
  } finally { $env:ORCH_BOARD_SYNC = $forwardingBoardSync }
  try {
    Remove-Item Env:ORCH_BOARD_SYNC -ErrorAction SilentlyContinue
    & $logger -Log dispatch -Kind lane-complete -Issue 908478 -LaneRole implementation -Pr 909478 -OutFile (Join-Path $root 'board-forward.jsonl') -BoardScript $forward | Out-Null
  } finally { $env:ORCH_BOARD_SYNC = $forwardingBoardSync }
  Assert-Log ((Get-Content $capture -Raw | ConvertFrom-Json).Pr -eq 909478) 'positive Pr forwarded to board-set'
  Write-Output 'PASS positive Pr forwarding'
  foreach ($kind in @('dispatch', 'review-complete')) {
    foreach ($outcome in $(if ($kind -eq 'dispatch') { @('') } else { @('PASS','BLOCK_FIXABLE','BLOCK_REPLAN') })) {
      foreach ($withPr in @($false, $true)) {
        $f = New-BoardFixture (Join-Path $root "board-$kind-$outcome-$withPr") @((New-BoardItem 908478))
        $null = Add-BoardAttempt $f 908478 'implementation'
        $null = Add-BoardAttempt $f 908478 'review' 'review'
        $wrapper = Join-Path $f.root 'board.ps1'
        $board = Join-Path $PSScriptRoot 'board-set.ps1'
        [IO.File]::WriteAllText($wrapper, "param(`$Issue,`$EventKind,`$LaneRole,`$Outcome,`$ReviewAuthority,`$Pr)`n& '$($board.Replace("'","''"))' @PSBoundParameters -DispatchLog '$($f.log.Replace("'","''"))' -GhCommand '$($f.gh.Replace("'","''"))' -Strict")
        $parameters = @{ Log='dispatch'; Kind=$kind; Issue=908478; Lane='synthetic-review'; LaneRole='review'; Transcript='review.jsonl'
          Harness='codex'; Model='gpt-6.1-sol'; AuthorModel='gpt-6-astra'; Effort='high'; Row='11'; Placement='provisional'
          ControllerHead=('a'*40); ReviewerAttempt='synthetic-reviewer'; AuthorAttempt='synthetic-author'; ReviewAuthority='governing'
          OutFile=$f.log; BoardScript=$wrapper }
        if ($withPr) { $parameters.Pr = 909478 }
        if ($kind -eq 'review-complete') {
          $parameters.Outcome=$outcome; $parameters.ReviewContract='review-contract/v2'; $parameters.CompleteSweep=$true
          $parameters.Blocking=0; $parameters.Candidates=0; $parameters.NonBlocking=0
          if ($outcome -like 'BLOCK*') { $parameters.Blocking=1; $parameters.Candidates=1; $parameters.FindingIds=@('F1') }
          if ($outcome -eq 'BLOCK_FIXABLE') { $parameters.RepairOwner='author' }
          if ($outcome -eq 'BLOCK_REPLAN') { $parameters.RepairOwner='planning-repair' }
        }
        $warnings = @()
        $caseBoardSync = $env:ORCH_BOARD_SYNC
        try {
          Remove-Item Env:ORCH_BOARD_SYNC -ErrorAction SilentlyContinue
          & $logger @parameters -WarningVariable warnings | Out-Null
        } finally { $env:ORCH_BOARD_SYNC = $caseBoardSync }
        Assert-Log ($warnings.Count -eq 0) "real logger board path did not fail open: $warnings"
        $items = @(Get-Content $f.data -Raw | ConvertFrom-Json)
        Assert-Log ($items[0].status.name -eq 'In lane') "concurrent implementation survives $kind/$outcome/Pr=$withPr"
        Assert-Log ((Get-BoardCalls $f 'mutation').Count -eq 0) 'review never demotes live implementation'
        Write-Output "PASS real logger concurrent implementation + $kind/$outcome/Pr=$withPr"
      }
    }
  }
  } finally { $env:ORCH_BOARD_SYNC = $entryBoardSync }
}
# #9228 todd-action/v1: closed schema, stable actionId, now|later|done. Synthetic
# issues and action ids only; every refusal appends nothing and never boards.
function Test-ToddActionLogger {
  $toddLog=Join-Path $root 'todd-action.jsonl';$boardMarker=Join-Path $root 'todd-board-called.txt'
  $boardStub=Join-Path $root 'todd-board-stub.ps1';Set-Content -LiteralPath $boardStub -Value "Set-Content -LiteralPath '$boardMarker' -Value called"
  $base=@{Log='dispatch';Kind='todd-action';ActionId='synthetic-9228-a1';Issue=909001;ActionState='now';Action='Synthetic packaged step';ActionTime='synthetic minutes';Unblocks='#909002';OutFile=$toddLog;BoardScript=$boardStub}
  & $logger @base|Out-Null
  $row=(Get-Content -LiteralPath $toddLog -Tail 1)|ConvertFrom-Json -DateKind String
  Assert-Log ((@($row.PSObject.Properties.Name)-join',')-ceq'ts,kind,toddActionSchema,actionId,issue,state,action,time,unblocks' -and $row.kind-ceq'todd-action' -and
    $row.toddActionSchema-ceq'todd-action/v1' -and $row.actionId-ceq'synthetic-9228-a1' -and $row.issue-eq909001 -and $row.state-ceq'now' -and
    $row.action-ceq'Synthetic packaged step' -and $row.time-ceq'synthetic minutes' -and $row.unblocks-ceq'#909002' -and $row.ts-cmatch'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$') 'todd-action row is not the closed todd-action/v1 shape'
  Assert-Log (-not(Test-Path -LiteralPath $boardMarker)) 'todd-action row moved the delivery board'
  foreach($state in @('later','done')){$next=$base.Clone();$next.ActionState=$state;& $logger @next|Out-Null}
  $second=$base.Clone();$second.ActionId='synthetic-9228-a2';& $logger @second|Out-Null
  Assert-Log (@(Get-Content -LiteralPath $toddLog).Count-eq4) 'same-issue state changes and a second action on one issue were not all appended'
  $refusals=[Collections.Generic.List[object]]::new()
  foreach($field in @('ActionId','Issue','ActionState','Action','ActionTime','Unblocks')){$case=$base.Clone();$case.Remove($field);$refusals.Add(@{name="omitted/$field";args=$case;code='TODD_ACTION_(SCHEMA_)?INVALID'})}
  foreach($mismatch in @(@{f='ActionId';v='Synthetic-9228-A1'},@{f='ActionId';v='synthetic 9228'},@{f='ActionState';v='Now'},@{f='ActionState';v='blocked'},
      @{f='Issue';v=1.5},@{f='Issue';v=0},@{f='Issue';v='-3'},@{f='Action';v="two`nlines"},@{f='Action';v=' padded'},@{f='Action';v=('x'*401)},
      @{f='ActionTime';v=('x'*81)},@{f='Unblocks';v=('x'*201)},@{f='Kind';v='Todd-Action'})){
    $case=$base.Clone();$case[$mismatch.f]=$mismatch.v;$refusals.Add(@{name="mismatch/$($mismatch.f)/$($mismatch.v)";args=$case;code='TODD_ACTION_(SCHEMA_)?INVALID'})
  }
  foreach($extra in @(@{Note='synthetic'},@{Pr=909003},@{Lane='synthetic-lane'},@{Outcome='PASS'},@{DispatchDecision='{}'})){
    $case=$base.Clone();foreach($k in $extra.Keys){$case[$k]=$extra[$k]};$refusals.Add(@{name="extra/$(@($extra.Keys)[0])";args=$case;code='TODD_ACTION_SCHEMA_INVALID'})
  }
  $foreign=@{Log='dispatch';Kind='decision-filed';Issue=909001;ActionId='synthetic-9228-a1';OutFile=$toddLog;NoBoard=$true}
  $refusals.Add(@{name='foreign-kind';args=$foreign;code='TODD_ACTION_SCHEMA_INVALID'})
  $rebound=$base.Clone();$rebound.Issue=909009;$refusals.Add(@{name='rebound-id';args=$rebound;code='TODD_ACTION_ID_CONFLICT'})
  foreach($refusal in $refusals){
    $bytes=[IO.File]::ReadAllBytes($toddLog);$arguments=$refusal.args
    $message='';try{& $logger @arguments|Out-Null}catch{$message=$_.Exception.Message}
    Assert-Log ($message-cmatch$refusal.code) "todd-action $($refusal.name): expected $($refusal.code), observed '$message'"
    Assert-Log ([Linq.Enumerable]::SequenceEqual($bytes,[IO.File]::ReadAllBytes($toddLog))) "todd-action $($refusal.name) appended a row"
  }
  Assert-Log (-not(Test-Path -LiteralPath $boardMarker)) 'a todd-action refusal moved the delivery board'
  Write-Output "PASS #9228 todd-action/v1: closed row, latest-state appends, two actions per issue, no board move; $($refusals.Count) omitted/one-field-mismatch/extra/foreign/rebound refusals append nothing"
}
function Test-LandedRetry {
  $history=Join-Path $root 'landed.jsonl'
  $stub=Join-Path $root 'census.ps1'
  $failure=Join-Path $root 'census-error.txt'
  Set-Content -LiteralPath $stub -Value @'
param($LandedPr,$LandedHead,$HistoryPath,$RuntimeRoot)
$rows=@(Get-Content -LiteralPath $HistoryPath | ForEach-Object { $_ | ConvertFrom-Json } |
  Where-Object { $_.kind -ceq 'landed' -and $_.pr -eq $LandedPr -and $_.head -ceq $LandedHead })
if ($rows.Count -ne 1) { throw "fixture expected one durable row before census, got $($rows.Count)" }
$failure=Join-Path $RuntimeRoot 'census-error.txt'
if (Test-Path -LiteralPath $failure) { throw (Get-Content -LiteralPath $failure -Raw).Trim() }
'synthetic-census-complete'
'@
  $landingParams=@{Log='dispatch';Kind='landed';Pr=908101;LandedHead=('a'*40);OutFile=$history;NoBoard=$true;LandedIntegrationScript=$stub}
  Set-Content -LiteralPath $failure -Value 'CENSUS_UNKNOWN_NATIVE_MERGEABILITY'
  $deferred=''
  try { & $logger @landingParams | Out-Null } catch { $deferred=$_.Exception.Message }
  $first=[IO.File]::ReadAllText($history)
  $row=$first|ConvertFrom-Json
  Assert-Log ($row.pr -eq $landingParams.Pr -and $row.head -ceq $landingParams.LandedHead) 'deferred census lost the landing'
  Set-Content -LiteralPath $failure -Value 'CENSUS_UNKNOWN_NATIVE_MERGEABILITY: pr=908102 fields=mergeStateStatus values=UNKNOWN'
  Assert-Refused { & $logger @landingParams | Out-Null } '^LANDED_ROW_RECORDED_CENSUS_DEFERRED:.*pr=908102 fields=mergeStateStatus values=UNKNOWN'

  Set-Content -LiteralPath $failure -Value 'fixture TLS handshake failure'
  $failed=''
  try { & $logger @landingParams | Out-Null } catch { $failed=$_.Exception.Message }
  Assert-Log ([IO.File]::ReadAllText($history) -ceq $first) 'same landing appended a duplicate after census failure'
  Assert-Log ($deferred -cmatch '^LANDED_ROW_RECORDED_CENSUS_DEFERRED:.*CENSUS_UNKNOWN_NATIVE_MERGEABILITY') 'unknown mergeability was not distinguished from append failure'
  Assert-Log ($failed -cmatch '^LANDED_ROW_RECORDED_CENSUS_FAILED:.*fixture TLS handshake failure') 'other follow-up failure was hidden or marked transient'

  $openIdentityParams=$landingParams.Clone()
  $openIdentityParams.OutFile=Join-Path $root 'landed-open-identity.jsonl'
  Set-Content -LiteralPath $failure -Value 'CENSUS_UNKNOWN_OPEN_PR_IDENTITY'
  $openIdentityPattern='^LANDED_ROW_RECORDED_CENSUS_FAILED:.*CENSUS_UNKNOWN_OPEN_PR_IDENTITY'
  Assert-Refused { & $logger @openIdentityParams | Out-Null } $openIdentityPattern
  $identityRows=@(Get-Content -LiteralPath $openIdentityParams.OutFile)
  $identityRow=$identityRows[0] | ConvertFrom-Json
  Assert-Log ($identityRows.Count -eq 1 -and $identityRow.kind -ceq 'landed' -and $identityRow.pr -eq $openIdentityParams.Pr -and $identityRow.head -ceq $openIdentityParams.LandedHead) 'open identity failure must leave one exact landed row'
  $identityHash=(Get-FileHash -LiteralPath $openIdentityParams.OutFile).Hash
  Assert-Refused { & $logger @openIdentityParams | Out-Null } $openIdentityPattern
  Assert-Log ((Get-FileHash -LiteralPath $openIdentityParams.OutFile).Hash -ceq $identityHash) 'open identity failure retry changed durable history'
  Write-Output 'PASS unclassified open identity failure preserves one landed row across retry'

  Remove-Item -LiteralPath $failure
  $retry=@(& $logger @landingParams)
  Assert-Log ($retry.Count -eq 2 -and $retry[0] -ceq $first.TrimEnd("`r","`n") -and $retry[1] -ceq 'synthetic-census-complete') 'retry did not return the original row and complete the census'
  Assert-Log ([IO.File]::ReadAllText($history) -ceq $first) 'successful retry touched historical bytes'

  $changed=$landingParams.Clone();$changed.LandedHead='b'*40
  & $logger @changed | Out-Null
  $changed=$landingParams.Clone();$changed.Pr++
  & $logger @changed | Out-Null
  $actual=@(Get-Content -LiteralPath $history | ForEach-Object { $_ | ConvertFrom-Json })
  Assert-Log ($actual.Count -eq 3 -and $actual[1].head -ceq ('b'*40) -and $actual[2].pr -eq 908102) 'deduplication suppressed a different PR or head'

  [IO.File]::AppendAllText($history,'{"kind":')
  $partial=[IO.File]::ReadAllText($history)
  Assert-Refused { & $logger @landingParams | Out-Null } '^LANDED_HISTORY_UNTERMINATED'
  Assert-Log ([IO.File]::ReadAllText($history) -ceq $partial) 'partial history changed on refusal'

  Set-Content -LiteralPath $stub -Value "'synthetic-census-complete'"
  $identity = '{"kind":"landed","pr":908101,"head":"' + $landingParams.LandedHead + '"}'
  $controls = @(
    $identity.Replace('908101','"908101"')
    $identity.Replace('"kind":"landed"','"kind":["landed"]')
    $identity.Replace(',"head":',',"head":null,"head":')
    ('[' + $identity + ']')
    $identity.Replace('908101','908101.0')
    $identity.Replace($landingParams.LandedHead,($landingParams.LandedHead+'\u0000'))
    $identity.Replace('"landed"','"landed\u0000"')
    $identity.Replace('"head"','"head\u0000"')
  )
  foreach ($bad in $controls) {
    Set-Content -LiteralPath $history -Value $bad
    $result = @(& $logger @landingParams)
    $rows = @(Get-Content -LiteralPath $history)
    Assert-Log ($rows.Count -eq 2 -and $rows[0] -ceq $bad -and $result[0] -ceq $rows[1]) 'noncanonical identity suppressed the canonical landing'
    $newRow = $rows[1] | ConvertFrom-Json
    Assert-Log ($newRow.pr -is [long] -and $newRow.pr -eq 908101 -and $newRow.head -ceq $landingParams.LandedHead) 'canonical landing has unexpected identity'
  }
  Write-Output 'PASS landed retry preserves one row per PR/head and keeps census failures visible'
}

function Test-LandedSharingRetry {
  if (-not $IsWindows) { return }
  $stub = Join-Path $root 'landed-sharing-census.ps1'
  Set-Content -LiteralPath $stub -Value @'
param($RuntimeRoot)
[IO.File]::AppendAllText((Join-Path $RuntimeRoot 'landed-sharing-census.txt'),"called`n")
'fixture-census-complete'
'@
  $marker = Join-Path $root 'landed-sharing-census.txt'
  $history = Join-Path $root 'landed-sharing.jsonl'
  [IO.File]::WriteAllText($history,'')
  $landingParams=@{Log='dispatch';Kind='landed';Pr=908103;LandedHead=('c'*40);OutFile=$history;NoBoard=$true;LandedIntegrationScript=$stub}
  $exclusive = [IO.File]::Open($history,[IO.FileMode]::Open,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
  $child = [PowerShell]::Create()
  try {
    [void]$child.AddScript({ param($Handle) [Threading.Thread]::Sleep(1500); $Handle.Dispose() }).AddArgument($exclusive)
    $async = $child.BeginInvoke()
    try { $result = @(& $logger @landingParams) }
    finally { [void]$child.EndInvoke($async) }
  } finally { $child.Dispose(); $exclusive.Dispose() }
  Assert-Log ($result.Count -eq 2 -and $result[1] -ceq 'fixture-census-complete') 'transient exclusive handle lost the landed write or census'
  Assert-Log (@(Get-Content -LiteralPath $history).Count -eq 1) 'transient sharing retry did not record exactly one row'

  $before = [IO.File]::ReadAllText($history)
  $exclusive = [IO.File]::Open($history,[IO.FileMode]::Open,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
  $timer = [Diagnostics.Stopwatch]::StartNew()
  try { Assert-Refused { & $logger @landingParams | Out-Null } '^ORCHESTRATION_LOG_SHARING_RETRY_EXHAUSTED' }
  finally { $timer.Stop(); $exclusive.Dispose() }
  Assert-Log ($timer.Elapsed.TotalSeconds -ge 29 -and $timer.Elapsed.TotalSeconds -lt 35) 'landed sharing retry exceeded the governed budget'
  Assert-Log (([IO.File]::ReadAllText($history) -ceq $before) -and @(Get-Content -LiteralPath $marker).Count -eq 1) 'sharing exhaustion changed the ledger or ran a second census'
  Write-Output 'PASS landed sharing transient and exhausted paths use the governed open budget'
}

try{New-Item -ItemType Directory -Path $root|Out-Null;$log=Join-Path $root 'events.jsonl';$head='a'*40
  if($LandedSharingOnly){Test-LandedSharingRetry;return}
  if(-not $AuthorityOnly -and -not $RetiredOnly -and -not $StrictOnly -and -not $BoardOnly -and -not $ToddActionOnly -and -not $NextWorkOnly){Test-LandedRetry;if($LandedOnly){return};Test-LandedSharingRetry}
  if(-not $AuthorityOnly -and -not $RetiredOnly -and -not $StrictOnly -and -not $BoardOnly -and -not $NextWorkOnly){Test-ToddActionLogger;if($ToddActionOnly){return}}
  $snapshot=Get-Content -LiteralPath (Join-Path $PSScriptRoot 'controller-skills/model-routing/capability-matrix.json') | ConvertFrom-Json
  $fixture=New-RoutingMatrixFixture -Root (Join-Path $root 'routing-state') -Snapshot $snapshot -BenchmarkRows @(New-RoutingCostBenchmarkRows)
  $env:CHASE_SETS_ROUTING_DATA_ROOT=$fixture.stateRoot;$env:CHASE_SETS_ROUTING_LKG_PATH=$fixture.lkgPath
  if ($NextWorkOnly -or -not ($AuthorityOnly -or $RetiredOnly -or $StrictOnly -or $BoardOnly)) {
    Test-NextWorkSelectionPair
    if ($NextWorkOnly) { return }
  }
  # Synthetic #8526 producer controls, separate ledger preserves existing row counts.
  $routeLog=Join-Path $root 'velocity-routing.jsonl'
  foreach($version in @('v1','v2')) {
    $route=@{Log='dispatch';Kind='dispatch';DispatchRoutingSchema="watchdog-dispatch-routing/$version";DispatchAttemptId='synthetic-8526';DispatchLabel='123-review-g1';Lane='synthetic-seat';LaneRole='implementation';Transcript='123-review-g1.jsonl';Harness='codex';Model='gpt-6.1-sol';Effort='high';Row='4';Placement='measured';DispatchWorktree=$root;DispatchBranch='synthetic/branch';DispatchHead=$head;OutFile=$routeLog;NoBoard=$true}
    if($version -ceq 'v2') {$route.PolicyGeneration=1L;$route.RegistryAuthorityDigest='synthetic-digest';$route.RoutingFamily='sol';$route.RoutingSlot='explicit';$route.UsedLastKnownGood=$false}
    & $logger @route | Out-Null
    $before=(Get-Content $routeLog -Tail 1)|ConvertFrom-Json -DateKind String
    $route.Issue=908526
    & $logger @route | Out-Null
    $after=(Get-Content $routeLog -Tail 1)|ConvertFrom-Json -DateKind String
    Assert-Log ($after.issue -eq 908526) "launch-issue-no-host-row/${version}: Issue survives routing serializer"
    $after.PSObject.Properties.Remove('issue');$after.ts=$before.ts
    Assert-Log (($before|ConvertTo-Json -Compress) -ceq ($after|ConvertTo-Json -Compress)) 'implementation routing bytes unchanged apart from issue and timestamp'
    foreach($role in @('planning','review','decision')) {
      $route.LaneRole=$role;& $logger @route | Out-Null
      $row=(Get-Content $routeLog -Tail 1)|ConvertFrom-Json -DateKind String
      Assert-Log ($row.issue -eq 908526 -and $row.laneRole -ceq $role) "launch-label-issue-resolution/$version/$role"
      foreach($absent in @('omitted','empty')) {
        $explicit=$route.Clone();$explicit.Row='0';$explicit.Remove('Placement')
        if($absent -ceq 'empty'){$explicit.Placement=''}
        $explicit.DispatchBranch=''
        & $logger @explicit | Out-Null
        $row=(Get-Content $routeLog -Tail 1)|ConvertFrom-Json -DateKind String
        Assert-Log ($null -ne $row.PSObject.Properties['placement'] -and $null -eq $row.placement -and $row.placementSource -ceq 'row-0-explicit') "$version/$role/$absent truthful absent placement"
        Assert-Log ($row.branch -ceq '' -and $row.head -ceq $head -and $row.issue -eq 908526 -and $row.laneRole -ceq $role) "$version/$role/$absent detached immutable identity"
        $bytes=[IO.File]::ReadAllBytes($routeLog)
        $invalid=$explicit.Clone();$invalid.Remove('DispatchHead')
        Assert-Refused { & $logger @invalid | Out-Null } 'requires closed'
        $invalid=$explicit.Clone();$invalid.DispatchHead='not-an-immutable-head'
        Assert-Refused { & $logger @invalid | Out-Null } 'validate argument'
        $invalid=$explicit.Clone();$invalid.LaneRole='implementation';$invalid.DispatchBranch='synthetic/branch'
        Assert-Refused { & $logger @invalid | Out-Null } 'requires closed'
        $invalid=$explicit.Clone();$invalid.LaneRole='implementation';$invalid.Placement='measured'
        Assert-Refused { & $logger @invalid | Out-Null } 'requires closed'
        Assert-Log ([Linq.Enumerable]::SequenceEqual($bytes,[IO.File]::ReadAllBytes($routeLog))) 'invalid implementation placement/branch or detached head appended no row'
      }
      $unspecified=$route.Clone();$unspecified.Remove('Placement')
      & $logger @unspecified | Out-Null
      $row=(Get-Content $routeLog -Tail 1)|ConvertFrom-Json -DateKind String
      Assert-Log ($null -eq $row.placement -and $row.placementSource -ceq 'non-implementation-unspecified' -and $row.branch -ceq 'synthetic/branch') "$version/$role nonzero row absent placement has a truthful reason"
    }
    $route.LaneRole='unknown'
    $bytes=[IO.File]::ReadAllBytes($routeLog)
    Assert-Refused { & $logger @route | Out-Null } 'LaneRole|requires closed'
    Assert-Log ([Linq.Enumerable]::SequenceEqual($bytes,[IO.File]::ReadAllBytes($routeLog))) 'unknown role appended no row'
  }
  Write-Output 'PASS launch-label-issue-resolution logger v1/v2 roles, Issue, implementation compatibility'
  Write-Output 'PASS absent-placement/detached-head v1/v2: explicit null reason, immutable head, implementation and missing-head negative controls'
  foreach($field in @('Placement','DispatchBranch')) {
    $ordinary=@{Log='dispatch';Kind='dispatch';OutFile=$routeLog;NoBoard=$true};$ordinary[$field]=''
    $bytes=[IO.File]::ReadAllBytes($routeLog)
    Assert-Refused { & $logger @ordinary | Out-Null } 'requires closed'
    Assert-Log ([Linq.Enumerable]::SequenceEqual($bytes,[IO.File]::ReadAllBytes($routeLog))) "ordinary empty $field did not gain routing exception"
  }
  if(-not $AuthorityOnly -and -not $RetiredOnly -and -not $StrictOnly){
    $boardSyncBeforeTest = $env:ORCH_BOARD_SYNC
    try {
      $env:ORCH_BOARD_SYNC = 'ambient-sentinel'
      Test-BoardLogger
      Assert-Log ($env:ORCH_BOARD_SYNC -ceq 'ambient-sentinel') 'board tests restore ambient ORCH_BOARD_SYNC'
    } finally { $env:ORCH_BOARD_SYNC = $boardSyncBeforeTest }
    if($BoardOnly){return}
  }
  if(-not $AuthorityOnly -and -not $RetiredOnly){Test-StrictControllerWriter;if($StrictOnly){return}}
  foreach($model in @('gpt-5.6-luna','gpt-5.6-terra','gpt-5.6-sol','claude-opus-5','claude-sonnet-5','gpt-6-sol')){
    Assert-Refused {& $logger -Log dispatch -Kind dispatch -Issue 8156 -Lane synthetic -LaneRole implementation -Harness $(if($model-like'claude-*'){'claude'}else{'codex'}) -Model $model -Effort high -Row 4 -Placement provisional -Transcript synthetic.jsonl -OutFile $log -NoBoard|Out-Null} "$model.*retired"
    Assert-Log (-not(Test-Path $log)) "retired $model wrote a row"
  }
  foreach($field in @('Model','AuthorModel')){
    $retiredArgs=@{Log='dispatch';Kind='verify-complete';Outcome='PASS';Model='claude-sonnet-5-5';AuthorModel='gpt-6.1-sol';OutFile=$log;NoBoard=$true}
    $retiredArgs[$field]='claude-sonnet-5'
    Assert-Refused {& $logger @retiredArgs|Out-Null} 'claude-sonnet-5.*retired'
    Assert-Log (-not(Test-Path $log)) "retired Sonnet $field wrote a terminal row"
    $retiredArgs=@{Log='dispatch';Kind='verify-complete';Outcome='PASS';Model='claude-sonnet-5-5';AuthorModel='gpt-6.1-sol';OutFile=$log;NoBoard=$true}
    $retiredArgs[$field]='gpt-6-sol'
    Assert-Refused {& $logger @retiredArgs|Out-Null} 'gpt-6-sol.*retired'
    Assert-Log (-not(Test-Path $log)) "retired Sol 6 $field wrote a terminal row"
  }
  if($RetiredOnly){Write-Output 'PASS retired dispatch and terminal selectors refused without writing';return}
  # Synthetic authority lifecycle, through the sole producer, never live history.
  $authorityLog=Join-Path $root 'synthetic-authority.jsonl'
  $binding=@{Log='dispatch';Kind='rule-change';IntegrationAuthoritySchema='landed-integration-authority/v1';Pr=908132;Issue=908130;TargetBranch='synthetic/terminal';LineageRoot='synthetic/lineage';TargetHead=$head;OutFile=$authorityLog}
  & $logger @binding -AuthorityState ELIGIBLE | Out-Null
  Import-Module (Join-Path $PSScriptRoot 'review-head-contract.psm1') -Force -DisableNameChecking
  function Read-Authority { Reduce-LandedIntegrationAuthority -History (Read-ExactHeadReviewHistory $authorityLog) -Pr 908132 -Branch 'synthetic/terminal' -Head $head }
  Assert-Log ((Read-Authority).state-ceq'ELIGIBLE') 'initial exact-head eligibility missing'
  Assert-Refused {& $logger @binding -AuthorityState ELIGIBLE|Out-Null} 'AUTHORITY_DUPLICATE'
  $citation=@{AuthorityIssue=908130;AuthorityCommentId=9000000001;OperatorAuthority='Todd:908130#9000000001';Note='Synthetic ruling read 2026-09-23T00:00:00Z: terminal stop'}
  & $logger @binding @citation -AuthorityState STOP | Out-Null
  $stop=(Read-ExactHeadReviewHistory $authorityLog).rows[-1].rawSha256
  & $logger @binding -AuthorityState ELIGIBLE | Out-Null
  Assert-Log ((Read-Authority).state-ceq'STOP'-and(Read-Authority).authorityRows[0]-ceq$stop) 'STOP-only window must accept ELIGIBLE but never admit'
  $citation.AuthorityCommentId=9000000002;$citation.OperatorAuthority='Todd:908130#9000000002';$citation.Note='Synthetic ruled planning-repair/v1 release read 2026-09-23T00:00:01Z'
  & $logger @binding @citation -AuthorityState RELEASE -Supersedes $stop | Out-Null
  Assert-Log ((Read-Authority).state-ceq'UNKNOWN') 'RELEASE alone admitted'
  & $logger @binding -AuthorityState ELIGIBLE | Out-Null
  Assert-Log ((Read-Authority).state-ceq'ELIGIBLE') 'same-head null-pair re-entry refused'
  Assert-Refused {& $logger @binding -AuthorityState ELIGIBLE|Out-Null} 'AUTHORITY_DUPLICATE'
  Assert-Refused {& $logger @binding @citation -AuthorityState RELEASE -Supersedes $stop|Out-Null} 'AUTHORITY_INVALID_RELEASE'
  $validLines=@(Get-Content $authorityLog)
  $before=[IO.File]::ReadAllText($authorityLog)
  foreach($changes in @(@{Kind='dispatch'},@{Model='gpt-6-astra'},@{TargetHead=('A'*40)},@{Pr=1.5},@{Issue=1.5},@{AuthorityIssue=1},@{Supersedes=('a'*64)},@{AuthorityState='stop'},@{IntegrationDispatchSchema='landed-integration-dispatch/v1'})){
    $bad=$binding.Clone();$bad.AuthorityState='ELIGIBLE';foreach($key in $changes.Keys){$bad[$key]=$changes[$key]}
    Assert-Refused {& $logger @bad|Out-Null} 'authority|AUTHORITY'
    Assert-Log ([IO.File]::ReadAllText($authorityLog)-ceq$before) 'invalid producer mutated history'
  }
  # Replay controls alter synthetic rows only; append order, not timestamp, governs.
  function Replay-Authority($Lines){[IO.File]::WriteAllLines($authorityLog,[string[]]$Lines);Read-Authority}
  $i=0;$inverted=@($validLines|ForEach-Object{$v=$_|ConvertFrom-Json -DateKind String;$v.ts=[datetimeoffset]::Parse('2000-01-01T00:00:00Z').AddSeconds(-$i++).ToString('o');$v|ConvertTo-Json -Compress})
  $release=$inverted[3]|ConvertFrom-Json -DateKind String
  $release.supersedes=([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($inverted[1])))).ToLowerInvariant()
  $inverted[3]=$release|ConvertTo-Json -Compress
  Assert-Log ((Replay-Authority $inverted).state-ceq'ELIGIBLE') 'timestamp ordering changed causal release'
  # Hash references bind raw bytes, so use original STOP bytes for causal controls.
  [IO.File]::WriteAllLines($authorityLog,[string[]]$validLines)
  $h=Read-ExactHeadReviewHistory $authorityLog
  Assert-Log ((Reduce-LandedIntegrationAuthority $h 908132 'synthetic/terminal' ('b'*40)).state-ceq'UNKNOWN') 'stale head admitted'
  $newHeadRow=$validLines[4]|ConvertFrom-Json -DateKind String;$newHeadRow.targetHead='b'*40
  Assert-Log ((Replay-Authority @($validLines+($newHeadRow|ConvertTo-Json -Compress))).state-ceq'UNKNOWN') 'older head eligibility survived a newer live row'
  foreach($case in @('missing','cross-pr','cross-branch','duplicate','reversed','extra','date-only','wrong-kind','mixed-schema','missing-schema','fractional-issue')){
    $release=$validLines[3]|ConvertFrom-Json -DateKind String
    $lines=@($validLines)
    switch($case){
      'missing' {$release.supersedes='f'*64}
      'cross-pr' {$release.pr=908133}
      'cross-branch' {$release.targetBranch='synthetic/other'}
      'duplicate' {$lines+= $validLines[3]}
      'reversed' {$lines=@($validLines[3],$validLines[1],$validLines[4])}
      'extra' {$release|Add-Member extra @{} }
      'date-only' {$release.ts='2026-09-23'}
      'wrong-kind' {$release.kind='dispatch'}
      'mixed-schema' {$release|Add-Member receiptSchema 'exact-head-review-receipt/v1'}
      'missing-schema' {$release.PSObject.Properties.Remove('integrationAuthoritySchema')}
      'fractional-issue' {$release.issue=1.5}
    }
    if($case-notin@('duplicate','reversed')){$lines[3]=$release|ConvertTo-Json -Compress}
    $reduced=Replay-Authority $lines
    if($case-in@('cross-pr','cross-branch')){
      Assert-Log ($reduced.state-ceq'STOP') "$case released another target"
      $other=Reduce-LandedIntegrationAuthority (Read-ExactHeadReviewHistory $authorityLog) $release.pr $release.targetBranch $head
      Assert-Log ($other.state-ceq'UNKNOWN'-and-not$other.globalUnknown) "$case not scoped invalid"
    }else{Assert-Log ($reduced.state-ceq'UNKNOWN'-and-not$reduced.globalUnknown) "$case did not fail scoped closed"}
  }
  foreach($line in @('{bad','{"integrationAuthoritySchema":"landed-integration-authority/v1","pr":1,"pr":2}', '{"integrationAuthoritySchema":"landed-integration-authority/v1","pr":null}')){
    $r=Replay-Authority @($validLines+$line);Assert-Log ($r.state-ceq'UNKNOWN'-and$r.globalUnknown) 'global uncertain history admitted'
  }
  [IO.File]::WriteAllLines($authorityLog,[string[]]$validLines)
  $h=Read-ExactHeadReviewHistory $authorityLog -MaxRows 1
  Assert-Log ((Reduce-LandedIntegrationAuthority $h 908132 'synthetic/terminal' $head).globalUnknown) 'capped history admitted'
  $h=Read-ExactHeadReviewHistory $authorityLog
  Assert-Log ((Reduce-ExactHeadReview -Pr 908132 -CurrentHead $head -History $h).state-ceq'unknown') 'binding fabricated review authority'
  $stop2=$validLines[1]|ConvertFrom-Json -DateKind String
  $stop2.authorityCommentId=9000000003L;$stop2.operatorAuthority='Todd:908130#9000000003';$stop2.targetHead='b'*40
  $multi=Replay-Authority @($validLines[1],($stop2|ConvertTo-Json -Compress),$validLines[4])
  Assert-Log ($multi.state-ceq'STOP'-and$multi.authorityRows.Count-eq2) 'not all active STOP hashes survived a head change and later ELIGIBLE'
  $modulePath=Join-Path $PSScriptRoot 'review-head-contract.psm1';$moduleSource=[IO.File]::ReadAllText($modulePath)
  $anchor='if ($active.Count) {'
  Assert-Log ($moduleSource.Contains($anchor)) 'STOP precedence mutant anchor missing'
  $mutantPath=Join-Path $root 'synthetic-stop-precedence.psm1';[IO.File]::WriteAllText($mutantPath,$moduleSource.Replace($anchor,'if ($false) {'))
  $mutant=Import-Module $mutantPath -Force -PassThru -DisableNameChecking
  try{
    $wrong=& $mutant {param($h,$head) Reduce-LandedIntegrationAuthority $h 908132 'synthetic/terminal' $head} (Read-ExactHeadReviewHistory $authorityLog) $head
    Assert-Log ($wrong.state-ceq'ELIGIBLE') 'STOP precedence bypass did not fail the paired STOP control'
  }finally{Remove-Module $mutant;Import-Module $modulePath -Force -DisableNameChecking}
  [IO.File]::WriteAllLines($authorityLog,[string[]]$validLines)
  $unrelated=$binding.Clone();$unrelated.TargetBranch='synthetic/unrelated'
  & $logger @unrelated @citation -AuthorityState STOP|Out-Null
  Assert-Refused {& $logger @binding -AuthorityState ELIGIBLE|Out-Null} 'AUTHORITY_DUPLICATE'
  Write-Output 'CONTROL AUTHORITY_STOP_PRECEDENCE bypass REJECTED; all-active-stops and target-local duplicate window PASS'
  $telemetry=Join-Path $root 'synthetic-telemetry';New-Item -ItemType Directory $telemetry|Out-Null
  $telemetryHistory=Join-Path $telemetry 'dispatch-log.jsonl'
  $boardMarker=Join-Path $root 'board-called';$boardStub=Join-Path $root 'board-stub.ps1'
  Set-Content $boardStub "[IO.File]::WriteAllText('$($boardMarker.Replace("'","''"))','called')"
  $boardBinding=$binding.Clone();$boardBinding.OutFile=$telemetryHistory;$boardBinding.BoardScript=$boardStub
  $authorityBoardSync = $env:ORCH_BOARD_SYNC
  try {
    Remove-Item Env:ORCH_BOARD_SYNC -ErrorAction SilentlyContinue
    & $logger @boardBinding -AuthorityState ELIGIBLE|Out-Null
  } finally { $env:ORCH_BOARD_SYNC = $authorityBoardSync }
  Assert-Log (-not(Test-Path $boardMarker)) 'authority row invoked board even with explicit BoardScript'
  $costLedger=Join-Path $root 'synthetic-cost.jsonl'
  $cost=& (Join-Path $PSScriptRoot 'cost-harvest.ps1') -TranscriptDir $telemetry -Ledger $costLedger -Json|ConvertFrom-Json
  Assert-Log ($cost.harvestedNow-eq0-and$cost.transcriptsTotal-eq0) 'rule-change authority became a costed run'
  $matrix=Join-Path $root 'synthetic-matrix.json'
  Set-Content $matrix '{"version":"synthetic","configs":[],"dimensions":[]}'
  $matrixResult=& (Join-Path $PSScriptRoot 'matrix-refresh.ps1') -Matrix $matrix -CostLedger $costLedger -DispatchLog $telemetryHistory -DryRun -Json|ConvertFrom-Json
  Assert-Log ($matrixResult.runsWithCost-eq0-and$matrixResult.rowsCosted-eq0-and$matrixResult.effortIdentity.reviewRowsResolved-eq0) 'authority row became matrix evidence'
  Write-Output 'CONTROL terminal-stop-day-after-and-authorized-transition PASS; terminal-authority-unknown-and-false-release PASS'
  if($AuthorityOnly){return}
  & $logger -Log dispatch -Kind dispatch -Issue 4388 -Lane lane-a -LaneRole implementation -Harness codex -Model gpt-6.1-sol -Effort medium -Row 4 -Placement provisional -Transcript lane-a.jsonl -OutFile $log -NoBoard|Out-Null
  $routing=@{Log='dispatch';Kind='dispatch';DispatchRoutingSchema='watchdog-dispatch-routing/v1';DispatchAttemptId='synthetic-attempt';DispatchLabel='synthetic-label';Lane='lane-a';LaneRole='implementation';Transcript='synthetic-label.jsonl';Harness='codex';Model='gpt-6.1-sol';Effort='high';Row='4';Placement='measured';DispatchWorktree=$root;DispatchBranch='synthetic/branch';DispatchHead=$head;OutFile=$log;NoBoard=$true};&$logger @routing|Out-Null;$routingRow=(Get-Content $log -Tail 1)|ConvertFrom-Json -DateKind String;Assert-Log ($routingRow.dispatchRoutingSchema-ceq'watchdog-dispatch-routing/v1'-and$routingRow.attemptId-ceq'synthetic-attempt'-and$routingRow.worktree-ceq[IO.Path]::GetFullPath($root)) 'closed watchdog dispatch-routing provenance was not produced canonically';$routingMissing=$routing.Clone();$routingMissing.Remove('DispatchHead');Assert-Refused {&$logger @routingMissing|Out-Null} 'requires closed'
  foreach($kind in @('bookkeeping','note','flow-snapshot')){Assert-Refused {&$logger -Log dispatch -Kind $kind -Issue 4388 -OutFile $log -NoBoard|Out-Null} 'not canonical'}
  $ordinary=@{Log='dispatch';Kind='review-complete';Pr=9001;Outcome='PASS';Model='gpt-6.1-sol';AuthorModel='gpt-6.1-sol';ReviewedHead=$head;ReviewerAttempt='review-lane-a';AuthorAttempt='author-lane-a';ReviewContract='review-contract/v2';CompleteSweep=$true;Blocking=0;Candidates=0;NonBlocking=0;OutFile=$log;NoBoard=$true}
  &$logger @ordinary|Out-Null
  $strictBase=@{Log='dispatch';Issue=4388;ControllerHead=$head;Lane='review-lane-4388';LaneRole='review';Harness='codex';Model='gpt-6.1-sol';AuthorModel='gpt-6.1-sol';Effort='high';Row='11';Placement='measured';Transcript='review-lane-4388.jsonl';ReviewerAttempt='reused-review';AuthorAttempt='reused-author';ReviewAuthority='governing';OutFile=$log;NoBoard=$true}
  &$logger @strictBase -Kind dispatch|Out-Null
  &$logger @strictBase -Kind review-complete -Outcome PASS -ReviewContract review-contract/v2 -CompleteSweep -Blocking 0 -Candidates 0 -NonBlocking 0|Out-Null
  $foreign=$strictBase.Clone();$foreign.Issue=4400;$foreign.ControllerHead='b'*40;$foreign.Lane='review-lane-4400';$foreign.Transcript='review-lane-4400.jsonl'
  &$logger @foreign -Kind dispatch|Out-Null
  Assert-Log (@(Get-Content -LiteralPath $log).Count-eq6) 'historical attempt reuse on a distinct lane/issue was rejected or rewrote history'
  $planning=@{Log='dispatch';Kind='review-complete';Issue=7735;Lane='planning-7735-review';LaneRole='planning';Harness='codex';Model='gpt-6.1-sol';AuthorModel='claude-opus-5-5';Effort='high';Row='8';Placement='measured';Transcript='planning-7735-review.jsonl';Outcome='BLOCK_REPLAN';PlanningContract='planning-repair/v1';CompleteSweep=$true;ReviewedHead=('6'*40);ReviewerAttempt='planning-review-7735';AuthorAttempt='planning-author-7735';Blocking=1;Candidates=1;NonBlocking=0;FindingIds='F1';RepairOwner='planning-repair';OutFile=$log;NoBoard=$true}
  &$logger @planning|Out-Null;$planningRow=(Get-Content -LiteralPath $log -Tail 1)|ConvertFrom-Json -DateKind String
  Assert-Log ($planningRow.laneRole-ceq'planning'-and$planningRow.planningContract-ceq'planning-repair/v1'-and$planningRow.reviewedHead-ceq('6'*40)-and$null-eq$planningRow.PSObject.Properties['pr']-and$null-eq$planningRow.PSObject.Properties['receiptSchema']-and$null-eq$planningRow.PSObject.Properties['reviewContract']) 'planning review source provenance claimed ordinary PR authority'
  $planningPr=$planning.Clone();$planningPr.Pr=7735;Assert-Refused {&$logger @planningPr|Out-Null} 'refuses PR'
  $planningOrdinary=$planning.Clone();$planningOrdinary.Remove('PlanningContract');$planningOrdinary.ReviewContract='review-contract/v2';Assert-Refused {&$logger @planningOrdinary|Out-Null} 'requires both'
  $planningWrongRole=$planning.Clone();$planningWrongRole.LaneRole='review';Assert-Refused {&$logger @planningWrongRole|Out-Null} 'requires both'
  $stall=@{Log='dispatch';Kind='landing-stall';Pr=9001;LandingHead=$head;RefusalReason='DEPLOY_UNHEALTHY';PassReceiptIdentity=('c'*64);ActualEnqueueResult='confirmed';ActualEnqueueReason='DIRECT_ENQUEUE_CONFIRMED';ActualEnqueueEntryId='MQE_SYNTHETIC';OutFile=$log;NoBoard=$true}
  &$logger @stall|Out-Null;$row=(Get-Content -LiteralPath $log -Tail 1)|ConvertFrom-Json -DateKind String
  Assert-Log ($row.landingStallSchema-ceq'landing-stall/v1'-and$row.refusalReason-ceq'DEPLOY_UNHEALTHY'-and$row.enqueue.attempted-eq$true-and$row.enqueue.result-ceq'confirmed'-and$row.enqueue.expectedHeadOid-ceq$head-and$row.enqueue.jump-eq$false) 'landing-stall did not atomically retain refusal and actual enqueue result'
  $missing=$stall.Clone();$missing.Remove('ActualEnqueueResult');Assert-Refused {&$logger @missing|Out-Null} 'actual enqueue result'
  $noEntry=$stall.Clone();$noEntry.Remove('ActualEnqueueEntryId');Assert-Refused {&$logger @noEntry|Out-Null} 'requires its actual queue entry id'
  # Synthetic historical generic dispatch and independently structured terminal.
  # Replay immutable historical bytes only in an isolated log. No live append.
  Import-Module (Join-Path $PSScriptRoot 'review-head-contract.psm1') -Force -DisableNameChecking
  $auditLog=Join-Path $root 'audit-replay.jsonl'
  $originals=@(Get-Content (Join-Path $PSScriptRoot 'fixtures/controller-review-7978-originals.jsonl'))
  $generic=$originals[0]|ConvertFrom-Json -DateKind String
  $terminal=$originals[1]|ConvertFrom-Json -DateKind String
  function Write-AuditReplay($Rows) {
    [IO.File]::WriteAllLines($auditLog, [string[]]$Rows, [Text.UTF8Encoding]::new($false))
  }
  Write-AuditReplay $originals
  $history=Read-ExactHeadReviewHistory $auditLog
  Assert-Log ($history.rows.Count-eq2-and$history.rows[0].rawSha256-ceq'79135c2de2c9e1346471243bd53ca85adf161670271f38086b56318e73733cf3'-and$history.rows[1].rawSha256-ceq'6321dd4b64a51e50594ce806bf99b212fe88befd0a7e02c2ec40216503141153') 'native original row hashes changed'
  $uncorrected=Reduce-ControllerReleaseReview -Issue 7978 -ControllerHead $terminal.controllerHead -Mode strict-v1 -History $history
  Assert-Log ($uncorrected.reason-ceq'STRICT_PAIR_CONFLICT') 'generic dispatch must not supply strict authority by default'
  # Historical #7978 audit identity remains readable, but a new correction
  # cannot write its retired reviewer selector.
  $correction=@{Log='dispatch';Kind='controller-review-audit-correction';Model=$terminal.reviewerModel;AuthorModel=$terminal.authorModel;OutFile=$auditLog;NoBoard=$true}
  $originalBytes=[IO.File]::ReadAllBytes($auditLog)
  Assert-Refused {&$logger @correction|Out-Null} 'gpt-5.6-sol.*retired'
  Assert-Log ([Linq.Enumerable]::SequenceEqual([byte[]]$originalBytes,[byte[]][IO.File]::ReadAllBytes($auditLog))) 'retired correction changed historical bytes'
  $syntheticGeneric=[ordered]@{ts='2001-01-01T00:00:00.000Z';kind='dispatch';issue=900001;lane='synthetic-review';laneRole='review';harness='codex';model='gpt-6.1-sol';effort='high';row='11';placement='measured';transcript='synthetic-review.jsonl'}
  $syntheticTerminal=$terminal.PSObject.Copy()
  $syntheticTerminal.reviewerModel='gpt-6.1-sol'
  $syntheticTerminal.ts='2001-01-01T00:01:00.000Z';$syntheticTerminal.issue=900001;$syntheticTerminal.controllerHead='c'*40
  $syntheticTerminal.lane='synthetic-review';$syntheticTerminal.transcript='synthetic-review.jsonl';$syntheticTerminal.authorAttempt='synthetic-author';$syntheticTerminal.reviewerAttempt='synthetic-reviewer'
  Write-AuditReplay @(($syntheticGeneric|ConvertTo-Json -Compress),($syntheticTerminal|ConvertTo-Json -Compress -Depth 10))
  $syntheticHistory=Read-ExactHeadReviewHistory $auditLog
  $request=@{Log='dispatch';Kind='controller-review-audit-correction';Issue=900001;ControllerHead=('c'*40);Lane='synthetic-review';LaneRole='review';Transcript='synthetic-review.jsonl';Harness='codex';Model='gpt-6.1-sol';AuthorModel=$syntheticTerminal.authorModel;Effort='high';Row='11';Placement='measured';AuthorAttempt='synthetic-author';ReviewerAttempt='synthetic-reviewer';ReviewAuthority=$terminal.reviewAuthority;OperatorAuthority='Todd:synthetic-unapproved';OutFile=$auditLog;NoBoard=$true}
  $request.OriginalDispatchRawSha256=$syntheticHistory.rows[0].rawSha256;$request.OriginalTerminalRawSha256=$syntheticHistory.rows[1].rawSha256
  Assert-Refused {&$logger @request|Out-Null} 'AUDIT_CORRECTION_NOT_AUTHORIZED'
  Assert-Log ((Read-ExactHeadReviewHistory $auditLog).rows.Count-eq2) 'generic synthetic pair gained correction authority'
  Write-Output 'PASS historical #7978 replay is immutable; new retired correction refused; synthetic correction unauthorized'
  # #8110 dispatch-only audit correction. A dangling malformed strict dispatch row
  # (override-Todd placement, no terminal, no successor) is cleared under explicit
  # Todd authority with no terminal hash at all; every refusal appends nothing.
  $danglingLog=Join-Path $root 'dangling-8110.jsonl'
  $danglingHead='e'*40
  $dangling=[ordered]@{ts=[datetimeoffset]::UtcNow.AddMinutes(-5).ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'");kind='dispatch';controllerReviewSchema='controller-review-dispatch/v1';issue=8103;controllerHead=$danglingHead;authorAttempt='goal-8110-author';reviewerAttempt='goal-8110-reviewer-r1';reviewAuthority='governing';lane='controller-8110-review-r1';transcript='controller-8110-review-r1.jsonl';reviewerModel='gpt-6.1-sol';authorModel='gpt-6.1-sol';effort='high';row='11';placement='override-Todd';harness='codex'}
  $danglingRaw=$dangling|ConvertTo-Json -Compress
  function Copy-Ordered($Source){$copy=[ordered]@{};foreach($k in $Source.Keys){$copy[$k]=$Source[$k]};$copy}
  $successor=Copy-Ordered $dangling;$successor.ts=[datetimeoffset]::UtcNow.AddMinutes(-4).ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'");$successor.reviewerAttempt='goal-8110-reviewer-r2';$successor.lane='controller-8110-review-r2';$successor.transcript='controller-8110-review-r2.jsonl';$successor.placement='measured'
  $successorRaw=$successor|ConvertTo-Json -Compress
  $matchingTerminal=Copy-Ordered $dangling;$matchingTerminal.ts=[datetimeoffset]::UtcNow.AddMinutes(-4).ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'");$matchingTerminal.kind='review-complete';$matchingTerminal.controllerReviewSchema='controller-review-receipt/v1';$matchingTerminal.placement='measured'
  $matchingTerminal.reviewContract='review-contract/v2';$matchingTerminal.completeSweep=$true;$matchingTerminal.outcome='PASS';$matchingTerminal.findingIds=@();$matchingTerminal.findings=[ordered]@{blocking=0;candidates=0;nonBlocking=0}
  $matchingTerminalRaw=$matchingTerminal|ConvertTo-Json -Compress -Depth 10
  function Write-DanglingReplay($Rows){[IO.File]::WriteAllLines($danglingLog,[string[]]$Rows,[Text.UTF8Encoding]::new($false))}
  Write-DanglingReplay @($danglingRaw)
  $danglingHistory=Read-ExactHeadReviewHistory $danglingLog
  $danglingHash=$danglingHistory.rows[0].rawSha256
  $stuck=Reduce-ControllerReleaseReview -Issue 8103 -ControllerHead $danglingHead -Mode strict-v1 -History $danglingHistory
  Assert-Log ($stuck.state-ceq'indeterminate'-and$stuck.reason-ceq'MALFORMED_RELEVANT_STRICT_ROW'-and$stuck.audit.invalidRows[0].dangling-eq$true) 'dangling override-Todd row did not fail closed as dangling'
  $clear=@{Log='dispatch';Kind='controller-review-audit-correction';Issue=8103;ControllerHead=$danglingHead;Lane=$dangling.lane;LaneRole='review';Transcript=$dangling.transcript;Harness='codex';Model='gpt-6.1-sol';AuthorModel='gpt-6.1-sol';Effort='high';Row='11';Placement='override-todd';AuthorAttempt='goal-8110-author';ReviewerAttempt='goal-8110-reviewer-r1';ReviewAuthority='governing';OriginalDispatchRawSha256=$danglingHash;OperatorAuthority='Todd:synthetic-8110-test-ruling';OutFile=$danglingLog;NoBoard=$true}
  foreach($case in @('missing-authority','malformed-authority','missing-dispatch-hash','wrong-dispatch-hash','sentinel-terminal-hash','wrong-lane','wrong-transcript','wrong-issue','wrong-head','target-valid-row','target-has-terminal','target-has-successor','ambiguous-target','unterminated')){
    Write-DanglingReplay @($danglingRaw)
    $request=$clear.Clone()
    switch($case){
      'missing-authority' {$request.Remove('OperatorAuthority')}
      'malformed-authority' {$request.OperatorAuthority='synthetic-not-todd'}
      'missing-dispatch-hash' {$request.Remove('OriginalDispatchRawSha256')}
      'wrong-dispatch-hash' {$request.OriginalDispatchRawSha256='e'*64}
      'sentinel-terminal-hash' {$request.OriginalTerminalRawSha256='0'*64}
      'wrong-lane' {$request.Lane='synthetic-other-lane'}
      'wrong-transcript' {$request.Transcript='synthetic-other.jsonl'}
      'wrong-issue' {$request.Issue=900001}
      'wrong-head' {$request.ControllerHead='d'*40}
      'target-valid-row' {Write-DanglingReplay @($successorRaw);$request.OriginalDispatchRawSha256=(Read-ExactHeadReviewHistory $danglingLog).rows[0].rawSha256;$request.Lane=$successor.lane;$request.Transcript=$successor.transcript;$request.ReviewerAttempt=$successor.reviewerAttempt;$request.Placement='measured'}
      'target-has-terminal' {Write-DanglingReplay @($danglingRaw,$matchingTerminalRaw)}
      'target-has-successor' {Write-DanglingReplay @($danglingRaw,$successorRaw)}
      'ambiguous-target' {Write-DanglingReplay @($danglingRaw,$danglingRaw)}
      'unterminated' {[IO.File]::WriteAllText($danglingLog,[IO.File]::ReadAllText($danglingLog).TrimEnd("`r","`n"),[Text.UTF8Encoding]::new($false))}
    }
    $unchanged=[Convert]::ToBase64String([IO.File]::ReadAllBytes($danglingLog))
    Assert-Refused {&$logger @request|Out-Null} 'audit correction|AuditCorrection|OperatorAuthority'
    Assert-Log ($unchanged-ceq[Convert]::ToBase64String([IO.File]::ReadAllBytes($danglingLog))) "dispatch-only correction refusal $case changed history"
    Write-Output "PASS dispatch-only audit correction refusal: $case (zero append)"
  }
  Write-DanglingReplay @($danglingRaw)
  $danglingPrefix=[IO.File]::ReadAllBytes($danglingLog)
  $clearBefore=[datetimeoffset]::UtcNow
  &$logger @clear|Out-Null
  $clearedHistory=Read-ExactHeadReviewHistory $danglingLog
  $clearedBytes=[IO.File]::ReadAllBytes($danglingLog)
  Assert-Log ([Convert]::ToBase64String($danglingPrefix)-ceq[Convert]::ToBase64String($clearedBytes[0..($danglingPrefix.Length-1)])) 'dispatch-only correction rewrote the original bytes'
  $clearedRow=$clearedHistory.rows[1].value
  Assert-Log ($clearedHistory.rows.Count-eq2-and$clearedRow.kind-ceq'controller-review-audit-correction'-and$clearedRow.controllerReviewSchema-ceq'controller-review-audit-correction/v1'-and
    $null-eq$clearedRow.PSObject.Properties['originalTerminalRawSha256']-and$clearedRow.originalDispatchRawSha256-ceq$danglingHash-and$clearedRow.operatorAuthority-ceq'Todd:synthetic-8110-test-ruling'-and
    $clearedRow.placement-ceq'override-todd'-and[datetimeoffset]::Parse($clearedRow.ts)-ge$clearBefore.AddMilliseconds(-1)) 'dispatch-only correction row was not a current-time closed row naming the dispatch alone'
  $cleared=Reduce-ControllerReleaseReview -Issue 8103 -ControllerHead $danglingHead -Mode strict-v1 -History $clearedHistory
  Assert-Log ($cleared.state-ceq'indeterminate'-and$cleared.reason-ceq'NO_STRICT_REVIEW_HISTORY'-and$cleared.census.invalidConflict-eq0-and$null-eq$cleared.selected-and
    $cleared.audit.danglingCorrections.Count-eq1-and$cleared.audit.danglingCorrections[0].originalPhysicalLine-eq1-and$cleared.audit.danglingCorrections[0].rawSha256-ceq$clearedHistory.rows[1].rawSha256) 'cleared dangling row did not become reachable, or the clearance granted authority'
  $clearedUnchanged=[Convert]::ToBase64String($clearedBytes)
  Assert-Refused {&$logger @clear|Out-Null} 'AUDIT_CORRECTION_DUPLICATE'
  Assert-Log ($clearedUnchanged-ceq[Convert]::ToBase64String([IO.File]::ReadAllBytes($danglingLog))) 'duplicate dispatch-only correction mutated history'
  Write-DanglingReplay @($danglingRaw,$clearedHistory.rows[1].raw,$successorRaw)
  $relaunch=Reduce-ControllerReleaseReview -Issue 8103 -ControllerHead $danglingHead -Mode strict-v1 -History (Read-ExactHeadReviewHistory $danglingLog) -DispatchTuple ([pscustomobject]$successor)
  Assert-Log ($relaunch.state-ceq'in-flight'-and$relaunch.reason-ceq'STRICT_ATTEMPT_IN_FLIGHT') 'a relaunch on a fresh lane after clearance is not admitted in flight'
  Write-Output 'PASS #8110 dispatch-only audit correction: dangling row cleared under Todd authority, no terminal fabricated, every refusal appends nothing'
  # #9382: both sides of the append race use the real locked producer and one
  # ledger. Synthetic v3 rows here deliberately live beside strict history.
  $voidLog=Join-Path $root 'synthetic-9382-void.jsonl'
  $prelogArgs=$strictBase.Clone();$prelogArgs.OutFile=$voidLog;$prelogArgs.Issue=9382;$prelogArgs.Kind='dispatch'
  [IO.File]::WriteAllText($voidLog,'')
  & $logger @prelogArgs | Out-Null
  $target9382=(Read-ExactHeadReviewHistory $voidLog).rows[0].value
  $target9382.ts='2001-01-01T00:00:00.000Z'
  $targetRaw9382=$target9382|ConvertTo-Json -Compress -Depth 10
  [IO.File]::WriteAllLines($voidLog,@($targetRaw9382),[Text.UTF8Encoding]::new($false))
  $targetHash9382=(Read-ExactHeadReviewHistory $voidLog).rows[0].rawSha256
  $voidArgs=@{Log='dispatch';Kind='controller-review-prelog-void';Issue=9382;ControllerHead=$target9382.controllerHead;Lane=$target9382.lane
    Transcript=$target9382.transcript;ReviewerAttempt=$target9382.reviewerAttempt;OriginalDispatchRawSha256=$targetHash9382;OutFile=$voidLog;NoBoard=$true}
  . (Join-Path $PSScriptRoot 'routing-data.ps1') -Library
  $selection9382=Resolve-RoutingSelection -Row 11 -Harness codex -Model gpt-6.1-sol -Effort high -ReadOnly
  $v3Args=@{Log='dispatch';Kind='dispatch';DispatchRoutingSchema='watchdog-dispatch-routing/v3';DispatchAttemptId='synthetic-9382';DispatchLabel='synthetic-9382'
    StrictControllerLaunch=$true
    Lane=$target9382.lane;LaneRole='review';Transcript=$target9382.transcript;Harness='codex';Model='gpt-6.1-sol';Effort='high';Row='11';Placement='measured'
    DispatchWorktree=$root;DispatchBranch='synthetic/9382';DispatchHead=$target9382.controllerHead;PolicyGeneration=$selection9382.policyGeneration
    RegistryAuthorityDigest=$selection9382.registryAuthorityDigest;RoutingFamily=$selection9382.family;RoutingSlot=$selection9382.slot;UsedLastKnownGood=$selection9382.usedLastKnownGood
    CapacityForecastStatus='not-evaluated';CapacityDecisionDigest=$null;CapacityFlip=$null;CapacityShadowFlip=$null;CapacityFlipSkip=$null;OutFile=$voidLog;NoBoard=$true}
  $ordinaryV3Args=$v3Args.Clone();$ordinaryV3Args.Remove('StrictControllerLaunch')
  function Assert-OrdinaryV3Append9382([string[]]$Rows,[string]$Case,[string]$LoggerPath=$logger) {
    [IO.File]::WriteAllLines($voidLog,$Rows,[Text.UTF8Encoding]::new($false))
    $prefix9382=[IO.File]::ReadAllText($voidLog)
    & $LoggerPath @ordinaryV3Args | Out-Null
    $lines9382=@([IO.File]::ReadAllLines($voidLog))
    Assert-Log ($lines9382.Count -eq $Rows.Count+1 -and [IO.File]::ReadAllText($voidLog).StartsWith($prefix9382,[StringComparison]::Ordinal)) "9382 ordinary v3 $Case must append exactly one row without changing history"
    $row9382=$lines9382[-1]|ConvertFrom-Json -DateKind String
    Assert-Log ($row9382.dispatchRoutingSchema -ceq 'watchdog-dispatch-routing/v3' -and $null -eq $row9382.PSObject.Properties['strictControllerLaunch']) "9382 ordinary v3 $Case must not serialize the launcher switch"
  }
  Assert-OrdinaryV3Append9382 @('{synthetic-9382-malformed') 'malformed history'
  Write-Output 'PASS #9382 F1 ordinary v3 malformed history appends exactly one row'
  foreach($invalidLaunch9382 in @(@{Kind='decision-filed'},@{DispatchRoutingSchema='watchdog-dispatch-routing/v2'},@{LaneRole='implementation'})) {
    $invalid9382=$v3Args.Clone()
    foreach($key9382 in $invalidLaunch9382.Keys){$invalid9382[$key9382]=$invalidLaunch9382[$key9382]}
    $beforeInvalid9382=(Get-FileHash $voidLog).Hash
    Assert-Refused {& $logger @invalid9382 | Out-Null} 'STRICT_CONTROLLER_LAUNCH_INVALID'
    Assert-Log ($beforeInvalid9382 -ceq (Get-FileHash $voidLog).Hash) '9382 invalid launcher switch must append nothing'
  }
  Write-Output 'PASS #9382 F1 launcher switch refuses non-dispatch, non-v3 and non-review calls (zero append)'
  foreach($case in @('launched','absent-head','unreadable-head','receipt','malformed','duplicate','future','operator','unbound')) {
    $request=$voidArgs.Clone();$rows=@($targetRaw9382)
    switch($case) {
      'launched' { }
      'absent-head' { }
      'unreadable-head' { }
      'receipt' {$terminal9382=$target9382.PSObject.Copy();$terminal9382.kind='review-complete';$terminal9382.controllerReviewSchema='controller-review-receipt/v1';$rows+=($terminal9382|ConvertTo-Json -Compress)}
      'malformed' {$bad9382=$target9382.PSObject.Copy();$bad9382.placement='override-Todd';$rows=@($bad9382|ConvertTo-Json -Compress -Depth 10)}
      'future' {$bad9382=$target9382.PSObject.Copy();$bad9382.ts='2999-01-01T00:00:00.000Z';$rows=@($bad9382|ConvertTo-Json -Compress -Depth 10)}
      'operator' {$request.OperatorAuthority='Todd:synthetic-not-void-authority'}
      'unbound' {$request.OriginalDispatchRawSha256='0'*64}
    }
    [IO.File]::WriteAllLines($voidLog,$rows,[Text.UTF8Encoding]::new($false))
    if($case -in @('malformed','future')){$request.OriginalDispatchRawSha256=(Read-ExactHeadReviewHistory $voidLog).rows[0].rawSha256}
    if($case -in @('launched','absent-head','unreadable-head')) {
      & $logger @v3Args | Out-Null
      if($case -ne 'launched'){
        $v3=(Read-ExactHeadReviewHistory $voidLog).rows[1].value
        if($case -eq 'absent-head'){$v3.PSObject.Properties.Remove('head')}else{$v3.head='unreadable'}
        [IO.File]::WriteAllLines($voidLog,@($targetRaw9382,($v3|ConvertTo-Json -Compress -Depth 10)),[Text.UTF8Encoding]::new($false))
      }
    }
    if($case -eq 'duplicate'){& $logger @voidArgs | Out-Null}
    $before9382=[Convert]::ToBase64String([IO.File]::ReadAllBytes($voidLog))
    $expected9382=switch($case){'launched' {'PRELOG_VOID_TARGET_LAUNCHED'} 'absent-head' {'PRELOG_VOID_TARGET_LAUNCHED'} 'unreadable-head' {'PRELOG_VOID_TARGET_LAUNCHED'} 'receipt' {'PRELOG_VOID_TARGET_RECEIPT_BACKED'} 'malformed' {'PRELOG_VOID_TARGET_INVALID'} 'duplicate' {'PRELOG_VOID_DUPLICATE'} 'future' {'PRELOG_VOID_UTC_ORDER'} 'operator' {'PRELOG_VOID_INVALID'} 'unbound' {'PRELOG_VOID_TARGET_COUNT'}}
    Assert-Refused {& $logger @request | Out-Null} $expected9382
    Assert-Log ($before9382 -ceq [Convert]::ToBase64String([IO.File]::ReadAllBytes($voidLog))) "9382 AC2/AC4 refusal $case appended nothing"
    Write-Output "PASS #9382 locked void refusal $case $expected9382 (zero append)"
  }
  [IO.File]::WriteAllLines($voidLog,@($targetRaw9382),[Text.UTF8Encoding]::new($false))
  $foreignV3Args=$v3Args.Clone();$foreignV3Args.DispatchHead='b'*40
  & $logger @foreignV3Args | Out-Null
  & $logger @voidArgs | Out-Null
  $voidHistory9382=Read-ExactHeadReviewHistory $voidLog
  $producedVoid9382=$voidHistory9382.rows[-1].value
  Assert-Log ($null -eq $voidHistory9382.rows[1].value.PSObject.Properties['strictControllerLaunch']) '9382 strict v3 must not serialize the launcher switch'
  Assert-Log ((Get-ControllerReviewRowClassification $producedVoid9382).valid -and $producedVoid9382.controllerReviewSchema -ceq 'controller-review-prelog-void/v1' -and
    $null -eq $producedVoid9382.PSObject.Properties['operatorAuthority']) '9382 closed void is machine-stamped without operator authority'
  $before9382=[Convert]::ToBase64String([IO.File]::ReadAllBytes($voidLog))
  Assert-Refused {& $logger @v3Args | Out-Null} 'PRELOG_VOID_LATE_LAUNCH'
  Assert-Refused {& $logger @prelogArgs | Out-Null} 'PRELOG_VOID_IDENTITY_REUSED'
  Assert-Log ($before9382 -ceq [Convert]::ToBase64String([IO.File]::ReadAllBytes($voidLog))) '9382 AC4 v3/prelog after void refuses before append'
  $voidRows9382=@([IO.File]::ReadAllLines($voidLog))
  Assert-OrdinaryV3Append9382 $voidRows9382 'matching void'
  $lateOrdinary9382=Reduce-ControllerReleaseReview -Issue 9382 -ControllerHead $target9382.controllerHead -Mode strict-v1 -History (Read-ExactHeadReviewHistory $voidLog)
  Assert-Log ($lateOrdinary9382.state -ceq 'indeterminate' -and $lateOrdinary9382.reason -ceq 'PRELOG_VOID_LATE_LAUNCH') '9382 unflagged late v3 remains fail-closed in the reducer'
  [IO.File]::WriteAllLines($voidLog,$voidRows9382,[Text.UTF8Encoding]::new($false))
  Write-Output 'PASS #9382 F1 ordinary v3 matching void appends exactly one row; strict switch refuses zero append; reducer still refuses unflagged late launch'
  & $logger @foreignV3Args | Out-Null
  $fresh9382=$prelogArgs.Clone();$fresh9382.Transcript='synthetic-9382-fresh.jsonl';$fresh9382.ReviewerAttempt='synthetic-9382-fresh-reviewer'
  & $logger @fresh9382 | Out-Null
  foreach($reusedField9382 in @('Transcript','ReviewerAttempt')) {
    $reused9382=$fresh9382.Clone();$reused9382[$reusedField9382]=$prelogArgs[$reusedField9382]
    $beforeReuse9382=(Get-FileHash $voidLog).Hash
    Assert-Refused {& $logger @reused9382 | Out-Null} 'PRELOG_VOID_IDENTITY_REUSED'
    Assert-Log ($beforeReuse9382 -ceq (Get-FileHash $voidLog).Hash) "9382 AC2 $reusedField9382-only prelog reuse appended nothing"
    Write-Output "PASS #9382 AC2 locked prelog $reusedField9382-only reuse refused (zero append)"
  }
  Write-Output 'PASS #9382 AC2/AC4 opposite append orders: v3 then void refuses; void then v3 refuses; readable other-head and lane-only reuse admitted'
  $strictRouting9382=$prelogArgs.Clone();$strictRouting9382.PolicyGeneration=1
  $before9382=(Get-FileHash $voidLog).Hash
  Assert-Refused {& $logger @strictRouting9382 | Out-Null} 'STRICT_CONTROLLER_V1_REQUIRED'
  $strictV3Routing9382=$v3Args.Clone()
  foreach($key9382 in @('Issue','ControllerHead','AuthorAttempt','ReviewerAttempt','AuthorModel','ReviewAuthority')){$strictV3Routing9382[$key9382]=$prelogArgs[$key9382]}
  Assert-Refused {& $logger @strictV3Routing9382 | Out-Null} 'STRICT_CONTROLLER_V1_REQUIRED'
  $ordinaryRouting9382=@{Log='dispatch';Kind='dispatch';PolicyGeneration=1;OutFile=$voidLog;NoBoard=$true}
  Assert-Refused {& $logger @ordinaryRouting9382 | Out-Null} 'dispatch routing v2 required'
  Assert-Log ($before9382 -ceq (Get-FileHash $voidLog).Hash) '9382 AC5 strict and ordinary routing refusal append zero rows'
  Write-Output 'PASS #9382 AC5 strict refusal is honest; ordinary refusal retained'
  $loggerSource9382=[IO.File]::ReadAllText($logger)
  foreach($mutation9382 in @(
      @{Name='AC2-AC4-void-admission-bypass';From='$binding=Get-ControllerPrelogVoidValidation $proposed $history $voidVocabulary';To='$binding=[pscustomobject]@{valid=$true}'},
      @{Name='AC4-v3-after-void-bypass';From='if ($relevant) {';To='if ($false) {'},
      @{Name='F1-ordinary-v3-history-gate-dropped';From=" -and `$StrictControllerLaunch)) {";To=')) {'},
      @{Name='AC5-generic-strict-refusal';From='STRICT_CONTROLLER_V1_REQUIRED: strict controller producers remain v1';To='ROUTING_EVIDENCE_INVALID: dispatch routing v2 required'})) {
    $expectedAnchors9382=if($mutation9382.Name -ceq 'AC5-generic-strict-refusal'){3}else{2}
    Assert-Log ($loggerSource9382.Split(@($mutation9382.From),[StringSplitOptions]::None).Count -eq $expectedAnchors9382) "9382 exact logger mutant anchor count $($mutation9382.Name)"
    $mutantRoot9382=Join-Path $root $mutation9382.Name;[IO.Directory]::CreateDirectory($mutantRoot9382)|Out-Null
    foreach($file9382 in @('orchestration-log-lock.psm1','review-head-contract.psm1','routing-data.ps1','dispatch-ownership.ps1')){Copy-Item (Join-Path $PSScriptRoot $file9382) $mutantRoot9382}
    $mutantLogger9382=Join-Path $mutantRoot9382 'log-event.ps1'
    [IO.File]::WriteAllText($mutantLogger9382,$loggerSource9382.Replace($mutation9382.From,$mutation9382.To),[Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllLines($voidLog,@($targetRaw9382),[Text.UTF8Encoding]::new($false))
    switch($mutation9382.Name) {
      'AC2-AC4-void-admission-bypass' {
        & $logger @v3Args | Out-Null
        Assert-Refused {& $logger @voidArgs | Out-Null} 'PRELOG_VOID_TARGET_LAUNCHED'
        & $mutantLogger9382 @voidArgs | Out-Null
        Assert-Log ((Read-ExactHeadReviewHistory $voidLog).rows.Count -eq 3) '9382 void-admission mutant must append the launched target void'
      }
      'AC4-v3-after-void-bypass' {
        & $logger @voidArgs | Out-Null
        Assert-Refused {& $logger @v3Args | Out-Null} 'PRELOG_VOID_LATE_LAUNCH'
        & $mutantLogger9382 @v3Args | Out-Null
        Assert-Log ((Read-ExactHeadReviewHistory $voidLog).rows.Count -eq 3) '9382 v3 bypass mutant must append after void'
      }
      'AC5-generic-strict-refusal' {
        Assert-Refused {& $logger @strictRouting9382 | Out-Null} 'STRICT_CONTROLLER_V1_REQUIRED'
        Assert-Refused {& $mutantLogger9382 @strictRouting9382 | Out-Null} 'dispatch routing v2 required'
        Assert-Log ((Read-ExactHeadReviewHistory $voidLog).rows.Count -eq 1) '9382 refusal mutant must differ only in reason, not append'
      }
      'F1-ordinary-v3-history-gate-dropped' {
        Assert-OrdinaryV3Append9382 @('{synthetic-9382-malformed') 'malformed history'
        Assert-Refused {Assert-OrdinaryV3Append9382 @('{synthetic-9382-malformed') 'malformed history' $mutantLogger9382} 'PRELOG_VOID_HISTORY_INVALID: HISTORY_MALFORMED'
        Assert-Log (@([IO.File]::ReadAllLines($voidLog)).Count -eq 1) '9382 F1 gate mutant must refuse the ordinary append'
        [IO.File]::WriteAllLines($voidLog,@($targetRaw9382),[Text.UTF8Encoding]::new($false))
        & $logger @voidArgs | Out-Null
        $matchingVoidRows9382=@([IO.File]::ReadAllLines($voidLog))
        Assert-OrdinaryV3Append9382 $matchingVoidRows9382 'matching void'
        Assert-Refused {Assert-OrdinaryV3Append9382 $matchingVoidRows9382 'matching void' $mutantLogger9382} 'PRELOG_VOID_LATE_LAUNCH'
        Assert-Log (@([IO.File]::ReadAllLines($voidLog)).Count -eq 2) '9382 F1 gate mutant must refuse the ordinary append after a matching void'
      }
    }
    if($mutation9382.Name -ceq 'F1-ordinary-v3-history-gate-dropped') {
      Write-Output 'KILLED #9382 F1-ordinary-v3-history-gate-dropped same-input candidate appended exactly one row; mutant refused malformed history and matching void'
    } else {
      Write-Output "KILLED #9382 $($mutation9382.Name) same-input candidate refused; mutant violated contract"
    }
  }
  Write-Output 'PASS log-event lifecycle-only kinds, closed watchdog routing provenance, requested/strict/planning receipts, lane identity, and atomic landing-stall enqueue record'
}finally{
  $resolved=[IO.Path]::GetFullPath($root);$temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\','/')
  if((Split-Path -Parent $resolved).TrimEnd('\','/')-cne$temp-or(Split-Path -Leaf $resolved)-notlike'log-event-test-*'){throw 'unsafe log event cleanup root'}
  if(Test-Path -LiteralPath $resolved){Remove-Item -LiteralPath $resolved -Recurse -Force}
  Exit-RoutingDataTestScope $routingTestScope
  $env:ORCH_BOARD_SYNC=$oldBoardSync
}
