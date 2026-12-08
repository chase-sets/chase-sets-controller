# Derived storage only. A structurally valid checkpoint is NOT ledger authority:
# the sole dispatch reader must still verify the canonical prefix hash and LF.
Import-Module (Join-Path $PSScriptRoot 'dispatch-ledger-reader.psm1') -Global -DisableNameChecking -ErrorAction Stop
$script:CheckpointSchema = 'dispatch-history-checkpoint/v1'
$script:CheckpointMutexWaitMs = 2000
# The owner accepts JSON depth 1024; stored metadata adds a few container levels.
$script:CheckpointMaxDepth = 1032

function ConvertTo-CheckpointJson {
  param([AllowNull()]$Value)
  # Use the command's serializer without its public -Depth 100 parameter ceiling.
  $context = [Microsoft.PowerShell.Commands.JsonObject+ConvertToJsonContext]::new($script:CheckpointMaxDepth,$false,$true)
  return [Microsoft.PowerShell.Commands.JsonObject]::ConvertToJson($Value,[ref]$context)
}

function ConvertFrom-CheckpointProjectionJson {
  param([string]$Raw)
  # Match the sole owner's PowerShell numeric and top-level array semantics.
  $value = ConvertFrom-Json -InputObject $Raw -DateKind String -ErrorAction Stop
  return ,$value
}

function Get-CheckpointIdentity {
  param([string]$Path)
  $full = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path))
  if ($IsWindows) { $full = $full.ToUpperInvariant() }
  $key = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($full))).ToLowerInvariant()
  return @{sourcePath=$full; sourceKey=$key; path=(Join-Path ([IO.Path]::GetDirectoryName($full)) ".dispatch-history-checkpoint.d/$key.json")}
}

function Get-DispatchHistoryCheckpointPath {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$Path)
  return (Get-CheckpointIdentity $Path).path
}

