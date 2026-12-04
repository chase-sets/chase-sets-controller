# Advisory telemetry only. The caller owns start and terminal authority.
function Get-AgentPoolsLaneRootSid([string]$Provider, [string]$Path) {
  $stream = $null
  $doc = $null
  try {
    # Each launch redirects its own stream. Read only the first complete
    # record, never a nested session or text found later in the transcript.
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    $buffer = [byte[]]::new(65536)
    $count = $stream.Read($buffer, 0, $buffer.Length)
    $end = [Array]::IndexOf($buffer, [byte]10, 0, $count)
    if ($end -lt 1) { return }
    $offset = if ($end -ge 3 -and $buffer[0] -eq 239 -and $buffer[1] -eq 187 -and $buffer[2] -eq 191) { 3 } else { 0 }
    $line = [Text.UTF8Encoding]::new($false, $true).GetString($buffer, $offset, $end - $offset)
    $doc = [Text.Json.JsonDocument]::Parse($line)
    if ($doc.RootElement.ValueKind -ne [Text.Json.JsonValueKind]::Object) { return }
    $values = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
    foreach ($field in $doc.RootElement.EnumerateObject()) {
      if ($values.ContainsKey($field.Name)) { return }
      $values.Add($field.Name, $(if ($field.Value.ValueKind -eq [Text.Json.JsonValueKind]::String) { $field.Value.GetString() }))
    }
    $root = if ([string]::Equals($Provider, 'codex', [StringComparison]::Ordinal) -and
        [string]::Equals($values['type'], 'thread.started', [StringComparison]::Ordinal)) {
      $values['thread_id']
    } elseif ([string]::Equals($Provider, 'claude', [StringComparison]::Ordinal) -and
        [string]::Equals($values['type'], 'system', [StringComparison]::Ordinal) -and
        [string]::Equals($values['subtype'], 'init', [StringComparison]::Ordinal)) {
      $values['session_id']
    }
    if ($root -cmatch '\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z' -and $root -cne [guid]::Empty.ToString()) { $root }
  } catch {
    # No readable, authoritative root yet. Do not log transcript bytes.
  } finally {
    if ($doc) { $doc.Dispose() }
    if ($stream) { $stream.Dispose() }
  }
}

function Send-AgentPoolsLaneWork($Body, [string]$Phase) {
  try {
    $response = Invoke-WebRequest -Uri 'http://127.0.0.1:8318/api/work' -Method Post -NoProxy `
      -Headers @{Origin='http://127.0.0.1:8318'} -ContentType 'application/json' `
      -Body (ConvertTo-Json -InputObject $Body -Compress -Depth 4) -MaximumRedirection 0 `
      -ConnectionTimeoutSeconds 2 -OperationTimeoutSeconds 2 -ErrorAction Stop
    if ($response.StatusCode -ge 200 -and $response.StatusCode -lt 300) { return $true }
  } catch {
    # The endpoint is informational. Never echo its response or exception body.
  }
  Write-Warning "AgentPools work declaration failed ($Phase; launch $($Body.id))." -WarningAction Continue
  return $false
}

function Start-AgentPoolsLaneWork([string]$Id, [bool]$Controller, [string]$Provider, [string]$Model,
    [string]$Effort, [string]$Path) {
  $body = [ordered]@{
    id=$Id
    project=$(if ($Controller) { 'chase-sets-controller' } else { 'chase-sets' })
    kind=$(if ($Controller) { 'controller-lane' } else { 'product-lane' })
    provider=$Provider; model=$Model; effort=$Effort
  }
  $root = Get-AgentPoolsLaneRootSid $Provider $Path
  if ($root) { $body.rootSid = $root }
  $accepted = Send-AgentPoolsLaneWork $body 'start'
  [ordered]@{body=$body;accepted=$accepted;rootSid=$root;rootAccepted=($accepted -and [bool]$root);path=$Path}
}

function Wait-AgentPoolsLaneRoot($Work, $Process) {
  if ($Work.rootAccepted) { return }
  # The foreground child owns its lifetime. Back off observability work on
  # that same process until the complete declaration is accepted or it exits.
  $delayMs = 1000
  while (-not $Process.WaitForExit($delayMs)) {
    if (-not $Work.rootSid) {
      $root = Get-AgentPoolsLaneRootSid $Work.body.provider $Work.path
      if ($root) {
        $Work.rootSid = $root
        $Work.body.rootSid = $root
      }
    }
    if (-not $Work.accepted -or $Work.rootSid) {
      $phase = if ($Work.accepted) { 'root' } else { 'start-retry' }
      if (Send-AgentPoolsLaneWork $Work.body $phase) {
        $Work.accepted = $true
        $Work.rootAccepted = [bool]$Work.rootSid
        if ($Work.rootAccepted) { return }
      }
    }
    $delayMs = [Math]::Min(30000, $delayMs * 2)
  }
}

function Complete-AgentPoolsLaneWork($Work) {
  $root = if ($Work.rootSid) { $Work.rootSid } else { Get-AgentPoolsLaneRootSid $Work.body.provider $Work.path }
  if ($root -and -not $Work.rootAccepted) { $Work.body.rootSid = $root }
  if (-not $root) {
    Write-Warning "AgentPools root session unavailable (launch $($Work.body.id)); usage remains unattributed." -WarningAction Continue
  }
  # Full identity makes terminal retry safe when the preceding HTTP result
  # was lost. If start never arrived, a terminal-only upsert has no duration.
  $end = [ordered]@{id=$Work.body.id;ended=$true}
  if (-not $Work.accepted -or ($root -and -not $Work.rootAccepted)) {
    foreach ($entry in $Work.body.GetEnumerator()) { $end[$entry.Key] = $entry.Value }
  }
  if (-not (Send-AgentPoolsLaneWork $end 'end')) {
    $null = Send-AgentPoolsLaneWork $end 'end-retry'
  }
}
