$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'agentpools-lane-work.ps1')

$root = [IO.Directory]::CreateTempSubdirectory('agentpools-lane-work-').FullName
$path = Join-Path $root 'test-lane.jsonl'
$sid = '10000000-0000-7000-8000-000000000001'
$otherSid = '10000000-0000-7000-8000-000000000002'
$id = '20000000-0000-4000-8000-000000000001'
$script:requests = [Collections.Generic.List[object]]::new()
$script:fail = [Collections.Generic.Queue[bool]]::new()
$script:replies = [Collections.Generic.Queue[object]]::new()
$script:assertions = 0
$script:lifecycleProcess = $null
$script:endFailures = 0
$savedPoolUrl = $env:AGENT_POOLS_URL
$script:legacyTerminal = $false

function Assert-LaneWork([bool]$Condition, [string]$Message) {
  $script:assertions++
  if (-not $Condition) { throw $Message }
}

# Intercept only the HTTP seam. No model, native provider or live POST.
function Invoke-WebRequest {
  [CmdletBinding()]
  param($Uri,$Method,[switch]$NoProxy,[switch]$SkipHttpErrorCheck,$Headers,$ContentType,$Body,$MaximumRedirection,
    $ConnectionTimeoutSeconds,$OperationTimeoutSeconds)
  Assert-LaneWork ($Uri -ceq "$script:expectedOrigin/api/work" -and $Method -ceq 'Post' -and $NoProxy) 'resolved HTTPS POST transport'
  Assert-LaneWork ($ContentType -ceq 'application/json' -and $Headers.Origin -ceq $script:expectedOrigin) 'same-origin JSON'
  Assert-LaneWork ($MaximumRedirection -eq 0 -and $ConnectionTimeoutSeconds -eq 2 -and $OperationTimeoutSeconds -eq 2) 'bounded non-redirecting write'
  $request = ConvertFrom-Json -InputObject $Body -AsHashtable
  if ($script:lifecycleProcess) {
    if ($request.ended) {
      Assert-LaneWork ($script:lifecycleProcess.exited -and $script:lifecycleProcess.terminalAttempted) 'terminal transport follows verified wait and exact terminal watchdog publication attempt'
    } else {
      Assert-LaneWork (-not $script:lifecycleProcess.exited) 'start and root reconciliation precede child exit'
    }
  }
  $script:requests.Add($request)
  if ($script:legacyTerminal -and $request.ended -and $request.Contains('label')) {
    return @{StatusCode=400;Content='{"error":"unknown field label"}'}
  }
  if ($request.ended -and $script:endFailures -gt 0) { $script:endFailures--; throw 'mock terminal transport failed' }
  if ($script:fail.Count -gt 0 -and $script:fail.Dequeue()) { throw 'mock transport stopped receiving' }
  if ($script:replies.Count -gt 0) { return $script:replies.Dequeue() }
  [pscustomobject]@{StatusCode=200}
}

function Set-RootRecord([string]$Contents) { [IO.File]::WriteAllText($path, $Contents) }

