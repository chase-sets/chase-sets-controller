$ErrorActionPreference = 'Stop'
function Assert-True($Condition, [string]$Message) { if (-not $Condition) { throw "ASSERTION FAILED: $Message" } }
function Replace-One([string]$Text, [string]$Old, [string]$New) {
  Assert-True ([regex]::Matches($Text, [regex]::Escape($Old)).Count -eq 1) 'one exact split anchor'
  return $Text.Replace($Old, $New)
}
$root = Split-Path -Parent $PSScriptRoot
$source = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'invoke-heavy-verifier-fifo.test.ps1')).Replace("`r`n", "`n")
$baseline = (@(& git -C $root cat-file blob '905ac018366b60cf382951db2068dafcafb4d3cf') -join "`n") + "`n"
Assert-True ($LASTEXITCODE -eq 0) 'exact pre-split ordinary source readable'
$prelude = @'
. (Join-Path $PSScriptRoot 'suite-parts.ps1')
$skipControllerOrder = $false
$hostedPart = $null
if ($Part -like 'hosted-*') {
  Assert-SuiteSelection $Part @('hosted-controller','hosted-product','hosted-recovery') $PSBoundParameters @('Mutant','GuardRevision','MutantMatrix','MatrixMutants','MatrixThrottle')
  $hostedPart = $Part
  $skipControllerOrder = $hostedPart -ceq 'hosted-product'
  $Part = switch -CaseSensitive ($hostedPart) {
    'hosted-controller' { 'controller' }
    'hosted-recovery' { 'recovery' }
    default { 'all' }
  }
}
'@
$prelude = $prelude.Replace("`r`n", "`n")
$expected = Replace-One $baseline "'isolation','controller')][string]`$Part" "'isolation','controller','hosted-controller','hosted-product','hosted-recovery')][string]`$Part"
$expected = Replace-One $expected "`$ErrorActionPreference = 'Stop'" ("`$ErrorActionPreference = 'Stop'`n" + $prelude)
$expected = Replace-One $expected "  if(`$Part-eq'all') {`n  Test-ControllerOrder" "  if(`$Part-eq'all') {`n  if (-not `$skipControllerOrder) { Test-ControllerOrder }"
$boundary = @'
  if ($hostedPart -ceq 'hosted-product') {
    Write-Output "PASS FIFO hosted product and isolation cases wall=$([int]$suiteClock.Elapsed.TotalSeconds)s"
    return
  }
  if ($hostedPart -ceq 'hosted-recovery') { $now = [DateTimeOffset]::UtcNow }
'@
$anchor = '  # Recovery calls resolve the production Gate, with no arbitrary command.'
$expected = Replace-One $expected $anchor ($boundary.Replace("`r`n", "`n") + "`n" + $anchor)
$originalRecoveryBaseline = @'
  Clear-Queue;$recoveryBarrier=Start-Attempt $o Gate -Hold;Wait-For {Test-Path $recoveryBarrier.Marker} 'recovery owner barrier'
  $script:recoveryOwnerHash=Hash-File $owner
'@
$publishedRecoveryBaseline = @'
  Clear-Queue
  # Exercise the marker-before-publication window in the hosted recovery part.
  $publicationDelay=if($hostedPart -ceq 'hosted-recovery'){@{TestDelayChildPublicationMilliseconds=4000}}else{@{}}
  $recoveryBarrier=Start-Attempt $o Gate $publicationDelay -Hold
  Wait-For {Test-Path -LiteralPath $recoveryBarrier.Marker} 'recovery owner barrier'
  $wrapperId=[int]::Parse([IO.File]::ReadAllText($recoveryBarrier.Output+'.started'))
  $wrapperStart=(Get-Process -Id $wrapperId).StartTime.ToUniversalTime().ToString('o')
  $startedOwner=@{hash=$null}
  Wait-For {
    try {$bytes=[IO.File]::ReadAllBytes($owner)} catch [IO.IOException] {return $false}
    $record=[Text.Encoding]::UTF8.GetString($bytes)|ConvertFrom-Json -AsHashtable -NoEnumerate -DateKind String
    if($record -isnot [System.Collections.IDictionary] -or
      $record.pid -isnot [long] -or $record.pid -ne $wrapperId -or
      $record.processStartUtc -isnot [string] -or $record.processStartUtc -cne $wrapperStart -or
      $record.state -isnot [string] -or $record.state -cne 'started' -or
      $record.childPid -isnot [long] -or $record.childPid -le 0 -or
      $record.childProcessStartUtc -isnot [string] -or !$record.childProcessStartUtc){
      return $false
    }
    $startedOwner.hash=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
    return $true
  } 'exact started recovery owner'
  $script:recoveryOwnerHash=$startedOwner.hash
