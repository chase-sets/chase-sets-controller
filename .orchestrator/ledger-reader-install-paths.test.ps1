$ErrorActionPreference='Stop'
$script:checks=0
function Check([bool]$Condition,[string]$Message) {
  $script:checks++
  if(-not $Condition){throw "ASSERTION FAILED: $Message"}
}
$root=Join-Path ([IO.Path]::GetTempPath()) ('ledger-install-paths-'+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($root)
try {
  Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'dispatch-ledger-reader.psm1') -Destination $root
  $import="Import-Module (Join-Path `$PSScriptRoot 'dispatch-ledger-reader.psm1') -Force -DisableNameChecking"
  $expected=[ordered]@{
    'install-controller-skills.ps1'=@('$SourcePath','$DestinationPath','$recordPath','$milestoneSkillPath',
      '$source','$helperPath','$identityDestination','$helperDestination','$helperDestination','$destination','$destination')
    'controller-install-lock.psm1'=@('$ownerPath','$ClaimPath','$Path','$source','$Path')
    'check-controller-skill-freshness.ps1'=@('$Path','$markerPath','$releaseRecord')
  }
  $asts=@{}
  $json='{"synthetic":true,"schemaVersion":1}'
  $positive=Join-Path $root 'metadata.json'
  [IO.File]::WriteAllText($positive,$json)
  $bytes=[Text.Encoding]::UTF8.GetBytes($json)
  $hash=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
  $aliases=@('dispatch-log.jsonl','DISPATCH-LOG.JSONL','./dispatch-log.jsonl',
    'dispatch-log.jsonl.','dispatch-log.jsonl ','dispatch-log.jsonl:synthetic','dispatch-log.jsonl.:synthetic')
  $readCount=0
  foreach($file in $expected.Keys){
    $tokens=$null;$errors=$null
    $ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot $file),[ref]$tokens,[ref]$errors)
    $asts[$file]=$ast
    Check ($errors.Count -eq 0) "parse $file"
    $expectedImport=if($file -ceq 'controller-install-lock.psm1'){$import.Replace(' -Force',' -Global -Force')}else{$import}
    $imports=@($ast.EndBlock.Statements|Where-Object {$_.Extent.Text -ceq $expectedImport})
    Check ($imports.Count -eq 1) "literal unconditional owner import: $file"
    $reads=@($ast.FindAll({param($node)
      ($node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -cin @('Get-Content','Get-FileHash')) -or
      ($node -is [Management.Automation.Language.InvokeMemberExpressionAst] -and
        $node.Expression.Extent.Text -ceq '[IO.File]' -and $node.Member.Value -cin @('ReadAllBytes','Open'))
    },$true))
    Check ($reads.Count -eq $expected[$file].Count) "native path census: $file"
    for($index=0;$index -lt $reads.Count;$index++){
      $read=$reads[$index];$original=$expected[$file][$index];$readCount++
      Check ($read.Extent.Text.Contains("(dispatch-ledger-reader\Get-NonDispatchLedgerPath -Path $original)",[StringComparison]::Ordinal)) "original path guarded: ${file}:$($read.Extent.StartLineNumber)"
      Check ($imports[0].Extent.EndOffset -lt $read.Extent.StartOffset) "import before read: $file"
      # Only the exact native expression is executed, never the installer.
      $bindings='$SourcePath=$DestinationPath=$recordPath=$milestoneSkillPath=$source=$helperPath=$identityDestination=$helperDestination=$destination=$ownerPath=$ClaimPath=$Path=$markerPath=$releaseRecord=$ProbePath'
      $probe=Join-Path $root 'probe.ps1'
      [IO.File]::WriteAllText($probe,('param([string]$ProbePath)'+"`n"+$import+"`n"+$bindings+"`n"+$read.Extent.Text))
      $isStream=$read -is [Management.Automation.Language.InvokeMemberExpressionAst] -and $read.Member.Value -ceq 'Open'
      $isNewArchive=$file -ceq 'controller-install-lock.psm1' -and $index -eq 4
      if($isNewArchive){
        $target=Join-Path $root 'new-archive.md'
        $result=& $probe $target
        try {
          Check ($isStream -and $result.CanWrite -and -not $result.CanRead) 'archive creates a new write-only handle'
        } finally {$result.Dispose()}
        $overwrote=$true
        try {$result=& $probe $target;$result.Dispose()}catch{$overwrote=$false}
        Check (-not $overwrote) 'archive cannot overwrite existing bytes'
      } else {$result=& $probe $positive}
      if($isStream -and -not $isNewArchive){
        try {
          Check ($result.CanRead -and -not $result.CanWrite) 'owner/claim read-only access unchanged'
          $buffer=[IO.MemoryStream]::new()
          try {$result.CopyTo($buffer);$actual=$buffer.ToArray()}finally{$buffer.Dispose()}
          Check ([Linq.Enumerable]::SequenceEqual([byte[]]$actual,$bytes)) 'actual owner/claim stream bytes'
          $blocked=$false
          try {$other=[IO.File]::Open($positive,'Open','Write','ReadWrite,Delete');$other.Dispose()}catch{$blocked=$true}
          Check ($blocked -eq ($original -ceq '$ClaimPath')) 'owner readwrite/delete sharing versus claim delete-only sharing unchanged'
        } finally {$result.Dispose()}
      } elseif($isNewArchive) {
        Check ((Get-Item -LiteralPath $target).Length -eq 0) 'standalone archive handle writes no bytes'
      } elseif($read -is [Management.Automation.Language.CommandAst]) {
        if($read.GetCommandName() -ceq 'Get-FileHash') {Check ($result.Hash -ceq $hash) 'actual SHA256 expression'}
        else {Check ($result -ceq $json) 'actual text expression'}
      } else {Check ([Linq.Enumerable]::SequenceEqual([byte[]]$result,$bytes)) 'actual byte expression'}
      foreach($alias in $aliases){
        $path=Join-Path $root $alias
        [IO.File]::WriteAllText($path,$json)
        $held=[IO.File]::Open($path,'Open','ReadWrite','None')
        try {
          $failure=''
          try {& $probe $path|Out-Null}catch{$failure=$_.Exception.Message}
          Check ($failure -like '*DISPATCH_LEDGER_OWNER_REQUIRED*') "pre-I/O refusal: $file index=$index alias=$alias failure=$failure"
        } finally {$held.Dispose()}
        Check ([IO.File]::ReadAllText($path) -ceq $json) 'dispatch alias untouched'
      }
    }
  }
  Check ($readCount -eq 19) 'nineteen native path expressions covered'
  $lockText=$asts['controller-install-lock.psm1'].Extent.Text
  Check ($lockText.Contains('([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)')) 'snapshot sharing flags retained'
  Check ($lockText.Contains('$openAttempt -ge 8 -or $openDeadline.ElapsedMilliseconds -ge 1000')) 'snapshot retry/deadline bound retained'
  Check ($lockText.Contains('[IO.StreamReader]::new((dispatch-ledger-reader\Get-NonDispatchLedgerStream -Stream $stream), [Text.UTF8Encoding]::new($false, $true), $false, 1024, $true)')) 'claim decoder strictness and handle ownership retained with per-use stream guard'

  # Extract complete production function definitions without running any
  # installer top-level work, admission, shared locks, or release operations.
  $functionsPath=Join-Path $root 'functions.ps1'
  $definitions=[Collections.Generic.List[string]]::new()
  foreach($pair in @(@('install-controller-skills.ps1','Merge-GeneratedBlocks'),
      @('install-controller-skills.ps1','Get-PreviousReleaseInventory'),
      @('check-controller-skill-freshness.ps1','Get-NormalizedSkillHash'))){
    $name=$pair[1]
    $definition=$asts[$pair[0]].Find({param($node)
      $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $name
    },$true)
    Check ($null -ne $definition) "real function exists: $name"
    $definitions.Add($definition.Extent.Text)
  }
  [IO.File]::WriteAllText($functionsPath,($definitions -join "`n"))
  . $functionsPath
  $module=Import-Module (Join-Path $PSScriptRoot 'controller-install-lock.psm1') -Force -DisableNameChecking -PassThru
  Import-Module (Join-Path $PSScriptRoot 'dispatch-ledger-reader.psm1') -Force -DisableNameChecking
  Check ((Get-NormalizedSkillHash $positive $false) -ceq $hash) 'complete freshness hash body'
  $candidate=Join-Path $root 'candidate.json';$live=Join-Path $root 'live.json'
  [IO.File]::WriteAllText($candidate,'{"configs":[{"id":"synthetic","model":"synthetic","effort":"low"}]}')
  [IO.File]::WriteAllText($live,'{"configs":[{"id":"synthetic","model":"synthetic","effort":"low","adjudicated":{"score":7}}]}')
  $merged=Merge-GeneratedBlocks $candidate $live|ConvertFrom-Json
  Check ($merged.configs[0].adjudicated.score -eq 7) 'complete merge body preserves generated authority'
  $lockPath=Join-Path $root 'owner-lock';[void][IO.Directory]::CreateDirectory($lockPath)
  $ownerPath=Join-Path $lockPath 'owner.json';[IO.File]::WriteAllText($ownerPath,$json)
  $snapshot=& $module {param($p) Get-ControllerInstallOwnerSnapshot $p} $lockPath
  Check ($snapshot.Raw -ceq $json -and $snapshot.Record.synthetic) 'complete owner snapshot body'
  $claimPath=Join-Path $lockPath 'owner.reclaim.synthetic.json'
  $lockAst=$asts['controller-install-lock.psm1']
  $moves=@($lockAst.FindAll({param($node)
    $node -is [Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Expression.Extent.Text -ceq '[IO.File]' -and $node.Member.Value -ceq 'Move'
  },$true))
  $restoreArgs=@('$ClaimPath','$ownerPath')
  $claimArgs=@("(Join-Path `$lockPath 'owner.json')",'$claimPath')
  $guard={param($argument) "(dispatch-ledger-reader\Get-NonDispatchLedgerPath -Path $argument)"}
  Check ($moves.Count -eq 2) 'exact installer move census'
  for($index=0;$index -lt 2;$index++){
    $argsForMove=if($index -eq 0){$restoreArgs}else{$claimArgs}
    $native=$moves[$index]
    $moveGuards=@($argsForMove | ForEach-Object {& $guard $_})
    Check ($native.Arguments.Count -eq 2 -and $native.Arguments[0].Extent.Text -ceq $moveGuards[0] -and
      $native.Arguments[1].Extent.Text -ceq $moveGuards[1]) "installer move binds both path operands without adding overwrite: $index"
  }
  $restore=[scriptblock]::Create('param([string]$ClaimPath,[string]$ownerPath)'+[Environment]::NewLine+$moves[0].Extent.Text)
  $claim=[scriptblock]::Create('param([string]$lockPath,[string]$claimPath)'+[Environment]::NewLine+$moves[1].Extent.Text)
  & $claim $lockPath $claimPath
  Check (-not [IO.File]::Exists($ownerPath) -and [IO.File]::ReadAllText($claimPath) -ceq $json) 'real native claim carries exact synthetic owner bytes'
  $badRelease=& $module {param($l,$c) Remove-ClaimedOwnerLock $l $c 'wrong expected bytes'} $lockPath $claimPath
  Check (-not $badRelease -and -not [IO.File]::Exists($claimPath) -and [IO.File]::ReadAllText($ownerPath) -ceq $json) 'refused removal restores the original owner via real rollback move'
  [IO.File]::WriteAllText($claimPath,'existing')
  $blocked=$false
  try {& $claim $lockPath $claimPath}catch{$blocked=$true}
  Check ($blocked -and [IO.File]::ReadAllText($ownerPath) -ceq $json -and [IO.File]::ReadAllText($claimPath) -ceq 'existing') 'native claim still cannot overwrite an existing claim'
  $blocked=$false
  try {& $restore $claimPath $ownerPath}catch{$blocked=$true}
  Check ($blocked -and [IO.File]::ReadAllText($claimPath) -ceq 'existing' -and [IO.File]::ReadAllText($ownerPath) -ceq $json) 'native rollback still cannot overwrite an existing owner'
  [IO.File]::Delete($claimPath)
  foreach($alias in $aliases){
    $target=Join-Path $root $alias
    foreach($route in @(@($claim,$lockPath,$target),@($restore,$target,$claimPath),@($restore,$ownerPath,$target))){
      $failure=''
      try {& $route[0] $route[1] $route[2]}catch{$failure=$_.Exception.Message}
      Check ($failure -like '*DISPATCH_LEDGER_OWNER_REQUIRED*' -and [IO.File]::ReadAllText($ownerPath) -ceq $json -and
        [IO.File]::ReadAllText($target) -ceq $json -and -not [IO.File]::Exists($claimPath)) "installer claim/rollback refuses alias before move: $alias"
    }
  }
  & $claim $lockPath $claimPath
  $removed=& $module {param($l,$c,$raw) Remove-ClaimedOwnerLock $l $c $raw} $lockPath $claimPath $json
  Check ($removed -and -not [IO.Directory]::Exists($lockPath)) 'complete claimed-owner body reads and removes only synthetic lock'

  $inventoryRoot=Join-Path $root 'move-inventory'
  [void][IO.Directory]::CreateDirectory((Join-Path $inventoryRoot '.orchestrator'))
  $tracked='.orchestrator/controller-install-lock.psm1'
  Copy-Item -LiteralPath (Join-Path $root 'dispatch-ledger-reader.psm1') -Destination (Join-Path $inventoryRoot '.orchestrator')
  $realImport=$import.Replace(' -Force',' -Global -Force')
  $fixtures=@($moves[0].Extent.Text,$moves[1].Extent.Text,
    $moves[0].Extent.Text.Replace((& $guard '$ClaimPath'),'$ClaimPath'),
    $moves[1].Extent.Text.Replace((& $guard '$claimPath'),'$claimPath'))
  [IO.File]::WriteAllText((Join-Path $inventoryRoot $tracked),(@($realImport)+$fixtures -join [Environment]::NewLine))
  & git -C $inventoryRoot init -q
  if($LASTEXITCODE){throw 'installer move fixture init failed'}
  & git -C $inventoryRoot add -- .orchestrator
  if($LASTEXITCODE){throw 'installer move fixture track failed'}
  & git -C $inventoryRoot -c user.name=Synthetic -c user.email=synthetic@example.invalid commit -qm 'Track installer move operands'
  if($LASTEXITCODE){throw 'installer move fixture commit failed'}
  Import-Module (Join-Path $PSScriptRoot 'ledger-reader-census.psm1') -Force
  $moveCensus=Get-LedgerReaderCensus -Root $inventoryRoot
  $moveRows=@($moveCensus.rows | Where-Object {$_.path -ceq $tracked -and $_.family -ceq 'IO.File.Move' -and $_.role -ceq 'writer'})
  Check ($moveRows.Count -eq 4 -and @($moveRows | Where-Object {$_.handled -and -not $_.owner -and $_.authority -ceq 'non-ledger'}).Count -eq 2 -and
    $moveRows[0].handled -and $moveRows[1].handled -and -not $moveRows[2].handled -and -not $moveRows[3].handled) 'two native no-overwrite moves qualify only with both guards'

  foreach($alias in $aliases){
    $failure=''
    try {Get-NormalizedSkillHash (Join-Path $root $alias) $false|Out-Null}catch{$failure=$_.Exception.Message}
    Check ($failure -like '*DISPATCH_LEDGER_OWNER_REQUIRED*') 'complete freshness hash body refuses alias'
    $failure=''
    try {Merge-GeneratedBlocks (Join-Path $root $alias) $live|Out-Null}catch{$failure=$_.Exception.Message}
    Check ($failure -like '*DISPATCH_LEDGER_OWNER_REQUIRED*') 'complete merge body refuses alias'
  }

  # Previous-release inventory is imported in a scratch directory; its new
  # literal owner dependency must travel with it, with no actual install.
  $destinationRoot=Join-Path $root 'skills'
  [void][IO.Directory]::CreateDirectory((Join-Path $destinationRoot 'native-db'))
  [IO.File]::WriteAllText((Join-Path $destinationRoot 'native-db/release.json'),('{"commit":"'+('a'*40)+'"}'))
  $script:previousReleaseInventory=$null
  $previousModuleLines=[IO.File]::ReadAllLines((Join-Path $PSScriptRoot 'controller-install-lock.psm1'))
  function Invoke-ContainerGit {param($Arguments,[switch]$AllowFailure)
    Check ($Arguments[0] -ceq 'show' -and $Arguments[1] -ceq (('a'*40)+':.orchestrator/controller-install-lock.psm1')) 'previous inventory retains commit authority'
    [pscustomobject]@{ExitCode=0;Lines=$previousModuleLines}
  }
  $inventory=@(Get-PreviousReleaseInventory)
  Check ($inventory.Count -eq @(Get-ControllerSkillInstallInventory).Count) 'complete previous-release inventory body imports owner dependency'
  Check ((Get-NormalizedSkillHash $positive $false) -ceq $hash) 'owner import remains callable after scratch module removal'
  Write-Output "PASS ledger-reader-install-paths checks=$script:checks reads=$readCount guardedMoves=2"
} finally {
  $resolved=[IO.Path]::GetFullPath($root)
  if((Split-Path -Parent $resolved).TrimEnd('\','/') -cne ([IO.Path]::GetFullPath([IO.Path]::GetTempPath())).TrimEnd('\','/') -or
    (Split-Path -Leaf $resolved) -notlike 'ledger-install-paths-*'){throw 'unsafe install fixture cleanup'}
  Remove-Item -LiteralPath $resolved -Recurse -Force
}