function Assert-CheckpointKeys {
  param([System.Text.Json.JsonElement]$Element,[string[]]$Keys)
  if ($Element.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { throw 'CHECKPOINT_OBJECT_REQUIRED' }
  $count = 0
  foreach ($property in $Element.EnumerateObject()) { $count++ }
  if ($count -ne $Keys.Count) { throw 'CHECKPOINT_FIELDS_INVALID' }
  $value = [System.Text.Json.JsonElement]::new()
  foreach ($key in $Keys) {
    if (-not $Element.TryGetProperty($key,[ref]$value)) { throw 'CHECKPOINT_FIELDS_INVALID' }
  }
}

function Assert-CheckpointJsonNames {
  param([System.Text.Json.JsonElement]$Element)
  $pending = [Collections.Generic.Stack[System.Text.Json.JsonElement]]::new()
  $pending.Push($Element)
  while ($pending.Count) {
    $next = $pending.Pop()
    if ($next.ValueKind -eq [System.Text.Json.JsonValueKind]::Object) {
      # PowerShell property lookup is case-insensitive. Reject case aliases too.
      $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
      foreach ($property in $next.EnumerateObject()) {
        if (-not $names.Add($property.Name)) { throw 'CHECKPOINT_DUPLICATE_PROPERTY' }
        $pending.Push($property.Value)
      }
    } elseif ($next.ValueKind -eq [System.Text.Json.JsonValueKind]::Array) {
      foreach ($item in $next.EnumerateArray()) { $pending.Push($item) }
    }
  }
}

function Get-CheckpointInteger {
  param([System.Text.Json.JsonElement]$Element)
  $number = 0L
  if ($Element.ValueKind -ne [System.Text.Json.JsonValueKind]::Number -or
      -not $Element.TryGetInt64([ref]$number) -or $number -lt 0) { throw 'CHECKPOINT_INTEGER_INVALID' }
  return $number
}

function Copy-CheckpointFields {
  param([System.Text.Json.JsonElement]$Element,[hashtable]$Materialized)
  # The envelope validator owns shape and scalar checks. Preserve the stored
  # field order and use already-normalized children instead of decoding them again.
  $fields = [System.Management.Automation.OrderedHashtable]::new()
  foreach ($property in $Element.EnumerateObject()) {
    if ($Materialized.ContainsKey($property.Name)) {
      $fields.Add($property.Name,$Materialized[$property.Name])
      continue
    }
    $scalar = switch ($property.Value.ValueKind) {
      String { $property.Value.GetString() }
      Number { $property.Value.GetInt64() }
      True { $true }
      False { $false }
      default { throw 'CHECKPOINT_HYDRATION_FIELD_INVALID' }
    }
    $fields.Add($property.Name,$scalar)
  }
  return $fields
}

function Assert-CheckpointEnvelope {
  param([System.Text.Json.JsonElement]$Root,$Identity,[Collections.Generic.List[object]]$ValidatedRows,
    [Collections.Generic.List[string]]$ValidatedRowTokens,[Collections.Generic.List[string]]$PriorRowTokens)
  # Exact required keys plus cardinality reject extra, missing and duplicate
  # fields on the envelope, audit and row objects.
  Assert-CheckpointKeys $Root @('schemaVersion','sourcePath','sourceKey','reducerVersion','contractVersion',
    'complete','snapshotLength','snapshotLines','snapshotHash','cursor','rows','audit','partialTrailingRow')
  foreach ($field in @('schemaVersion','sourcePath','sourceKey','reducerVersion','contractVersion','snapshotHash')) {
    if ($Root.GetProperty($field).ValueKind -ne [System.Text.Json.JsonValueKind]::String) { throw 'CHECKPOINT_STRING_INVALID' }
  }
  if (-not [string]::Equals($Root.GetProperty('schemaVersion').GetString(),$script:CheckpointSchema,[StringComparison]::Ordinal)) { return 'version' }
  if (-not [string]::Equals($Root.GetProperty('sourcePath').GetString(),$Identity.sourcePath,[StringComparison]::Ordinal) -or
      -not [string]::Equals($Root.GetProperty('sourceKey').GetString(),$Identity.sourceKey,[StringComparison]::Ordinal)) { throw 'CHECKPOINT_IDENTITY_MISMATCH' }
  foreach ($field in @('reducerVersion','contractVersion')) {
    if ([string]::IsNullOrWhiteSpace($Root.GetProperty($field).GetString())) { throw 'CHECKPOINT_VERSION_INVALID' }
  }
  if ($Root.GetProperty('complete').ValueKind -ne [System.Text.Json.JsonValueKind]::True) { throw 'CHECKPOINT_INCOMPLETE' }
  if ($Root.GetProperty('partialTrailingRow').ValueKind -notin @([System.Text.Json.JsonValueKind]::True,[System.Text.Json.JsonValueKind]::False)) { throw 'CHECKPOINT_BOOLEAN_INVALID' }
  $length = Get-CheckpointInteger ($Root.GetProperty('snapshotLength'))
  $cursor = Get-CheckpointInteger ($Root.GetProperty('cursor'))
  $lines = Get-CheckpointInteger ($Root.GetProperty('snapshotLines'))
  $hash = $Root.GetProperty('snapshotHash').GetString()
  if ($cursor -ne $length -or $hash -cnotmatch '\A[a-f0-9]{64}\z' -or $lines -gt $cursor -or
      (($cursor -eq 0) -ne ($lines -eq 0))) { throw 'CHECKPOINT_BOUNDARY_INVALID' }
  if ($cursor -eq 0 -and $hash -cne 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855') { throw 'CHECKPOINT_EMPTY_HASH_INVALID' }
  $rows = $Root.GetProperty('rows')
  if ($rows.ValueKind -ne [System.Text.Json.JsonValueKind]::Array) { throw 'CHECKPOINT_ROWS_INVALID' }
  $audit = $Root.GetProperty('audit')
  Assert-CheckpointKeys $audit @('pathStatus','bytes','rows','parsedRows','malformedRows','truncated','malformedLineNumbers')
  if ($audit.GetProperty('pathStatus').ValueKind -ne [System.Text.Json.JsonValueKind]::String -or
      $audit.GetProperty('pathStatus').GetString() -cne 'ok' -or
      $audit.GetProperty('truncated').ValueKind -ne [System.Text.Json.JsonValueKind]::False -or
      $audit.GetProperty('malformedLineNumbers').ValueKind -ne [System.Text.Json.JsonValueKind]::Array -or
      $audit.GetProperty('malformedLineNumbers').GetArrayLength() -ne 0) { throw 'CHECKPOINT_AUDIT_INVALID' }
  $bytes = Get-CheckpointInteger ($audit.GetProperty('bytes'))
  if ((Get-CheckpointInteger ($audit.GetProperty('rows'))) -ne $rows.GetArrayLength() -or
      (Get-CheckpointInteger ($audit.GetProperty('parsedRows'))) -ne $rows.GetArrayLength() -or
      (Get-CheckpointInteger ($audit.GetProperty('malformedRows'))) -ne 0 -or $bytes -lt $cursor -or
      ($Root.GetProperty('partialTrailingRow').GetBoolean() -ne ($bytes -gt $cursor))) { throw 'CHECKPOINT_AUDIT_INVALID' }
  $prior = 0L
  $remaining = $cursor - $lines
  $utf8 = [Text.UTF8Encoding]::new($false,$true)
  $ordinal = -1
  foreach ($row in $rows.EnumerateArray()) {
    $ordinal++
    Assert-CheckpointKeys $row @('line','raw','rawSha256','byteLength','value')
    $line = Get-CheckpointInteger ($row.GetProperty('line'))
    if ($line -le $prior -or $line -gt $lines) { throw 'CHECKPOINT_LINE_INVALID' }
    $prior = $line
    $byteLength = Get-CheckpointInteger ($row.GetProperty('byteLength'))
    if ($byteLength -gt $remaining) { throw 'CHECKPOINT_RAW_IDENTITY_INVALID' }
    $remaining -= $byteLength
    $rowToken = $null
    if ($null -ne $ValidatedRowTokens -or ($null -ne $PriorRowTokens -and $ordinal -lt $PriorRowTokens.Count)) {
      $rowToken = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($utf8.GetBytes($row.GetRawText())))
    }
    # Only the same encoded row at the same ordinal can reuse its raw and
    # value checks from this observation. Envelope, line, byte bounds and
    # canonical prefix still apply. Hydration never takes this shortcut.
    if ($null -eq $ValidatedRows -and $null -ne $PriorRowTokens -and $ordinal -lt $PriorRowTokens.Count -and
        [string]::Equals($PriorRowTokens[$ordinal],$rowToken,[StringComparison]::Ordinal)) { continue }
    foreach ($field in @('raw','rawSha256')) {
      if ($row.GetProperty($field).ValueKind -ne [System.Text.Json.JsonValueKind]::String) { throw 'CHECKPOINT_ROW_STRING_INVALID' }
    }
    $raw = $row.GetProperty('raw').GetString()
    if ([string]::IsNullOrWhiteSpace($raw) -or $raw.Contains("`n") -or $raw.Contains("`r")) { throw 'CHECKPOINT_RAW_INVALID' }
    $rawBytes = $utf8.GetBytes($raw)
    $rawHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($rawBytes)).ToLowerInvariant()
    if ($byteLength -ne $rawBytes.Length -or
        -not [string]::Equals($row.GetProperty('rawSha256').GetString(),$rawHash,[StringComparison]::Ordinal)) { throw 'CHECKPOINT_RAW_IDENTITY_INVALID' }
    # Generic JSON equivalence checks the untrusted stored value against raw;
    # this is not a ledger read, line splitter, or dispatch reducer.
    $options = [System.Text.Json.JsonDocumentOptions]::new(); $options.MaxDepth = 1024
    $rawDocument = [System.Text.Json.JsonDocument]::Parse($raw,$options)
    try {
      Assert-CheckpointJsonNames $rawDocument.RootElement
      $normalized = ConvertFrom-CheckpointProjectionJson $raw
      $normalizedJson = ConvertTo-CheckpointJson $normalized
      $storedValue = $row.GetProperty('value')
      $storedJson = $storedValue.GetRawText()
      if (-not [string]::Equals($normalizedJson,$storedJson,[StringComparison]::Ordinal)) {
        # Different bytes need independent name validation. Exact bytes
        # already match the serialization of the duplicate-checked raw row.
        Assert-CheckpointJsonNames $storedValue
        $nodeOptions = [System.Text.Json.JsonDocumentOptions]::new(); $nodeOptions.MaxDepth = $script:CheckpointMaxDepth
        $rawNode = [System.Text.Json.Nodes.JsonNode]::Parse($normalizedJson,$null,$nodeOptions)
        $valueNode = [System.Text.Json.Nodes.JsonNode]::Parse($storedJson,$null,$nodeOptions)
        if (-not [System.Text.Json.Nodes.JsonNode]::DeepEquals($rawNode,$valueNode)) { throw 'CHECKPOINT_VALUE_MISMATCH' }
      }
      if ($null -ne $ValidatedRows) {
        $hydrated = [System.Management.Automation.OrderedHashtable]::new(5)
        foreach ($property in $row.EnumerateObject()) {
          switch -CaseSensitive ($property.Name) {
            'line' { $hydrated.Add('line',$line) }
            'raw' { $hydrated.Add('raw',$raw) }
            'rawSha256' { $hydrated.Add('rawSha256',$rawHash) }
            'byteLength' { $hydrated.Add('byteLength',$byteLength) }
            'value' { $hydrated.Add('value',$normalized) }
          }
        }
        $ValidatedRows.Add($hydrated)
      }
      if ($null -ne $ValidatedRowTokens) { $ValidatedRowTokens.Add($rowToken) }
    } finally { $rawDocument.Dispose() }
  }
  return 'valid'
}

