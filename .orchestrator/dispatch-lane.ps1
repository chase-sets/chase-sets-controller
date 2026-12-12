<#
.SYNOPSIS
The one lane launcher (milestone-orchestrator SKILL.md §5). Every lane,
review, watchdog-target, and decision session launches through this script —
never through a hand-authored one-off run-*.ps1. Hand-rolled launchers
re-earned four known launch failures in one day (2026-07-22: nonexistent pwsh
path, missing --dangerously-skip-permissions on a decision lane, WSL path
blindness, codex shim launch). Each gotcha is encoded here exactly once, with
dispatch-lane.test.ps1 holding a negative control per gotcha. If a needed mode
is missing, extend this script and its test in the same cycle — do not fork a
copy.

Gotchas encoded (references/stall-gotchas.md):
- windows-start-process-codex-shim: only the native codex.exe is ever
  launched, never the codex.ps1/codex.cmd shim that command precedence
  returns first.
- codex-exec-stdin-hang: stdin always redirects from a finite, non-empty
  prompt file (EOF), never an open console handle.
- claude permission gate (stall 2026-07-22 #5899): claude lanes always carry
  --dangerously-skip-permissions; a gated lane wedges on the first gh/MCP call.
- claude-background-task-dies-on-session-exit: Claude lanes receive one
  foreground-only preamble, deny session-scoped orchestration tools, and reject
  nominal success when stream-json shows active or terminated background work.
- claude-foreground-gate-exceeds-tool-limit (#9712): every Claude child gets a
  one-hour foreground Bash/PowerShell envelope with background tasks disabled
  and no auto-background threshold; a Claude settings env block that would
  override it refuses the launch, its preparation and its dry run.
- wsl-watchdog-windows-path-blindness: the launch banner prints the
  /mnt/<drive>/ translation of the output file for lane-stall-watchdog.sh.
- double-dispatch clobber: refuses to reuse a non-empty output stem without
  -Force, so a live lane's log is never overwritten.
- review-provider-credential-inheritance: review lanes remove known provider
  credential variables, use empty per-launch doctl config roots, and pin
  KUBECONFIG to a nonexistent file before the harness child starts. GitHub
  authentication remains available.
- windows-posix-cli-shim-resolves-real-provider-binary: review isolation does
  not trust POSIX PATH order or shell `which`; an installed Windows doctl.exe
  that wins native resolution still receives no inherited DigitalOcean
  credential or default doctl config.

.PARAMETER NextWorkPath
Current next-work JSON file directly under the runtime .orchestrator/logs
directory. The file and all ancestors must be local and not reparse points.

.PARAMETER OutOfOrderReason
Use with -NextWorkPath and -OutOfOrderEvidence. Use program-continuation only
for an open product issue with no milestone and no entry in the ranked file.

.PARAMETER OutOfOrderEvidence
For program-continuation, supply the exact issue label program:<slug>, where
the slug is 1 to 48 lowercase ASCII letters, digits or hyphens.

.PARAMETER NextWorkUnavailable
Current nonzero next-work producer's captured stderr, paired with its failure
receipt directly under the runtime .orchestrator/logs directory, with no
reparse points.

.PARAMETER RepairPr
Open same-repository product PR to continue on its local head branch. Requires
-LaneRole implementation and the linked -Issue. This replaces ranked input,
not other dispatch guards. Commit any local edits before relaunch.

.EXAMPLE
./dispatch-lane.ps1 -Harness codex -Model gpt-6.1-sol -Effort high `
  -PromptFile .orchestrator/5899-repair.prompt.txt -Worktree lane-05 `
  -Label lane-05-5899-repair -LaneRole implementation -Row 4 -Placement provisional `
  -Issue 5899 -NextWorkPath .orchestrator/logs/next-work-20261211T0000000000000Z.json

.EXAMPLE
./dispatch-lane.ps1 -Harness claude -Model claude-sonnet-5-5 -Effort medium `
  -PromptFile .orchestrator/5915-implementation.prompt.txt -Worktree lane-08 `
  -Label lane-08-5915-implementation -LaneRole implementation -Row 3 -Placement override-Todd `
  -Issue 5915 -NextWorkPath .orchestrator/logs/next-work-20261211T0000000000000Z.json -DryRun

.EXAMPLE
./dispatch-lane.ps1 -Harness codex -Model gpt-6.1-sol -Effort high `
  -PromptFile .orchestrator/5962-review.prompt.txt -Worktree lane-03 `
  -Label lane-03-5962-review -LaneRole review

Omitting `-LaneRole` defaults to least-authority `review` without prompting.
Provider authority is inherited only when an implementation dispatch
explicitly selects `-LaneRole implementation`.
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory)][ValidateSet("codex", "claude")][string]$Harness,
  [string]$Model,
  [string]$Effort,
  # review (default): remove known provider credentials, isolate doctl config,
  # and disable kubectl's default kubeconfig fallback before the harness child
  # starts while retaining GitHub authentication.
  # implementation: explicitly inherit the launcher environment unchanged.
  [ValidateSet("implementation", "review", "planning", "decision")][string]$LaneRole = "review",
  [ValidateRange(1,[int]::MaxValue)][int]$Issue,
  [ValidateSet('product','controller')][string]$ReviewTarget = 'product',
  [ValidateRange(1,[int]::MaxValue)][int]$ControllerIssue,
  [ValidatePattern('^[a-f0-9]{40}$')][string]$ControllerHead,
  [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._:/-]{0,255}$')][string]$AuthorAttempt,
  [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._:/-]{0,255}$')][string]$ReviewerAttempt,
  [string]$AuthorModel,
  [ValidateSet('governing','shadow','advisory')][string]$ReviewAuthority,
  # Capacity attribution is per artifact. Independence is a fresh non-author
  # session, not a model-family exclusion. A controller review defaults to 'code';
  # an unnamed product review artifact keeps its history unknown (no flip).
  [ValidateSet('','brief','code')][string]$ReviewArtifact = '',
  [Parameter(Mandatory)][string]$PromptFile,
  # Lane worktree: a pool name like "lane-05" (resolved against the container
  # root) or an absolute directory path.
  [Parameter(Mandatory)][string]$Worktree,
  # Output stem: <Label>.jsonl / <Label>.err.log under .orchestrator/.
  [Parameter(Mandatory)][string]$Label,
  # Resolve, validate, and print the launch plan as JSON without launching.
  [switch]$DryRun,
  # Current product frontier directly under the runtime .orchestrator/logs.
  [string]$NextWorkPath,
  # Captured stderr from this cycle's observed nonzero next-work producer exit.
  [string]$NextWorkUnavailable,
  [string]$OutOfOrderReason,
  [string]$OutOfOrderEvidence,
  # Optional route inspection: run admission and the capacity resolver, print
  # JSON, and write no LKG cache, output, ledger row, snapshot or process.
  [switch]$PrepareRoute,
  # Fresh scaling only: bind the launch to the route evaluated by pacing.
  [ValidatePattern('\A[0-9a-f]{64}\z')][string]$ExpectedPacedRoute,
  # Permit reusing an existing non-empty output stem (e.g. an intentional
  # same-label resume after the prior process was confirmed dead).
  [switch]$Force,
  # Machine-local tuning, overridden for this launch only when supplied.
  [ValidateSet('Normal','BelowNormal','Idle')][string]$PriorityClass,
  # Testing override for the harness executable; production resolves it.
  [string]$ExecutablePath,
  # Testing override paired with -ExecutablePath; never used by dispatches.
  [Parameter(DontShow)][string[]]$TestArgumentList,
  # Isolated test seams. Production ownership and provider-temp roots are fixed.
  [Parameter(DontShow)][string]$TestRuntimeRoot,
  [Parameter(DontShow)][string]$TestTempRoot,
  # Closed product route: the tracked child is the fixed test:scripts
  # supervisor, never a caller-supplied command or payload.
  [Parameter(DontShow)][switch]$LongProductGate,
  [Parameter(DontShow)][string]$ResumeAdmissionObservedPath,
  [Parameter(DontShow)][string]$ResumeAdmissionContinuePath,
  [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._:/-]{0,255}$')][string]$SemanticAttemptId,
  [ValidateRange(0,3)][int]$WatchdogRelaunchCount = 0,
  [ValidatePattern('^$|^[a-f0-9-]{36}$')][string]$ResumeOfLaunchId = '',
  [string]$InterruptedIntegrationResumePath = '',
  [string]$ToddRouteOverride = '',
  [ValidateRange(0,15)][int]$Row = 0,
  [ValidatePattern('^(codex|claude)\.(primary|fallback)$')][string]$Slot,
  [ValidatePattern('^$|^(measured|provisional|reserve|override-[a-z0-9._-]+)$')][string]$Placement = '',
  [Parameter(DontShow)][ValidatePattern('^$|^[a-f0-9]{64}$')][string]$StartRequestIdentity = '',
  [Parameter(DontShow)][string]$StartAcknowledgementPath = '',
  [Parameter(DontShow)][string]$IntegrationTargetPath = '',
  [Parameter(DontShow)][string]$IntegrationAuthorityFixturePath = '',
  [Parameter(DontShow)][string]$IntegrationPreflightObservedPath = '',
  [Parameter(DontShow)][string]$IntegrationPreflightContinuePath = '',
  [Parameter(DontShow)][string]$OwedReleaseScanObservedPath = '',
  [Parameter(DontShow)][string]$OwedReleaseScanContinuePath = '',
  [Parameter(DontShow)][string]$RoutingStateRoot = '',
  [Parameter(DontShow)][string]$RoutingLkgPath = '',
  # Isolated test seam for the Claude managed-policy file root and its
  # registry Settings values; production reads the machine policy locations.
  [Parameter(DontShow)][string]$TestClaudeManagedPolicyRoot = '',
  [ValidateRange(1,[int]::MaxValue)][int]$RepairPr
)

$ErrorActionPreference = "Stop"

# Browser/computer-use access is currently bound to the interactive host
# session, not to detached CIM-launched lanes. Refuse before routing, census,
# ownership records or child start until a verified host probe supports lanes.
if ($Row -eq 6) {
  [Console]::Error.WriteLine('BROWSER_HOST_UNREACHABLE: browser/computer-use steps must run in the host session; host must run the browser steps itself')
  exit 73
}

function Get-LanePriority([string]$Path, [string]$Override) {
  if ($Override) { return @{ priorityClass=$Override; prioritySource='parameter' } }
  try {
    if (-not (Test-Path -LiteralPath $Path -ErrorAction Stop)) {
      return @{ priorityClass='BelowNormal'; prioritySource='default' }
    }
    $configuration = [IO.File]::ReadAllText($Path) | ConvertFrom-Json -NoEnumerate -ErrorAction Stop
    if ($configuration -isnot [System.Management.Automation.PSCustomObject] -or $configuration.schemaVersion -isnot [string] -or $configuration.schemaVersion -cne 'lane-priority/v1') {
      return @{ priorityClass='Normal'; prioritySource='fallback:schemaVersion' }
    }
    if ($configuration.priorityClass -isnot [string] -or $configuration.priorityClass -cnotin @('Normal','BelowNormal','Idle')) {
      return @{ priorityClass='Normal'; prioritySource='fallback:priorityClass' }
    }
    return @{ priorityClass=[string]$configuration.priorityClass; prioritySource='file' }
  } catch {
    return @{ priorityClass='Normal'; prioritySource='fallback:unreadable-or-invalid-json' }
  }
}

if ([bool]$StartRequestIdentity -ne [bool]$StartAcknowledgementPath) {
  throw 'dispatch-lane: start acknowledgement path and request identity must be supplied together'
}
if ($LongProductGate -and $LaneRole -cne 'implementation') {
  throw 'dispatch-lane: long product gate requires the implementation lane role'
}
if ($LongProductGate -and $TestArgumentList) {
  throw 'dispatch-lane: long product gate accepts no test command or payload'
}
if (($ResumeAdmissionObservedPath -or $ResumeAdmissionContinuePath) -and
    (-not $ExecutablePath -or -not $ResumeAdmissionObservedPath -or -not $ResumeAdmissionContinuePath)) { throw 'dispatch-lane: resume admission barrier requires paired isolated test paths and executable override' }
if ($ReviewArtifact -and $LaneRole -cne 'review') { throw 'dispatch-lane: -ReviewArtifact requires -LaneRole review' }
$container = Split-Path -Parent $PSScriptRoot
$nextWorkSupplied = $PSBoundParameters.ContainsKey('NextWorkPath')
$nextWorkFailed = $PSBoundParameters.ContainsKey('NextWorkUnavailable')
$repairPrRequested = $PSBoundParameters.ContainsKey('RepairPr')
$nextWorkRequested = $nextWorkSupplied -or $nextWorkFailed
$nextWorkOverride = @{}
foreach ($name in @('OutOfOrderReason','OutOfOrderEvidence')) {
  if ($PSBoundParameters.ContainsKey($name)) { $nextWorkOverride[$name] = $PSBoundParameters[$name] }
}
if ($nextWorkOverride.Count -gt 0 -and ($nextWorkOverride.Count -ne 2 -or -not $nextWorkSupplied -or $nextWorkFailed)) {
  throw 'NEXT_WORK_OVERRIDE_INVALID'
}
if ($repairPrRequested -and ($nextWorkRequested -or $LaneRole -cne 'implementation' -or
    $ReviewTarget -cne 'product' -or $Issue -lt 1 -or $LongProductGate -or $IntegrationTargetPath -or
    $InterruptedIntegrationResumePath -or $ResumeOfLaunchId -or $WatchdogRelaunchCount -gt 0)) {
  throw 'NEXT_WORK_PR_REPAIR_INVALID: use -RepairPr only for an ordinary product implementation with -Issue and without ranked or continuation inputs'
}
if (($nextWorkSupplied -and $nextWorkFailed) -or
    ($nextWorkSupplied -and [string]::IsNullOrWhiteSpace($NextWorkPath)) -or
    ($nextWorkFailed -and [string]::IsNullOrWhiteSpace($NextWorkUnavailable)) -or
    ($nextWorkRequested -and ($LaneRole -cne 'implementation' -or
    $ReviewTarget -cne 'product' -or $Issue -lt 1 -or $LongProductGate -or $IntegrationTargetPath -or
     $InterruptedIntegrationResumePath -or $ResumeOfLaunchId -or $WatchdogRelaunchCount -gt 0))) {
  throw 'NEXT_WORK_INVALID: supply the next-work evidence file directly under the runtime .orchestrator/logs directory, with no reparse points'
}
$rankedImplementation = $LaneRole -ceq 'implementation' -and $ReviewTarget -ceq 'product' -and
  -not ($LongProductGate -or $IntegrationTargetPath -or $InterruptedIntegrationResumePath)
