. (Join-Path $PSScriptRoot 'dispatch-ownership.ps1')

function Test-NextWorkControllerCheckout([string]$ContainerRoot) {
  try {
    # Installed product layout always requires a frontier. Otherwise exempt
    # only a launcher rooted in the controller source checkout, not its cwd,
    # a supplied lane worktree, or an inherited Git repository.
    if (Test-Path -LiteralPath (Join-Path $ContainerRoot 'main') -ErrorAction Stop) { return $false }
    if ($env:GIT_DIR -or $env:GIT_COMMON_DIR -or $env:GIT_WORK_TREE -or $env:GIT_CONFIG) { return $false }
    $root = Get-DispatchCanonicalExistingPath $ContainerRoot
    if (-not $root) { return $false }
    $git = (Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $top = @(& $git --no-optional-locks -C $root rev-parse --show-toplevel 2>$null)
    if ($LASTEXITCODE -ne 0 -or $top.Count -ne 1 -or -not (Test-DispatchSameCanonicalPath $top[0] $root)) { return $false }
    # --local avoids inherited or injected remote URLs. This is checkout
    # classification, not a fetch or proof of a remote action.
    $origin = @(& $git --no-optional-locks -C $root config --local --no-includes --get-all remote.origin.url 2>$null)
    return $LASTEXITCODE -eq 0 -and $origin.Count -eq 1 -and
      $origin[0] -cmatch '\A(?:https://github\.com/|git@github\.com:)chase-sets/chase-sets-controller(?:\.git)?\z'
  } catch { return $false }
}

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

  # The current producer excludes held issues by native label. Dispatch must
  # not allow an operator-supplied milestone filter to hide higher-ranked work.
  if ($doc.excludedMilestones.Count -ne 0) { throw 'NEXT_WORK_INVALID' }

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
        $priority = if (Test-NextWorkMembers $entry @('priority')) { $entry.priority }
        return [pscustomobject]@{
          LaneClass = $lane; Action = $entry.action; FrontierRank = $entry.rank; Priority = $priority
          SkippedAbove = $skipped.ToArray(); RequiresReason = ($entry.action -cne 'pr-open' -and $skipped.Count -gt 0)
        }
      }
      if ($entry.action -cin @('implement','readiness-check') -and -not $covered.Contains($entry.issue)) {
        $skipped.Add($entry.issue)
      }
    }
  }
  [pscustomobject]@{ LaneClass = $null; Action = $null; FrontierRank = $null; Priority = $null; SkippedAbove = [int[]]@(); RequiresReason = $true }
}

function Select-NextWorkRoutingLines([byte[]]$Bytes, [string[]]$LiveLabels, [int]$MaxRows) {
  if (-not ('ChaseSets.NextWorkRoutingLines' -as [type])) {
    # Keep the bounded, native JSON walk off the PowerShell per-row pipeline.
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Text;
using System.Text.Json;

namespace ChaseSets {
    public static class NextWorkRoutingLines {
        public static string[] Select(byte[] bytes, string[] liveLabels, int maxRows) {
            var labels = new HashSet<string>(liveLabels, StringComparer.Ordinal);
            var attempts = new HashSet<string>(StringComparer.Ordinal);
            var routed = new List<(string Attempt, string Line)>();
            using var reader = new StringReader(new UTF8Encoding(false, true).GetString(bytes));
            int count = 0;
            for (string line; (line = reader.ReadLine()) != null;) {
                if (++count > maxRows || line.Length > 2097152) throw new InvalidDataException();
                using var doc = JsonDocument.Parse(line);
                if (doc.RootElement.ValueKind != JsonValueKind.Object) throw new InvalidDataException();
                if (!doc.RootElement.TryGetProperty("dispatchRoutingSchema", out _)) continue;
                string label = null, attempt = null;
                // A duplicate could hide a matching label or attempt from selection.
                foreach (var property in doc.RootElement.EnumerateObject()) {
                    if (property.NameEquals("label")) {
                        if (label != null || property.Value.ValueKind != JsonValueKind.String) throw new InvalidDataException();
                        label = property.Value.GetString();
                    } else if (property.NameEquals("attemptId")) {
                        if (attempt != null || property.Value.ValueKind != JsonValueKind.String) throw new InvalidDataException();
                        attempt = property.Value.GetString();
                    }
                }
                if (String.IsNullOrEmpty(label) || String.IsNullOrEmpty(attempt)) throw new InvalidDataException();
                routed.Add((attempt, line));
                if (labels.Contains(label)) attempts.Add(attempt);
            }
            var selected = new List<string>();
            foreach (var row in routed) if (attempts.Contains(row.Attempt)) selected.Add(row.Line);
            return selected.ToArray();
        }
    }
}
'@
  }
  [ChaseSets.NextWorkRoutingLines]::Select($Bytes, $LiveLabels, $MaxRows)
}