try {
  $script:expectedOrigin = 'https://pool.example.invalid:9443'
  $env:AGENT_POOLS_URL = "$script:expectedOrigin/"
  Assert-LaneWork (Send-AgentPoolsLaneWork @{id=$id;ended=$true} 'test') 'configured origin accepted'
  $script:requests.Clear()
  $env:AGENT_POOLS_URL = 'https://pool.example.invalid:9443/#fragment'
  Assert-LaneWork (-not (Send-AgentPoolsLaneWork @{id=$id;ended=$true} 'test' 3>$null) -and
    $script:requests.Count -eq 0) 'invalid origin makes no request'
  $env:AGENT_POOLS_URL = $null
  $script:expectedOrigin = 'https://ms-a2-1.tail1b83c7.ts.net:8443'
  $codex = '{"type":"thread.started","thread_id":"' + $sid + '"}'
  $claude = '{"type":"system","subtype":"init","session_id":"' + $sid + '","plugins":[]}'
  foreach ($case in @(
    @{provider='codex';bytes=$codex+"`n";expected=$sid},
    @{provider='claude';bytes=$claude+"`r`n";expected=$sid},
    @{provider='codex';bytes=$codex;expected=$null},
    @{provider='claude';bytes=$codex+"`n";expected=$null},
    @{provider='codex';bytes='{"type":"item.completed","thread_id":"'+$sid+'"}'+"`n"+$codex+"`n";expected=$null},
    @{provider='codex';bytes='{"type":"thread.started","thread_id":["'+$sid+'"]}'+"`n";expected=$null},
    @{provider='codex';bytes='{"type":"thread.started","thread_id":"'+$sid+'","thread_id":"'+$otherSid+'"}'+"`n";expected=$null},
    @{provider='codex';bytes='{"type":"THREAD.STARTED","thread_id":"'+$sid+'"}'+"`n";expected=$null},
    @{provider='claude';bytes='{"type":"system","subtype":"status","session_id":"'+$sid+'"}'+"`n";expected=$null},
    @{provider='codex';bytes=(' '*65536)+$codex+"`n";expected=$null}
  )) {
    Set-RootRecord $case.bytes
    Assert-LaneWork ((Get-AgentPoolsLaneRootSid $case.provider $path) -ceq $case.expected) 'bounded native first root record'
  }

  Set-RootRecord ($claude+"`n"+'{"type":"result","session_id":"'+$otherSid+'","model":"switched-model","effort":"low"}'+"`n")
  $work = Start-AgentPoolsLaneWork $id $true 'claude' 'claude-opus' 'high' $path
  Assert-LaneWork ($work.accepted -and $work.rootAccepted -and $work.rootSid -ceq $sid) 'native Claude init supplies this lane root, not a later session'
  $first = $script:requests[0]
  Assert-LaneWork ($first.id -ceq $id -and $first.rootSid -ceq $sid -and $first.provider -ceq 'claude' -and
    $first.project -ceq 'chase-sets-controller' -and $first.kind -ceq 'controller-lane' -and
    $first.model -ceq 'claude-opus' -and $first.effort -ceq 'high') 'controller declaration identity'
  Complete-AgentPoolsLaneWork $work
  Assert-LaneWork ($script:requests[1].id -ceq $id -and $script:requests[1].ended -eq $true -and $script:requests[1].Count -eq 2) 'terminal-only known identity'
  $script:requests.Clear()

  $nextId = '20000000-0000-4000-8000-000000000002'
  $nextPath = Join-Path $root 'next-lane.jsonl'
  [IO.File]::WriteAllText($nextPath, $claude.Replace($sid,$otherSid)+"`n")
  $next = Start-AgentPoolsLaneWork $nextId $true 'claude' 'claude-opus' 'high' $nextPath
  Assert-LaneWork ($script:requests[0].id -ceq $nextId -and $next.rootSid -ceq $otherSid -and
    $next.rootSid -cne $work.rootSid) 'second lane uses its own launched session, not the first lane root'
  Complete-AgentPoolsLaneWork $next
  Assert-LaneWork ($script:requests[1].id -ceq $nextId -and $script:requests[1].ended -and
    $script:requests[1].Count -eq 2) 'second lane terminates its own declaration only'
  $script:requests.Clear()

  # A root arrives after acknowledged start. Test the same stable launch ID
  # through root attachment, adopt/replay and a dropped terminal response.
  Set-RootRecord $codex
  $work = Start-AgentPoolsLaneWork $id $false 'codex' 'gpt-6.2-sol' 'high' $path -Row 11 -Label 'product-review'
  Assert-LaneWork ($work.accepted -and -not $work.rootSid -and -not $script:requests[0].Contains('rootSid')) 'declare before a complete root is visible'
  Assert-LaneWork ($script:requests[0].project -ceq 'chase-sets' -and $script:requests[0].kind -ceq 'product-lane' -and
    $script:requests[0].row -is [string] -and $script:requests[0].row -ceq '11' -and $script:requests[0].label -ceq 'product-review') 'product declaration includes the actual row as a string and lane label'
  $child = [pscustomobject]@{path=$path;record=$codex+"`n";polls=0}
  $child | Add-Member ScriptMethod WaitForExit {
    param([int]$Milliseconds)
    $this.polls++
    [IO.File]::WriteAllText($this.path,$this.record)
    return $false
  }
  Wait-AgentPoolsLaneRoot $work $child
  Assert-LaneWork ($child.polls -eq 1 -and $work.rootAccepted -and $script:requests[1].rootSid -ceq $sid -and
    $script:requests[1].id -ceq $id -and $script:requests[1].row -ceq '11' -and $script:requests[1].label -ceq 'product-review') 'root update uses existing declaration ID and routing metadata'
  Wait-AgentPoolsLaneRoot $work $child
  Assert-LaneWork ($script:requests.Count -eq 2 -and $child.polls -eq 1) 'already observed root is not polled or repeated'
  $adopted = Start-AgentPoolsLaneWork $id $false 'codex' 'gpt-6.2-sol' 'high' $path
  Assert-LaneWork ($adopted.rootAccepted -and $script:requests[2].id -ceq $id) 'adopt/replay never changes the launch ID'
  $script:fail.Enqueue($true)
  Complete-AgentPoolsLaneWork $work 3>$null
  Assert-LaneWork ($script:requests.Count -eq 5 -and $script:requests[3].ended -and $script:requests[4].ended -and
    $script:requests[3].id -ceq $script:requests[4].id) 'terminal retry is the same idempotent event'
  $script:requests.Clear()

  foreach ($unsupported in @('row','label')) {
    $script:replies.Enqueue([pscustomobject]@{StatusCode=400;Content=('{"error":"unknown field '+$unsupported+'"}')})
    $legacy=Start-AgentPoolsLaneWork $id $false 'codex' 'gpt-6.2-sol' 'high' $path -Row 11 -Label 'product-review'
    Assert-LaneWork ($legacy.accepted -and $script:requests.Count -eq 2 -and $script:requests[0].row -ceq '11' -and
      $script:requests[1].id -ceq $id -and $script:requests[1].rootSid -ceq $sid -and
      -not $script:requests[1].Contains('row') -and -not $script:requests[1].Contains('label')) 'legacy refusal retries the same declaration once without optional metadata'
    $script:requests.Clear()
  }
  foreach ($response in @(@{StatusCode=400;Content='{"error":"id is required"}'},@{StatusCode=503;Content='{"error":"unknown field row"}'})) {
    $script:replies.Enqueue([pscustomobject]$response)
    $refused=Start-AgentPoolsLaneWork $id $false 'codex' 'gpt-6.2-sol' 'high' $path -Row 11 -Label 'product-review' 3>$null
    Assert-LaneWork (-not $refused.accepted -and $script:requests.Count -eq 1) 'unrelated refusal cannot trigger the legacy metadata retry'
    $script:requests.Clear()
  }
  $null=Start-AgentPoolsLaneWork $id $false 'codex' 'gpt-6.2-sol' 'high' $path -Row 0 -Label ('a'*101)
  Assert-LaneWork (-not $script:requests[0].Contains('row') -and -not $script:requests[0].Contains('label')) 'no selected routing row and an overlength label leave baseline declaration intact'
  $script:requests.Clear()

  $script:replies.Enqueue(@{StatusCode=503})
  $legacyEnd = Start-AgentPoolsLaneWork $id $false 'codex' 'gpt-6.2-sol' 'high' $path -Row 11 -Label 'product-review' 3>$null
  $script:replies.Enqueue(@{StatusCode=503})
  $script:legacyTerminal = $true
  try { Complete-AgentPoolsLaneWork $legacyEnd 3>$null }
  finally { $script:legacyTerminal = $false }
  $ends = @($script:requests | Where-Object ended)
  Assert-LaneWork (-not $legacyEnd.accepted -and $ends.Count -eq 2 -and
    @($ends | Where-Object { $_.Contains('row') -or $_.Contains('label') -or $_.id -cne $id -or $_.rootSid -cne $sid }).Count -eq 0) "unconfirmed legacy start retains baseline terminal identity in exactly two requests (got $($ends.Count))"
  $script:requests.Clear()

  foreach ($boundary in @(1,15)) {
    $longestLabel = 'a'*100
    $null=Start-AgentPoolsLaneWork $id $false 'codex' 'gpt-6.2-sol' 'high' $path -Row $boundary -Label $longestLabel
    Assert-LaneWork ($script:requests[0].row -is [string] -and $script:requests[0].row -ceq [string]$boundary -and
      $script:requests[0].label -ceq $longestLabel) 'first and last rows and a 100-character label reach the wire'
    $script:requests.Clear()
  }

  # The same running child can recover a rejected start even if its root was
  # already visible, or attach a root after more than a minute has elapsed.
  foreach ($lateRoot in @($false,$true)) {
    $script:requests.Clear()
    Set-RootRecord $(if ($lateRoot) { $codex } else { $codex+"`n" })
    if (-not $lateRoot) { $script:fail.Enqueue($true) }
    $reconciled = Start-AgentPoolsLaneWork $id $false 'codex' 'gpt-6.2-sol' 'high' $path 3>$null
    $running = [pscustomobject]@{path=$path;record=$codex+"`n";waited=0;waits=[Collections.Generic.List[int]]::new();lateRoot=$lateRoot}
    $running | Add-Member ScriptMethod WaitForExit {
      param([int]$Milliseconds)
      $this.waits.Add($Milliseconds)
      $this.waited += $Milliseconds
      if ($this.lateRoot -and $this.waited -gt 60000) { [IO.File]::WriteAllText($this.path,$this.record) }
      return ($this.waits.Count -ge 16)
    }
    Wait-AgentPoolsLaneRoot $reconciled $running
    Assert-LaneWork ($reconciled.accepted -and $reconciled.rootAccepted -and $reconciled.rootSid -ceq $sid -and $script:requests.Count -eq 2 -and
      $script:requests[1].id -ceq $id -and $script:requests[1].rootSid -ceq $sid -and -not $script:requests[1].ended) 'running child reconciles start and root on the same launch before terminal'
    Assert-LaneWork ($running.waits.Count -gt 0 -and ($running.waits | Measure-Object -Maximum).Maximum -le 30000 -and
      (-not $lateRoot -or $running.waited -gt 60000)) 'bounded retry intervals do not impose a 60-second root deadline'
  }
  $script:requests.Clear()

  # Transport unavailable throughout. Callers still receive scoped local state
  # and terminal retry stays bounded with enough identity for a fresh upsert.
  foreach ($n in 1..3) { $script:fail.Enqueue($true) }
  $unavailable = Start-AgentPoolsLaneWork $id $false 'codex' 'gpt-6.2-sol' 'high' $path -Row 11 -Label 'product-review' 3>$null
  Complete-AgentPoolsLaneWork $unavailable 3>$null
  Assert-LaneWork (-not $unavailable.accepted -and $script:requests.Count -eq 3 -and
    $script:requests[2].ended -and $script:requests[2].project -ceq 'chase-sets' -and
    $script:requests[2].rootSid -ceq $sid -and $script:requests[2].id -ceq $id -and -not $script:requests[2].Contains('row') -and
    -not $script:requests[2].Contains('label')) 'no transport failure escapes, terminal retains baseline identity only'

  $parseErrors = $null
  $launcher = Join-Path $PSScriptRoot 'dispatch-lane.ps1'
  $ast = [Management.Automation.Language.Parser]::ParseFile($launcher, [ref]$null, [ref]$parseErrors)
  Assert-LaneWork ($parseErrors.Count -eq 0) 'canonical dispatcher parses'
  $startHook = $ast.Find({param($n) $n -is [Management.Automation.Language.IfStatementAst] -and
    $n.Clauses[0].Item2.Extent.Text.Contains('Start-AgentPoolsLaneWork') -and
    $n.Clauses[0].Item1.Extent.Text.Contains('$ownershipRecord.state')}, $true)
  Assert-LaneWork ($null -ne $startHook) 'canonical launcher contains a verified start hook'
  $runningHook = $ast.Find({param($n) $n -is [Management.Automation.Language.TryStatementAst] -and
    $n.Body.Extent.Text.Contains("Write-WatchdogSpec 'running'") -and
    $n.CatchClauses.Count -and $n.CatchClauses[0].Extent.Text.Contains('WATCHDOG_SPEC_PUBLICATION_DEGRADED: state=running')}, $true)
  $ackHook = $ast.Find({param($n) $n -is [Management.Automation.Language.IfStatementAst] -and
    $n.Clauses[0].Item1.Extent.Text -ceq '$runningSpecPublished -and $StartAcknowledgementPath'}, $true)
  Assert-LaneWork ($runningHook -and $ackHook -and $runningHook.Parent -eq $ackHook.Parent -and
    $runningHook.Extent.StartOffset -lt $startHook.Extent.StartOffset) 'successful running publication gates acknowledgement, not the later owner-bound start hook'
  $terminalHook = $ast.Find({param($n) $n -is [Management.Automation.Language.TryStatementAst] -and
    $n.Body.Extent.Text.Contains("Write-WatchdogSpec 'exited'") -and
    $n.Finally -and $n.Finally.Extent.Text.Contains('Complete-AgentPoolsLaneWork')}, $true)
  Assert-LaneWork ($null -ne $terminalHook -and $terminalHook.Parent -eq $startHook.Parent) 'canonical start, foreground wait and terminal proof share the lifecycle'
  $source = [IO.File]::ReadAllText($launcher)
  $lifecycle = $source.Substring($startHook.Extent.StartOffset, $terminalHook.Extent.EndOffset - $startHook.Extent.StartOffset)
  $guard = $startHook.Clauses[0].Item1.Extent.Text
  $fixture = Join-Path $root 'lifecycle.ps1'
  $startOnly = Join-Path $root 'start-only.ps1'
  $mutant = Join-Path $root 'unconditional-start.ps1'
  foreach ($name in 'agentpools-lane-work.ps1','agentpools-endpoint.ps1') {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot $name) -Destination $root
  }
  $lifecycle = "$($runningHook.Extent.Text)`n$lifecycle"
  [IO.File]::WriteAllText($fixture, $lifecycle)
  [IO.File]::WriteAllText($startOnly, $startHook.Extent.Text)
  [IO.File]::WriteAllText($mutant, $lifecycle.Replace($guard, '$true'))

  $proofPath = Join-Path $root "agentpools-lane-end-$id.receipt"
  $terminalPath = "$proofPath.terminal"
  function New-LifecycleOwner([string]$State) {
    @{state=$State; launchId=$id; label='test-lane'; head=('a'*40); branch='test-branch'; worktree=$root; transcriptPath=$path
      launcherPid=1900000001; launcherStartIdentity='2026-12-04T20:00:00.0000000Z'; childPid=1900000002; childStartIdentity='2026-12-04T20:00:01.0000000Z'}
  }
  function Invoke-LifecycleFixture($Variant, [string]$Script = $fixture) {
    $ownershipRecord = New-LifecycleOwner $Variant.state
    $ExecutablePath = if ($Variant.fake) { 'fake.exe' }
    $LongProductGate = $Variant.verifier
    $launchId=$id; $ReviewTarget=if ($Variant.product) { 'product' } else { 'controller' }; $LaneRole='review'
    $Harness='codex'; $Model='gpt-6.2-sol'; $Effort='high'; $Row=11; $Label=$ownershipRecord.label; $stdoutPath=$path; $runtimeRoot=$root
    $agentPoolsWork=$null; $startedRecord=$ownershipRecord; $runningSpecPublished=$false
    $process = [pscustomobject]@{Id=$ownershipRecord.childPid;ExitCode=17;exited=$false;receipt=$false;terminalAttempted=$false;waited=0;path=$path;record=$codex+"`n";lateRoot=$Variant.lateRoot}
    $process | Add-Member ScriptMethod WaitForExit {
      if ($args.Count -eq 0) { $this.exited=$true; return }
      $this.waited += $args[0]
      if ($this.lateRoot -and $this.waited -ge 60000) { [IO.File]::WriteAllText($this.path,$this.record) }
      return $this.waited -gt 120000
    }
    function Write-WatchdogSpec($Status,$PidValue,$Identity,$Code) {
      if ($Status -ceq 'running') {
        if ($Variant.failRunningSpec) { throw 'synthetic running publication refusal' }
        return
      }
      $process.terminalAttempted = $process.exited -and $Status -ceq 'exited' -and $PidValue -eq $process.Id -and $Identity -ceq $ownershipRecord.childStartIdentity -and $Code -eq 17
      if ($Variant.failTerminalSpec) { throw 'synthetic terminal publication refusal' }
      $process.receipt = $process.terminalAttempted
    }
    $script:requests.Clear()
    [IO.File]::Delete($proofPath)
    [IO.File]::Delete($terminalPath)
    Set-RootRecord $(if ($Variant.lateRoot) { $codex } else { $codex+"`n" })
    if ($Variant.failStart) { $script:fail.Enqueue($true) }
    if ($Variant.failEnd) { $script:endFailures = 2 }
    $script:lifecycleProcess=$process
    try { $messages = @(. $Script 3>&1) }
    finally { $script:lifecycleProcess=$null; $script:endFailures = 0 }
    $hookFailure = [bool]($messages -match 'declaration observation failed|terminal declaration failed')
    Assert-LaneWork ($hookFailure -eq ($Script -ceq $mutant -and $Variant.state -cne 'started')) "isolated lifecycle must not swallow an unexpected hook error: $messages"
    if ($Script -cne $startOnly) {
      Assert-LaneWork ($process.terminalAttempted -and $childExitCode -eq 17 -and $process.receipt -eq (-not $Variant.failTerminalSpec)) 'canonical terminal seam runs after foreground wait with the exact child exit code and no fabricated receipt'
      Assert-LaneWork ($runningSpecPublished -eq (-not $Variant.failRunningSpec) -and
        [bool]($messages -match 'WATCHDOG_SPEC_PUBLICATION_DEGRADED: state=running') -eq [bool]$Variant.failRunningSpec -and
        [bool]($messages -match 'WATCHDOG_SPEC_PUBLICATION_DEGRADED: state=exited') -eq [bool]$Variant.failTerminalSpec) 'spec refusal retains bounded degradation and does not authorize an ACK'
    }
  }

  foreach ($case in @(@{}, @{failStart=$true}, @{lateRoot=$true}, @{product=$true;lateRoot=$true})) {
    $case.state='started'
    Invoke-LifecycleFixture $case
    $count = if ($case.failStart -or $case.lateRoot) { 3 } else { 2 }
    Assert-LaneWork ($script:requests.Count -eq $count -and $script:requests[$count-2].rootSid -ceq $sid -and
      -not $script:requests[$count-2].ended -and $script:requests[$count-1].ended -and
      @($script:requests | Where-Object { $_.id -cne $id }).Count -eq 0) "canonical verified launch sends same-ID start, reconciles while running when needed, then ends (expected $count calls, got $($script:requests.Count))"
    Assert-LaneWork (@($script:requests | Where-Object { -not $_.ended -and ($_.row -isnot [string] -or $_.row -cne '11' -or $_.label -cne 'test-lane') }).Count -eq 0) 'launcher start and reconciliation send the selected row and exact label'
    $expectedProject = if ($case.product) { 'chase-sets' } else { 'chase-sets-controller' }
    Assert-LaneWork ($script:requests[$count-2].project -ceq $expectedProject) 'launcher project survives metadata reconciliation'
  }
  foreach ($failEnd in @($false,$true)) {
    Invoke-LifecycleFixture @{state='started';lateRoot=$true;failStart=$true;failRunningSpec=$true;failTerminalSpec=$true;failEnd=$failEnd}
    $expectedCount = if ($failEnd) { 5 } else { 4 }
    Assert-LaneWork ($script:requests.Count -eq $expectedCount -and -not $script:requests[0].Contains('rootSid') -and
      -not $script:requests[1].Contains('rootSid') -and -not $script:requests[2].ended -and $script:requests[2].rootSid -ceq $sid -and
      @($script:requests | Where-Object id -CNE $id).Count -eq 0 -and
      @($script:requests | Where-Object ended).Count -eq ($expectedCount-3)) "degraded lifecycle attempts start, links only observed root, then ends or retries terminal under the same ID (expected=$expectedCount, observed=$($script:requests.Count))"
    $receipt = Get-AgentPoolsEndReceipt $root (New-LifecycleOwner 'started') 'codex' 'gpt-6.2-sol' 'high' $path
    $expectedReceipt = if ($failEnd) { Get-AgentPoolsEndReceiptLine $receipt.binding 'chase-sets-controller' } else { '' }
    Assert-LaneWork ([IO.File]::ReadAllText($proofPath) -ceq $expectedReceipt) 'failed terminal transport after degraded spec retains exact pending receipt, accepted transport clears it'
  }
  # The last variant left both publishes denied, both end attempts failed, and
  # the pending receipt intact. The real launcher has since removed its owner.
  . (Join-Path $PSScriptRoot 'routing-data-test-support.ps1')
  $routingTestScope = Enter-RoutingDataTestScope
  try {
    $null = New-RoutingDataFixture -Root $routingTestScope.root -Families @(@{name='sol';provider='codex';current='gpt-6.2-sol';historical=@()})
    $anchor = New-LifecycleOwner 'started'
    $launchingSpec = [ordered]@{
      schemaVersion='watchdog-lane/v2'; label=$anchor.label; attemptId='synthetic-degraded-end'; relaunchCount=0; resumeOfLaunchId=$null
      harness='codex'; model='gpt-6.2-sol'; effort='high'; row=11; placement='provisional'; laneRole='review'
      originalPromptPath=$path; partialReportPath=$path; errorPath=(Join-Path $root 'test-lane.err.log')
      worktree=$anchor.worktree; branch=$anchor.branch; head=$anchor.head; launchId=$id
      ownershipRecordPath=(Join-Path $root "dispatch-launch-$id.json")
      launcherPid=$anchor.launcherPid; launcherStartIdentity=$anchor.launcherStartIdentity
      childPid=$null; childStartIdentity=$null; state='launching'; exitCode=$null; updatedAt=[datetime]::UtcNow.ToString('o')
    }
    $launchingPath = Join-Path $root 'watchdog-lane-test-lane.json'
    $launchingBytes = $launchingSpec | ConvertTo-Json -Compress
    [IO.File]::WriteAllText($launchingPath,$launchingBytes)
    $forbidden = Join-Path $root 'forbidden-relaunch.ps1'
    [IO.File]::WriteAllText($forbidden, 'throw "unexpected dispatch or log write"')
    $degradedWatchdog = Join-Path $PSScriptRoot 'lane-stall-watchdog.ps1'
    $watchdogArgs = @{Label='test-lane'; RuntimeRoot=$root; DispatchScript=$forbidden; LogScript=$forbidden; SynchronousDispatch=$true}
    function Invoke-DegradedWatchdog { . $degradedWatchdog @watchdogArgs | ConvertFrom-Json }
    $terminalBytes = [IO.File]::ReadAllText($terminalPath)
    $pendingBytes = [IO.File]::ReadAllText($proofPath)
    Assert-LaneWork ($terminalBytes -ceq "agentpools-lane-terminal/v1 $id $($anchor.childPid) $($anchor.childStartIdentity) 17`n") 'terminal evidence binds the exact waited child and observed exit code'
    $liveAnchor = New-LifecycleOwner 'started'
    $liveAnchor.childPid = $PID
    $liveAnchor.childStartIdentity = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o')
    $liveReceipt = Get-AgentPoolsEndReceipt $root $liveAnchor 'codex' 'gpt-6.2-sol' 'high' $path
    $liveReceiptBytes = Get-AgentPoolsEndReceiptLine $liveReceipt.binding 'chase-sets-controller'
    foreach ($refusal in @(
      @{name='absent'; terminal=$null; ownerRefusal=$true}
      @{name='foreign launch'; terminal=$terminalBytes.Replace($id,$otherSid); ownerRefusal=$true}
      @{name='different child'; terminal=$terminalBytes.Replace($anchor.childStartIdentity,'2026-12-04T20:00:02.0000000Z')}
      @{name='live child'; terminal="agentpools-lane-terminal/v1 $id $($liveAnchor.childPid) $($liveAnchor.childStartIdentity) 17`n"; receipt=$liveReceiptBytes}
    )) {
      if ($refusal.terminal) { [IO.File]::WriteAllText($terminalPath,$refusal.terminal) }
      else { [IO.File]::Delete($terminalPath) }
      $testReceipt = if ($refusal.receipt) { $refusal.receipt } else { $pendingBytes }
      [IO.File]::WriteAllText($proofPath,$testReceipt)
      $script:requests.Clear()
      try {
        $observed = Invoke-DegradedWatchdog
        Assert-LaneWork (-not $refusal.ownerRefusal -and $observed.status -ceq 'OBSERVATION_ONLY' -and -not $observed.relaunch) "untrusted terminal evidence grants no recovery: $($refusal.name)"
      } catch {
        if (-not $refusal.ownerRefusal -or $_.Exception.Message -cne 'WATCHDOG_UNKNOWN_OWNER_PROVENANCE') { throw }
      }
      Assert-LaneWork ($script:requests.Count -eq 0 -and [IO.File]::ReadAllText($proofPath) -ceq $testReceipt -and
        [IO.File]::ReadAllText($launchingPath) -ceq $launchingBytes) "untrusted terminal evidence cannot send end or consume the receipt: $($refusal.name)"
    }
    [IO.File]::WriteAllText($terminalPath,$terminalBytes)
    [IO.File]::WriteAllText($proofPath,$pendingBytes)
    $script:requests.Clear()
    $recovered = Invoke-DegradedWatchdog
    Assert-LaneWork ($recovered.status -ceq 'OBSERVATION_ONLY' -and -not $recovered.relaunch -and
      $script:requests.Count -eq 1 -and $script:requests[0].ended -and $script:requests[0].id -ceq $id -and
      $script:requests[0].rootSid -ceq $sid -and [IO.File]::ReadAllText($proofPath) -ceq '' -and
      [IO.File]::ReadAllText($launchingPath) -ceq $launchingBytes) "degraded terminal accounting delivers exactly one matching end without changing the stale spec (status=$($recovered.status), requests=$($script:requests.Count))"
    $repeated = Invoke-DegradedWatchdog
    Assert-LaneWork ($repeated.status -ceq 'OBSERVATION_ONLY' -and -not $repeated.relaunch -and $script:requests.Count -eq 1) 'acknowledged degraded end cannot be replayed or used to relaunch'
  } finally {
    Exit-RoutingDataTestScope $routingTestScope
    [IO.File]::Delete($launchingPath)
  }
  foreach ($variant in @(
    @{state='launching';fake=$false;verifier=$false},
    @{state='started';fake=$true;verifier=$false},
    @{state='started';fake=$false;verifier=$true}
  )) {
    Invoke-LifecycleFixture $variant
    Assert-LaneWork ($script:requests.Count -eq 0) 'unacknowledged start, fake harness and non-model verifier do not declare'
    Invoke-LifecycleFixture $variant $mutant
    if ($variant.state -ceq 'started') {
      Assert-LaneWork ($script:requests.Count -eq 2 -and $script:requests[1].ended) 'removing the start guard violates the zero-request control'
    } else {
      Assert-LaneWork ($script:requests.Count -eq 0 -and -not [IO.File]::Exists($proofPath)) 'receipt writer provides a second refusal for an unverified owner'
    }
  }

  $watchdog = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'lane-stall-watchdog.ps1'), [ref]$null, [ref]$parseErrors)
  $adoptGuard = $watchdog.Find({param($n) $n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -ceq '$pendingAgentPoolsEnd'}, $false)
  $adoptHook = $watchdog.Find({param($n) $n -is [Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -ceq '$pendingAgentPoolsEnd'}, $false)
  Assert-LaneWork ($parseErrors.Count -eq 0 -and $adoptGuard -and $adoptHook) 'watchdog contains the real guarded terminal reconciliation hook'
  $adoption = Join-Path $root 'watchdog-adoption.ps1'
  [IO.File]::WriteAllText($adoption, ("$($adoptGuard.Extent.Text)`n$($adoptHook.Extent.Text)"))
  $terminalResult = $watchdog.Find({param($n) $n -is [Management.Automation.Language.IfStatementAst] -and
    $n.Clauses[0].Item2.Extent.Text.Contains("status='TERMINAL_SUCCESS'")}, $false)
  Assert-LaneWork ($null -ne $terminalResult) 'watchdog terminal JSON branch available for subprocess transport test'
  $wireProbe = Join-Path $root 'watchdog-wire.ps1'
  $wirePreamble = @'
param($specPath)
$runtimeFull=$PSScriptRoot
$specBytes=Get-Content -LiteralPath $specPath -Raw
$spec=$specBytes|ConvertFrom-Json -DateKind String
$partial=$spec.partialReportPath
$accountingOnly=$false;$agentPoolsEndSpec=$spec
$ownerState='dead';$descendantState='none';$stopped=$true;$fixture=$null;$interrupted=$false
function Invoke-WebRequest { throw 'mock subprocess terminal transport unavailable' }
'@
  [IO.File]::WriteAllText($wireProbe, ("$wirePreamble`n$($adoptGuard.Extent.Text)`n$($adoptHook.Extent.Text)`n$($terminalResult.Extent.Text)"))

  function Invoke-WatchdogEndFixture($Variant) {
    $spec = New-LifecycleOwner $(if ($Variant.state) { $Variant.state } else { 'exited' })
    $spec.harness='codex'; $spec.model='gpt-6.2-sol'; $spec.effort='high'; $spec.partialReportPath=$path
    if ($spec.state -ceq 'exited') { $spec.exitCode=0 }
    if ($Variant.otherChild) { $spec.childStartIdentity='2026-12-04T20:00:02Z' }
    if ($Variant.otherRoute) { $spec.effort='medium' }
    $runtimeFull=$root; $partial=$path; $fixture=$Variant.fixture
    $accountingOnly=$false; $agentPoolsEndSpec=$spec
    $ownerState=if ($Variant.owner) { $Variant.owner } else { 'dead' }
    $descendantState=if ($Variant.descendant) { $Variant.descendant } else { 'none' }
    $stopped=-not $Variant.transcriptMoving
    $specPath=Join-Path $root 'watchdog-test-lane.json'
    $specBytes=$spec | ConvertTo-Json -Compress
    [IO.File]::WriteAllText($specPath, $(if ($Variant.staleRead) { $specBytes+' ' } else { $specBytes }))
    $script:requests.Clear()
    if ($Variant.nativeWire) {
      $stderr=Join-Path $root 'watchdog-wire.stderr'
      $stdout=@(& (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $wireProbe $specPath 2> $stderr) -join "`n"
      $code=$LASTEXITCODE
      $parsed=$null
      try { $parsed=ConvertFrom-Json -InputObject $stdout -DateKind String -ErrorAction Stop } catch { }
      Assert-LaneWork ($code -eq 0 -and $parsed.status -ceq 'TERMINAL_SUCCESS' -and -not $parsed.relaunch -and
        [IO.File]::ReadAllText($stderr).Contains('AgentPools work declaration failed')) 'declaration failure uses stderr and leaves one valid watchdog JSON value'
    } else { . $adoption 3>$null }
  }

  $script:endFailures=2
  Invoke-LifecycleFixture @{state='started'}
  $pendingBytes = [IO.File]::ReadAllText($proofPath)
  Assert-LaneWork ($script:requests.Count -eq 3 -and $script:requests[1].ended -and $script:requests[2].ended -and $pendingBytes.StartsWith('agentpools-lane-end/v1 ')) 'both terminal failures retain exact pending receipt'
  foreach ($refusal in @(@{owner='live'}, @{owner='reused'}, @{owner='ambiguous'}, @{descendant='possible'}, @{transcriptMoving=$true},
      @{state='launching'}, @{fixture=@{ownerState='dead'}}, @{otherChild=$true}, @{otherRoute=$true}, @{staleRead=$true})) {
    Invoke-WatchdogEndFixture $refusal
    Assert-LaneWork ($script:requests.Count -eq 0 -and [IO.File]::ReadAllText($proofPath) -ceq $pendingBytes) 'uncertain, changed or synthetic observations cannot send end or consume its receipt'
  }
  $crossedProject=$pendingBytes.Replace('chase-sets-controller','chase-sets')
  [IO.File]::WriteAllText($proofPath, $crossedProject)
  Invoke-WatchdogEndFixture @{}
  Assert-LaneWork ($script:requests.Count -eq 0 -and [IO.File]::ReadAllText($proofPath) -ceq $crossedProject) 'project and kind cannot change between start and terminal replay'
  [IO.File]::WriteAllText($proofPath, $pendingBytes)
  Invoke-WatchdogEndFixture @{nativeWire=$true}
  Assert-LaneWork ([IO.File]::ReadAllText($proofPath) -ceq $pendingBytes) 'subprocess transport failure retains the pending receipt'
  Invoke-WatchdogEndFixture @{}
  Assert-LaneWork ($script:requests.Count -eq 1 -and $script:requests[0].ended -and $script:requests[0].id -ceq $id -and
    $script:requests[0].rootSid -ceq $sid -and $script:requests[0].project -ceq 'chase-sets-controller' -and
    [IO.File]::ReadAllText($proofPath) -ceq '') 'verified exit replays the original exact terminal identity and acknowledges it durably'
  Invoke-WatchdogEndFixture @{}
  Assert-LaneWork ($script:requests.Count -eq 0) 'later observation does not repeat acknowledged delivery'

  Invoke-LifecycleFixture @{state='started'} $startOnly
  Assert-LaneWork ($script:requests.Count -eq 1 -and -not $script:requests[0].ended) 'interrupted launcher leaves durable start but no terminal send'
  Invoke-WatchdogEndFixture @{state='running'}
  Assert-LaneWork ($script:requests.Count -eq 1 -and $script:requests[0].ended -and $script:requests[0].id -ceq $id) 'matching running spec can reconcile a dead exact child after wrapper interruption'
  Invoke-LifecycleFixture @{state='started';product=$true} $startOnly
  Invoke-WatchdogEndFixture @{state='running'}
  Assert-LaneWork ($script:requests.Count -eq 1 -and $script:requests[0].ended -and $script:requests[0].project -ceq 'chase-sets' -and
    $script:requests[0].kind -ceq 'product-lane') 'exact product receipt also retains its project and kind through replay'
  [IO.File]::Delete($proofPath)
  Invoke-WatchdogEndFixture @{}
  Assert-LaneWork ($script:requests.Count -eq 0) 'missing start receipt never supplies end authority'

  "AgentPools lane work: $script:assertions assertions passed."
} finally {
  $env:AGENT_POOLS_URL = $savedPoolUrl
  $resolved = [IO.Path]::GetFullPath($root)
  if ((Split-Path -Parent $resolved).TrimEnd('\','/') -cne ([IO.Path]::GetFullPath([IO.Path]::GetTempPath())).TrimEnd('\','/') -or
    (Split-Path -Leaf $resolved) -notlike 'agentpools-lane-work-*') { throw 'unsafe test cleanup target' }
  [IO.Directory]::Delete($resolved, $true)
}
