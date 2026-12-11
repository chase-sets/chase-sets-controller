<# Render the generated controller digest from native delivery, ownership and advisory cost evidence. #>
[CmdletBinding()]
param(
  [Parameter(Mandatory)][int]$Tracking,
  [ValidatePattern('^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$')][string]$Repo='chase-sets/chase-sets',
  [switch]$DryRun,[string]$DispatchLog,[string]$CostLedger,[string]$GhCommand='gh',[string]$WaitingOnToddConfig,
  [Parameter(DontShow)][ValidateRange(1,60)][int]$GhReadTimeoutSeconds=15
)
$ErrorActionPreference='Stop'
# Keep DispatchLog as a compatible input; historical rows do not govern the render.
$costPath=if($CostLedger){$CostLedger}else{Join-Path $PSScriptRoot 'cost-ledger.jsonl'}
# Packaged operator actions are linked, never listed inline (SKILL.md §11, #9228).
$waitingPath=if($WaitingOnToddConfig){$WaitingOnToddConfig}else{Join-Path $PSScriptRoot 'waiting-on-todd.psd1'}
$waitingIssue=if(Test-Path -LiteralPath $waitingPath -PathType Leaf){(Import-PowerShellDataFile -LiteralPath $waitingPath).PinnedIssue}
if($waitingIssue -isnot [int] -or $waitingIssue -lt 1){throw "no pinned Waiting-on-Todd issue in $waitingPath"}
function Invoke-DigestGhJson([string[]]$Arguments) {
  if (-not $IsWindows) { return @{ reason = 'process containment unavailable on this host' } }
  $process = $null
  $job = $null
  $contained = $false
  $deadline = $null
  try {
    $command = Get-Command $GhCommand -CommandType Application,ExternalScript -ErrorAction Stop | Select-Object -First 1
    Import-Module (Join-Path $PSScriptRoot 'codex-launch-boundary.psm1') -Scope Local
    $job = [ChaseSets.Controller.CodexBoundaryNative]::CreateKillOnCloseJob()

    # This fixed gate cannot start gh before membership in the owned job is proven.
    $gate = {
      $ErrorActionPreference = 'Stop'
      [Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
      [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
      $line = [Console]::ReadLine()
      if ($null -eq $line) { exit 125 }
      $request = ConvertFrom-Json -InputObject $line
      $argv = [string[]]$request.argv
      $PSNativeCommandArgumentPassing = 'Standard'
      $LASTEXITCODE = 0
      & $request.executable @argv
      exit $LASTEXITCODE
    }
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($gate.ToString()))
    $start = [Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh.exe'))
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardInputEncoding = [Text.UTF8Encoding]::new($false)
    $start.StandardOutputEncoding = [Text.Encoding]::UTF8
    foreach ($arg in @('-NoLogo','-NoProfile','-NonInteractive','-EncodedCommand',$encoded)) { $start.ArgumentList.Add($arg) }
    $deadline = [Threading.CancellationTokenSource]::new($GhReadTimeoutSeconds * 1000)
    $process = [Diagnostics.Process]::Start($start)
    [ChaseSets.Controller.CodexBoundaryNative]::AssignProcess($job,$process.Id)
    $contained = $true
    $stdout = $process.StandardOutput.ReadToEndAsync($deadline.Token)
    $discard = $process.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null,8192,$deadline.Token)
    $payload = @{executable=$command.Source;argv=$Arguments} | ConvertTo-Json -Compress
    [void]$process.StandardInput.WriteLineAsync($payload).WaitAsync($deadline.Token).GetAwaiter().GetResult()
    [void]$process.StandardInput.FlushAsync($deadline.Token).GetAwaiter().GetResult()
    $process.StandardInput.Close()
    [void]$process.WaitForExitAsync($deadline.Token).GetAwaiter().GetResult()
    $raw = $stdout.WaitAsync($deadline.Token).GetAwaiter().GetResult()
    [void]$discard.WaitAsync($deadline.Token).GetAwaiter().GetResult()
    if ($process.ExitCode -ne 0) { return @{ reason = 'request failed' } }
  } catch {
    if ($deadline -and $deadline.IsCancellationRequested) { return @{ reason = 'request timed out' } }
    return @{ reason = 'request failed' }
  } finally {
    # Keep ownership until both pipes finish; the job still owns descendants
    # when the gate has already exited and no process-tree root can be walked.
    if ($job) { $job.Dispose() }
    if ($null -ne $process) {
      try {
        if (-not $contained -and -not $process.HasExited) { $process.Kill() }
        if (-not $process.WaitForExit(2000)) { Write-Warning 'digest GitHub read process did not exit after cleanup' }
      } catch {
        if (-not $process.HasExited) { Write-Warning 'digest GitHub read process cleanup not confirmed' }
      } finally {
        $process.StandardInput.Dispose()
        $process.StandardOutput.Dispose()
        $process.StandardError.Dispose()
        $process.Dispose()
      }
    }
    if ($deadline) { $deadline.Dispose() }
  }
  try {
    $value = ConvertFrom-Json -InputObject $raw -AsHashtable -NoEnumerate -DateKind String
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

function Get-DigestDeployJobs([long]$RunId,[long]$Attempt,[string]$Head,[string[]]$Terminal) {
  $response = Invoke-DigestGhJson @(
    'api',"/repos/$Repo/actions/runs/$RunId/attempts/$Attempt/jobs?per_page=100",
    '-H','Accept: application/vnd.github+json'
  )
  if ($response.reason) { return @{ reason = "deploy job list $($response.reason)" } }
  $inventory = $response.value
  if ($inventory -isnot [Collections.IDictionary] -or -not (Test-DigestInteger $inventory.total_count 0) -or
      $inventory.jobs -isnot [array] -or $inventory.total_count -ne $inventory.jobs.Count -or
      $inventory.total_count -gt 100) {
    return @{ reason = 'incomplete deploy job list' }
  }
  $mutationSteps = [ordered]@{
    'Deploy Staging' = 'Deploy staging Kubernetes release'
    'Deploy Production' = 'Deploy production Kubernetes release'
  }
  $envJobs = @{}
  $jobIds = [Collections.Generic.HashSet[long]]::new()
  $observedDeploy = $false
  $blockedMutation = $false
  foreach ($job in $inventory.jobs) {
    if ($job -isnot [Collections.IDictionary] -or $job.name -isnot [string] -or [string]::IsNullOrWhiteSpace($job.name)) {
      return @{ reason = 'invalid deploy job list' }
    }
    if ($job.name -cnotin $mutationSteps.Keys) { continue }
    if ($envJobs.ContainsKey($job.name) -or -not (Test-DigestInteger $job.id) -or -not $jobIds.Add($job.id) -or
        -not (Test-DigestInteger $job.run_id) -or $job.run_id -ne $RunId -or
        -not (Test-DigestInteger $job.run_attempt) -or $job.run_attempt -ne $Attempt -or
        $job.head_sha -isnot [string] -or $job.head_sha -cne $Head -or
        $job.status -isnot [string] -or $job.status -cne 'completed' -or
        $job.conclusion -isnot [string] -or $job.conclusion -cnotin $Terminal -or
        $job.steps -isnot [array] -or ($job.conclusion -ceq 'skipped' -and $job.steps.Count -ne 0)) {
      return @{ reason = 'invalid or ambiguous deploy job evidence' }
    }
    $outcome = $job.conclusion
    if ($job.conclusion -cne 'skipped') {
      $mutation = $null
      foreach ($step in $job.steps) {
        if ($step -isnot [Collections.IDictionary] -or $step.name -isnot [string] -or
            [string]::IsNullOrWhiteSpace($step.name)) { return @{ reason = 'invalid deploy step evidence' } }
        if ($step.name -cne $mutationSteps[$job.name]) { continue }
        if ($null -ne $mutation -or $step.status -isnot [string] -or $step.status -cne 'completed' -or
            $step.conclusion -isnot [string] -or $step.conclusion -cnotin $Terminal) {
          return @{ reason = 'invalid or ambiguous deploy mutation step' }
        }
        $mutation = $step
      }
      if ($null -eq $mutation) {
        if ($job.conclusion -ceq 'success') { return @{ reason = 'deploy mutation step missing' } }
        $outcome += ' (mutation not observed)'
        $blockedMutation = $true
      } elseif ($mutation.conclusion -ceq 'skipped') {
        if ($job.conclusion -ceq 'success') { $outcome = 'no deploy needed (mutation step skipped)' }
        else {
          $outcome += ' (mutation step skipped)'
          $blockedMutation = $true
        }
      } else {
        $observedDeploy = $true
        if ($mutation.conclusion -cne 'success' -and $mutation.conclusion -cne $job.conclusion) {
          $outcome = "$($mutation.conclusion) (mutation step; job $($job.conclusion))"
        }
      }
    }
    $envJobs[$job.name] = "[$($job.name)](https://github.com/$Repo/actions/runs/$RunId/job/$($job.id)): $outcome"
  }
  if (-not $observedDeploy -and $envJobs.Count -ne 2) { return @{ reason = 'deploy jobs missing' } }
  $rendered = foreach ($name in $mutationSteps.Keys) {
    if ($envJobs.ContainsKey($name)) { $envJobs[$name] } else { "$name unknown (job missing)" }
  }
  return @{ observed = $observedDeploy; blockedMutation = $blockedMutation; rendered = $rendered -join '; ' }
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

  $priorAttemptReads = 0
  foreach ($run in $runs) {
    $runId = $run.databaseId
    $runUrl = "https://github.com/$Repo/actions/runs/$runId"
    for ($attempt = $run.attempt; $attempt -ge 1; $attempt--) {
      $runLink = "[run $runId attempt $attempt]($runUrl/attempts/$attempt)"
      $conclusion = $run.conclusion
      if ($attempt -lt $run.attempt) {
        if ($priorAttemptReads -eq 4) { return "unknown (prior deploy attempt lookback exceeded at $runLink)" }
        $priorAttemptReads++
        $response = Invoke-DigestGhJson @('api',"/repos/$Repo/actions/runs/$runId/attempts/$attempt")
        if ($response.reason) { return "unknown (prior deploy attempt $($response.reason) for $runLink)" }
        $previous = $response.value
        if ($previous -isnot [Collections.IDictionary] -or
            -not (Test-DigestInteger $previous.id) -or $previous.id -ne $runId -or
            -not (Test-DigestInteger $previous.run_attempt) -or $previous.run_attempt -ne $attempt -or
            $previous.head_branch -isnot [string] -or $previous.head_branch -cne 'main' -or
            $previous.head_sha -isnot [string] -or $previous.head_sha -cne $run.headSha -or
            $previous.status -isnot [string] -or $previous.status -cne 'completed') {
          return "unknown (invalid prior deploy attempt identity for $runLink)"
        }
        $conclusion = $previous.conclusion
      } elseif ($run.status -cin $inFlight) {
        $newer.Add("$runLink in flight")
        continue
      }
      if ($conclusion -isnot [string] -or $conclusion -cnotin $terminal) {
        return "unknown (invalid workflow conclusion for $runLink)"
      }
      $jobs = Get-DigestDeployJobs $runId $attempt $run.headSha $terminal
      if ($jobs.reason) { return "unknown ($($jobs.reason) for $runLink)" }
      if (-not $jobs.observed) {
        if ($jobs.blockedMutation) {
          $newer.Add("$runLink no deploy mutation observed ($($jobs.rendered))")
        } elseif ($conclusion -ceq 'success') {
          $newer.Add("$runLink no deploy needed (both mutations skipped)")
        } else {
          $newer.Add("$runLink no deploy jobs executed (workflow $conclusion)")
        }
        continue
      }
      # Jobs expose the workflow head, not the release ref resolved by the workflow.
      $text = "$runLink (workflow head $($run.headSha); deployed commit unknown): $($jobs.rendered)"
      if ($newer.Count) { $text += "; newer: $($newer -join ', ')" }
      return $text
    }
  }
  return "unknown (no completed executed deploy in the last $($runs.Count) main runs); $($newer -join ', ')"
}

function Get-DigestLaneText {
  try {
    . (Join-Path $PSScriptRoot 'dispatch-ownership.ps1')
    $census = Get-LiveDispatchOwnership -RuntimeRoot $PSScriptRoot -ContainerRoot (Split-Path -Parent $PSScriptRoot) -TempRoot ([IO.Path]::GetTempPath()) `
      -DeadlineMs (Get-DispatchFleetCensusDeadlineMs) -IncludeAttachedProduct:($Repo -ieq 'chase-sets/chase-sets')
  } catch {
    return 'unknown (ownership census unavailable)'
  }
  $unknown = 'unknown (ownership census incomplete)'
  if ($census -isnot [pscustomobject] -or $census.health.status -isnot [string] -or
      $census.activeLanes -isnot [array] -or
      $census.health.diagnostics -isnot [array]) { return $unknown }
  $knownCodes = Get-LaneDiagnosticSeverityTable
  $blocking = [Collections.Generic.List[string]]::new()
  foreach ($diagnostic in $census.health.diagnostics) {
    if ($diagnostic.code -isnot [string]) { return $unknown }
    $code = $diagnostic.code
    if (-not $knownCodes.ContainsKey($code)) { $code = 'unclassified-diagnostic' }
    elseif ($knownCodes[$code] -ceq 'advisory') { continue }
    if ($blocking.Count -lt 3 -and -not $blocking.Contains($code)) { $blocking.Add($code) }
  }
  if ($blocking.Count) { return "unknown (ownership census incomplete: $($blocking -join ', '))" }
  if ($census.health.status -ceq 'partial') { return 'unknown (ownership census incomplete: partial status)' }
  if ($census.health.status -cne 'ok') { return $unknown }
  $counts = $census.health.counts
  $unresolved = @('legacyLiveOwners', 'lingeringAttempts', 'rejected', 'probeFailures', 'truncated')
  foreach ($name in @('candidates', 'examined', 'active', 'inactive') + $unresolved) {
    $value = $counts.$name
    if (($value -isnot [int] -and $value -isnot [long]) -or $value -lt 0) { return $unknown }
    if ($name -cin $unresolved -and $value -ne 0) { return "unknown (ownership census incomplete: $name)" }
  }
  if ($counts.candidates -ne $counts.examined -or $counts.examined -ne ($counts.active + $counts.inactive) -or
      $counts.active -ne $census.activeLanes.Count) { return $unknown }
  # The reducer rejects duplicate worktrees; separate attached worktrees may share a basename.
  $launches = [Collections.Generic.HashSet[guid]]::new()
  foreach ($owner in $census.activeLanes) {
    if ($owner.lane -isnot [string] -or [string]::IsNullOrWhiteSpace($owner.lane)) { return $unknown }
    $launchId = [guid]::Empty
    if ($owner.launchId -isnot [string] -or -not [guid]::TryParseExact($owner.launchId, 'D', [ref]$launchId) -or
        $launchId -eq [guid]::Empty) { return 'unknown (ownership census incomplete: invalid launch identity)' }
    if (-not $launches.Add($launchId)) { return 'unknown (ownership census incomplete: duplicate launch identity)' }
  }
  return "$($counts.active) active"
}

function ConvertFrom-DigestCostTimestamp($Value) {
  $instant = [datetimeoffset]::MinValue
  if ($Value -is [string] -and $Value -cmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,7})?(Z|[+-]\d{2}:\d{2})$' -and
      [datetimeoffset]::TryParse($Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$instant)) {
    return $instant.UtcDateTime
  }
}

function Get-DigestCostAmount($Value) {
  if ($Value -is [int] -or $Value -is [long] -or $Value -is [double] -or $Value -is [decimal] -or $Value -is [bigint]) {
    $amount = [double]$Value
    if ([double]::IsFinite($amount) -and $amount -ge 0) { return $amount }
  }
}

function Test-DigestComparableCost($Prior, $Latest) {
  if ($null -eq $Prior -or $Prior.costSource -cne $Latest.costSource -or
      $Latest.model -isnot [string] -or [string]::IsNullOrWhiteSpace($Latest.model) -or $Prior.model -cne $Latest.model) { return $false }
  foreach ($field in 'transcriptSeriesIdentity', 'dispatchBindingIdentity', 'routingPricingIdentity') {
    if ($Prior.$field -isnot [string] -or $Latest.$field -isnot [string] -or
        $Latest.$field -cnotmatch '\A[0-9a-f]{64}\z' -or $Prior.$field -cne $Latest.$field) { return $false }
  }
  # The producer also hashes JSON null when it cannot bind the transcript to a dispatch.
  if ($Latest.dispatchBindingIdentity -ceq '74234e98afe7498fb5daf1f36ac2d78acc339464f950703b8c019892f982b90b') { return $false }
  if (($Prior.bytes -isnot [int] -and $Prior.bytes -isnot [long]) -or $Prior.bytes -le 0 -or
      ($Latest.bytes -isnot [int] -and $Latest.bytes -isnot [long]) -or $Latest.bytes -lt $Prior.bytes) { return $false }
  $priorTime = ConvertFrom-DigestCostTimestamp $Prior.ts
  $latestTime = ConvertFrom-DigestCostTimestamp $Latest.ts
  if ($null -eq $priorTime -or $null -eq $latestTime -or $latestTime -lt $priorTime -or
      ($latestTime -eq $priorTime -and ($Latest.bytes -ne $Prior.bytes -or $Latest.usd -ne $Prior.usd))) { return $false }
  if ($Latest.costSource -ceq 'stream-json') { return $true }

  foreach ($field in 'billedPriceEffectiveUtc', 'pricingContextTier', 'pricingContextThresholdInputTokens') {
    if ($null -eq $Latest.$field -or $Prior.$field -cne $Latest.$field) { return $false }
  }
  if ($null -eq (ConvertFrom-DigestCostTimestamp $Latest.billedPriceEffectiveUtc)) { return $false }
  foreach ($field in 'billedPriceInPerM', 'billedPriceOutPerM') {
    $previousRate = Get-DigestCostAmount $Prior.$field
    $latestRate = Get-DigestCostAmount $Latest.$field
    if ($null -eq $previousRate -or $null -eq $latestRate -or $previousRate -ne $latestRate) { return $false }
  }
  foreach ($field in 'inputTokens', 'outputTokens', 'cachedInputTokens', 'cacheWriteInputTokens', 'reasoningOutputTokens') {
    $previousCount = $Prior.$field
    $latestCount = $Latest.$field
    if (($previousCount -isnot [int] -and $previousCount -isnot [long]) -or $previousCount -lt 0 -or
        ($latestCount -isnot [int] -and $latestCount -isnot [long]) -or $latestCount -lt $previousCount) { return $false }
  }
  # The price uses uncached input, so validate it separately from total input.
  $previousPlain = [decimal]$Prior.inputTokens - $Prior.cachedInputTokens - $Prior.cacheWriteInputTokens
  $latestPlain = [decimal]$Latest.inputTokens - $Latest.cachedInputTokens - $Latest.cacheWriteInputTokens
  return ($previousPlain -ge 0 -and $latestPlain -ge $previousPlain -and
    $Prior.reasoningOutputTokens -le $Prior.outputTokens -and $Latest.reasoningOutputTokens -le $Latest.outputTokens)
}

function Get-DigestRecordedCost([string]$Path, [datetime]$UtcDay) {
  $maxTailBytes = 16MB
  $maxDayBytes = 8MB
  $maxDayRows = 5000
  try {
    $filePath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $stream = [IO.File]::Open($filePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
      $length = $stream.Length
      if ($length -eq 0) { return 'unknown (no valid cost rows for UTC day)' }
      $clipped = $length -gt $maxTailBytes
      # Capture EOF before reading and include one byte before a clipped tail to find its first whole row.
      $count = [int][Math]::Min($length, ($maxTailBytes + 1))
      [void]$stream.Seek(($length - $count), [IO.SeekOrigin]::Begin)
      $bytes = [byte[]]::new($count)
      $stream.ReadExactly($bytes, 0, $count)
    } finally { $stream.Dispose() }
  } catch {
    return 'unknown (cost telemetry unavailable)'
  }
  if ($bytes[-1] -ne 10) { return 'unknown (unterminated cost history)' }

  $offset = 0
  if ($clipped) {
    $offset = [Array]::IndexOf($bytes, [byte]10) + 1
    if ($offset -eq $bytes.Length) { return 'unknown (no complete cost rows in bounded ledger tail)' }
  } elseif ($bytes.Length -ge 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191) { $offset = 3 }
  # Legacy timestamps are transcript times. Older dates do not terminate the
  # read: a backfill can supersede a current-day row.
  $utf8 = [Text.UTF8Encoding]::new($false, $true)
  $culture = [Globalization.CultureInfo]::InvariantCulture
  $latestByTranscript = @{}
  $priorByTranscript = @{}
  $recordedTranscripts = @{}
  $dayRows = 0
  $dayBytes = 0
  while ($offset -lt $bytes.Length) {
    $lf = [Array]::IndexOf($bytes, [byte]10, $offset)
    $rowBytes = $lf - $offset + 1
    try {
      $line = $utf8.GetString($bytes, $offset, ($rowBytes - 1))
      $offset = $lf + 1
      if ([string]::IsNullOrWhiteSpace($line)) { continue }
      $row = ConvertFrom-Json -InputObject $line -AsHashtable -NoEnumerate -DateKind String -ErrorAction Stop
    } catch { return 'unknown (malformed cost history)' }
    if ($row -isnot [System.Collections.IDictionary]) { continue }
    $recorded = $row.Contains('recordedAt')
    $instant = ConvertFrom-DigestCostTimestamp $(if ($recorded) { $row.recordedAt } else { $row.ts })
    if ($recorded -and $null -eq $instant) { return 'unknown (malformed recorded cost timestamp)' }
    $today = $null -ne $instant -and $instant.Date -eq $UtcDay
    if ($today) {
      $dayRows++
      $dayBytes += $rowBytes
      if ($dayRows -gt $maxDayRows) { return 'unknown (UTC-day cost exceeds 5,000 rows)' }
      if ($dayBytes -gt $maxDayBytes) { return 'unknown (UTC-day cost exceeds 8 MiB)' }
    }
    if ($row.transcript -isnot [string] -or [string]::IsNullOrWhiteSpace($row.transcript)) { continue }
    $key = $row.transcript
    if ($recorded) {
      # A backwards recording clock cannot establish a day boundary for this transcript.
      if ($recordedTranscripts.ContainsKey($key) -and $instant -lt $recordedTranscripts[$key]) {
        return 'unknown (nonmonotonic recorded cost timestamp)'
      }
      $recordedTranscripts[$key] = $instant
      if ($instant -lt $UtcDay) { $priorByTranscript[$key] = $row }
    } else {
      # A legacy writer cannot prove its recording day or replace a dated baseline.
      $priorByTranscript.Remove($key)
    }
    if ($today) { $latestByTranscript[$key] = $row }
    else { $latestByTranscript.Remove($key) }
  }

  $sourceLabels = [ordered]@{
    'stream-json' = 'stream-reported'
    'token-derived-short-exact' = 'token-derived estimate'
    'token-derived-long-upper-bound' = 'token-derived upper bound'
  }
  $usedSources = @{}
  $subtotal = 0.0
  $usedRecorded = $false
  $usedLegacy = $false
  $unprovable = $false
  $unchanged = $false
  foreach ($key in $latestByTranscript.Keys) {
    $row = $latestByTranscript[$key]
    $source = $row.costSource
    $amount = Get-DigestCostAmount $row.usd
    if ($row.Contains('recordedAt')) {
      $prior = $priorByTranscript[$key]
      $baseline = Get-DigestCostAmount $prior.usd
      if ($source -isnot [string] -or $source -cnotin $sourceLabels.Keys -or $null -eq $amount -or
          $null -eq $baseline -or -not (Test-DigestComparableCost $prior $row) -or
          $amount -lt $baseline -or ($amount -gt $baseline -and $row.bytes -le $prior.bytes)) {
        $unprovable = $true
        continue
      }
      if ($amount -eq $baseline) { $unchanged = $true; continue }
      $amount -= $baseline
      $usedRecorded = $true
    } else {
      if ($recordedTranscripts.ContainsKey($key)) { $unprovable = $true; continue }
      if ($source -isnot [string] -or $source -cnotin $sourceLabels.Keys -or $null -eq $amount) { continue }
      $usedLegacy = $true
    }
    $subtotal += $amount
    $usedSources[$source] = $true
  }
  if ($usedSources.Count -eq 0) {
    if ($unprovable) { return 'unknown (no comparable prior UTC-day cost baseline)' }
    if ($unchanged) { return 'unknown (no new recorded cost for UTC day)' }
    if ($clipped) { return 'unknown (no valid UTC-day cost rows in bounded ledger tail)' }
    return 'unknown (no valid cost rows for UTC day)'
  }
  if (-not [double]::IsFinite($subtotal)) { return 'unknown (cost subtotal out of range)' }
  $labels = @($sourceLabels.Keys | Where-Object { $usedSources.ContainsKey($_) } | ForEach-Object { $sourceLabels[$_] })
  $scope = if ($usedRecorded -and $usedLegacy) { '; net newly recorded changes and legacy transcript-date amounts' }
    elseif ($usedRecorded) { '; net newly recorded changes' } else { '' }
  if ($unprovable) { $scope += '; some changes not provable' }
  if ($clipped) { $scope += '; bounded ledger tail' }
  return "USD $($subtotal.ToString('N2', $culture)) ($($labels -join ', ')$scope)"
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