function Read-NextWorkRoutingRows {
  param(
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$LiveLabels,
    [ValidateRange(1,134217728)][int]$MaxBytes = 134217728,
    [ValidateRange(1,150000)][int]$MaxRows = 150000
  )

  try {
    if ($LiveLabels.Count -eq 0) { return }
    # Match the canonical append writer's sharing contract. Parse only after
    # closing the live file, and never accept growth during capture or a torn row.
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
      $length = $stream.Length
      if ($length -gt $MaxBytes) { throw 'byte limit' }
      $bytes = [byte[]]::new([int]$length)
      $stream.ReadExactly($bytes)
      if ($stream.Length -ne $length -or ($length -gt 0 -and $bytes[-1] -ne 10)) { throw 'moved or partial snapshot' }
    } finally { $stream.Dispose() }

    $rows = [Collections.Generic.List[object]]::new()
    foreach ($line in (Select-NextWorkRoutingLines $bytes $LiveLabels $MaxRows)) {
      $row = ConvertFrom-DispatchClosedJson $line
      if ($null -eq $row) { throw 'invalid routing row' }
      $rows.Add($row)
    }
    return $rows.ToArray()
  } catch { throw 'NEXT_WORK_CENSUS_INCOMPLETE' }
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

function Read-NextWorkBoundedFile([string]$Path, [int]$MaxBytes) {
  try {
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try {
      $length = $stream.Length
      if ($length -le 0 -or $length -gt $MaxBytes) { throw 'evidence size' }
      $bytes = [byte[]]::new([int]$length)
      $stream.ReadExactly($bytes)
      if ($stream.ReadByte() -ne -1) { throw 'evidence moved' }
      return ,$bytes
    } finally { $stream.Dispose() }
  } catch { throw 'NEXT_WORK_INVALID' }
}

function Resolve-NextWorkUnavailableSelection {
  param([Parameter(Mandatory)][string]$Path)

  # The caller observes the producer exit. Do not infer an outage from a
  # rejected frontier, or copy raw provider diagnostics into the ledger.
  $bytes = Read-NextWorkBoundedFile $Path 1MB
  try {
    $stderr = [Text.UTF8Encoding]::new($false, $true).GetString($bytes)
    if ([string]::IsNullOrWhiteSpace($stderr.TrimStart([char]0xfeff)) -or $stderr.Contains([char]0)) {
      throw 'empty or invalid diagnostic'
    }
  } catch { throw 'NEXT_WORK_INVALID' }

  [ordered]@{
    enforcement='unavailable'; laneClass=$null; action=$null; frontierRank=$null
    nextWorkGeneratedAt=$null; nextWorkSha256=$null; skippedAbove=$null
    outOfOrderReason=$null; outOfOrderEvidence=$null
  }
}

