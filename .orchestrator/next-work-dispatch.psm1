. (Join-Path $PSScriptRoot 'dispatch-ownership.ps1')

$script:nextWorkInputDiagnostic = 'NEXT_WORK_INVALID: supply the next-work evidence file directly under the runtime .orchestrator/logs directory, with no reparse points'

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
  param($Artifact, [int]$Issue, [Parameter(Mandatory)][AllowEmptyCollection()][int[]]$CoveredIssues,
    [switch]$RequireUnranked)

  # CoveredIssues must come from the complete, mapped live-lane census, not board status.
  $covered = [Collections.Generic.HashSet[int]]::new([int[]]@($CoveredIssues))
  foreach ($lane in @('product','ops','other')) {
    $skipped = [Collections.Generic.List[int]]::new()
    $notDispatchable = [ordered]@{}
    foreach ($entry in $Artifact.Classes.$lane) {
      if ($entry.issue -eq $Issue) {
        if ($RequireUnranked) { throw 'NEXT_WORK_OVERRIDE_INVALID' }
        if ($entry.action -cnotin @('implement','readiness-check','pr-open')) { throw 'NEXT_WORK_ACTION_MISMATCH' }
        $priority = if (Test-NextWorkMembers $entry @('priority')) { $entry.priority }
        return [pscustomobject]@{
          LaneClass = $lane; Action = $entry.action; FrontierRank = $entry.rank; Priority = $priority
          SkippedAbove = $skipped.ToArray(); NotDispatchableAbove = $notDispatchable
          RequiresReason = ($entry.action -cne 'pr-open' -and $skipped.Count -gt 0)
        }
      }
      if ($entry.action -cin @('implement','readiness-check') -and -not $covered.Contains($entry.issue)) {
        $skipped.Add($entry.issue)
      } elseif (-not $covered.Contains($entry.issue) -and $entry.action -ceq 'planning-repair' -and
          $entry.readiness -is [string] -and $entry.readiness -ceq 'not-ready' -and
          $entry.reasons -is [array] -and $entry.reasons.Count -eq 1 -and
          $entry.reasons[0] -is [string] -and $entry.reasons[0] -ceq 'STRUCTURAL_NOT_READY') {
        $notDispatchable[[string]$entry.issue] = 'STRUCTURAL_NOT_READY'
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

function Read-NextWorkBoundedFile([string]$Path, [int]$MaxBytes, [switch]$AllowEmpty) {
  try {
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try {
      $length = $stream.Length
      if (($length -eq 0 -and -not $AllowEmpty) -or $length -gt $MaxBytes) { throw 'evidence size' }
      $bytes = [byte[]]::new([int]$length)
      $stream.ReadExactly($bytes)
      if ($stream.ReadByte() -ne -1) { throw 'evidence moved' }
      return ,$bytes
    } finally { $stream.Dispose() }
  } catch { throw 'NEXT_WORK_INVALID' }
}

function Get-NextWorkLocalFile([string]$Root, [string]$Path) {
  try {
    $fullPath = [IO.Path]::GetFullPath($Path)
    $directory = [IO.Path]::GetDirectoryName($fullPath)
    $name = [IO.Path]::GetFileName($fullPath)
    $comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    if (($IsWindows -and ($fullPath -cnotmatch '\A[A-Za-z]:\\' -or
        $name -imatch '\A(?:CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(?:\.|\z)')) -or
        -not [string]::Equals($directory, [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($Root)), $comparison) -or
        $name -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._-]{0,249}\z') {
      throw 'not a local evidence file'
    }
    if ($IsWindows -and [IO.DriveInfo]::new([IO.Path]::GetPathRoot($fullPath)).DriveType -notin
        @([IO.DriveType]::Fixed, [IO.DriveType]::Removable, [IO.DriveType]::Ram)) { throw 'not a local drive' }
    # Check ancestors from the volume root down, before probing through them.
    $parents = [Collections.Generic.Stack[string]]::new()
    for ($parent = [IO.DirectoryInfo]::new($directory); $parent; $parent = $parent.Parent) {
      $parents.Push($parent.FullName)
    }
    foreach ($ancestor in $parents) {
      $item = Get-Item -LiteralPath $ancestor -Force -ErrorAction Stop
      if ($item -isnot [IO.DirectoryInfo] -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'unsafe ancestor' }
    }
    $item = Get-Item -LiteralPath $fullPath -Force -ErrorAction Stop
    if ($item -isnot [IO.FileInfo] -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        -not [string]::Equals($item.FullName, $fullPath, $comparison)) { throw 'unsafe evidence file' }
    $item
  } catch { throw 'NEXT_WORK_INVALID' }
}

function Assert-NextWorkWatchdogRelaunch([string]$RuntimeRoot, [string]$TempRoot,
    [string]$Label, [string]$Worktree, [string]$LaunchId, [string]$Attempt, [int]$Count,
    [string]$Request, [bool]$Interrupted) {
  try {
    $labelMatch = [regex]::Match($Label, "\A([A-Za-z0-9][A-Za-z0-9._-]{0,199})\.wd$Count\.[a-f0-9]{8}\z")
    if (-not $labelMatch.Success -or $Label.Length -gt 200 -or $Count -lt 1 -or
        $LaunchId -cnotmatch '\A[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\z' -or -not $Attempt -or
        $Request -cnotmatch '\A[a-f0-9]{64}\z') { throw 'request shape' }
    $sourceLabel = $labelMatch.Groups[1].Value
    $specFile = Get-NextWorkLocalFile $RuntimeRoot (Join-Path $RuntimeRoot "watchdog-lane-$sourceLabel.json")
    $spec = ConvertFrom-DispatchClosedJson ([Text.UTF8Encoding]::new($false, $true).GetString((Read-NextWorkBoundedFile $specFile.FullName 64KB)))
    $ownerPath = Join-Path $RuntimeRoot "dispatch-launch-$LaunchId.json"
    $priorWorktree = Get-DispatchCanonicalExistingPath $spec.worktree
    $requestedWorktree = Get-DispatchCanonicalExistingPath $Worktree
    if (-not (Test-NextWorkMembers $spec @('schemaVersion','label','launchId','laneRole','attemptId','relaunchCount',
          'worktree','ownershipRecordPath','state','exitCode','partialReportPath',
          'launcherPid','launcherStartIdentity','childPid','childStartIdentity')) -or
        $spec.schemaVersion -isnot [string] -or $spec.schemaVersion -cnotin @('watchdog-lane/v1','watchdog-lane/v2','watchdog-lane/v3','watchdog-lane/v4') -or
        $spec.label -isnot [string] -or $spec.launchId -isnot [string] -or $spec.laneRole -isnot [string] -or
        $spec.attemptId -isnot [string] -or $spec.worktree -isnot [string] -or $spec.ownershipRecordPath -isnot [string] -or
        $spec.state -isnot [string] -or $spec.partialReportPath -isnot [string] -or
        $spec.label -cne $sourceLabel -or $spec.launchId -cne $LaunchId -or $spec.laneRole -cne 'implementation' -or
        $spec.attemptId -cne $Attempt -or -not (Test-DispatchJsonInteger $spec.relaunchCount 0) -or $spec.relaunchCount -ne ($Count-1) -or
        -not (Test-DispatchSameCanonicalPath $priorWorktree $requestedWorktree) -or
        -not (Test-DispatchSamePath $spec.ownershipRecordPath $ownerPath) -or
        -not (Test-DispatchJsonInteger $spec.launcherPid 1) -or -not (Test-DispatchUtcRoundTripIdentity $spec.launcherStartIdentity) -or
        $spec.state -cnotin @('launching','running','exited') -or
        ($spec.state -ceq 'launching' -and ($null -ne $spec.childPid -or $null -ne $spec.childStartIdentity -or $null -ne $spec.exitCode)) -or
        ($spec.state -cin @('running','exited') -and (-not (Test-DispatchJsonInteger $spec.childPid 1) -or
          -not (Test-DispatchUtcRoundTripIdentity $spec.childStartIdentity))) -or
        ($spec.state -ceq 'running' -and $null -ne $spec.exitCode) -or
        ($spec.state -ceq 'exited' -and -not (Test-DispatchJsonInteger $spec.exitCode)) -or
        ($spec.state -ceq 'exited' -and $spec.exitCode -eq 0 -and -not $Interrupted)) { throw 'prior launch mismatch' }
    if (Test-Path -LiteralPath $ownerPath) {
      $ownerFile = Get-NextWorkLocalFile $RuntimeRoot $ownerPath
      $owner = Get-ValidatedDispatchOwnershipRecord $ownerFile.FullName $RuntimeRoot $TempRoot
      if ($null -eq $owner -or $owner.label -cne $sourceLabel -or $owner.laneRole -cne 'implementation' -or
          -not (Test-DispatchSamePath $owner.worktree $spec.worktree) -or
          $owner.launcherPid -ne $spec.launcherPid -or $owner.launcherStartIdentity -cne $spec.launcherStartIdentity -or
          ($owner.state -ceq 'started' -and ($owner.childPid -ne $spec.childPid -or $owner.childStartIdentity -cne $spec.childStartIdentity))) {
        throw 'retained owner mismatch'
      }
    }
    if ((Get-WatchdogOwnerState $spec) -cne 'dead' -or (Get-WatchdogDescendantState $spec) -cne 'none' -or
        (Get-WatchdogOwnerState $spec) -cne 'dead') { throw 'prior owner not proven dead and clear' }
    # An interrupted integration proves its request digest and prior binding
    # with Assert-InterruptedIntegrationResume before any launch.
    if (-not $Interrupted) {
      $transcript = Get-NextWorkLocalFile $RuntimeRoot (Join-Path $RuntimeRoot "$sourceLabel.jsonl")
      if (-not (Test-DispatchSamePath $spec.partialReportPath $transcript.FullName)) { throw 'prior transcript mismatch' }
      foreach ($signature in @('OWNER_DEAD','STREAM_DISCONNECTED','CODE_MODE_HOST_CLOSED','PROVIDER_QUOTA','SESSION_LIMIT')) {
        $observation = "$Attempt`n$LaunchId`n$signature`n$($transcript.Length)"
        $digest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($observation))).ToLowerInvariant()
        if ($digest -ceq $Request) { return }
      }
      throw 'unbound request identity'
    }
  } catch { throw 'NEXT_WORK_RELAUNCH_UNBOUND' }
}

