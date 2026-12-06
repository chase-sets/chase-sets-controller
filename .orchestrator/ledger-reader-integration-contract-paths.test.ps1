$ErrorActionPreference='Stop'
$script:checks=0
function Check([bool]$Condition,[string]$Message) {
  $script:checks++
  if(-not $Condition){throw "ASSERTION FAILED: $Message"}
}
$root=Join-Path ([IO.Path]::GetTempPath()) ('ledger-integration-contract-paths-'+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($root)
$module=$null
try {
  $entry=Join-Path $PSScriptRoot 'integration-dispatch-contract.ps1'
  $tokens=$null;$errors=$null
  $ast=[Management.Automation.Language.Parser]::ParseFile($entry,[ref]$tokens,[ref]$errors)
  Check ($errors.Count -eq 0) 'integration contract parses'
  $import="Import-Module (Join-Path `$PSScriptRoot 'dispatch-ledger-reader.psm1') -DisableNameChecking"
  $imports=@($ast.EndBlock.Statements|Where-Object {$_.Extent.Text -ceq $import})
  Check ($imports.Count -eq 1) 'literal unconditional sole-owner import'
  $reads=@($ast.FindAll({param($node)
    ($node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Get-Content') -or
    ($node -is [Management.Automation.Language.InvokeMemberExpressionAst] -and
      $node.Expression.Extent.Text -ceq '[IO.File]' -and $node.Member.Value -cin @('Open','ReadAllText','ReadAllBytes'))
  },$true))
  $paths=@('$PoolStatusFixturePath','$AckPath','$specPath','$path','$spec.originalPromptPath',
    '$requestPath','$spec.partialReportPath','$AckPath','$specPath','$spec.partialReportPath','$spec.originalPromptPath')
  Check ($reads.Count -eq 11 -and $reads.Count -eq $paths.Count) 'eleven native non-dispatch paths'
  Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'dispatch-ledger-reader.psm1') -Destination $root
  $payload='{"accounts":[{"provider":"codex","disabled":false}]}'
  $positive=Join-Path $root 'pool-status.json'
  [IO.File]::WriteAllText($positive,$payload,[Text.UTF8Encoding]::new($false))
  $bytes=[IO.File]::ReadAllBytes($positive)
  $aliases=@('dispatch-log.jsonl','DISPATCH-LOG.JSONL','./dispatch-log.jsonl',
    'dispatch-log.jsonl.','dispatch-log.jsonl ','dispatch-log.jsonl:integration','dispatch-log.jsonl.:integration')
  $bindings=@'
$PoolStatusFixturePath=$AckPath=$specPath=$path=$requestPath=$ProbePath
$spec=[pscustomobject]@{originalPromptPath=$ProbePath;partialReportPath=$ProbePath}
'@
  $probe=Join-Path $root 'probe.ps1'
  for($index=0;$index -lt $reads.Count;$index++) {
    $read=$reads[$index]
    $guard="(dispatch-ledger-reader\Get-NonDispatchLedgerPath -Path $($paths[$index]))"
    Check ($read.Extent.Text.Contains($guard,[StringComparison]::Ordinal)) "original path guarded index=$index"
    Check ($imports[0].Extent.EndOffset -lt $read.Extent.StartOffset) "import precedes read index=$index"
    if($read -is [Management.Automation.Language.CommandAst]) {
      Check ($read.Extent.Text -ceq "Get-Content -LiteralPath $guard -Raw") 'fixture retains literal/raw semantics'
    } else {
      $expected=if($read.Member.Value -ceq 'Open') {
        "[IO.File]::Open($guard,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)"
      } else {"[IO.File]::$($read.Member.Value)($guard)"}
      Check ($read.Extent.Text -ceq $expected) "native overload unchanged index=$index"
    }
    # Execute production AST text, not a substitute reader or a copied guard.
    [IO.File]::WriteAllText($probe,('param([string]$ProbePath)'+"`n"+$import+"`n"+$bindings+"`n"+$read.Extent.Text))
    $result=& $probe $positive
    if($read -is [Management.Automation.Language.InvokeMemberExpressionAst] -and $read.Member.Value -ceq 'Open') {
      try {
        Check ($result.CanRead -and -not $result.CanWrite) 'retained lock remains read-only'
        $buffer=[IO.MemoryStream]::new()
        try {$result.CopyTo($buffer);$actual=$buffer.ToArray()}finally{$buffer.Dispose()}
        Check ([Linq.Enumerable]::SequenceEqual([byte[]]$actual,$bytes)) 'retained lock exact bytes'
        $blocked=$false
        try {$writer=[IO.File]::Open($positive,'Open','Write','ReadWrite');$writer.Dispose()}catch{$blocked=$true}
        Check $blocked 'retained lock still denies writes'
      } finally {$result.Dispose()}
    } elseif($read -is [Management.Automation.Language.InvokeMemberExpressionAst] -and $read.Member.Value -ceq 'ReadAllBytes') {
      Check ([Linq.Enumerable]::SequenceEqual([byte[]]$result,$bytes)) "exact native bytes index=$index"
    } else {Check ($result -ceq $payload) "exact native text index=$index"}
    foreach($alias in $aliases) {
      $target=Join-Path $root $alias
      [IO.File]::WriteAllText($target,$payload)
      $held=[IO.File]::Open($target,'Open','ReadWrite','None')
      try {
        $failure=''
        try {& $probe $target|Out-Null}catch{$failure=$_.Exception.Message}
        Check ($failure -like '*DISPATCH_LEDGER_OWNER_REQUIRED*') "pre-I/O owner refusal index=$index alias=$alias failure=$failure"
      } finally {$held.Dispose()}
      Check ([IO.File]::ReadAllText($target) -ceq $payload) 'valid alias bytes untouched'
    }
  }
  $history=@($ast.FindAll({param($node)
    $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Read-ExactHeadReviewHistory'
  },$true))
  Check ($history.Count -eq 2) 'both real dispatch-history owner APIs retained'
  foreach($call in $history) {Check ($call.Extent.Text -ceq 'Read-ExactHeadReviewHistory -Path $HistoryPath') 'history path not relabeled as non-dispatch'}

  # Load complete production bodies without routing-data top-level initialization.
  $definitions=[Collections.Generic.List[string]]::new()
  foreach($name in @('Read-PoolStatus','Get-RetainedIntegrationStart')) {
    $definition=$ast.Find({param($node)
      $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $name
    },$true)
    Check ($null -ne $definition) "complete production function: $name"
    $definitions.Add($definition.Extent.Text)
  }
  $functions=Join-Path $root 'functions.ps1'
  [IO.File]::WriteAllText($functions,($import+"`n"+($definitions -join "`n")))
  . $functions
  $module=Import-Module (Join-Path $PSScriptRoot 'landed-integration-evidence.psm1') -Force -DisableNameChecking -PassThru
  Check ((Read-PoolStatus $positive).accounts[0].provider -ceq 'codex') 'full pool-status body parses native payload'
  $ackPath=Join-Path $root 'ack.json'
  [IO.File]::WriteAllText($ackPath,'{}')
  $pr=[pscustomobject]@{number=1;headRefOid=('a'*40)}
  $result=Get-RetainedIntegrationStart $ackPath ('b'*64) $pr $root $root (Join-Path $root 'dispatch-log.jsonl')
  Check ($result.reason -ceq 'ack identity' -and $result.action -ceq 'RETAINED_START_PENDING') 'full retained body reads real JSON and preserves malformed-ack refusal'
  $exclusive=[IO.File]::Open($ackPath,'Open','ReadWrite','None');$exclusive.Dispose()
  Check $true 'full retained body releases acquired lock on validation failure'
  foreach($alias in $aliases) {
    $target=Join-Path $root $alias
    [IO.File]::WriteAllText($target,$payload)
    $held=[IO.File]::Open($target,'Open','ReadWrite','None')
    try {
      Check ($null -eq (Read-PoolStatus $target)) 'full pool-status body preserves unknown fallback on owner refusal'
      $result=Get-RetainedIntegrationStart $target ('b'*64) $pr $root $root $target
      Check ($result.reason -like '*DISPATCH_LEDGER_OWNER_REQUIRED*' -and $result.action -ceq 'RETAINED_START_PENDING') 'full retained body reports owner refusal before native open'
    } finally {$held.Dispose()}
  }
  # Resume reducers dot-source the complete contract inside the evidence module.
  # A forced owner reload here invalidates its module-qualified self-call.
  # Use a fresh native process: earlier extracted reads can prime command caches.
  $nestedProbe=Join-Path $root 'nested-owner.ps1'
  [IO.File]::WriteAllText($nestedProbe,@'
param([string]$OwnerRoot,[string]$FixtureRoot)
$ErrorActionPreference='Stop'
$module=Import-Module (Join-Path $OwnerRoot 'landed-integration-evidence.psm1') -Force -DisableNameChecking -PassThru
$entry=Join-Path $OwnerRoot 'integration-dispatch-contract.ps1'
$positive=Join-Path $FixtureRoot 'pool-status.json'
$aliases=@('dispatch-log.jsonl','DISPATCH-LOG.JSONL','./dispatch-log.jsonl',
  'dispatch-log.jsonl.','dispatch-log.jsonl ','dispatch-log.jsonl:integration','dispatch-log.jsonl.:integration')
foreach($iteration in 1..2) {
  $nested=& $module {param($Entry,$Path) . $Entry; Read-RebaseJson $Path} $entry $positive
  if($nested.accounts[0].provider -cne 'codex'){throw 'nested native payload changed'}
  foreach($alias in $aliases) {
    $target=Join-Path $FixtureRoot $alias
    $held=[IO.File]::Open($target,'Open','ReadWrite','None')
    try {
      $failure=''
      try {& $module {param($Entry,$Path) . $Entry; Read-RebaseJson $Path} $entry $target|Out-Null}catch{$failure=$_.Exception.Message}
      if($failure -notlike '*DISPATCH_LEDGER_OWNER_REQUIRED*'){throw "nested owner refusal absent: $failure"}
    } finally {$held.Dispose()}
  }
}
'PASS native nested owner imports=16 aliases=7'
'@)
  $nestedOutput=@(& (Join-Path $PSHOME 'pwsh.exe') -NoProfile -NonInteractive -File $nestedProbe $PSScriptRoot $root 2>&1)
  Check ($LASTEXITCODE -eq 0 -and 'PASS native nested owner imports=16 aliases=7' -cin $nestedOutput) "fresh native nested imports: $($nestedOutput -join ' ')"

  # Exercise the actual native receipt operands independently of live dispatch.
  $writerPaths=[ordered]@{
    'landed-integration-consume.ps1'=@('$acceptPath','$ackPath')
    'landed-integration-dispatch.ps1'=@('$owed')
    'landed-integration-evidence.psm1'=@('$Path')
  }
  $inventoryRoot=Join-Path $root 'receipt-census'
  [void][IO.Directory]::CreateDirectory((Join-Path $inventoryRoot '.orchestrator'))
  Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'dispatch-ledger-reader.psm1') -Destination (Join-Path $inventoryRoot '.orchestrator')
  $unguarded=@{}
  $writerCount=0
  foreach($entry in $writerPaths.Keys) {
    $source=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot $entry),[ref]$tokens,[ref]$errors)
    Check ($errors.Count -eq 0) "receipt source parses: $entry"
    $writers=@($source.FindAll({param($node)
      $node -is [Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Expression.Extent.Text -ceq '[IO.File]' -and
      $node.Member.Value -ceq 'Open' -and $node.Arguments.Count -eq 4 -and $node.Arguments[1].Extent.Text -ceq '[IO.FileMode]::CreateNew'
    },$true))
    $ownerImport=@($source.EndBlock.Statements|Where-Object { $_.Extent.Text.StartsWith($import.Replace(' -DisableNameChecking',''),[StringComparison]::Ordinal) })
    Check ($writers.Count -eq $writerPaths[$entry].Count -and $ownerImport.Count -eq 1) "complete receipt opens and actual owner import: $entry"
    $positiveText=$ownerImport[0].Extent.Text+"`n"
    $negativeText=$positiveText
    for($index=0;$index -lt $writers.Count;$index++){
      $argument=$writerPaths[$entry][$index]
      $writer=$writers[$index]
      $guard="(dispatch-ledger-reader\Get-NonDispatchLedgerPath -Path $argument)"
      Check ($writer.Extent.Text -ceq "[IO.File]::Open($guard,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::Read)") "exact guarded native receipt operand: $entry/$argument"
      Check ($ownerImport[0].Extent.EndOffset -lt $writer.Extent.StartOffset) "owner import precedes receipt open: $entry/$argument"
      $positiveText+=$writer.Extent.Text+"`n"
      $negativeText+=$writer.Extent.Text.Replace($guard,$argument)+"`n"
      $writerCount++
      $receiptProbe=[scriptblock]::Create(('param([string]$ProbePath)'+"`n"+$argument+'=$ProbePath'+"`n"+$writer.Extent.Text))
      $fresh=Join-Path $root "fresh-receipt-$writerCount.json"
      $stream=& $receiptProbe $fresh
      try {
        Check ($stream.CanWrite -and -not $stream.CanRead) 'receipt uses a write-only native stream'
        $stream.Write($bytes,0,$bytes.Length)
        $stream.Flush($true)
      } finally { $stream.Dispose() }
      Check ([IO.File]::ReadAllText($fresh) -ceq $payload) 'new receipt bytes are durable and exact'
      $collision=$null
      try { $duplicate=& $receiptProbe $fresh; $duplicate.Dispose() } catch { $collision=$_.Exception }
      Check ($null -ne $collision -and [IO.File]::ReadAllText($fresh) -ceq $payload) 'existing receipt is not replaced'
      foreach($alias in $aliases) {
        $target=Join-Path $root $alias
        $failure=''
        try { $unexpected=& $receiptProbe $target; $unexpected.Dispose() } catch { $failure=$_.Exception.Message }
        Check ($failure -like '*DISPATCH_LEDGER_OWNER_REQUIRED*' -and [IO.File]::ReadAllText($target) -ceq $payload) "ledger alias refused before CreateNew: $entry/$alias"
      }
      $absentAlias=Join-Path $inventoryRoot 'dispatch-log.jsonl'
      $failure=''
      try { $unexpected=& $receiptProbe $absentAlias; $unexpected.Dispose() } catch { $failure=$_.Exception.Message }
      Check ($failure -like '*DISPATCH_LEDGER_OWNER_REQUIRED*' -and -not [IO.File]::Exists($absentAlias)) 'no absent dispatch ledger created'
    }
    $tracked=".orchestrator/$entry"
    [IO.File]::WriteAllText((Join-Path $inventoryRoot $tracked),$positiveText)
    $unguarded[$tracked]=$negativeText
  }
  & git -C $inventoryRoot init -q
  if($LASTEXITCODE){throw 'receipt census fixture init failed'}
  & git -C $inventoryRoot add -- .orchestrator
  if($LASTEXITCODE){throw 'receipt census fixture track failed'}
  & git -C $inventoryRoot -c user.name=Synthetic -c user.email=synthetic@example.invalid commit -qm 'Track receipt operands'
  if($LASTEXITCODE){throw 'receipt census fixture commit failed'}
  Import-Module (Join-Path $PSScriptRoot 'ledger-reader-census.psm1') -Force
  $guardedCensus=Get-LedgerReaderCensus -Root $inventoryRoot
  $unguardedCensus=Get-LedgerReaderCensus -Root $inventoryRoot -SourceOverride $unguarded
  $receiptRows={ $_.path -cin $unguarded.Keys -and $_.family -ceq 'IO.File.Open' -and $_.role -ceq 'writer' -and -not $_.owner }
  Check ($writerCount -eq 4 -and @($guardedCensus.rows|Where-Object $receiptRows|Where-Object {$_.handled -and $_.authority -ceq 'non-ledger'}).Count -eq 4) 'four receipt opens are positively bound, not ledger-owner exemptions'
  Check (@($unguardedCensus.violations|Where-Object $receiptRows).Count -eq 4) 'all four unbound native writes remain unresolved'

  $promptSource=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'landed-integration-dispatch.ps1'),[ref]$tokens,[ref]$errors)
  Check ($errors.Count -eq 0) 'landed dispatcher prompt source parses'
  $promptWrite=@($promptSource.FindAll({param($node)
    $node -is [Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Expression.Extent.Text -ceq '[IO.File]' -and
    $node.Member.Value -ceq 'WriteAllText' -and $node.Arguments.Count -eq 3 -and $node.Arguments[1].Extent.Text -ceq '$text'
  },$true))
  $promptGuard='(dispatch-ledger-reader\Get-NonDispatchLedgerPath -Path $prompt)'
  Check ($promptWrite.Count -eq 1 -and $promptWrite[0].Extent.Text -ceq ('[IO.File]::WriteAllText('+$promptGuard+',$text,[Text.UTF8Encoding]::new($false))')) 'actual prompt write uses the sole guarded path and preserves text/encoding'
  $promptImport=@($promptSource.EndBlock.Statements|Where-Object {$_.Extent.Text -ceq $import})
  Check ($promptImport.Count -eq 1 -and $promptImport[0].Extent.EndOffset -lt $promptWrite[0].Extent.StartOffset) 'actual owner import precedes prompt write'
  $promptProbe=[scriptblock]::Create("param([string]`$prompt,[string]`$text)`n"+$promptWrite[0].Extent.Text)
  $promptPath=Join-Path $root 'integration.prompt.txt'
  & $promptProbe $promptPath $payload
  Check ([Linq.Enumerable]::SequenceEqual([IO.File]::ReadAllBytes($promptPath),$bytes)) 'actual prompt write preserves exact UTF8 bytes without BOM'
  foreach($alias in $aliases) {
    $target=Join-Path $root $alias
    $failure=''
    try {& $promptProbe $target 'must-not-write'} catch {$failure=$_.Exception.Message}
    Check ($failure -like '*DISPATCH_LEDGER_OWNER_REQUIRED*' -and [IO.File]::ReadAllText($target) -ceq $payload) "ledger alias refused before prompt overwrite: $alias"
  }
  $absentAlias=Join-Path $inventoryRoot 'dispatch-log.jsonl'
  $failure=''
  try {& $promptProbe $absentAlias 'must-not-create'} catch {$failure=$_.Exception.Message}
  Check ($failure -like '*DISPATCH_LEDGER_OWNER_REQUIRED*' -and -not [IO.File]::Exists($absentAlias)) 'prompt cannot create an absent ledger'

  $tracked='.orchestrator/landed-integration-dispatch.ps1'
  $write=$promptWrite[0].Extent.Text
  $negativeWrite=$write.Replace($promptGuard,'$prompt')
  $inventoryText=$promptImport[0].Extent.Text+"`n"+'$prompt=Join-Path $RuntimeRoot "$dispatchLabel.prompt.txt"'+"`n"+$write+"`n"+$negativeWrite+"`n"+
    $write.Replace($promptGuard,"(dispatch-ledger-reader\Get-NonDispatchLedgerPath -Path `$prompt | ForEach-Object { 'dispatch-log.jsonl' })")+"`n"+
    "[IO.File]::Move($promptGuard,`$prompt)"
  $promptCensus=Get-LedgerReaderCensus -Root $inventoryRoot -SourceOverride @{$tracked=$inventoryText}
  $promptRows=@($promptCensus.rows|Where-Object {$_.path -ceq $tracked -and $_.family -ceq 'IO.File.WriteAllText' -and $_.role -ceq 'writer' -and -not $_.owner})
  Check ($promptRows.Count -eq 3 -and $promptRows[0].handled -and $promptRows[0].authority -ceq 'non-ledger' -and -not $promptRows[1].handled -and -not $promptRows[2].handled) "only foreground, inline guarded prompt write is proved non-ledger: $($promptRows|ConvertTo-Json -Compress)"
  Check (@($promptCensus.violations|Where-Object {$_.path -ceq $tracked -and $_.family -ceq 'IO.File.Move'}).Count -eq 1) 'a guarded source cannot qualify a move with an unknown destination'

  $stopSource=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'landed-integration-evidence.psm1'),[ref]$tokens,[ref]$errors)
  Check ($errors.Count -eq 0) 'integration stop receipt source parses'
  $stopFunction=@($stopSource.FindAll({param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Save-InterruptedIntegrationStop'
  },$true))
  Check ($stopFunction.Count -eq 1) 'one actual stop receipt saver'
  $nativeWrites=@($stopFunction[0].Body.FindAll({param($node)
    $node -is [Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Expression.Extent.Text -ceq '[IO.File]' -and
    $node.Member.Value -cin @('WriteAllText','Move')
  },$true))
  $sourceGuard='(dispatch-ledger-reader\Get-NonDispatchLedgerPath -Path $temporary)'
  $destGuard='(dispatch-ledger-reader\Get-NonDispatchLedgerPath -Path $path)'
  Check ($nativeWrites.Count -eq 2 -and $nativeWrites[0].Arguments[0].Extent.Text -ceq $sourceGuard) 'actual stop receipt writes only its guarded scratch path'
  Check ($nativeWrites[1].Extent.Text -ceq ('[IO.File]::Move('+$sourceGuard+','+$destGuard+',$true)')) 'actual stop receipt move guards source and destination and preserves overwrite'
  $move=$nativeWrites[1].Extent.Text
  $moveProbe=[scriptblock]::Create('param([string]$temporary,[string]$path)'+[Environment]::NewLine+$move)
  $temporary=Join-Path $root 'stop.stage.json'
  $destination=Join-Path $root 'stop.published.json'
  [IO.File]::WriteAllText($temporary,$payload)
  [IO.File]::WriteAllText($destination,'previous')
  & $moveProbe $temporary $destination
  Check (-not [IO.File]::Exists($temporary) -and [IO.File]::ReadAllText($destination) -ceq $payload) 'native move still replaces the existing receipt'
  [IO.File]::WriteAllText($temporary,'source')
  foreach($alias in $aliases) {
    $target=Join-Path $root $alias
    foreach($pair in @(@($target,$destination),@($temporary,$target))) {
      $failure=''
      try { & $moveProbe $pair[0] $pair[1] } catch { $failure=$_.Exception.Message }
      Check ($failure -like '*DISPATCH_LEDGER_OWNER_REQUIRED*' -and [IO.File]::ReadAllText($target) -ceq $payload -and
        [IO.File]::ReadAllText($destination) -ceq $payload -and [IO.File]::ReadAllText($temporary) -ceq 'source') "ledger move refused before either path changes: $alias"
    }
  }
  $failure=''
  try { & $moveProbe $temporary $absentAlias } catch { $failure=$_.Exception.Message }
  Check ($failure -like '*DISPATCH_LEDGER_OWNER_REQUIRED*' -and -not [IO.File]::Exists($absentAlias) -and [IO.File]::ReadAllText($temporary) -ceq 'source') 'move cannot create an absent ledger'
  $tracked='.orchestrator/landed-integration-evidence.psm1'
  $inventoryText=$import+"`n"+'$temporary="$root.stage.json"; $path="$root.published.json"'+"`n"+
    (@($move,$move.Replace($sourceGuard,'$temporary'),$move.Replace($destGuard,'$path'),
      $move.Replace($sourceGuard,"'receipt.tmp'").Replace($destGuard,'$path'),
      $move.Replace('$true','$dynamic'),$move.Replace('::Move','::Copy')) -join "`n")
  $moveCensus=Get-LedgerReaderCensus -Root $inventoryRoot -SourceOverride @{$tracked=$inventoryText}
  $moveRows=@($moveCensus.rows|Where-Object {$_.path -ceq $tracked -and $_.family -ceq 'IO.File.Move' -and $_.role -ceq 'writer'})
  Check ($moveRows.Count -eq 5 -and $moveRows[0].handled -and $moveRows[0].authority -ceq 'non-ledger' -and
    -not $moveRows[0].owner -and @($moveRows|Where-Object handled).Count -eq 1) 'only the exact two-guard move qualifies, including when one original operand is a clean literal'
  Check (@($moveCensus.violations|Where-Object {$_.path -ceq $tracked -and $_.family -ceq 'IO.File.Copy'}).Count -eq 1) 'the move proof is not a copy exemption'
  Write-Output "PASS ledger-reader-integration-contract-paths checks=$script:checks native=11 unguarded=0 nestedImports=16 receiptWrites=$writerCount promptWrites=1 atomicMoves=1"
} finally {
  if($module){Remove-Module $module -Force}
  $full=[IO.Path]::GetFullPath($root)
  if((Split-Path -Parent $full).TrimEnd('\','/') -cne ([IO.Path]::GetFullPath([IO.Path]::GetTempPath())).TrimEnd('\','/') -or
    (Split-Path -Leaf $full) -cnotlike 'ledger-integration-contract-paths-*'){throw 'unsafe integration contract fixture cleanup'}
  Remove-Item -LiteralPath $full -Recurse -Force
}
