$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'next-work-dispatch.psm1') -Force

$now = [DateTimeOffset]'2026-12-04T22:30:00Z'
$count = 0
function Assert-NextWork($Condition, [string]$Message) {
  if (-not $Condition) { throw $Message }
  $script:count++
}
function New-Fixture {
  @{
    schemaVersion = 'next-work/v1'; repository = 'chase-sets/chase-sets'
    generatedAt = '2026-12-04T22:00:00.000Z'; excludedMilestones = @(8,9)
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
function Read-Fixture($Fixture, [int[]]$Milestones = @(9,8)) {
  $bytes = [Text.Encoding]::UTF8.GetBytes(($Fixture | ConvertTo-Json -Depth 9))
  Read-NextWorkDispatchArtifact -Bytes $bytes -PlatformMilestones $Milestones -Now $now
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

Assert-Refuses 'NEXT_WORK_INVALID' { Read-Fixture $fixture @(8) }
Assert-Refuses 'NEXT_WORK_INVALID' { $f=New-Fixture; $f.excludedMilestones=@(8,8,9); Read-Fixture $f }
$noExclusions=New-Fixture; $noExclusions.excludedMilestones=@()
Assert-NextWork ($null -ne (Read-Fixture $noExclusions @())) 'No platform exclusions refused'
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
Assert-Refuses 'NEXT_WORK_INVALID' { Read-NextWorkDispatchArtifact -Bytes ([byte[]]@(255)) -PlatformMilestones @() -Now $now }
Assert-Refuses 'NEXT_WORK_INVALID' {
  $raw = '[' + [Text.Encoding]::UTF8.GetString($fixtureBytes) + ']'
  Read-NextWorkDispatchArtifact -Bytes ([Text.Encoding]::UTF8.GetBytes($raw)) -PlatformMilestones @(8,9) -Now $now
}
Assert-Refuses 'NEXT_WORK_INVALID' {
  $raw = '{"schemaVersion":"next-work/v0",' + [Text.Encoding]::UTF8.GetString($fixtureBytes).Substring(1)
  Read-NextWorkDispatchArtifact -Bytes ([Text.Encoding]::UTF8.GetBytes($raw)) -PlatformMilestones @(8,9) -Now $now
}

Write-Output 'next-work selector checks passed'
