[CmdletBinding()]
param([string]$GuardRevision = '',
  [ValidateSet('', 'omit-truncation', 'restore-scaled-budget', 'omit-lock-expiry-recheck', 'restore-per-candidate-snapshot', 'restore-process-snapshot-fallback', 'restore-git-snapshot-fallback', 'restore-detached-default', 'omit-absent-pid-dead')][string]$Mutant = '')
$ErrorActionPreference = 'Stop'
function Assert-True($Condition, [string]$Message) {
  if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
}
function Read-Source([string]$Name) {
  if (-not $GuardRevision) { return [IO.File]::ReadAllText((Join-Path $PSScriptRoot $Name)) }
  $lines = @(& git -C (Split-Path -Parent $PSScriptRoot) show "${GuardRevision}:.orchestrator/$Name")
  if ($LASTEXITCODE -ne 0) { throw "cannot read $Name at $GuardRevision" }
  return $lines -join [Environment]::NewLine
}
$fixture = @{ Now = 0L; Cost = 0; Mode = 'healthy'; Calls = 0; GitCalls = 0; Last = $null
  Pending = [Collections.Generic.List[int]]::new(); CensusDeadline = 0; Hook = $null; MaxRecords = 64 }
function New-CensusClock {
  $clock = [pscustomobject]@{ Source = $fixture; Origin = $fixture.Now }
  $clock | Add-Member ScriptProperty ElapsedMilliseconds { $this.Source.Now - $this.Origin }
  $clock | Add-Member ScriptMethod Restart { $this.Origin = $this.Source.Now }
  return $clock
}
$ownershipSource = Read-Source 'dispatch-ownership.ps1'
$source = Read-Source 'invoke-heavy-verifier.ps1'
$script:heavyRoutingSnapshotModule = Join-Path $PSScriptRoot 'review-head-contract.psm1'
if ($Mutant -ceq 'omit-truncation') {
  $needle = '$live.health.counts.truncated -gt 0 -or '
  Assert-True ($source.Contains($needle)) 'omit-truncation target exists'
  $source = $source.Replace($needle, '')
  # Isolate the counter guard: diagnostics cannot mask its omission.
  $source = $source.Replace('(Get-DispatchBlockingDiagnostics $live)', '$false')
}
if ($Mutant -ceq 'restore-scaled-budget') {
  $needle = '$censusDeadlineMs = $observationDeadlineMs'
  Assert-True ($source.Contains($needle)) 'restore-scaled-budget target exists'
  $source = $source.Replace($needle, '$censusDeadlineMs = [int][Math]::Min([Math]::Min(30000, [Math]::Max(5000, 2000 * $beforePaths.Count)), $observationDeadlineMs)')
}
if ($Mutant -ceq 'omit-lock-expiry-recheck') {
  $needle = '  Assert-HeavyAdmissionAfterLock $queueLockCreated'
  Assert-True ($source.Contains($needle)) 'omit-lock-expiry-recheck target exists'
  $source = $source.Replace($needle, '')
}
if ($Mutant -ceq 'restore-per-candidate-snapshot') {
  foreach ($needle in @(
      '$useProcessSnapshot = -not $PSBoundParameters.ContainsKey(''ProcessStateResolver'')',
      '$useGitSnapshot = -not $PSBoundParameters.ContainsKey(''GitIdentityResolver'')'
    )) {
    Assert-True ($ownershipSource.Contains($needle)) "restore-per-candidate-snapshot target exists: $needle"
  }
  $ownershipSource = $ownershipSource.Replace('$useProcessSnapshot = -not $PSBoundParameters.ContainsKey(''ProcessStateResolver'')', '$useProcessSnapshot = $false')
  $ownershipSource = $ownershipSource.Replace('$useGitSnapshot = -not $PSBoundParameters.ContainsKey(''GitIdentityResolver'')', '$useGitSnapshot = $false')
}
if ($Mutant -ceq 'restore-process-snapshot-fallback') {
  $needle = "        `$processState = 'failed'"
  Assert-True ($ownershipSource.Contains($needle)) 'restore-process-snapshot-fallback target exists'
  $ownershipSource = $ownershipSource.Replace($needle, "        `$processState = & `$ProcessStateResolver `$ownerProcessId `$startIdentity")
}
if ($Mutant -ceq 'restore-git-snapshot-fallback') {
  $needle = "        `$gitIdentity = [pscustomobject]@{ status = 'failed' }"
  Assert-True ($ownershipSource.Contains($needle)) 'restore-git-snapshot-fallback target exists'
  $ownershipSource = $ownershipSource.Replace($needle, "        `$gitIdentity = & `$GitIdentityResolver `$canonicalWorktree")
}
if ($Mutant -ceq 'restore-detached-default') {
  $needle = '        $candidate.branchCount + $candidate.detachedCount -eq 1 -and'
  Assert-True ($ownershipSource.Contains($needle)) 'restore-detached-default target exists'
  $ownershipSource = $ownershipSource.Replace($needle, '        $true -and')
}
if ($Mutant -ceq 'omit-absent-pid-dead') {
  $needle = '        $snapshot[$processId] = [pscustomobject]@{ state = "dead"; startIdentity = $null }'
  Assert-True ($ownershipSource.Contains($needle)) 'omit-absent-pid-dead target exists'
  $ownershipSource = $ownershipSource.Replace($needle, '        continue')
}
. ([scriptblock]::Create($ownershipSource))
$nativeGitSnapshot = ${function:Get-DispatchGitIdentitySnapshot}
# The built-in process snapshot (real Get-Process, before the stub below) records an absent
# requested PID as dead, so an exited owner stays advisory rather than a blocking probe failure.
$absentPid = [int]::MaxValue
$nativeProcessSnapshot = Get-DispatchProcessIdentitySnapshot ([int[]]@($PID, $absentPid, 0))
$selfStart = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o')
Assert-True ($nativeProcessSnapshot.ContainsKey($absentPid) -and [string]$nativeProcessSnapshot[$absentPid].state -ceq 'dead') 'built-in snapshot records an absent requested PID as dead'
Assert-True ((Get-DispatchProcessSnapshotState $nativeProcessSnapshot $absentPid $selfStart) -ceq 'dead') 'absent PID reduces to dead'
Assert-True ((Get-DispatchProcessSnapshotState $nativeProcessSnapshot $PID $selfStart) -ceq 'live') 'present PID with matching start reduces to live'
Assert-True ([string]$nativeProcessSnapshot[0].state -ceq 'ambiguous') 'non-positive PID stays ambiguous'
Write-Output 'PASS built-in process snapshot: absent PID dead, present PID live, non-positive ambiguous'
# Instrument only clock construction in extracted production functions.
$source = $source.Replace('[Diagnostics.Stopwatch]::StartNew()', '(New-CensusClock)')
$tokens = $null; $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseInput($source, [ref]$tokens, [ref]$errors)
Assert-True ($errors.Count -eq 0) 'guard source parses'
foreach ($definition in $ast.FindAll({ param($n)
    $n -is [Management.Automation.Language.FunctionDefinitionAst]
  }, $false)) {
  . ([scriptblock]::Create($definition.Extent.Text))
}
$census = ${function:Get-LiveDispatchOwnership}
$instant = [datetime]::SpecifyKind([datetime]'2026-01-01', [DateTimeKind]::Utc)
function Get-Process([int]$Id) { [pscustomobject]@{ StartTime = $instant } }
$script:perCandidateProcessCalls = 0
$script:perCandidateGitCalls = 0
function Get-DispatchProcessIdentityState([int]$ProcessId, [string]$StartIdentity) {
  $script:perCandidateProcessCalls++
  return 'live'
}
function Get-HeavyCallerAncestry {
  if ($fixture.Mode -ceq 'churn-late' -and $fixture.Calls -eq 1) { & $fixture.Hook }
  if ($fixture.Mode -ceq 'churn-persistent') { & $fixture.Hook }
  if ($fixture.Mode -ceq 'churn-selected') { & $fixture.Hook }
  return @{ 9011 = $instant.Ticks }
}
function Get-DispatchGitIdentity([string]$Worktree) {
  $script:perCandidateGitCalls++
  if ($fixture.Mode -ceq 'git-failed') { return [pscustomobject]@{ status = 'failed' } }
  return [pscustomobject]@{ status = 'ok'; worktree = $Worktree; branch = 'synthetic/census'; head = ('a' * 40) }
}
function Get-DispatchGitIdentitySnapshot {
  param([string[]]$Worktrees, [string]$ContainerRoot)
  $snapshot = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($worktree in @($Worktrees)) {
    $fixture.GitCalls++
    $fixture.Now += $fixture.Cost
    $snapshot[(Get-DispatchCanonicalRoot $worktree)] = Get-DispatchGitIdentity $worktree
  }
  return $snapshot
}
function Write-AdmissionPending([int]$BudgetMs) { $fixture.Pending.Add($BudgetMs) }
function Get-LiveDispatchOwnership {
  param($RuntimeRoot, $TempRoot, $ContainerRoot, [int]$DeadlineMs, [scriptblock]$GitIdentitySnapshotResolver,
    [switch]$IncludeAttachedProduct)
  $fixture.Calls++
  Assert-True ($fixture.Pending.Count -eq $fixture.Calls -and $fixture.Pending[-1] -le 210000 -and
    $DeadlineMs -le $fixture.Pending[-1]) 'each census is bounded by its own observation heartbeat'
  $fixture.CensusDeadline = $DeadlineMs
  $callerSnapshotResolver = $GitIdentitySnapshotResolver
  $parameters = @{
    RuntimeRoot = $RuntimeRoot; TempRoot = $TempRoot; ContainerRoot = $ContainerRoot; DeadlineMs = $DeadlineMs
    MaxRecords = $fixture.MaxRecords; IncludeAttachedProduct = $IncludeAttachedProduct
    ProcessStateSnapshotResolver = { param($ProcessIds)
      $map = [Collections.Generic.Dictionary[int, object]]::new()
      foreach ($processId in @($ProcessIds)) {
        $map[[int]$processId] = [pscustomobject]@{ state = 'live'; startIdentity = $instant.ToString('o') }
      }
      return $map
    }
    GitIdentitySnapshotResolver = {
      param($Worktrees, $SnapshotContainerRoot)
      & $callerSnapshotResolver $Worktrees $SnapshotContainerRoot
    }
  }
  if ($fixture.Mode -ceq 'process-unknown') {
    $parameters.Remove('ProcessStateSnapshotResolver')
    $parameters.ProcessStateResolver = { param($ProcessId, $StartIdentity) return 'failed' }
  }
  $parameters.ClockResolver = { New-CensusClock }
  if ($fixture.Mode -ceq 'deadline-persistent' -or
      ($fixture.Mode -ceq 'deadline-once' -and $fixture.Calls -eq 1)) { $parameters.DeadlineMs = 0 }
  if ($fixture.Mode -ceq 'churn-overlap' -and $fixture.Calls -eq 2) { & $fixture.Hook }
  $fixture.Last = & $census @parameters
  if ($fixture.Mode -ceq 'churn-early' -and $fixture.Calls -eq 1) { & $fixture.Hook }
  if ($fixture.Mode -ceq 'churn-overlap' -and $fixture.Calls -eq 1) { [IO.File]::Delete($foreignPath) }
  if ($fixture.Mode -ceq 'equal-count-replace' -and $fixture.Calls -eq 1) { & $fixture.Hook }
  if ($fixture.Mode -ceq 'cap-tail') {
    # Remove only the excluded tail after the real cap refuses. Counts now match
    # the next enumeration, isolating completeness from the count-mismatch guard.
    [IO.File]::Delete($tailPath)
  }
  return $fixture.Last
}
function Reset-Fixture([string]$Mode = 'healthy', [int]$Cost = 0, [long]$AdmissionElapsed = 0) {
  foreach ($entry in $recordBytes.GetEnumerator()) { [IO.File]::WriteAllText($entry.Key, $entry.Value) }
  [IO.File]::WriteAllText($caller.transcriptPath, '{"type":"item.completed"}' + [Environment]::NewLine)
  foreach ($path in @($replacementPath, $tailPath)) {
    if ($path -and [IO.File]::Exists($path)) { [IO.File]::Delete($path) }
  }
  $fixture.Now = 0L; $fixture.Cost = $Cost; $fixture.Mode = $Mode
  $fixture.Calls = 0; $fixture.GitCalls = 0; $fixture.Last = $null; $fixture.MaxRecords = 64
  $fixture.Pending.Clear(); $fixture.CensusDeadline = 0; $fixture.Hook = $null
  $script:heavyAdmissionBudget = @{ watch = (New-CensusClock); deadline = 210000; observations = 0; fences = 1 }
  $fixture.Now = $AdmissionElapsed
}
function Assert-Refusal([string]$Reason, [string]$Case, [switch]$Observation) {
  if ($Observation) {
    # Discriminate each census health guard within one observation. Aggregate
    # retry/ceiling policy is exercised separately by budget-composition.
    $evaluation = @{ watch = (New-CensusClock); deadline = 90000 }
    $dispatchCheckedBudgets = @($evaluation, $script:heavyAdmissionBudget)
    $binding = Get-HeavyCallerObservation $evaluation $evaluation.deadline
  } else {
    $binding = Get-HeavyCallerBinding
  }
  Assert-True ($binding.Reason -ceq $Reason) "$Case reason=$($binding.Reason) expected=$Reason"
  return $binding
}

