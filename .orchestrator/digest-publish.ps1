<# Render the generated controller digest from native delivery, ownership and advisory cost evidence. #>
[CmdletBinding()]
param(
  [Parameter(Mandatory)][int]$Tracking,
  [ValidatePattern('^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$')][string]$Repo='chase-sets/chase-sets',
  [switch]$DryRun,[string]$DispatchLog,[string]$CostLedger,[string]$GhCommand='gh',[string]$WaitingOnToddConfig
)
$ErrorActionPreference='Stop'
# Keep DispatchLog as a compatible input; historical rows do not govern the render.
$costPath=if($CostLedger){$CostLedger}else{Join-Path $PSScriptRoot 'cost-ledger.jsonl'}
# Packaged operator actions are linked, never listed inline (SKILL.md §11, #9228).
$waitingPath=if($WaitingOnToddConfig){$WaitingOnToddConfig}else{Join-Path $PSScriptRoot 'waiting-on-todd.psd1'}
$waitingIssue=if(Test-Path -LiteralPath $waitingPath -PathType Leaf){(Import-PowerShellDataFile -LiteralPath $waitingPath).PinnedIssue}
if($waitingIssue -isnot [int] -or $waitingIssue -lt 1){throw "no pinned Waiting-on-Todd issue in $waitingPath"}
function Invoke-DigestGhJson([string[]]$Arguments) {
  try {
    $raw = & $GhCommand @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { return @{ reason = 'request failed' } }
  } catch { return @{ reason = 'request failed' } }
  try {
    $value = ConvertFrom-Json -InputObject ($raw -join "`n") -AsHashtable -NoEnumerate -DateKind String
    if ($null -eq $value) { return @{ reason = 'missing response' } }
    return @{ value = $value }
  } catch { return @{ reason = 'malformed response' } }
}

function Test-DigestInteger($Value, [int]$Minimum = 1) {
  return ($Value -is [long] -or $Value -is [int]) -and $Value -ge $Minimum
}

function Get-DigestQueueText {
  $owner, $name = $Repo.Split('/')
  # One bounded native census. A partial page is never an occupancy estimate.
  $query = @'
query($owner:String!,$name:String!) {
  repository(owner:$owner,name:$name) {
    nameWithOwner
    mergeQueue(branch:"main") {
      entries(first:100) {
        totalCount pageInfo { hasNextPage } nodes { id position state pullRequest { number title } }
      }
    }
  }
}
'@
  $response = Invoke-DigestGhJson @('api','graphql','-f',"query=$query",'-f',"owner=$owner",'-f',"name=$name")
  if ($response.reason) { return "unknown (merge queue $($response.reason))" }
  $payload = $response.value
  $repository = $payload.data.repository
  if ($payload -isnot [Collections.IDictionary] -or $payload.errors -or $repository -isnot [Collections.IDictionary] -or
      $repository.nameWithOwner -isnot [string] -or
      $repository.nameWithOwner -ine $Repo -or $null -eq $repository.mergeQueue) {
    return 'unknown (native main merge queue unavailable)'
  }
  $entries = $repository.mergeQueue.entries
  if ($repository.mergeQueue -isnot [Collections.IDictionary] -or $entries -isnot [Collections.IDictionary] -or
      $entries.pageInfo -isnot [Collections.IDictionary] -or -not (Test-DigestInteger $entries.totalCount 0) -or
      $entries.nodes -isnot [array] -or $entries.pageInfo.hasNextPage -isnot [bool]) {
    return 'unknown (malformed merge queue census)'
  }
  if ($entries.pageInfo.hasNextPage -or $entries.nodes.Count -ne $entries.totalCount -or $entries.nodes.Count -gt 100) {
    return 'unknown (incomplete merge queue census)'
  }
  if ($entries.totalCount -eq 0) { return 'empty (observed)' }

  $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $positions = [Collections.Generic.HashSet[long]]::new()
  $numbers = [Collections.Generic.HashSet[long]]::new()
  foreach ($entry in $entries.nodes) {
    if ($entry -isnot [Collections.IDictionary] -or $entry.pullRequest -isnot [Collections.IDictionary] -or
        $entry.id -isnot [string] -or [string]::IsNullOrWhiteSpace($entry.id) -or
        -not (Test-DigestInteger $entry.position) -or
        $entry.state -isnot [string] -or $entry.state -cnotin @('QUEUED','AWAITING_CHECKS','MERGEABLE','UNMERGEABLE','LOCKED') -or
        -not (Test-DigestInteger $entry.pullRequest.number) -or
        $entry.pullRequest.title -isnot [string] -or [string]::IsNullOrWhiteSpace($entry.pullRequest.title) -or
        -not $ids.Add($entry.id) -or -not $positions.Add($entry.position) -or -not $numbers.Add($entry.pullRequest.number)) {
      return 'unknown (invalid or duplicate merge queue entry)'
    }
  }
  $rendered = foreach ($entry in ($entries.nodes | Sort-Object { $_.position })) {
    $number = $entry.pullRequest.number
    # A PR title is data, not Markdown, a table delimiter or a mention.
    $title = [regex]::Replace(($entry.pullRequest.title -replace '\s+', ' ').Trim(), '[\\`*_\[\]<>|&@]', {
        param($match) '&#{0};' -f [int][char]$match.Value
      })
    "$($entry.position). [#$number $title](https://github.com/$Repo/pull/$number) ($($entry.state))"
  }
  return $rendered -join '<br>'
}

