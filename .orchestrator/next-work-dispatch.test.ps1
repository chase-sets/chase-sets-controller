$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'next-work-dispatch.psm1') -Force

$now = [DateTimeOffset]'2026-12-04T22:30:00Z'
$invalidInput = 'NEXT_WORK_INVALID: supply the next-work evidence file directly under the runtime .orchestrator/logs directory, with no reparse points'
$invalidRepair = 'NEXT_WORK_PR_REPAIR_INVALID: require an open same-repository PR for this open product-owned issue and its local head branch with the published head in history'
$count = 0
function Assert-NextWork($Condition, [string]$Message) {
  if (-not $Condition) { throw $Message }
  $script:count++
}
function New-Fixture {
  @{
    schemaVersion = 'next-work/v1'; repository = 'chase-sets/chase-sets'
    generatedAt = '2026-12-04T22:00:00.000Z'; excludedMilestones = @()
    classes = @{
      product = @(
        @{ issue=11; rank=1; laneClass='product'; action='readiness-check'; boardStatus='In Progress' }
        @{ issue=12; rank=2; laneClass='product'; action='pr-open' }
        @{ issue=13; rank=3; laneClass='product'; action='implement' }
        @{ issue=14; rank=4; laneClass='product'; action='operator-wait' }
      )
      ops = @(@{ issue=21; rank=1; laneClass='ops'; action='implement' })
      other = @()
    }
  }
}
function Read-Fixture($Fixture) {
  $bytes = [Text.Encoding]::UTF8.GetBytes(($Fixture | ConvertTo-Json -Depth 9))
  Read-NextWorkDispatchArtifact -Bytes $bytes -Now $now
}
function Assert-Refuses([string]$Code, [scriptblock]$Action) {
  $observed = $null
  try { & $Action | Out-Null } catch { $observed = $_.Exception.Message }
  Assert-NextWork ($observed -ceq $Code) "Expected $Code, got '$observed'"
}

$fixture = New-Fixture
$artifact = Read-Fixture $fixture
$fixtureBytes = [Text.Encoding]::UTF8.GetBytes(($fixture | ConvertTo-Json -Depth 9))
Assert-NextWork ($artifact.Sha256 -ceq [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($fixtureBytes)).ToLowerInvariant()) 'Digest did not bind source bytes'
Assert-NextWork ($artifact.GeneratedAt -ceq $fixture.generatedAt) '30-minute boundary or raw generatedAt changed'
$first = Get-NextWorkDispatchOrder $artifact 11 @()
Assert-NextWork ($first.Action -ceq 'readiness-check' -and -not $first.RequiresReason) 'Top readiness-check did not admit'
$lower = Get-NextWorkDispatchOrder $artifact 13 @()
Assert-NextWork ($lower.RequiresReason -and $lower.SkippedAbove.Count -eq 1 -and $lower.SkippedAbove[0] -eq 11) 'Ignored uncovered readiness or miscounted open PR'
$covered = Get-NextWorkDispatchOrder $artifact 13 @(11)
Assert-NextWork (-not $covered.RequiresReason -and $covered.SkippedAbove.Count -eq 0) 'Live covered work blocked lower issue'
$repair = Get-NextWorkDispatchOrder $artifact 12 @()
Assert-NextWork (-not $repair.RequiresReason -and $repair.SkippedAbove[0] -eq 11) 'Open PR blocked by order or lost skipped evidence'
$ops = Get-NextWorkDispatchOrder $artifact 21 @()
Assert-NextWork (-not $ops.RequiresReason -and $ops.LaneClass -ceq 'ops' -and $ops.FrontierRank -eq 1) 'Another class affected ops ranking'
$absent = Get-NextWorkDispatchOrder $artifact 98 @()
Assert-NextWork ($absent.RequiresReason -and $null -eq $absent.LaneClass) 'Classless issue did not require reason'
Assert-Refuses 'NEXT_WORK_ACTION_MISMATCH' { Get-NextWorkDispatchOrder $artifact 14 @() }

Assert-Refuses 'NEXT_WORK_INVALID' { $f=New-Fixture; $f.excludedMilestones=@(8); Read-Fixture $f }
Assert-Refuses 'NEXT_WORK_INVALID' { $f=New-Fixture; $f.excludedMilestones=$null; Read-Fixture $f }
Assert-Refuses 'NEXT_WORK_STALE' { $f=New-Fixture; $f.generatedAt='2026-12-04T21:59:59.999Z'; Read-Fixture $f }
Assert-Refuses 'NEXT_WORK_INVALID' { $f=New-Fixture; $f.generatedAt='2026-12-04T22:30:00.001Z'; Read-Fixture $f }
Assert-Refuses 'NEXT_WORK_INVALID' { $f=New-Fixture; $f.repository='Chase-Sets/chase-sets'; Read-Fixture $f }
Assert-Refuses 'NEXT_WORK_INVALID' { $f=New-Fixture; $f.schemaVersion="next$([char]0xad)-work/v1"; Read-Fixture $f }
Assert-Refuses 'NEXT_WORK_INVALID' { $f=New-Fixture; $f.classes.ops[0].issue=11; Read-Fixture $f }
Assert-Refuses 'NEXT_WORK_INVALID' { $f=New-Fixture; $f.classes.product[1].rank=3; Read-Fixture $f }
Assert-Refuses 'NEXT_WORK_INVALID' { $f=New-Fixture; $f.classes.ops=$f.classes.ops[0]; Read-Fixture $f }
Assert-Refuses 'NEXT_WORK_INVALID' { $f=New-Fixture; $f.classes.ops[0].issue='21'; Read-Fixture $f }
Assert-Refuses 'NEXT_WORK_INVALID' { $f=New-Fixture; $f.classes.ops[0].action='unknown'; Read-Fixture $f }
Assert-Refuses 'NEXT_WORK_INVALID' { $f=New-Fixture; $f.classes.ops[0].laneClass='product'; Read-Fixture $f }
Assert-Refuses 'NEXT_WORK_INVALID' { Read-NextWorkDispatchArtifact -Bytes ([byte[]]@(255)) -Now $now }
Assert-Refuses 'NEXT_WORK_INVALID' {
  $raw = '[' + [Text.Encoding]::UTF8.GetString($fixtureBytes) + ']'
  Read-NextWorkDispatchArtifact -Bytes ([Text.Encoding]::UTF8.GetBytes($raw)) -Now $now
}
Assert-Refuses 'NEXT_WORK_INVALID' {
  $raw = '{"schemaVersion":"next-work/v0",' + [Text.Encoding]::UTF8.GetString($fixtureBytes).Substring(1)
  Read-NextWorkDispatchArtifact -Bytes ([Text.Encoding]::UTF8.GetBytes($raw)) -Now $now
}

Write-Output 'next-work selector checks passed'

