[CmdletBinding()]
param(
  [string]$GuardRevision = '',
  [ValidateSet('', 'hard-coded-15s', 'ceiling-removed')][string]$Mutant = ''
)

$ErrorActionPreference = 'Stop'
(Get-Process -Id $PID).PriorityClass = 'BelowNormal'
function Assert-True($Condition, [string]$Message) {
  if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
}
function Read-Source([string]$Name) {
  if (-not $GuardRevision) { return [IO.File]::ReadAllText((Join-Path $PSScriptRoot $Name)) }
  $lines = @(& git -C (Split-Path -Parent $PSScriptRoot) show "${GuardRevision}:.orchestrator/$Name")
  if ($LASTEXITCODE -ne 0) { throw "cannot read $Name at $GuardRevision" }
  return $lines -join "`n"
}
$guard = Read-Source 'invoke-heavy-verifier.ps1'
$script:heavyRoutingSnapshotModule = Join-Path $PSScriptRoot 'review-head-contract.psm1'
$tokens = $null; $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseInput($guard, [ref]$tokens, [ref]$errors)
Assert-True ($errors.Count -eq 0) 'guard parses'
foreach ($definition in $ast.FindAll({ param($n)
    $n -is [Management.Automation.Language.FunctionDefinitionAst]
  }, $false)) {
  . ([scriptblock]::Create($definition.Extent.Text))
}
# The waiter protocol fixture is independent of the caller's budget selection.
$budget = 24000
. (Join-Path $PSScriptRoot 'dispatch-ownership.ps1')
function Get-HeavyCallerBinding {
  $evaluation = @{ watch = [pscustomobject]@{ ElapsedMilliseconds = 0 }; deadline = $budget }
  Get-HeavyCallerObservation $evaluation $budget
}