$runtimeRoot = if ($TestRuntimeRoot) { [IO.Path]::GetFullPath($TestRuntimeRoot) } else { [IO.Path]::GetFullPath($PSScriptRoot) }
$tempRoot = if ($TestTempRoot) { [IO.Path]::GetFullPath($TestTempRoot) } else { [IO.Path]::GetFullPath([IO.Path]::GetTempPath()) }
if (($TestRuntimeRoot -or $TestTempRoot -or $TestClaudeManagedPolicyRoot) -and -not $ExecutablePath) {
  throw "dispatch-lane: isolated runtime roots require the testing-only -ExecutablePath override"
}
$watchdogContinuation = $false
if ($nextWorkRequested -or $rankedImplementation -or
    ($WatchdogRelaunchCount -gt 0 -and -not $InterruptedIntegrationResumePath)) {
  Import-Module (Join-Path $PSScriptRoot 'next-work-dispatch.psm1') -Force -DisableNameChecking
  if ($WatchdogRelaunchCount -gt 0 -and -not $InterruptedIntegrationResumePath) {
    if ($LaneRole -cne 'implementation') { throw 'NEXT_WORK_RELAUNCH_UNBOUND' }
    Assert-NextWorkWatchdogRelaunch $runtimeRoot $tempRoot $Label $Worktree $ResumeOfLaunchId $SemanticAttemptId `
      $WatchdogRelaunchCount $StartRequestIdentity $false
    $watchdogContinuation = $true
  }
  if ($rankedImplementation -and -not $watchdogContinuation -and -not $nextWorkRequested -and -not $repairPrRequested -and
      -not (Test-NextWorkControllerCheckout $container)) {
    if ($Issue -lt 1) { throw 'NEXT_WORK_ISSUE_REQUIRED' }
    throw 'NEXT_WORK_REQUIRED'
  }
}
if ($PrepareRoute -and ($IntegrationTargetPath -or $InterruptedIntegrationResumePath -or $StartRequestIdentity -or $ResumeAdmissionObservedPath -or $ResumeAdmissionContinuePath)) {
  throw 'dispatch-lane: -PrepareRoute prepares fresh dispatch routes only'
}
if ($PSBoundParameters.ContainsKey('ExpectedPacedRoute') -and
    ($PrepareRoute -or $IntegrationTargetPath -or $InterruptedIntegrationResumePath -or $StartRequestIdentity -or
     $ResumeOfLaunchId -or $WatchdogRelaunchCount -gt 0)) {
  throw 'dispatch-lane: -ExpectedPacedRoute applies only to a fresh launch'
}

. (Join-Path $PSScriptRoot 'routing-data.ps1') -Library -StateRoot $RoutingStateRoot -LkgPath $RoutingLkgPath

function Resolve-DispatchRouting {
  if ([bool]$Model -ne [bool]$Effort) { throw 'dispatch-lane: explicit -Model and -Effort must be supplied together' }
  # A paced or ranked route must pass admission before refreshing the cache.
  $readOnly = $PrepareRoute -or [bool]$ExpectedPacedRoute -or $nextWorkRequested -or $repairPrRequested
  if (-not $Model) {
    if ($Row -lt 1) { throw 'dispatch-lane: row-based selection requires -Row 1..15' }
    return Resolve-RoutingSelection -Row $Row -Harness $Harness -Slot $Slot -StateRoot $RoutingStateRoot -LkgPath $RoutingLkgPath -ReadOnly:$readOnly
  }
  return Resolve-RoutingSelection -Row $Row -Harness $Harness -Model $Model -Effort $Effort -StateRoot $RoutingStateRoot -LkgPath $RoutingLkgPath -ReadOnly:$readOnly
}

$routingExplicit = [bool]$Model

function Throw-DispatchAdmissionIdentityInconsistency {
  throw "dispatch-lane: admission refused because the target HEAD/index/worktree identity is inconsistent (admission-identity-inconsistency)"
}

function Invoke-DispatchAdmissionGit(
  [string]$CanonicalWorktree,
  [string[]]$Arguments,
  [string]$FailureDiagnostic
) {
  $output = @(& git -C $CanonicalWorktree @Arguments 2>$null)
  if ($LASTEXITCODE -ne 0) {
    throw $FailureDiagnostic
  }
  return @($output)
}

function Get-DispatchAdmissionIdentity([string]$CandidateWorktree) {
  $identityDiagnostic = "dispatch-lane: admission refused because the target HEAD/index/worktree identity is inconsistent (admission-identity-inconsistency)"
  $topLevelOutput = Invoke-DispatchAdmissionGit $CandidateWorktree @(
    "rev-parse", "--show-toplevel"
  ) $identityDiagnostic
  $topLevel = ($topLevelOutput -join "`n").Trim()
  $canonicalTopLevel = Get-DispatchCanonicalExistingPath $topLevel
  if ([string]::IsNullOrWhiteSpace($canonicalTopLevel)) {
    Throw-DispatchAdmissionIdentityInconsistency
  }

  $headOutput = Invoke-DispatchAdmissionGit $canonicalTopLevel @(
    "rev-parse", "--verify", "HEAD"
  ) $identityDiagnostic
  $head = ($headOutput -join "`n").Trim().ToLowerInvariant()
  if ($head -cnotmatch "^[a-f0-9]{40}$") {
    Throw-DispatchAdmissionIdentityInconsistency
  }

  $symbolicOutput = @(& git -C $canonicalTopLevel symbolic-ref --quiet HEAD 2>$null)
  $symbolicExit = $LASTEXITCODE
  if ($symbolicExit -eq 0) {
    $symbolicRef = ($symbolicOutput -join "`n").Trim()
    if ($symbolicRef -cnotmatch "^refs/heads/(.+)$") {
      Throw-DispatchAdmissionIdentityInconsistency
    }
    $branch = $Matches[1]
    $identityMode = "branch"
  } elseif ($symbolicExit -eq 1 -and @($symbolicOutput).Count -eq 0) {
    $symbolicRef = $null
    $branch = ""
    $identityMode = "immutable-head"
  } else {
    Throw-DispatchAdmissionIdentityInconsistency
  }

  [pscustomobject]@{
    CanonicalWorktree = $canonicalTopLevel
    Head = $head
    Branch = $branch
    SymbolicRef = $symbolicRef
    IdentityMode = $identityMode
  }
}

function Assert-DispatchAdmissionClean([string]$CanonicalWorktree) {
  $cleanlinessDiagnostic = "dispatch-lane: admission refused because the target worktree is not clean (admission-unclean-worktree); commit and relaunch"
  $statusOutput = @(
    & git --no-optional-locks -C $CanonicalWorktree status --porcelain=v1 --untracked-files=normal 2>$null
  )
  if ($LASTEXITCODE -ne 0 -or @($statusOutput).Count -ne 0) {
    throw $cleanlinessDiagnostic
  }
}

function Get-DispatchAdmissionWorktreeRows(
  [string]$CanonicalWorktree,
  [string]$FailureDiagnostic
) {
  $tableOutput = Invoke-DispatchAdmissionGit $CanonicalWorktree @(
    "worktree", "list", "--porcelain"
  ) $FailureDiagnostic
  $rows = @()
  $row = $null
  foreach ($line in @($tableOutput) + @("")) {
    if ($line -like "worktree *") {
      if ($null -ne $row) { $rows += [pscustomobject]$row }
      $row = [ordered]@{
        Path = $line.Substring("worktree ".Length)
        BranchRef = $null
        Detached = $false
        Prunable = $false
      }
    } elseif ($null -ne $row -and $line -like "branch *") {
      $row.BranchRef = $line.Substring("branch ".Length)
    } elseif ($null -ne $row -and $line -ceq "detached") {
      $row.Detached = $true
    } elseif ($null -ne $row -and $line -like "prunable*") {
      $row.Prunable = $true
    }
  }
  if ($null -ne $row) { $rows += [pscustomobject]$row }
  return @($rows)
}

# Directory.Exists and File.Exists are also false for an existing path that
# cannot be read (access denied, I/O error), so they cannot prove absence
# (#218). Absence is proven only when the nearest existing ancestor lists
# successfully and does not contain the next path component; any listing error
# leaves the row unproven, and the caller stays strict.
function Test-DispatchAdmissionPathAbsent(
  [string]$Path,
  [scriptblock]$ListEntries = { param($Directory) [IO.Directory]::EnumerateFileSystemEntries($Directory) }
) {
  try {
    $child = [IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
    $parent = [IO.Path]::GetDirectoryName($child)
    while ($parent) {
      try {
        $leaf = [IO.Path]::GetFileName($child)
        foreach ($entry in @(& $ListEntries $parent)) {
          if ([string]::Equals([IO.Path]::GetFileName(([string]$entry).TrimEnd('\', '/')), $leaf, [StringComparison]::OrdinalIgnoreCase)) { return $false }
        }
        return $true
      } catch [IO.DirectoryNotFoundException] {
        $child = $parent
        $parent = [IO.Path]::GetDirectoryName($child)
      }
    }
    return $false
  } catch {
    return $false
  }
}

function Get-DispatchAdmissionNativeBranch(
  [pscustomobject]$Row,
  [string]$RequestedBranch
) {
  try {
    return Get-DispatchRebaseBranch $Row.Path -RequestedBranch $RequestedBranch
  } catch {
    # A registered detached row whose directory is proven absent after the
    # failed probe (pruned, removed by cleanup, or vanished mid-probe) holds no
    # worktree and is not a claimant. Git still refuses to attach a branch that
    # a prunable row records as rebasing (find_shared_symref). An existing or
    # unprovable path keeps the strict native-operation error.
    if (Test-DispatchAdmissionPathAbsent ([string]$Row.Path)) { return $null }
    throw
  }
}

function Assert-DispatchAdmissionExclusiveBranchAttachment(
  [pscustomobject]$Identity
) {
  $occupancyDiagnostic = "dispatch-lane: admission refused because exclusive branch attachment could not be proven (admission-branch-occupancy)"
  $rows = @(Get-DispatchAdmissionWorktreeRows $Identity.CanonicalWorktree $occupancyDiagnostic)
  $requestedBranch = if ($integrationResume) { $integrationResume.obligation.branch } else { $Identity.Branch }
  foreach ($row in @($rows | Where-Object { $_.Detached })) {
    $nativeBranch = Get-DispatchAdmissionNativeBranch $row $requestedBranch
    if ($nativeBranch -and $Identity.IdentityMode -ceq 'branch' -and $nativeBranch -ceq $Identity.Branch -and
        -not (Test-DispatchSameCanonicalPath $row.Path $Identity.CanonicalWorktree)) {
      throw 'dispatch-lane: admission-branch-occupancy: original branch is in native rebase in another worktree'
    }
  }
  $targetRows = @()
  foreach ($row in $rows) {
    $rowCanonical = Get-DispatchCanonicalExistingPath $row.Path
    if (-not [string]::IsNullOrWhiteSpace($rowCanonical) -and
        (Test-DispatchSameCanonicalPath $rowCanonical $Identity.CanonicalWorktree)) {
      $targetRows += $row
    }
  }
  if ($targetRows.Count -ne 1) {
    Throw-DispatchAdmissionIdentityInconsistency
  }

  $targetRow = $targetRows[0]
  if ($Identity.IdentityMode -ceq "branch") {
    if ($targetRow.Detached -or $targetRow.BranchRef -cne $Identity.SymbolicRef) {
      Throw-DispatchAdmissionIdentityInconsistency
    }
    foreach ($row in @($rows | Where-Object {
      $_.BranchRef -ceq $Identity.SymbolicRef
    })) {
      $rowCanonical = Get-DispatchCanonicalExistingPath $row.Path
      if ([string]::IsNullOrWhiteSpace($rowCanonical)) {
        throw $occupancyDiagnostic
      }
      if (-not (Test-DispatchSameCanonicalPath $rowCanonical $Identity.CanonicalWorktree)) {
        throw "dispatch-lane: admission refused because branch '$($Identity.Branch)' is attached to another worktree (admission-branch-occupancy): $rowCanonical"
      }
    }
  } elseif (-not $targetRow.Detached -or
      -not [string]::IsNullOrWhiteSpace([string]$targetRow.BranchRef)) {
    Throw-DispatchAdmissionIdentityInconsistency
  }
}

function Assert-DispatchAdmissionIdentityConsistent(
  [pscustomobject]$Before,
  [pscustomobject]$After
) {
  if (-not (Test-DispatchSameCanonicalPath $Before.CanonicalWorktree $After.CanonicalWorktree) -or
      $Before.Head -cne $After.Head -or
      $Before.Branch -cne $After.Branch -or
      $Before.SymbolicRef -cne $After.SymbolicRef -or
      $Before.IdentityMode -cne $After.IdentityMode) {
    Throw-DispatchAdmissionIdentityInconsistency
  }
  if ($After.IdentityMode -ceq "branch") {
    $identityDiagnostic = "dispatch-lane: admission refused because the target HEAD/index/worktree identity is inconsistent (admission-identity-inconsistency)"
    $tipOutput = Invoke-DispatchAdmissionGit $After.CanonicalWorktree @(
      "rev-parse", "--verify", "$($After.SymbolicRef)^{commit}"
    ) $identityDiagnostic
    $tip = ($tipOutput -join "`n").Trim().ToLowerInvariant()
    if ($tip -cne $After.Head) {
      Throw-DispatchAdmissionIdentityInconsistency
    }
  }
}

function Assert-DispatchInterruptedVacancy {
  if (-not (Test-FleetAdmissionRecordExact (Get-ValidatedFleetAdmissionRecord $runtimeRoot) $resumeAdmission.record)) { throw 'INTEGRATION_RESUME_ADMISSION: owner changed' }
  $census = Get-LiveDispatchOwnership -RuntimeRoot $runtimeRoot -TempRoot $tempRoot -ContainerRoot (Split-Path -Parent $worktreeResolved)
  $counts = $census.health.counts
  if ($census.health.status -cne 'ok' -or $counts.candidates -ne $counts.examined -or $counts.truncated -ne 0 -or $counts.rejected -ne 0 -or $counts.probeFailures -ne 0 -or $counts.legacyLiveOwners -ne 0) { throw 'INTEGRATION_RESUME_OWNER: canonical inventory incomplete' }
  foreach ($owner in $census.activeLanes) {
    if ($owner.branch -ceq $integrationResume.obligation.branch -or (Test-DispatchSameCanonicalPath $owner.worktree $worktreeResolved)) { throw 'INTEGRATION_RESUME_OWNER: rival owner' }
  }
  foreach ($file in @(Get-ChildItem -LiteralPath $runtimeRoot -Filter 'dispatch-launch-*.json' -File)) {
    $record = Get-ValidatedDispatchOwnershipRecord $file.FullName $runtimeRoot $tempRoot
    if (-not $record) { throw 'INTEGRATION_RESUME_OWNER: unreadable claimant record' }
    if (@($census.activeLanes | Where-Object { $_.launchId -ceq $record.launchId }).Count -eq 1) { continue }
    if ($record.branch -ceq $integrationResume.obligation.branch -or (Test-DispatchSamePath $record.worktree $worktreeResolved)) {
      # A dead child does not make a surviving wrapper a vacant writer. The
      # general reducer uses child liveness; interrupted admission also checks
      # every matching wrapper and retained possible descendant explicitly.
      if ($record.state -ceq 'launching') { throw 'INTEGRATION_RESUME_OWNER: unpublished or live claimant' }
      Assert-InterruptedIntegrationTreeDead $record
    }
  }
  foreach ($file in @(Get-ChildItem -LiteralPath $runtimeRoot -Filter 'watchdog-lane-*.json' -File)) {
    $prior = Read-RebaseJson $file.FullName
    if ($prior.branch -ceq $integrationResume.obligation.branch -or (Test-DispatchSamePath $prior.worktree $worktreeResolved)) {
      Assert-InterruptedIntegrationTreeDead $prior
    }
  }
  $rows = @(Get-DispatchAdmissionWorktreeRows $worktreeResolved 'INTEGRATION_RESUME_OWNER: worktree inventory unknown')
  $targetCount = 0
  foreach ($row in $rows) {
    $canonical = Get-DispatchCanonicalExistingPath $row.Path
    if (-not $canonical) { throw 'INTEGRATION_RESUME_OWNER: worktree inventory incomplete' }
    if (Test-DispatchSameCanonicalPath $canonical $worktreeResolved) { $targetCount++; continue }
    $branchRef = $row.BranchRef
    if ($row.Detached) { $native = Get-DispatchRebaseBranch $canonical -RequestedBranch $integrationResume.obligation.branch; if ($native) { $branchRef = "refs/heads/$native" } }
    if ($branchRef -ceq "refs/heads/$($integrationResume.obligation.branch)") { throw 'INTEGRATION_RESUME_OWNER: competing logical branch' }
  }
  if ($targetCount -ne 1) { throw 'INTEGRATION_RESUME_OWNER: canonical target missing or duplicated' }
}

# Legacy explicit role/placement contracts remain caller-owned. Automatic
# selection closes the policy route against the watchdog envelope before any
# launch. Automatic policy placements are normalized into the watchdog
# envelope; an otherwise-unwatchable placement is refused.
if ($routingExplicit) {
if ($Placement -ceq 'reserve') {
  throw 'ROUTING_PLACEMENT_UNSUPERVISED: reserve is a policy source value, not a runtime placement'
}
if ($Model -cin @('gpt-6.1-sol', 'gpt-6-luna', 'claude-opus-5-5') -and $Placement -ceq 'measured') {
  throw 'dispatch-lane: successor placement is provisional until an independently reviewed routing rebalance'
}
# Integration requests have a stricter closed author contract below, which owns
# their refusal diagnostics; neither integration path admits Sonnet.
if ($Model -ceq 'claude-sonnet-5-5' -and -not $IntegrationTargetPath -and -not $InterruptedIntegrationResumePath) {
  # Row 0 is the review/planning/decision envelope, not an implementation routing row.
  # Review contracts still own authority; this quota never admits a reviewer.
  if ($LaneRole -eq 'review' -and ($Row -in @(11, 12) -or $ReviewTarget -eq 'controller')) {
    throw 'dispatch-lane: Sonnet 5.5 is not an admitted row-11/12 or controller reviewer'
  }
  if ($LaneRole -eq 'implementation' -and $Row -notin @(3, 10, 13)) {
    throw "dispatch-lane: Sonnet 5.5 is admitted only on rows 3, 10 and 13; row $Row is not a Sonnet row"
  }
  $sonnetQuota = $LaneRole -eq 'implementation' -and $Row -in @(3, 13) -and $Effort -ceq 'high'
  $sonnetPlacement = if ($sonnetQuota) { 'provisional' } else { 'override-Todd' }
  if ($Placement -cne $sonnetPlacement) {
    throw "dispatch-lane: Sonnet 5.5 successor placement is $sonnetPlacement for this route until measured"
  }
  if ($LaneRole -eq 'implementation' -and -not ($sonnetQuota -or
      ($Row -in @(3, 13) -and $Effort -ceq 'medium') -or ($Row -eq 10 -and $Effort -ceq 'high'))) {
    throw 'dispatch-lane: Sonnet 5.5 implementation requires rows 3/13 medium conditional or high quota, or row-10 high fallback'
  }
}
}
if ($Label -cnotmatch "^[A-Za-z0-9][A-Za-z0-9._-]{0,199}$") {
  throw "dispatch-lane: label must be a safe 1-200 character output stem"
}

. (Join-Path $PSScriptRoot "dispatch-ownership.ps1")
. (Join-Path $PSScriptRoot 'integration-dispatch-contract.ps1')
Import-Module (Join-Path $PSScriptRoot 'landed-integration-evidence.psm1') -Force -DisableNameChecking
$integrationTarget = $null
if ($IntegrationTargetPath) {
  $integrationTarget = Read-RebaseJson $IntegrationTargetPath
  Assert-IntegrationRequest $integrationTarget
  Assert-IntegrationAuthor $Harness $Model $Effort $Row $Placement # INTEGRATION_GUARD_ROUTE
  if ($LaneRole -cne 'implementation' -or $integrationTarget.label -cne $Label -or
      $integrationTarget.requestIdentity -cne $StartRequestIdentity -or
      -not (Test-DispatchSamePath $integrationTarget.worktree $Worktree)) { throw 'INTEGRATION_REQUEST_MISMATCH' }
}
$dispatchRouting = Resolve-DispatchRouting
$Model = [string]$dispatchRouting.model
$Effort = [string]$dispatchRouting.effort
$Harness = [string]$dispatchRouting.harness
if (-not $routingExplicit) {
  $automaticPolicyPlacement = if ([string]$dispatchRouting.placement -ceq 'reserve') { 'override-Todd' } else { [string]$dispatchRouting.placement }
  if ($Placement -and $Placement -cne $automaticPolicyPlacement) { throw 'ROUTING_PLACEMENT_MISMATCH: automatic selection owns policy placement' }
  # Policy files use `reserve` for a slot that is still Todd-authorized. The
  # runtime envelope deliberately has no `reserve` placement, so translate it
  # once at the automatic route boundary and log the admitted placement.
  $Placement = $automaticPolicyPlacement
  $automaticPlacementInvalid = if ($LaneRole -eq 'implementation') {
    # override-Todd here is only ever the selected slot's own (or mapped
    # reserve) placement, which the watchdog admits for that same slot.
    ($Placement -cnotmatch '^(measured|provisional|override-Todd|override-[a-z0-9._-]+)$') -or
    ($dispatchRouting.family -ceq 'sonnet' -and $Placement -cne $(if ($dispatchRouting.row -in @(3,13) -and $dispatchRouting.effort -ceq 'high') { 'provisional' } else { 'override-Todd' }))
  } else { $Placement -notmatch '^(measured|provisional|override-[a-z0-9._-]+)$' }
  if ($automaticPlacementInvalid) {
    throw 'ROUTING_PLACEMENT_UNSUPERVISED: automatic policy placement is not admitted by the watchdog'
  }
  $dispatchRouting.placement = $Placement
}
if ([string]::IsNullOrWhiteSpace($Placement) -and $dispatchRouting.placement) { $Placement = [string]$dispatchRouting.placement }
if ($LaneRole -eq 'implementation' -and ($Row -lt 1 -or [string]::IsNullOrWhiteSpace($Placement))) {
  throw 'dispatch-lane: implementation dispatch requires exact -Row and -Placement routing provenance'
}
. (Join-Path $PSScriptRoot "dispatch-claude-stream-audit.ps1"); Import-Module (Join-Path $PSScriptRoot "fleet-exclusive-admission.psm1") -Force -DisableNameChecking
$lanePriority = Get-LanePriority (Join-Path $runtimeRoot 'lane-priority.json') $PriorityClass
if ($integrationTarget -and (-not (Test-DispatchSamePath $integrationTarget.runtimeRoot $runtimeRoot) -or
    -not (Test-DispatchSamePath $IntegrationTargetPath (Join-Path $runtimeRoot "integration-request-$Label.json")) -or
    -not (Test-DispatchSamePath $PromptFile (Join-Path $runtimeRoot "$Label.prompt.txt")))) { throw 'INTEGRATION_REQUEST_PATH_MISMATCH' }
$startAcknowledgementFull = $null
if ($StartAcknowledgementPath) {
  $startAcknowledgementFull = [IO.Path]::GetFullPath($StartAcknowledgementPath)
  if (-not [string]::Equals((Split-Path -Parent $startAcknowledgementFull).TrimEnd('\','/'), $runtimeRoot.TrimEnd('\','/'), [StringComparison]::OrdinalIgnoreCase) -or
      (Split-Path -Leaf $startAcknowledgementFull) -cne "dispatch-start-$StartRequestIdentity.json") {
    throw 'dispatch-lane: start acknowledgement must be an exact runtime-root dispatch-start identity path'
  }
}
foreach ($testRoot in @($runtimeRoot, $tempRoot)) {
  if (-not (Test-Path -LiteralPath $testRoot -PathType Container)) {
    throw "dispatch-lane: runtime root does not exist: $testRoot"
  }
}
$nextWorkSelection = $null
if ($nextWorkRequested -or $repairPrRequested) {
  $readNextWorkCensus = {
    Get-LiveDispatchOwnership -RuntimeRoot $runtimeRoot -TempRoot $tempRoot -ContainerRoot $container `
      -DeadlineMs (Get-DispatchFleetCensusDeadlineMs) -ProductCensus -IncludeAttachedProduct
  }
}
if ($nextWorkRequested) {
  $nextWorkSelection = if ($nextWorkFailed) {
    Resolve-NextWorkUnavailableSelection -Path $NextWorkUnavailable -RuntimeRoot $runtimeRoot -Issue $Issue -ReadCensus $readNextWorkCensus
  } else {
    Resolve-NextWorkDispatchSelection -Path $NextWorkPath -Issue $Issue -HistoryPath (Join-Path $runtimeRoot 'dispatch-log.jsonl') @nextWorkOverride -ReadCensus $readNextWorkCensus
  }
}
$providerCredentialNames = @(
  "DIGITALOCEAN_ACCESS_TOKEN",
  "DIGITALOCEAN_TOKEN",
  "DIGITALOCEAN_CONTEXT",
  "TF_VAR_digitalocean_token",
  "DIGITALOCEAN_SPACES_ACCESS_KEY",
  "DIGITALOCEAN_SPACES_SECRET",
  "SPACES_ACCESS_ID",
  "SPACES_SECRET_KEY",
  "SPACES_ACCESS_KEY_ID",
  "SPACES_SECRET_ACCESS_KEY",
  "AWS_ACCESS_KEY_ID",
  "AWS_SECRET_ACCESS_KEY",
  "AWS_SESSION_TOKEN",
  "AWS_PROFILE",
  "AWS_SHARED_CREDENTIALS_FILE",
  "RELEASE_EVIDENCE_SPACES_ACCESS_ID",
  "RELEASE_EVIDENCE_SPACES_SECRET_KEY"
)
$githubCredentialNames = @(
  "GH_TOKEN",
  "GITHUB_TOKEN",
  "GITHUB_API_TOKEN",
  "GH_ENTERPRISE_TOKEN",
  "GITHUB_ENTERPRISE_TOKEN"
)
# Lane transcripts show the bulk of context spent on unbounded reads: whole
# runtime transcripts and ledgers, directory inventories of the runtime root,
# complete hosted CI logs and repeated tail/status polls. Each such output is
# re-read on every later model request of the lane. The contract bounds
# retrieval without changing what evidence exists or what a role may mutate.
$boundedRetrievalPreamble = "Bounded retrieval contract: prefer exact named paths and bounded line ranges. Scope searches and inventories to the needed paths and patterns, and bound displayed output with -First/-Tail, line-width limits or selected fields. This bounds output, not necessary caller discovery, exact ownership/history checks or complete evidence inspection; inspect all required evidence in bounded slices. Fetch hosted CI logs to a file, then search that file. Keep polls short, bounded and in the foreground; when waiting is necessary, repeat short bounded foreground calls and let each return. Complete evidence stays on disk; cite paths and exact lines rather than dumping raw output. Heavy-verifier, harness, role and review contracts remain authoritative.`r`n`r`n"
$claudeDisallowedTools = @("Monitor", "ScheduleWakeup", "CronCreate", "CronDelete", "CronList")
$claudeForegroundPreamble = "Claude foreground-only execution contract: keep every terminal gate and poll in this turn's foreground and bounded. This launch gives Bash and PowerShell a one-hour foreground envelope with background tasks disabled; the hour is a harness bound, not a gate budget. Never set a tool timeout parameter, a shell timeout wrapper, or any kill timer on a finite gate or test: run it in the foreground and let the launch's foreground envelope be its only bound. Narrow reads and polls before calling them so each call is short and bounded; never rely on the hour for them. Do not use Monitor, ScheduleWakeup, any Cron tool (CronCreate, CronDelete, or CronList), run_in_background, long --watch commands, or long sleep/poll loops. When waiting is necessary, use repeated short bounded foreground calls, let each call return, and do not report delivery complete until all terminal work is finished. A call that expires, or whose task is killed or stopped, forfeits this session's acceptance and leaves its work incomplete: report it incomplete to the host with its evidence; do not recover and finish it, retry it automatically, or report PASS. A forfeit caused by a timeout you set yourself or by host load is a non-model failure: the host reruns it on the same configuration and never escalates it.`r`n`r`n"
# claude-foreground-gate-exceeds-tool-limit (#9712): Claude Code moves a
# Bash/PowerShell call that outlives its tool timeout (default 120 s, maximum
# 600 s) to the background, and stopping it loses the gate. Every Claude child,
# whatever its role or model alias, gets a one-hour default and maximum for
# both tools, background tasks disabled, and no inherited auto-background
# threshold ($null removes it). The hour is a harness bound, not a measured
# gate duration or a product budget; Codex children are untouched.
$claudeForegroundEnvironment = [ordered]@{
  BASH_DEFAULT_TIMEOUT_MS = "3600000"
  BASH_MAX_TIMEOUT_MS = "3600000"
  CLAUDE_CODE_DISABLE_BACKGROUND_TASKS = "1"
  CLAUDE_CODE_AUTO_BACKGROUND_TIMEOUT_MS = $null
}
# Claude applies settings `env` over its process environment: global config,
# then user, project and local settings, managed policy last. Read those
# sources (never write them) and name every value that would undo the policy.
# Values are not echoed. Unreadable JSON cannot be proven harmless and refuses.
function Get-ClaudeForegroundSettingsConflicts([string]$WorktreePath) {
  $userHome = if ($env:USERPROFILE) { $env:USERPROFILE } else { [Environment]::GetFolderPath("UserProfile") }
  $configHome = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path $userHome ".claude" }
  $globalHome = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { $userHome }
  $managedRoot = if ($TestClaudeManagedPolicyRoot) { $TestClaudeManagedPolicyRoot } else { "C:\Program Files\ClaudeCode" }
  $sources = [Collections.Generic.List[object]]::new()
  foreach ($file in @(
      @("global-config", (Join-Path $configHome ".config.json")),
      @("global-config", (Join-Path $globalHome ".claude.json")),
      @("user", (Join-Path $configHome "settings.json")),
      @("project", (Join-Path $WorktreePath ".claude/settings.json")),
      @("local", (Join-Path $WorktreePath ".claude/settings.local.json")),
      @("managed-policy", (Join-Path $configHome "remote-settings.json")),
      @("managed-policy", (Join-Path $managedRoot "managed-settings.json")))) {
    $sources.Add([pscustomobject]@{ source = $file[0]; location = [IO.Path]::GetFullPath($file[1]); registry = $null })
  }
  # Exactly the drop-ins Claude 2.1.299 loads: an ordinal ".json" suffix, no
  # leading ".", whatever the file attributes (-Force keeps hidden files).
  $dropIns = Join-Path $managedRoot "managed-settings.d"
  if (Test-Path -LiteralPath $dropIns -PathType Container) {
    foreach ($dropIn in @(Get-ChildItem -LiteralPath $dropIns -File -Force | Where-Object {
          $_.Name.EndsWith(".json", [StringComparison]::Ordinal) -and -not $_.Name.StartsWith(".", [StringComparison]::Ordinal) } | Sort-Object Name)) {
      $sources.Add([pscustomobject]@{ source = "managed-policy"; location = $dropIn.FullName; registry = $null })
    }
  }
  foreach ($hive in @("HKLM", "HKCU")) {
    $sources.Add($(if ($TestClaudeManagedPolicyRoot) {
      [pscustomobject]@{ source = "managed-policy"; location = [IO.Path]::GetFullPath((Join-Path $managedRoot "$hive.Settings.json")); registry = $null }
    } else {
      [pscustomobject]@{ source = "managed-policy"; location = "${hive}:\SOFTWARE\Policies\ClaudeCode\Settings"; registry = "${hive}:\SOFTWARE\Policies\ClaudeCode" }
    }))
  }
  $conflicts = [Collections.Generic.List[string]]::new()
  foreach ($source in $sources) {
    $settings = $null
    $parsed = $false
    # A live Claude session may be rewriting its config; re-read briefly
    # before treating unparseable bytes as a refusal.
    for ($attempt = 1; $attempt -le 3 -and -not $parsed; $attempt++) {
      $text = if ($source.registry) {
        $property = Get-ItemProperty -LiteralPath $source.registry -Name "Settings" -ErrorAction SilentlyContinue
        if ($property) { [string]$property.Settings } else { $null }
      } elseif (Test-Path -LiteralPath $source.location -PathType Leaf) {
        [IO.File]::ReadAllText($source.location)
      } else { $null }
      if ($null -eq $text) { $parsed = $true; break }
      try { $settings = $text | ConvertFrom-Json -AsHashtable -Depth 100; $parsed = $true }
      catch { if ($attempt -lt 3) { [Threading.Thread]::Sleep(100) } }
    }
    if (-not $parsed) {
      $conflicts.Add("$($source.source) settings at '$($source.location)' are not valid JSON, so their env cannot be proven not to override the policy")
      continue
    }
    if ($settings -isnot [Collections.IDictionary] -or -not $settings.Contains("env") -or $settings["env"] -isnot [Collections.IDictionary]) { continue }
    foreach ($entry in $settings["env"].GetEnumerator()) {
      foreach ($policyName in $claudeForegroundEnvironment.Keys) {
        if ([string]$entry.Key -ine $policyName) { continue }
        $required = $claudeForegroundEnvironment[$policyName]
        if ($null -eq $required -or $null -eq $entry.Value -or [string]$entry.Value -cne $required) {
          $requirement = if ($null -eq $required) { "absent" } else { "'$required'" }
          $conflicts.Add("$($source.source) settings env $($entry.Key) at '$($source.location)' conflicts with the Claude foreground policy (required $requirement)")
        }
      }
    }
  }
  return @($conflicts)
}
function Assert-ClaudeForegroundSettingsAgree([string]$WorktreePath) {
  $claudeSettingsConflicts = @(Get-ClaudeForegroundSettingsConflicts $WorktreePath)
  if ($claudeSettingsConflicts.Count -gt 0) {
    throw "dispatch-lane: CLAUDE_FOREGROUND_POLICY_CONFLICT: refusing the Claude launch before any side effect; Claude settings env would override the foreground policy. $($claudeSettingsConflicts -join '; '). Correct those settings outside dispatch; dispatch never edits them."
  }
}
# Review, planning and decision lanes are all read-only against provider state,
# so they share the credential-isolation policy. They differ in what they may
# mutate:
# review receives no provider credentials; its bounded mechanical remedies are
# governed by contracts/review-v2.md. Planning owns GitHub issue recovery.
$credentialIsolatedRoles = @("review", "planning", "decision")
$isCredentialIsolated = $LaneRole -in $credentialIsolatedRoles

$reviewContractPath = Join-Path $PSScriptRoot "contracts/review-v2.md"
if ($LaneRole -eq "review") {
  if (-not (Test-Path -LiteralPath $reviewContractPath -PathType Leaf)) {
    throw "dispatch-lane: review contract is missing: $reviewContractPath"
  }
  $reviewContractText = [IO.File]::ReadAllText($reviewContractPath)
  if ($reviewContractText -notmatch "REVIEW_CONTRACT_VERSION: review-contract/v2") {
    throw "dispatch-lane: review contract version marker is missing or unsupported"
  }
}

$planningContractPath = Join-Path $PSScriptRoot "contracts/planning-repair-v1.md"
if ($LaneRole -eq "planning") {
  if (-not (Test-Path -LiteralPath $planningContractPath -PathType Leaf)) {
    throw "dispatch-lane: planning contract is missing: $planningContractPath"
  }
  $planningContractText = [IO.File]::ReadAllText($planningContractPath)
  if ($planningContractText -notmatch "PLANNING_CONTRACT_VERSION: planning-repair/v1") {
    throw "dispatch-lane: planning contract version marker is missing or unsupported"
  }
}

# --- validate prompt: finite, existing, non-empty (stdin EOF gotcha) ---------
$promptResolved = if ([System.IO.Path]::IsPathRooted($PromptFile)) { $PromptFile } else { Join-Path (Get-Location) $PromptFile }
if (-not (Test-Path -LiteralPath $promptResolved -PathType Leaf)) {
  throw "dispatch-lane: prompt file not found: $promptResolved"
}
if ((Get-Item -LiteralPath $promptResolved).Length -eq 0) {
  throw "dispatch-lane: prompt file is empty (a lane launched on an empty prompt hangs or no-ops): $promptResolved"
}

# --- validate worktree -------------------------------------------------------
$worktreeResolved = if ([System.IO.Path]::IsPathRooted($Worktree)) { $Worktree } else { Join-Path $container $Worktree }
if (-not (Test-Path -LiteralPath $worktreeResolved -PathType Container)) {
  throw "dispatch-lane: worktree directory not found: $worktreeResolved"
}
$requestedCanonicalWorktree = Get-DispatchCanonicalExistingPath $worktreeResolved
if ([string]::IsNullOrWhiteSpace($requestedCanonicalWorktree)) {
  Throw-DispatchAdmissionIdentityInconsistency
}
$admissionPreload = Join-Path $PSScriptRoot "heavy-admission-preload.cjs"
$admissionGuard = Join-Path $PSScriptRoot "invoke-heavy-verifier.ps1"
if (-not (Test-Path -LiteralPath $admissionPreload -PathType Leaf) -or
    -not (Test-Path -LiteralPath $admissionGuard -PathType Leaf)) {
  throw "dispatch-lane: heavy admission tooling is incomplete; refusing to launch"
}
$admissionPowerShell = Get-Command pwsh -CommandType Application -ErrorAction Stop |
  Select-Object -First 1 -ExpandProperty Source
$admissionIdentityBefore = Get-DispatchAdmissionIdentity $requestedCanonicalWorktree
if (-not (Test-DispatchSameCanonicalPath $requestedCanonicalWorktree $admissionIdentityBefore.CanonicalWorktree)) {
  Throw-DispatchAdmissionIdentityInconsistency
}
$worktreeResolved = $admissionIdentityBefore.CanonicalWorktree
$admissionLane = Split-Path -Leaf $worktreeResolved
if ($admissionLane -cnotmatch "^[A-Za-z0-9][A-Za-z0-9._-]{0,79}$") {
  throw "dispatch-lane: worktree leaf is not a valid bounded admission lane identity: $admissionLane"
}
# A resumed integration is capacity-exempt, so its harness is final here:
# refuse a Claude settings conflict before its binding is read or fleet
# admission is entered.
if ($InterruptedIntegrationResumePath -and $Harness -eq "claude") {
  Assert-ClaudeForegroundSettingsAgree $worktreeResolved
}
$integrationResume = $null
$ordinaryResume = $false
$successorResume = $false
$resumeAdmission = $null
try {
if ($InterruptedIntegrationResumePath) {
  if ($integrationTarget) { throw 'INTEGRATION_RESUME_BINDING: fresh and interrupted requests are mutually exclusive' }
  foreach ($name in @('GIT_DIR','GIT_WORK_TREE','GIT_INDEX_FILE','GIT_OBJECT_DIRECTORY','GIT_ALTERNATE_OBJECT_DIRECTORIES')) {
    if ([Environment]::GetEnvironmentVariable($name)) { throw "INTEGRATION_RESUME_GIT_UNKNOWN: redirected $name" }
  }
  # The current row-7 policy tuple is admitted for new/default resumes. A
  # retained Astra/Fable tuple remains admissible only as a historical bound
  # author; the binding and downstream resume guards authenticate its identity.
  $currentResumeRoute = Test-IntegrationAuthorRoute $Harness $Model $Effort $Row $Placement
  # PowerShell -and/-or share one precedence; keep each alternative grouped.
  $historicalResumeRoute = (($Harness -ceq 'codex' -and $dispatchRouting.family -ceq 'astra') -or
    ($Harness -ceq 'claude' -and $dispatchRouting.family -ceq 'fable')) -and
    $Effort -ceq 'high' -and $Row -eq 7 -and $Placement -ceq 'override-Todd'
  if ($LaneRole -cne 'implementation' -or -not ($currentResumeRoute -or $historicalResumeRoute)) {
    throw 'INTEGRATION_RESUME_ROUTE: exact eligible implementation route required'
  }
  Import-Module (Join-Path $PSScriptRoot 'landed-integration-evidence.psm1') -Force -DisableNameChecking
  $integrationResume = Read-RebaseJson $InterruptedIntegrationResumePath
  foreach ($name in @("$Label.jsonl","$Label.err.log","watchdog-lane-$Label.json")) {
    if (Test-Path -LiteralPath (Join-Path $runtimeRoot $name)) { throw 'INTEGRATION_RESUME_BINDING: output identity already used' }
  }
  if (-not (Test-DispatchInterruptedBindingShape $integrationResume) -or
      -not (Test-DispatchSameCanonicalPath $integrationResume.obligation.worktree $worktreeResolved)) { throw 'INTEGRATION_RESUME_BINDING: target mismatch' }
  # #9334: an ordinary-author binding carries the prior semantic attempt; the
  # resumed launch keeps it instead of minting a new attempt from its label.
  $ordinaryResume = $integrationResume.schemaVersion -cin @('interrupted-canonical-integration/v2','interrupted-canonical-integration/v3')
  # #9411: the attached finished-unpublished successor is host-dispatched only;
  # the watchdog's automatic relaunch never carries it.
  $successorResume = $integrationResume.schemaVersion -ceq 'interrupted-canonical-integration/v3'
  if ($successorResume -and $WatchdogRelaunchCount -gt 0) { throw 'INTEGRATION_RESUME_SUCCESSOR: host-only successor dispatch' } # SUCCESSOR_GUARD_HOST_ONLY
  if (-not $successorResume -and $WatchdogRelaunchCount -gt 0) {
    if ($LaneRole -cne 'implementation') { throw 'NEXT_WORK_RELAUNCH_UNBOUND' }
    Import-Module (Join-Path $PSScriptRoot 'next-work-dispatch.psm1') -Force -DisableNameChecking
    Assert-NextWorkWatchdogRelaunch $runtimeRoot $tempRoot $Label $Worktree $ResumeOfLaunchId $SemanticAttemptId `
      $WatchdogRelaunchCount $StartRequestIdentity $true
    $watchdogContinuation = $true
  }
  if ($ordinaryResume) {
    if ($SemanticAttemptId -and $SemanticAttemptId -cne [string]$integrationResume.sources.attemptId) { throw 'INTEGRATION_RESUME_BINDING: semantic attempt mismatch' }
    $SemanticAttemptId = [string]$integrationResume.sources.attemptId
  }
  $resumePrior = Assert-InterruptedIntegrationResume $integrationResume $runtimeRoot
  if ($successorResume) {
    # Exactly the prior launch's recorded tuple, and a host prompt whose grant
    # equals the prior FINAL grant; a crossed tuple, attempt or grant refuses.
    foreach ($key in @('harness','model','effort','row','placement')) {
      $requested = switch ($key) { 'harness' { $Harness } 'model' { $Model } 'effort' { $Effort } 'row' { [string]$Row } 'placement' { $Placement } }
      if ([string]$resumePrior.$key -cne [string]$requested) { throw 'INTEGRATION_RESUME_SUCCESSOR: crossed tuple or attempt' } # SUCCESSOR_GUARD_EXACT_TUPLE
    }
    [void](Get-OrdinarySuccessorPromptGrant $integrationResume $promptResolved $runtimeRoot) # SUCCESSOR_GUARD_EQUAL_GRANT
  }
  $resumeRequest = Get-RebaseRecordIdentity $integrationResume
  if ($StartRequestIdentity -and $StartRequestIdentity -cne $resumeRequest) { throw 'INTEGRATION_RESUME_BINDING: start request mismatch' }
  $StartRequestIdentity = $resumeRequest
  $startAcknowledgementFull = Join-Path $runtimeRoot "dispatch-start-$resumeRequest.json"
  $StartAcknowledgementPath = $startAcknowledgementFull
  if ($ResumeOfLaunchId -and $ResumeOfLaunchId -cne $integrationResume.sources.priorLaunchId) { throw 'INTEGRATION_RESUME_BINDING: prior launch mismatch' }
  $ResumeOfLaunchId = $integrationResume.sources.priorLaunchId
  if (Test-Path -LiteralPath $startAcknowledgementFull) { throw 'INTEGRATION_RESUME_BINDING: retained start request already used' }
  Assert-FleetExclusiveLeaseVacantForDispatch -RuntimeRoot $runtimeRoot
  $resumeControllerHead = (@(& git -C $container rev-parse HEAD 2>$null) -join '').Trim()
  if ($LASTEXITCODE -ne 0) { throw 'INTEGRATION_RESUME_BINDING: controller identity unknown' }
  $resumeAdmission = Enter-FleetExclusiveAdmission -RuntimeRoot $runtimeRoot -LeaseHolder "resume-$([guid]::NewGuid().ToString('N'))" -Issue 7963 -Attempt "7963-$([guid]::NewGuid().ToString('N'))" `
    -ControllerRoot (Split-Path -Parent $runtimeRoot) -ControllerHead $resumeControllerHead -Worktree $worktreeResolved -Branch $integrationResume.obligation.branch `
    -ClaimedHead (Get-DispatchInterruptedBindingHead $integrationResume) -Gate interrupted-canonical-integration
  if ($ResumeAdmissionObservedPath) {
    [IO.File]::WriteAllText($ResumeAdmissionObservedPath,$resumeRequest,[Text.UTF8Encoding]::new($false))
    $barrierDeadline = [datetimeoffset]::UtcNow.AddSeconds(10)
    while (-not (Test-Path -LiteralPath $ResumeAdmissionContinuePath) -and [datetimeoffset]::UtcNow -lt $barrierDeadline) { [Threading.Thread]::Sleep(20) }
    if (-not (Test-Path -LiteralPath $ResumeAdmissionContinuePath)) { throw 'INTEGRATION_RESUME_ADMISSION: native test barrier expired' }
  }
  Assert-DispatchInterruptedVacancy
  [void](Assert-InterruptedIntegrationResume $integrationResume $runtimeRoot) # RESUME_GUARD_UNDER_ADMISSION
}
if (-not $integrationResume -and $admissionIdentityBefore.IdentityMode -ceq "immutable-head" -and $LaneRole -ne "review") {
  throw "dispatch-lane: detached worktrees are admitted only for exact-HEAD review dispatches"
}

# These two independently load-bearing guards are intentionally adjacent and
# precede plan construction and every dispatch side effect. The mutant controls
# in dispatch-lane.test.ps1 delete one call at a time.
if (-not $integrationResume -or $successorResume) {
Assert-DispatchAdmissionClean $worktreeResolved # ADMISSION_GUARD_CLEANLINESS
}
Assert-DispatchAdmissionExclusiveBranchAttachment $admissionIdentityBefore # ADMISSION_GUARD_EXCLUSIVE_BRANCH
$admissionIdentityAfter = Get-DispatchAdmissionIdentity $worktreeResolved
Assert-DispatchAdmissionIdentityConsistent $admissionIdentityBefore $admissionIdentityAfter
$admissionBranch = $admissionIdentityAfter.Branch
$admissionHead = $admissionIdentityAfter.Head
$admissionIdentityMode = $admissionIdentityAfter.IdentityMode
if ($integrationResume) {
  $admissionBranch = $integrationResume.obligation.branch
  $admissionIdentityMode = 'branch'
}
if ($integrationTarget) {
  [void](Assert-IntegrationTarget $worktreeResolved $integrationTarget.branch $integrationTarget.head $integrationTarget.newBase $integrationTarget.repository $integrationTarget.pr $IntegrationAuthorityFixturePath) # INTEGRATION_GUARD_ADMISSION
}
if ($repairPrRequested) {
  $repairDiagnostic = 'NEXT_WORK_PR_REPAIR_INVALID: require a local product branch containing the published PR head'
  $origin = @(Invoke-DispatchAdmissionGit $worktreeResolved @('config','--local','--no-includes','--get-all','remote.origin.url') $repairDiagnostic)
  if ($origin.Count -ne 1 -or $origin[0] -cnotmatch '\A(?:https://github\.com/|git@github\.com:)chase-sets/chase-sets(?:\.git)?\z') {
    throw $repairDiagnostic
  }
  $nextWorkSelection = Resolve-NextWorkRepairSelection -Pr $RepairPr -Issue $Issue -Branch $admissionBranch `
    -HistoryPath (Join-Path $runtimeRoot 'dispatch-log.jsonl') -ReadCensus $readNextWorkCensus -AssertPublishedAncestor {
      param([string]$PublishedHead)
      # A committed local repair may already be ahead of the published head.
      [void](Invoke-DispatchAdmissionGit $worktreeResolved @('--no-replace-objects','merge-base','--is-ancestor',$PublishedHead,$admissionHead) $repairDiagnostic)
    }
}

$boundToddOverride=$false
if ($PSBoundParameters.ContainsKey('ToddRouteOverride')) {
  $claim=ConvertFrom-DispatchClosedJson $ToddRouteOverride
  $keys=@('authority','branch','head','row','harness','model','effort','placement')
  if ($null -eq $claim -or @($claim.PSObject.Properties).Count -ne $keys.Count -or
      @($keys | Where-Object {$_ -cnotin $claim.PSObject.Properties.Name}).Count -or
      $claim.authority -isnot [string] -or [string]::IsNullOrWhiteSpace($claim.authority) -or
      -not (Test-DispatchJsonInteger $claim.row 0) -or $claim.row -gt 15) { throw 'TODD_ROUTE_OVERRIDE_INVALID' }
  $expected=@{branch=$admissionBranch;head=$admissionHead;row=$Row;harness=$Harness;model=$Model;effort=$Effort;placement=$Placement}
  foreach($key in $expected.Keys) {
    if (($key -cne 'row' -and $claim.$key -isnot [string]) -or $claim.$key -cne $expected[$key]) { throw 'TODD_ROUTE_OVERRIDE_MISMATCH' }
  }
  $boundToddOverride=$true
}
if ($LaneRole -eq 'review') {
  $controllerTree = @(& git -C $worktreeResolved ls-tree --name-only $admissionHead -- '.orchestrator/controller-release-battery.ps1')
  if ($LASTEXITCODE -ne 0) { throw 'dispatch-lane: controller review target identity unreadable' }
  if ($controllerTree.Count -gt 0 -and $ReviewTarget -cne 'controller') {
    throw 'dispatch-lane: controller source review requires -ReviewTarget controller'
  }
}
if ($ReviewTarget -ceq 'controller') {
  if ($Issue -lt 1 -and $ControllerIssue -lt 1) { throw 'dispatch-lane: controller review requires positive -Issue or -ControllerIssue' }
  if ($LaneRole -cne 'review' -or ($ControllerHead -and $ControllerHead -cne $admissionHead)) {
    throw 'dispatch-lane: controller review must target the worktree HEAD'
  }
} elseif ($ControllerIssue -or $ControllerHead -or $AuthorAttempt -or $ReviewerAttempt -or $AuthorModel -or $ReviewAuthority) {
  throw 'dispatch-lane: controller tuple inputs require -ReviewTarget controller'
}
# Planning and review lanes are eligible (Todd 4388/6098327249); row 0,
# relaunches, launch resumes, integration paths and a bound Todd override stay
# exempt before the forecast is read.
$capacityExempt=$Row -eq 0 -or $watchdogContinuation -or
  [bool]$IntegrationTargetPath -or [bool]$InterruptedIntegrationResumePath -or $boundToddOverride
$capacityIssue=if ($PSBoundParameters.ContainsKey('Issue')) { [int]$Issue } elseif ($ReviewTarget -ceq 'controller') { [int]$ControllerIssue } else { 0 }
$capacityReviewArtifact=if ($ReviewArtifact) { $ReviewArtifact } elseif ($LaneRole -ceq 'review' -and $ReviewTarget -ceq 'controller') { 'code' } else { '' }
$capacity=Resolve-CapacityRouting -Selection $dispatchRouting -StateRoot $RoutingStateRoot -LkgPath $RoutingLkgPath `
  -HistoryPath (Join-Path $runtimeRoot 'dispatch-log.jsonl') -Branch $admissionBranch -Issue $capacityIssue `
  -LaneRole $LaneRole -ReviewArtifact $capacityReviewArtifact -Exempt $capacityExempt
$reviewWorkAdviceChecked = $LaneRole -ceq 'review' -and $ReviewTarget -ceq 'product' -and $null -ne $capacity.capacityFlip
if ($reviewWorkAdviceChecked) {
  # One live observation decides whether the forecast may move a product
  # review. Work advice informs and never refuses a review: unless the
  # preferred route has a measured fit, keep the ordinary registry route.
  $preferredRoute=$capacity.selection
  if ($preferredRoute.registryAuthorityDigest -cne $dispatchRouting.registryAuthorityDigest -or
      $preferredRoute.policyGeneration -cne $dispatchRouting.policyGeneration) {
    throw 'PACED_ROUTE_CHANGED: routing authority changed while resolving the forecast preference'
  }
  . (Join-Path $PSScriptRoot 'agentpools-work-advice.ps1')
  $workAdvice=Read-AgentPoolsWorkAdvice
  $preferredFits=$false
  if (-not $workAdvice.reason) {
    $cohort=@{Snapshot=$workAdvice.snapshot;Now=[DateTimeOffset]::UtcNow;Project='chase-sets';Kind='product-lane'}
    $preferred=Get-AgentPoolsCandidateAdvice @cohort -Provider $preferredRoute.harness -Model $preferredRoute.model -Effort $preferredRoute.effort
    $preferredFits=[bool]$preferred.allowsCandidate
  }
  if (-not $preferredFits) {
    $capacity.selection=$dispatchRouting
    $capacity.capacityFlip=$null
    $capacity.capacityFlipSkip='WORK_ADVICE_NOT_ADMITTED'
  }
}
$dispatchRouting=$capacity.selection
if ($successorResume -and $null -ne $capacity.capacityFlip) { throw 'INTEGRATION_RESUME_SUCCESSOR: crossed tuple or attempt' }
if ($null -ne $capacity.capacityFlip) {
  $Model=[string]$dispatchRouting.model;$Effort=[string]$dispatchRouting.effort;$Harness=[string]$dispatchRouting.harness
  $Placement=[string]$dispatchRouting.placement
}
$dispatchRouting.placement=$Placement
$pacedRouteIdentity = if ($PrepareRoute -or $PSBoundParameters.ContainsKey('ExpectedPacedRoute')) {
  $pacedRoute=[ordered]@{
    format='paced-dispatch-route/v1'
    laneRole=$LaneRole; label=$Label; worktree=$worktreeResolved; branch=$admissionBranch; head=$admissionHead
    harness=$Harness; model=$Model; effort=$Effort; row=[int]$Row; placement=$Placement; slot=$dispatchRouting.slot
    policyGeneration=$dispatchRouting.policyGeneration; registryAuthorityDigest=$dispatchRouting.registryAuthorityDigest
  }
  if ($reviewWorkAdviceChecked) { $pacedRoute.reviewWorkAdviceChecked=$true }
  if ($repairPrRequested) {
    $pacedRoute.repairPr = $nextWorkSelection.repairPr
    $pacedRoute.repairPrHead = $nextWorkSelection.repairPrHead
  }
  Get-RoutingPayloadDigest $pacedRoute
}
if ($PSBoundParameters.ContainsKey('ExpectedPacedRoute') -and $ExpectedPacedRoute -cne $pacedRouteIdentity) {
  throw 'PACED_ROUTE_CHANGED: prepare and pace the exact route again before launching'
}
# A fresh route's harness is final once the capacity flip is resolved. Refuse
# a Claude settings conflict before optional route inspection or a dry-run plan.
if (-not $InterruptedIntegrationResumePath -and $Harness -eq "claude") {
  Assert-ClaudeForegroundSettingsAgree $worktreeResolved
}
function Write-DispatchPreparedRoute {
  $prepared = [ordered]@{
    prepared = $true
    laneRole = $LaneRole; lane = $admissionLane; label = $Label; transcript = "$Label.jsonl"
    worktree = $worktreeResolved; branch = $admissionBranch; head = $admissionHead; identityMode = $admissionIdentityMode
    harness = $Harness; model = $Model; effort = $Effort; row = [int]$Row; placement = $Placement
    routing = $dispatchRouting
    pacedRouteIdentity = $pacedRouteIdentity
    capacityForecastStatus = $capacity.capacityForecastStatus
    capacityDecisionDigest = $capacity.capacityDecisionDigest
    capacityFlip = $capacity.capacityFlip
    capacityShadowFlip = $capacity.capacityShadowFlip
    capacityFlipSkip = $capacity.capacityFlipSkip
    reviewArtifact = $capacityReviewArtifact
  }
  $prepared | ConvertTo-Json -Depth 6
  $global:LASTEXITCODE = 0
}

if ($PrepareRoute) { Write-DispatchPreparedRoute; return }

# --- output stem, clobber guard ----------------------------------------------
$stdoutPath = Join-Path $runtimeRoot "$Label.jsonl"
$stderrPath = Join-Path $runtimeRoot "$Label.err.log"
$capacitySnapshotPath = Join-Path $runtimeRoot "$Label.capacity-forecast.json"
if (-not $Force) {
  foreach ($p in @($stdoutPath, $stderrPath, $capacitySnapshotPath)) {
    if ((Test-Path -LiteralPath $p) -and (Get-Item -LiteralPath $p).Length -gt 0) {
      throw "dispatch-lane: output already exists and is non-empty ($p) — a live lane may own this label; pick a new -Label or pass -Force after confirming the prior process is dead"
    }
  }
}

# --- resolve the native executable (shim gotcha) -----------------------------
function Resolve-HarnessExecutable([string]$Name) {
  $candidates = @(Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue |
      Where-Object { $_.Source -like "*.exe" })
  if ($candidates.Count -gt 0) { return $candidates[0].Source }
  throw "dispatch-lane: no native $Name.exe on PATH — the .ps1/.cmd shim must never be launched (stall-gotcha windows-start-process-codex-shim); install or add the native executable to PATH"
}
$exe = if ($LongProductGate) { $admissionPowerShell } elseif ($ExecutablePath) { $ExecutablePath } else { Resolve-HarnessExecutable $Harness }
if ($integrationTarget -and -not (Test-Path -LiteralPath $exe -PathType Leaf)) { throw 'INTEGRATION_AUTHOR_UNAVAILABLE: eligible native executable is missing' }
if ($exe -notlike "*.exe") {
  throw "dispatch-lane: resolved executable is not a native .exe: $exe (stall-gotcha windows-start-process-codex-shim)"
}
if ($TestArgumentList -and -not $ExecutablePath) {
  throw "dispatch-lane: -TestArgumentList requires the testing-only -ExecutablePath override"
}

# --- build the argument list -------------------------------------------------
$launchArguments = switch ($Harness) {
  "codex" {
    # Unattended lanes use shell/git, not ChatGPT connectors. Disable only the
    # built-in Apps MCP client; retain other MCP servers and desktop settings.
    # Pin the account pool provider: since 2026-09-23 the desktop default is
    # openai, which reaches the pool only through the desktop-login relay.
    @("exec", "-m", $Model, "-c", "model_provider=account_pool", "-c", "model_reasoning_effort=$Effort", "-c", "features.apps=false", "--json",
      "--dangerously-bypass-approvals-and-sandbox", "-C", $worktreeResolved, "-")
  }
  "claude" {
    # --print reads the prompt from redirected stdin; passing it as an argument
    # re-earns quoting bugs on multiline prompts. --dangerously-skip-permissions
    # is unconditional: a gated lane wedges on its first gh/MCP call
    # (stall 2026-07-22 #5899 decision lane).
    @("--model", $Model, "--effort", $Effort, "--print",
      "--output-format", "stream-json", "--verbose", "--dangerously-skip-permissions",
      "--disallowedTools") + $claudeDisallowedTools
  }
}
if ($TestArgumentList) {
  $launchArguments = @($TestArgumentList)
}

# --- lane role / provider isolation contract ---------------------------------
# Review is a child-only environment policy. Start-Process -Environment removes
# credential variables with $null while leaving unrelated variables inherited.
# Redirecting both config roots covers native Windows doctl (%APPDATA%) and
# POSIX doctl ($XDG_CONFIG_HOME). KUBECONFIG must name a nonexistent file
# inside the same unique root; removing it would re-enable kubectl's default
# kubeconfig fallback. PATH is deliberately not treated as a security boundary:
# Windows-native executable resolution may skip a Git Bash /tmp doctl.cmd shim
# and find doctl.exe later on PATH.
$environmentPolicy = if ($LaneRole -eq "review") {
  [ordered]@{
    mode = "digitalocean-review-isolation"
    removedVariables = @($providerCredentialNames)
    isolatedConfigRoots = @("APPDATA", "XDG_CONFIG_HOME")
    kubeconfigPolicy = "nonexistent-path-inside-isolated-temp-root"
    preservesNonProviderEnvironment = $true
    preservesGitHubAuthentication = $true
  }
} elseif ($LaneRole -eq "planning") {
  # Same provider-credential removal as review. GitHub auth is deliberately
  # preserved: issue recovery IS this lane's deliverable, and a planning lane
  # that cannot file the replacement just re-creates the gap it was sent to close.
  [ordered]@{
    mode = "planning-repair-isolation"
    removedVariables = @($providerCredentialNames)
    isolatedConfigRoots = @("APPDATA", "XDG_CONFIG_HOME")
    kubeconfigPolicy = "nonexistent-path-inside-isolated-temp-root"
    preservesNonProviderEnvironment = $true
    preservesGitHubAuthentication = $true
  }
} elseif ($LaneRole -eq "decision") {
  [ordered]@{
    mode = "decision-isolation"
    removedVariables = @($providerCredentialNames + $githubCredentialNames)
    isolatedConfigRoots = @("APPDATA", "XDG_CONFIG_HOME", "GH_CONFIG_DIR")
    kubeconfigPolicy = "nonexistent-path-inside-isolated-temp-root"
    preservesNonProviderEnvironment = $true
    preservesGitHubAuthentication = $false
    githubWriteAuthority = $false
    gitCredentialPolicy = "credential.helper=;GIT_TERMINAL_PROMPT=0;GCM_INTERACTIVE=never"
    neutralizedVariables = @("GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_0", "GIT_CONFIG_VALUE_0", "GIT_TERMINAL_PROMPT", "GCM_INTERACTIVE", "GIT_CONFIG_PARAMETERS", "GIT_ASKPASS", "SSH_ASKPASS", "SSH_AUTH_SOCK", "GIT_SSH_COMMAND")
    # Same-user default-path isolation: a child that deliberately re-points
    # GH_CONFIG_DIR or re-enables a credential helper can still reach stored
    # credentials. Decision prompts carry their GitHub evidence as files.
    enforcement = "default-path-isolation"
  }
} else {
  [ordered]@{
    mode = "inherit"
    removedVariables = @()
    isolatedConfigRoots = @()
    kubeconfigPolicy = "inherit"
    preservesNonProviderEnvironment = $true
    preservesGitHubAuthentication = $true
  }
}

# --- WSL watch-path hint (watchdog path-blindness gotcha) --------------------
$watchHint = $null
if ($stdoutPath -match "^(?<drive>[A-Za-z]):[\\/](?<rest>.*)$") {
  $watchHint = "/mnt/$($Matches.drive.ToLower())/" + ($Matches.rest -replace "\\", "/")
}

$heavyAdmissionPlan = [ordered]@{
  mode = "node-preload-and-pnpm-script-shell-existing-lock"
  preload = $admissionPreload
  lane = $admissionLane
  identityMode = $admissionIdentityMode
  guardedShapes = @(
    "repository-wide pnpm gates and aliases",
    "Playwright test entrypoints",
    "full Vitest runs without explicit test files",
    "browser/e2e and workspace script batteries",
    "workspace and application builds",
    "pnpm/npx shims, direct Node CLI files, and nested pnpm children"
  )
  unguardedShapes = @("focused Vitest files", "typecheck", "format", "focused unit commands")
  refusalExitCode = 73
}
if ($admissionIdentityMode -eq "branch") {
  $heavyAdmissionPlan.branch = $admissionBranch
  $heavyAdmissionPlan.head = $admissionHead
} else {
  $heavyAdmissionPlan.immutableHead = $admissionHead
}

function Get-HeavyVerificationPreamble([string]$Role, [int]$RoutingRow, [string]$Entrypoint) {
  $lightChecks = "Light-check boundary: Scoped compiler checks and explicit one-worker non-DB test files run directly; do not add acquireHeavySlot or an invoke-heavy-verifier wrapper to those commands. Full-workspace, DB and browser checks retain heavy admission, including aliases and mixed commands. Never run a refused heavy command unadmitted. Hosted exact-head CI remains authoritative.`r`n`r`n"
  if ($Role -cne 'implementation' -or $RoutingRow -eq 13) {
    return $lightChecks + "Heavy verification contract: planning, review and row-13 documentation lanes use evidence inspection and cheap focused checks only. Heavy commands refuse with exit 73 before reservation; this is non-execution, not PASS or a consumed attempt. Return heavy reproduction to the host for an attributed implementation/verifier lane. Controller reviewers rerun changed tests directly, never through ControllerBattery or ControllerPrecursor.`r`n`r`n"
  }
  return $lightChecks + "Heavy verification contract: product proof is exact-head hosted CI. Retain scoped pre-push checks and focused tests; local full/harness runs and focused DB diagnostics are optional, never publication or landing gates. A scoped refusal never escalates to a full gate: preserve and disclose the defect, never fabricate PASS. Controller authors retain baseline-aware controller-release-battery.ps1 proof; product CI is not controller release proof. Any eligible heavy reproduction uses '$Entrypoint', foreground and under unchanged exclusive admission, including direct Node, Playwright, full Vitest, script-battery and build commands. Exit 73 means not executed, not PASS or a consumed attempt. A timeout is load-sensitive only after an unchanged isolated timing collapse and a complete one-worker/file-serial gate; never raise timeouts, edit product files, or skip tests.`r`n`r`n"
}
$gatePreamble = Get-HeavyVerificationPreamble $LaneRole $Row (Join-Path $PSScriptRoot 'invoke-heavy-verifier.ps1')
if ($successorResume) {
  # #9411: publication-only successor preamble; never the continuation text.
  $gatePreamble += "Finished-unpublished ordinary successor: prior launch $($integrationResume.sources.finishLaunchId) already finished R '$($integrationResume.state.finishHead)' on branch '$admissionBranch' without publishing; this worktree is attached at '$admissionHead'. Never continue, start, abort or skip a rebase. Make only plain commits confined to the prior FINAL grant's repair paths and focused tests, then publish exactly once through rebase-integration.ps1 -PublishInterruptedIntegration with the bound Pr/ReviewedHead/NewBase/Worktree and IntegrationLane '$($integrationResume.obligation.integrationLane)'; it pushes under the immutable original-head lease. Never push, force, reset, amend, rebase or move the branch yourself. A heavy-admission exit 73 is disclosed non-execution, never PASS and never a publication stop; hosted CI on the published head owns the full gates. Publication gives no PASS, continuation or landing authority.`r`n`r`n"
} elseif ($integrationResume) {
  $gatePreamble += "Interrupted canonical integration: original logical branch '$admissionBranch', detached HEAD '$admissionHead'. Entry bytes are preserved. Only this implementation child may resolve these existing conflicts. Continue through rebase-integration.ps1 -ContinueInterruptedIntegration with the bound original Pr/ReviewedHead/NewBase/Worktree. GIT_EDITOR is noninteractive. Never start a new rebase, abort, reset, stash, skip, or normalize the worktree. A later native stop remains pending; completion requires clean attachment, original-head lease publication, and the existing native completion validator. Resume gives no PASS or continuation authority.`r`n`r`n"
  if ($ordinaryResume) {
    $gatePreamble += "Ordinary author variant: pass the bound IntegrationLane '$($integrationResume.obligation.integrationLane)' and finish locally with -NoPush. A finished-unpublished result has no completion, acknowledgement or acceptance. Make only plain commits on this branch for repair/test changes, then publish exactly once through rebase-integration.ps1 -PublishInterruptedIntegration with the same bound arguments; it pushes under the immutable original-head lease. Never push, force, reset, amend the finish commit, rebase or move the branch yourself.`r`n`r`n"
  }
}
$harnessPreamble = if ($Harness -eq "claude") { $claudeForegroundPreamble } else { "" }
$reviewPreamble = if ($LaneRole -eq "review") { $reviewContractText.TrimEnd() + "`r`n`r`n" } else { "" }
$planningPreamble = if ($LaneRole -eq "planning") { $planningContractText.TrimEnd() + "`r`n`r`n" } else { "" }
$composedPrompt = $gatePreamble + $boundedRetrievalPreamble + $harnessPreamble + $reviewPreamble + $planningPreamble + [IO.File]::ReadAllText($promptResolved)
$plan = [ordered]@{
  harness = $Harness
  routing = $dispatchRouting
  capacityForecastStatus = $capacity.capacityForecastStatus
  capacityDecisionDigest = $capacity.capacityDecisionDigest
  capacityFlip = $capacity.capacityFlip
  capacityShadowFlip = $capacity.capacityShadowFlip
  capacityFlipSkip = $capacity.capacityFlipSkip
  laneRole = $LaneRole
  executable = $exe
  arguments = @($launchArguments)
  workingDirectory = $worktreeResolved
  stdin = $promptResolved
  stdout = $stdoutPath
  stderr = $stderrPath
  composedPrompt = $composedPrompt
  watchdogWatchPath = $watchHint
  environmentPolicy = $environmentPolicy
  reviewContract = if ($LaneRole -eq "review") {
    [ordered]@{
      version = "review-contract/v2"
      path = [IO.Path]::GetFullPath($reviewContractPath)
      injected = $true
    }
  } else {
    $null
  }
  planningContract = if ($LaneRole -eq "planning") {
    [ordered]@{
      version = "planning-repair/v1"
      path = [IO.Path]::GetFullPath($planningContractPath)
      injected = $true
    }
  } else {
    $null
  }
  heavyVerifier = [ordered]@{
    preamble = $gatePreamble
    entrypoint = (Join-Path $PSScriptRoot "invoke-heavy-verifier.ps1")
    supportedGates = @("verify:static", "check:static", "test:scripts", "verify:test", "test", "test:fast", "build", "verify", "verify:build", "verify:test-db", "test:canonical-record")
    loadSensitiveProof = "unchanged isolated pass with material timing collapse, then one-worker/file-serial complete gate; never raise timeouts, edit product files, or skip tests"
  }
  heavyAdmission = $heavyAdmissionPlan
}

if ($DryRun) {
  $plan | ConvertTo-Json -Depth 4
  $global:LASTEXITCODE = 0
  return
}

# Recheck at launch: settings may have changed since preparation or the
# host's prelog.
if ($Harness -eq "claude") {
  Assert-ClaudeForegroundSettingsAgree $worktreeResolved
}

Write-Output "dispatch-lane: launching $Harness ($Model/$Effort) in $worktreeResolved"
Write-Output "dispatch-lane: routing generation=$($dispatchRouting.policyGeneration) digest=$($dispatchRouting.registryAuthorityDigest) family=$($dispatchRouting.family) slot=$($dispatchRouting.slot) usedLastKnownGood=$($dispatchRouting.usedLastKnownGood) sourceReason=$($dispatchRouting.sourceReason)"
Write-Output "dispatch-lane: lane role $LaneRole; environment policy $($environmentPolicy.mode)"
Write-Output "dispatch-lane: output $stdoutPath"
Write-Output "dispatch-lane: watchdog watch path $watchHint"

$reviewIsolationRoot = $null
$launchPromptFile = $null
$childExitCode = $null
$observedChildExitCode = $null
$launchId = $null
$ownershipRecordPath = $null
$ownershipRecord = $null
$process = $null
$watchdogSpecPath = $null
$runningSpecPublished = $false
function Write-WatchdogSpec([string]$State, $ChildPid = $null, $ChildStart = $null, $ExitCode = $null) {
  if (-not $watchdogSpecPath -or -not $launchId) { return }
  $spec = [ordered]@{
    schemaVersion='watchdog-lane/v2';label=$Label
    attemptId=$(if($SemanticAttemptId){$SemanticAttemptId}else{$Label})
    relaunchCount=$WatchdogRelaunchCount;resumeOfLaunchId=$(if($ResumeOfLaunchId){$ResumeOfLaunchId}else{$null})
    harness=$Harness;model=$Model;effort=$Effort;row=[long]$Row;placement=$Placement;laneRole=$LaneRole
    originalPromptPath=[IO.Path]::GetFullPath($promptResolved);partialReportPath=[IO.Path]::GetFullPath($stdoutPath)
    errorPath=[IO.Path]::GetFullPath($stderrPath);worktree=[IO.Path]::GetFullPath($worktreeResolved).TrimEnd('\','/')
    branch=$admissionBranch;head=$admissionHead;launchId=$launchId;ownershipRecordPath=[IO.Path]::GetFullPath($ownershipRecordPath)
    launcherPid=$PID;launcherStartIdentity=Get-DispatchProcessStartIdentity $PID
    childPid=$ChildPid;childStartIdentity=$ChildStart;state=$State;exitCode=$ExitCode
    updatedAt=[DateTime]::UtcNow.ToString('o')
    policyGeneration=[long]$dispatchRouting.policyGeneration
    registryAuthorityDigest=[string]$dispatchRouting.registryAuthorityDigest
    family=[string]$dispatchRouting.family
    slot=[string]$dispatchRouting.slot
    usedLastKnownGood=[bool]$dispatchRouting.usedLastKnownGood
  }
  if ($integrationTarget) {
    $spec.schemaVersion = 'watchdog-lane/v3'
    $spec.integrationRequest = $integrationTarget
  }
  if ($integrationResume) {
    $spec.schemaVersion = 'watchdog-lane/v4'
    $spec.interruptedIntegration = $integrationResume | ConvertTo-Json -Depth 12 -Compress
  }
  $temporary="$watchdogSpecPath.$([guid]::NewGuid().ToString('N')).tmp"
  try {
    [IO.File]::WriteAllText($temporary,($spec|ConvertTo-Json -Compress -Depth 4),[Text.UTF8Encoding]::new($false))
    $delays = @(50,100,200)
    for ($attempt = 0; ; $attempt++) {
      try {
        [IO.File]::Move($temporary,$watchdogSpecPath,$true)
        break
      } catch {
        # On Windows, readers without delete sharing can cause either
        # ERROR_SHARING_VIOLATION or ERROR_ACCESS_DENIED on replacement.
        if ($State -ceq 'launching' -or $attempt -ge $delays.Count -or
            $_.Exception.GetBaseException().HResult -cnotin @(0x80070020,0x80070005)) { throw }
        [Threading.Thread]::Sleep($delays[$attempt])
      }
    }
  } finally {
    Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue
  }
}
try {
  if ($integrationTarget) {
    if ($IntegrationPreflightObservedPath -or $IntegrationPreflightContinuePath) {
      if (-not $IntegrationPreflightObservedPath -or -not $IntegrationPreflightContinuePath) { throw 'INTEGRATION_BARRIER_INVALID' }
      [IO.File]::WriteAllText($IntegrationPreflightObservedPath,'preflight-complete',[Text.UTF8Encoding]::new($false))
      $deadline=[DateTime]::UtcNow.AddSeconds(15)
      while (-not (Test-Path -LiteralPath $IntegrationPreflightContinuePath)) {
        if ([DateTime]::UtcNow -ge $deadline) { throw 'INTEGRATION_BARRIER_EXPIRED' }
        [Threading.Thread]::Sleep(25)
      }
    }
    if ((Get-RebaseRecordIdentity (Read-RebaseJson $IntegrationTargetPath)) -cne (Get-RebaseRecordIdentity $integrationTarget)) { throw 'INTEGRATION_REQUEST_MOVED' }
    [void](Assert-IntegrationTarget $worktreeResolved $integrationTarget.branch $integrationTarget.head $integrationTarget.newBase $integrationTarget.repository $integrationTarget.pr $IntegrationAuthorityFixturePath) # INTEGRATION_GUARD_PUBLICATION
    $integrationOwners = Get-LiveDispatchOwnership -RuntimeRoot $runtimeRoot -TempRoot $tempRoot -ContainerRoot $container -ProductCensus:($integrationTarget.repository -ceq 'chase-sets/chase-sets')
    if ($integrationOwners.health.status -cne 'ok' -or @($integrationOwners.activeLanes | Where-Object { $_.branch -ceq $integrationTarget.branch }).Count) { throw "INTEGRATION_OWNER_PENDING diagnostics=$(Get-DispatchBlockingDiagnostics $integrationOwners)" }
  }
  # Ledger admission must finish before publishing any launch resources.
  if ($LaneRole -cin @('implementation','planning','review','decision')) {
    $routingIssue = @{}
    if ($PSBoundParameters.ContainsKey('Issue')) { $routingIssue.Issue = $Issue }
    elseif ($ReviewTarget -ceq 'controller') { $routingIssue.Issue = $ControllerIssue }
    $routingSelection = @{}
    $selectionExemption = if ($LaneRole -ceq 'planning') { 'exempt:planning' }
    elseif ($LaneRole -ceq 'implementation') {
      if ($watchdogContinuation) { 'exempt:relaunch' }
      elseif ($integrationResume) { 'exempt:resume' }
      elseif ($integrationTarget) { 'exempt:integration' }
    }
    if ($nextWorkSelection) {
      $routingSelection.NextWorkSelection = $nextWorkSelection | ConvertTo-Json -Compress
    } elseif ($selectionExemption) {
      $routingSelection.NextWorkSelection = [ordered]@{
        enforcement=$selectionExemption; laneClass=$null; action=$null; frontierRank=$null
        nextWorkGeneratedAt=$null; nextWorkSha256=$null; skippedAbove=$null; outOfOrderReason=$null; outOfOrderEvidence=$null
      } | ConvertTo-Json -Compress
    }
    # Every role writes the v3 routing row with its five capacity fields.
    $routingSchema = 'watchdog-dispatch-routing/v3'
    $capacityEvidence = @{CapacityForecastStatus=$capacity.capacityForecastStatus;CapacityDecisionDigest=$capacity.capacityDecisionDigest
      CapacityFlip=$capacity.capacityFlip;CapacityShadowFlip=$capacity.capacityShadowFlip;CapacityFlipSkip=$capacity.capacityFlipSkip}
    try {
      & (Join-Path $PSScriptRoot 'log-event.ps1') -Log dispatch -Kind dispatch -DispatchRoutingSchema $routingSchema `
        -DispatchAttemptId $(if($SemanticAttemptId){$SemanticAttemptId}else{$Label}) -DispatchLabel $Label -Lane $admissionLane -LaneRole $LaneRole @routingIssue `
        -Transcript (Split-Path -Leaf $stdoutPath) -Harness $Harness -Model $Model -Effort $Effort -Row ([string]$Row) -Placement $Placement `
        -DispatchWorktree $worktreeResolved -DispatchBranch $admissionBranch -DispatchHead $admissionHead `
        -PolicyGeneration $dispatchRouting.policyGeneration -RegistryAuthorityDigest $dispatchRouting.registryAuthorityDigest `
        -RoutingFamily $dispatchRouting.family -RoutingSlot $dispatchRouting.slot -UsedLastKnownGood $dispatchRouting.usedLastKnownGood `
        @capacityEvidence @routingSelection `
        -RoutingStateRoot $RoutingStateRoot -RoutingLkgPath $RoutingLkgPath -OutFile (Join-Path $runtimeRoot 'dispatch-log.jsonl') -NoBoard | Out-Null
    } catch {
      if ($_.FullyQualifiedErrorId -notlike 'ORCHESTRATION_LOG_SHARING_RETRY_EXHAUSTED*') { throw }
      [Console]::Error.WriteLine("dispatch-lane: $($_.Exception.Message)")
      exit 74
    }
    if ($null -ne $capacity.forecastBytes) {
      [IO.File]::WriteAllBytes($capacitySnapshotPath,$capacity.forecastBytes)
    }
  }
  if (-not $integrationResume) { Invoke-DispatchOwnershipScavenge $runtimeRoot $tempRoot | Out-Null }
  $launchId = [guid]::NewGuid().ToString()
  $launchPromptFile = Join-Path $runtimeRoot "dispatch-heavy-verifier-$launchId.prompt.txt"
  $ownershipRecordPath = Join-Path $runtimeRoot "dispatch-launch-$launchId.json"
  $watchdogSpecPath = Join-Path $runtimeRoot "watchdog-lane-$Label.json"
  $longProductGateResultPath = Join-Path $runtimeRoot "long-product-gate-$launchId.json"
  $longProductGateHostWatchSeconds = 900
  $ownershipRecord = [ordered]@{
    schemaVersion = 4
    launchId = $launchId
    laneRole = $LaneRole
    promptPath = [IO.Path]::GetFullPath($launchPromptFile)
    reviewIsolationRoot = if ($isCredentialIsolated) { [IO.Path]::GetFullPath((Join-Path $tempRoot "chase-sets-$LaneRole-$launchId")) } else { $null }
    launcherPid = $PID
    launcherStartIdentity = Get-DispatchProcessStartIdentity $PID
    recordedAt = [DateTime]::UtcNow.ToString("o")
    state = "launching"
    childPid = $null
    childStartIdentity = $null
    worktree = [IO.Path]::GetFullPath($worktreeResolved).TrimEnd("\", "/")
    lane = $admissionLane
    identityMode = $admissionIdentityMode
    branch = $(if ($admissionIdentityMode -eq "branch") { $admissionBranch } else { $null })
    head = $admissionHead
    label = $Label
    transcriptPath = [IO.Path]::GetFullPath($stdoutPath)
    policyGeneration = [long]$dispatchRouting.policyGeneration
    registryAuthorityDigest = [string]$dispatchRouting.registryAuthorityDigest
    family = [string]$dispatchRouting.family
    slot = [string]$dispatchRouting.slot
    usedLastKnownGood = [bool]$dispatchRouting.usedLastKnownGood
  }
  if ($integrationResume) {
    Assert-DispatchInterruptedVacancy
    [void](Assert-InterruptedIntegrationResume $integrationResume $runtimeRoot) # RESUME_GUARD_BEFORE_PUBLICATION
    $ownershipRecord.schemaVersion = 5
    $ownershipRecord.interruptedIntegration = $integrationResume | ConvertTo-Json -Depth 12 -Compress
  }
  Write-DispatchOwnershipRecord $ownershipRecordPath $ownershipRecord -CreateNew <# FLEET_ADMISSION_GUARD_LANE_OWNER_PUBLISHED_BEFORE_LEASE #>
  if (-not $integrationResume) {
    Assert-FleetExclusiveLeaseVacantForDispatch -RuntimeRoot $runtimeRoot <# FLEET_ADMISSION_GUARD_FLEET_LEASE_INSPECTION #>; Assert-FleetExclusiveLeaseVacantForDispatch -RuntimeRoot $runtimeRoot <# FLEET_ADMISSION_GUARD_FLEET_LEASE_REREAD #>
  } elseif (-not (Test-FleetAdmissionRecordExact (Get-ValidatedFleetAdmissionRecord $runtimeRoot) $resumeAdmission.record)) {
    throw 'INTEGRATION_RESUME_ADMISSION: changed before launch'
  }
  Write-WatchdogSpec 'launching'
  if (-not $integrationResume -and $LaneRole -eq 'implementation' -and $admissionIdentityMode -eq 'branch') {
    Import-Module (Join-Path $PSScriptRoot 'landed-integration-evidence.psm1') -Force -DisableNameChecking
    foreach ($owed in @(Get-RebaseOwed $runtimeRoot $admissionBranch $worktreeResolved)) {
      # A recovery dispatch already at R must not manufacture a start at R.
      $ancestor = @(& git -C $worktreeResolved merge-base --is-ancestor $owed.targetHead $admissionHead 2>&1)
      if ($LASTEXITCODE -eq 0 -and $ancestor.Count -eq 0) { [void](New-RebaseStart $owed $runtimeRoot $ownershipRecordPath -Prelaunch) }
    }
  }
  [IO.File]::WriteAllText($launchPromptFile, $composedPrompt, [Text.UTF8Encoding]::new($false))
  if ($LongProductGate) {
    $supervisor = Join-Path $PSScriptRoot 'long-product-gate.ps1'
    if (-not (Test-Path -LiteralPath $supervisor -PathType Leaf)) {
      throw 'dispatch-lane: long product gate supervisor is missing'
    }
    $launchArguments = @(
      '-NoProfile', '-NonInteractive', '-File', $supervisor,
      '-RuntimeRoot', $runtimeRoot, '-LaunchId', $launchId,
      '-Worktree', $worktreeResolved, '-Lane', $admissionLane,
      '-Branch', $admissionBranch, '-ClaimedHead', $admissionHead,
      '-ResultPath', $longProductGateResultPath
    )
  }
  $startParameters = @{
    FilePath = $exe
    ArgumentList = @($launchArguments)
    WorkingDirectory = $worktreeResolved
    RedirectStandardInput = $launchPromptFile
    RedirectStandardOutput = $stdoutPath
    RedirectStandardError = $stderrPath
    WindowStyle = "Hidden"
    PassThru = $true
  }
  if (-not (Get-Command Start-Process).Parameters.ContainsKey("Environment")) {
    throw "dispatch-lane: heavy admission requires PowerShell 7.4+ Start-Process -Environment; refusing to launch"
  }
  $originalNodeOptionsPresent = Test-Path "Env:NODE_OPTIONS"
  $originalNodeOptions = if ($originalNodeOptionsPresent) { [string]$env:NODE_OPTIONS } else { "" }
  $admissionConfiguration = [ordered]@{
    schemaVersion = 1
    guardPath = [IO.Path]::GetFullPath($admissionGuard)
    powershellPath = [IO.Path]::GetFullPath($admissionPowerShell)
    containerRoot = [IO.Path]::GetFullPath($(if ($TestRuntimeRoot) { Split-Path -Parent $worktreeResolved } else { $container }))
    worktree = [IO.Path]::GetFullPath($worktreeResolved)
    lane = $admissionLane
    originalNodeOptionsPresent = $originalNodeOptionsPresent
    originalNodeOptions = $originalNodeOptions
    originalScriptShellPresent = Test-Path "Env:npm_config_script_shell"
    originalScriptShell = if (Test-Path "Env:npm_config_script_shell") { [string]$env:npm_config_script_shell } else { "" }
  }
  if ($admissionIdentityMode -eq "branch") {
    $admissionConfiguration.branch = $admissionBranch
    $admissionConfiguration.head = $admissionHead
  } else {
    $admissionConfiguration.immutableHead = $admissionHead
  }
  $admissionEncoded = [Convert]::ToBase64String(
    [Text.Encoding]::UTF8.GetBytes(($admissionConfiguration | ConvertTo-Json -Compress))
  )
  $preloadOption = "--require=$([IO.Path]::GetFullPath($admissionPreload))"
  $childEnvironment = @{
    CHASE_SETS_INTEGRATION_RUNTIME = $runtimeRoot
    NODE_OPTIONS = $(if ([string]::IsNullOrWhiteSpace($originalNodeOptions)) { $preloadOption } else { "$originalNodeOptions $preloadOption" })
    npm_config_script_shell = [IO.Path]::GetFullPath((Get-Command node -CommandType Application -ErrorAction Stop | Select-Object -First 1 -ExpandProperty Source))
    CHASE_SETS_HEAVY_ADMISSION_CONFIG = $admissionEncoded
    CHASE_SETS_HEAVY_ADMISSION_ORIGINAL_NODE_OPTIONS = $originalNodeOptions
    CHASE_SETS_HEAVY_ADMISSION_ORIGINAL_SCRIPT_SHELL = $admissionConfiguration.originalScriptShell
    CHASE_SETS_HEAVY_ADMISSION_PNPM_SCRIPT_SHELL = "node-check-proxy"
  }
  if ($Harness -eq "claude") {
    foreach ($name in $claudeForegroundEnvironment.Keys) { $childEnvironment[$name] = $claudeForegroundEnvironment[$name] }
  }
  if ($integrationResume) {
    $childEnvironment['CHASE_SETS_INTERRUPTED_INTEGRATION_OWNER'] = $ownershipRecordPath
    $childEnvironment['GIT_EDITOR'] = 'true'
  }
  $startParameters["Environment"] = $childEnvironment

  if ($isCredentialIsolated) {
    $reviewIsolationRoot = Join-Path $tempRoot "chase-sets-$LaneRole-$launchId"
    New-Item -ItemType Directory -Path $reviewIsolationRoot | Out-Null

    $credentialNamesToRemove = if ($LaneRole -eq "decision") {
      @($providerCredentialNames + $githubCredentialNames)
    } else {
      @($providerCredentialNames)
    }
    foreach ($name in $credentialNamesToRemove) {
      $childEnvironment[$name] = $null
    }
    $childEnvironment["APPDATA"] = $reviewIsolationRoot
    $childEnvironment["XDG_CONFIG_HOME"] = $reviewIsolationRoot
    $childEnvironment["KUBECONFIG"] = Join-Path $reviewIsolationRoot "nonexistent-kubeconfig"

    # gh defaults to %APPDATA%\GitHub CLI on Windows. Review and planning pin
    # their original config so read-only GitHub authentication remains
    # available. Decision lanes receive an empty config root and no token.
    if ($LaneRole -eq "decision") {
      $childEnvironment["GH_CONFIG_DIR"] = Join-Path $reviewIsolationRoot "GitHub CLI"
      # Git for Windows can use GCM independently of gh and independently of
      # the inherited GH_* token variables. Disable credential helpers and all
      # interactive fallback in the decision child environment.
      $childEnvironment["GIT_CONFIG_COUNT"] = "1"
      $childEnvironment["GIT_CONFIG_KEY_0"] = "credential.helper"
      $childEnvironment["GIT_CONFIG_VALUE_0"] = ""
      $childEnvironment["GIT_TERMINAL_PROMPT"] = "0"
      $childEnvironment["GCM_INTERACTIVE"] = "never"
      # Command-scope config, askpass helpers and an SSH agent would otherwise
      # re-supply credentials; SSH runs in batch mode with no identities.
      $childEnvironment["GIT_CONFIG_PARAMETERS"] = $null
      $childEnvironment["GIT_ASKPASS"] = $null
      $childEnvironment["SSH_ASKPASS"] = $null
      $childEnvironment["SSH_AUTH_SOCK"] = $null
      $childEnvironment["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes -o IdentitiesOnly=yes -o IdentityFile=none -o IdentityAgent=none"
    } elseif ($env:GH_CONFIG_DIR) {
      $childEnvironment["GH_CONFIG_DIR"] = $env:GH_CONFIG_DIR
    } elseif ($env:APPDATA) {
      $childEnvironment["GH_CONFIG_DIR"] = Join-Path $env:APPDATA "GitHub CLI"
    }
  }

  # Admission and census above keep the launcher's original Normal priority.
  # Both agent and long-gate supervisor trees inherit this class on Windows.
  [Diagnostics.Process]::GetCurrentProcess().PriorityClass = $lanePriority.priorityClass
  $process = Start-Process @startParameters
  $priorityRecordPath = Join-Path $runtimeRoot "dispatch-priority-$launchId.json"
  $priorityRecord = [ordered]@{
    schemaVersion='lane-priority-launch/v1';launchId=$launchId;label=$Label
    priorityClass=[string][Diagnostics.Process]::GetCurrentProcess().PriorityClass
    prioritySource=$lanePriority.prioritySource;childPid=$process.Id
  }
  [IO.File]::WriteAllText("$priorityRecordPath.tmp", ($priorityRecord | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
  [IO.File]::Move("$priorityRecordPath.tmp", $priorityRecordPath)
  $startedRecord = [ordered]@{}
  foreach ($property in $ownershipRecord.GetEnumerator()) {
    $startedRecord[$property.Key] = $property.Value
  }
  $startedRecord.state = "started"
  $startedRecord.childPid = $process.Id
  $startedRecord.childStartIdentity = Get-DispatchProcessStartIdentity $process.Id
  if ($startedRecord.childStartIdentity) {
    $publishedRecord = Get-ValidatedDispatchOwnershipRecord $ownershipRecordPath $runtimeRoot $tempRoot
    if (Test-DispatchOwnershipRecordExact $publishedRecord $ownershipRecord) {
      Write-DispatchOwnershipRecord $ownershipRecordPath $startedRecord
      $ownershipRecord = $startedRecord
      try {
        Write-WatchdogSpec 'running' $process.Id $startedRecord.childStartIdentity
        $runningSpecPublished = $true
      } catch {
        # The exact child is already owned. Do not acknowledge an incomplete
        # publication or abandon its declaration, wait, and terminal accounting.
        Write-Warning "WATCHDOG_SPEC_PUBLICATION_DEGRADED: state=running launch=$launchId" -WarningAction Continue
      }
      if ($runningSpecPublished -and $StartAcknowledgementPath) {
        $acknowledgement = [ordered]@{
          schemaVersion='dispatch-start-ack/v1';requestIdentity=$StartRequestIdentity;label=$Label
          launchId=$launchId;ownershipRecordPath=[IO.Path]::GetFullPath($ownershipRecordPath)
          worktree=[IO.Path]::GetFullPath($worktreeResolved).TrimEnd('\','/');branch=$admissionBranch;head=$admissionHead
          harness=$Harness;model=$Model;effort=$Effort;row=[long]$Row;placement=$Placement
          state='started';childPid=[long]$process.Id;childStartIdentity=$startedRecord.childStartIdentity
          policyGeneration=[long]$dispatchRouting.policyGeneration;registryAuthorityDigest=[string]$dispatchRouting.registryAuthorityDigest
          family=[string]$dispatchRouting.family;slot=[string]$dispatchRouting.slot;usedLastKnownGood=[bool]$dispatchRouting.usedLastKnownGood
        }
        if ($LongProductGate) {
          $acknowledgement.longProductGate = [ordered]@{
            schema = 'long-product-gate/v1'; gate = 'test:scripts'
            resultPath = [IO.Path]::GetFullPath($longProductGateResultPath)
            hostWatchSeconds = $longProductGateHostWatchSeconds
            supervisorPid = [long]$process.Id; supervisorStartIdentity = $startedRecord.childStartIdentity
          }
        }
        if ($integrationResume) {
          $acknowledgement.schemaVersion = 'dispatch-start-ack/v2'
          $acknowledgement.interruptedIntegration = $ownershipRecord.interruptedIntegration
        }
        $acknowledgementBytes = [Text.UTF8Encoding]::new($false).GetBytes(($acknowledgement | ConvertTo-Json -Compress))
        $acknowledgementStream = [IO.File]::Open($startAcknowledgementFull,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::Read)
        try { $acknowledgementStream.Write($acknowledgementBytes,0,$acknowledgementBytes.Length);$acknowledgementStream.Flush($true) } finally { $acknowledgementStream.Dispose() }
      }
    } else {
      Write-Warning "dispatch-lane: ownership changed before child publication; preserving the record and resources"
    }
  } else {
    Write-Warning "dispatch-lane: child start identity was unavailable; retaining the launching record until the foreground child exits"
  }
  if ($resumeAdmission -and $startedRecord.childStartIdentity) {
    if (-not (Exit-FleetExclusiveAdmission $resumeAdmission)) { throw 'INTEGRATION_RESUME_ADMISSION: exact release failed' }
    $resumeAdmission = $null
  }
  Write-Output "dispatch-lane: pid $($process.Id)"
  $agentPoolsWork = $null
  if ($ownershipRecord.state -ceq 'started' -and -not $ExecutablePath -and -not $LongProductGate) {
    try {
      . (Join-Path $PSScriptRoot 'agentpools-lane-work.ps1')
      $controllerLane = $ReviewTarget -ceq 'controller'
      if ($LaneRole -cne 'review') {
        $controllerMarker = @(& git -C $worktreeResolved ls-tree --name-only $admissionHead -- '.orchestrator/controller-release-battery.ps1')
        if ($LASTEXITCODE -ne 0) { throw 'AgentPools work project could not be identified' }
        $controllerLane = $controllerMarker.Count -gt 0
      }
      $agentPoolsWork = Start-AgentPoolsLaneWork $launchId $controllerLane $Harness $Model $Effort $stdoutPath $runtimeRoot $ownershipRecord -Row $Row -Label $Label
      Wait-AgentPoolsLaneRoot $agentPoolsWork $process
    } catch {
      Write-Warning "AgentPools declaration observation failed (launch $launchId); continuing the lane." -WarningAction Continue
    }
  }
  $process.WaitForExit()
  $childExitCode = $process.ExitCode
  $observedChildExitCode = $childExitCode
  $terminalSpecPublished = $false
  try {
    Write-WatchdogSpec 'exited' $process.Id $startedRecord.childStartIdentity $childExitCode
    $terminalSpecPublished = $true
  } catch {
    Write-Warning "WATCHDOG_SPEC_PUBLICATION_DEGRADED: state=exited launch=$launchId" -WarningAction Continue
  } finally {
    if (-not $runningSpecPublished -and (($ownershipRecord.state -ceq 'started' -and $StartRequestIdentity) -or
        (-not $terminalSpecPublished -and $agentPoolsWork))) {
      try {
        . (Join-Path $PSScriptRoot 'agentpools-lane-work.ps1')
        Write-AgentPoolsTerminalEndEvidence $agentPoolsWork $startedRecord $childExitCode $runtimeRoot
      } catch { Write-Warning "Dispatch terminal recovery evidence unavailable (launch $launchId)." -WarningAction Continue }
    }
    if ($agentPoolsWork) {
      try { Complete-AgentPoolsLaneWork $agentPoolsWork }
      catch { Write-Warning "AgentPools terminal declaration failed (launch $launchId)." -WarningAction Continue }
    }
  }
  if ($Harness -eq "claude" -and $childExitCode -eq 0) {
    $audit = Test-ClaudeStreamJsonCompletion $stdoutPath
    if (-not $audit.accepted) {
      [Console]::Error.WriteLine("dispatch-lane: Claude success rejected for label '$Label' in '$worktreeResolved'; lane ownership remains incomplete and the transcript is preserved at '$stdoutPath'.")
      foreach ($diagnostic in $audit.diagnostics) {
        [Console]::Error.WriteLine("dispatch-lane: $diagnostic")
      }
      $childExitCode = 1
    }
  }
} finally {
  if ($process) {
    $process.Dispose()
  }
  $resumeStillStopped = $false
  if ($integrationResume -and $ownershipRecordPath -and $ownershipRecord) {
    $resumeIdentity = Get-DispatchGitIdentity $worktreeResolved
    $resumeStillStopped = $resumeIdentity.status -cne 'ok' -or [string]::IsNullOrWhiteSpace($resumeIdentity.branch)
    if (-not $resumeStillStopped) {
      try {
        [void](Complete-InterruptedIntegration $integrationResume.obligation $runtimeRoot $ownershipRecordPath)
        [void](Read-RebaseCompletion $integrationResume.obligation $runtimeRoot)
      } catch {
        [Console]::Error.WriteLine("INTEGRATION_RESUME_COMPLETION: $($_.Exception.Message)")
        $childExitCode = 1
      }
    }
  }
  if (-not $integrationResume -and $LaneRole -eq 'implementation' -and $admissionIdentityMode -eq 'branch' -and $launchId -and $ownershipRecordPath -and $ownershipRecord -and
      (Test-Path -LiteralPath (Join-Path $runtimeRoot "integration-ordinary-conflict-$launchId.json") -PathType Leaf)) {
    # #9334: a LIVE ordinary author captured its own first canonical conflict.
    # A clean attached result completes through the ordinary validator; a still
    # detached stop completes nothing and keeps its bytes for host judgment.
    try {
      Import-Module (Join-Path $PSScriptRoot 'landed-integration-evidence.psm1') -Force -DisableNameChecking
      [void](Complete-OrdinaryLiveLane $runtimeRoot $ownershipRecordPath)
    } catch {
      [Console]::Error.WriteLine("INTEGRATION_RESUME_COMPLETION: $($_.Exception.Message)")
      $childExitCode = 1
    }
  }
  if (-not $resumeStillStopped -and $LaneRole -eq 'implementation' -and $admissionIdentityMode -eq 'branch' -and $ownershipRecordPath -and $ownershipRecord) {
    $consumer = Join-Path $PSScriptRoot 'landed-integration-consume.ps1'
    if (Test-Path -LiteralPath $consumer -PathType Leaf) {
      try {
        $consumerArguments = @{
          Branch = $admissionBranch; Worktree = $worktreeResolved; RuntimeRoot = $runtimeRoot
          HistoryPath = (Join-Path $runtimeRoot 'dispatch-log.jsonl')
          AcceptingOwnerRecordPath = $ownershipRecordPath; AcceptingOwnerLaunchId = $launchId
          AcceptingOwnerRecord = [ref]$ownershipRecord
        }
        if ($OwedReleaseScanObservedPath) { $consumerArguments.ReleaseScanObservedPath = $OwedReleaseScanObservedPath }
        if ($OwedReleaseScanContinuePath) { $consumerArguments.ReleaseScanContinuePath = $OwedReleaseScanContinuePath }
        & $consumer @consumerArguments | Out-Null
        if ($LASTEXITCODE -ne 0 -and ($null -eq $childExitCode -or $childExitCode -eq 0)) { $childExitCode = 1 }
      } catch {
        [Console]::Error.WriteLine("dispatch-lane: owed integration consumer failed: $($_.Exception.Message)")
        if ($null -eq $childExitCode -or $childExitCode -eq 0) { $childExitCode = 1 }
      }
    }
  }
  if ($ownershipRecordPath -and $ownershipRecord) {
    $dispatchCleanupProven = Remove-DispatchLaunchResources $ownershipRecordPath $ownershipRecord $runtimeRoot $tempRoot
    if (-not $dispatchCleanupProven) {
      Write-Warning "dispatch-lane: exact launch cleanup was not proven; the validated ownership record was preserved for a later dispatch"
    }
    if ($LongProductGate -and $dispatchCleanupProven -and (Test-Path -LiteralPath $longProductGateResultPath -PathType Leaf)) {
      try {
        $result = [IO.File]::ReadAllText($longProductGateResultPath) | ConvertFrom-Json -DateKind String -ErrorAction Stop
        $same = $result.schema -ceq 'long-product-gate/v1' -and
          $result.launchId -ceq $launchId -and $result.gate -ceq 'test:scripts' -and
          $result.lane -ceq $admissionLane -and $result.worktree -ceq ([IO.Path]::GetFullPath($worktreeResolved).TrimEnd('\','/')) -and
          $result.branch -ceq $admissionBranch -and $result.head -ceq $admissionHead -and
          $result.status -cin @('verifier-passed','incomplete')
        if ($same) {
          $finalResult = [ordered]@{}
          foreach ($property in $result.PSObject.Properties) { $finalResult[$property.Name] = $property.Value }
          $finalResult.dispatchReleased = $true
          $finalResult.dispatchReleasedUtc = [DateTime]::UtcNow.ToString('o')
          $finalResult.dispatchExit = [int]$childExitCode
          $finalResult.status = if ($childExitCode -eq 0 -and $result.status -ceq 'verifier-passed') { 'passed' } else { 'incomplete' }
          $temporaryResult = "$longProductGateResultPath.$([guid]::NewGuid().ToString('N')).tmp"
          try {
            [IO.File]::WriteAllText($temporaryResult, ($finalResult | ConvertTo-Json -Depth 8 -Compress), [Text.UTF8Encoding]::new($false))
            [IO.File]::Move($temporaryResult, $longProductGateResultPath, $true)
          } finally {
            Remove-Item -LiteralPath $temporaryResult -Force -ErrorAction SilentlyContinue
          }
        }
      } catch {
        [Console]::Error.WriteLine("dispatch-lane: long product gate result finalization refused: $($_.Exception.Message)")
      }
    }
  }
  if ($integrationResume -and $null -ne $observedChildExitCode -and $childExitCode -ne $observedChildExitCode -and $startedRecord.childStartIdentity) {
    try { Write-WatchdogSpec 'exited' $startedRecord.childPid $startedRecord.childStartIdentity $childExitCode }
    catch { Write-Warning "WATCHDOG_SPEC_PUBLICATION_DEGRADED: state=exited launch=$launchId" -WarningAction Continue }
  }
}

exit $childExitCode
} finally {
  if ($resumeAdmission) {
    if (-not (Exit-FleetExclusiveAdmission $resumeAdmission)) { Write-Warning 'INTEGRATION_RESUME_ADMISSION: exact admission cleanup refused' }
  }
}
