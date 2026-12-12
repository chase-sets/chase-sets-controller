[CmdletBinding()]
param(
  [ValidateSet('','suffix','publish','discard','cold-timing','warm-timing')][string]$Child = '',
  [string]$Ledger,
  [switch]$Benchmark
)
$ErrorActionPreference = 'Stop'
$module = Import-Module (Join-Path $PSScriptRoot 'review-head-contract.psm1') -Force -DisableNameChecking -PassThru
$utf8 = [Text.UTF8Encoding]::new($false)
$pwsh = Join-Path $PSHOME ('pwsh' + $(if ($IsWindows) { '.exe' }))

function Assert-Checkpoint($Condition, [string]$Message) {
  if (-not $Condition) { throw $Message }
}

function ConvertTo-HistoryJson($History) {
  ConvertTo-Json -InputObject $History -Compress -Depth 100
}

function Read-WithParseWitness([string]$Path, [hashtable]$Limits = @{}, [string]$AppendAfterCapture = '', [switch]$PublishAfterCapture,
    [string]$ReplaceAfterCapture = '', [switch]$DiscardAfterReplace) {
  & $module {
    param($Path, $Limits, $AppendAfterCapture, $PublishAfterCapture, $ReplaceAfterCapture, $DiscardAfterReplace, $Pwsh, $TestPath)
    $script:checkpointParseWitness = [Collections.Generic.List[string]]::new()
    function script:ConvertFrom-Json {
      [CmdletBinding()]
      param([Parameter(ValueFromPipeline)][string]$InputObject, [string]$DateKind)
      process {
        $script:checkpointParseWitness.Add($InputObject)
        $InputObject | Microsoft.PowerShell.Utility\ConvertFrom-Json -DateKind $DateKind
      }
    }
    $script:checkpointBeforeAppend = ${function:Get-OrchestrationLogFrameLength}
    $script:checkpointAppend = $AppendAfterCapture
    $script:checkpointAppendPath = $Path
    $script:checkpointPeer = if ($PublishAfterCapture) { @($Pwsh, $TestPath) } else { $null }
    $script:checkpointReplacement = $ReplaceAfterCapture
    $script:checkpointDiscard = if ($DiscardAfterReplace) { @($Pwsh, $TestPath) } else { $null }
    function script:Get-OrchestrationLogFrameLength([byte[]]$Bytes) {
      if ($script:checkpointAppend) {
        $appender = [IO.File]::Open($script:checkpointAppendPath, 'Append', 'Write', 'Read')
        try {
          $data = [Text.Encoding]::UTF8.GetBytes($script:checkpointAppend)
          $appender.Write($data)
        } finally { $appender.Dispose() }
      }
      if ($script:checkpointPeer) {
        $peer = & $script:checkpointPeer[0] -NoProfile -NonInteractive -File $script:checkpointPeer[1] -Child publish -Ledger $script:checkpointAppendPath
        $script:checkpointPeerPublished = $LASTEXITCODE -eq 0 -and $peer -ceq 'HISTORY_COMPLETE'
      }
      if ($script:checkpointReplacement) {
        [IO.File]::WriteAllText($script:checkpointAppendPath, $script:checkpointReplacement, [Text.UTF8Encoding]::new($false))
      }
      if ($script:checkpointDiscard) {
        $store = Join-Path (Split-Path -Parent $script:checkpointAppendPath) '.dispatch-history-checkpoint.d'
        $published = @(Get-ChildItem -LiteralPath $store -Filter '*.json' -File)
        if ($published.Count -ne 1) { throw 'ABA fixture did not observe B publish its active token' }
        $peer = & $script:checkpointDiscard[0] -NoProfile -NonInteractive -File $script:checkpointDiscard[1] -Child discard -Ledger $script:checkpointAppendPath 2>$null
        $script:checkpointPeerDiscarded = $LASTEXITCODE -eq 0 -and $peer -ceq 'HISTORY_COMPLETE' -and -not [IO.File]::Exists($published[0].FullName)
      }
      & $script:checkpointBeforeAppend $Bytes
    }
    try {
      $script:checkpointPeerPublished = $false
      $script:checkpointPeerDiscarded = $false
      $history = Read-ExactHeadReviewHistory -Path $Path @Limits
      [pscustomobject]@{ History = $history; Parsed = $script:checkpointParseWitness.ToArray(); PeerPublished = $script:checkpointPeerPublished; PeerDiscarded = $script:checkpointPeerDiscarded }
    } finally {
      Remove-Item -LiteralPath Function:ConvertFrom-Json
      Set-Item -LiteralPath Function:script:Get-OrchestrationLogFrameLength -Value $script:checkpointBeforeAppend
    }
  } $Path $Limits $AppendAfterCapture $PublishAfterCapture $ReplaceAfterCapture $DiscardAfterReplace $pwsh $PSCommandPath
}