function Resolve-NextWorkUnavailableSelection {
  param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$RuntimeRoot,
    [Parameter(Mandatory)][ValidateRange(1,[int]::MaxValue)][int]$Issue,
    [Parameter(Mandatory)][scriptblock]$ReadCensus,
    [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow)

  try {
    $logs = Join-Path $RuntimeRoot 'logs'
    $file = Get-NextWorkLocalFile $logs $Path
    if ($file.Name -cnotmatch '\Anext-work-[0-9]{8}T[0-9]{13}Z\.stderr\z') { throw 'capture name' }
    $receiptPath = [IO.Path]::ChangeExtension($file.FullName, '.failure.json')
    $receipt = Get-NextWorkLocalFile $logs $receiptPath
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    $capture = ConvertFrom-DispatchClosedJson ($utf8.GetString((Read-NextWorkBoundedFile $receipt.FullName 4KB)))
    if (-not (Test-NextWorkMembers $capture @('schemaVersion','observedAt','exitCode','stderrSha256')) -or
        @($capture.PSObject.Properties).Count -ne 4 -or $capture.schemaVersion -isnot [string] -or
        $capture.schemaVersion -cne 'next-work-producer-failure/v1' -or
        -not (Test-DispatchUtcRoundTripIdentity $capture.observedAt) -or
        -not (Test-DispatchJsonInteger $capture.exitCode) -or $capture.exitCode -eq 0 -or
        $capture.stderrSha256 -isnot [string] -or $capture.stderrSha256 -cnotmatch '\A[a-f0-9]{64}\z') {
      throw 'invalid producer outcome'
    }
    $observedAt = [DateTimeOffset]$capture.observedAt
    $startedAt = [DateTimeOffset]::ParseExact($file.Name.Substring(10,23), "yyyyMMdd'T'HHmmssfffffff'Z'",
      [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal)
    if ($observedAt -lt $startedAt -or $observedAt -gt $Now -or $Now - $startedAt -gt [TimeSpan]::FromMinutes(30) -or
        $file.LastWriteTimeUtc -lt $startedAt.UtcDateTime -or $file.LastWriteTimeUtc -gt $observedAt.UtcDateTime) {
      throw 'stale or unbound producer capture'
    }
    $bytes = Read-NextWorkBoundedFile $file.FullName 1MB -AllowEmpty
    if ($capture.stderrSha256 -cne [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()) {
      throw 'unbound producer capture'
    }
    if ($utf8.GetString($bytes).Contains([char]0)) { throw 'invalid diagnostic encoding' }
  } catch { throw $script:nextWorkInputDiagnostic }

  $null = Get-NextWorkMappedOwners $Issue (Join-Path $RuntimeRoot 'dispatch-log.jsonl') $ReadCensus
  [ordered]@{
    enforcement='unavailable'; laneClass=$null; action=$null; frontierRank=$null
    nextWorkGeneratedAt=$null; nextWorkSha256=$null; skippedAbove=$null
    outOfOrderReason=$null; outOfOrderEvidence=$null; producerExitCode=$capture.exitCode
  }
}

function Read-NextWorkToddComment([long]$CommentId, [int]$Issue) {
  # Keep the body and any provider diagnostics off the success/error streams.
  # The host interprets the actual ruling; this read binds its owner and target.
  $pattern = "(^|[^A-Za-z0-9/])https://github[.]com/chase-sets/chase-sets/issues/$Issue($|[^A-Za-z0-9_/-])"
  $patternJson = ConvertTo-Json -InputObject $pattern -Compress
  $projection = '{id,html_url,issue_url,login:.user.login,kind:.user.type,targetNamed:(.body|if type=="string" then test(' +
    $patternJson + ') else false end)}'
  $endpoint = "repos/chase-sets/chase-sets/issues/comments/$CommentId"
  $lines = @(& gh api --hostname github.com --method GET $endpoint --jq $projection 2>$null)
  if ($LASTEXITCODE -ne 0 -or $lines.Count -ne 1 -or $lines[0].Length -gt 4096) { throw 'NEXT_WORK_OVERRIDE_INVALID' }
  ConvertFrom-DispatchClosedJson $lines[0]
}

function Read-NextWorkBlocking([int]$Issue) {
  # One bounded native observation. An overflow is not proof of a complete relation.
  $query = @'
query NextWorkBlocking($number:Int!) {
  repository(owner:"chase-sets", name:"chase-sets") {
    nameWithOwner
    issue(number:$number) {
      number state
      blocking(first:100) {
        totalCount pageInfo { hasNextPage }
        nodes {
          number state repository { nameWithOwner }
          labels(first:25) { totalCount pageInfo { hasNextPage } nodes { name } }
        }
      }
    }
  }
}
'@
  $lines = @(& gh api graphql --hostname github.com --method POST -f "query=$query" -F "number=$Issue" 2>$null)
  if ($LASTEXITCODE -ne 0 -or $lines.Count -ne 1 -or $lines[0].Length -gt 512KB) { throw 'NEXT_WORK_OVERRIDE_INVALID' }
  ConvertFrom-DispatchClosedJson $lines[0]
}

function Test-NextWorkCompleteConnection($Connection, [int]$Limit) {
  (Test-NextWorkMembers $Connection @('totalCount','nodes','pageInfo')) -and
    (Test-NextWorkMembers $Connection.pageInfo @('hasNextPage')) -and
    $Connection.pageInfo.hasNextPage -is [bool] -and -not $Connection.pageInfo.hasNextPage -and
    (Test-DispatchJsonInteger $Connection.totalCount 0) -and
    $Connection.nodes -is [array] -and $Connection.nodes.Count -eq $Connection.totalCount -and
    $Connection.totalCount -le $Limit
}

function Read-NextWorkTarget([int]$Issue) {
  $query = @'
query NextWorkTarget($number:Int!) {
  repository(owner:"chase-sets", name:"chase-sets") {
    nameWithOwner
    issue(number:$number) {
      number state
      milestone { number }
      labels(first:100) { totalCount pageInfo { hasNextPage } nodes { name } }
    }
  }
}
'@
  $lines = @(& gh api graphql --hostname github.com --method POST -f "query=$query" -F "number=$Issue" 2>$null)
  if ($LASTEXITCODE -ne 0 -or $lines.Count -ne 1 -or $lines[0].Length -gt 64KB) { throw 'NEXT_WORK_OVERRIDE_INVALID' }
  ConvertFrom-DispatchClosedJson $lines[0]
}

function Get-NextWorkTargetLabelsFromResponse([int]$Issue, $Response) {
  $repo = $response.data.repository
  $target = $repo.issue
  if ($response -isnot [pscustomobject] -or $response.PSObject.Properties['errors'] -or
      $repo.nameWithOwner -isnot [string] -or $repo.nameWithOwner -cne 'chase-sets/chase-sets' -or
      -not (Test-DispatchJsonInteger $target.number 1) -or $target.number -ne $Issue -or
      $target.state -isnot [string] -or $target.state -cne 'OPEN' -or
      -not (Test-NextWorkCompleteConnection $target.labels 100)) { throw 'NEXT_WORK_OVERRIDE_INVALID' }
  $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($label in $target.labels.nodes) {
    if ($label.name -isnot [string] -or -not $label.name.Length -or -not $names.Add($label.name)) {
      throw 'NEXT_WORK_OVERRIDE_INVALID'
    }
  }
  if ($names.Contains('dispatch:platform') -or $names.Contains('dispatch:platform-return')) {
    throw 'NEXT_WORK_OVERRIDE_INVALID'
  }
  return ,$names
}

function Get-NextWorkTarget([int]$Issue, [scriptblock]$ReadTarget) {
  try { $response = & $ReadTarget $Issue } catch { throw 'NEXT_WORK_OVERRIDE_INVALID' }
  $labels = Get-NextWorkTargetLabelsFromResponse $Issue $response
  [pscustomobject]@{ Issue=$response.data.repository.issue; Labels=$labels }
}

function Read-NextWorkRepairPr([int]$Pr, [int]$Issue) {
  $query = @'
query NextWorkRepairPr($pr:Int!, $issue:Int!) {
  repository(owner:"chase-sets", name:"chase-sets") {
    nameWithOwner
    issue(number:$issue) {
      number state
      labels(first:100) { totalCount pageInfo { hasNextPage } nodes { name } }
    }
    pullRequest(number:$pr) {
      number state title body headRefName headRefOid
      headRepository { nameWithOwner }
    }
  }
}
'@
  $lines = @(& gh api graphql --hostname github.com --method POST -f "query=$query" -F "pr=$Pr" -F "issue=$Issue" 2>$null)
  if ($LASTEXITCODE -ne 0 -or $lines.Count -ne 1 -or $lines[0].Length -gt 512KB) { throw 'NEXT_WORK_PR_REPAIR_INVALID' }
  ConvertFrom-DispatchClosedJson $lines[0]
}

function Get-NextWorkMarkdownPipeline([type]$MarkdownType = ('Markdig.Markdown' -as [type])) {
  try {
    if ($null -eq $MarkdownType -or $MarkdownType.FullName -cne 'Markdig.Markdown' -or
        -not (Test-DispatchSamePath ([IO.Path]::GetDirectoryName($MarkdownType.Assembly.Location)) $PSHOME)) {
      throw 'bundled Markdig unavailable'
    }
    [Markdig.MarkdownExtensions]::UsePreciseSourceLocation([Markdig.MarkdownPipelineBuilder]::new()).Build()
  } catch {
    throw 'NEXT_WORK_PR_REPAIR_MARKDOWN_UNAVAILABLE: use a supported pwsh with its bundled Markdown parser'
  }
}

$script:nextWorkDirectiveVisibility = 'NEXT_WORK_PR_REPAIR_DIRECTIVE_NOT_VISIBLE: use no raw HTML other than complete comments'
$script:nextWorkCompleteComments = '\A[ \t\r\n]*(?:<!--(?>[\s\S]*?-->)[ \t\r\n]*)+\z'

function Assert-NextWorkCommentOnlyInline($Inline) {
  if ($null -eq $Inline) { return }
  foreach ($html in [Markdig.Syntax.MarkdownObjectExtensions]::Descendants[Markdig.Syntax.Inlines.HtmlInline]($Inline)) {
    if ($html.Tag -cnotmatch $script:nextWorkCompleteComments) { throw $script:nextWorkDirectiveVisibility }
  }
}

function Test-NextWorkIssueDirective([string]$Source, [regex]$Pattern, [Markdig.Syntax.MarkdownDocument]$Document) {
  $lineEndings = [char[]]"`r`n"
  foreach ($block in $Document) {
    if ($block -isnot [Markdig.Syntax.ParagraphBlock]) { continue }
    for ($inline = $block.Inline.FirstChild; $inline; $inline = $inline.NextSibling) {
      if ($inline -isnot [Markdig.Syntax.Inlines.LiteralInline]) { continue }
      $start = $inline.Span.Start
      if ($start -gt 0 -and $Source[$start - 1] -cnotin $lineEndings) { continue }
      # The AST proves the directive starts in visible top-level text. Match
      # original line text so the exact link label and target still have to agree.
      $end = $Source.IndexOfAny($lineEndings, $start)
      if ($end -lt 0) { $end = $Source.Length }
      if ($Pattern.IsMatch($Source.Substring($start, $end - $start))) {
        Assert-NextWorkCommentOnlyInline $block.Inline
        return $true
      }
    }
  }
  return $false
}

function Resolve-NextWorkRepairSelection {
  param(
    [Parameter(Mandatory)][ValidateRange(1,[int]::MaxValue)][int]$Pr,
    [Parameter(Mandatory)][ValidateRange(1,[int]::MaxValue)][int]$Issue,
    [Parameter(Mandatory)][string]$Branch,
    [Parameter(Mandatory)][string]$HistoryPath,
    [Parameter(Mandatory)][scriptblock]$ReadCensus,
    [Parameter(Mandatory)][scriptblock]$AssertPublishedAncestor,
    [scriptblock]$ReadRepairPr = ${function:Read-NextWorkRepairPr}
  )

  $pipeline = Get-NextWorkMarkdownPipeline
  try {
    $response = & $ReadRepairPr $Pr $Issue
    $null = Get-NextWorkTargetLabelsFromResponse $Issue $response
    $pull = $response.data.repository.pullRequest
    $headRepo = $pull.headRepository.nameWithOwner
    $sameRepo = $headRepo -is [string] -and [string]::Equals($headRepo, 'chase-sets/chase-sets', 'Ordinal')
    if (-not (Test-DispatchJsonInteger $pull.number 1) -or $pull.number -ne $Pr -or
        $pull.state -isnot [string] -or $pull.state -cne 'OPEN' -or -not $sameRepo -or
        $pull.headRefName -isnot [string] -or -not [string]::Equals($pull.headRefName, $Branch, 'Ordinal') -or
        $pull.headRefOid -isnot [string] -or $pull.headRefOid -cnotmatch '\A[a-f0-9]{40}\z' -or
        $pull.title -isnot [string] -or $pull.body -isnot [string]) { throw 'native identity' }

    # Raw HTML can surround Markdown that the parser emits as sibling blocks.
    # Walk every body leaf, including nested blocks, and each leaf's inlines.
    $body = [Markdig.Markdown]::Parse($pull.body, $pipeline)
    foreach ($block in [Markdig.Syntax.MarkdownObjectExtensions]::Descendants[Markdig.Syntax.LeafBlock]($body)) {
      if ($block -is [Markdig.Syntax.HtmlBlock] -and $block.Lines.ToString() -cnotmatch $script:nextWorkCompleteComments) {
        throw $script:nextWorkDirectiveVisibility
      }
      Assert-NextWorkCommentOnlyInline $block.Inline
    }
    $reference = "(?:#$Issue|\[#$Issue(?: [^\]\r\n]+)?\]\(https://github\.com/chase-sets/chase-sets/issues/$Issue\))"
    $pattern = [regex]"\A(?i:fix(?:es|ed)?|close[sd]?|resolve[sd]?|part of|refs)[ \t]+$reference[.!]?[ \t]*\z"
    if (-not (Test-NextWorkIssueDirective $pull.title $pattern ([Markdig.Markdown]::Parse($pull.title, $pipeline))) -and
        -not (Test-NextWorkIssueDirective $pull.body $pattern $body)) { throw 'no visible exact issue directive' }
    $null = & $AssertPublishedAncestor $pull.headRefOid
  } catch {
    if ($_.Exception.Message -ceq $script:nextWorkDirectiveVisibility) { throw }
    throw 'NEXT_WORK_PR_REPAIR_INVALID: require an open same-repository PR for this open product-owned issue and its local head branch with the published head in history'
  }
  $null = Get-NextWorkMappedOwners $Issue $HistoryPath $ReadCensus
  [ordered]@{
    enforcement='exempt:pr-repair'; laneClass=$null; action=$null; frontierRank=$null
    nextWorkGeneratedAt=$null; nextWorkSha256=$null; skippedAbove=$null
    outOfOrderReason=$null; outOfOrderEvidence=$null
    repairPr=$pull.number; repairPrHead=$pull.headRefOid
  }
}

function Assert-NextWorkOpenBreaker([int]$Issue, [string]$Path, [DateTimeOffset]$Now) {
  try {
    Import-Module (Join-Path $PSScriptRoot 'review-head-contract.psm1') -DisableNameChecking
    $history = Read-ExactHeadReviewHistory -Path $Path
  } catch { throw 'NEXT_WORK_OVERRIDE_INVALID' }
  if ($history.complete -isnot [bool] -or -not $history.complete -or $history.rows -isnot [array]) {
    throw 'NEXT_WORK_OVERRIDE_INVALID'
  }
  # A clear closes only the same pipeline (issue, PR) key. This dispatch
  # exception is not permission to operate or clear the landing breaker.
  $latest = @{}
  foreach ($entry in $history.rows) {
    $row = $entry.value
    if ($row.kind -cnotin @('breaker-open','breaker-clear')) { continue }
    $scope = if ($row.PSObject.Properties['breakerScope']) { $row.breakerScope } else { 'pipeline' }
    if ($scope -isnot [string] -or $scope -cnotin @('pipeline','artifact') -or
        ($row.PSObject.Properties['issue'] -and -not (Test-DispatchJsonInteger $row.issue 1))) {
      throw 'NEXT_WORK_OVERRIDE_INVALID'
    }
    if ($scope -cne 'pipeline' -or $row.issue -ne $Issue) { continue }
    $instant = [DateTimeOffset]::MinValue
    if ($row.ts -isnot [string] -or $row.ts -cnotmatch '\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})\z' -or
        -not [DateTimeOffset]::TryParse($row.ts, [ref]$instant) -or $instant -gt $Now -or
        ($row.PSObject.Properties['pr'] -and -not (Test-DispatchJsonInteger $row.pr 1))) {
      throw 'NEXT_WORK_OVERRIDE_INVALID'
    }
    $key = [string]$row.pr
    if ($latest.ContainsKey($key) -and $latest[$key].At -gt $instant) { throw 'NEXT_WORK_OVERRIDE_INVALID' }
    $latest[$key] = @{ At=$instant; Kind=$row.kind }
  }
  if (-not @($latest.Values | Where-Object { $_.Kind -ceq 'breaker-open' }).Count) { throw 'NEXT_WORK_OVERRIDE_INVALID' }
}

function Assert-NextWorkProductUnblock([int]$Issue, [string]$Evidence, [scriptblock]$ReadBlocking) {
  if ($Evidence -cnotmatch '\A[1-9][0-9]{0,9}(?:,[1-9][0-9]{0,9})*\z') { throw 'NEXT_WORK_OVERRIDE_INVALID' }
  $remaining = [Collections.Generic.HashSet[int]]::new()
  foreach ($part in $Evidence.Split(',')) {
    $number = 0
    if (-not [int]::TryParse($part, [ref]$number) -or $number -eq $Issue -or -not $remaining.Add($number)) {
      throw 'NEXT_WORK_OVERRIDE_INVALID'
    }
  }
  if ($remaining.Count -gt 100) { throw 'NEXT_WORK_OVERRIDE_INVALID' }
  try { $response = & $ReadBlocking $Issue } catch { throw 'NEXT_WORK_OVERRIDE_INVALID' }
  $productRepo = 'chase-sets/chase-sets'
  $repo = $response.data.repository
  $target = $repo.issue
  if (-not (Test-NextWorkMembers $response @('data')) -or $response.PSObject.Properties['errors'] -or
      -not (Test-NextWorkMembers $response.data @('repository')) -or
      -not (Test-NextWorkMembers $repo @('nameWithOwner','issue')) -or
      $repo.nameWithOwner -isnot [string] -or -not [string]::Equals($repo.nameWithOwner, $productRepo, 'Ordinal') -or
      -not (Test-NextWorkMembers $target @('number','state','blocking')) -or
      -not (Test-DispatchJsonInteger $target.number 1) -or $target.number -ne $Issue -or
      $target.state -isnot [string] -or -not [string]::Equals($target.state, 'OPEN', 'Ordinal') -or
      -not (Test-NextWorkCompleteConnection $target.blocking 100)) { throw 'NEXT_WORK_OVERRIDE_INVALID' }
  $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($edge in $target.blocking.nodes) {
    $name = $edge.repository.nameWithOwner
    if (-not (Test-NextWorkMembers $edge @('number','state','repository')) -or
        -not (Test-NextWorkMembers $edge.repository @('nameWithOwner')) -or
        $name -isnot [string] -or $name -cnotmatch '\A[A-Za-z0-9-]+/[A-Za-z0-9_.-]+\z' -or
        -not (Test-DispatchJsonInteger $edge.number 1) -or $edge.state -isnot [string] -or
        (-not [string]::Equals($edge.state, 'OPEN', 'Ordinal') -and -not [string]::Equals($edge.state, 'CLOSED', 'Ordinal')) -or
        -not $seen.Add("$name#$($edge.number)")) { throw 'NEXT_WORK_OVERRIDE_INVALID' }
    if (-not [string]::Equals($name, $productRepo, 'Ordinal') -or -not $remaining.Contains([int]$edge.number)) { continue }
    if (-not [string]::Equals($edge.state, 'OPEN', 'Ordinal') -or -not (Test-NextWorkMembers $edge @('labels')) -or
        -not (Test-NextWorkCompleteConnection $edge.labels 25)) {
      throw 'NEXT_WORK_OVERRIDE_INVALID'
    }
    $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($label in $edge.labels.nodes) {
      if (-not (Test-NextWorkMembers $label @('name')) -or $label.name -isnot [string] -or -not $label.name.Length -or
          -not $names.Add($label.name)) { throw 'NEXT_WORK_OVERRIDE_INVALID' }
    }
    if (-not $names.Contains('kind:product')) { throw 'NEXT_WORK_OVERRIDE_INVALID' }
    [void]$remaining.Remove([int]$edge.number)
  }
  if ($remaining.Count -ne 0) { throw 'NEXT_WORK_OVERRIDE_INVALID' }
}

function Assert-NextWorkOverride($Order, [object[]]$ActiveLanes, [int]$Issue, [string]$Reason, [string]$Evidence,
    [scriptblock]$ReadToddComment, [scriptblock]$ReadBlocking, [scriptblock]$ReadTarget,
    [string]$HistoryPath, [DateTimeOffset]$Now) {
  if (-not $Order.RequiresReason -and $Reason -cne 'not-dispatchable') { throw 'NEXT_WORK_OVERRIDE_INVALID' }
  $target = if (-not $Order.LaneClass -or $Reason -ceq 'breaker-repair') { Get-NextWorkTarget $Issue $ReadTarget }
  switch -CaseSensitive ($Reason) {
    'program-continuation' {
      # A missing milestone field is not evidence of a null milestone.
      if ($null -ne $Order.LaneClass -or $Evidence -cnotmatch '\Aprogram:[a-z0-9-]{1,48}\z' -or
          -not (Test-NextWorkMembers $target.Issue @('milestone')) -or $null -ne $target.Issue.milestone -or
          [Array]::IndexOf([string[]]$target.Labels, $Evidence) -lt 0) {
        throw 'NEXT_WORK_OVERRIDE_INVALID'
      }
      break
    }
    'footprint-conflict' {
      # The host observes the conflict; every cited issue must still belong
      # to a live implementation lane in the same authoritative census.
      if ($Evidence -cnotmatch '\A[1-9][0-9]{0,9}(?:,[1-9][0-9]{0,9})*\z') {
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
    'breaker-repair' {
      if ($Evidence -cne [string]$Issue) { throw 'NEXT_WORK_OVERRIDE_INVALID' }
      Assert-NextWorkOpenBreaker $Issue $HistoryPath $Now
      break
    }
    'not-dispatchable' {
      # The current producer removes proven structural failures from the
      # actionable set. A receipt can explain that exclusion, not bypass an
      # unresolved readiness check or any other still-actionable candidate.
      if (-not $Order.LaneClass -or $Order.Action -ceq 'pr-open' -or $Order.SkippedAbove.Count -ne 0 -or
          $Evidence -cnotmatch '\A[1-9][0-9]{0,9}:STRUCTURAL_NOT_READY(?:,[1-9][0-9]{0,9}:STRUCTURAL_NOT_READY)*\z') {
        throw 'NEXT_WORK_OVERRIDE_INVALID'
      }
      $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
      foreach ($pair in $Evidence.Split(',')) {
        $number, $code = $pair.Split(':')
        if (-not $seen.Add($number) -or $Order.NotDispatchableAbove[$number] -cne $code) {
          throw 'NEXT_WORK_OVERRIDE_INVALID'
        }
      }
      break
    }
    'p0-emergency' {
      $p0 = if ($Order.LaneClass) { (Test-DispatchJsonInteger $Order.Priority 0) -and $Order.Priority -eq 0 }
      else { $target.Labels.Contains('priority:p0') }
      if ($Evidence -cne [string]$Issue -or -not $p0) {
        throw 'NEXT_WORK_OVERRIDE_INVALID'
      }
      break
    }
    'todd-named' {
      $link = [regex]::Match($Evidence, '\Ahttps://github\.com/chase-sets/chase-sets/issues/([1-9][0-9]{0,9})#issuecomment-([1-9][0-9]{0,18})\z')
      $sourceIssue = 0
      $commentId = 0L
      if (-not $link.Success -or
          -not [int]::TryParse($link.Groups[1].Value, [ref]$sourceIssue) -or
          -not [long]::TryParse($link.Groups[2].Value, [ref]$commentId)) { throw 'NEXT_WORK_OVERRIDE_INVALID' }
      try { $comment = & $ReadToddComment $commentId $Issue } catch { throw 'NEXT_WORK_OVERRIDE_INVALID' }
      if ($comment -isnot [pscustomobject] -or ($comment.id -isnot [int] -and $comment.id -isnot [long]) -or
          $comment.id -ne $commentId -or $comment.html_url -isnot [string] -or $comment.html_url -cne $Evidence -or
          $comment.issue_url -isnot [string] -or $comment.issue_url -cne "https://api.github.com/repos/chase-sets/chase-sets/issues/$sourceIssue" -or
          $comment.kind -isnot [string] -or $comment.kind -cne 'User' -or
          $comment.login -isnot [string] -or $comment.login -cne 'todd-skelton' -or
          $comment.targetNamed -isnot [bool] -or ($sourceIssue -ne $Issue -and -not $comment.targetNamed)) {
        throw 'NEXT_WORK_OVERRIDE_INVALID'
      }
      break
    }
    'unblocks-product' {
      if ($Order.LaneClass -cne 'ops' -and ($Order.LaneClass -or -not $target.Labels.Contains('kind:ops'))) {
        throw 'NEXT_WORK_OVERRIDE_INVALID'
      }
      Assert-NextWorkProductUnblock $Issue $Evidence $ReadBlocking
      break
    }
    default { throw 'NEXT_WORK_OVERRIDE_INVALID' }
  }
}

function Get-NextWorkMappedOwners([int]$Issue, [string]$HistoryPath, [scriptblock]$ReadCensus) {
  try { $census = & $ReadCensus } catch { throw 'NEXT_WORK_CENSUS_INCOMPLETE' }
  if ($census.health.status -cne 'ok' -or $census.activeLanes -isnot [array]) { throw 'NEXT_WORK_CENSUS_INCOMPLETE' }
  $labels = @($census.activeLanes | ForEach-Object { $_.label })
  $rows = @(Read-NextWorkRoutingRows -Path $HistoryPath -LiveLabels $labels)
  $mapped = Get-NextWorkCoveredIssues $census $rows $true
  foreach ($lane in $mapped.ActiveLanes) {
    if ($lane.LaneRole -ceq 'implementation' -and $lane.Issue -eq $Issue) { throw 'NEXT_WORK_TARGET_ALREADY_ACTIVE' }
  }
  $mapped
}

function Resolve-NextWorkDispatchSelection {
  param(
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][ValidateRange(1,[int]::MaxValue)][int]$Issue,
    [Parameter(Mandatory)][string]$HistoryPath,
    [Parameter(Mandatory)][scriptblock]$ReadCensus,
    [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow,
    [string]$OutOfOrderReason,
    [string]$OutOfOrderEvidence,
    [scriptblock]$ReadToddComment = ${function:Read-NextWorkToddComment},
    [scriptblock]$ReadBlocking = ${function:Read-NextWorkBlocking},
    [scriptblock]$ReadTarget = ${function:Read-NextWorkTarget}
  )

  $overrideRequested = $PSBoundParameters.ContainsKey('OutOfOrderReason') -or $PSBoundParameters.ContainsKey('OutOfOrderEvidence')
  if ($overrideRequested -and
      ($OutOfOrderReason -cnotin @('footprint-conflict','p0-emergency','todd-named','unblocks-product','breaker-repair','not-dispatchable','program-continuation') -or
       [string]::IsNullOrWhiteSpace($OutOfOrderEvidence) -or $OutOfOrderEvidence.Length -gt 4096)) {
    throw 'NEXT_WORK_OVERRIDE_INVALID'
  }
  try {
    $file = Get-NextWorkLocalFile (Join-Path (Split-Path -Parent $HistoryPath) 'logs') $Path
    $bytes = Read-NextWorkBoundedFile $file.FullName 16MB
    $artifact = Read-NextWorkDispatchArtifact -Bytes $bytes -Now $Now
  } catch {
    if ($_.Exception.Message -ceq 'NEXT_WORK_INVALID') { throw $script:nextWorkInputDiagnostic }
    throw
  }

  $mapped = Get-NextWorkMappedOwners $Issue $HistoryPath $ReadCensus
  $order = Get-NextWorkDispatchOrder $artifact $Issue $mapped.CoveredIssues -RequireUnranked:($OutOfOrderReason -ceq 'program-continuation')
  if ($overrideRequested) {
    Assert-NextWorkOverride $order $mapped.ActiveLanes $Issue $OutOfOrderReason $OutOfOrderEvidence $ReadToddComment $ReadBlocking $ReadTarget $HistoryPath $Now
  } elseif ($order.RequiresReason) { throw 'NEXT_WORK_OUT_OF_ORDER' }

  [ordered]@{
    enforcement='enforced'; laneClass=$order.LaneClass; action=$order.Action; frontierRank=$order.FrontierRank
    nextWorkGeneratedAt=$artifact.GeneratedAt; nextWorkSha256=$artifact.Sha256; skippedAbove=$order.SkippedAbove
    outOfOrderReason=$(if ($overrideRequested) { $OutOfOrderReason })
    outOfOrderEvidence=$(if ($overrideRequested) { $OutOfOrderEvidence })
  }
}

Export-ModuleMember -Function Read-NextWorkDispatchArtifact,Get-NextWorkDispatchOrder,Read-NextWorkRoutingRows,Get-NextWorkCoveredIssues,Resolve-NextWorkDispatchSelection,Resolve-NextWorkUnavailableSelection,Resolve-NextWorkRepairSelection,Test-NextWorkControllerCheckout,Assert-NextWorkWatchdogRelaunch
