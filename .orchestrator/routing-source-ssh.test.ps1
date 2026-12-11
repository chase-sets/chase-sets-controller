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

$loggerTokens=$null;$loggerErrors=$null
$loggerAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'log-event.ps1'),[ref]$loggerTokens,[ref]$loggerErrors)
$locks=@($loggerAst.FindAll({param($n) $n -is [Management.Automation.Language.CommandAst] -and
  $n.GetCommandName() -ceq 'Invoke-WithOrchestrationLogLock'},$true))
$registryReads=@($loggerAst.FindAll({param($n) $n -is [Management.Automation.Language.CommandAst] -and
  $n.GetCommandName() -ceq 'Get-RoutingData'},$true))
if ($loggerErrors.Count -or $locks.Count -ne 1 -or $registryReads.Count -lt 2 -or
    @($registryReads | Where-Object {$_.Extent.StartOffset -ge $locks[0].Extent.StartOffset}).Count) {
  throw 'logger routing reads must stay outside the writer mutex'
}
Write-Output 'PASS logger transport reads precede writer mutex'

if ($IsWindows) {
  foreach ($overflow in $false,$true) {
    $identityPath=Join-Path ([IO.Path]::GetTempPath()) ('routing-ssh-child-' + [guid]::NewGuid().ToString('N'))
    $command='[void][Console]::In.ReadToEnd();[IO.File]::WriteAllText($env:ROUTING_TEST_CHILD,(' +
      '$PID.ToString()+","+([Diagnostics.Process]::GetCurrentProcess().StartTime.ToUniversalTime().Ticks)));'
    if ($overflow) { $command += '[Console]::Out.Write(("x"*8193));[Console]::Out.Flush();' }
    $command += 'Start-Sleep -Seconds 30'
    $start=[Diagnostics.ProcessStartInfo]::new(([Diagnostics.Process]::GetCurrentProcess()).MainModule.FileName)
    $start.UseShellExecute=$false;$start.CreateNoWindow=$true
    $start.RedirectStandardInput=$true;$start.RedirectStandardOutput=$true;$start.RedirectStandardError=$true
    $start.Environment['ROUTING_TEST_CHILD']=$identityPath
    foreach ($argument in '-NoProfile','-NonInteractive','-Command',$command) { [void]$start.ArgumentList.Add($argument) }
    try {
      $result=''
      try { [void](Invoke-RoutingSshCapture $start 'inert' 7000 8192) } catch { $result=$_.Exception.Message }
      $expected=if ($overflow) { 'ROUTING_SOURCE_SNAPSHOT_INVALID' } else { 'ROUTING_SOURCE_SSH_UNAVAILABLE' }
      if ($result -cne $expected) { throw "expected capture refusal $expected, got $result" }
      $identity=[IO.File]::ReadAllText($identityPath).Split(',')
      $child=Get-Process -Id ([int]$identity[0]) -ErrorAction SilentlyContinue
      if ($child -and $child.StartTime.ToUniversalTime().Ticks -eq [long]$identity[1] -and -not $child.HasExited) {
        throw 'owned transport fixture child survived refusal'
      }
    } finally { [IO.File]::Delete($identityPath) }
  }
  Write-Output 'PASS capture timeout and overflow: owned child reaped'

  & {
    . (Join-Path $PSScriptRoot 'routing-data-test-support.ps1')
    $scratch = Join-Path ([IO.Path]::GetTempPath()) ('routing-source-test-' + [guid]::NewGuid().ToString('N'))
    $previousRoot = $env:CHASE_SETS_ROUTING_DATA_ROOT
    $now = [DateTimeOffset]::UtcNow
    try {
      $testData = New-RoutingDataFixture -Root $scratch -NowUtc $now -Families @(
        [pscustomobject]@{name='sol';provider='codex';current='fixture-sol';historical=@('fixture-old')})
      $resolver = Join-Path $scratch 'routing-data.ps1'
      [IO.File]::Copy((Join-Path $PSScriptRoot 'routing-data.ps1'),$resolver)
      [IO.File]::Copy((Join-Path $PSScriptRoot 'agentpools-endpoint.ps1'),(Join-Path $scratch 'agentpools-endpoint.ps1'))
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
      $assertModel=$loggerAst.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $n.Name -ceq 'Assert-ExactModelVersion'},$true)
      if (-not $assertModel) { throw 'missing logger model assertion' }
      . ([scriptblock]::Create($assertModel.Extent.Text))
      $DispatchRoutingSchema=''
      Assert-ExactModelVersion 'Model' 'fixture-sol'
      foreach ($control in @(
          @('sol',"Model 'sol' is not an exact selectable model version; aliases and family names are forbidden"),
          @('fixture-old',"Model 'fixture-old' is retired; use fixture-sol for new rows")
        )) {
        $observed=''
        try { Assert-ExactModelVersion 'Model' $control[0] } catch { $observed=$_.Exception.Message }
        if ($observed -cne $control[1]) { throw "unexpected logger model refusal: $observed" }
      }
      $remoteSnapshot.registry.models.'fixture-sol'.admittedEfforts = @()
      foreach ($expected in 'EFFORT_NOT_ADMITTED','REGISTRY_STALE_GENERATED_AT','ROUTING_SOURCE_SSH_UNAVAILABLE') {
        if ($expected -ceq 'REGISTRY_STALE_GENERATED_AT') { $remoteSnapshot.registry.generatedAt = $now.AddHours(-4).ToString('o') }
        if ($expected -ceq 'ROUTING_SOURCE_SSH_UNAVAILABLE') { $unavailable = $true }
        $observed = ''
        try { [void](Resolve-RoutingSelection @selection) } catch { $observed = $_.Exception.Message }
        if ($observed -cne $expected) { throw "expected $expected, got $observed" }
        if ($expected -cne 'EFFORT_NOT_ADMITTED') {
          $observed=''
          try { Assert-ExactModelVersion 'Model' 'fixture-sol' } catch { $observed=$_.Exception.Message }
          if ($observed -cne $expected) { throw "logger authority expected $expected, got $observed" }
        }
      }
      Write-Output 'PASS default routing: fresh grant accepted; withdrawal, staleness and source failure refuse despite positive local cache'

      $previousOrigin=$env:AGENT_POOLS_URL
      try {
        $env:AGENT_POOLS_URL='https://forecast.example.test:8443'
        function Invoke-WebRequest($Uri,$Method,$TimeoutSec,[switch]$NoProxy,$MaximumRedirection,$ErrorAction) {
          if ($Uri -cne 'https://forecast.example.test:8443/api/capacity' -or $Method -cne 'Get' -or
              $TimeoutSec -ne 3 -or -not $NoProxy -or $MaximumRedirection -ne 0 -or $ErrorAction -cne 'Stop') {
            throw 'unexpected forecast request'
          }
          if ($missing) { throw 'forecast unavailable' }
          [pscustomobject]@{RawContentStream=[IO.MemoryStream]::new($wire,$false)}
        }
        $forecast=[ordered]@{format='capacity-forecast/v1';mode='active';decisionDigest='0123456789abcdef'
          generatedAt=$now.AddMinutes(-1).ToString('o');staleAfter=$now.AddMinutes(5).ToString('o')
          providers=@{codex=@{state='normal'};claude=@{state='conserve'}};balance=@{toward=$null;steps=0}}
        foreach ($pair in @(@('active','in-force'),@('shadow','shadow'),@('missing','absent'))) {
          $missing=$pair[0] -ceq 'missing'
          $forecast.mode=$pair[0]
          $wire=[Text.Encoding]::UTF8.GetBytes(($forecast | ConvertTo-Json -Compress -Depth 6))
          $result=Get-CapacityForecast -NowUtc $now
          if ($result.status -cne $pair[1] -or (-not $missing -and
              -not [Linq.Enumerable]::SequenceEqual([byte[]]$wire,[byte[]]$result.bytes))) {
            throw "default forecast failed: $($pair[0]) received $($result.status)"
          }
        }
        Write-Output 'PASS default HTTPS forecast: exact bytes, active/shadow/absent'
      } finally { $env:AGENT_POOLS_URL=$previousOrigin }
    } finally {
      $env:CHASE_SETS_ROUTING_DATA_ROOT = $previousRoot
      foreach ($leaf in 'routing-policy.json','model-registry.json','synthetic-lkg.json','routing-data.ps1',
          'routing-source-ssh.ps1','agentpools-endpoint.ps1',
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