if ($Child -eq 'suffix') {
  $result = Read-WithParseWitness $Ledger
  Assert-Checkpoint ($result.Parsed.Count -eq 1 -and $result.Parsed[0] -ceq '{"suffix":7}') 'new process did not parse exactly the committed suffix'
  ConvertTo-HistoryJson $result.History
  return
}
if ($Child -in @('publish','discard')) {
  (Read-ExactHeadReviewHistory -Path $Ledger -NoCheckpointPublication:($Child -eq 'discard')).reason
  return
}
if ($Child -in @('cold-timing','warm-timing')) {
  $clock = [Diagnostics.Stopwatch]::StartNew()
  if ($Child -eq 'cold-timing') {
    $history = Read-ExactHeadReviewHistory -Path $Ledger
  } else {
    $witness = Read-WithParseWitness $Ledger
    $history = $witness.History
    Assert-Checkpoint ($witness.Parsed.Count -eq 1 -and $witness.Parsed[0] -ceq '{"suffix":7}') 'benchmark did not resume the checkpoint'
  }
  $clock.Stop()
  $expectedRows = if ($Child -eq 'cold-timing') { 64000 } else { 64001 }
  Assert-Checkpoint ($history.complete -and $history.audit.parsedRows -eq $expectedRows) 'incomplete benchmark result'
  [pscustomobject]@{ phase = $Child; seconds = $clock.Elapsed.TotalSeconds; bytes = $history.audit.bytes; rows = $history.audit.rows } | ConvertTo-Json -Compress
  return
}

$temp = [IO.Path]::GetTempPath()
$root = Join-Path $temp ('review-head-checkpoint-test-' + [guid]::NewGuid().ToString('N'))
$runtime = Join-Path $root '.orchestrator'
$null = [IO.Directory]::CreateDirectory($runtime)
$ledger = Join-Path $runtime 'dispatch-log.jsonl'
$checkpointDir = Join-Path $runtime '.dispatch-history-checkpoint.d'

function Invoke-CheckpointChild([string]$Mode) {
  $result = & $pwsh -NoProfile -NonInteractive -File $PSCommandPath -Child $Mode -Ledger $ledger
  Assert-Checkpoint ($LASTEXITCODE -eq 0) "checkpoint child $Mode did not pass"
  return $result
}

function Reset-CheckpointMemory {
  & $module { $script:exactHeadHistoryCache = $null }
}

function Assert-CheckpointParity([string]$Reason, [hashtable]$Limits = @{}, [int]$ExpectedParses = -1,
    [string]$Diagnostic = '', [switch]$KeepMemory) {
  if (-not $KeepMemory) { Reset-CheckpointMemory }
  $expected = Read-ExactHeadReviewHistory -Path $ledger @Limits -NoCache
  $stderr = [Console]::Error
  $capture = [IO.StringWriter]::new()
  try {
    [Console]::SetError($capture)
    $actual = Read-WithParseWitness $ledger $Limits
  } finally {
    [Console]::SetError($stderr)
    $capture.Dispose()
  }
  Assert-Checkpoint ($actual.History.reason -ceq $Reason -and
    (ConvertTo-HistoryJson $actual.History) -ceq (ConvertTo-HistoryJson $expected)) "checkpoint parity: $Reason"
  if ($ExpectedParses -ge 0) {
    Assert-Checkpoint ($actual.Parsed.Count -eq $ExpectedParses) "checkpoint parse witness: $Reason expected $ExpectedParses, got $($actual.Parsed.Count)"
  }
  Assert-Checkpoint ($capture.ToString().Trim() -ceq $Diagnostic) "checkpoint diagnostic: expected '$Diagnostic', got '$($capture.ToString().Trim())'"
  return $actual.History
}

