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

if ($LiveReadOnly) {
  . (Join-Path $PSScriptRoot 'routing-data.ps1') -Library
  $fromSource = Read-RoutingSourceSsh
  Assert-RoutingShape $fromSource.policy $fromSource.registry
  Assert-RoutingBenchmark ([pscustomobject]@{latest=$fromSource.latest;snapshot=$fromSource.snapshot})
  $reason = Get-RoutingFreshnessReason $fromSource.registry ([DateTimeOffset]::UtcNow)
  if ($reason) { throw $reason }
  Write-Output "PASS read-only SSH snapshot: canonical shapes and fresh generation $($fromSource.registry.generatedAt)"
}
