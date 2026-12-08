$ErrorActionPreference='Stop'
Import-Module (Join-Path $PSScriptRoot 'ledger-reader-census.psm1') -Force
$checks=0
function Check([bool]$Value,[string]$Message){$script:checks++;if(-not $Value){throw "ASSERT: $Message"}}
$root=Join-Path ([IO.Path]::GetTempPath()) ('ledger-owner-factory-'+[guid]::NewGuid().ToString('N'))
try {
  [void][IO.Directory]::CreateDirectory((Join-Path $root '.orchestrator'))
  $actual=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'dispatch-ledger-reader.psm1'),[ref]$null,[ref]$null)
  $factory=@($actual.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq 'Open-DispatchLedgerReadStream'},$true))
  Check ($factory.Count -eq 1) 'one actual native owner factory'
  $source=$factory[0].Extent.Text
  $path='.orchestrator/dispatch-ledger-reader.psm1'
  [IO.File]::WriteAllText((Join-Path $root $path),$source)
  [IO.File]::WriteAllText((Join-Path $root 'driver.ps1'),"Open-DispatchLedgerReadStream -Path 'dispatch-log.jsonl'")
  [IO.File]::WriteAllText((Join-Path $root 'other.psm1'),'# tracked sibling')
  & git -C $root init -q
  if($LASTEXITCODE){throw 'fixture init failed'}
  & git -C $root add .orchestrator/dispatch-ledger-reader.psm1 driver.ps1 other.psm1
  if($LASTEXITCODE){throw 'fixture track failed'}
  & git -C $root -c user.name=Synthetic -c user.email=synthetic@example.invalid commit -qm factory
  if($LASTEXITCODE){throw 'fixture commit failed'}
  $baseline=Get-LedgerReaderCensus -Root $root
  $owned=@($baseline.rows|Where-Object owner)
  Check ($owned.Count -eq 1 -and $owned[0].handled -and $owned[0].family -ceq 'IO.File.Open' -and $owned[0].authority -ceq 'dispatch') 'actual factory native expression recognized as sole owner'
  $cases=[ordered]@{
    trivia=@(1,$source.Replace('return [IO.File]',"return <# same native operation #> [IO.File]"))
    genericOpen=@(0,$source.Replace('[IO.File]::Open(','[IO.File]::Open[int]('))
    modeInvocation=@(0,$source.Replace('[IO.FileMode]::Open,','[IO.FileMode]::Open(),'))
    accessInvocation=@(0,$source.Replace('[IO.FileAccess]::Read,','[IO.FileAccess]::Read(),'))
    shareInvocation=@(0,$source.Replace('[IO.FileShare]::ReadWrite)','[IO.FileShare]::ReadWrite())'))
    scriptDuplicate=@(0,($source+"`n"+'function script:Open-DispatchLedgerReadStream([string]$Path) { return ''SHADOW'' }'))
    localDuplicate=@(0,($source+"`n"+'function local:Open-DispatchLedgerReadStream([string]$Path) { return ''SHADOW'' }'))
    globalDuplicate=@(0,($source+"`n"+'function global:Open-DispatchLedgerReadStream([string]$Path) { return ''SHADOW'' }'))
    privateDuplicate=@(0,($source+"`n"+'function private:Open-DispatchLedgerReadStream([string]$Path) { return ''SHADOW'' }'))
    qualifiedOnly=@(0,$source.Replace('function Open-','function script:Open-'))
    readWrite=@(0,$source.Replace('[IO.FileAccess]::Read,','[IO.FileAccess]::ReadWrite,'))
    write=@(0,$source.Replace('[IO.FileAccess]::Read,','[IO.FileAccess]::Write,'))
    shareRead=@(0,$source.Replace('[IO.FileShare]::ReadWrite','[IO.FileShare]::Read'))
    shareComment=@(0,$source.Replace('[IO.FileShare]::ReadWrite','[IO.FileShare]::Read <# FileShare]::ReadWrite #>'))
    create=@(0,$source.Replace('[IO.FileMode]::Open','[IO.FileMode]::Create'))
    wrongPath=@(0,$source.Replace('::Open($Path,','::Open($Other,'))
    literalPath=@(0,$source.Replace('::Open($Path,',"::Open('dispatch-log.jsonl',"))
    untyped=@(0,$source.Replace('[string]$Path','$Path'))
    extraParameter=@(0,$source.Replace('[string]$Path)','[string]$Path,$Other)'))
    defaultValue=@(0,$source.Replace('[string]$Path)',"[string]`$Path='dispatch-log.jsonl')"))
    extraStatement=@(0,$source.Replace('return [IO.File]','[IO.File]::ReadAllText($Path);return [IO.File]'))
    nested=@(0,('function Wrapper {'+$source+'}'))
    duplicate=@(0,($source+"`n"+$source))
    legacyLookalike=@(0,$source.Replace('Open-DispatchLedgerReadStream','Read-DispatchLedgerSnapshot').Replace('[IO.FileAccess]::Read,','[IO.FileAccess]::ReadWrite,'))
  }
  foreach($name in $cases.Keys){
    $c=Get-LedgerReaderCensus -Root $root -SourceOverride @{$path=$cases[$name][1]}
    $owners=@($c.rows|Where-Object owner)
    Check ($owners.Count -eq $cases[$name][0]) "owner proof $name owners=$($owners.Count)"
    "OWNER-PROOF case=$name owners=$($owners.Count) expected=$($cases[$name][0])"
  }
  $c=Get-LedgerReaderCensus -Root $root -SourceOverride @{$path=($source+"`n"+'[IO.File]::Open(''dispatch-log.jsonl'',[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::ReadWrite)')}
  Check (@($c.rows|Where-Object owner).Count -eq 1 -and @($c.violations|Where-Object family -CEQ 'IO.File.Open').Count -eq 1) 'sibling native read never inherits factory authority'
  $c=Get-LedgerReaderCensus -Root $root -SourceOverride @{$path=($source+"`n"+'$io=[IO.File];$io::ReadAllText(''dispatch-log.jsonl'')')}
  Check (@($c.rows|Where-Object owner).Count -eq 1 -and @($c.violations|Where-Object family -CEQ 'IO.File.ReadAllText').Count -eq 1) 'native type-alias sibling remains independently unowned'
  $c=Get-LedgerReaderCensus -Root $root -SourceOverride @{$path='# moved';'other.psm1'=$source}
  Check (@($c.rows|Where-Object owner).Count -eq 0 -and @($c.violations|Where-Object family -CEQ 'IO.File.Open').Count -eq 1) 'same factory text outside actual module has no authority'
  $appendPath='.orchestrator/orchestration-log-lock.psm1'
  $appendActual=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'orchestration-log-lock.psm1'),[ref]$null,[ref]$null)
  $append=@($appendActual.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq 'Open-OrchestrationLogAppendStream'},$true))
  Check ($append.Count -eq 1) 'one actual native append factory'
  $appendSource=$append[0].Extent.Text
  [IO.File]::WriteAllText((Join-Path $root $appendPath),$appendSource)
  & git -C $root add -- $appendPath
  if($LASTEXITCODE){throw 'append fixture track failed'}
  $appendCases=[ordered]@{
    canonical=$appendSource
    trivia=$appendSource.Replace('return [IO.File]',"return <# same append operation #> [IO.File]")
    broadened=$appendSource.Replace('else { [IO.FileAccess]::Write }','else { [IO.FileAccess]::ReadWrite }')
    readBranchChanged=$appendSource.Replace('if ($ReadBeforeAppend) { [IO.FileAccess]::ReadWrite }','if ($ReadBeforeAppend) { [IO.FileAccess]::Read }')
    readModeChanged=$appendSource.Replace('if ($ReadBeforeAppend) { [IO.FileMode]::OpenOrCreate }','if ($ReadBeforeAppend) { [IO.FileMode]::Create }')
    wrongSelector=$appendSource.Replace('if ($ReadBeforeAppend) { [IO.FileAccess]', 'if ($true) { [IO.FileAccess]')
    changedShare=$appendSource.Replace('[IO.FileShare]::Read)','[IO.FileShare]::ReadWrite)')
    changedMode=$appendSource.Replace('[IO.FileMode]::Append','[IO.FileMode]::OpenOrCreate')
    changedPath=$appendSource.Replace('::Open($Path,','::Open($Other,')
    rebound=$appendSource.Replace('return [IO.File]::Open','$Path = $Other; return [IO.File]::Open')
    scopedDuplicate=$appendSource+"`n"+'function script:Open-OrchestrationLogAppendStream { return $null }'
    extraRead=$appendSource.Replace('return [IO.File]::Open','[IO.File]::ReadAllText($Path); return [IO.File]::Open')
    changedRetry=$appendSource.Replace('-2147024864','-2147024891')
  }
  foreach($name in $appendCases.Keys){
    $c=Get-LedgerReaderCensus -Root $root -SourceOverride @{$appendPath=$appendCases[$name]}
    $sites=@($c.rows|Where-Object {$_.path -ceq $appendPath -and $_.family -ceq 'IO.File.Open'})
    Check ($sites.Count -eq 1) "append site is inventoried: $name"
    if($name -cin @('canonical','trivia')){
      Check ($sites[0].role -ceq 'writer' -and $sites[0].authority -ceq 'dispatch' -and $sites[0].owner -and $sites[0].handled) "exact append site belongs to the writer: $name"
    }else{
      Check ($appendCases[$name] -cne $appendSource -and -not $sites[0].owner -and -not $sites[0].handled) "changed append site remains unresolved: $name"
    }
  }
  $sibling='function Write-Sibling([string]$Path) { [IO.File]::Open($Path,[IO.FileMode]::Append,[IO.FileAccess]::Write,[IO.FileShare]::Read) }'
  $c=Get-LedgerReaderCensus -Root $root -SourceOverride @{$appendPath=($appendSource+"`n"+$sibling)}
  Check (@($c.rows|Where-Object {$_.path -ceq $appendPath -and $_.family -ceq 'IO.File.Open' -and $_.owner}).Count -eq 1 -and
    @($c.violations|Where-Object {$_.path -ceq $appendPath -and $_.family -ceq 'IO.File.Open' -and $_.role -ceq 'writer'}).Count -eq 1) 'identical sibling open remains an unresolved writer'
  $c=Get-LedgerReaderCensus -Root $root -SourceOverride @{$appendPath='# moved';'other.psm1'=$appendSource}
  Check (@($c.violations|Where-Object {$_.path -ceq 'other.psm1' -and $_.family -ceq 'IO.File.Open' -and $_.role -ceq 'reader' -and -not $_.owner -and -not $_.handled}).Count -eq 1) 'outside the owner, variable access remains an unresolved possible read'
  $nonLedger=$sibling.Replace('::Open($Path,',"::Open('fixture-only.tmp',")
  $c=Get-LedgerReaderCensus -Root $root -SourceOverride @{'other.psm1'=$nonLedger}
  Check (@($c.rows|Where-Object {$_.path -ceq 'other.psm1' -and $_.family -ceq 'IO.File.Open' -and $_.role -ceq 'writer' -and $_.handled -and -not $_.owner -and $_.authority -ceq 'non-ledger'}).Count -eq 1) 'exact non-ledger open remains a handled but non-owner writer'
  $borrowed=@($actual.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq 'Find-DispatchLedgerRecordedLanding'},$true))
  $prelude=@($actual.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -cin @('Assert-NonDispatchLedgerPath','Test-RecordedLandingIdentity')},$true))
  Check ($borrowed.Count -eq 1 -and $prelude.Count -eq 2) 'one actual lookup and its module fixtures'
  $borrowedSource=$borrowed[0].Extent.Text
  $borrowedCases=[ordered]@{
    canonical=$borrowedSource
    trivia=$borrowedSource.Replace('= [IO.StreamReader]', '= <# same borrow #> [IO.StreamReader]')
    reopen=$borrowedSource.Replace('[IO.StreamReader]::new($Stream,','[IO.StreamReader]::new($Stream.Name,').Replace(',$true,65536,$true)', ',$true,65536)')
    closesHandle=$borrowedSource.Replace('65536,$true)','65536,$false)')
    noDispose=$borrowedSource.Replace('finally { $reader.Dispose() }','finally { $null }')
    rebind=$borrowedSource.Replace('$Stream.Position = 0','$Stream=[IO.File]::OpenRead($Stream.Name); $Stream.Position = 0')
    scopedDuplicate=$borrowedSource+"`n"+'function script:Find-DispatchLedgerRecordedLanding { return $null }'
  }
  foreach ($name in $borrowedCases.Keys) {
    $fixture=(($prelude | ForEach-Object {$_.Extent.Text}) -join "`n")+"`n"+$borrowedCases[$name]+"`n"+
      'Export-ModuleMember -Function Assert-NonDispatchLedgerPath,Find-DispatchLedgerRecordedLanding'
    $c=Get-LedgerReaderCensus -Root $root -SourceOverride @{$path=$fixture}
    $sites=@($c.rows|Where-Object {$_.path -ceq $path -and $_.family -ceq 'StreamReader' -and $_.role -ceq 'reader'})
    Check ($sites.Count -eq 1) "borrowed reader remains inventoried: $name"
    if ($name -cin @('canonical','trivia')) {
      Check ($sites[0].owner -and $sites[0].handled -and $sites[0].authority -ceq 'dispatch') "only the governed handle borrow is admitted: $name"
    } else {
      Check ($borrowedCases[$name] -cne $borrowedSource -and -not $sites[0].owner -and -not $sites[0].handled) "unsafe handle borrow remains unresolved: $name"
    }
  }
  $c=Get-LedgerReaderCensus -Root $root -SourceOverride @{'other.psm1'=$borrowedSource}
  Check (@($c.violations|Where-Object {$_.path -ceq 'other.psm1' -and $_.family -ceq 'StreamReader' -and -not $_.owner -and -not $_.handled}).Count -eq 1) 'borrowed handle outside owner module remains unresolved'
  $loggerPath='.orchestrator/log-event.ps1'
  $loggerAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path (Split-Path -Parent $PSScriptRoot) $loggerPath),[ref]$null,[ref]$null)
  $lockCall=@($loggerAst.EndBlock.Statements | Where-Object { $_.Extent.Text.StartsWith('Invoke-WithOrchestrationLogLock ',[StringComparison]::Ordinal) })
  Check ($lockCall.Count -eq 1) 'actual logger has one top-level writer lock'
  $suffixStart=$lockCall[0].Extent.Text.IndexOf('  $landed = $Kind',[StringComparison]::Ordinal)
  Check ($suffixStart -gt 0) 'actual lookup is in the writer lock tail'
  $boundary=@($loggerAst.EndBlock.Statements | Where-Object {
    $_.Extent.Text -cmatch '^(Import-Module .*?(?:dispatch-ledger-reader|orchestration-log-lock|review-head-contract)\.psm1|\$(?:target|targetParent) = )'
  } | ForEach-Object { $_.Extent.Text })
  Check ($boundary.Count -eq 5) 'real logger import and target bindings'
  $header=$lockCall[0].Extent.Text.Substring(0,$lockCall[0].Extent.Text.IndexOf('{')+1)
  $logger=($boundary -join "`n")+"`n"+$header+"`n"+$lockCall[0].Extent.Text.Substring($suffixStart)
  [IO.File]::WriteAllText((Join-Path $root $loggerPath),$logger)
  & git -C $root add -- $loggerPath
  if($LASTEXITCODE){throw 'logger fixture track failed'}
  $moduleSource=[IO.File]::ReadAllText((Join-Path $PSScriptRoot 'dispatch-ledger-reader.psm1'))
  $lockSource=[IO.File]::ReadAllText((Join-Path $PSScriptRoot 'orchestration-log-lock.psm1'))
  $lookup='dispatch-ledger-reader\Find-DispatchLedgerRecordedLanding $stream'
  $lockCallText=$logger.Substring($logger.IndexOf($header,[StringComparison]::Ordinal))
  $loggerCases=[ordered]@{
    canonical=$logger
    rebound=$logger.Replace("    if (`$landed) {","    `$stream = `$otherStream`n    if (`$landed) {")
    wrongHandle=$logger.Replace($lookup,'dispatch-ledger-reader\Find-DispatchLedgerRecordedLanding $otherStream')
    noLock=$logger.Replace($lockCallText,('& {'+$lockCallText.Substring($header.Length)))
    wrongRoot=$logger.Replace('-Root $targetParent','-Root $otherParent')
    wrongImport=$logger.Replace('orchestration-log-lock.psm1','other.psm1')
    importShadow=$logger.Replace($boundary[1],($boundary[1]+"`n"+'Import-Module $replacement -Force'))
    removedReaderImport=$logger.Replace($boundary[0],'# missing reader import')
    changedTarget=$logger.Replace('if ($OutFile) { $OutFile }','if ($OutFile) { $Other }')
  }
  foreach($name in $loggerCases.Keys) {
    $scan=Get-LedgerReaderCensus -Root $root -SourceOverride @{$path=$moduleSource;$appendPath=$lockSource;$loggerPath=$loggerCases[$name]}
    $calls=@($scan.rows | Where-Object { $_.path -ceq $loggerPath -and $_.family -ceq 'find-dispatchledgerrecordedlanding' })
    Check ($calls.Count -eq 1) "borrowed call inventoried: $name"
    if($name -ceq 'canonical'){
      Check ($calls[0].owner -and $calls[0].handled -and $calls[0].authority -ceq 'canonical-or-explicit-append-target') 'locked borrow has handle, not canonical path-only, authority'
    }else{
      Check ($loggerCases[$name] -cne $logger -and -not $calls[0].owner -and -not $calls[0].handled) "unsafe borrowed call remains unresolved: $name"
    }
  }
  $unexported=$moduleSource.Replace(',Find-DispatchLedgerRecordedLanding','')
  $changedLock=$lockSource.Replace('& $Body','$null = $Body')
  Check ($unexported -cne $moduleSource -and $changedLock -cne $lockSource) 'dependency mutants are anchored'
  foreach($overrides in @(@{$path=$unexported;$appendPath=$lockSource},@{$path=$moduleSource;$appendPath=$changedLock})) {
    $scan=Get-LedgerReaderCensus -Root $root -SourceOverride $overrides
    $calls=@($scan.violations | Where-Object { $_.path -ceq $loggerPath -and $_.family -ceq 'find-dispatchledgerrecordedlanding' })
    Check ($calls.Count -eq 1 -and -not $calls[0].owner -and -not $calls[0].handled) 'bound call cannot borrow a changed lock body or missing export'
  }
  # Execute only the extracted real factory against a private synthetic ledger.
  $ledger=Join-Path $root 'dispatch-log.jsonl'
  [IO.File]::WriteAllText($ledger,"one`n")
  foreach($name in @('modeInvocation','accessInvocation','shareInvocation','scriptDuplicate','genericOpen')){
    $module=New-Module -ScriptBlock ([scriptblock]::Create('$ErrorActionPreference="Stop";'+$cases[$name][1]))
    $failure='';$result=$null
    try {$result=& $module {param($p) Open-DispatchLedgerReadStream -Path $p} $ledger}catch{$failure=$_.FullyQualifiedErrorId}
    try {
      if($name -ceq 'scriptDuplicate'){Check ($result -is [string] -and $result -ceq 'SHADOW') 'script-qualified duplicate replaces actual module-scope factory'}
      elseif($name -ceq 'genericOpen'){Check ($failure -match 'MethodCountCouldNotFindBestGeneric' -and $null -eq $result) 'explicit generic Open has no native stream'}
      else{Check ($failure -match 'MethodNotFound' -and $null -eq $result) "invocation lookalike has no native stream: $name"}
    } finally {if($result -is [IDisposable]){$result.Dispose()}}
  }
  Import-Module (Join-Path $PSScriptRoot 'orchestration-log-lock.psm1') -Force
  $streams=& ([scriptblock]::Create($source+"`n"+'@(Open-DispatchLedgerReadStream -Path $args[0];Open-DispatchLedgerReadStream -Path $args[0])')) $ledger
  try {
    Check ($streams.Count -eq 2 -and @($streams|Where-Object {$_.CanRead -and -not $_.CanWrite}).Count -eq 2) 'two actual read-only native owners retained'
    [IO.File]::AppendAllText($ledger,"two`n")
    [IO.File]::AppendAllText($ledger,"three`n")
    Check ([IO.File]::ReadAllText($ledger) -ceq "one`ntwo`nthree`n") 'two appends succeed while actual owner streams held'
    Invoke-WithOrchestrationLogLock -Root $root -Body {
      $appendStream=Open-OrchestrationLogAppendStream -Path $ledger
      try {
        Check ($appendStream.CanWrite -and -not $appendStream.CanRead) 'actual canonical append stream is write-only'
        $next=[Text.Encoding]::UTF8.GetBytes("four`n")
        $appendStream.Write($next,0,$next.Length)
        $appendStream.Flush($true)
      } finally { $appendStream.Dispose() }
    }
    Check ([IO.File]::ReadAllText($ledger) -ceq "one`ntwo`nthree`nfour`n") 'canonical lock and append succeed with both shared readers held'
    Invoke-WithOrchestrationLogLock -Root $root -Body {
      $appendStream=Open-OrchestrationLogAppendStream -Path $ledger -ReadBeforeAppend
      try {
        Check ($appendStream.CanRead -and $appendStream.CanWrite -and $appendStream.ReadByte() -eq 111) 'read-before-append can read the existing prefix on the writer handle'
        $appendStream.Position=$appendStream.Length
        $next=[Text.Encoding]::UTF8.GetBytes("five`n")
        $appendStream.Write($next,0,$next.Length)
        $appendStream.Flush($true)
      } finally { $appendStream.Dispose() }
    }
    Check ([IO.File]::ReadAllText($ledger) -ceq "one`ntwo`nthree`nfour`nfive`n") 'read-before-append preserves the original prefix with both shared readers held'
  } finally {foreach($stream in $streams){$stream.Dispose()}}
  $locked=@($actual.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq 'Open-DispatchLedgerLockedStream'},$true))
  Check ($locked.Count -eq 1) 'one transaction-only native factory'
  $lockedSource=$locked[0].Extent.Text
  $lockedCases=[ordered]@{
    canonical=$lockedSource
    widenedShare=$lockedSource.Replace('[IO.FileShare]::Read)','[IO.FileShare]::ReadWrite)')
    create=$lockedSource.Replace('[IO.FileMode]::Open','[IO.FileMode]::OpenOrCreate')
    rebound=$lockedSource.Replace('::Open($Path,','::Open($Other,')
    duplicate=$lockedSource+"`n"+'function script:Open-DispatchLedgerLockedStream([string]$Path,[switch]$Writable) { return $null }'
  }
  foreach($name in $lockedCases.Keys){
    $c=Get-LedgerReaderCensus -Root $root -SourceOverride @{$path=$lockedCases[$name]}
    $sites=@($c.rows|Where-Object {$_.path -ceq $path -and $_.family -ceq 'IO.File.Open'})
    if($name -ceq 'canonical'){
      Check ($sites.Count -eq 2 -and @($sites|Where-Object {$_.owner -and $_.handled -and $_.authority -ceq 'dispatch'}).Count -eq 2) 'exact transaction opens bound to owner'
    }else{
      Check ($lockedCases[$name] -cne $lockedSource -and $sites.Count -eq 2 -and @($sites|Where-Object {$_.owner -or $_.handled}).Count -eq 0) "transaction factory control refused: $name"
    }
  }
  Invoke-WithOrchestrationLogLock -Root $root -Body {
    $utf8=[Text.UTF8Encoding]::new($false)
    $raw='{"kind":"synthetic"}'
    $rawSize=$utf8.GetByteCount($raw)
    $bytes=$utf8.GetBytes('{"kind":"synthetic-receipt"}'+"`n")
    $other=[byte[]]$bytes.Clone();$other[1]=0x21
    $missing=Join-Path $root 'missing.jsonl'
    $failure=$false
    try {$null=Add-DispatchLedgerLockedReceipt -Path $missing -Bytes $bytes}catch{$failure=$true}
    Check ($failure -and -not [IO.File]::Exists($missing)) 'receipt refuses without creating a ledger'
    foreach($ending in @("`n","`r`n")){
      $prefix='{}'+$ending+$raw+$ending
      [IO.File]::WriteAllText($ledger,$prefix,$utf8)
      $size=$utf8.GetByteCount($prefix)
      Check (Test-DispatchLedgerLockedTail -Path $ledger -Length $size -Raw $raw -ByteLength $rawSize) 'stored physical LF or CRLF tail matches'
      Check (-not (Test-DispatchLedgerLockedTail -Path $ledger -Length ($size+1) -Raw $raw -ByteLength $rawSize)) 'changed extent refuses'
      Check (-not (Add-DispatchLedgerLockedReceipt -Path $ledger -Bytes $bytes -RequireTail -ExpectedLength $size -Raw ($raw.Replace('kind','type')) -ByteLength $rawSize) -and
        [IO.File]::ReadAllText($ledger) -ceq $prefix) 'same-length tail drift refuses before write'
      Check (Add-DispatchLedgerLockedReceipt -Path $ledger -Bytes $bytes -RequireTail -ExpectedLength $size -Raw $raw -ByteLength $rawSize) 'exact receipt write and readback pass'
      Check ((Confirm-DispatchLedgerLockedAppend -Path $ledger -Offset $size -Expected $bytes) -and
        -not (Confirm-DispatchLedgerLockedAppend -Path $ledger -Offset $size -Expected $other)) 'durable readback refuses same-length changed bytes'
      Check (-not (Add-DispatchLedgerLockedReceipt -Path $ledger -Bytes $bytes -RequireTail -ExpectedLength $size -Raw $raw -ByteLength $rawSize) -and
        [IO.File]::ReadAllText($ledger) -ceq ($prefix+$utf8.GetString($bytes))) 'same expected prefix cannot produce a second receipt'
    }
    [IO.File]::WriteAllText($ledger,$raw,$utf8)
    Check (-not (Add-DispatchLedgerLockedReceipt -Path $ledger -Bytes $bytes) -and [IO.File]::ReadAllText($ledger) -ceq $raw) 'unterminated legacy tail cannot be joined'
  }
  "PASS owner factory checks=$checks mutants=$($cases.Count) appendCases=$($appendCases.Count) borrowedCases=$($borrowedCases.Count) lockedCases=$($lockedCases.Count); not global census qualification"
} finally {
  $full=[IO.Path]::GetFullPath($root)
  if((Split-Path -Parent $full).TrimEnd('\','/') -cne ([IO.Path]::GetFullPath([IO.Path]::GetTempPath())).TrimEnd('\','/') -or (Split-Path -Leaf $full) -cnotlike 'ledger-owner-factory-*'){throw 'unsafe fixture cleanup'}
  if(Test-Path -LiteralPath $full){Remove-Item -LiteralPath $full -Recurse -Force}
}
