$ErrorActionPreference='Stop'
function Assert-Query([bool]$Condition,[string]$Message) {
  if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
}
$root=Join-Path ([IO.Path]::GetTempPath()) ('ledger-query-paths-'+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($root)
$ledger=Join-Path $root 'dispatch-log.jsonl'
$entry=Join-Path $root 'dispatch-count-history.ps1'
try {
  $source=Join-Path $PSScriptRoot 'dispatch-count-history.ps1'
  $rows=('{"kind":"dispatch","issue":908126}' + "`n") * 15
  [IO.File]::WriteAllText($ledger,$rows,[Text.UTF8Encoding]::new($false))
  $complete=& $source -DispatchIssue 908126 -DispatchCandidateState open -DispatchAuthority clear -DispatchLogPath $ledger | ConvertFrom-Json
  Assert-Query ($complete.state -ceq 'DUE' -and $complete.dispatchCount -eq 15) 'the active CLI reads the complete, terminated ledger'

  [IO.File]::AppendAllText($ledger,'{"kind":')
  $before=(Get-FileHash -LiteralPath $ledger -Algorithm SHA256).Hash
  $partial=& $source -DispatchIssue 908126 -DispatchCandidateState open -DispatchAuthority clear -DispatchLogPath $ledger | ConvertFrom-Json
  Assert-Query ($partial.state -ceq 'UNKNOWN' -and $partial.action -ceq 'NONE' -and $null -eq $partial.dispatchCount) 'partial tail cannot authorize a decision'
  Assert-Query ((Get-FileHash -LiteralPath $ledger -Algorithm SHA256).Hash -ceq $before) 'query path never modifies the ledger'

  Copy-Item -LiteralPath $source -Destination $entry
  . $entry -Library -RuntimeRoot $root
  $failure=''
  try { Read-DispatchCountHistory -Path $ledger | Out-Null } catch { $failure=$_.Exception.Message }
  Assert-Query ($failure.Contains((Join-Path $root 'dispatch-ledger-reader.psm1'))) 'missing installed owner refuses even if another runtime loaded the module'
  Write-Output 'PASS ledger-reader-query-paths active CLI complete=DUE partial=UNKNOWN missing owner=REFUSED'
} finally {
  foreach ($path in @($entry,$ledger)) { [IO.File]::Delete($path) }
  [IO.Directory]::Delete($root)
}
