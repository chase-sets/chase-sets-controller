param([switch]$LiveReadOnly)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'routing-source-ssh.ps1')

function New-SnapshotEntry([string]$Name,[string]$Json) {
  $bytes = [Text.Encoding]::UTF8.GetBytes($Json)
  @{name=$Name;body=[Convert]::ToBase64String($bytes)
    sha256=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()}
}

$fixture = @(
  (New-SnapshotEntry 'routing-policy.json' '{"generation":3}'),
  (New-SnapshotEntry 'model-registry.json' '{"generation":4}'),
  (New-SnapshotEntry 'benchmarks/latest.json' '{"file":"bench.json"}'),
  (New-SnapshotEntry 'benchmarks/bench.json' '{"rows":[]}')
)
$read = ConvertFrom-RoutingSourceSnapshot (ConvertTo-Json -InputObject $fixture -Compress)
if ($read.policy.generation -ne 3 -or $read.registry.generation -ne 4 -or $read.latest.file -cne 'bench.json' -or
    $read.snapshot.rows -isnot [array] -or $read.snapshot.rows.Count -ne 0) { throw 'snapshot did not preserve the four documents' }
foreach ($change in @(
    @{name='missing required input';index=0;replace=(New-SnapshotEntry 'benchmarks/extra.json' '{}')},
    @{name='duplicate input';index=0;replace=$fixture[1]},
    @{name='path traversal';index=0;replace=(New-SnapshotEntry 'benchmarks/../other.json' '{}')},
    @{name='unbound benchmark';index=2;replace=(New-SnapshotEntry 'benchmarks/latest.json' '{"file":"other.json"}')},
    @{name='self-referencing pointer';index=2;replace=(New-SnapshotEntry 'benchmarks/latest.json' '{"file":"latest.json"}')},
    @{name='non-object payload';index=3;replace=(New-SnapshotEntry 'benchmarks/bench.json' '[]')},
    @{name='digest mismatch';index=3;replace=@{name='benchmarks/bench.json';body=$fixture[3].body;sha256=('0'*64)}},
    @{name='invalid base64';index=3;replace=@{name='benchmarks/bench.json';body='wrong!';sha256=$fixture[3].sha256}}
  )) {
  $mutant = $fixture.Clone()
  $mutant[$change.index] = $change.replace
  $refused = $false
  try { [void](ConvertFrom-RoutingSourceSnapshot (ConvertTo-Json -InputObject $mutant -Compress)) }
  catch { $refused = $_.Exception.Message -ceq 'ROUTING_SOURCE_SNAPSHOT_INVALID' }
  if (-not $refused) { throw "invalid snapshot was not refused: $($change.name)" }
}
Write-Output 'PASS bounded routing snapshot decoder: four inputs, eight refusals'

$envelopeBytes = [Text.Encoding]::UTF8.GetBytes('abcd')
foreach ($limit in 4,3) {
  $stream = [IO.MemoryStream]::new($envelopeBytes,$false)
  try {
    $result = $null
    try { $result = Read-RoutingSshEnvelope $stream ([Threading.CancellationToken]::None) $limit }
    catch { if ($limit -ne 3 -or $_.Exception.Message -cne 'ROUTING_SOURCE_SNAPSHOT_INVALID') { throw } }
    if ($limit -eq 4 -and $result -cne 'abcd' -or $limit -eq 3 -and $null -ne $result) {
      throw "unexpected read at byte limit $limit"
    }
  } finally { $stream.Dispose() }
}
Write-Output 'PASS routing stdout capture: exact limit accepted and overflow refused'