function New-RoutingRow($Label, $AttemptId, $Issue, $Role = 'implementation', $Lane = 'topic-lane') {
  $row = [ordered]@{
    ts='2026-12-04T22:00:00Z'; kind='dispatch'; dispatchRoutingSchema='watchdog-dispatch-routing/v3'
    label=$Label; attemptId=$AttemptId; lane=$Lane; laneRole=$Role; transcript="$Label.jsonl"
    harness='codex'; model='gpt-6.2-sol'; effort='high'; row='4'; placement='provisional'; worktree='C:/test/topic-lane'
    branch='codex/topic'; head=('a' * 40); policyGeneration=10; registryAuthorityDigest='abc'; family='sol'; slot='explicit'; usedLastKnownGood=$false
    capacityForecastStatus='not-evaluated'; capacityDecisionDigest=$null; capacityFlip=$null; capacityShadowFlip=$null; capacityFlipSkip=$null
  }
  if ($null -ne $Issue) { $row.issue = $Issue }
  [pscustomobject]$row
}
function New-LiveOwner($Label, $Role = 'implementation', $Lane = 'topic-lane') {
  [ordered]@{ label=$Label; laneRole=$Role; lane=$Lane }
}
function New-Census([object[]]$Live, $Status = 'ok') {
  [pscustomobject]@{ activeLanes=$Live; health=[ordered]@{status=$Status} }
}

$original = New-RoutingRow 'original' 'original' 11
$relaunch = New-RoutingRow 'original.wd1.next' 'original' $null
$planning = New-LiveOwner 'without-routing' 'planning'
$direct = Get-NextWorkCoveredIssues (New-Census @((New-LiveOwner 'original'))) @($original) $true
Assert-NextWork ($direct.ActiveLanes[0].Issue -eq 11 -and $direct.CoveredIssues[0] -eq 11) 'Exact live label failed to map'
$inherited = Get-NextWorkCoveredIssues (New-Census @($planning,(New-LiveOwner 'original.wd1.next'))) @($original,$relaunch) $true
Assert-NextWork ($inherited.CoveredIssues.Count -eq 1 -and $inherited.CoveredIssues[0] -eq 11 -and $null -eq $inherited.ActiveLanes[0].Issue) 'Relaunch inheritance or unmapped planning handling failed'
$nowCovered = Get-NextWorkDispatchOrder $artifact 13 $inherited.CoveredIssues
Assert-NextWork (-not $nowCovered.RequiresReason) 'Mapped relaunch did not cover the higher ranked issue'
$empty = Get-NextWorkCoveredIssues (New-Census @()) @() $true
Assert-NextWork ($empty.CoveredIssues.Count -eq 0 -and $empty.ActiveLanes.Count -eq 0) 'A complete empty census did not map to zero'
Assert-Refuses 'NEXT_WORK_CENSUS_INCOMPLETE' { Get-NextWorkCoveredIssues (New-Census @() 'partial') @() $true }
Assert-Refuses 'NEXT_WORK_CENSUS_INCOMPLETE' { Get-NextWorkCoveredIssues (New-Census @()) @() $false }
Assert-Refuses 'NEXT_WORK_CENSUS_INCOMPLETE' { Get-NextWorkCoveredIssues (New-Census @((New-LiveOwner 'missing'))) @($original) $true }
Assert-Refuses 'NEXT_WORK_CENSUS_INCOMPLETE' { Get-NextWorkCoveredIssues (New-Census @((New-LiveOwner 'ORIGINAL'))) @($original) $true }
Assert-Refuses 'NEXT_WORK_CENSUS_INCOMPLETE' { Get-NextWorkCoveredIssues (New-Census @((New-LiveOwner 'original' 'implementation' 'different-lane'))) @($original) $true }
Assert-Refuses 'NEXT_WORK_CENSUS_INCOMPLETE' {
  $conflict = New-RoutingRow 'other-label' 'original' 12
  Get-NextWorkCoveredIssues (New-Census @((New-LiveOwner 'original.wd1.next'))) @($original,$relaunch,$conflict) $true
}
Assert-Refuses 'NEXT_WORK_CENSUS_INCOMPLETE' {
  $conflict = New-RoutingRow 'original' 'other-attempt' 11
  Get-NextWorkCoveredIssues (New-Census @((New-LiveOwner 'original'))) @($original,$conflict) $true
}
Assert-Refuses 'NEXT_WORK_CENSUS_INCOMPLETE' {
  $conflict = New-RoutingRow 'not-implementation' 'original' 11 'planning'
  Get-NextWorkCoveredIssues (New-Census @((New-LiveOwner 'original'))) @($original,$conflict) $true
}
Assert-Refuses 'NEXT_WORK_CENSUS_INCOMPLETE' {
  $invalid = New-RoutingRow 'original' 'original' '11'
  Get-NextWorkCoveredIssues (New-Census @((New-LiveOwner 'original'))) @($invalid) $true
}
Write-Output 'maps live lanes to issues or refuses: 13 checks passed'