function Read-CheckpointFile {
  param($Identity,$ValidatedCurrent=$null,[Collections.Generic.List[string]]$ValidatedRowTokens)
  $result = [pscustomobject]@{state='invalid';checkpoint=$null;path=$Identity.path;reason='CHECKPOINT_INVALID';token=$null}
  $stream = $null; $buffer = $null; $document = $null
  try {
    # Replacement can hold a write-access handle. Read access remains read-only;
    # symmetric read/write/delete sharing permits its atomic rename transition.
    $openClock = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
      try {
        $stream = [IO.File]::Open((dispatch-ledger-reader\Get-NonDispatchLedgerPath -Path $Identity.path),[IO.FileMode]::Open,[IO.FileAccess]::Read,([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        break
      } catch [IO.IOException] {
        # ReplaceFile can briefly deny opens even with compatible share flags.
        # Retry only that Windows sharing violation, never corruption, absence,
        # permission failures or arbitrary I/O errors; exclusive locks still refuse.
        if (-not $IsWindows -or $_.Exception.GetBaseException().HResult -ne -2147024864 -or $openClock.ElapsedMilliseconds -ge 250) { throw }
        [Threading.Thread]::Sleep(5)
      }
    }
    # Identity belongs to the captured bytes, including undecodable corruption.
    # Hash before strict decoding so invalid UTF-8 can be safely quarantined too.
    $buffer = [IO.MemoryStream]::new()
    $stream.CopyTo($buffer)
    $buffer.Position = 0
    $result.token = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($buffer)).ToLowerInvariant()
    # Only publication supplies this module-local observation. Bind it to the
    # same path and freshly captured bytes before reusing its validated cursor.
    if ($null -ne $ValidatedCurrent -and $ValidatedCurrent.state -ceq 'valid' -and
        [string]::Equals($ValidatedCurrent.path,$Identity.path,[StringComparison]::Ordinal) -and
        [string]::Equals($ValidatedCurrent.token,$result.token,[StringComparison]::Ordinal)) {
      return $ValidatedCurrent
    }
    $json = [Text.UTF8Encoding]::new($false,$true).GetString($buffer.GetBuffer(),0,[int]$buffer.Length)
    if ($json.StartsWith([string][char]0xfeff,[StringComparison]::Ordinal)) { $json=$json.Substring(1) }
    $options = [System.Text.Json.JsonDocumentOptions]::new(); $options.MaxDepth = $script:CheckpointMaxDepth
    $document = [System.Text.Json.JsonDocument]::Parse($json,$options)
    $validatedRows = [Collections.Generic.List[object]]::new()
    $root = $document.RootElement
    $result.state = Assert-CheckpointEnvelope $root $Identity $validatedRows $ValidatedRowTokens
    if ($result.state -eq 'valid') {
      $audit = Copy-CheckpointFields ($root.GetProperty('audit')) @{malformedLineNumbers=[object[]]@()}
      $result.checkpoint = Copy-CheckpointFields $root @{rows=$validatedRows.ToArray();audit=$audit}
      $result.reason = 'CHECKPOINT_STRUCTURALLY_VALID'
    } else { $result.reason = 'CHECKPOINT_SCHEMA_VERSION' }
  } catch [IO.FileNotFoundException] { $result.state='missing'; $result.reason='CHECKPOINT_MISSING'
  } catch [IO.DirectoryNotFoundException] { $result.state='missing'; $result.reason='CHECKPOINT_MISSING'
  } catch [IO.IOException] { $result.state='invalid'; $result.reason='CHECKPOINT_UNREADABLE'
  } catch [UnauthorizedAccessException] { $result.state='invalid'; $result.reason='CHECKPOINT_UNREADABLE'
  } catch { $result.state='invalid'; $result.checkpoint=$null; $result.reason='CHECKPOINT_INVALID'
  } finally {
    if ($null -ne $document) { $document.Dispose() }
    if ($null -ne $buffer) { $buffer.Dispose() }
    if ($null -ne $stream) { $stream.Dispose() }
  }
  return $result
}

function Read-DispatchHistoryCheckpoint {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$Path,[string]$ReducerVersion='dispatch-count/v1',[string]$ContractVersion='dispatch-history/v1')
  Read-VersionedCheckpoint (Get-CheckpointIdentity $Path) $ReducerVersion $ContractVersion
}

