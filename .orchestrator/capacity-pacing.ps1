<#
.SYNOPSIS
Check fresh-lane allowance for one exact, prepared route.
.DESCRIPTION
Reads AgentPools work-advice/v1, the routing registry and the ownership census.
A positive allowance is for this candidate only, not a provider slot count or
reservation. Prepare the route first and recheck if its tuple changes. Read a
new observation before each additional start. This script mutates nothing.
Use -AdvicePath and -CensusPath with -NowUtc for deterministic fixture replay.
#>
[CmdletBinding()]
param(
  [string]$CandidateProject,
  [string]$CandidateKind,
  [string]$CandidateModel,
  [string]$CandidateEffort,
  [string]$AdvicePath,
  [string]$StateRoot,
  [string]$LkgPath,
  [string]$CensusPath,
  [string]$RuntimeRoot,
  [string]$ContainerRoot,
  [string]$NowUtc,
  [string]$OutFile,
  [switch]$Library
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'dispatch-ledger-reader.psm1') -DisableNameChecking

# The routing library declares its own parameters, so keep this invocation.
$script:PacingInvocation = @{} + $PSBoundParameters
. (Join-Path $PSScriptRoot 'routing-data.ps1') -Library
. (Join-Path $PSScriptRoot 'agentpools-work-advice.ps1')
. (Join-Path $PSScriptRoot 'agentpools-endpoint.ps1')

function Read-PacingAdvice([string]$Path) {
  $result = [ordered]@{source=$(if ($Path) { 'fixture' } else { 'live' });reason=$null;snapshot=$null}
  try {
    $body = if ($Path) {
      [IO.File]::ReadAllText((dispatch-ledger-reader\Get-NonDispatchLedgerPath -Path ([IO.Path]::GetFullPath($Path))))
    } else {
      $origin = Get-AgentPoolsOrigin
      (Invoke-WebRequest -Uri "$origin/api/work" -TimeoutSec 3 -NoProxy -MaximumRedirection 0 -ErrorAction Stop).Content
    }
  } catch { $result.reason = 'WORK_ADVICE_UNREACHABLE'; return $result }
  try {
    $document = [Text.Json.JsonDocument]::Parse($body)
    try { Assert-AgentPoolsAdviceJsonMembers $document.RootElement } finally { $document.Dispose() }
    $result.snapshot = ConvertFrom-Json -InputObject $body -AsHashtable -Depth 30 -DateKind String -NoEnumerate -ErrorAction Stop
  } catch { $result.reason = 'WORK_ADVICE_INVALID' }
  return $result
}

function Get-PacingRegistry([string]$Root, [string]$Lkg, [DateTimeOffset]$Now) {
  $result = [ordered]@{reason=$null;registry=$null;digest=$null;usedLastKnownGood=$null;families=[hashtable]::new([StringComparer]::Ordinal)}
  try {
    $data = Get-RoutingData -StateRoot $Root -LkgPath $Lkg -NowUtc $Now -ReadOnly
    foreach ($family in $data.registry.families.PSObject.Properties) {
      if ($family.Value.provider -cin @('claude','codex')) { $result.families[$family.Name] = $family.Value.provider }
    }
    $result.registry = $data.registry
    $result.digest = $data.registryAuthorityDigest
    $result.usedLastKnownGood = $data.usedLastKnownGood
  } catch { $result.reason = 'REGISTRY_UNAVAILABLE' }
  return $result
}

function Get-PacingCensusField($Record, [string]$Name) {
  if ($Record -is [Collections.IDictionary]) {
    $value = Get-AgentPoolsAdviceField $Record $Name
    return ,$value
  }
  if ($Record -is [pscustomobject]) {
    foreach ($property in $Record.PSObject.Properties) {
      if (Test-AgentPoolsAdviceText $property.Name $Name) { return ,$property.Value }
    }
  }
}

function Resolve-PacingProvider($Record, [hashtable]$FamilyProvider) {
  $family = Get-PacingCensusField $Record 'family'
  if ($family -is [string] -and $FamilyProvider.ContainsKey($family)) { return $FamilyProvider[$family] }
  $slot = Get-PacingCensusField $Record 'slot'
  if ($slot -is [string]) { $prefix = ($slot -split '\.')[0]; if ($prefix -cin @('claude','codex')) { return $prefix } }
  $harness = Get-PacingCensusField $Record 'harness'
  if ($harness -is [string] -and $harness -cin @('claude','codex')) { return $harness }
}

