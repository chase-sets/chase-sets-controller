$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'agentpools-lane-work.ps1')

$root = [IO.Directory]::CreateTempSubdirectory('agentpools-lane-work-').FullName
$path = Join-Path $root 'lane.jsonl'
$sid = '10000000-0000-7000-8000-000000000001'
$otherSid = '10000000-0000-7000-8000-000000000002'
$id = '20000000-0000-4000-8000-000000000001'
$script:requests = [Collections.Generic.List[object]]::new()
$script:fail = [Collections.Generic.Queue[bool]]::new()
$script:assertions = 0

function Assert-LaneWork([bool]$Condition, [string]$Message) {
  $script:assertions++
  if (-not $Condition) { throw $Message }
}

# Intercept only the HTTP seam. No model, native provider or live POST.
function Invoke-WebRequest {
  [CmdletBinding()]
  param($Uri,$Method,[switch]$NoProxy,$Headers,$ContentType,$Body,$MaximumRedirection,
    $ConnectionTimeoutSeconds,$OperationTimeoutSeconds)
  Assert-LaneWork ($Uri -ceq 'http://127.0.0.1:8318/api/work' -and $Method -ceq 'Post' -and $NoProxy) 'fixed local POST transport'
  Assert-LaneWork ($ContentType -ceq 'application/json' -and $Headers.Origin -ceq 'http://127.0.0.1:8318') 'same-origin JSON'
  Assert-LaneWork ($MaximumRedirection -eq 0 -and $ConnectionTimeoutSeconds -eq 2 -and $OperationTimeoutSeconds -eq 2) 'bounded non-redirecting write'
  $script:requests.Add((ConvertFrom-Json -InputObject $Body -AsHashtable))
  if ($script:fail.Count -gt 0 -and $script:fail.Dequeue()) { throw 'mock transport stopped receiving' }
  [pscustomobject]@{StatusCode=200}
}

function Set-RootRecord([string]$Contents) { [IO.File]::WriteAllText($path, $Contents) }

try {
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

  Set-RootRecord ($claude+"`n")
  $work = Start-AgentPoolsLaneWork $id $true 'claude' 'claude-opus' 'high' $path
  Assert-LaneWork ($work.accepted -and $work.rootAccepted -and $work.rootSid -ceq $sid) 'immediately known root accepted'
  $first = $script:requests[0]
  Assert-LaneWork ($first.id -ceq $id -and $first.rootSid -ceq $sid -and $first.provider -ceq 'claude' -and
    $first.project -ceq 'chase-sets-controller' -and $first.kind -ceq 'controller-lane' -and
    $first.model -ceq 'claude-opus' -and $first.effort -ceq 'high') 'controller declaration identity'
  Complete-AgentPoolsLaneWork $work
  Assert-LaneWork ($script:requests[1].id -ceq $id -and $script:requests[1].ended -eq $true -and $script:requests[1].Count -eq 2) 'terminal-only known identity'
  $script:requests.Clear()

  # A root arrives after acknowledged start. Test the same stable launch ID
  # through root attachment, adopt/replay and a dropped terminal response.
  Set-RootRecord $codex
  $work = Start-AgentPoolsLaneWork $id $false 'codex' 'gpt-6.2-sol' 'high' $path
  Assert-LaneWork ($work.accepted -and -not $work.rootSid -and -not $script:requests[0].Contains('rootSid')) 'declare before a complete root is visible'
  Assert-LaneWork ($script:requests[0].project -ceq 'chase-sets' -and $script:requests[0].kind -ceq 'product-lane') 'product declaration identity'
  $child = [pscustomobject]@{path=$path;record=$codex+"`n";polls=0}
  $child | Add-Member ScriptMethod WaitForExit {
    param([int]$Milliseconds)
    $this.polls++
    [IO.File]::WriteAllText($this.path,$this.record)
    return $false
  }
  Wait-AgentPoolsLaneRoot $work $child
  Assert-LaneWork ($child.polls -eq 1 -and $work.rootAccepted -and $script:requests[1].rootSid -ceq $sid -and
    $script:requests[1].id -ceq $id) 'root update uses existing declaration ID'
  Wait-AgentPoolsLaneRoot $work $child
  Assert-LaneWork ($script:requests.Count -eq 2 -and $child.polls -eq 1) 'already observed root is not polled or repeated'
  $adopted = Start-AgentPoolsLaneWork $id $false 'codex' 'gpt-6.2-sol' 'high' $path
  Assert-LaneWork ($adopted.rootAccepted -and $script:requests[2].id -ceq $id) 'adopt/replay never changes the launch ID'
  $script:fail.Enqueue($true)
  Complete-AgentPoolsLaneWork $work 3>$null
  Assert-LaneWork ($script:requests.Count -eq 5 -and $script:requests[3].ended -and $script:requests[4].ended -and
    $script:requests[3].id -ceq $script:requests[4].id) 'terminal retry is the same idempotent event'
  $script:requests.Clear()

  # Transport unavailable throughout. Callers still receive scoped local state
  # and terminal retry stays bounded with enough identity for a fresh upsert.
  foreach ($n in 1..3) { $script:fail.Enqueue($true) }
  $unavailable = Start-AgentPoolsLaneWork $id $false 'codex' 'gpt-6.2-sol' 'high' $path 3>$null
  Complete-AgentPoolsLaneWork $unavailable 3>$null
  Assert-LaneWork (-not $unavailable.accepted -and $script:requests.Count -eq 3 -and
    $script:requests[2].ended -and $script:requests[2].project -ceq 'chase-sets' -and
    $script:requests[2].rootSid -ceq $sid -and $script:requests[2].id -ceq $id) 'no transport failure escapes, terminal remains self-contained'

  $parseErrors = $null
  $launcher = Join-Path $PSScriptRoot 'dispatch-lane.ps1'
  $ast = [Management.Automation.Language.Parser]::ParseFile($launcher, [ref]$null, [ref]$parseErrors)
  Assert-LaneWork ($parseErrors.Count -eq 0) 'canonical dispatcher parses'
  $startHook = $ast.Find({param($n) $n -is [Management.Automation.Language.IfStatementAst] -and
    $n.Clauses[0].Item2.Extent.Text.Contains('Start-AgentPoolsLaneWork') -and
    $n.Clauses[0].Item1.Extent.Text.Contains('$ownershipRecord.state')}, $true)
  Assert-LaneWork ($null -ne $startHook) 'canonical launcher contains a verified start hook'
  $before = $script:requests.Count
  foreach ($variant in @(
    @{state='launching';fake=$false;verifier=$false},
    @{state='started';fake=$true;verifier=$false},
    @{state='started';fake=$false;verifier=$true}
  )) {
    & {
      $ownershipRecord = @{state=$variant.state}
      $ExecutablePath = if ($variant.fake) { 'fake.exe' }
      $LongProductGate = $variant.verifier
      & ([scriptblock]::Create($startHook.Extent.Text))
    }
  }
  Assert-LaneWork ($script:requests.Count -eq $before) 'unacknowledged start, fake harness and non-model verifier do not declare'
  "AgentPools lane work: $script:assertions assertions passed."
} finally {
  $resolved = [IO.Path]::GetFullPath($root)
  if ((Split-Path -Parent $resolved).TrimEnd('\','/') -cne ([IO.Path]::GetFullPath([IO.Path]::GetTempPath())).TrimEnd('\','/') -or
    (Split-Path -Leaf $resolved) -notlike 'agentpools-lane-work-*') { throw 'unsafe test cleanup target' }
  [IO.Directory]::Delete($resolved, $true)
}