if ($IsWindows) {
  & {
    . (Join-Path $PSScriptRoot 'routing-data-test-support.ps1')
    $scratch = Join-Path ([IO.Path]::GetTempPath()) ('routing-source-test-' + [guid]::NewGuid().ToString('N'))
    $previousRoot = $env:CHASE_SETS_ROUTING_DATA_ROOT
    $now = [DateTimeOffset]::UtcNow
    try {
      $testData = New-RoutingDataFixture -Root $scratch -NowUtc $now -Families @(
        [pscustomobject]@{name='sol';provider='codex';current='fixture-sol';historical=@()})
      $resolver = Join-Path $scratch 'routing-data.ps1'
      [IO.File]::Copy((Join-Path $PSScriptRoot 'routing-data.ps1'),$resolver)
      [IO.File]::WriteAllText((Join-Path $scratch 'routing-source-ssh.ps1'),@'
function Read-RoutingSourceSsh {
  if ($unavailable) { throw 'ROUTING_SOURCE_SSH_UNAVAILABLE' }
  return $remoteSnapshot
}
'@)
      . $resolver -Library
      $localData = Get-RoutingData -StateRoot $scratch -LkgPath $testData.lkgPath -NowUtc $now
      if ($localData.usedLastKnownGood -or -not [IO.File]::Exists($testData.lkgPath)) { throw 'no positive local cache control' }
      $env:CHASE_SETS_ROUTING_DATA_ROOT = $null
      $remoteSnapshot = [pscustomobject]@{
        policy=$localData.policy;registry=$localData.registry
        latest=$localData.benchmark.latest;snapshot=$localData.benchmark.snapshot
      }
      $unavailable = $false
      $selection = @{Row=11;Harness='codex';Model='fixture-sol';Effort='high';ReadOnly=$true;LkgPath=$testData.lkgPath;NowUtc=$now}
      $chosen = Resolve-RoutingSelection @selection
      if ($chosen.model -cne 'fixture-sol' -or $chosen.usedLastKnownGood) { throw 'fresh source did not admit the exact route' }
      $remoteSnapshot.registry.models.'fixture-sol'.admittedEfforts = @()
      foreach ($expected in 'EFFORT_NOT_ADMITTED','REGISTRY_STALE_GENERATED_AT','ROUTING_SOURCE_SSH_UNAVAILABLE') {
        if ($expected -ceq 'REGISTRY_STALE_GENERATED_AT') { $remoteSnapshot.registry.generatedAt = $now.AddHours(-4).ToString('o') }
        if ($expected -ceq 'ROUTING_SOURCE_SSH_UNAVAILABLE') { $unavailable = $true }
        $observed = ''
        try { [void](Resolve-RoutingSelection @selection) } catch { $observed = $_.Exception.Message }
        if ($observed -cne $expected) { throw "expected $expected, got $observed" }
      }
      Write-Output 'PASS default routing: fresh grant accepted; withdrawal, staleness and source failure refuse despite positive local cache'
    } finally {
      $env:CHASE_SETS_ROUTING_DATA_ROOT = $previousRoot
      foreach ($leaf in 'routing-policy.json','model-registry.json','synthetic-lkg.json','routing-data.ps1','routing-source-ssh.ps1',
          'benchmarks/latest.json','benchmarks/synthetic-benchmark.json') {
        [IO.File]::Delete((Join-Path $scratch $leaf))
      }
      foreach ($path in (Join-Path $scratch 'benchmarks'),$scratch) {
        if ([IO.Directory]::Exists($path)) { [IO.Directory]::Delete($path) }
      }
    }
  }
}

if ($LiveReadOnly) {
  . (Join-Path $PSScriptRoot 'routing-data.ps1') -Library
  if ($env:CHASE_SETS_ROUTING_DATA_ROOT) { throw 'LiveReadOnly requires the default routing source' }
  $fromSource = Get-RoutingData -ReadOnly
  if ($fromSource.stateRoot -cne 'ssh:minipc/AgentPools/state' -or $fromSource.usedLastKnownGood -or $fromSource.lkgPath) {
    throw 'default read did not come from the mini PC'
  }
  Write-Output "PASS default read-only SSH routing: fresh generation $($fromSource.registry.generatedAt), no LKG"
}