function Get-DigestDeployText {
  # Landing preflight's staging authority is not a two-environment report.
  # Read the same native run and job evidence without invoking landing.
  $limit = 20
  $listing = Invoke-DigestGhJson @(
    'run','list','-R',$Repo,'--workflow','Platform Deploy','--event','workflow_dispatch','--branch','main',
    '--limit',"$limit",'--json','databaseId,attempt,headBranch,headSha,status,conclusion,createdAt'
  )
  if ($listing.reason) { return "unknown (Platform Deploy run list $($listing.reason))" }
  $runs = $listing.value
  if ($runs -isnot [array] -or $runs.Count -gt $limit) { return 'unknown (malformed Platform Deploy run list)' }
  if ($runs.Count -eq 0) { return 'unknown (no Platform Deploy runs on main)' }

  $inFlight = @('queued','in_progress','requested','waiting','pending')
  $terminal = @('success','failure','cancelled','skipped','timed_out','action_required','neutral','stale','startup_failure')
  $newer = [Collections.Generic.List[string]]::new()
  $seenRuns = [Collections.Generic.HashSet[long]]::new()
  $previousCreated = [datetimeoffset]::MaxValue
  $previousRun = [long]::MaxValue
  foreach ($run in $runs) {
    $created = [datetimeoffset]::MinValue
    if ($run -isnot [Collections.IDictionary] -or
        -not (Test-DigestInteger $run.databaseId) -or -not (Test-DigestInteger $run.attempt) -or
        $run.headBranch -isnot [string] -or $run.headBranch -cne 'main' -or
        $run.headSha -isnot [string] -or $run.headSha -cnotmatch '^[a-f0-9]{40}$' -or
        $run.createdAt -isnot [string] -or
        -not [datetimeoffset]::TryParseExact($run.createdAt, "yyyy-MM-dd'T'HH:mm:ss'Z'",
          [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$created) -or
        ($created -gt $previousCreated) -or ($created -eq $previousCreated -and $run.databaseId -ge $previousRun) -or
        -not $seenRuns.Add($run.databaseId) -or
        $run.status -isnot [string] -or $run.status -cnotin (@('completed') + $inFlight)) {
      return 'unknown (invalid Platform Deploy run identity or order)'
    }
    $previousCreated = $created
    $previousRun = $run.databaseId
  }

  foreach ($run in $runs) {
    $runId = $run.databaseId
    $attempt = $run.attempt
    $runUrl = "https://github.com/$Repo/actions/runs/$runId"
    $runLink = "[run $runId attempt $attempt]($runUrl/attempts/$attempt)"
    if ($run.status -cin $inFlight) {
      $newer.Add("$runLink in flight")
      continue
    }
    if ($run.conclusion -isnot [string] -or $run.conclusion -cnotin $terminal) {
      return "unknown (invalid workflow conclusion for $runLink)"
    }

    $response = Invoke-DigestGhJson @(
      'api',"/repos/$Repo/actions/runs/$runId/attempts/$attempt/jobs?per_page=100",
      '-H','Accept: application/vnd.github+json'
    )
    if ($response.reason) { return "unknown (deploy job list $($response.reason) for $runLink)" }
    $inventory = $response.value
    if ($inventory -isnot [Collections.IDictionary] -or -not (Test-DigestInteger $inventory.total_count 0) -or
        $inventory.jobs -isnot [array] -or $inventory.total_count -ne $inventory.jobs.Count -or
        $inventory.total_count -gt 100) {
      return "unknown (incomplete deploy job list for $runLink)"
    }
    $envJobs = @{}
    $jobIds = [Collections.Generic.HashSet[long]]::new()
    $executionCount = 0
    foreach ($job in $inventory.jobs) {
      if ($job -isnot [Collections.IDictionary] -or $job.name -isnot [string] -or [string]::IsNullOrWhiteSpace($job.name)) {
        return "unknown (invalid deploy job list for $runLink)"
      }
      if ($job.name -cnotin @('Deploy Staging','Deploy Production')) { continue }
      if ($envJobs.ContainsKey($job.name) -or -not (Test-DigestInteger $job.id) -or -not $jobIds.Add($job.id) -or
          -not (Test-DigestInteger $job.run_id) -or $job.run_id -ne $runId -or
          -not (Test-DigestInteger $job.run_attempt) -or $job.run_attempt -ne $attempt -or
          $job.head_sha -isnot [string] -or $job.head_sha -cne $run.headSha -or
          $job.status -isnot [string] -or $job.status -cne 'completed' -or
          $job.conclusion -isnot [string] -or $job.conclusion -cnotin $terminal -or
          $job.steps -isnot [array] -or
          ($job.conclusion -ceq 'success' -and $job.steps.Count -eq 0) -or
          ($job.conclusion -ceq 'skipped' -and $job.steps.Count -ne 0)) {
        return "unknown (invalid or ambiguous deploy job evidence for $runLink)"
      }
      $envJobs[$job.name] = $job
      if ($job.steps.Count -gt 0) {
        foreach ($step in $job.steps) {
          if ($step -isnot [Collections.IDictionary] -or $step.name -isnot [string] -or
              [string]::IsNullOrWhiteSpace($step.name)) {
            return "unknown (invalid deploy step evidence for $runLink)"
          }
        }
        $executionCount++
      }
    }
    if ($executionCount -eq 0) {
      if ($envJobs.Count -ne 2) { return "unknown (deploy jobs missing for $runLink)" }
      if ($run.conclusion -ceq 'success' -and $envJobs['Deploy Staging'].conclusion -ceq 'skipped' -and
          $envJobs['Deploy Production'].conclusion -ceq 'skipped') {
        $newer.Add("$runLink no deploy needed (both deploy jobs skipped)")
      } else {
        $newer.Add("$runLink no deploy jobs executed (workflow $($run.conclusion))")
      }
      continue
    }

    $jobs = foreach ($name in 'Deploy Staging','Deploy Production') {
      $job = $envJobs[$name]
      if ($null -eq $job) { "$name unknown (job missing)"; continue }
      $outcome = if ($job.steps.Count -eq 0 -and $job.conclusion -cne 'skipped') {
        "$($job.conclusion) before execution"
      } else { $job.conclusion }
      "[$name]($runUrl/job/$($job.id)): $outcome"
    }
    $text = "$runLink (workflow head $($run.headSha)): $($jobs -join '; ')"
    if ($newer.Count) { $text += "; newer: $($newer -join ', ')" }
    return $text
  }
  return "unknown (no completed executed deploy in the last $($runs.Count) main runs); $($newer -join ', ')"
}

function Get-DigestLaneText {
  try {
    . (Join-Path $PSScriptRoot 'dispatch-ownership.ps1')
    $census = Get-LiveDispatchOwnership -RuntimeRoot $PSScriptRoot -ContainerRoot (Split-Path -Parent $PSScriptRoot) -TempRoot ([IO.Path]::GetTempPath())
  } catch {
    return 'unknown (ownership census unavailable)'
  }
  $unknown = 'unknown (ownership census incomplete)'
  if ($census -isnot [pscustomobject] -or $census.health.status -isnot [string] -or
      $census.health.status -cne 'ok' -or $census.activeLanes -isnot [array] -or
      $census.health.diagnostics -isnot [array]) { return $unknown }
  foreach ($diagnostic in $census.health.diagnostics) {
    if ($diagnostic.code -isnot [string]) { return $unknown }
  }
  if ((Get-LaneHealthStatus $census.health.diagnostics) -cne 'ok') { return $unknown }
  $counts = $census.health.counts
  $unresolved = @('legacyLiveOwners', 'lingeringAttempts', 'rejected', 'probeFailures', 'truncated')
  foreach ($name in @('candidates', 'examined', 'active', 'inactive') + $unresolved) {
    $value = $counts.$name
    if (($value -isnot [int] -and $value -isnot [long]) -or $value -lt 0) { return $unknown }
    if ($name -cin $unresolved -and $value -ne 0) { return $unknown }
  }
  if ($counts.candidates -ne $counts.examined -or $counts.examined -ne ($counts.active + $counts.inactive) -or
      $counts.active -ne $census.activeLanes.Count) { return $unknown }
  $lanes = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($owner in $census.activeLanes) {
    if ($owner.lane -isnot [string] -or [string]::IsNullOrWhiteSpace($owner.lane) -or
        -not $lanes.Add($owner.lane)) { return $unknown }
  }
  return "$($counts.active) active"
}
function Get-DigestRecordedCost([string]$Path, [datetime]$UtcDay) {
  try {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return 'unknown (cost telemetry unavailable)' }
    $lines = @(Get-Content -LiteralPath $Path -Tail 5001 -ErrorAction Stop)
  } catch {
    return 'unknown (cost telemetry unavailable)'
  }
  if ($lines.Count -eq 5001) { return 'unknown (cost history exceeds 5,000 rows)' }

  $latestByTranscript = @{}
  foreach ($line in $lines) {
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    try { $row = ConvertFrom-Json -InputObject $line -AsHashtable -NoEnumerate -DateKind String -ErrorAction Stop }
    catch { return 'unknown (malformed cost history)' }
    if ($row -isnot [System.Collections.IDictionary] -or $row.transcript -isnot [string] -or
        [string]::IsNullOrWhiteSpace($row.transcript)) { continue }
    # Match the cost producer's final append per transcript, even across UTC days.
    $latestByTranscript[$row.transcript] = $row
  }

  $sourceLabels = [ordered]@{
    'stream-json' = 'stream-reported'
    'token-derived-short-exact' = 'token-derived estimate'
    'token-derived-long-upper-bound' = 'token-derived upper bound'
  }
  $usedSources = @{}
  $culture = [Globalization.CultureInfo]::InvariantCulture
  $subtotal = 0.0
  foreach ($row in $latestByTranscript.Values) {
    $instant = [datetimeoffset]::MinValue
    if ($row.ts -isnot [string] -or $row.ts -cnotmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,7})?(Z|[+-]\d{2}:\d{2})$' -or
        -not [datetimeoffset]::TryParse($row.ts, $culture, [Globalization.DateTimeStyles]::None, [ref]$instant) -or
        $instant.UtcDateTime.Date -ne $UtcDay) { continue }
    $source = $row.costSource
    if ($source -isnot [string] -or $source -cnotin $sourceLabels.Keys) { continue }
    $usd = $row.usd
    if ($usd -isnot [int] -and $usd -isnot [long] -and $usd -isnot [double] -and
        $usd -isnot [decimal] -and $usd -isnot [bigint]) { continue }
    $amount = [double]$usd
    if (-not [double]::IsFinite($amount) -or $amount -lt 0) { continue }
    $subtotal += $amount
    $usedSources[$source] = $true
  }
  if ($usedSources.Count -eq 0) { return 'unknown (no valid cost rows for UTC day)' }
  if (-not [double]::IsFinite($subtotal)) { return 'unknown (cost subtotal out of range)' }
  $labels = @($sourceLabels.Keys | Where-Object { $usedSources.ContainsKey($_) } | ForEach-Object { $sourceLabels[$_] })
  return "USD $($subtotal.ToString('N2', $culture)) ($($labels -join ', '))"
}
$observedAt=[datetime]::UtcNow
$queueText=Get-DigestQueueText
$deployText=Get-DigestDeployText
$laneText=Get-DigestLaneText
$recordedCost=Get-DigestRecordedCost $costPath $observedAt.Date
$stamp=$observedAt.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'",[Globalization.CultureInfo]::InvariantCulture)
$body=@(
  "**Cycle digest — $stamp**",'', '| | |','|---|---|',
  "| Merge queue | $queueText |",
  "| Lanes | $laneText |",
  "| Real deploy | $deployText |",
  '| Open breakers | unknown (no current breaker snapshot) |',
  '| Spend today | unknown (daily completeness unavailable) |',
  "| Recorded cost, partial | $recordedCost |",'',
  '**Open decisions:** unknown (no current decision snapshot).','',
  "**Waiting on Todd:** #$waitingIssue lists every packaged operator action.",'',
  '<sub>Generated by `.orchestrator/digest-publish.ps1` from native queue and deploy observations, live ownership and daily cost telemetry.</sub>'
) -join"`n"
if($DryRun){Write-Output $body;return}
$tmp=Join-Path ([IO.Path]::GetTempPath()) ('digest-'+[guid]::NewGuid().ToString('N')+'.md')
try{[IO.File]::WriteAllText($tmp,$body,[Text.UTF8Encoding]::new($false));$out=&$GhCommand issue comment $Tracking --repo $Repo --body-file $tmp 2>&1;if($LASTEXITCODE-ne0){throw "digest post failed: $out"};[ordered]@{ok=$true;tracking=$Tracking;ts=$stamp}|ConvertTo-Json -Compress}finally{Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue}
