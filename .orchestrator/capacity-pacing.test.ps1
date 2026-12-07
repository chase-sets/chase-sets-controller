# Exercise canonical pacing as a caller; use no network or machine-local data.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'routing-data-test-support.ps1')
$reducer = Join-Path $PSScriptRoot 'capacity-pacing.ps1'
$root = [IO.Directory]::CreateTempSubdirectory('capacity-pacing-test-').FullName
$now = [DateTimeOffset]'2026-12-04T20:30:00Z'
$script:cases = 0

function Write-FixtureJson([string]$Path, $Object) {
  [IO.File]::WriteAllText($Path, (ConvertTo-Json -InputObject $Object -Depth 20))
}

function New-WorkAdvice {
  @{
    format='work-advice/v1';advisoryOnly=$true;generatedAt='2026-12-04T20:28:00Z'
    inputs=@{forecastStaleAfter='2026-12-04T20:41:00Z'}
    providers=@{
      codex=@{advice=@{mode='burn';source='guidance';from='2026-12-04T19:00:00Z';until='2026-12-04T21:00:00Z';ceilingUnitsPerHour=47.6};costs=@()}
      claude=@{advice=@{mode='pace';source='natural';pendingUnknown=1;pendingUnestimated=0;spareUnitsPerHour=2;conservativeSpareUnitsPerHour=1}
        costs=@(@{project='chase-sets';kind='product-lane';model='claude-opus';effort='high';unitsPerHour=1;samples=2;fitsInSpare=2;fitsInConservativeSpare=1})}
    }
  }
}

function Test-LiveAdviceOrigin {
  . $reducer -Library
  $saved = $env:AGENT_POOLS_URL
  $script:getRequests = [Collections.Generic.List[object]]::new()
  function Invoke-WebRequest {
    [CmdletBinding()]
    param($Uri,$TimeoutSec,[switch]$NoProxy,$MaximumRedirection)
    $script:getRequests.Add(@{uri=$Uri;timeout=$TimeoutSec;noProxy=[bool]$NoProxy;redirects=$MaximumRedirection})
    [pscustomobject]@{Content=('{"format":"work-advice/v1"}')}
  }
  try {
    foreach ($case in @(
      @{setting=$null; origin='https://ms-a2-1.tail1b83c7.ts.net:8443'},
      @{setting='https://pool.example.invalid:9443/'; origin='https://pool.example.invalid:9443'},
      @{setting='http://pool.example.invalid:9443'},
      @{setting='https://user@pool.example.invalid:9443'},
      @{setting='https://pool.example.invalid:9443/elsewhere'},
      @{setting='https://pool.example.invalid:9443/?query'}
    )) {
      $env:AGENT_POOLS_URL = $case.setting
      $script:getRequests.Clear()
      $result = Read-PacingAdvice ''
      if ($case.origin) {
        if ($result.reason -or $result.snapshot.format -cne 'work-advice/v1' -or
            $script:getRequests.Count -ne 1 -or $script:getRequests[0].uri -cne "$($case.origin)/api/work" -or
            $script:getRequests[0].timeout -ne 3 -or -not $script:getRequests[0].noProxy -or
            $script:getRequests[0].redirects -ne 0) { throw 'GET must use the resolved, bounded HTTPS work endpoint' }
      } elseif ($result.reason -cne 'WORK_ADVICE_UNREACHABLE' -or $script:getRequests.Count) {
        throw 'invalid Agent Pools origin must fail pacing closed before transport'
      }
    }
  } finally {
    $env:AGENT_POOLS_URL = $saved
  }
}

function Assert-Decision {
  param([string]$Name, [scriptblock]$Change, [string]$Expected, [int]$Codex = 0, [int]$Claude = 0,
    [scriptblock]$RawAdvice)
  $argsForRun = @{
    CandidateProject='chase-sets';CandidateKind='product-lane';CandidateModel='gpt-6.2-sol';CandidateEffort='high'
    StateRoot=$fixture.stateRoot;LkgPath=$fixture.lkgPath;NowUtc=$now.ToString('o')
    AdvicePath=$advicePath;CensusPath=$censusPath
  }
  $advice = New-WorkAdvice
  $census = @{activeLanes=@(@{family='sol'},@{slot='claude.fallback'});health=@{status='ok'}}
  & $Change
  if ($RawAdvice) {
    $serialized = ConvertTo-Json -InputObject $advice -Depth 20 -Compress
    [IO.File]::WriteAllText($advicePath, (& $RawAdvice $serialized))
  } else { Write-FixtureJson $advicePath $advice }
  Write-FixtureJson $censusPath $census
  $raw = & $reducer @argsForRun
  $result = ConvertFrom-Json -InputObject $raw -AsHashtable
  if ($result.format -cne 'capacity-pacing/v1' -or $result.reason -cne $Expected -or
      $result.providers.codex.newLaneAllowance -ne $Codex -or $result.providers.claude.newLaneAllowance -ne $Claude) {
    throw "$Name expected $Expected ${Codex}/${Claude}, got $raw"
  }
  if ($result.censusReason -eq $null -and ($result.providers.codex.liveLanes -ne 1 -or $result.providers.claude.liveLanes -ne 1)) {
    throw "$Name did not preserve verified live ownership counts"
  }
  if ($raw -cne (& $reducer @argsForRun)) { throw "$Name is not a deterministic replay" }
  $script:cases++
  return $raw
}

