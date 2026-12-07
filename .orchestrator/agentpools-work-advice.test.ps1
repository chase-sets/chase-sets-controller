$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'agentpools-work-advice.ps1')

$now = [DateTimeOffset]'2026-12-04T20:30:00Z'
$script:count = 0
function New-AdviceFixture {
  ConvertFrom-Json -AsHashtable -DateKind String -InputObject @'
{
  "format": "work-advice/v1",
  "advisoryOnly": true,
  "generatedAt": "2026-12-04T20:26:12.07Z",
  "inputs": {"forecastStaleAfter": "2026-12-04T20:40:00Z"},
  "providers": {
    "codex": {
      "advice": {
        "mode": "pace",
        "source": "guidance",
        "from": "2026-12-04T20:26:12.07Z",
        "until": "2026-12-04T21:00:00Z",
        "spareUnitsPerHour": 2.25,
        "pendingUnknown": 0
      },
      "costs": [{
        "project": "chase-sets",
        "kind": "product-lane",
        "model": "gpt-6.2-sol",
        "effort": "high",
        "unitsPerHour": 2.25,
        "samples": 4,
        "fitsInSpare": 1
      }]
    }
  }
}
'@
}

function Assert-AdviceCase {
  param([string]$Name, [scriptblock]$Change, [string]$Reason, [bool]$Allows = $false,
    [string]$Provider = 'codex', [string]$Kind = 'product-lane')
  $snapshot = New-AdviceFixture
  $p = $snapshot.providers.codex
  $a = $p.advice
  $c = $p.costs[0]
  & $Change
  $before = ConvertTo-Json -InputObject $snapshot -Depth 20 -Compress
  $actual = @(Get-AgentPoolsCandidateAdvice -Snapshot $snapshot -Now $now -Provider $Provider `
    -Project 'chase-sets' -Kind $Kind -Model 'gpt-6.2-sol' -Effort 'high')
  if ($actual.Count -ne 1 -or $actual[0].reason -cne $Reason -or $actual[0].allowsCandidate -ne $Allows) {
    throw "$Name expected $Reason/$Allows but got $(ConvertTo-Json -InputObject $actual -Depth 4 -Compress)"
  }
  if ((ConvertTo-Json -InputObject $snapshot -Depth 20 -Compress) -cne $before) {
    throw "$Name mutated the snapshot"
  }
  $script:count++
}

Assert-AdviceCase 'pace threshold is inclusive' {} WORK_ADVICE_PACE_FITS $true
Assert-AdviceCase 'rolling natural pace' {
  $a.source = 'natural'; $a.from = $null; $a.until = $null
} WORK_ADVICE_PACE_FITS $true
Assert-AdviceCase 'burn has no measured cost prerequisite' {
  $a.mode = 'burn'; $a.ceilingUnitsPerHour = 47.6; $a.spareUnitsPerHour = $null; $a.pendingUnknown = 2; $p.costs = @()
} WORK_ADVICE_BURN $true
Assert-AdviceCase 'burn with missing ceiling' { $a.mode = 'burn' } WORK_ADVICE_INVALID
Assert-AdviceCase 'burn with non-scalar ceiling' {
  $a.mode = 'burn'; $a.ceilingUnitsPerHour = @(47.6)
} WORK_ADVICE_INVALID
Assert-AdviceCase 'idle' { $a.mode = 'idle' } WORK_ADVICE_IDLE
Assert-AdviceCase 'native unknown' { $a.mode = 'unknown' } WORK_ADVICE_UNKNOWN
Assert-AdviceCase 'missing provider' {} WORK_ADVICE_UNKNOWN -Provider 'claude'
Assert-AdviceCase 'incorrect provider identity' {} WORK_ADVICE_INVALID -Provider 'CODEX'
Assert-AdviceCase 'wrong revision' { $snapshot.format = 'work-advice/v2' } WORK_ADVICE_INVALID
Assert-AdviceCase 'non-scalar advisory flag' { $snapshot.advisoryOnly = @($true) } WORK_ADVICE_INVALID
Assert-AdviceCase 'stale generation' { $snapshot.generatedAt = '2026-12-04T19:59:59Z' } WORK_ADVICE_STALE
Assert-AdviceCase 'measured subsecond clock skew' { $snapshot.generatedAt = '2026-12-04T20:30:00.350Z' } WORK_ADVICE_PACE_FITS $true
Assert-AdviceCase 'generation skew limit is inclusive' { $snapshot.generatedAt = '2026-12-04T20:30:02Z' } WORK_ADVICE_PACE_FITS $true
Assert-AdviceCase 'generation beyond skew limit' { $snapshot.generatedAt = '2026-12-04T20:30:02.001Z' } WORK_ADVICE_STALE
Assert-AdviceCase 'generation still requires UTC Z syntax' { $snapshot.generatedAt = '2026-12-04T20:30:00.350+00:00' } WORK_ADVICE_STALE
Assert-AdviceCase 'stale forecast' { $snapshot.inputs.forecastStaleAfter = '2026-12-04T20:29:59Z' } WORK_ADVICE_STALE
Assert-AdviceCase 'generation skew does not extend forecast expiry' {
  $snapshot.generatedAt = '2026-12-04T20:30:00.350Z'
  $snapshot.inputs.forecastStaleAfter = '2026-12-04T20:29:59.999Z'
} WORK_ADVICE_STALE
Assert-AdviceCase 'missing forecast freshness' { $snapshot.inputs.Clear() } WORK_ADVICE_STALE
Assert-AdviceCase 'expired guidance' { $a.until = '2026-12-04T20:30:00Z' } WORK_ADVICE_STALE
Assert-AdviceCase 'generation skew does not extend guidance expiry' {
  $snapshot.generatedAt = '2026-12-04T20:30:00.350Z'
  $a.until = '2026-12-04T20:30:00Z'
} WORK_ADVICE_STALE
Assert-AdviceCase 'future guidance' { $a.from = '2026-12-04T20:27:00Z' } WORK_ADVICE_STALE
Assert-AdviceCase 'generation skew does not activate future guidance' {
  $snapshot.generatedAt = '2026-12-04T20:30:00.350Z'
  $a.from = $snapshot.generatedAt
} WORK_ADVICE_STALE
Assert-AdviceCase 'non-scalar source' { $a.source = @('guidance') } WORK_ADVICE_INVALID
Assert-AdviceCase 'non-scalar spare' { $a.spareUnitsPerHour = @(2.25) } WORK_ADVICE_UNKNOWN
Assert-AdviceCase 'negative spare' { $a.spareUnitsPerHour = -1 } WORK_ADVICE_NO_SPARE
Assert-AdviceCase 'zero spare' { $a.spareUnitsPerHour = 0 } WORK_ADVICE_NO_SPARE
Assert-AdviceCase 'insufficient spare' { $a.spareUnitsPerHour = 2.24 } WORK_ADVICE_NO_SPARE
Assert-AdviceCase 'producer does not fit' { $c.fitsInSpare = 0 } WORK_ADVICE_NO_SPARE
Assert-AdviceCase 'unpriced pending work' { $a.pendingUnknown = 1 } WORK_ADVICE_PENDING_UNKNOWN
Assert-AdviceCase 'non-scalar pending count' { $a.pendingUnknown = @(0) } WORK_ADVICE_PENDING_UNKNOWN
Assert-AdviceCase 'wrong project' { $c.project = 'other' } WORK_ADVICE_COST_UNKNOWN
Assert-AdviceCase 'wrong kind' {} WORK_ADVICE_COST_UNKNOWN -Kind 'controller-lane'
Assert-AdviceCase 'non-ordinally identical model' {
  $c.model = 'gpt-6.2-so' + [char]0x00ad + 'l'
} WORK_ADVICE_COST_UNKNOWN
Assert-AdviceCase 'wrong effort' { $c.effort = 'medium' } WORK_ADVICE_COST_UNKNOWN
Assert-AdviceCase 'non-scalar model' { $c.model = @('gpt-6.2-sol') } WORK_ADVICE_COST_UNKNOWN
Assert-AdviceCase 'cost object is not an array' { $p.costs = $c } WORK_ADVICE_COST_UNKNOWN
Assert-AdviceCase 'no costs' { $p.costs = @() } WORK_ADVICE_COST_UNKNOWN
Assert-AdviceCase 'duplicate exact cohort' { $p.costs = @($c, $c) } WORK_ADVICE_COST_UNKNOWN
Assert-AdviceCase 'cost is not a number' { $c.unitsPerHour = '2.25' } WORK_ADVICE_COST_UNKNOWN
Assert-AdviceCase 'non-scalar fit' { $c.fitsInSpare = @(1) } WORK_ADVICE_COST_UNKNOWN
Assert-AdviceCase 'null producer fit' { $c.fitsInSpare = $null } WORK_ADVICE_COST_UNKNOWN
Assert-AdviceCase 'missing producer fit' { $c.Remove('fitsInSpare') } WORK_ADVICE_COST_UNKNOWN
Assert-AdviceCase 'negative fit' { $c.fitsInSpare = -1 } WORK_ADVICE_COST_UNKNOWN
Assert-AdviceCase 'unmeasured cohort' { $c.samples = 0 } WORK_ADVICE_COST_UNKNOWN

"AgentPools candidate advice: $script:count cases passed."