try {
  if ($Benchmark) {
    $row = '{"ts":"2026-12-12T12:30:31Z","kind":"dispatch","lane":"test-0123","pr":7123,"issue":2680,"row":"11","harness":"codex","model":"gpt-6.2-sol","effort":"high","head":"' + ('a' * 40) +
      '","dispatch":{"limits":[1,2,3],"scope":"test","allowEmpty":false},"note":"' + ('x' * 350) + '"}'
    $writer = [IO.StreamWriter]::new($ledger, $false, $utf8)
    $writer.NewLine = "`n"
    try { for ($i = 0; $i -lt 64000; $i++) { $writer.WriteLine($row) } }
    finally { $writer.Dispose() }
    Invoke-CheckpointChild 'cold-timing'
    $published = @(Get-ChildItem -LiteralPath $checkpointDir -Filter '*.json')
    Assert-Checkpoint ($published.Count -eq 1) 'cold run did not publish a checkpoint'
    Write-Output "checkpointBytes=$($published[0].Length)"
    [IO.File]::AppendAllText($ledger, '{"suffix":7}' + "`n", $utf8)
    Invoke-CheckpointChild 'warm-timing'
    return
  }

  # Exercise true cross-process reuse, preserving line numbers, blank lines,
  # raw text/hash/UTF-8 byte counts, nested types, root arrays and date strings.
  $prefix = '{"tag":"A","name":"n' + [char]0xe9 + '","nested":[{"i":[1,2],"z":[]}],"date":"2026-12-12T12:00:00Z"}' + "`r`n`r`n" +
    '[]' + "`n" + 'null' + "`n" + '[null]' + "`n" + '[[2]]' + "`n" + '[[],[null]]' + "`n" +
    '999999999999999999999999' + "`n" + '1e999' + "`n" + '-0.0' + "`n"
  [IO.File]::WriteAllText($ledger, $prefix, $utf8)
  $seed = Read-ExactHeadReviewHistory $ledger
  Assert-Checkpoint ($seed.complete) 'could not seed checkpoint'
  $checkpoints = @(Get-ChildItem -LiteralPath $checkpointDir -Filter '*.json')
  Assert-Checkpoint ($checkpoints.Count -eq 1) 'cold read did not publish exactly one canonical checkpoint'
  $checkpoint = $checkpoints[0].FullName
  [IO.File]::AppendAllText($ledger, '{"suffix":7}' + "`n", $utf8)
  $uncached = Read-ExactHeadReviewHistory $ledger -NoCache
  Assert-Checkpoint ((Invoke-CheckpointChild 'suffix') -ceq (ConvertTo-HistoryJson $uncached)) 'cross-process result not byte-identical to full parse'
  $null = Assert-CheckpointParity 'HISTORY_COMPLETE' @{} 0

  # Valid state with wrong metadata must miss, not merely fail its checksum.
  # Deleting a row and recomputing the state digest is a same-user forgery,
  # outside the checkpoint trust model. These mutations test binding and
  # unintentional corruption, not authentication against a local writer.
  $good = [IO.File]::ReadAllText($checkpoint)
  $goodState = $good.Substring(68, $good.Length - 69)
  foreach ($field in @('schema','contract','sourcePath','maxRows','maxBytes')) {
    $pattern = '"' + $field + '":(?:"(?:[^"\\]|\\.)*"|[0-9]+)'
    $replacement = '"' + $field + '":' + $(switch ($field) {
      'maxRows' { '400001' }
      'maxBytes' { '268435457' }
      default { '"foreign"' }
    })
    $changed = [regex]::Replace($goodState, $pattern, $replacement)
    Assert-Checkpoint ($changed -cne $goodState) "metadata mutant unavailable: $field"
    $digest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($utf8.GetBytes($changed)))
    [IO.File]::WriteAllText($checkpoint, ('["' + $digest + '",' + $changed + ']'), $utf8)
    $null = Assert-CheckpointParity 'HISTORY_COMPLETE' @{} $uncached.audit.parsedRows
  }
  [IO.File]::WriteAllText($checkpoint, ($good.Replace('suffix','SUFFIX')), $utf8)
  $null = Assert-CheckpointParity 'HISTORY_COMPLETE' @{} $uncached.audit.parsedRows
  [IO.File]::WriteAllText($checkpoint, '{corrupt', $utf8)
  $null = Assert-CheckpointParity 'HISTORY_COMPLETE' @{} $uncached.audit.parsedRows
  $exclusive = [IO.File]::Open($checkpoint, 'Open', 'Read', 'None')
  try { $null = Assert-CheckpointParity 'HISTORY_COMPLETE' @{} $uncached.audit.parsedRows }
  finally { $exclusive.Dispose() }

  # A same-size change is reported but resolved from authoritative bytes.
  $all = [IO.File]::ReadAllText($ledger)
  [IO.File]::WriteAllText($ledger, $all.Replace('"tag":"A"', '"tag":"B"'), $utf8)
  $tampered = Assert-CheckpointParity 'HISTORY_COMPLETE' @{} $uncached.audit.parsedRows 'CHECKPOINT_DIGEST_MISMATCH'
  Assert-Checkpoint ($tampered.audit.bytes -eq $uncached.audit.bytes -and $tampered.rows[0].value.tag -ceq 'B') 'same-size ledger change retained old row'
  $null = Assert-CheckpointParity 'HISTORY_COMPLETE' @{} 0

  # Create a clean 32-byte generation and rewind to 16. A different caller's
  # limits allow a full read, but cannot overwrite the higher published cursor.
  [IO.File]::Delete($checkpoint)
  $eight = '{"x":1}' + "`n"
  [IO.File]::WriteAllText($ledger, ($eight * 4), $utf8)
  $seed = Assert-CheckpointParity 'HISTORY_COMPLETE' @{} 4
  $at32 = [IO.File]::ReadAllText($checkpoint)
  Assert-Checkpoint ($seed.audit.bytes -eq 32) 'rewind fixture seed is not 32 bytes'
  [IO.File]::WriteAllText($ledger, ($eight * 2), $utf8)
  $shorter = Assert-CheckpointParity 'HISTORY_COMPLETE' @{ MaxRows = 400001 } 2
  Assert-Checkpoint ($shorter.audit.bytes -eq 16 -and [IO.File]::ReadAllText($checkpoint) -ceq $at32) 'a foreign-limit full read published a lower cursor'
  if ($IsWindows) {
    # Sharing allows decoding the stale checkpoint but prevents deleting it.
    $held = [IO.File]::Open($checkpoint, 'Open', 'Read', 'ReadWrite')
    try {
      foreach ($attempt in 1..3) {
        $null = Assert-CheckpointParity 'HISTORY_COMPLETE' @{} 2 'CHECKPOINT_REWOUND' -KeepMemory
        Assert-Checkpoint ([IO.File]::ReadAllText($checkpoint) -ceq $at32) 'held checkpoint changed'
      }
    } finally { $held.Dispose() }
  }
  $new = Assert-CheckpointParity 'HISTORY_COMPLETE' @{} 2 'CHECKPOINT_REWOUND'
  Assert-Checkpoint ($new.audit.bytes -eq 16 -and $new.rows.Count -eq 2) 'rewind retained old rows'
  $null = Assert-CheckpointParity 'HISTORY_COMPLETE' @{} 0

  # Prefix row budgets count physical lines, including nonvalues. Byte
  # ceilings include the uncommitted tail as in a full read.
  $bounded = @{ MaxRows = 3; MaxBytes = 90 }
  [IO.File]::Delete($checkpoint)
  [IO.File]::WriteAllText($ledger, '{"x":1}' + "`n`n", $utf8)
  $null = Assert-CheckpointParity 'HISTORY_COMPLETE' $bounded 1
  [IO.File]::AppendAllText($ledger, '{"x":2}' + "`n" + '{"x":3}' + "`n", $utf8)
  $limited = Assert-CheckpointParity 'HISTORY_TRUNCATED' $bounded 1
  Assert-Checkpoint ($limited.rows.Count -eq 2 -and $limited.rows[-1].line -eq 3) 'checkpoint did not apply the whole row budget'
  [IO.File]::AppendAllText($ledger, ('x' * 90), $utf8)
  $limited = Assert-CheckpointParity 'HISTORY_TRUNCATED' $bounded 0
  Assert-Checkpoint ($limited.audit.pathStatus -ceq 'oversize' -and $limited.rows.Count -eq 0) 'checkpoint bypassed the whole byte budget'

  [IO.File]::WriteAllText($ledger, '{"x":1}' + "`n", $utf8)
  [IO.File]::Delete($checkpoint)
  $null = Assert-CheckpointParity 'HISTORY_COMPLETE' @{} 1
  [IO.File]::AppendAllText($ledger, '{"v":{"a":1,"\u0061":2}}' + "`n" + '{"valid":true}' + "`n", $utf8)
  $malformed = Assert-CheckpointParity 'HISTORY_MALFORMED' @{} 1
  Assert-Checkpoint ($malformed.audit.malformedLineNumbers[0] -eq 2 -and $malformed.rows[-1].line -eq 3) 'malformed suffix lost physical audit'
  [IO.File]::WriteAllText($ledger, '{"x":1}' + "`n" + '{"unterminated":true}', $utf8)
  $partial = Assert-CheckpointParity 'HISTORY_MALFORMED' @{} 0
  Assert-Checkpoint ($partial.rows.Count -eq 1 -and $partial.audit.malformedLineNumbers[0] -eq 2) 'unterminated tail conferred a value or lost its refusal'
  [IO.File]::AppendAllText($ledger, "`n", $utf8)
  $settled = Assert-CheckpointParity 'HISTORY_COMPLETE' @{} 1
  Assert-Checkpoint ($settled.rows[-1].value.unterminated) 'committed LF did not expose the appended row'

  # An append that lands after the snapshot is captured but before cached
  # state is consumed does not alter this observation or fence the appender.
  Reset-CheckpointMemory
  $overlap = Read-WithParseWitness $ledger @{} ('{"concurrent":true}' + "`n")
  Assert-Checkpoint ($overlap.Parsed.Count -eq 0 -and
    (ConvertTo-HistoryJson $overlap.History) -ceq (ConvertTo-HistoryJson $settled)) 'overlapping append leaked across the captured EOF'
  $next = Assert-CheckpointParity 'HISTORY_COMPLETE' @{} 1
  Assert-Checkpoint ($next.rows[-1].value.concurrent) 'fresh capture missed overlapping append'

  [IO.File]::AppendAllText($ledger, '{"older":true}' + "`n", $utf8)
  Reset-CheckpointMemory
  $stale = Read-WithParseWitness $ledger @{} ('{"newer":true}' + "`n") -PublishAfterCapture
  Assert-Checkpoint ($stale.PeerPublished -and $stale.Parsed.Count -eq 1 -and $stale.History.rows[-1].value.older) 'overlapping readers lost their individual snapshot boundaries'
  Reset-CheckpointMemory
  $newest = Read-WithParseWitness $ledger
  Assert-Checkpoint ($newest.History.complete -and $newest.Parsed.Count -eq 0 -and $newest.History.rows[-1].value.newer) 'older checkpoint publication replaced a newer one or peer write failed'
  $newest = Assert-CheckpointParity 'HISTORY_COMPLETE' @{} 0
  Assert-Checkpoint ($newest.rows[-1].value.newer) 'older checkpoint publication replaced a newer one'

  # While A holds a two-row snapshot and no token, B appends/publishes three
  # and C rewinds to one and discards B's token. A must not publish despite
  # seeing the same missing token again.
  [IO.File]::Delete($checkpoint)
  [IO.File]::WriteAllText($ledger, ($eight * 2), $utf8)
  Reset-CheckpointMemory
  $aba = Read-WithParseWitness $ledger @{} $eight -PublishAfterCapture -ReplaceAfterCapture $eight -DiscardAfterReplace
  Assert-Checkpoint ($aba.PeerPublished -and $aba.PeerDiscarded -and $aba.History.complete -and $aba.History.rows.Count -eq 2 -and
    -not [IO.File]::Exists($checkpoint)) 'absent/published/discarded token ABA republished stale state'
  $null = Assert-CheckpointParity 'HISTORY_COMPLETE' @{} 1

  # Also prove a same-length change during publication is not a valid prefix.
  [IO.File]::Delete($checkpoint)
  Reset-CheckpointMemory
  $rewrite = Read-WithParseWitness $ledger -ReplaceAfterCapture ('{"x":2}' + "`n")
  Assert-Checkpoint ($rewrite.History.complete -and $rewrite.History.rows[0].value.x -eq 1 -and
    -not [IO.File]::Exists($checkpoint)) 'same-length ledger rewrite republished stale state'
  $current = Assert-CheckpointParity 'HISTORY_COMPLETE' @{} 1
  Assert-Checkpoint ($current.rows[0].value.x -eq 2) 'next call did not see the replacement'
  $noTemps = @(Get-ChildItem -LiteralPath $checkpointDir -Filter '*.tmp').Count -eq 0
  Assert-Checkpoint $noTemps 'checkpoint publication left a temporary file'

  $key = [IO.Path]::GetFileNameWithoutExtension($checkpoint)
  $tempStem = "exact-head-$key-"
  $staleTemp = Join-Path $checkpointDir ($tempStem + ('a' * 32) + '.tmp')
  $freshTemp = Join-Path $checkpointDir ($tempStem + ('b' * 32) + '.tmp')
  $foreignTemp = Join-Path $checkpointDir (('c' * 32) + '.tmp')
  $nearMatch = Join-Path $checkpointDir ($tempStem + ('d' * 31) + '.tmp')
  foreach ($file in @($staleTemp, $freshTemp, $foreignTemp, $nearMatch)) { [IO.File]::WriteAllText($file, 'fixture', $utf8) }
  foreach ($file in @($staleTemp, $foreignTemp, $nearMatch)) { [IO.File]::SetLastWriteTimeUtc($file, [datetime]::UtcNow.AddHours(-2)) }
  [IO.File]::AppendAllText($ledger, '{"trigger":true}' + "`n", $utf8)
  $null = Assert-CheckpointParity 'HISTORY_COMPLETE' @{} 1
  Assert-Checkpoint (-not [IO.File]::Exists($staleTemp) -and [IO.File]::Exists($freshTemp) -and
    [IO.File]::Exists($foreignTemp) -and [IO.File]::Exists($nearMatch)) 'publication did not clean only its own stale temp'

  # Exercise an actual governed logger call on a canonical-named fixture.
  # Cold history must not seed, and a newer ledger with a usable checkpoint
  # must not refresh that checkpoint in the append mutex.
  $lockedRuntime = Join-Path $root 'writer/.orchestrator'
  $null = [IO.Directory]::CreateDirectory($lockedRuntime)
  $lockedLedger = Join-Path $lockedRuntime 'dispatch-log.jsonl'
  $lockedStore = Join-Path $lockedRuntime '.dispatch-history-checkpoint.d'
  $logger = Join-Path $PSScriptRoot 'log-event.ps1'
  $startedAt = [datetimeoffset]::UtcNow.AddMinutes(-1).ToString('o')
  [IO.File]::WriteAllText($lockedLedger, '{"kind":"note"}' + "`n", $utf8)
  & $logger -Log dispatch -Kind dispatch -Issue 908615 -Lane checkpoint-lock-cold -ObservedStartAt $startedAt -ObservedEvidence 'transcript-ctime:cold.jsonl' -OutFile $lockedLedger -NoBoard | Out-Null
  Assert-Checkpoint (-not [IO.Directory]::Exists($lockedStore) -and [IO.File]::ReadAllLines($lockedLedger).Length -eq 2) 'cold governed writer published a checkpoint or failed to append'
  $unlocked = Read-ExactHeadReviewHistory $lockedLedger
  Assert-Checkpoint ($unlocked.complete -and $unlocked.rows.Count -eq 2) 'unlocked read could not seed the writer fixture'
  $lockedCheckpoint = (Get-ChildItem -LiteralPath $lockedStore -Filter '*.json').FullName
  $lockedBytes = [IO.File]::ReadAllText($lockedCheckpoint)
  [IO.File]::AppendAllText($lockedLedger, '{"kind":"note"}' + "`n", $utf8)
  & $logger -Log dispatch -Kind dispatch -Issue 908615 -Lane checkpoint-lock-warm -ObservedStartAt $startedAt -ObservedEvidence 'transcript-ctime:warm.jsonl' -OutFile $lockedLedger -NoBoard | Out-Null
  Assert-Checkpoint ([IO.File]::ReadAllText($lockedCheckpoint) -ceq $lockedBytes -and
    [IO.File]::ReadAllLines($lockedLedger).Length -eq 4) 'governed writer refreshed the checkpoint or failed to append'

  foreach ($site in @(@{ Name = 'log-event.ps1'; Count = 7 }, @{ Name = 'landing-preflight.ps1'; Count = 3 })) {
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot $site.Name), [ref]$null, [ref]$null)
    $reads = @($ast.FindAll({
      param($node)
      $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Invoke-WithOrchestrationLogLock'
    }, $true) | ForEach-Object { $_.FindAll({
      param($node)
      $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Read-ExactHeadReviewHistory'
    }, $true) })
    Assert-Checkpoint ($reads.Count -ge $site.Count) "append-lock read inventory disappeared in $($site.Name)"
    foreach ($read in $reads) {
      Assert-Checkpoint ($read.CommandElements.ParameterName -ccontains 'NoCheckpointPublication') "unprotected append-lock checkpoint read in $($site.Name)"
    }
  }
  Write-Output 'PASS exact-head checkpoint: suffix/full parity, stale recovery, ABA and hash fences, limits, malformed, concurrent append and lock-safe publication'
} finally {
  $resolved = (Resolve-Path -LiteralPath $root).Path
  if (-not $resolved.StartsWith((Join-Path $temp 'review-head-checkpoint-test-'), [StringComparison]::Ordinal)) {
    throw 'unsafe checkpoint fixture cleanup path'
  }
  Remove-Item -LiteralPath $resolved -Recurse -Force
}