# Exercise the actual publisher and actual binding call site, not a parallel
# test implementation. The census stops at a sentinel before any OS authority.
$temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/')
$root = Join-Path $temp ('heavy-holder-deadline-' + [guid]::NewGuid().ToString('N'))
try {
  [IO.Directory]::CreateDirectory((Join-Path $root '.orchestrator')) | Out-Null
  foreach ($number in 1..12) {
    [IO.File]::WriteAllText((Join-Path $root ".orchestrator/dispatch-launch-$number.json"), '{}')
  }
  $container = $root
  $isAttachedAdmission = $true
  $GuardedPid = 9012
  $GuardedProcessStartUtc = '2026-01-01T00:00:00Z'
  $AdmissionNonce = 'b' * 32
  $admissionResultFull = Join-Path $root 'result.json'
  $script:admissionPendingSequence = 0
  $observedCensus = @{}
  function Get-LiveDispatchOwnership {
    param($RuntimeRoot, $TempRoot, $ContainerRoot, $DeadlineMs, $GitIdentityResolver, [switch]$IncludeAttachedProduct)
    $pending = Get-Content -LiteralPath "$admissionResultFull.pending" -Raw | ConvertFrom-Json
    Assert-True ($pending.nonce -ceq $AdmissionNonce) 'pending nonce is bound to this holder'
    Assert-True ($pending.sequence -eq $script:expectedSequence) 'each census publishes fresh progress'
    Assert-True (-not (Test-Path -LiteralPath $admissionResultFull)) 'pending never publishes acceptance'
    $observedCensus.budgetMs = $pending.budgetMs
    $observedCensus.deadlineMs = $DeadlineMs
    throw 'fixture-census-observed'
  }
  $script:expectedSequence = 1
  $binding = Get-HeavyCallerBinding
  Assert-True ($binding.Reason -like '*fixture-census-observed*') "binding publishes before census: $($binding.Reason)"
  Assert-True ($observedCensus.budgetMs -eq 24000 -and $observedCensus.deadlineMs -eq 24000) 'uncapped observation and census each receive the 24s remaining budget'

  # Hold the pending target with the waiter's libuv sharing mode. A failed
  # replacement must not become eligibility authority or retry indefinitely.
  $script:pendingRetrySleeps = 0
  $releaseReaderOnRetry = $false
  function Start-Sleep {
    param([int]$Milliseconds)
    Assert-True ($Milliseconds -eq 10) 'pending retry uses the bounded 10ms interval'
    $script:pendingRetrySleeps++
    Assert-True ($script:pendingRetrySleeps -le 9) 'pending replace has at most ten attempts'
    [Threading.Thread]::Sleep($Milliseconds)
    if ($releaseReaderOnRetry -and $script:pendingRetrySleeps -eq 3) { $reader.Dispose() }
  }
  $reader = [IO.File]::Open("$admissionResultFull.pending", [IO.FileMode]::Open,
    [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
  try {
    $binding = Get-HeavyCallerBinding
    Assert-True ($binding.Reason -like '*fixture-census-observed*') "locked pending must not refuse eligibility: $($binding.Reason)"
    Assert-True ($script:pendingRetrySleeps -eq 9) 'persistent reader exhausts exactly ten attempts'
    Assert-True (@(Get-ChildItem -LiteralPath $root -Filter '*.tmp').Count -eq 0) 'skipped heartbeat cleans its temporary file'
    Write-Output 'PASS locked pending: bounded skip preserves census and previous heartbeat; no temporary file'

    # Reuse sequence 2 in this synthetic fixture. Release at the third retry
    # sleep so the retry branch is deterministic even on a loaded host.
    $script:admissionPendingSequence = 1
    $script:expectedSequence = 2
    $script:pendingRetrySleeps = 0
    $releaseReaderOnRetry = $true
    $binding = Get-HeavyCallerBinding
    Assert-True ($binding.Reason -like '*fixture-census-observed*') "released pending reader permits retry: $($binding.Reason)"
    Assert-True ($script:pendingRetrySleeps -eq 3) 'replacement succeeds after reader release at 30ms of retry sleep'
    Assert-True (@(Get-ChildItem -LiteralPath $root -Filter '*.tmp').Count -eq 0) 'successful retry leaves no temporary file'
    Write-Output 'PASS released pending reader: retry publishes sequence 2 after three bounded sleeps'
  } finally {
    $reader.Dispose()
    Remove-Item Function:Start-Sleep
  }
  $isAttachedAdmission = $false
  Write-AdmissionPending 24000
  $pending = Get-Content -LiteralPath "$admissionResultFull.pending" -Raw | ConvertFrom-Json
  Assert-True ($pending.sequence -eq 2) 'non-attached callers do not publish pending'
  Write-Output 'PASS actual holder publisher: nonce, exact budget, increasing sequence, non-attached no-op'
  $isAttachedAdmission = $true
  $admissionResultFull = Join-Path $root 'missing/result.json'
  $writeFailed = $false
  try { Write-AdmissionPending 24000 } catch { $writeFailed = $true }
  Assert-True $writeFailed 'missing admission root still fails fast at temporary-file creation'
  Write-Output 'PASS missing admission root: temporary-file write failure still propagates'

  [void][IO.Directory]::CreateDirectory((Join-Path $container 'main/.git'))
  $admissionResultFull = Join-Path $root 'result.json'
  $script:expectedSequence = $script:admissionPendingSequence + 1
  $observationBudget = @{ watch = [pscustomobject]@{ ElapsedMilliseconds = 0 }; deadline = 90000 }
  $binding = Get-HeavyCallerObservation $observationBudget 90000
  Assert-True ($binding.Reason -like '*fixture-census-observed*') "product binding publishes before census: $($binding.Reason)"
  Assert-True ($observedCensus.deadlineMs -eq (Get-DispatchFleetCensusDeadlineMs)) 'product census receives the shared fleet cap'

  # Send the actual published budget into the production acquire VM. Only its
  # I/O and clock are synthetic; no holder, heavy body or lock is started.
  $inputJson = @{ source = (Read-Source 'heavy-slot.cjs'); budgetMs = $budget
    productBudgetMs = $observedCensus.budgetMs; mutant = $Mutant } | ConvertTo-Json -Compress
  $inputJson | & node (Join-Path $PSScriptRoot 'fixtures/heavy-holder-deadline.cjs')
  if ($LASTEXITCODE -ne 0) { throw "holder deadline controls failed (exit $LASTEXITCODE)" }
  Assert-True ($observedCensus.budgetMs -eq 90000) 'product heartbeat keeps the full 90s remaining observation budget'
} finally {
  $resolved = [IO.Path]::GetFullPath($root)
  Assert-True ($resolved.StartsWith($temp + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) 'cleanup remains in owned temp root'
  Assert-True ((Split-Path -Leaf $resolved) -like 'heavy-holder-deadline-*') 'cleanup has owned prefix'
  Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue
}
