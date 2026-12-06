$ErrorActionPreference='Stop'
Import-Module (Join-Path $PSScriptRoot 'ledger-reader-census.psm1') -Force
$root=Join-Path ([IO.Path]::GetTempPath()) ('ledger-string-metadata-'+[guid]::NewGuid().ToString('N'))
$checks=0
function Check([bool]$Condition,[string]$Message) {
  $script:checks++
  if (-not $Condition) { throw "ASSERT: $Message" }
}
try {
  [void][IO.Directory]::CreateDirectory($root)
  $reader=Join-Path $root 'reader.ps1'
  [IO.File]::WriteAllText($reader,'# inert tracked fixture')
  git -C $root init -q
  if ($LASTEXITCODE) { throw 'fixture init failed' }
  git -C $root add -- reader.ps1
  if ($LASTEXITCODE) { throw 'fixture track failed' }
  git -C $root -c user.name=Synthetic -c user.email=synthetic@example.invalid commit -qm metadata
  if ($LASTEXITCODE) { throw 'fixture commit failed' }
  $cases=[ordered]@{
    literal=@($true,'[string]::IsNullOrWhiteSpace(''dispatch-log.jsonl'')')
    ordinal=@($true,'[System.String]::Equals(''dispatch-log.jsonl'',(''receipt.json''),[System.StringComparison]::Ordinal)')
    typed=@($true,'function Inspect([string]$Path) { Read-DispatchLedgerSnapshot -Path $Path; [string]::IsNullOrWhiteSpace($Path) }')
    typedEmpty=@($true,'function Inspect { param([System.String]$Path); Read-DispatchLedgerSnapshot -Path $Path; [string]::IsNullOrEmpty($Path) }')
    typedLiteral=@($true,'function Inspect([string]$Path) { Read-DispatchLedgerSnapshot -Path $Path; [string]::Equals($Path,''receipt.json'',[StringComparison]::OrdinalIgnoreCase) }')
    untyped=@($false,'function Inspect($Path) { Read-DispatchLedgerSnapshot -Path $Path; [string]::IsNullOrWhiteSpace($Path) }')
    wrapper=@($false,'function Inspect([object]$Path) { Read-DispatchLedgerSnapshot -Path $Path; [string]::IsNullOrWhiteSpace([string]$Path) }')
    changedVariable=@($false,'function Inspect([string]$Path) { Read-DispatchLedgerSnapshot -Path $Path; Remove-Variable Path; $Path=$other; [string]::IsNullOrWhiteSpace($Path) }')
    scopeQualified=@($false,'function Inspect([string]$Path) { Read-DispatchLedgerSnapshot -Path $script:Path; [string]::IsNullOrWhiteSpace($script:Path) }')
    deferred=@($false,'function Inspect([string]$Path) { Read-DispatchLedgerSnapshot -Path $Path; $closure={ [string]::IsNullOrWhiteSpace($Path) } }')
    otherType=@($false,'[Opaque.String]::IsNullOrWhiteSpace(''dispatch-log.jsonl'')')
    variableType=@($false,'$type=[string]; $type::IsNullOrWhiteSpace(''dispatch-log.jsonl'')')
    computedMember=@($false,'$member=''IsNullOrWhiteSpace''; [string]::$member(''dispatch-log.jsonl'')')
    generic=@($false,'[string]::IsNullOrWhiteSpace[int](''dispatch-log.jsonl'')')
    comparer=@($false,'[string]::Equals(''dispatch-log.jsonl'',''receipt.json'',$mode)')
    nestedIo=@($false,'[string]::IsNullOrEmpty([IO.File]::ReadAllText(''dispatch-log.jsonl''))')
  }
  $errors=[Collections.Generic.List[string]]::new()
  foreach ($name in $cases.Keys) {
    $c=Get-LedgerReaderCensus -Root $root -SourceOverride @{'reader.ps1'=$cases[$name][1]}
    $metadata=@($c.rows|Where-Object { $_.role -ceq 'metadata' -and $_.family -ceq 'string-predicate' })
    $unknown=@($c.violations | Where-Object family -CEQ 'unknown-static-type')
    if ($cases[$name][0]) {
      if ($metadata.Count -ne 1 -or -not $metadata[0].handled -or $metadata[0].authority -cne 'non-ledger' -or $metadata[0].owner -or $metadata[0].test -or $unknown.Count) {
        $errors.Add($name)
      }
    } elseif ($metadata.Count -or $unknown.Count -ne 1) { $errors.Add($name) }
    if ($name -ceq 'nestedIo') {
      Check (@($c.violations | Where-Object { $_.family -ceq 'IO.File.ReadAllText' -and $_.role -ceq 'reader' }).Count -eq 1) 'nested native I/O independently refuses'
    }
    Check ($c.scanned -eq 1 -and $c.total -eq 1) "complete fixture inventory $name"
  }
  Check (-not $errors.Count) "string metadata controls: $($errors -join ',')"
  # A literal .NET receiver does not make an instance method native:
  # PowerShell's type data can replace ToString outside the observed source.
  $instanceCalls=@('[guid]::Empty.ToString()','[System.Guid]::NewGuid().ToString(''N'')')
  $probe=Join-Path $root 'type-data-probe.ps1'
  $header=@'
$ErrorActionPreference='Stop'
Update-TypeData -TypeName System.Guid -MemberType ScriptMethod -MemberName ToString -Value {'synthetic-type-data'} -Force
'@
  [IO.File]::WriteAllText($probe, (@($header)+$instanceCalls -join [Environment]::NewLine))
  $probeOutput=@(& (Join-Path $PSHOME 'pwsh.exe') -NoProfile -NonInteractive -File $probe)
  Check ($LASTEXITCODE -eq 0 -and $probeOutput.Count -eq 2 -and @($probeOutput | Where-Object {$_ -cne 'synthetic-type-data'}).Count -eq 0) 'fresh native process proves both literal receivers are shadowable'
  $instanceSource=$instanceCalls -join [Environment]::NewLine
  $instanceCensus=Get-LedgerReaderCensus -Root $root -SourceOverride @{'reader.ps1'=$instanceSource}
  Check (@($instanceCensus.violations | Where-Object family -CEQ 'unknown-instance-type').Count -eq 2) 'both shadowable instance calls stay unresolved without local type-data syntax'
  "PASS ledger string metadata checks=$checks stringCases=$($cases.Count) shadowableInstances=$($instanceCalls.Count)"
} finally {
  $full=[IO.Path]::GetFullPath($root)
  if ((Split-Path -Parent $full).TrimEnd('\','/') -cne ([IO.Path]::GetFullPath([IO.Path]::GetTempPath())).TrimEnd('\','/') -or
      (Split-Path -Leaf $full) -cnotlike 'ledger-string-metadata-*') { throw 'unsafe string metadata fixture cleanup' }
  if (Test-Path -LiteralPath $full) { Remove-Item -LiteralPath $full -Recurse -Force }
}