'@
$expected = Replace-One $expected ($originalRecoveryBaseline.Replace("`r`n", "`n")) ($publishedRecoveryBaseline.Replace("`r`n", "`n"))
$originalCopy = 'foreach($name in @(''dispatch-ownership.ps1'',''heavy-nested-owner.cs'',''heavy-nested-client.cjs'',''heavy-admission-preload.cjs'',''heavy-slot.cjs'',''heavy-admission-holder-launcher.cjs'')) { Copy-Item (Join-Path $PSScriptRoot $name) $runtime }'
$expected = Replace-One $expected $originalCopy ($originalCopy.Replace("'dispatch-ownership.ps1',", "'dispatch-ownership.ps1','review-head-contract.psm1',"))
$readJson = 'function Read-Json($Path) {'
$writeRouting = 'function Write-RoutingFixture($Value) { [IO.File]::WriteAllLines((Join-Path $runtime ''dispatch-log.jsonl''), @(($Value | ConvertTo-Json -Depth 16 -Compress))) }'
$expected = Replace-One $expected $readJson ($writeRouting + "`n" + $readJson)
$oldRoutingWrite = 'Write-Json (Join-Path $runtime ''dispatch-log.jsonl'') '
$newRoutingWrite = 'Write-RoutingFixture '
foreach ($prefix in @(
  '  ',
  '    $routing=Read-Json (Join-Path $runtime ''dispatch-log.jsonl'');$routing.row=''7'';',
  '  $routing=Read-Json (Join-Path $runtime ''dispatch-log.jsonl'');$routing.row=''13'';',
  '  $routing.row=''7'';'
)) {
  $suffix = if ($prefix -ceq '  ') { '@{ts=$record.recordedAt;' } else { '$routing' }
  $expected = Replace-One $expected ($prefix + $oldRoutingWrite + $suffix) ($prefix + $newRoutingWrite + $suffix)
}
Assert-True ($source -ceq $expected) 'full ordinary source, assertions, mutants and cleanup conserved except hosted selector, recovery publication ordering and snapshot fixture writes'

# End before the clock, source loading, temporary files or process fixtures.
$prefix = $source.Substring(0, $source.IndexOf('$suiteClock ='))
$probe = [scriptblock]::Create($prefix.Replace('$PSScriptRoot', "'$PSScriptRoot'") + @'
[pscustomobject]@{part=$Part;hosted=$hostedPart;skipController=$skipControllerOrder}
'@)
$hosted = @('hosted-controller','hosted-product','hosted-recovery')
foreach ($name in @('<default>','all','order','lifecycle','authority','recovery','isolation','controller') + $hosted) {
  $arguments = if ($name -ceq '<default>') { @{} } else { @{Part=$name} }
  $row = & $probe @arguments
  $want = switch ($name) {
    { $_ -cin @('<default>','hosted-product') } { 'all' }
    'hosted-controller' { 'controller' }
    'hosted-recovery' { 'recovery' }
    default { $name }
  }
  $wantHosted = if ($name -cin $hosted) { $name } else { $null }
  Assert-True ($row.part -ceq $want -and $row.hosted -ceq $wantHosted -and $row.skipController -eq ($name -ceq 'hosted-product')) "exact legacy/hosted selection: $name"
}
foreach ($part in $hosted) {
  $name = $part.ToUpperInvariant()
  $refused = $false
  try { & $probe -Part $name | Out-Null } catch { $refused = $_.Exception.Message -clike 'SUITE_PART:*' }
  Assert-True $refused "case-drifted hosted selector refuses before fixtures: $name"
}
$legacy = @{Mutant='';GuardRevision='';MutantMatrix=$false;MatrixMutants=@();MatrixThrottle=1}
foreach ($part in $hosted) {
  foreach ($name in $legacy.Keys) {
    $refused = $false
    $arguments = @{Part=$part;$name=$legacy[$name]}
    try { & $probe @arguments | Out-Null } catch { $refused = $_.Exception.Message -ceq "SUITE_PART: Part conflicts with $name" }
    Assert-True $refused "explicit legacy selector conflicts even false/empty: $part/$name"
  }
}
. (Join-Path $PSScriptRoot 'controller-ci.ps1') -Mode Library
. (Join-Path $PSScriptRoot 'suite-parts.ps1')
$manifest = Get-Content (Join-Path $PSScriptRoot 'controller-ci-parts.json') -Raw | ConvertFrom-Json -Depth 50
$item = @($manifest.items | Where-Object identity -CEQ 'test:invoke-heavy-verifier-fifo.test.ps1')
Assert-True ($item.Count -eq 1) 'one complete FIFO split mapping'
$inventory = @([pscustomobject]@{identity=$item[0].identity;path='.orchestrator/invoke-heavy-verifier-fifo.test.ps1';command='synthetic';arguments=@();restriction=$null})
$only = @{schemaVersion='controller-ci-parts/v1';items=$item}
Assert-CiManifest $inventory $only $root
$tasks = New-CiAssignments $inventory '' $only -ShardCount 16
Assert-True ((@($item[0].parts.name) -join ',') -ceq ($hosted -join ',') -and $tasks.Count -eq 3 -and @($tasks | Where-Object restriction).Count -eq 0) 'all three disjoint FIFO partitions are hosted requirements'
foreach ($name in $hosted) {
  $bad = $only | ConvertTo-Json -Depth 50 | ConvertFrom-Json -Depth 50
  $bad.items[0].parts = @($bad.items[0].parts | Where-Object name -CNE $name)
  $refused = $false
  try { Assert-CiManifest $inventory $bad $root } catch { $refused = $true }
  Assert-True $refused "missing FIFO partition refuses: $name"
}
Write-Output 'PASS FIFO full-source conservation, default and legacy preservation, hosted partition selection and complete mapping; no ordinary fixture/native/Job/signal execution'