$ledger = Join-Path ([IO.Path]::GetTempPath()) ("next-work-routing-" + [guid]::NewGuid().ToString('N') + '.jsonl')
$encoding = [Text.UTF8Encoding]::new($false)
$live = @($relaunch.label)
try {
  $lines = @(
    '{"kind":"next-work-selection","schema":"next-work-selection/v1","label":"original","issue":999}',
    '{"kind":"dispatch","label":"original","issue":998}',
    ($original | ConvertTo-Json -Compress -Depth 9),
    ($relaunch | ConvertTo-Json -Compress -Depth 9).Replace('dispatchRoutingSchema','dispatch\u0052outingSchema'),
    ((New-RoutingRow 'unrelated' 'unrelated' 42) | ConvertTo-Json -Compress -Depth 9)
  )
  $baseline = ($lines -join "`r`n") + "`r`n"
  [IO.File]::WriteAllText($ledger, $baseline, $encoding)
  $writer = [IO.File]::Open($ledger, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::Read)
  try {
    $actual = @(Read-NextWorkRoutingRows -Path $ledger -LiveLabels $live)
    Assert-NextWork ($actual.Count -eq 2 -and $actual[1].label -ceq $relaunch.label) 'Did not capture exact routing while canonical append is open'
    $actualJoin = Get-NextWorkCoveredIssues (New-Census @((New-LiveOwner 'original.wd1.next'))) $actual $true
    Assert-NextWork ($actualJoin.CoveredIssues.Count -eq 1 -and $actualJoin.CoveredIssues[0] -eq 11) 'Selection row spoofed the issue or escaped routing key was skipped'
    $writer.Write($encoding.GetBytes("{`"kind`":`"log-note`"}`n"))
    $writer.Flush()
  } finally { $writer.Dispose() }
  Assert-Refuses 'NEXT_WORK_CENSUS_INCOMPLETE' { Read-NextWorkRoutingRows -Path $ledger -LiveLabels $live -MaxBytes 20 }
  Assert-Refuses 'NEXT_WORK_CENSUS_INCOMPLETE' { Read-NextWorkRoutingRows -Path $ledger -LiveLabels $live -MaxRows 2 }
  foreach ($suffix in @('{"kind":"dispatch"',"[false]`n",($lines[2].Replace('"label":','"label":"forged","label":')+"`n"),($lines[2].Replace('"attemptId":','"attemptId":"forged","attemptId":')+"`n"))) {
    [IO.File]::WriteAllText($ledger, $baseline + $suffix, $encoding)
    Assert-Refuses 'NEXT_WORK_CENSUS_INCOMPLETE' { Read-NextWorkRoutingRows -Path $ledger -LiveLabels $live }
  }
  [IO.File]::WriteAllBytes($ledger, [byte[]]@(255, 10))
  Assert-Refuses 'NEXT_WORK_CENSUS_INCOMPLETE' { Read-NextWorkRoutingRows -Path $ledger -LiveLabels $live }
} finally {
  Remove-Item -LiteralPath $ledger -ErrorAction SilentlyContinue
}
Assert-Refuses 'NEXT_WORK_CENSUS_INCOMPLETE' { Read-NextWorkRoutingRows -Path $ledger -LiveLabels $live }
Assert-NextWork (@(Read-NextWorkRoutingRows -Path $ledger -LiveLabels @()).Count -eq 0) 'No live labels should need no history read'
Write-Output 'next-work routing ledger checks passed'

$selectorModule = Get-Module next-work-dispatch
& $selectorModule {
  $probes = [Collections.Generic.List[string]]::new()
  function Get-Item { param($LiteralPath,[switch]$Force,$ErrorAction); $probes.Add($LiteralPath); throw 'unexpected file probe' }
  $localLogs = Join-Path ([IO.Path]::GetTempPath()) 'synthetic-logs'
  $paths = @((Join-Path ([IO.Path]::GetTempPath()) 'outside-next-work.json'), '\\synthetic.invalid\share\frontier.json', '\\?\C:\frontier.json')
  if ($IsWindows) { $paths += [IO.Path]::Combine($localLogs,'NUL.stderr') }
  foreach ($path in $paths) {
    $refusal = try { Get-NextWorkLocalFile $localLogs $path } catch { $_.Exception.Message }
    if ($refusal -cne 'NEXT_WORK_INVALID' -or $probes.Count -ne 0) { throw 'off-root or nonlocal path was probed' }
  }
}

$runtime = Join-Path ([IO.Path]::GetTempPath()) ('next-work-candidate-' + [guid]::NewGuid().ToString('N'))
$logs = Join-Path $runtime 'logs'
[void][IO.Directory]::CreateDirectory($logs)
$frontier = Join-Path $logs 'frontier.json'
$ledger = Join-Path $runtime 'dispatch-log.jsonl'
$stderr = Join-Path $logs 'next-work-20261204T2229000000000Z.stderr'
$failure = [IO.Path]::ChangeExtension($stderr,'.failure.json')
$linkedRuntime = Join-Path $runtime 'linked-runtime'
$linkedLogs = Join-Path $linkedRuntime 'logs'
try {
  [IO.File]::WriteAllBytes($stderr,[byte[]]::new(0))
  [IO.File]::SetLastWriteTimeUtc($stderr, $now.AddSeconds(-40).UtcDateTime)
  $capture=@{schemaVersion='next-work-producer-failure/v1';observedAt=$now.AddSeconds(-39).UtcDateTime.ToString('o');
    exitCode=9;stderrSha256=(Get-FileHash -LiteralPath $stderr).Hash.ToLowerInvariant()}
  $failureArgs=@{Path=$stderr;RuntimeRoot=$runtime;Now=$now;Issue=11;ReadCensus={ New-Census @() }}
  Assert-Refuses $invalidInput { Resolve-NextWorkUnavailableSelection @failureArgs }
  [IO.File]::WriteAllText($failure,($capture | ConvertTo-Json -Compress))
  $unavailable = Resolve-NextWorkUnavailableSelection @failureArgs
  Assert-NextWork ($unavailable.enforcement -ceq 'unavailable' -and $unavailable.producerExitCode -eq 9 -and
    $null -eq $unavailable.outOfOrderEvidence) 'empty stderr with observed nonzero exit did not qualify'
  $outageOwner = New-RoutingRow 'outage-owner' 'outage-attempt' 11 'implementation' 'other-seat'
  [IO.File]::WriteAllText($ledger,(($outageOwner | ConvertTo-Json -Compress -Depth 9)+"`n"))
  $occupiedFailure=$failureArgs.Clone()
  $occupiedFailure.ReadCensus={ New-Census @((New-LiveOwner 'outage-owner' 'implementation' 'other-seat')) }
  Assert-Refuses 'NEXT_WORK_TARGET_ALREADY_ACTIVE' { Resolve-NextWorkUnavailableSelection @occupiedFailure }
  $occupiedFailure.Issue=12
  Assert-NextWork ((Resolve-NextWorkUnavailableSelection @occupiedFailure).enforcement -ceq 'unavailable') 'unrelated live ownership blocked producer outage'
  $occupiedFailure.ReadCensus={ New-Census @() 'partial' }
  Assert-Refuses 'NEXT_WORK_CENSUS_INCOMPLETE' { Resolve-NextWorkUnavailableSelection @occupiedFailure }
  [IO.File]::Delete($ledger)
  foreach ($edit in @(@{exitCode=0},@{exitCode='9'},@{observedAt=$now.AddSeconds(1).UtcDateTime.ToString('o')},@{stderrSha256=('f'*64)})) {
    $changed=$capture.Clone()
    foreach ($key in $edit.Keys) { $changed[$key]=$edit[$key] }
    [IO.File]::WriteAllText($failure,($changed | ConvertTo-Json -Compress))
    Assert-Refuses $invalidInput { Resolve-NextWorkUnavailableSelection @failureArgs }
  }
  [IO.File]::WriteAllText($failure,($capture | ConvertTo-Json -Compress))
  $oldFailure=$failureArgs.Clone(); $oldFailure.Now=$now.AddMinutes(30)
  Assert-Refuses $invalidInput { Resolve-NextWorkUnavailableSelection @oldFailure }
  [void][IO.Directory]::CreateDirectory($linkedRuntime)
  if ($IsWindows) { [void](New-Item -Path $linkedLogs -ItemType Junction -Target $logs) }
  else { [void][IO.Directory]::CreateSymbolicLink($linkedLogs,$logs) }
  $linked=$failureArgs.Clone();$linked.RuntimeRoot=$linkedRuntime;$linked.Path=Join-Path $linkedLogs ([IO.Path]::GetFileName($stderr))
  Assert-Refuses $invalidInput { Resolve-NextWorkUnavailableSelection @linked }
  Write-Output 'next-work unavailable checks: exact nonzero exit, matching empty stderr, freshness, no reparse, complete census and duplicate-owner refusal'
  [IO.File]::WriteAllBytes($frontier, $fixtureBytes)
  $inputs = @{Path=$frontier;HistoryPath=$ledger;Now=$now;ReadCensus={ New-Census @() };
    ReadTarget={ throw 'no synthetic native target supplied' }}
  $admitted = Resolve-NextWorkDispatchSelection @inputs -Issue 11
  Assert-NextWork ($admitted.enforcement -ceq 'enforced' -and $admitted.frontierRank -eq 1 -and
    $admitted.nextWorkSha256 -ceq $artifact.Sha256 -and $admitted.skippedAbove.Count -eq 0) 'top result did not bind the supplied artifact'
  $prOpen = Resolve-NextWorkDispatchSelection @inputs -Issue 12
  Assert-NextWork ($prOpen.action -ceq 'pr-open' -and $prOpen.skippedAbove[0] -eq 11) 'open PR lost required skipped evidence'
  Assert-Refuses 'NEXT_WORK_OUT_OF_ORDER' { Resolve-NextWorkDispatchSelection @inputs -Issue 13 }
  $nativePull = [pscustomobject]@{number=113;state='OPEN';isDraft=$true;headRefName='codex/repair-13';
    headRefOid='d'*40;title='Repair unfinished work';body='Part of #13';
    headRepository=[pscustomobject]@{nameWithOwner='chase-sets/chase-sets'}}
  $nativeRepairIssue = [pscustomobject]@{number=13;state='OPEN';labels=[pscustomobject]@{
    totalCount=0;pageInfo=[pscustomobject]@{hasNextPage=$false};nodes=@()}}
  $nativeRepair = [pscustomobject]@{data=[pscustomobject]@{repository=[pscustomobject]@{
    nameWithOwner='chase-sets/chase-sets';issue=$nativeRepairIssue;pullRequest=$nativePull}}}
  $prRepair = @{Pr=113;Issue=13;Branch='codex/repair-13';HistoryPath=$ledger;ReadCensus=$inputs.ReadCensus;
    ReadRepairPr={param($pr,$issue) if ($pr -ne 113 -or $issue -ne 13) {throw 'wrong native request'}; $nativeRepair};
    AssertPublishedAncestor={param($head) if ($head -cne ('d'*40)) {throw 'wrong native head'}}}
  $noParser = 'NEXT_WORK_PR_REPAIR_MARKDOWN_UNAVAILABLE: use a supported pwsh with its bundled Markdown parser'
  foreach ($type in @($null, [string])) {
    Assert-Refuses $noParser { & $selectorModule { param($candidate) Get-NextWorkMarkdownPipeline $candidate } $type }
  }
  $prRepairReceipt = Resolve-NextWorkRepairSelection @prRepair
  Assert-NextWork ($prRepairReceipt.enforcement -ceq 'exempt:pr-repair' -and $prRepairReceipt.repairPr -eq 113 -and
    $prRepairReceipt.repairPrHead -ceq ('d'*40) -and $null -eq $prRepairReceipt.frontierRank -and
    $null -eq $prRepairReceipt.nextWorkSha256) 'open draft repair did not carry its exact exempt evidence'
  foreach ($reference in @('Part of [#13 Finish the worker job repair](https://github.com/chase-sets/chase-sets/issues/13).',
      'Refs #13','Closes #13','Fixed #13','Resolves #13')) {
    $nativePull.body = "Earlier context.`r`n$reference`r`nMore context."
    Assert-NextWork ((Resolve-NextWorkRepairSelection @prRepair).repairPr -eq 113) "valid directive refused: $reference"
  }
  $nativePull.body='No issue in body'
  $nativePull.title='Refs #13'
  Assert-NextWork ((Resolve-NextWorkRepairSelection @prRepair).repairPr -eq 113) 'title directive refused'
  $nativePull.title='Repair unfinished work'
  foreach ($reference in @('Part of #12', 'Part of #130', 'This merely mentions #13.', 'not Part of #13',
      'Part of [#13](https://github.com/chase-sets/chase-sets/issues/12)',
      'Part of [#12](https://github.com/chase-sets/chase-sets/issues/13)',
      'Part of [#13](https://github.com/chase-sets/chase-sets-controller/issues/13)',
      'Part of [#13](https://github.com/chase-sets/chase-sets/issues/13#issuecomment-12)')) {
    $nativePull.body=$reference
    Assert-Refuses $invalidRepair { Resolve-NextWorkRepairSelection @prRepair }
  }
  $htmlRefusal = 'NEXT_WORK_PR_REPAIR_DIRECTIVE_NOT_VISIBLE: use no raw HTML other than complete comments'
  $hiddenReferences = [ordered]@{
    'multiline comment' = "<!--`nPart of #13`n-->"
    'inline comment' = "Context <!-- note`nRefs #13`n--> more context"
    'unterminated comment' = "<!--`nPart of #13"
    'backtick fence' = ('```markdown' + "`r`nPart of #13`r`n" + '```')
    'tilde fence' = "~~~markdown`nRefs #13`n~~~"
    'unterminated fence' = "~~~markdown`nPart of #13"
    'short closing fence' = "~~~~`n~~~`nRefs #13`n~~~~"
    'indented code' = "Context`n`n    Part of #13"
    'blockquote' = '> Part of #13'
    'lazy blockquote continuation' = "> Quoted context`nPart of #13"
    'lazy list continuation' = "- Item context`nPart of #13"
  }
  $acceptedHidden = foreach ($case in $hiddenReferences.GetEnumerator()) {
    $nativePull.body = $case.Value
    $observed = try { (Resolve-NextWorkRepairSelection @prRepair).enforcement } catch { $_.Exception.Message }
    $expected = if ($case.Key -ceq 'unterminated comment') { $htmlRefusal } else { $invalidRepair }
    if ($observed -cne $expected) { "$($case.Key): $observed" }
  }
  Assert-NextWork (-not $acceptedHidden) "Hidden issue directives did not refuse: $($acceptedHidden -join '; ')"
  foreach ($case in @('multiline comment','inline comment','backtick fence','tilde fence','short closing fence','indented code','blockquote')) {
    $nativePull.body = "$($hiddenReferences[$case])`n`nPart of #13"
    Assert-NextWork ((Resolve-NextWorkRepairSelection @prRepair).repairPr -eq 113) "visible directive after $case refused"
  }
  $nativePull.body = "~~~`n<!--`n~~~`n`nRefs #13"
  Assert-NextWork ((Resolve-NextWorkRepairSelection @prRepair).repairPr -eq 113) 'comment opener inside fence hid visible directive'
  $htmlCases = [ordered]@{
    'collapsed detail' = "<details><summary>Hidden</summary>`n`nPart of #13`n`n</details>"
    'visible line after details' = "<details><summary>Context</summary>`n`nMore.`n`n</details>`n`nPart of #13"
    'nested raw HTML block' = "> <details>`n>`n> Context.`n>`n> </details>`n`nRefs #13"
    'inline pre' = "Context <pre>`nPart of #13`n</pre> after"
    'inline span' = "Context <span hidden>`nPart of #13`n</span> after"
    'inline collapsed detail across paragraphs' = "Context <details><summary>x</summary>`n`nPart of #13`n`nMore </details> context"
    'inline HTML elsewhere' = "Refs #13`n`nThis is <strong>unrelated bold HTML</strong>."
    'inline HTML nested in a quote and emphasis' = "> Example *prefix <em>markup</em>*`n`nRefs #13"
    'raw HTML after a leading match' = "Refs #13`n`n<details>Context</details>"
    'comment followed by raw HTML' = "<!-- template --> <span hidden>`n`nPart of #13"
  }
  $acceptedHtml = foreach ($case in $htmlCases.GetEnumerator()) {
    $nativePull.body = $case.Value
    $observed = try { (Resolve-NextWorkRepairSelection @prRepair).enforcement } catch { $_.Exception.Message }
    if ($observed -cne $htmlRefusal) { "$($case.Key): $observed" }
  }
  Assert-NextWork (-not $acceptedHtml) "Raw HTML did not produce a visibility refusal: $($acceptedHtml -join '; ')"
  $nativePull.title='Refs #13'
  $nativePull.body='<details>Context</details>'
  Assert-Refuses $htmlRefusal { Resolve-NextWorkRepairSelection @prRepair }
  $nativePull.title='Repair unfinished work'
  $nativePull.body="<!-- template --> <!-- metadata -->`n`nPart of #13`n`n<!-- footer`nHidden -->"
  Assert-NextWork ((Resolve-NextWorkRepairSelection @prRepair).repairPr -eq 113) 'complete template comments obscured a plain directive'
  $nativePull.body="Context <!-- <details> template -->`nPart of #13`nContext <!-- </details> -->"
  Assert-NextWork ((Resolve-NextWorkRepairSelection @prRepair).repairPr -eq 113) 'complete inline comments obscured a plain directive'
  $nativePull.body='Part of #13'
  foreach ($case in @(
      @{Object=$nativePull; Key='state'; Value='CLOSED'},
      @{Object=$nativePull; Key='state'; Value='MERGED'},
      @{Object=$nativePull; Key='number'; Value=114},
      @{Object=$nativePull; Key='headRefName'; Value='codex/other-branch'},
      @{Object=$nativePull; Key='headRefOid'; Value='missing'},
      @{Object=$nativePull.headRepository; Key='nameWithOwner'; Value='other/chase-sets'},
      @{Object=$nativeRepair.data.repository; Key='pullRequest'; Value=$null},
      @{Object=$nativeRepairIssue; Key='state'; Value='CLOSED'},
      @{Object=$nativeRepairIssue.labels.pageInfo; Key='hasNextPage'; Value=$true})) {
    $before = $case.Object.($case.Key)
    try {
      $case.Object.($case.Key) = $case.Value
      Assert-Refuses $invalidRepair { Resolve-NextWorkRepairSelection @prRepair }
    } finally { $case.Object.($case.Key) = $before }
  }
  foreach ($label in @('dispatch:platform','dispatch:platform-return')) {
    $nativeRepairIssue.labels.nodes=@([pscustomobject]@{name=$label})
    $nativeRepairIssue.labels.totalCount=1
    Assert-Refuses $invalidRepair { Resolve-NextWorkRepairSelection @prRepair }
  }
  $nativeRepairIssue.labels.nodes=@(); $nativeRepairIssue.labels.totalCount=0
  $unknownPr = $prRepair.Clone(); $unknownPr.ReadRepairPr={throw 'provider unavailable'}
  Assert-Refuses $invalidRepair { Resolve-NextWorkRepairSelection @unknownPr }
  $unknownPr.ReadRepairPr={ [pscustomobject]@{data=$nativeRepair.data;errors=@([pscustomobject]@{type='NOT_FOUND'})} }
  Assert-Refuses $invalidRepair { Resolve-NextWorkRepairSelection @unknownPr }
  $shallow = $prRepair.Clone(); $shallow.AssertPublishedAncestor={throw 'history proof unavailable'}
  Assert-Refuses $invalidRepair { Resolve-NextWorkRepairSelection @shallow }
  $owner = New-RoutingRow 'owner' 'existing-repair' 13
  [IO.File]::WriteAllText($ledger,(($owner | ConvertTo-Json -Compress) + "`n"),$encoding)
  $occupied = $prRepair.Clone(); $occupied.ReadCensus={ New-Census @((New-LiveOwner 'owner')) }
  Assert-Refuses 'NEXT_WORK_TARGET_ALREADY_ACTIVE' { Resolve-NextWorkRepairSelection @occupied }
  [IO.File]::Delete($ledger)
  $occupied.ReadCensus={ New-Census @() 'partial' }
  Assert-Refuses 'NEXT_WORK_CENSUS_INCOMPLETE' { Resolve-NextWorkRepairSelection @occupied }
  Write-Output 'next-work PR repair checks: native open draft, exact issue and head, local ancestry, authority and duplicate-owner refusal'
  Assert-Refuses 'NEXT_WORK_ACTION_MISMATCH' { Resolve-NextWorkDispatchSelection @inputs -Issue 14 }
  Assert-Refuses 'NEXT_WORK_OUT_OF_ORDER' { Resolve-NextWorkDispatchSelection @inputs -Issue 98 }
  # The producer turns a current structural failure into planning work. It
  # leaves missing/stale/unknown readiness as work that still needs checking.
  $readinessFrontier = New-Fixture
  $higher = $readinessFrontier.classes.product[0]
  foreach ($status in @('missing','stale','unknown')) {
    $higher.readiness = $status
    $higher.reasons = @()
    [IO.File]::WriteAllText($frontier, ($readinessFrontier | ConvertTo-Json -Depth 9), $encoding)
    Assert-Refuses 'NEXT_WORK_OUT_OF_ORDER' { Resolve-NextWorkDispatchSelection @inputs -Issue 13 }
    Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' {
      Resolve-NextWorkDispatchSelection @inputs -Issue 13 -OutOfOrderReason not-dispatchable -OutOfOrderEvidence "11:$status"
    }
  }
  $higher.action = 'planning-repair'
  $higher.readiness = 'not-ready'
  $higher.reasons = @('STRUCTURAL_NOT_READY')
  [IO.File]::WriteAllText($frontier, ($readinessFrontier | ConvertTo-Json -Depth 9), $encoding)
  Assert-Refuses 'NEXT_WORK_ACTION_MISMATCH' { Resolve-NextWorkDispatchSelection @inputs -Issue 11 }
  $readyBelowRepair = Resolve-NextWorkDispatchSelection @inputs -Issue 13
  Assert-NextWork ($readyBelowRepair.enforcement -ceq 'enforced' -and $readyBelowRepair.frontierRank -eq 3 -and
    $readyBelowRepair.skippedAbove.Count -eq 0 -and $null -eq $readyBelowRepair.outOfOrderReason) 'structural planning repair blocked or overrode the next implementation'
  $excluded = Resolve-NextWorkDispatchSelection @inputs -Issue 13 -OutOfOrderReason not-dispatchable -OutOfOrderEvidence '11:STRUCTURAL_NOT_READY'
  Assert-NextWork ($excluded.outOfOrderReason -ceq 'not-dispatchable' -and $excluded.outOfOrderEvidence -ceq '11:STRUCTURAL_NOT_READY' -and
    $excluded.skippedAbove.Count -eq 0) 'proven structural exclusion was not reported'
  foreach ($wrong in @('12:STRUCTURAL_NOT_READY','11:STRUCTURAL_NOT_READY,11:STRUCTURAL_NOT_READY','11:UNKNOWN')) {
    Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' {
      Resolve-NextWorkDispatchSelection @inputs -Issue 13 -OutOfOrderReason not-dispatchable -OutOfOrderEvidence $wrong
    }
  }
  $readinessFrontier.classes.product[1].action = 'readiness-check'
  $readinessFrontier.classes.product[1].readiness = 'unknown'
  [IO.File]::WriteAllText($frontier, ($readinessFrontier | ConvertTo-Json -Depth 9), $encoding)
  Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' {
    Resolve-NextWorkDispatchSelection @inputs -Issue 13 -OutOfOrderReason not-dispatchable -OutOfOrderEvidence '11:STRUCTURAL_NOT_READY'
  }
  $opsFrontier = New-Fixture
  $opsFrontier.classes.ops += @{issue=22; rank=2; laneClass='ops'; action='implement'; unlockCount=1}
  [IO.File]::WriteAllText($frontier, ($opsFrontier | ConvertTo-Json -Depth 9), $encoding)
  $unblock = $inputs.Clone()
  $unblock.OutOfOrderReason = 'unblocks-product'
  $unblock.OutOfOrderEvidence = '40'
  $native = [pscustomobject]@{data=[pscustomobject]@{repository=[pscustomobject]@{
    nameWithOwner='chase-sets/chase-sets'; issue=[pscustomobject]@{number=22; state='OPEN'; blocking=[pscustomobject]@{
      totalCount=2; pageInfo=[pscustomobject]@{hasNextPage=$false}; nodes=@(
        [pscustomobject]@{number=40; state='OPEN'; repository=[pscustomobject]@{nameWithOwner='chase-sets/chase-sets'};
          labels=[pscustomobject]@{totalCount=1; pageInfo=[pscustomobject]@{hasNextPage=$false}; nodes=@([pscustomobject]@{name='kind:product'})}}
        [pscustomobject]@{number=40; state='OPEN'; repository=[pscustomobject]@{nameWithOwner='other/repo'}}
      )
    }}
  }}}
  $unblock.ReadBlocking = { param($requested) if ($requested -ne 22) { throw 'wrong target' }; $native }
  $productive = Resolve-NextWorkDispatchSelection @unblock -Issue 22
  Assert-NextWork ($productive.outOfOrderReason -ceq 'unblocks-product' -and
    $productive.outOfOrderEvidence -ceq '40' -and $productive.skippedAbove[0] -eq 21) 'unblock lost the verified edge or skipped rank'
  $nativeIssue = $native.data.repository.issue
  $nativeEdge = $nativeIssue.blocking.nodes[0]
  $nativeLabel = $nativeEdge.labels.nodes[0]
  foreach ($case in @(
      @{ Object=$nativeIssue; Key='number'; Value='22' },
      @{ Object=$nativeIssue; Key='state'; Value='CLOSED' },
      @{ Object=$nativeIssue; Key='state'; Value=@('OPEN') },
      @{ Object=$nativeIssue.blocking; Key='totalCount'; Value=3 },
      @{ Object=$nativeIssue.blocking.pageInfo; Key='hasNextPage'; Value=$true },
      @{ Object=$nativeIssue.blocking.pageInfo; Key='hasNextPage'; Value='false' },
      @{ Object=$nativeIssue.blocking; Key='nodes'; Value=@($nativeEdge,$nativeEdge) },
      @{ Object=$nativeEdge; Key='state'; Value='CLOSED' },
      @{ Object=$nativeEdge; Key='state'; Value=@('OPEN') },
      @{ Object=$nativeEdge.repository; Key='nameWithOwner'; Value='Chase-sets/chase-sets' },
      @{ Object=$nativeEdge.repository; Key='nameWithOwner'; Value='other/repo' },
      @{ Object=$nativeEdge.labels; Key='totalCount'; Value=2 },
      @{ Object=$nativeEdge.labels.pageInfo; Key='hasNextPage'; Value=$true },
      @{ Object=$nativeLabel; Key='name'; Value="kind:pro$([char]0xad)duct" },
      @{ Object=$nativeLabel; Key='name'; Value='kind:ops' }
  )) {
    $before = $case.Object.($case.Key)
    try {
      $case.Object.($case.Key) = $case.Value
      Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' { Resolve-NextWorkDispatchSelection @unblock -Issue 22 }
    } finally { $case.Object.($case.Key) = $before }
  }
  foreach ($evidence in @('40,40','22','40,41','041','2147483648')) {
    $unblock.OutOfOrderEvidence = $evidence
    Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' { Resolve-NextWorkDispatchSelection @unblock -Issue 22 }
  }
  $unblock.OutOfOrderEvidence = '40'
  Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' { Resolve-NextWorkDispatchSelection @unblock -Issue 13 }
  Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' { Resolve-NextWorkDispatchSelection @unblock -Issue 98 }
  $unblock.ReadBlocking = { [pscustomobject]@{data=$native.data; errors=@([pscustomobject]@{type='NOT_FOUND'})} }
  Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' { Resolve-NextWorkDispatchSelection @unblock -Issue 22 }
  $unblock.ReadBlocking = { throw 'provider unavailable' }
  Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' { Resolve-NextWorkDispatchSelection @unblock -Issue 22 }
  $overrideFrontier=New-Fixture
  $overrideFrontier.classes.product[2].priority=0
  [IO.File]::WriteAllText($frontier,($overrideFrontier | ConvertTo-Json -Depth 9),$encoding)
  $emergency=Resolve-NextWorkDispatchSelection @inputs -Issue 13 -OutOfOrderReason p0-emergency -OutOfOrderEvidence '13'
  Assert-NextWork ($emergency.outOfOrderReason -ceq 'p0-emergency' -and
    $emergency.outOfOrderEvidence -ceq '13' -and $emergency.skippedAbove[0] -eq 11) 'P0 override lost its target or skipped rank'
  Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' {
    Resolve-NextWorkDispatchSelection @inputs -Issue 13 -OutOfOrderReason p0-emergency -OutOfOrderEvidence '12'
  }
  Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' {
    Resolve-NextWorkDispatchSelection @inputs -Issue 98 -OutOfOrderReason p0-emergency -OutOfOrderEvidence '98'
  }
  Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' {
    Resolve-NextWorkDispatchSelection @inputs -Issue 12 -OutOfOrderReason p0-emergency -OutOfOrderEvidence '12'
  }
  $commentId=[long]6825942181
  $commentUrl="https://github.com/chase-sets/chase-sets/issues/80#issuecomment-$commentId"
  $toddInputs=$inputs.Clone()
  $toddInputs.OutOfOrderReason='todd-named'
  $toddInputs.OutOfOrderEvidence=$commentUrl
  $comment=[pscustomobject]@{
    id=$commentId; html_url=$commentUrl; issue_url='https://api.github.com/repos/chase-sets/chase-sets/issues/80'
    login='todd-skelton'; kind='User'; targetNamed=$true
  }
  $toddInputs.ReadToddComment={
    param($requestedComment,$requestedTarget)
    if($requestedComment -ne $commentId -or $requestedTarget -ne 13){throw 'wrong observer request'}
    $comment
  }
  $named=Resolve-NextWorkDispatchSelection @toddInputs -Issue 13
  Assert-NextWork ($named.outOfOrderReason -ceq 'todd-named' -and $named.outOfOrderEvidence -ceq $commentUrl -and
    $named.skippedAbove[0] -eq 11) 'Todd receipt lost the native comment URL or skipped issue'
  foreach($case in @(
    @{key='login';value='someone-else'}, @{key='login';value='Todd-Skelton'}, @{key='kind';value='Bot'},
    @{key='id';value='6825942181'}, @{key='targetNamed';value='true'}, @{key='targetNamed';value=$false},
    @{key='issue_url';value='https://api.github.com/repos/chase-sets/chase-sets/issues/81'},
    @{key='html_url';value="https://github.com/chase-sets/chase-sets/issues/81#issuecomment-$commentId"}
  )){
    $originalValue=$comment.($case.key)
    $comment.($case.key)=$case.value
    Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' { Resolve-NextWorkDispatchSelection @toddInputs -Issue 13 }
    $comment.($case.key)=$originalValue
  }
  $comment.html_url="https://github.com/chase-sets/chase-sets/issues/13#issuecomment-$commentId"
  $comment.issue_url='https://api.github.com/repos/chase-sets/chase-sets/issues/13'
  $comment.targetNamed=$false
  $toddInputs.OutOfOrderEvidence=$comment.html_url
  $sameIssue=Resolve-NextWorkDispatchSelection @toddInputs -Issue 13
  Assert-NextWork ($sameIssue.outOfOrderEvidence -ceq $comment.html_url) 'comment on exact issue was refused'
  $toddInputs.ReadToddComment={ throw 'native lookup unavailable' }
  Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' { Resolve-NextWorkDispatchSelection @toddInputs -Issue 13 }
  $toddInputs.OutOfOrderEvidence='https://github.com/chase-sets/chase-sets/issues/13#issuecomment-9223372036854775808'
  Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' { Resolve-NextWorkDispatchSelection @toddInputs -Issue 13 }
  $toddInputs.OutOfOrderEvidence=$commentUrl
  Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' { Resolve-NextWorkDispatchSelection @toddInputs -Issue 98 }
  $target = [pscustomobject]@{ number=98; state='OPEN'; labels=[pscustomobject]@{
    totalCount=1; pageInfo=[pscustomobject]@{hasNextPage=$false}; nodes=@([pscustomobject]@{name='priority:p0'})
  }}
  $targetReader = { param($number) if ($target.number -ne $number) { throw 'wrong target' }
    [pscustomobject]@{data=[pscustomobject]@{repository=[pscustomobject]@{nameWithOwner='chase-sets/chase-sets';issue=$target}}}
  }
  $toddInputs.ReadTarget = $targetReader
  $toddInputs.ReadToddComment = { param($id,$issue) if ($id -ne $commentId -or $issue -ne 98) { throw 'wrong target' }
    [pscustomobject]@{ id=$commentId;html_url=$commentUrl;issue_url='https://api.github.com/repos/chase-sets/chase-sets/issues/80';
      login='todd-skelton';kind='User';targetNamed=$true }
  }
  $classless = Resolve-NextWorkDispatchSelection @toddInputs -Issue 98
  Assert-NextWork ($null -eq $classless.laneClass -and $classless.outOfOrderReason -ceq 'todd-named') 'verified Todd naming did not admit an open classless issue'
  $classlessInputs = $inputs.Clone(); $classlessInputs.ReadTarget = $targetReader
  $classless = Resolve-NextWorkDispatchSelection @classlessInputs -Issue 98 -OutOfOrderReason p0-emergency -OutOfOrderEvidence '98'
  Assert-NextWork ($null -eq $classless.laneClass -and $classless.outOfOrderReason -ceq 'p0-emergency') 'native P0 label did not admit an open classless issue'
  $program = $classlessInputs.Clone()
  $program.OutOfOrderReason = 'program-continuation'
  $program.OutOfOrderEvidence = 'program:corten-native'
  $target.labels.nodes[0].name = $program.OutOfOrderEvidence
  Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' { Resolve-NextWorkDispatchSelection @program -Issue 98 }
  $target | Add-Member -NotePropertyName milestone -NotePropertyValue $null
  $selection = Resolve-NextWorkDispatchSelection @program -Issue 98
  Assert-NextWork ($selection.enforcement -ceq 'enforced' -and $null -eq $selection.laneClass -and
    $selection.outOfOrderReason -ceq 'program-continuation' -and $selection.outOfOrderEvidence -ceq 'program:corten-native') 'program selection lost its exact label or bypassed ranked input'
  foreach ($bad in @('corten-native','program:','Program:native','program:Native','program:a_b',"program:a`n",('program:' + 'a'*49))) {
    $program.OutOfOrderEvidence = $bad
    $target.labels.nodes[0].name = $bad
    Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' { Resolve-NextWorkDispatchSelection @program -Issue 98 }
  }
  $program.OutOfOrderEvidence = 'program:corten-native'
  foreach ($other in @('kind:product','program:Corten-native','program:other',"program:corten`u{ad}-native")) {
    $target.labels.nodes[0].name = $other
    Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' { Resolve-NextWorkDispatchSelection @program -Issue 98 }
  }
  $target.labels.nodes[0].name = $program.OutOfOrderEvidence
  $target.milestone = [pscustomobject]@{number=7}
  Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' { Resolve-NextWorkDispatchSelection @program -Issue 98 }
  $target.milestone = $null
  foreach ($rankedIssue in @(11,13,14)) {
    $target.number = $rankedIssue
    Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' { Resolve-NextWorkDispatchSelection @program -Issue $rankedIssue }
  }
  $target.number = 98
  $target.state = 'CLOSED'
  Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' { Resolve-NextWorkDispatchSelection @program -Issue 98 }
  $target.state = 'OPEN'
  $target.labels.pageInfo.hasNextPage = $true
  Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' { Resolve-NextWorkDispatchSelection @program -Issue 98 }
  $target.labels.pageInfo.hasNextPage = $false
  $program.ReadTarget = { param($number)
    [pscustomobject]@{data=(& $targetReader $number).data; errors=@([pscustomobject]@{type='FORBIDDEN'})}
  }
  Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' { Resolve-NextWorkDispatchSelection @program -Issue 98 }
  foreach ($hold in @('dispatch:platform','dispatch:platform-return')) {
    $target.labels.nodes[0].name = $hold
    Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' { Resolve-NextWorkDispatchSelection @toddInputs -Issue 98 }
  }
  $target.labels.nodes[0].name = 'kind:product'
  $target.state = 'CLOSED'
  Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' { Resolve-NextWorkDispatchSelection @toddInputs -Issue 98 }
  $target.state = 'OPEN'
  $breakerInputs = $classlessInputs.Clone(); $target.number = 13
  $breaker = [pscustomobject]@{kind='breaker-open';breakerScope='pipeline';issue=13;pr=50;ts='2026-12-04T22:20:00Z'}
  $clear = [pscustomobject]@{kind='breaker-clear';breakerScope='pipeline';issue=13;pr=51;ts='2026-12-04T22:25:00Z'}
  $writeBreaker = {
    [IO.File]::WriteAllLines($ledger,[string[]]@(($breaker | ConvertTo-Json -Compress),($clear | ConvertTo-Json -Compress)),$encoding)
  }
  & $writeBreaker
  $repair = Resolve-NextWorkDispatchSelection @breakerInputs -Issue 13 -OutOfOrderReason breaker-repair -OutOfOrderEvidence '13'
  Assert-NextWork ($repair.outOfOrderEvidence -ceq '13' -and $repair.skippedAbove[0] -eq 11) 'an unrelated clear closed the exact live repair'
  Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' {
    Resolve-NextWorkDispatchSelection @breakerInputs -Issue 13 -OutOfOrderReason breaker-repair -OutOfOrderEvidence '12'
  }
  $clear.pr = 50
  & $writeBreaker
  Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' {
    Resolve-NextWorkDispatchSelection @breakerInputs -Issue 13 -OutOfOrderReason breaker-repair -OutOfOrderEvidence '13'
  }
  $breaker.breakerScope = 'artifact'
  & $writeBreaker
  Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' {
    Resolve-NextWorkDispatchSelection @breakerInputs -Issue 13 -OutOfOrderReason breaker-repair -OutOfOrderEvidence '13'
  }
  [IO.File]::AppendAllText($ledger,'{"kind":',$encoding)
  Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' {
    Resolve-NextWorkDispatchSelection @breakerInputs -Issue 13 -OutOfOrderReason breaker-repair -OutOfOrderEvidence '13'
  }
  [IO.File]::WriteAllText($frontier,($overrideFrontier | ConvertTo-Json -Depth 9).Replace('"priority"','"Priority"'),$encoding)
  Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' {
    Resolve-NextWorkDispatchSelection @inputs -Issue 13 -OutOfOrderReason p0-emergency -OutOfOrderEvidence '13'
  }
  $overrideFrontier.classes.product[2].priority='0'
  [IO.File]::WriteAllText($frontier,($overrideFrontier | ConvertTo-Json -Depth 9),$encoding)
  Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' {
    Resolve-NextWorkDispatchSelection @inputs -Issue 13 -OutOfOrderReason p0-emergency -OutOfOrderEvidence '13'
  }
  Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' {
    Resolve-NextWorkDispatchSelection @inputs -Issue 13 -OutOfOrderReason footprint-conflict -OutOfOrderEvidence '21'
  }
  $conflicting=New-RoutingRow 'ops-owner' 'ops-attempt' 21
  [IO.File]::WriteAllText($ledger,(($conflicting | ConvertTo-Json -Compress) + "`n"),$encoding)
  $inputs.ReadCensus={ New-Census @((New-LiveOwner 'ops-owner')) }
  $footprint=Resolve-NextWorkDispatchSelection @inputs -Issue 13 -OutOfOrderReason footprint-conflict -OutOfOrderEvidence '21'
  Assert-NextWork ($footprint.outOfOrderReason -ceq 'footprint-conflict' -and
    $footprint.outOfOrderEvidence -ceq '21' -and $footprint.skippedAbove[0] -eq 11) 'live conflicting issue was not bound'
  foreach($evidence in @('21,21','21,9999','021','21,2147483648','21, 22','21,')){
    Assert-Refuses 'NEXT_WORK_OVERRIDE_INVALID' {
      Resolve-NextWorkDispatchSelection @inputs -Issue 13 -OutOfOrderReason footprint-conflict -OutOfOrderEvidence $evidence
    }
  }
  $inputs.ReadCensus={ New-Census @((New-LiveOwner 'ops-owner')) 'partial' }
  Assert-Refuses 'NEXT_WORK_CENSUS_INCOMPLETE' {
    Resolve-NextWorkDispatchSelection @inputs -Issue 13 -OutOfOrderReason footprint-conflict -OutOfOrderEvidence '21'
  }
  [IO.File]::Delete($ledger)
  [IO.File]::WriteAllBytes($frontier, $fixtureBytes)
  $inputs.ReadCensus = { New-Census @() 'partial' }
  Assert-Refuses 'NEXT_WORK_CENSUS_INCOMPLETE' { Resolve-NextWorkDispatchSelection @inputs -Issue 11 }
  $inputs.ReadCensus = { New-Census @((New-LiveOwner 'original')) }
  Assert-Refuses 'NEXT_WORK_CENSUS_INCOMPLETE' { Resolve-NextWorkDispatchSelection @inputs -Issue 13 }
  [IO.File]::WriteAllText($ledger, (($original | ConvertTo-Json -Compress) + "`n"), $encoding)
  $coveredLower = Resolve-NextWorkDispatchSelection @inputs -Issue 13
  Assert-NextWork ($coveredLower.frontierRank -eq 3 -and $coveredLower.skippedAbove.Count -eq 0) 'exact covered owner did not unblock the next item'
  Assert-Refuses 'NEXT_WORK_TARGET_ALREADY_ACTIVE' { Resolve-NextWorkDispatchSelection @inputs -Issue 11 }
  $otherWorktree = New-RoutingRow 'other-seat-pr' 'other-seat-attempt' 12 'implementation' 'other-seat'
  $otherWorktree.worktree = 'C:/test/other-seat'
  [IO.File]::AppendAllText($ledger, (($otherWorktree | ConvertTo-Json -Compress) + "`n"), $encoding)
  $inputs.ReadCensus = { New-Census @((New-LiveOwner 'other-seat-pr' 'implementation' 'other-seat')) }
  Assert-Refuses 'NEXT_WORK_TARGET_ALREADY_ACTIVE' { Resolve-NextWorkDispatchSelection @inputs -Issue 12 }
  $outside = Join-Path $runtime 'outside-frontier.json'
  [IO.File]::WriteAllBytes($outside, $fixtureBytes)
  $outsideInputs = $inputs.Clone(); $outsideInputs.Path = $outside
  Assert-Refuses $invalidInput { Resolve-NextWorkDispatchSelection @outsideInputs -Issue 13 }
  [IO.File]::Delete($outside)
  $inputs.Now = $now.AddMilliseconds(1)
  $inputs.ReadCensus = { throw 'must not read census after stale input' }
  Assert-Refuses 'NEXT_WORK_STALE' { Resolve-NextWorkDispatchSelection @inputs -Issue 11 }
  [IO.File]::WriteAllBytes($frontier, [byte[]]::new(16MB + 1))
  Assert-Refuses $invalidInput { Resolve-NextWorkDispatchSelection @inputs -Issue 11 }
} finally {
  if ([IO.Directory]::Exists($linkedLogs)) { [IO.Directory]::Delete($linkedLogs) }
  if ([IO.Directory]::Exists($linkedRuntime)) { [IO.Directory]::Delete($linkedRuntime) }
  [IO.File]::Delete($failure)
  [IO.File]::Delete($stderr)
  [IO.File]::Delete($ledger)
  [IO.File]::Delete($frontier)
  [IO.Directory]::Delete($logs)
  [IO.Directory]::Delete($runtime)
}
Write-Output 'next-work admission and receipt checks passed'