function Read-VersionedCheckpoint {
  param($Identity,[string]$ReducerVersion,[string]$ContractVersion,[Collections.Generic.List[string]]$ValidatedRowTokens)
  $result = Read-CheckpointFile $Identity -ValidatedRowTokens $ValidatedRowTokens
  if ($result.state -eq 'valid' -and (
      -not [string]::Equals($result.checkpoint.reducerVersion,$ReducerVersion,[StringComparison]::Ordinal) -or
      -not [string]::Equals($result.checkpoint.contractVersion,$ContractVersion,[StringComparison]::Ordinal))) {
    $result.state='version'; $result.checkpoint=$null; $result.reason='CHECKPOINT_VERSION_MISMATCH'
  }
  return $result
}

function Publish-DispatchHistoryCheckpoint {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$Path,[Parameter(Mandatory)]$History,
    [string]$ReducerVersion='dispatch-count/v1',[string]$ContractVersion='dispatch-history/v1')
  Publish-CheckpointHistory (Get-CheckpointIdentity $Path) $History $ReducerVersion $ContractVersion
}

function Publish-CheckpointHistory {
  param($Identity,$History,[string]$ReducerVersion,[string]$ContractVersion,$ValidatedCurrent=$null,
    [Collections.Generic.List[string]]$PriorRowTokens)
  $result = [pscustomobject]@{published=$false;reason='CHECKPOINT_PUBLISH_FAILED';path=$identity.path}
  $document = $null; $mutex = $null; $locked = $false; $temporary = $null; $temporaryOwned = $false
  try {
    $envelope = [ordered]@{schemaVersion=$script:CheckpointSchema;sourcePath=$identity.sourcePath;sourceKey=$identity.sourceKey
      reducerVersion=$ReducerVersion;contractVersion=$ContractVersion;complete=$History.complete
      snapshotLength=$History.snapshotLength;snapshotLines=$History.snapshotLines;snapshotHash=$History.snapshotHash;cursor=$History.cursor
      rows=@($History.rows);audit=$History.audit;partialTrailingRow=$History.partialTrailingRow}
    $json = ConvertTo-CheckpointJson $envelope
    $options = [System.Text.Json.JsonDocumentOptions]::new(); $options.MaxDepth = $script:CheckpointMaxDepth
    $document = [System.Text.Json.JsonDocument]::Parse($json,$options)
    if ((Assert-CheckpointEnvelope $document.RootElement $identity -PriorRowTokens $PriorRowTokens) -ne 'valid') { throw 'CHECKPOINT_INVALID' }
    # The validated JSON is immutable. Only an equal cursor needs the full
    # normalized projection; an advancing publisher only compares this scalar.
    $cursor = Get-CheckpointInteger ($document.RootElement.GetProperty('cursor'))
    $name = 'ChaseSets.DispatchHistoryCheckpoint.' + $identity.sourceKey
    if ($IsWindows) { $name = 'Local\' + $name }
    $mutex = [Threading.Mutex]::new($false,$name)
    try { $locked = $mutex.WaitOne($script:CheckpointMutexWaitMs) }
    catch [Threading.AbandonedMutexException] { $locked = $true }
    if (-not $locked) { $result.reason='CHECKPOINT_MUTEX_TIMEOUT'; return $result }
    $existing = Read-CheckpointFile $identity $ValidatedCurrent
    if ($existing.reason -eq 'CHECKPOINT_UNREADABLE') { $result.reason='CHECKPOINT_UNREADABLE'; return $result }
    if ($existing.state -eq 'valid') {
      if ($existing.checkpoint.cursor -gt $cursor) { $result.reason='CHECKPOINT_CURSOR_REGRESSION'; return $result }
      if ($existing.checkpoint.cursor -eq $cursor) {
        $envelope = ConvertFrom-Json -InputObject $json -AsHashtable -DateKind String -Depth $script:CheckpointMaxDepth -ErrorAction Stop
        $oldProjection = [ordered]@{}; $newProjection = [ordered]@{}
        foreach ($field in @('snapshotLength','snapshotLines','snapshotHash','cursor','rows','audit','partialTrailingRow')) {
          $oldProjection[$field]=$existing.checkpoint[$field]; $newProjection[$field]=$envelope[$field]
        }
        $oldNode = [System.Text.Json.Nodes.JsonNode]::Parse((ConvertTo-CheckpointJson $oldProjection),$null,$options)
        $newNode = [System.Text.Json.Nodes.JsonNode]::Parse((ConvertTo-CheckpointJson $newProjection),$null,$options)
        if (-not [System.Text.Json.Nodes.JsonNode]::DeepEquals($oldNode,$newNode)) { $result.reason='CHECKPOINT_EQUAL_CURSOR_CONFLICT'; return $result }
      }
    }
    $directory = [IO.Path]::GetDirectoryName($identity.path)
    [void][IO.Directory]::CreateDirectory($directory)
    $temporary = Join-Path $directory ($identity.sourceKey + '.' + [guid]::NewGuid().ToString('N') + '.tmp')
    $bytes = [Text.UTF8Encoding]::new($false,$true).GetBytes($json)
    $file = [IO.File]::Open((dispatch-ledger-reader\Get-NonDispatchLedgerPath -Path $temporary),[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
    $temporaryOwned = $true
    try { $file.Write($bytes,0,$bytes.Length); $file.Flush($true) } finally { $file.Dispose() }
    # Same-directory rename/replace is atomic. Delete races fail closed or leave
    # a complete replacement; the next caller can bootstrap after root deletion.
    if ([IO.File]::Exists($identity.path)) {
      try { [IO.File]::Replace($temporary,$identity.path,[System.Management.Automation.Language.NullString]::Value) }
      catch [IO.FileNotFoundException] { [IO.File]::Move($temporary,$identity.path) }
    } else { [IO.File]::Move($temporary,$identity.path) }
    $result.published=$true; $result.reason='CHECKPOINT_PUBLISHED'
  } catch { $result.reason='CHECKPOINT_PUBLISH_FAILED'
  } finally {
    if ($null -ne $document) { $document.Dispose() }
    if ($temporaryOwned) { try { [IO.File]::Delete($temporary) } catch {} }
    if ($locked) { $mutex.ReleaseMutex() }
    if ($null -ne $mutex) { $mutex.Dispose() }
  }
  return $result
}

function Move-CheckpointAside {
  param($Identity,[string]$ExpectedToken)
  $result=[pscustomobject]@{moved=$false;reason='CHECKPOINT_QUARANTINE_FAILED'}
  $mutex=$null;$locked=$false
  try {
    $name='ChaseSets.DispatchHistoryCheckpoint.'+$Identity.sourceKey
    if ($IsWindows) { $name='Local\'+$name }
    $mutex=[Threading.Mutex]::new($false,$name)
    try { $locked=$mutex.WaitOne($script:CheckpointMutexWaitMs) }
    catch [Threading.AbandonedMutexException] { $locked=$true }
    if (-not $locked) { $result.reason='CHECKPOINT_MUTEX_TIMEOUT';return $result }
    $current=Read-CheckpointFile $Identity
    if ($current.state -ceq 'missing') { $result.reason='CHECKPOINT_MISSING';return $result }
    if (-not $ExpectedToken -or $current.token -cne $ExpectedToken) { $result.reason='CHECKPOINT_CHANGED';return $result }
    $destination=$Identity.path+'.'+[guid]::NewGuid().ToString('N')+'.quarantine'
    [IO.File]::Move((dispatch-ledger-reader\Get-NonDispatchLedgerPath $Identity.path),
      (dispatch-ledger-reader\Get-NonDispatchLedgerPath $destination))
    $result.moved=$true;$result.reason='CHECKPOINT_QUARANTINED'
  } catch { $result.reason='CHECKPOINT_QUARANTINE_FAILED'
  } finally {
    if ($locked) { $mutex.ReleaseMutex() }
    if ($null -ne $mutex) { $mutex.Dispose() }
  }
  return $result
}

function New-CheckpointHistoryRefusal {
  param([string]$Reason,$History=$null)
  if ($null -eq $History) {
    $History=[pscustomobject][ordered]@{complete=$false;rows=@();audit=[ordered]@{pathStatus='checkpoint';bytes=0;rows=0;parsedRows=0;malformedRows=0;truncated=$false;malformedLineNumbers=@()}
      reason=$Reason;snapshotLength=0L;snapshotLines=0;snapshotHash=$null;cursor=0L;partialTrailingRow=$false}
  }
  $History.complete=$false;$History.reason=$Reason;$History.rows=@()
  $History.audit.rows=0;$History.audit.parsedRows=0
  return $History
}

function Read-CheckpointedDispatchHistory {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$Path,[string]$ReducerVersion='dispatch-count/v1',[string]$ContractVersion='dispatch-history/v1',
    [ValidateRange(0,[long]::MaxValue)][long]$MaxDeltaBytes=33554432,
    [ValidateRange(0,[int]::MaxValue)][int]$MaxDeltaRows=50000,[switch]$RequireTerminated,[ref]$ReadMetrics)
  $metrics=[ordered]@{readPasses=0;bytesRead=0L;tailParsedRows=0;rebuilds=0;publications=0;quarantines=0;publicationRetries=0;state='unknown';quarantineReason=$null}
  $identity=Get-CheckpointIdentity $Path
  try {
    # Publication races retry against the newly published prefix, never trust a
    # lower cursor or silently turn an unsuccessful read into empty authority.
    for ($attempt=0;$attempt -lt 2;$attempt++) {
      $rowTokens=[Collections.Generic.List[string]]::new()
      $stored=Read-VersionedCheckpoint $identity $ReducerVersion $ContractVersion $rowTokens
      if ($stored.reason -ceq 'CHECKPOINT_UNREADABLE') { return New-CheckpointHistoryRefusal 'CHECKPOINT_UNREADABLE' }
      $prefix=$null
      if ($stored.state -ceq 'valid') { $prefix=$stored.checkpoint;$metrics.state='steady' }
      else {
        if ($stored.state -cne 'missing') {
          $discard=Move-CheckpointAside $identity $stored.token
          if ($discard.moved) { $metrics.quarantines++ }
          elseif ($discard.reason -ceq 'CHECKPOINT_CHANGED') { $metrics.publicationRetries++;continue }
          elseif ($discard.reason -cne 'CHECKPOINT_MISSING') { return New-CheckpointHistoryRefusal $discard.reason }
        }
        $metrics.state=$stored.state+'-rebuild';$metrics.rebuilds++
      }
      $read=$null
      $history=dispatch-ledger-reader\Read-DispatchCountHistory -Path $Path -PrefixHistory $prefix -RequireTerminated:$RequireTerminated `
        -MaxDeltaBytes $MaxDeltaBytes -MaxDeltaRows $MaxDeltaRows -ReadMetrics ([ref]$read)
      foreach ($field in @('readPasses','bytesRead','tailParsedRows')) { $metrics[$field]+=$read.$field }
      if (-not $history.complete) {
        if ($null -ne $prefix -and $read.prefixStatus -in @('rewound','digest-mismatch')) {
          $reason=if ($read.prefixStatus -ceq 'rewound') {'CHECKPOINT_REWOUND'} else {'CHECKPOINT_DIGEST_MISMATCH'}
          $quarantine=Move-CheckpointAside $identity $stored.token
          $metrics.quarantineReason=$quarantine.reason
          if ($quarantine.moved) { $metrics.quarantines++ }
          $metrics.state='quarantined'
          # This observation refuses; only a subsequent observation may rebuild.
          return New-CheckpointHistoryRefusal $reason $history
        }
        return $history
      }
      # New trailing bytes without LF do not advance the committed cursor. The
      # current observation still reports its captured partial tail accurately.
      if ($null -ne $prefix -and $history.cursor -eq $prefix.cursor) { return $history }
      $published=if ($null -ne $prefix) {
        Publish-CheckpointHistory $identity $history $ReducerVersion $ContractVersion $stored $rowTokens
      } else { Publish-CheckpointHistory $identity $history $ReducerVersion $ContractVersion }
      if ($published.published) { $metrics.publications++;return $history }
      if ($published.reason -notin @('CHECKPOINT_CURSOR_REGRESSION','CHECKPOINT_EQUAL_CURSOR_CONFLICT')) {
        return New-CheckpointHistoryRefusal $published.reason $history
      }
      $metrics.publicationRetries++
    }
    return New-CheckpointHistoryRefusal 'CHECKPOINT_CHANGED'
  } finally {
    if ($null -ne $ReadMetrics) { $ReadMetrics.Value=[pscustomobject]$metrics }
  }
}

Export-ModuleMember -Function Get-DispatchHistoryCheckpointPath,Read-DispatchHistoryCheckpoint,Publish-DispatchHistoryCheckpoint,Read-CheckpointedDispatchHistory
