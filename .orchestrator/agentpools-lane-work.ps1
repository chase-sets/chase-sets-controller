# Advisory telemetry only. The caller owns start and terminal authority.
. (Join-Path $PSScriptRoot 'agentpools-endpoint.ps1')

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
    $origin = Get-AgentPoolsOrigin
    $payload = $Body
    for ($attempt = 0; $attempt -lt 2; $attempt++) {
      $response = Invoke-WebRequest -Uri "$origin/api/work" -Method Post -NoProxy -SkipHttpErrorCheck `
        -Headers @{Origin=$origin} -ContentType 'application/json' `
        -Body (ConvertTo-Json -InputObject $payload -Compress -Depth 4) -MaximumRedirection 0 `
        -ConnectionTimeoutSeconds 2 -OperationTimeoutSeconds 2 -ErrorAction Stop
      if ($response.StatusCode -ge 200 -and $response.StatusCode -lt 300) { return $true }
      if ($attempt -ne 0 -or $response.StatusCode -ne 400) { break }
      # A rollback build rejects the new fields before persisting the request.
      # Retry once with the same ID and baseline fields only on its exact refusal.
      $content = [string]$response.Content
      if ($content.Length -gt 256 -or $content -cnotmatch '\A\s*\{\s*"error"\s*:\s*"unknown field (row|label)"\s*\}\s*\z' -or
          -not $payload.Contains($Matches[1])) { break }
      $payload = [ordered]@{}
      foreach ($entry in $Body.GetEnumerator()) {
        if ($entry.Key -cnotin @('row','label')) { $payload[$entry.Key] = $entry.Value }
      }
    }
  } catch {
    # The endpoint is informational. Never echo its response or exception body.
  }
  Write-Warning "AgentPools work declaration failed ($Phase; launch $($Body.id))." -WarningAction Continue
  return $false
}

function Get-AgentPoolsEndReceipt([string]$RuntimeRoot, $Anchor, [string]$Provider, [string]$Model, [string]$Effort, [string]$Path) {
  $id = [string]$Anchor.launchId
  if ($id -cnotmatch '\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z' -or $id -ceq [guid]::Empty.ToString()) {
    throw 'AgentPools launch ID is invalid'
  }
  # The writer has a verified started owner; recovery has the matching native
  # watchdog spec. Bind both ends, not the reusable label or PID alone.
  $identity = [ordered]@{
    id=$id; label=[string]$Anchor.label; head=[string]$Anchor.head; branch=[string]$Anchor.branch
    worktree=[string]$Anchor.worktree; transcript=$Path
    launcherPid=[long]$Anchor.launcherPid; launcherStart=[string]$Anchor.launcherStartIdentity
    childPid=[long]$Anchor.childPid; childStart=[string]$Anchor.childStartIdentity
    provider=$Provider; model=$Model; effort=$Effort
  }
  $bytes = [Text.Encoding]::UTF8.GetBytes(($identity | ConvertTo-Json -Compress))
  @{path=(Join-Path $RuntimeRoot "agentpools-lane-end-$id.receipt"); binding=([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)))}
}

function Get-AgentPoolsWorkKind([string]$Project) {
  if ($Project -ceq 'chase-sets-controller') { return 'controller-lane' }
  if ($Project -ceq 'chase-sets') { return 'product-lane' }
  throw 'AgentPools declaration project is invalid'
}

function Write-AgentPoolsTerminalEndEvidence($Work, $Owner, [int]$ExitCode, [string]$RuntimeRoot) {
  $receiptPath = if ($Work.receipt) { $Work.receipt.path }
    elseif ($RuntimeRoot) { Join-Path $RuntimeRoot "agentpools-lane-end-$($Owner.launchId).receipt" }
  if (-not $receiptPath) { return }
  # The wrapper has waited for this started child. Persist separately from
  # the spec that could not be replaced, before attempting end delivery.
  $path = "$receiptPath.terminal"
  $temporary = "$path.$([guid]::NewGuid().ToString('N')).tmp"
  $bytes = [Text.Encoding]::ASCII.GetBytes("agentpools-lane-terminal/v1 $($Owner.launchId) $($Owner.childPid) $($Owner.childStartIdentity) $ExitCode`n")
  try {
    $stream = [IO.File]::Open($temporary, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try { $stream.Write($bytes); $stream.Flush($true) } finally { $stream.Dispose() }
    [IO.File]::Move($temporary, $path)
  } finally {
    [IO.File]::Delete($temporary)
  }
}

function Read-AgentPoolsTerminalEndEvidence([string]$RuntimeRoot, [string]$LaunchId) {
  if ($LaunchId -cnotmatch '\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z' -or $LaunchId -ceq [guid]::Empty.ToString()) { return }
  $info = [IO.FileInfo]::new((Join-Path $RuntimeRoot "agentpools-lane-end-$LaunchId.receipt.terminal"))
  if ([int]$info.Attributes -eq -1 -or
      ($info.Attributes -band ([IO.FileAttributes]::Directory -bor [IO.FileAttributes]::ReparsePoint))) { return }
  $stream = [IO.File]::Open($info.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
  try {
    if ($stream.Length -lt 1 -or $stream.Length -gt 128) { return }
    $bytes = [byte[]]::new($stream.Length)
    $stream.ReadExactly($bytes)
  } finally { $stream.Dispose() }
  $value = [Text.Encoding]::ASCII.GetString($bytes)
  if ($value -cnotmatch '\Aagentpools-lane-terminal/v1 ([0-9a-f-]{36}) ([1-9][0-9]{0,9}) ([0-9TZ:.-]{28}) (-?[0-9]{1,10})\n\z' -or $Matches[1] -cne $LaunchId) { return }
  $childPid = $exitCode = 0
  $childStart = [datetime]::MinValue
  if (-not [int]::TryParse($Matches[2], [ref]$childPid) -or -not [int]::TryParse($Matches[4], [ref]$exitCode) -or
      -not [datetime]::TryParseExact($Matches[3], 'o', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$childStart) -or
      $childStart.Kind -ne [DateTimeKind]::Utc) { return }
  [pscustomobject]@{childPid=$childPid; childStartIdentity=$Matches[3]; exitCode=$exitCode}
}

function Get-AgentPoolsEndReceiptLine([string]$Binding, [string]$Project) {
  $kind = Get-AgentPoolsWorkKind $Project
  $bytes = [Text.Encoding]::ASCII.GetBytes("$Binding $Project $kind")
  $digest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
  "agentpools-lane-end/v1 $digest $Project`n"
}

function Start-AgentPoolsLaneWork([string]$Id, [bool]$Controller, [string]$Provider, [string]$Model,
    [string]$Effort, [string]$Path, [string]$RuntimeRoot, $Owner, [int]$Row, [string]$Label) {
  $project = if ($Controller) { 'chase-sets-controller' } else { 'chase-sets' }
  $body = [ordered]@{
    id=$Id
    project=$project; kind=(Get-AgentPoolsWorkKind $project)
    provider=$Provider; model=$Model; effort=$Effort
  }
  if ($Row -ge 1 -and $Row -le 15) { $body.row = $Row.ToString([Globalization.CultureInfo]::InvariantCulture) }
  # Dispatcher labels may be longer than the wire limit. Keep the launch's
  # stable ID as the display fallback instead of truncating its label.
  if ($Label -cmatch '\A[A-Za-z0-9][A-Za-z0-9._-]{0,99}\z') { $body.label = $Label }
  $root = Get-AgentPoolsLaneRootSid $Provider $Path
  if ($root) { $body.rootSid = $root }
  $receipt = $null
  if ($RuntimeRoot) {
    if ($null -eq $Owner -or $Owner.state -cne 'started' -or $Owner.launchId -cne $Id -or $Owner.transcriptPath -cne $Path) {
      throw 'AgentPools declaration has no exact started owner'
    }
    $receipt = Get-AgentPoolsEndReceipt $RuntimeRoot $Owner $Provider $Model $Effort $Path
    $bytes = [Text.Encoding]::ASCII.GetBytes((Get-AgentPoolsEndReceiptLine $receipt.binding $project))
    $stream = [IO.File]::Open($receipt.path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try { $stream.Write($bytes); $stream.Flush($true) } finally { $stream.Dispose() }
  }
  $accepted = Send-AgentPoolsLaneWork $body 'start'
  [ordered]@{body=$body;accepted=$accepted;rootSid=$root;rootAccepted=($accepted -and [bool]$root);path=$Path;receipt=$receipt}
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

function Send-AgentPoolsLaneEnd($Receipt, $Body, [int]$Attempts) {
  $stream = $null
  try {
    if ($Receipt) {
      # A bounded, per-launch exclusive handle serializes delivery and its
      # acknowledgement. An empty receipt means the endpoint accepted end.
      $stream = [IO.File]::Open($Receipt.path, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
      if ($stream.Length -eq 0) { return }
      if ($stream.Length -gt 160) { throw 'AgentPools end receipt size is invalid' }
      $bytes = [byte[]]::new($stream.Length)
      $stream.ReadExactly($bytes)
      $value = [Text.Encoding]::ASCII.GetString($bytes)
      $project = @('chase-sets','chase-sets-controller') | Where-Object { $value -ceq (Get-AgentPoolsEndReceiptLine $Receipt.binding $_) }
      if (-not $project -or ($Body.project -and $Body.project -cne $project)) { throw 'AgentPools end receipt identity mismatch' }
      if ($Body.provider) {
        $Body.project = $project
        $Body.kind = Get-AgentPoolsWorkKind $project
      }
    }
    for ($i = 0; $i -lt $Attempts; $i++) {
      $phase = if ($i -eq 0) { 'end' } else { 'end-retry' }
      if (Send-AgentPoolsLaneWork $Body $phase) {
        if ($stream) { $stream.SetLength(0); $stream.Flush($true) }
        return
      }
    }
  } catch {
    Write-Warning "AgentPools terminal receipt unavailable (launch $($Body.id)); delivery remains unconfirmed." -WarningAction Continue
  } finally {
    if ($stream) { $stream.Dispose() }
  }
}

function Complete-AgentPoolsLaneWork($Work) {
  $root = if ($Work.rootSid) { $Work.rootSid } else { Get-AgentPoolsLaneRootSid $Work.body.provider $Work.path }
  if ($root -and -not $Work.rootAccepted) { $Work.body.rootSid = $root }
  if (-not $root) {
    Write-Warning "AgentPools root session unavailable (launch $($Work.body.id)); usage remains unattributed." -WarningAction Continue
  }
  # Full identity makes terminal retry safe when the preceding HTTP result
  # was lost. A terminal-only upsert has no duration, so keep routing metadata
  # on start/root writes and preserve the terminal request budget.
  $end = [ordered]@{id=$Work.body.id;ended=$true}
  if (-not $Work.accepted -or ($root -and -not $Work.rootAccepted)) {
    foreach ($entry in $Work.body.GetEnumerator()) {
      if ($entry.Key -cnotin @('row','label')) { $end[$entry.Key] = $entry.Value }
    }
  }
  Send-AgentPoolsLaneEnd $Work.receipt $end 2
}

function Repair-AgentPoolsLaneEnd([string]$RuntimeRoot, $Spec, [string]$RootSid) {
  # Caller supplies a complete anchor only after proving exact launcher/child
  # death and no remaining descendants. Send rechecks its full receipt digest.
  $receipt = Get-AgentPoolsEndReceipt $RuntimeRoot $Spec $Spec.harness $Spec.model $Spec.effort $Spec.partialReportPath
  if (-not [IO.File]::Exists($receipt.path)) { return }
  $end = [ordered]@{id=$Spec.launchId; ended=$true; provider=$Spec.harness; model=$Spec.model; effort=$Spec.effort}
  if ($RootSid) { $end.rootSid = $RootSid }
  Send-AgentPoolsLaneEnd $receipt $end 1
}