function Assert-NextWorkOverride($Order, [object[]]$ActiveLanes, [int]$Issue, [string]$Reason, [string]$Evidence) {
  if (-not $Order.RequiresReason) { throw 'NEXT_WORK_OVERRIDE_INVALID' }
  switch -CaseSensitive ($Reason) {
    'footprint-conflict' {
      # The host observes the conflict; every cited issue must still belong
      # to a live implementation lane in the same authoritative census.
      if ($Order.SkippedAbove.Count -eq 0 -or $Evidence -cnotmatch '\A[1-9][0-9]{0,9}(?:,[1-9][0-9]{0,9})*\z') {
        throw 'NEXT_WORK_OVERRIDE_INVALID'
      }
      $owned = [Collections.Generic.HashSet[int]]::new()
      foreach ($lane in $ActiveLanes) {
        if ($lane.LaneRole -ceq 'implementation' -and $null -ne $lane.Issue) { [void]$owned.Add([int]$lane.Issue) }
      }
      $seen = [Collections.Generic.HashSet[int]]::new()
      foreach ($part in $Evidence.Split(',')) {
        $other = 0
        if (-not [int]::TryParse($part, [ref]$other) -or $other -eq $Issue -or -not $owned.Contains($other) -or -not $seen.Add($other)) {
          throw 'NEXT_WORK_OVERRIDE_INVALID'
        }
      }
      break
    }
    'p0-emergency' {
      if ($Evidence -cne [string]$Issue -or -not (Test-DispatchJsonInteger $Order.Priority 0) -or $Order.Priority -ne 0) {
        throw 'NEXT_WORK_OVERRIDE_INVALID'
      }
      break
    }
    default { throw 'NEXT_WORK_OVERRIDE_INVALID' }
  }
}

function Resolve-NextWorkDispatchSelection {
  param(
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][ValidateRange(1,[int]::MaxValue)][int]$Issue,
    [Parameter(Mandatory)][string]$HistoryPath,
    [Parameter(Mandatory)][scriptblock]$ReadCensus,
    [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow,
    [string]$OutOfOrderReason,
    [string]$OutOfOrderEvidence
  )

  $overrideRequested = $PSBoundParameters.ContainsKey('OutOfOrderReason') -or $PSBoundParameters.ContainsKey('OutOfOrderEvidence')
  if ($overrideRequested -and
      ($OutOfOrderReason -cnotin @('footprint-conflict','p0-emergency') -or
       [string]::IsNullOrWhiteSpace($OutOfOrderEvidence) -or $OutOfOrderEvidence.Length -gt 4096)) {
    throw 'NEXT_WORK_OVERRIDE_INVALID'
  }
  $bytes = Read-NextWorkBoundedFile $Path 16MB
  $artifact = Read-NextWorkDispatchArtifact -Bytes $bytes -Now $Now

  try { $census = & $ReadCensus } catch { throw 'NEXT_WORK_CENSUS_INCOMPLETE' }
  if ($census.health.status -cne 'ok' -or $census.activeLanes -isnot [array]) { throw 'NEXT_WORK_CENSUS_INCOMPLETE' }
  $labels = @($census.activeLanes | ForEach-Object { $_.label })
  $rows = @(Read-NextWorkRoutingRows -Path $HistoryPath -LiveLabels $labels)
  $mapped = Get-NextWorkCoveredIssues $census $rows $true
  $order = Get-NextWorkDispatchOrder $artifact $Issue $mapped.CoveredIssues
  if ($overrideRequested) {
    Assert-NextWorkOverride $order $mapped.ActiveLanes $Issue $OutOfOrderReason $OutOfOrderEvidence
  } elseif ($order.RequiresReason) { throw 'NEXT_WORK_OUT_OF_ORDER' }

  [ordered]@{
    enforcement='enforced'; laneClass=$order.LaneClass; action=$order.Action; frontierRank=$order.FrontierRank
    nextWorkGeneratedAt=$artifact.GeneratedAt; nextWorkSha256=$artifact.Sha256; skippedAbove=$order.SkippedAbove
    outOfOrderReason=$(if ($overrideRequested) { $OutOfOrderReason })
    outOfOrderEvidence=$(if ($overrideRequested) { $OutOfOrderEvidence })
  }
}

Export-ModuleMember -Function Read-NextWorkDispatchArtifact,Get-NextWorkDispatchOrder,Read-NextWorkRoutingRows,Get-NextWorkCoveredIssues,Resolve-NextWorkDispatchSelection,Resolve-NextWorkUnavailableSelection,Test-NextWorkControllerCheckout