# Keep the live ownership call's established time bound and default record cap.
function Test-LiveCensusBounds {
  param([string]$Name, [bool]$RemoveDeadline)
  $dir = [IO.Directory]::CreateDirectory((Join-Path $root $Name)).FullName
  foreach ($name in 'routing-data.ps1','agentpools-work-advice.ps1','agentpools-endpoint.ps1') {
    [IO.File]::Copy((Join-Path $PSScriptRoot $name), (Join-Path $dir $name))
  }
  $source = [IO.File]::ReadAllText($reducer)
  if ($RemoveDeadline) {
    $mutated = $source.Replace(' -DeadlineMs 60000','')
    if ($mutated -ceq $source) { throw 'live census deadline mutant is not anchored' }
    $source = $mutated
  }
  [IO.File]::WriteAllText((Join-Path $dir 'capacity-pacing.ps1'), $source)
  [IO.File]::WriteAllText((Join-Path $dir 'dispatch-ownership.ps1'), @'
function Get-LiveDispatchOwnership {
  param([string]$RuntimeRoot, [string]$TempRoot, [string]$ContainerRoot, [int]$MaxRecords=64, [int]$DeadlineMs=5000)
  if ($DeadlineMs -ne 60000 -or $MaxRecords -ne 64 -or $PSBoundParameters.ContainsKey('MaxRecords')) { throw 'wrong bounds' }
  [pscustomobject]@{activeLanes=@([ordered]@{family='sol'});health=[ordered]@{status='ok'}}
}
'@)
  & {
    . (Join-Path $dir 'capacity-pacing.ps1') -Library
    Get-PacingCensus '' $dir $dir @{sol='codex'}
  }
}

try {
  Test-LiveAdviceOrigin
  $fixture = New-RoutingDataFixture -Root (Join-Path $root 'state') -NowUtc $now -Families @(
    @{name='sol';provider='codex';current='gpt-6.2-sol';historical=@('gpt-old')},
    @{name='opus';provider='claude';current='claude-opus';historical=@()}
  )
  $advicePath = Join-Path $root 'advice.json'
  $censusPath = Join-Path $root 'census.json'
  $baseline = Assert-Decision 'burn' {} WORK_ADVICE_BURN 1
  Write-FixtureJson (Join-Path $fixture.stateRoot 'capacity-forecast.json') @{
    providers=@{codex=@{demand=@{last168h=99999}}}
  }
  [IO.File]::WriteAllText((Join-Path $root 'dispatch-log.jsonl'), '{"fixture":"unrelated"}')
  $unrelated = Assert-Decision 'unrelated forecast and lane history' {} WORK_ADVICE_BURN 1
  if ($baseline -cne $unrelated) { throw 'Retired sizing inputs influenced allowance' }
  $null = Assert-Decision 'controller burn' {
    $argsForRun.CandidateProject='chase-sets-controller'; $argsForRun.CandidateKind='controller-lane'
  } WORK_ADVICE_BURN 1
  $null = Assert-Decision 'pace exact fit after accounting for unpriced work' {
    $argsForRun.CandidateModel='claude-opus'
  } WORK_ADVICE_PACE_FITS 0 1
  $null = Assert-Decision 'pace with null fit' {
    $argsForRun.CandidateModel='claude-opus'; $advice.providers.claude.costs[0].fitsInConservativeSpare=$null
  } WORK_ADVICE_COST_UNKNOWN
  $null = Assert-Decision 'pace with unestimated work and no conservative spare' {
    $argsForRun.CandidateModel='claude-opus'
    $advice.providers.claude.advice.pendingUnestimated=1
    $advice.providers.claude.advice.conservativeSpareUnitsPerHour=$null
    $advice.providers.claude.costs[0].fitsInConservativeSpare=$null
  } WORK_ADVICE_UNKNOWN
  $null = Assert-Decision 'duplicate mode cannot turn idle into burn' {} WORK_ADVICE_INVALID -RawAdvice {
    param($Json)
    $Json.Replace('"mode":"burn"','"mode":"idle","mo\u0064e":"burn"')
  }
  $null = Assert-Decision 'duplicate conservative spare cannot turn no-fit into fit' {
    $argsForRun.CandidateModel='claude-opus'
  } WORK_ADVICE_INVALID -RawAdvice {
    param($Json)
    $Json.Replace('"conservativeSpareUnitsPerHour":1','"conservativeSpareUnitsPerHour":0,"conservativeSpareUnitsPerHou\u0072":1')
  }
  $null = Assert-Decision 'pace wrong cost cohort' {
    $argsForRun.CandidateModel='claude-opus'; $argsForRun.CandidateEffort='medium'
  } WORK_ADVICE_COST_UNKNOWN
  $null = Assert-Decision 'pace insufficient spare' {
    $argsForRun.CandidateModel='claude-opus'; $advice.providers.claude.advice.conservativeSpareUnitsPerHour=0.01
  } WORK_ADVICE_NO_SPARE
  $null = Assert-Decision 'idle' { $advice.providers.codex.advice.mode='idle' } WORK_ADVICE_IDLE
  $null = Assert-Decision 'unknown' { $advice.providers.codex.advice.mode='unknown' } WORK_ADVICE_UNKNOWN
  $null = Assert-Decision 'stale advice' { $advice.generatedAt='2026-12-04T19:26:00Z' } WORK_ADVICE_STALE
  $null = Assert-Decision 'unavailable file' { $argsForRun.AdvicePath += '.missing' } WORK_ADVICE_UNREACHABLE
  $null = Assert-Decision 'bad advice shape' { $advice.advisoryOnly=@($true) } WORK_ADVICE_INVALID
  $null = Assert-Decision 'unknown registry' { $argsForRun.StateRoot += '.missing' } REGISTRY_UNAVAILABLE
  $null = Assert-Decision 'historical model' { $argsForRun.CandidateModel='gpt-old' } CANDIDATE_NOT_ADMITTED
  $null = Assert-Decision 'not an ordinal effort' { $argsForRun.CandidateEffort='hi'+[char]0x00ad+'gh' } CANDIDATE_NOT_ADMITTED
  $null = Assert-Decision 'missing cost identity even in burn' { $argsForRun.Remove('CandidateKind') } CANDIDATE_NOT_ADMITTED
  $null = Assert-Decision 'missing candidate' {
    foreach ($key in 'CandidateProject','CandidateKind','CandidateModel','CandidateEffort') { $argsForRun.Remove($key) }
  } CANDIDATE_NOT_ADMITTED
  $null = Assert-Decision 'partial census' { $census.health.status='partial' } CENSUS_UNHEALTHY
  $null = Assert-Decision 'unmapped owner' { $census.activeLanes += @{family='unmapped'} } CENSUS_FAMILY_UNMAPPED
  $null = Assert-Decision 'non-array census' { $census.activeLanes=$census.activeLanes[0] } CENSUS_MALFORMED
  $null = Assert-Decision 'unavailable census' { $argsForRun.CensusPath += '.missing' } CENSUS_UNAVAILABLE
  $live = Test-LiveCensusBounds 'live-census' $false
  if ($live.reason -or $live.liveLanes.codex -ne 1) { throw 'native census shape or bounds regressed' }
  $mutant = Test-LiveCensusBounds 'live-census-mutant' $true
  if ($mutant.reason -cne 'CENSUS_UNAVAILABLE') { throw 'census deadline mutant survived' }
  "Capacity pacing: $script:cases canonical caller cases passed, with exact replays; live HTTPS origin and census controls passed."
} finally {
  $resolved = [IO.Path]::GetFullPath($root)
  if ((Split-Path -Parent $resolved).TrimEnd('\','/') -cne ([IO.Path]::GetFullPath([IO.Path]::GetTempPath())).TrimEnd('\','/') -or
      (Split-Path -Leaf $resolved) -notlike 'capacity-pacing-test-*') { throw 'unsafe capacity-pacing cleanup target' }
  [IO.Directory]::Delete($resolved, $true)
}