function Get-PacingCensus([string]$Path, [string]$Runtime, [string]$Container, [hashtable]$FamilyProvider, [string]$Project) {
  $result = [ordered]@{reason=$null;source=$(if ($Path) { 'fixture' } else { 'live' });liveLanes=[ordered]@{claude=0;codex=0}}
  try {
    $census = if ($Path) {
      ConvertFrom-Json -InputObject ([IO.File]::ReadAllText((dispatch-ledger-reader\Get-NonDispatchLedgerPath -Path ([IO.Path]::GetFullPath($Path))))) -AsHashtable -Depth 50 -NoEnumerate
    } else {
      . (Join-Path $PSScriptRoot 'dispatch-ownership.ps1')
      # A healthy fleet census routinely needs longer than its 5 s default.
      Get-LiveDispatchOwnership -RuntimeRoot $Runtime -TempRoot ([IO.Path]::GetTempPath()) -ContainerRoot $Container -DeadlineMs 60000 `
        -IncludeAttachedProduct:($Project -ceq 'chase-sets')
    }
  } catch { $result.reason = 'CENSUS_UNAVAILABLE'; return $result }
  $lanes = Get-PacingCensusField $census 'activeLanes'
  if ($lanes -isnot [array]) { $result.reason = 'CENSUS_MALFORMED'; return $result }
  if (-not (Test-AgentPoolsAdviceText (Get-PacingCensusField (Get-PacingCensusField $census 'health') 'status') 'ok')) {
    $result.reason = 'CENSUS_UNHEALTHY'; return $result
  }
  foreach ($lane in $lanes) {
    $provider = Resolve-PacingProvider $lane $FamilyProvider
    if (-not $provider) { $result.reason = 'CENSUS_FAMILY_UNMAPPED'; return $result }
    $result.liveLanes[$provider]++
  }
  return $result
}

function Get-PacingCandidateProvider($Registry, [string]$Project, [string]$Kind, [string]$Model, [string]$Effort) {
  if (-not ((Test-AgentPoolsAdviceText $Project 'chase-sets') -and (Test-AgentPoolsAdviceText $Kind 'product-lane')) -and
      -not ((Test-AgentPoolsAdviceText $Project 'chase-sets-controller') -and (Test-AgentPoolsAdviceText $Kind 'controller-lane'))) { return }
  $identity = @($Registry.families.PSObject.Properties | Where-Object {
    Test-AgentPoolsAdviceText $_.Value.current $Model
  })
  if ($identity.Count -ne 1) { return }
  $exactModel = @($Registry.models.PSObject.Properties | Where-Object { Test-AgentPoolsAdviceText $_.Name $Model })
  if ($exactModel.Count -ne 1 -or
      @($exactModel[0].Value.admittedEfforts | Where-Object { Test-AgentPoolsAdviceText $_ $Effort }).Count -ne 1 -or
      (Get-RoutingAdmissionReason $Registry $Model $Effort)) { return }
  $provider = $identity[0].Value.provider
  if ($provider -cin @('claude','codex')) { return $provider }
}

function Invoke-CapacityPacing {
  [CmdletBinding()]
  param(
    [string]$CandidateProject, [string]$CandidateKind, [string]$CandidateModel, [string]$CandidateEffort,
    [string]$AdvicePath, [string]$StateRoot, [string]$LkgPath, [string]$CensusPath,
    [string]$RuntimeRoot, [string]$ContainerRoot, [string]$NowUtc
  )
  $runtime = if ($RuntimeRoot) { [IO.Path]::GetFullPath($RuntimeRoot) } else { $PSScriptRoot }
  $container = if ($ContainerRoot) { [IO.Path]::GetFullPath($ContainerRoot) } else { Split-Path -Parent $runtime }
  $now = if ($NowUtc) { Convert-RoutingTimestamp $NowUtc } else { [DateTimeOffset]::UtcNow }
  $registry = Get-PacingRegistry $StateRoot $LkgPath $now
  $census = Get-PacingCensus $CensusPath $runtime $container $registry.families $CandidateProject
  # Read the short-lived advice last, not before the ownership probe.
  $advice = Read-PacingAdvice $AdvicePath
  if (-not $NowUtc) { $now = [DateTimeOffset]::UtcNow }
  $provider = if (-not $registry.reason) {
    Get-PacingCandidateProvider $registry.registry $CandidateProject $CandidateKind $CandidateModel $CandidateEffort
  }
  $gate = if ($registry.reason) { $registry.reason } elseif ($census.reason) { $census.reason } elseif ($advice.reason) { $advice.reason }
  $providers = [ordered]@{}
  foreach ($name in @('claude','codex')) {
    $entry = [ordered]@{
      newLaneAllowance=0
      liveLanes=$(if (-not $census.reason) { $census.liveLanes[$name] })
      adviceMode='unknown'
      reason=$(if ($gate) { $gate } elseif (-not $provider) { 'CANDIDATE_NOT_ADMITTED' } else { 'NO_CANDIDATE_FOR_PROVIDER' })
    }
    if (-not $gate -and $provider -ceq $name) {
      $decision = Get-AgentPoolsCandidateAdvice -Snapshot $advice.snapshot -Now $now -Provider $name `
        -Project $CandidateProject -Kind $CandidateKind -Model $CandidateModel -Effort $CandidateEffort
      $entry.newLaneAllowance = [int]$decision.allowsCandidate
      $entry.adviceMode = $decision.mode
      $entry.reason = $decision.reason
    }
    $providers[$name] = $entry
  }
  $reason = if ($gate) { $gate } elseif (-not $provider) { 'CANDIDATE_NOT_ADMITTED' } else { $providers[$provider].reason }
  [ordered]@{
    format='capacity-pacing/v1'
    nowUtc=$now.UtcDateTime.ToString('o')
    status=$(if ($reason -cin @('WORK_ADVICE_BURN','WORK_ADVICE_PACE_FITS','WORK_ADVICE_NO_SPARE','WORK_ADVICE_IDLE')) { 'ok' } else { 'unknown' })
    reason=$reason
    adviceSource=$advice.source
    registryReason=$registry.reason;registryAuthorityDigest=$registry.digest;usedLastKnownGood=$registry.usedLastKnownGood
    censusSource=$census.source;censusReason=$census.reason
    candidate=[ordered]@{provider=$provider;project=$CandidateProject;kind=$CandidateKind;model=$CandidateModel;effort=$CandidateEffort}
    providers=$providers
  }
}

if (-not $script:PacingInvocation.Library) {
  $invocation = $script:PacingInvocation
  $out = $invocation.OutFile
  $invocation.Remove('OutFile')
  $invocation.Remove('Library')
  $json = (Invoke-CapacityPacing @invocation | ConvertTo-Json -Depth 20).Replace("`r`n", "`n")
  if ($out) { [IO.File]::WriteAllText([IO.Path]::GetFullPath($out), $json + "`n", [Text.UTF8Encoding]::new($false)) }
  Write-Output $json
}
