[CmdletBinding()]
param([string]$LoggerPath=(Join-Path $PSScriptRoot 'log-event.ps1'))

$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'routing-data-test-support.ps1')
$temp=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\','/')
$root=Join-Path $temp ('brief-attribution-history-'+[guid]::NewGuid().ToString('N'))
$owned=$false
$ledger=Join-Path $root 'dispatch-log.jsonl'
$oldRoot=$env:CHASE_SETS_ROUTING_DATA_ROOT
$oldLkg=$env:CHASE_SETS_ROUTING_LKG_PATH
$utf8=[Text.UTF8Encoding]::new($false)

function Assert-BriefHistory([bool]$Condition,[string]$Message) {
  if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
}
function Write-SyntheticPublication([string]$Revision,[string]$BodyHash) {
  $target=[ordered]@{issue=9906126;artifact='body';revision=$Revision;bodySha256=$BodyHash
    observedAt=[DateTimeOffset]::UtcNow.AddMilliseconds(-1).ToString('o')}
  $attr=[ordered]@{operation='publication';originalRowSha256=$null;authors=@()
    host=@{model='gpt-6.1-sol';effort='high';writing=$true};consumed=@();byteProof=$null}
  & $LoggerPath -Log dispatch -Kind decision-resolved -Issue 9906126 -NoBoard -OutFile $ledger `
    -BriefRevision ($target|ConvertTo-Json -Compress) -BriefAttribution ($attr|ConvertTo-Json -Compress -Depth 8) | Out-Null
}

try {
  Assert-BriefHistory (-not (Test-Path -LiteralPath $root)) 'fixture path must be fresh'
  [void][IO.Directory]::CreateDirectory($root)
  $owned=$true
  $snapshot=Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'controller-skills/model-routing/capability-matrix.json') | ConvertFrom-Json
  $fixture=New-RoutingMatrixFixture -Root (Join-Path $root 'routing') -Snapshot $snapshot
  $env:CHASE_SETS_ROUTING_DATA_ROOT=$fixture.stateRoot
  $env:CHASE_SETS_ROUTING_LKG_PATH=$fixture.lkgPath

  Write-SyntheticPublication 'SYNTHETIC-before-bound' ('a'*64)
  $fillerRows=53000
  $filler=((' '*640)+"`n")
  $writer=[IO.StreamWriter]::new($ledger,$true,$utf8)
  try {
    for ($i=0; $i -lt $fillerRows; $i++) { $writer.Write($filler) }
  } finally { $writer.Dispose() }
  $before=[IO.File]::ReadAllBytes($ledger)
  Assert-BriefHistory ($fillerRows -gt 50000 -and $before.LongLength -gt 32MB) 'fixture crosses both historical caps'

  Write-SyntheticPublication 'SYNTHETIC-after-bound' ('b'*64)
  $after=[IO.File]::ReadAllBytes($ledger)
  $sha=[Security.Cryptography.SHA256]::Create()
  try { $prefixHash=$sha.ComputeHash($after,0,$before.Length) } finally { $sha.Dispose() }
  Assert-BriefHistory ([Linq.Enumerable]::SequenceEqual($prefixHash,[Security.Cryptography.SHA256]::HashData($before))) 'publication preserves every original byte'
  $suffix=$utf8.GetString($after,$before.Length,$after.Length-$before.Length)
  Assert-BriefHistory ($suffix -cmatch '^\{[^\r\n]+\}\r?\n\z') 'exactly one complete row appended'
  $row=$suffix | ConvertFrom-Json
  Assert-BriefHistory ($row.kind -ceq 'decision-resolved' -and $row.issue -eq 9906126 -and
    $row.briefRevision.revision -ceq 'SYNTHETIC-after-bound' -and $row.briefRevision.bodySha256 -ceq ('b'*64) -and
    $row.briefAttribution.operation -ceq 'publication' -and $row.briefAttribution.host.writing -eq $true) 'exact publication identity retained'

  foreach ($invalid in @("{`n",'{}')) {
    [IO.File]::WriteAllBytes($ledger,$after)
    [IO.File]::AppendAllText($ledger,$invalid,$utf8)
    $originalHash=(Get-FileHash -LiteralPath $ledger -Algorithm SHA256).Hash
    $message=''
    try { Write-SyntheticPublication 'SYNTHETIC-must-refuse' ('c'*64) } catch { $message=$_.Exception.Message }
    Assert-BriefHistory ($message.Contains('BRIEF_ATTRIBUTION_INVALID: incomplete history') -and
      (Get-FileHash -LiteralPath $ledger -Algorithm SHA256).Hash -ceq $originalHash) 'malformed or unterminated history refuses without changing bytes'
  }
  Write-Output "PASS brief publication on $($before.LongLength) bytes with $fillerRows padding rows; exact append plus malformed and unterminated zero-append controls"
} finally {
  $env:CHASE_SETS_ROUTING_DATA_ROOT=$oldRoot
  $env:CHASE_SETS_ROUTING_LKG_PATH=$oldLkg
  if ($owned -and (Test-Path -LiteralPath $root)) {
    $created=Get-Item -LiteralPath $root
    Assert-BriefHistory ($created.Parent.FullName -ceq $temp -and
      -not ($created.Attributes -band [IO.FileAttributes]::ReparsePoint)) 'fixture cleanup stays inside the owning temp directory'
    Remove-Item -LiteralPath $root -Recurse -ErrorAction Stop
  }
}
