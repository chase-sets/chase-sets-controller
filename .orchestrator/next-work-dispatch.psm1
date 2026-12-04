. (Join-Path $PSScriptRoot 'dispatch-ownership.ps1')

function Test-NextWorkMembers($Value, [string[]]$Names) {
  if ($Value -isnot [pscustomobject]) { return $false }
  $actual = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($property in $Value.PSObject.Properties) { [void]$actual.Add($property.Name) }
  foreach ($name in $Names) { if (-not $actual.Contains($name)) { return $false } }
  return $true
}

function Read-NextWorkDispatchArtifact {
  param(
    [byte[]]$Bytes,
    [Parameter(Mandatory)][AllowEmptyCollection()][int[]]$PlatformMilestones,
    [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow
  )

  # Decode and hash the same captured bytes. No timestamp or rank comes from file metadata.
  try {
    $raw = [Text.UTF8Encoding]::new($false, $true).GetString($Bytes)
    if ($raw -cnotmatch '\A[ \t\r\n]*\{') { throw 'not a JSON object' }
    $doc = ConvertFrom-DispatchClosedJson $raw
  } catch { throw 'NEXT_WORK_INVALID' }
  if (-not (Test-NextWorkMembers $doc @('schemaVersion','repository','generatedAt','excludedMilestones','classes')) -or
      $doc.schemaVersion -isnot [string] -or -not [string]::Equals($doc.schemaVersion, 'next-work/v1', 'Ordinal') -or
      $doc.repository -isnot [string] -or -not [string]::Equals($doc.repository, 'chase-sets/chase-sets', 'Ordinal') -or
      $doc.excludedMilestones -isnot [array] -or $doc.generatedAt -isnot [string]) { throw 'NEXT_WORK_INVALID' }

  $generated = [DateTimeOffset]::MinValue
  if (-not [DateTimeOffset]::TryParseExact($doc.generatedAt, "yyyy-MM-dd'T'HH:mm:ss.fff'Z'",
      [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$generated) -or
      $generated -gt $Now) { throw 'NEXT_WORK_INVALID' }
  if ($Now - $generated -gt [TimeSpan]::FromMinutes(30)) { throw 'NEXT_WORK_STALE' }

  $excluded = [Collections.Generic.HashSet[int]]::new()
  foreach ($number in $doc.excludedMilestones) {
    if (-not (Test-DispatchJsonInteger $number 1) -or -not $excluded.Add([int]$number)) { throw 'NEXT_WORK_INVALID' }
  }
  if (-not $excluded.SetEquals([int[]]@($PlatformMilestones))) { throw 'NEXT_WORK_INVALID' }

  $laneClasses = @('product','ops','other')
  $actions = [Collections.Generic.HashSet[string]]::new([string[]]@(
    'implement','readiness-check','pr-open','operator-wait','replan','planning-repair','decide'
  ), [StringComparer]::Ordinal)
  if (-not (Test-NextWorkMembers $doc.classes $laneClasses) -or @($doc.classes.PSObject.Properties).Count -ne $laneClasses.Count) {
    throw 'NEXT_WORK_INVALID'
  }
  $seen = [Collections.Generic.HashSet[int]]::new()
  foreach ($lane in $laneClasses) {
    $entries = $doc.classes.$lane
    if ($entries -isnot [array]) { throw 'NEXT_WORK_INVALID' }
    $rank = 0
    foreach ($entry in $entries) {
      $rank++
      if (-not (Test-NextWorkMembers $entry @('issue','laneClass','rank','action')) -or
          -not (Test-DispatchJsonInteger $entry.issue 1) -or -not $seen.Add([int]$entry.issue) -or
          -not (Test-DispatchJsonInteger $entry.rank 1) -or $entry.rank -ne $rank -or
          $entry.laneClass -isnot [string] -or -not [string]::Equals($entry.laneClass, $lane, 'Ordinal') -or
          $entry.action -isnot [string] -or -not $actions.Contains($entry.action)) { throw 'NEXT_WORK_INVALID' }
    }
  }

  [pscustomobject]@{
    GeneratedAt = $doc.generatedAt
    Sha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
    Classes = $doc.classes
  }
}

function Get-NextWorkDispatchOrder {
  param($Artifact, [int]$Issue, [Parameter(Mandatory)][AllowEmptyCollection()][int[]]$CoveredIssues)

  # CoveredIssues must come from the complete, mapped live-lane census, not board status.
  $covered = [Collections.Generic.HashSet[int]]::new([int[]]@($CoveredIssues))
  foreach ($lane in @('product','ops','other')) {
    $skipped = [Collections.Generic.List[int]]::new()
    foreach ($entry in $Artifact.Classes.$lane) {
      if ($entry.issue -eq $Issue) {
        if ($entry.action -cnotin @('implement','readiness-check','pr-open')) { throw 'NEXT_WORK_ACTION_MISMATCH' }
        return [pscustomobject]@{
          LaneClass = $lane; Action = $entry.action; FrontierRank = $entry.rank
          SkippedAbove = $skipped.ToArray(); RequiresReason = ($entry.action -cne 'pr-open' -and $skipped.Count -gt 0)
        }
      }
      if ($entry.action -cin @('implement','readiness-check') -and -not $covered.Contains($entry.issue)) {
        $skipped.Add($entry.issue)
      }
    }
  }
  [pscustomobject]@{ LaneClass = $null; Action = $null; FrontierRank = $null; SkippedAbove = [int[]]@(); RequiresReason = $true }
}

function Get-NextWorkCoveredIssues {
  param(
    $Census,
    [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$RoutingRows,
    [Parameter(Mandatory)][bool]$RoutingComplete
  )

  if (-not $RoutingComplete -or $Census.health.status -isnot [string] -or
      -not [string]::Equals($Census.health.status, 'ok', 'Ordinal') -or $Census.activeLanes -isnot [array]) {
    throw 'NEXT_WORK_CENSUS_INCOMPLETE'
  }
  $byLabel = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
  $byAttempt = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
  $roles = [Collections.Generic.HashSet[string]]::new([string[]]@('implementation','planning','review','decision'), [StringComparer]::Ordinal)
  foreach ($row in $RoutingRows) {
    if (-not (Test-NextWorkMembers $row @('kind','dispatchRoutingSchema','label','lane','laneRole','attemptId')) -or
        $row.kind -isnot [string] -or -not [string]::Equals($row.kind, 'dispatch', 'Ordinal') -or
        $row.dispatchRoutingSchema -isnot [string] -or $row.dispatchRoutingSchema -cnotmatch '\Awatchdog-dispatch-routing/v[123]\z' -or
        $row.label -isnot [string] -or $row.label -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._-]{0,199}\z' -or
        $row.attemptId -isnot [string] -or $row.attemptId -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._:/-]{0,255}\z' -or
        $row.lane -isnot [string] -or [string]::IsNullOrWhiteSpace($row.lane) -or
        $row.laneRole -isnot [string] -or -not $roles.Contains($row.laneRole) -or
        -not (Test-DispatchRoutingLedgerEvidence $row)) { throw 'NEXT_WORK_CENSUS_INCOMPLETE' }
    if (-not $byLabel.ContainsKey($row.label)) {
      $byLabel[$row.label] = [pscustomobject]@{ Row = $row; Conflict = $false }
    }
    $label = $byLabel[$row.label]
    if (-not [string]::Equals($label.Row.attemptId, $row.attemptId, 'Ordinal') -or
        -not [string]::Equals($label.Row.lane, $row.lane, 'Ordinal') -or
        -not [string]::Equals($label.Row.laneRole, $row.laneRole, 'Ordinal')) { $label.Conflict = $true }

    if (-not $byAttempt.ContainsKey($row.attemptId)) {
      $byAttempt[$row.attemptId] = [pscustomobject]@{ Role = $row.laneRole; Issue = $null; Conflict = $false }
    }
    $attempt = $byAttempt[$row.attemptId]
    if (-not [string]::Equals($attempt.Role, $row.laneRole, 'Ordinal')) { $attempt.Conflict = $true }
    if ($null -ne $row.issue) {
      if ($null -eq $attempt.Issue) { $attempt.Issue = $row.issue }
      elseif ($attempt.Issue -ne $row.issue) { $attempt.Conflict = $true }
    }
  }

  $mapped = [Collections.Generic.List[object]]::new()
  $covered = [Collections.Generic.HashSet[int]]::new()
  foreach ($lane in $Census.activeLanes) {
    if ($lane.laneRole -isnot [string] -or -not $roles.Contains($lane.laneRole)) { throw 'NEXT_WORK_CENSUS_INCOMPLETE' }
    $issue = $null
    if ($lane.label -is [string] -and $byLabel.ContainsKey($lane.label)) {
      $label = $byLabel[$lane.label]
      $attempt = $byAttempt[$label.Row.attemptId]
      if (-not $label.Conflict -and -not $attempt.Conflict -and
          [string]::Equals($lane.laneRole, $label.Row.laneRole, 'Ordinal') -and
          $lane.lane -is [string] -and [string]::Equals($lane.lane, $label.Row.lane, 'Ordinal')) { $issue = $attempt.Issue }
    }
    if ($null -eq $issue -and [string]::Equals($lane.laneRole, 'implementation', 'Ordinal')) { throw 'NEXT_WORK_CENSUS_INCOMPLETE' }
    if ($null -ne $issue) { [void]$covered.Add($issue) }
    $mapped.Add([pscustomobject]@{ Label = $lane.label; LaneRole = $lane.laneRole; Issue = $issue })
  }
  [pscustomobject]@{ ActiveLanes = $mapped.ToArray(); CoveredIssues = [int[]]@($covered | Sort-Object) }
}

Export-ModuleMember -Function Read-NextWorkDispatchArtifact,Get-NextWorkDispatchOrder,Get-NextWorkCoveredIssues