function Test-HeavyAttachedProductCensus {
  . (Join-Path $PSScriptRoot 'product-census-test-support.ps1')
  $topology = New-CensusFixture (Join-Path $root 'attached-product')
  $container = $topology.container
  [void](Invoke-CensusFixtureGit $topology.main @('remote','add','origin','https://github.com/chase-sets/chase-sets.git'))
  $attachedPath = Join-Path $topology.parent 'attached-seat'
  [void](Invoke-CensusFixtureGit $topology.main @('worktree','add','-q','-b','synthetic/attached',$attachedPath,'HEAD'))
  $selected = New-CensusFixtureOwner $topology $topology.product
  $peer = New-CensusFixtureOwner $topology $attachedPath
  $selected.record.childPid = 9011
  $peer.record.childPid = 9012
  foreach ($owner in @($selected, $peer)) {
    $owner.record.launcherStartIdentity = $instant.AddSeconds(-2).ToString('o')
    $owner.record.childStartIdentity = $instant.ToString('o')
    $owner.record.recordedAt = $instant.AddSeconds(-1).ToString('o')
    Write-DispatchOwnershipRecord $owner.path $owner.record
  }
  $acquiredGitIdentity = [pscustomobject]@{
    Worktree = $selected.record.worktree; Branch = $selected.record.branch; Head = $selected.record.head
  }
  $routeRow = $routing | ConvertTo-Json -Compress | ConvertFrom-Json -AsHashtable -DateKind String
  $routeRow.label = $selected.record.label; $routeRow.lane = $selected.record.lane
  $routeRow.transcript = Split-Path -Leaf $selected.record.transcriptPath
  $routeRow.worktree = $selected.record.worktree; $routeRow.branch = $selected.record.branch; $routeRow.head = $selected.record.head
  [IO.File]::WriteAllText((Join-Path $topology.runtime 'dispatch-log.jsonl'), ($routeRow | ConvertTo-Json -Compress) + "`n")
  $bytes = [IO.File]::ReadAllText($selected.path)
  $peerBytes = [IO.File]::ReadAllText($peer.path)
  function Get-DispatchGitIdentitySnapshot([string[]]$Worktrees, [string]$ContainerRoot) {
    & $nativeGitSnapshot $Worktrees $ContainerRoot
  }
  $watch = [Diagnostics.Stopwatch]::StartNew()
  $binding = Get-HeavyCallerBinding
  $watch.Stop()
  Assert-True (-not $binding.Reason) "verified attached peer allows heavy caller: $($binding.Reason); $(Get-DispatchBlockingDiagnostics $fixture.Last)"
  $eligible = Assert-HeavyCallerEligibility $binding
  Assert-True ($eligible.Path -ceq $selected.path -and $eligible.Raw -ceq $bytes -and $eligible.Row -eq 7) 'verified peer never displaces exact selected owner'
  Assert-True ($fixture.Last.health.counts.examined -eq 2 -and $fixture.Last.activeLanes.Count -eq 2 -and
    @($fixture.Last.activeLanes | Where-Object launchId -CEQ $peer.record.launchId).Count -eq 1) 'same census record set includes the live linked peer'
  Assert-True ($fixture.Pending[-1] -eq 90000) 'product heartbeat reports the remaining evaluation budget'
  Assert-True ($fixture.CensusDeadline -eq (Get-DispatchFleetCensusDeadlineMs)) 'only the product census uses the shared fleet cap'
  $evaluation = @{ watch = (New-CensusClock); deadline = 90000 }
  $dispatchCheckedBudgets = @($evaluation, $script:heavyAdmissionBudget)
  $bounded = Get-HeavyCallerObservation $evaluation 24000
  Assert-True (-not $bounded.Reason -and $fixture.Pending[-1] -eq 24000 -and $fixture.CensusDeadline -eq 24000) 'product heartbeat and census both respect the shorter remaining admission budget'
  Write-Output "PASS heavy attached census: exact owner and linked peer, measured first observation $($watch.ElapsedMilliseconds) ms"

  [void](Invoke-CensusFixtureGit $topology.main @('remote','set-url','origin','https://example.invalid/foreign.git'))
  $null = Assert-Refusal 'dispatch census unknown or incomplete' 'linked peer with unverified product origin'
  Assert-True ((Get-DispatchBlockingDiagnostics $fixture.Last) -cmatch '^worktree-outside-container:attached-seat') 'unverified linked peer stays blocking'
  Assert-True ([IO.File]::ReadAllText($selected.path) -ceq $bytes -and [IO.File]::ReadAllText($peer.path) -ceq $peerBytes) 'admitted and refused reads preserve both owner records'
  Write-Output 'PASS heavy attached census: unverified product origin refuses'

  [void](Invoke-CensusFixtureGit $topology.main @('remote','set-url','origin','https://github.com/chase-sets/chase-sets.git'))
  [IO.File]::Delete($peer.path)
  $foreign = New-CensusFixtureOwner $topology
  $foreign.record.childPid = 9012; $foreign.record.childStartIdentity = $instant.ToString('o')
  Write-DispatchOwnershipRecord $foreign.path $foreign.record
  $null = Assert-Refusal 'dispatch census unknown or incomplete' 'foreign platform peer'
  Assert-True ((Get-DispatchBlockingDiagnostics $fixture.Last) -ceq 'worktree-outside-container:platform-seat') 'heavy observation never projects a Platform owner out'
  Write-Output 'PASS heavy attached census: foreign Platform seat refuses'
}

$temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/')
$root = Join-Path $temp ('heavy-census-test-' + [guid]::NewGuid().ToString('N'))
$container = Join-Path $root 'container'
$runtime = Join-Path $container '.orchestrator'
$recordBytes = @{}
$isAttachedAdmission = $true
$GuardedPid = 9011
$GuardedProcessStartUtc = $instant.ToString('o')
try {
  [IO.Directory]::CreateDirectory($runtime) | Out-Null
  foreach ($number in 1..11) {
    $launch = '00000000-0000-0000-0000-{0:d12}' -f $number
    $lane = 'synthetic-{0:d2}' -f $number
    $worktree = Join-Path $container $lane
    [IO.Directory]::CreateDirectory($worktree) | Out-Null
    $record = [pscustomobject][ordered]@{
      schemaVersion = 4; launchId = $launch; laneRole = 'implementation'
      promptPath = (Join-Path $runtime "dispatch-heavy-verifier-$launch.prompt.txt"); reviewIsolationRoot = $null
      launcherPid = 8000; launcherStartIdentity = $instant.AddSeconds(-2).ToString('o')
      recordedAt = $instant.AddSeconds(-1).ToString('o'); state = 'started'
      childPid = 9000 + $number; childStartIdentity = $instant.ToString('o')
      worktree = $worktree; lane = $lane; identityMode = 'branch'; branch = 'synthetic/census'; head = ('a' * 40)
      label = $lane; transcriptPath = (Join-Path $runtime "$lane.jsonl")
    }
    $path = Join-Path $runtime "dispatch-launch-$launch.json"
    Write-DispatchOwnershipRecord $path $record -CreateNew
    $recordBytes[$path] = [IO.File]::ReadAllText($path)
    [IO.File]::WriteAllText($record.transcriptPath, "{`"type`":`"item.completed`"}`n")
  }
  $caller = $record
  $callerPath = $path
  $acquiredGitIdentity = [pscustomobject]@{ Worktree = $caller.worktree; Branch = $caller.branch; Head = $caller.head }
  $routing = [ordered]@{
    ts = $instant.AddMilliseconds(-1).ToString('o'); kind = 'dispatch'; dispatchRoutingSchema = 'watchdog-dispatch-routing/v1'
    attemptId = 'synthetic-census'; label = $caller.label; lane = $caller.lane; laneRole = 'implementation'
    transcript = "$($caller.label).jsonl"; harness = 'codex'; model = 'gpt-6-astra'; effort = 'high'; row = '7'; placement = 'override-Todd'
    worktree = $caller.worktree; branch = $caller.branch; head = $caller.head
  }
  [IO.File]::WriteAllText((Join-Path $runtime 'dispatch-log.jsonl'), ($routing | ConvertTo-Json -Compress) + "`n")


  $foreignPath = @($recordBytes.Keys | Sort-Object)[0]
  $replacementPath = Join-Path $runtime 'dispatch-launch-00000000-0000-0000-0000-000000000099.json'
  $replacement = $recordBytes[$foreignPath] | ConvertFrom-Json -DateKind String
  $replacement.launchId = '00000000-0000-0000-0000-000000000099'
  $replacement.promptPath = Join-Path $runtime "dispatch-heavy-verifier-$($replacement.launchId).prompt.txt"
  $replacementRaw = $replacement | ConvertTo-Json -Compress
  $tailPath = Join-Path $runtime 'dispatch-launch-00000000-0000-0000-0000-000000000100.json'


  # Cost control comes before the admission-path assertions. Restoring either
  # removed batch fallback must fail here on its per-candidate call count, not
  # on an incidental identity assertion later in this test.
  $costRuntime = Join-Path $root 'cost-runtime'
  [IO.Directory]::CreateDirectory($costRuntime) | Out-Null
  foreach ($number in 1..25) {
    $launch = '20000000-0000-0000-0000-{0:d12}' -f $number
    $lane = 'cost-{0:d2}' -f $number
    $worktree = Join-Path $container $lane
    [IO.Directory]::CreateDirectory($worktree) | Out-Null
    $costRecord = $recordBytes[$foreignPath] | ConvertFrom-Json -DateKind String
    $costRecord.launchId = $launch; $costRecord.promptPath = Join-Path $costRuntime "dispatch-heavy-verifier-$launch.prompt.txt"
    $costRecord.childPid = 10000 + $number; $costRecord.worktree = $worktree; $costRecord.lane = $lane; $costRecord.label = $lane
    $costRecord.transcriptPath = Join-Path $costRuntime "$lane.jsonl"
    [IO.File]::WriteAllText((Join-Path $costRuntime "dispatch-launch-$launch.json"), ($costRecord | ConvertTo-Json -Compress))
    [IO.File]::WriteAllText($costRecord.transcriptPath, "{`"type`":`"item.completed`"}`n")
  }
  $costProcessCalls = [pscustomobject]@{ count = 0 }; $costGitCalls = [pscustomobject]@{ count = 0 }; $script:perCandidateProcessCalls = 0; $script:perCandidateGitCalls = 0
  $costProcessSnapshot = {
    param($ProcessIds)
    $costProcessCalls.count++
    $map = [Collections.Generic.Dictionary[int, object]]::new()
    foreach ($processId in @($ProcessIds)) { $map[[int]$processId] = [pscustomobject]@{ state = 'live'; startIdentity = $instant.ToString('o') } }
    return $map
  }.GetNewClosure()
  $costGitSnapshot = {
    param($Worktrees, $ContainerRoot)
    $costGitCalls.count++
    $map = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($worktree in @($Worktrees)) {
      $canonical = Get-DispatchCanonicalRoot $worktree
      $map[$canonical] = [pscustomobject]@{ status = 'ok'; worktree = $canonical; branch = 'synthetic/census'; head = ('a' * 40) }
    }
    return $map
  }.GetNewClosure()
  $costWatch = [Diagnostics.Stopwatch]::StartNew()
  $costResult = & $census $costRuntime $temp $container 64 120000 `
    -ProcessStateSnapshotResolver $costProcessSnapshot -GitIdentitySnapshotResolver $costGitSnapshot `
    -ClockResolver { New-CensusClock }
  $costWatch.Stop()
  Assert-True ($costResult.health.status -ceq 'ok' -and $costResult.health.counts.candidates -eq 25 -and
    $costResult.health.counts.examined -eq 25 -and $costResult.health.counts.active -eq 25 -and
    $costProcessCalls.count -eq 1 -and $costGitCalls.count -eq 1 -and
    $script:perCandidateProcessCalls -eq 0 -and $script:perCandidateGitCalls -eq 0) `
    "25-candidate batch cost is O(1): processSnapshots=$costProcessCalls gitSnapshots=$costGitCalls processCalls=$($script:perCandidateProcessCalls) gitCalls=$($script:perCandidateGitCalls)"
  Write-Output "CONTROL batched-census-25-cost candidates=25 processSnapshots=$($costProcessCalls.count) gitSnapshots=$($costGitCalls.count) processCalls=$($script:perCandidateProcessCalls) gitCalls=$($script:perCandidateGitCalls) wallMs=$($costWatch.ElapsedMilliseconds)"

  function New-GoodProcessSnapshot {
    param($ProcessIds)
    $map = [Collections.Generic.Dictionary[int, object]]::new()
    foreach ($processId in @($ProcessIds)) { $map[[int]$processId] = [pscustomobject]@{ state = 'live'; startIdentity = $instant.ToString('o') } }
    return $map
  }
  function New-GoodGitSnapshot {
    param($Worktrees)
    $map = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($worktree in @($Worktrees)) {
      $canonical = Get-DispatchCanonicalRoot $worktree
      $map[$canonical] = [pscustomobject]@{ status = 'ok'; worktree = $canonical; branch = 'synthetic/census'; head = ('a' * 40) }
    }
    return $map
  }
  foreach ($failureKind in @('process-throw', 'process-null', 'process-missing', 'git-throw', 'git-null', 'git-missing')) {
    $script:perCandidateProcessCalls = 0; $script:perCandidateGitCalls = 0
    $processResolver = ${function:New-GoodProcessSnapshot}
    $gitResolver = ${function:New-GoodGitSnapshot}
    if ($failureKind -ceq 'process-throw') { $processResolver = { throw 'synthetic process snapshot failure' } }
    if ($failureKind -ceq 'process-null') { $processResolver = { return $null } }
    if ($failureKind -ceq 'process-missing') {
      $processResolver = { param($ProcessIds); $map = New-GoodProcessSnapshot $ProcessIds; $map.Remove([int]$ProcessIds[0]); return $map }.GetNewClosure()
    }
    if ($failureKind -ceq 'git-throw') { $gitResolver = { throw 'synthetic git snapshot failure' } }
    if ($failureKind -ceq 'git-null') { $gitResolver = { return $null } }
    if ($failureKind -ceq 'git-missing') {
      $gitResolver = { param($Worktrees, $ContainerRoot); $map = New-GoodGitSnapshot $Worktrees; $map.Remove((Get-DispatchCanonicalRoot $Worktrees[0])); return $map }.GetNewClosure()
    }
    $failureResult = & $census $runtime $temp $container 64 120000 `
      -ProcessStateSnapshotResolver $processResolver -GitIdentitySnapshotResolver $gitResolver `
      -ClockResolver { New-CensusClock }
    Assert-True ($failureResult.health.status -cne 'ok' -and
      $script:perCandidateProcessCalls -eq 0 -and $script:perCandidateGitCalls -eq 0) `
      "batch snapshot failure is incomplete and has no fallback: $failureKind"
    Write-Output "CONTROL batch-snapshot-failure case=$failureKind status=$($failureResult.health.status) processCalls=$($script:perCandidateProcessCalls) gitCalls=$($script:perCandidateGitCalls)"
  }

  $appearsRuntime = Join-Path $root 'appears-runtime'
  [IO.Directory]::CreateDirectory($appearsRuntime) | Out-Null
  $appearsPath = Join-Path $container 'appears-01'
  if ([IO.Directory]::Exists($appearsPath)) { [IO.Directory]::Delete($appearsPath, $true) }
  $appearsRecord = $recordBytes[$foreignPath] | ConvertFrom-Json -DateKind String
  $appearsRecord.worktree = $appearsPath; $appearsRecord.lane = 'appears-01'; $appearsRecord.label = 'appears-01'
  $appearsRecord.promptPath = Join-Path $appearsRuntime 'dispatch-heavy-verifier-appears.prompt.txt'; $appearsRecord.transcriptPath = Join-Path $appearsRuntime 'appears-01.jsonl'
  [IO.File]::WriteAllText((Join-Path $appearsRuntime 'dispatch-launch-appears.json'), ($appearsRecord | ConvertTo-Json -Compress))
  [IO.File]::WriteAllText($appearsRecord.transcriptPath, "{`"type`":`"item.completed`"}`n")
  $script:perCandidateGitCalls = 0
  $appearsGitSnapshot = {
    param($Worktrees, $ContainerRoot)
    [IO.Directory]::CreateDirectory($appearsPath) | Out-Null
    return [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
  }.GetNewClosure()
  $appearsResult = & $census $appearsRuntime $temp $container 64 120000 `
    -ProcessStateSnapshotResolver ${function:New-GoodProcessSnapshot} -GitIdentitySnapshotResolver $appearsGitSnapshot `
    -ClockResolver { New-CensusClock }
  Assert-True ($appearsResult.health.status -cne 'ok' -and $script:perCandidateGitCalls -eq 0) 'worktree appearing after snapshot remains failed without fresh Git'
  Write-Output "CONTROL worktree-appears-after-snapshot status=$($appearsResult.health.status) gitCalls=$($script:perCandidateGitCalls)"

  # Exercise the porcelain parser independently of live Git. Every malformed
  # block is a failed snapshot, while detached/prunable/locked markers retain
  # the same identity contract as an attached branch.
  $porcelainRoot = Join-Path $root 'porcelain-container'
  [IO.Directory]::CreateDirectory($porcelainRoot) | Out-Null
  $porcelainPath = Join-Path $porcelainRoot 'porcelain-01'
  [IO.Directory]::CreateDirectory($porcelainPath) | Out-Null
  $script:porcelainLines = @()
  $script:porcelainCalls = 0
  function git { $script:porcelainCalls++; $global:LASTEXITCODE = 0; return $script:porcelainLines }
  function Invoke-PorcelainSnapshotCase([string]$Case, [string[]]$Lines) {
    $script:porcelainLines = $Lines
    $snapshot = & $nativeGitSnapshot @($porcelainPath) $porcelainRoot
    $key = Get-DispatchCanonicalRoot $porcelainPath
    Assert-True ($script:porcelainCalls -gt 0 -and $snapshot.ContainsKey($key) -and [string]$snapshot[$key].status -ceq 'failed') "malformed porcelain fails closed: $Case calls=$script:porcelainCalls keys=$(@($snapshot.Keys) -join ',') status=$(if ($snapshot.ContainsKey($key)) { $snapshot[$key].status } else { 'missing' })"
    Write-Output "CONTROL porcelain-malformed case=$Case status=$($snapshot[$key].status)"
  }
  $head = 'a' * 40
  Invoke-PorcelainSnapshotCase 'truncated' @("worktree $porcelainPath", "HEAD $head")
  Invoke-PorcelainSnapshotCase 'duplicate-marker' @("worktree $porcelainPath", "HEAD $head", "HEAD $head", 'detached')
  Invoke-PorcelainSnapshotCase 'no-branch-or-detached' @("worktree $porcelainPath", "HEAD $head")
  $detachedPath = Join-Path $porcelainRoot 'detached'
  $prunablePath = Join-Path $porcelainRoot 'prunable'
  $lockedPath = Join-Path $porcelainRoot 'locked'
  foreach ($path in @($detachedPath, $prunablePath, $lockedPath)) { [IO.Directory]::CreateDirectory($path) | Out-Null }
  $missingPath = Join-Path $porcelainRoot 'missing'
  if ([IO.Directory]::Exists($missingPath)) { [IO.Directory]::Delete($missingPath, $true) }
  $script:porcelainLines = @(
    "worktree $detachedPath", "HEAD $head", 'detached', '',
    "worktree $prunablePath", "HEAD $head", 'detached', 'prunable stale', '',
    "worktree $lockedPath", "HEAD $head", 'branch refs/heads/synthetic/census', 'locked operator', ''
  )
  $equivalence = & $nativeGitSnapshot @($detachedPath, $missingPath, $prunablePath, $lockedPath) $porcelainRoot
  $detachedKey = Get-DispatchCanonicalRoot $detachedPath; $missingKey = Get-DispatchCanonicalRoot $missingPath
  $prunableKey = Get-DispatchCanonicalRoot $prunablePath; $lockedKey = Get-DispatchCanonicalRoot $lockedPath
  Assert-True ([string]$equivalence[$detachedKey].status -ceq 'ok' -and
    [string]$equivalence[$prunableKey].status -ceq 'ok' -and
    [string]$equivalence[$lockedKey].status -ceq 'ok' -and
    [string]$equivalence[$missingKey].status -ceq 'failed') 'detached/missing/prunable/locked equivalence is fail closed'
  Write-Output "CONTROL porcelain-equivalence detached=$($equivalence[$detachedKey].status) missing=$($equivalence[$missingKey].status) prunable=$($equivalence[$prunableKey].status) locked=$($equivalence[$lockedKey].status)"
  Remove-Item Function:\git -ErrorAction SilentlyContinue

  $failures = [Collections.Generic.List[string]]::new()
  $referenceBinding = $null
  foreach ($cost in @(0, 1000, 4000, 7000)) {
    Reset-Fixture 'healthy' $cost
    $binding = Get-HeavyCallerBinding
    $counts = $fixture.Last.health.counts
    $reason = $binding.Reason
    Write-Output "slow-probe-verdict-equivalence cost=$cost candidates=$($counts.candidates) examined=$($counts.examined) truncated=$($counts.truncated) gitCalls=$($fixture.GitCalls) observations=$($fixture.Calls) reason=$reason"
    if ($reason) { $failures.Add("cost=$cost reason=$reason"); continue }
    if (-not $referenceBinding) { $referenceBinding = $binding }
    Assert-True ($binding.Path -ceq $referenceBinding.Path -and $binding.Raw -ceq $referenceBinding.Raw -and
      $binding.RoutingRaw -ceq $referenceBinding.RoutingRaw -and $binding.Row -eq 7) 'slow-probe-verdict-equivalence exact path/bytes/routing'
    Assert-True ($counts.candidates -eq 11 -and $counts.examined -eq 11 -and $counts.active -eq 11 -and $counts.truncated -eq 0 -and
      $fixture.GitCalls -eq 11 -and $fixture.Calls -eq 1) 'slow-probe-verdict-equivalence complete fresh probes without retry'
  }
  Assert-True ($failures.Count -eq 0) "slow-probe-verdict-equivalence: $($failures -join '; ')"
  Write-Output 'PASS slow-probe-verdict-equivalence costs=0,1000,4000,7000'

  Reset-Fixture 'healthy' 4000 180000
  $null = Assert-Refusal 'dispatch census evaluation exhausted' 'slow-probe-ceiling'
  Assert-True ($fixture.Last.health.counts.truncated -gt 0 -and $fixture.Calls -eq 1) 'slow-probe-ceiling ends mid-census without re-observation'
  Assert-True (-not [IO.Directory]::Exists((Join-Path $runtime 'verify-lock.d')) -and
    -not [IO.Directory]::Exists((Join-Path $runtime 'controller-verify-lock.d'))) 'slow-probe-ceiling no reservation'
  Write-Output 'PASS slow-probe-ceiling reason=dispatch census evaluation exhausted; no reservation/body'

  foreach ($elapsed in @(0, 140000, 180000, 209999)) {
    Reset-Fixture 'healthy' 0 $elapsed
    $binding = Get-HeavyCallerBinding
    $remaining = [Math]::Min(90000, 210000 - $elapsed)
    Assert-True (-not $binding.Reason -and $fixture.Pending.Count -eq 1 -and
      $fixture.Pending[0] -eq $remaining -and $fixture.Pending[0] -le 210000) "pending-budget-is-ceiling elapsed=$elapsed pending=$($fixture.Pending -join ',')"
    Assert-True ($fixture.CensusDeadline -eq $remaining) "unprojected census uses full remaining budget elapsed=$elapsed"
    Write-Output "PASS pending-budget-is-ceiling elapsed=$elapsed budgetMs=$($fixture.Pending[0])"
  }

  foreach ($cost in @(0, 4000)) {
    foreach ($mode in @('invalid', 'process-unknown', 'git-failed', 'legacy', 'cap-tail', 'transcript-unknown', 'duplicate')) {
      Reset-Fixture $mode $cost
      if ($mode -ceq 'invalid') { [IO.File]::WriteAllText($foreignPath, '{}') }
      if ($mode -ceq 'legacy') {
        $legacy = $recordBytes[$foreignPath] | ConvertFrom-Json -DateKind String
        $legacy.schemaVersion = 3
        $legacy.PSObject.Properties.Remove('label'); $legacy.PSObject.Properties.Remove('transcriptPath')
        [IO.File]::WriteAllText($foreignPath, ($legacy | ConvertTo-Json -Compress))
      }
      if ($mode -ceq 'cap-tail') {
        [IO.File]::WriteAllText($tailPath, $replacementRaw.Replace($replacement.launchId, '00000000-0000-0000-0000-000000000100'))
        $fixture.MaxRecords = 11
      }
      if ($mode -ceq 'transcript-unknown') { [IO.File]::WriteAllText($caller.transcriptPath, 'not-json' + [Environment]::NewLine) }
      if ($mode -ceq 'duplicate') {
        $duplicate = $recordBytes[$foreignPath] | ConvertFrom-Json -DateKind String
        $duplicate.worktree = $caller.worktree; $duplicate.lane = $caller.lane
        [IO.File]::WriteAllText($foreignPath, ($duplicate | ConvertTo-Json -Compress))
      }
      $null = Assert-Refusal 'dispatch census unknown or incomplete' "slow-probe-adverse-matrix $mode cost=$cost" -Observation
      Write-Output "PASS slow-probe-adverse-matrix $mode cost=$cost"
    }
  }

  foreach ($mode in @('churn-early', 'churn-late', 'equal-count-replace')) {
    Reset-Fixture $mode
    $fixture.Hook = {
      [IO.File]::Delete($foreignPath)
      if ($fixture.Mode -ceq 'equal-count-replace') { [IO.File]::WriteAllText($replacementPath, $replacementRaw) }
    }
    $binding = Get-HeavyCallerBinding
    Assert-True (-not $binding.Reason -and $binding.Path -ceq $callerPath -and $fixture.Calls -eq 2) "$mode fresh complete retry: $($binding.Reason)"
    Write-Output "PASS $mode observations=$($fixture.Calls)"
  }
  Reset-Fixture 'churn-overlap'
  $fixture.Hook = {
    $overlap = $recordBytes[$foreignPath] | ConvertFrom-Json -DateKind String
    $overlap.worktree = $caller.worktree; $overlap.lane = $caller.lane
    [IO.File]::WriteAllText($foreignPath, ($overlap | ConvertTo-Json -Compress))
  }
  $null = Assert-Refusal 'dispatch census unknown or incomplete' 'churn-overlap'
  Assert-True ($fixture.Calls -eq 2) 'fresh re-observation refuses an overlapping writer'
  Write-Output 'PASS churn-overlap observations=2; no admission'

  Reset-Fixture 'churn-persistent'
  $fixture.Hook = {
    $row = [IO.File]::ReadAllText($foreignPath) | ConvertFrom-Json -DateKind String
    $row.recordedAt = $instant.AddSeconds(-1).AddMilliseconds($fixture.Calls).ToString('o')
    [IO.File]::WriteAllText($foreignPath, ($row | ConvertTo-Json -Compress))
  }
  $null = Assert-Refusal 'dispatch census changed' 'churn-persistent'
  Assert-True ($fixture.Calls -eq 3 -and $script:heavyAdmissionBudget.observations -eq 3) 'bounded three observations, no recursive reset'
  Write-Output 'PASS churn-persistent observations=3'

  Reset-Fixture 'churn-selected'
  $fixture.Hook = {
    $row = [IO.File]::ReadAllText($callerPath) | ConvertFrom-Json -DateKind String
    $row.recordedAt = $instant.AddSeconds(-1).AddMilliseconds($fixture.Calls).ToString('o')
    [IO.File]::WriteAllText($callerPath, ($row | ConvertTo-Json -Compress))
  }
  $null = Assert-Refusal 'selected dispatch bytes changed' 'churn-selected'
  Assert-True ($fixture.Calls -eq 1) 'selected drift is never retried'
  Write-Output 'PASS churn-selected'

  Reset-Fixture 'deadline-once'
  $binding = Get-HeavyCallerBinding
  Assert-True (-not $binding.Reason -and $fixture.Calls -eq 2) "deadline-once fresh complete: $($binding.Reason)"
  Reset-Fixture 'deadline-persistent'
  $null = Assert-Refusal 'dispatch census unknown or incomplete' 'deadline-persistent'
  Assert-True ($fixture.Calls -eq 3) 'persistent deadline has exactly three observations'
  Write-Output 'PASS deadline-once/deadline-persistent'

  Reset-Fixture 'native-expired' 90001
  $null = Assert-Refusal 'dispatch census evaluation exhausted' 'native-read-return-expired'
  Assert-True ($fixture.Calls -eq 1) 'expired returned observation never binds'
  Write-Output 'PASS native-read-return-expired'

  Reset-Fixture
  $script:heavyAdmissionBudget.observations = 3
  $script:heavyAdmissionBudget.fences = 1
  $fixture.Mode = 'deadline-persistent'
  $null = Assert-Refusal 'dispatch census evaluation exhausted' 'budget-composition reserved fences'
  Assert-True ($fixture.Calls -eq 1 -and $script:heavyAdmissionBudget.observations -eq 4) 'reserves one observation per remaining fence'
  $script:heavyAdmissionBudget.fences = 2
  $fixture.Mode = 'healthy'
  $binding = Get-HeavyCallerBinding
  Assert-True (-not $binding.Reason -and $script:heavyAdmissionBudget.observations -eq 5) 'second fence consumes shared counter'
  $script:heavyAdmissionBudget.fences = 3
  $binding = Get-HeavyCallerBinding
  Assert-True (-not $binding.Reason -and $script:heavyAdmissionBudget.observations -eq 6) 'third fence consumes last observation'
  $null = Assert-Refusal 'dispatch census evaluation exhausted' 'budget-composition total cap'
  Assert-True ($fixture.Calls -eq 3) 'no observation after six total'
  Reset-Fixture 'healthy' 0 210000
  $null = Assert-Refusal 'dispatch census evaluation exhausted' 'budget-composition admission expiry'
  Assert-True ($fixture.Calls -eq 0) 'expired admission does not start a census'
  Write-Output 'PASS budget-composition six total / three fences / unchanged shared clocks'

  # Execute the actual reservation/fallback and queue-mutation boundary with
  # an I/O seam. No mutex, lock directory, owner record or command body is
  # created by these controls.
  $boundaryStart = $source.IndexOf('  $queueLockCreated = $false', [StringComparison]::Ordinal)
  $boundaryEnd = $source.IndexOf('} finally {', $boundaryStart, [StringComparison]::Ordinal)
  Assert-True ($boundaryStart -ge 0 -and $boundaryEnd -gt $boundaryStart) 'actual reservation boundary exists'
  $reservationBoundary = [scriptblock]::Create($source.Substring($boundaryStart, $boundaryEnd - $boundaryStart))
  foreach ($expiredBeforeRead in @($true, $false)) {
    $effectClock = [pscustomobject]@{ ElapsedMilliseconds = $(if ($expiredBeforeRead) { 210000 } else { 0 }) }
    $script:heavyAdmissionBudget = @{ watch = $effectClock; deadline = 210000 }
    $effects = @{ attempts = 0; reclamations = 0 }
    $reason = ''
    $queueContext = $null
    try {
      & {
        function New-Item {
          [CmdletBinding()]param($ItemType, $Path)
          $effects.attempts++
          $effectClock.ElapsedMilliseconds = 210000
          throw [IO.IOException]::new('synthetic acquisition read returned expired')
        }
        function Invoke-StaleLockReclamation { $effects.reclamations++; return $false }
        function Describe-ExistingLock { throw 'synthetic fallback must not run after expiry' }
        & $reservationBoundary
      }
    } catch { $reason = $_.Exception.Message }
    Assert-True ($reason -ceq 'heavy-verifier: caller eligibility: admission deadline' -and
      $effects.attempts -eq $(if ($expiredBeforeRead) { 0 } else { 1 }) -and
      $effects.reclamations -eq 0) "admission-effects-after-expiry beforeRead=$expiredBeforeRead reason=$reason"
  }
  Write-Output 'PASS admission-effects-after-expiry: zero reservation/reclamation after checked expiry'

  # The lock acquisition itself can consume the final admission budget. The
  # real reservation boundary must release that newly acquired empty lock
  # before queue mutation or owner publication, rather than trusting the
  # pre-acquisition check.
  $lockBoundaryClock = [pscustomobject]@{ ElapsedMilliseconds = 0L }
  $script:heavyAdmissionBudget = @{ watch = $lockBoundaryClock; deadline = 210000 }
  $lockEffects = @{ attempts = 0; releases = 0; queueRemovals = 0 }
  $lockReason = ''
  try {
    & {
      $lockPath = Join-Path $root 'synthetic-lock.d'
      $ownerPath = Join-Path $lockPath 'owner.json'
      $queueContext = [pscustomobject]@{ IsHead = $true }
      function New-Item {
        [CmdletBinding()]param($ItemType, $Path)
        $lockEffects.attempts++
        $lockBoundaryClock.ElapsedMilliseconds = 210000
        return [pscustomobject]@{ FullName = $Path; PSIsContainer = $true }
      }
      function Test-SafeDirectory { return $true }
      function Test-Path { return $false }
      function Remove-Item { $lockEffects.releases++ }
      function Remove-QueueTicket { $lockEffects.queueRemovals++ }
      & $reservationBoundary
    }
  } catch { $lockReason = $_.Exception.Message }
  Assert-True ($lockReason -ceq 'heavy-verifier: caller eligibility: dispatch census evaluation exhausted' -and
    $lockEffects.attempts -eq 1 -and $lockEffects.releases -eq 1 -and
    $lockEffects.queueRemovals -eq 0) "lock-acquired-expiry reason=$lockReason attempts=$($lockEffects.attempts) releases=$($lockEffects.releases) queueRemovals=$($lockEffects.queueRemovals)"
  Write-Output 'PASS lock-acquired-expiry: released empty lock before queue mutation or owner publication'

  function Invoke-CensusComparison([string]$Case, [int]$MaxRecords = 64) {
    Reset-Fixture
    if ($Case -ceq 'truncated') { $MaxRecords = 10 }
    $firstPid = 9001
    $oldProcess = {
      param($ProcessId, $StartIdentity)
      if ([int]$ProcessId -eq $firstPid -and $Case -ceq 'exited') { return 'dead' }
      if ([int]$ProcessId -eq $firstPid -and $Case -ceq 'reused-pid') { return 'dead' }
      if ([int]$ProcessId -eq $firstPid -and $Case -ceq 'ambiguous') { return 'ambiguous' }
      return 'live'
    }.GetNewClosure()
    $oldGit = {
      param($Worktree)
      [pscustomobject]@{ status = 'ok'; worktree = $Worktree; branch = 'synthetic/census'; head = ('a' * 40) }
    }
    $old = & $census $runtime $temp $container $MaxRecords 120000 `
      -ProcessStateResolver $oldProcess -GitIdentityResolver $oldGit `
      -ClockResolver { New-CensusClock }

    $processSnapshotCalls = [pscustomobject]@{ count = 0 }
    $gitSnapshotCalls = [pscustomobject]@{ count = 0 }
    $processSnapshot = {
      param($ProcessIds)
      $processSnapshotCalls.count++
      $map = [Collections.Generic.Dictionary[int, object]]::new()
      foreach ($processId in @($ProcessIds)) {
        $state = 'live'; $start = $instant.ToString('o')
        if ([int]$processId -eq $firstPid -and $Case -ceq 'exited') { $state = 'dead'; $start = $null }
        if ([int]$processId -eq $firstPid -and $Case -ceq 'reused-pid') { $state = 'live'; $start = $instant.AddSeconds(1).ToString('o') }
        if ([int]$processId -eq $firstPid -and $Case -ceq 'ambiguous') { $state = 'ambiguous'; $start = $null }
        $map[[int]$processId] = [pscustomobject]@{ state = $state; startIdentity = $start }
      }
      return $map
    }.GetNewClosure()
    $gitSnapshot = {
      param($Worktrees, $ContainerRoot)
      $gitSnapshotCalls.count++
      $map = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
      foreach ($worktree in @($Worktrees)) {
        $canonical = Get-DispatchCanonicalRoot $worktree
        $map[$canonical] = [pscustomobject]@{ status = 'ok'; worktree = $canonical; branch = 'synthetic/census'; head = ('a' * 40) }
      }
      return $map
    }.GetNewClosure()
    $batched = & $census $runtime $temp $container $MaxRecords 120000 `
      -ProcessStateSnapshotResolver $processSnapshot -GitIdentitySnapshotResolver $gitSnapshot `
      -ClockResolver { New-CensusClock }
    Assert-True ((($old | ConvertTo-Json -Depth 20 -Compress) -ceq
        ($batched | ConvertTo-Json -Depth 20 -Compress))) "batched verdict equals per-candidate verdict: $Case"
    Assert-True ($processSnapshotCalls.count -eq 1 -and $gitSnapshotCalls.count -eq 1) "batched invocation count is constant: $Case"
    Write-Output "CONTROL batched-census-equivalence case=$Case processSnapshots=$($processSnapshotCalls.count) gitSnapshots=$($gitSnapshotCalls.count) truncated=$($batched.health.counts.truncated)"
  }
  foreach ($case in @('reused-pid', 'exited', 'ambiguous', 'truncated')) { Invoke-CensusComparison $case }
  $denseRuntime = Join-Path $root 'dense-runtime'
  [IO.Directory]::CreateDirectory($denseRuntime) | Out-Null
  $denseWorktrees = [Collections.Generic.List[string]]::new()
  foreach ($number in 1..25) {
    $launch = '10000000-0000-0000-0000-{0:d12}' -f $number
    $lane = 'dense-{0:d2}' -f $number
    $worktree = Join-Path $container $lane
    [IO.Directory]::CreateDirectory($worktree) | Out-Null
    $record = $recordBytes[$foreignPath] | ConvertFrom-Json -DateKind String
    $record.launchId = $launch
    $record.promptPath = Join-Path $denseRuntime "dispatch-heavy-verifier-$launch.prompt.txt"
    $record.childPid = 9000 + $number
    $record.childStartIdentity = $instant.ToString('o')
    $record.worktree = $worktree
    $record.lane = $lane
    $record.label = $lane
    $record.transcriptPath = Join-Path $denseRuntime "$lane.jsonl"
    [IO.File]::WriteAllText((Join-Path $denseRuntime "dispatch-launch-$launch.json"), ($record | ConvertTo-Json -Compress))
    [IO.File]::WriteAllText($record.transcriptPath, "{`"type`":`"item.completed`"}`n")
    $denseWorktrees.Add($worktree)
  }
  $denseProcessCalls = [pscustomobject]@{ count = 0 }
  $denseGitCalls = [pscustomobject]@{ count = 0 }
  $denseProcessSnapshot = {
    param($ProcessIds)
    $denseProcessCalls.count++
    $map = [Collections.Generic.Dictionary[int, object]]::new()
    foreach ($processId in @($ProcessIds)) {
      $map[[int]$processId] = [pscustomobject]@{ state = 'live'; startIdentity = $instant.ToString('o') }
    }
    return $map
  }.GetNewClosure()
  $denseGitSnapshot = {
    param($Worktrees, $ContainerRoot)
    $denseGitCalls.count++
    $map = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($worktree in @($Worktrees)) {
      $canonical = Get-DispatchCanonicalRoot $worktree
      $map[$canonical] = [pscustomobject]@{ status = 'ok'; worktree = $canonical; branch = 'synthetic/census'; head = ('a' * 40) }
    }
    return $map
  }.GetNewClosure()
  $dense = & $census $denseRuntime $temp $container 64 120000 `
    -ProcessStateSnapshotResolver $denseProcessSnapshot -GitIdentitySnapshotResolver $denseGitSnapshot `
    -ClockResolver { New-CensusClock }
  Assert-True ($dense.health.status -ceq 'ok' -and $dense.health.counts.candidates -eq 25 -and
    $dense.health.counts.examined -eq 25 -and $dense.health.counts.active -eq 25 -and
    $dense.health.counts.truncated -eq 0 -and $denseProcessCalls.count -eq 1 -and $denseGitCalls.count -eq 1) `
    "25-candidate batched census is complete with constant snapshot calls"
  Write-Output "CONTROL batched-census-25 candidates=$($dense.health.counts.candidates) examined=$($dense.health.counts.examined) truncated=$($dense.health.counts.truncated) processSnapshots=$($denseProcessCalls.count) gitSnapshots=$($denseGitCalls.count)"
  if ($Mutant -ceq 'restore-per-candidate-snapshot') { throw 'ASSERTION FAILED: restore-per-candidate-snapshot mutant was not killed' }
  Write-Output 'MUTANT restore-per-candidate-snapshot KILLED'

  Reset-Fixture
  $binding = Get-HeavyCallerBinding
  Assert-True (-not $binding.Reason -and $binding.Path -ceq $callerPath -and $fixture.GitCalls -eq 11) 'restored exact caller, complete real census'
  $again = Assert-HeavyCallerEligibility $binding
  Assert-True ($again.Raw -ceq $binding.Raw -and $again.RoutingRaw -ceq $binding.RoutingRaw -and
    $fixture.GitCalls -eq 22 -and $fixture.Calls -eq 2) 'canonical eligibility recheck reads fresh ownership and Git'
  Write-Output 'PASS restored exact caller; no heavy reservation or command body executed'
  Test-HeavyAttachedProductCensus
} finally {
  $resolved = [IO.Path]::GetFullPath($root)
  Assert-True ((Split-Path -Parent $resolved) -ceq $temp -and
    (Split-Path -Leaf $resolved) -like 'heavy-census-test-*') 'cleanup stays in this test-created temp root'
  if ([IO.Directory]::Exists($resolved)) { Remove-Item -LiteralPath $resolved -Recurse -Force }
}
