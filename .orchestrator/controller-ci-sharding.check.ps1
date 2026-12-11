[CmdletBinding()]
param([string]$EvidenceDirectory)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'controller-ci.ps1') -Mode Library
function Refuses-Sharding([scriptblock]$Body){$refused=$false;try{&$Body|Out-Null}catch{$refused=$true};Assert-Ci $refused 'sharding bypass survived'}
function Copy-Sharding($Value){return ($Value|ConvertTo-Json -Depth 50|ConvertFrom-Json -Depth 50 -DateKind String)}
$inventory=@(0..3|ForEach-Object{[pscustomobject]@{identity="test:synthetic-$_";path='synthetic.ps1';command='synthetic';arguments=@();restriction=$null}})
$manifest=@{schemaVersion='controller-ci-parts/v1';items=@(@{identity=$inventory[0].identity;selector='-Part';parts=@(@{name='left';weight=1},@{name='right';weight=1});ownership=@{parts=@('left','right')}})}
$receipts=[Collections.Generic.List[object]]::new()
foreach($count in @(@(10)+@(16..64))){
  $tasks=New-CiAssignments $inventory '' $manifest -ShardCount $count
  $plan=@{controllerHead=('a'*40);checkoutHead=('b'*40);productSha=('c'*40);planSha256=('d'*64);selected=$inventory;executionItems=$tasks}
  if($count-ne10){$plan.shardCount=$count}
  $parts=@(0..($count-1)|ForEach-Object{$n=$_;@{schemaVersion='controller-ci-shard/v1';shard=$n;controllerHead=$plan.controllerHead;checkoutHead=$plan.checkoutHead
    productSha=$plan.productSha;planSha256=$plan.planSha256;results=@($tasks|Where-Object shard -EQ $n|ForEach-Object{@{identity=$_.identity;result='PASS';exitCode=0;elapsedMs=1}})}})
  Assert-Ci ((Merge-CiResults $plan $parts).Count-eq4) 'bounded/legacy/empty shard replay failed'
  Refuses-Sharding {Merge-CiResults $plan $parts[0..($count-2)]}
  $bad=Copy-Sharding $parts;$bad[-1].shard=0;Refuses-Sharding {Merge-CiResults $plan $bad}
  $bad=Copy-Sharding $parts;$bad[-1].shard=$count;Refuses-Sharding {Merge-CiResults $plan $bad}
  foreach($key in @('planSha256','controllerHead','checkoutHead','productSha')){
    $bad=Copy-Sharding $parts;$bad[0].$key='wrong';Refuses-Sharding {Merge-CiResults $plan $bad}
  }
  $split=$tasks|Where-Object requiredIdentity -CEQ $inventory[0].identity|Select-Object -First 1
  $parts[$split.shard].results[0].result='FAIL';$parts[$split.shard].results[0].exitCode=7
  $result=Merge-CiResults $plan $parts
  Assert-Ci (@($result|Where-Object identity -CEQ $inventory[0].identity)[0].result-ceq'FAIL') 'failed part did not fail required identity'
  $parts[$split.shard].results[0].result='LOCAL_ONLY';$parts[$split.shard].results[0].exitCode=125
  Refuses-Sharding {Merge-CiResults $plan $parts}
  $receipts.Add(@{count=$count;tasks=$tasks.Count;emptyShards=$count-$tasks.Count;outcome='PASS'})
}
foreach($badCount in @(0,10,15,65,16.5,'16',$true)){Refuses-Sharding {Get-CiShardCount @{shardCount=$badCount}}}
foreach($badCount in @(15,65)){
  Refuses-Sharding {Set-CiBalancedShards @() $badCount}
  Refuses-Sharding {New-CiAssignments $inventory '' $manifest -ShardCount $badCount}
  $badPlan=Copy-Sharding $plan;$badPlan.shardCount=$badCount
  Refuses-Sharding {Merge-CiResults $badPlan $parts}
}
foreach($functionName in @('Get-CiShardCount','Set-CiBalancedShards')){
  $rangeDefinition=(Get-Command $functionName).Definition
  foreach($rangeMutant in @(@('-ge 16','-ge 15',15),@('-le 64','-le 65',65))){
    Assert-Ci ($rangeDefinition.Contains($rangeMutant[0])) 'shard range mutant anchor missing'
    & {
      . ([scriptblock]::Create("function $functionName {`n$($rangeDefinition.Replace($rangeMutant[0],$rangeMutant[1]))`n}"))
      $accepted=$true
      try{
        if($functionName-ceq'Get-CiShardCount'){[void](Get-CiShardCount @{shardCount=$rangeMutant[2]})}
        else{[void](Set-CiBalancedShards @() $rangeMutant[2])}
      }catch{$accepted=$false}
      Assert-Ci $accepted "range mutant did not admit $($rangeMutant[2]): $functionName"
    }
  }
}
foreach($kind in @('unknown','duplicate','missing','extra','duplicate-part','selector','owned-duplicate')){
  $bad=Copy-Sharding $manifest
  switch($kind){
    'unknown' {$bad.items[0].identity='test:unknown'}
    'duplicate' {$bad.items+=@($bad.items[0])}
    'missing' {$bad.items[0].parts=@($bad.items[0].parts[0])}
    'extra' {$bad.items[0].parts+=@(@{name='extra';weight=1})}
    'duplicate-part' {$bad.items[0].parts[1].name='left'}
    'selector' {$bad.items[0].selector='-Case'}
    'owned-duplicate' {$bad.items[0].ownership.parts=@('left','left')}
  }
  Refuses-Sharding {New-CiAssignments $inventory '' $bad -ShardCount 16}
}
$inventory[0].restriction=@{classification='LOCAL_ONLY';reason='synthetic'}
Refuses-Sharding {New-CiAssignments $inventory '' $manifest -ShardCount 16}
$inventory[0].restriction=$null
$one=New-CiAssignments $inventory '' -ShardCount 16
$two=New-CiAssignments @($inventory[3..0]) '' -ShardCount 16
Assert-Ci (($one|ConvertTo-Json -Depth 10 -Compress)-ceq($two|ConvertTo-Json -Depth 10 -Compress)) 'LPT tie assignment is not deterministic'
Assert-Ci (@($one|Where-Object timingSource -CNE fallback).Count-eq0-and$one[0].shard-eq0) 'fallback/tie behavior changed'
# A stale hosted part observation keeps its own shape; the equal-weight share
# of the whole suite is used only for a part with no observation at all.
$stalePartRoot=Join-Path ([IO.Path]::GetTempPath()) ('ci-stale-part-'+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($stalePartRoot)
try{
  & git -C $stalePartRoot init -q; & git -C $stalePartRoot config user.name Synthetic; & git -C $stalePartRoot config user.email synthetic@example.invalid
  [IO.File]::WriteAllText((Join-Path $stalePartRoot 'synthetic.test.ps1'),'# synthetic',[Text.UTF8Encoding]::new($false))
  & git -C $stalePartRoot add .; & git -C $stalePartRoot commit -qm synthetic
  Assert-Ci ($LASTEXITCODE-eq0) 'stale-part fixture commit failed'
  $partItem=@([pscustomobject]@{identity='test:synthetic.test.ps1';path='synthetic.test.ps1';command='synthetic';arguments=@();restriction=$null})
  $partManifest=@{schemaVersion='controller-ci-parts/v1';items=@(@{identity='test:synthetic.test.ps1';selector='-Part';parts=@(@{name='left';weight=1},@{name='right';weight=1},@{name='unseen';weight=1})})}
  $digest=Get-CiSourceDigest (Join-Path $stalePartRoot 'synthetic.test.ps1')
  $at='2026-10-24T00:00:00Z';$stamp=[datetimeoffset]'2026-10-25T00:00:00Z'
  $staleRecords=@(@{identity='test:synthetic.test.ps1';elapsedMs=30000},@{identity='test:synthetic.test.ps1#left';elapsedMs=27000},@{identity='test:synthetic.test.ps1#right';elapsedMs=2000}|ForEach-Object{
    [pscustomobject]@{identity=$_.identity;elapsedMs=[long]$_.elapsedMs;recordedAtUtc=$at;sourceSha256=$digest;sourceSetSha256=('e'*64)}})
  $staleTasks=Set-CiBalancedShards (New-CiExecutionItems $partItem $partManifest @{records=$staleRecords} $stalePartRoot $stamp) 16
  $byName=@{};foreach($task in $staleTasks){$byName[$task.identity]=$task}
  Assert-Ci ($byName['test:synthetic.test.ps1#left'].estimatedMs-eq27000-and$byName['test:synthetic.test.ps1#left'].timingSource-ceq'stale-recorded-part'-and
    $byName['test:synthetic.test.ps1#right'].estimatedMs-eq2000-and$byName['test:synthetic.test.ps1#right'].timingSource-ceq'stale-recorded-part'-and
    $byName['test:synthetic.test.ps1#unseen'].estimatedMs-eq10000-and$byName['test:synthetic.test.ps1#unseen'].timingSource-ceq'stale-recorded-split-estimate') 'stale part observation was replaced by an equal-weight split'
  $definition=(Get-Command New-CiExecutionItems).Definition
  $needle="elseif (`$partTiming.source -ceq 'stale-recorded')"
  Assert-Ci ($definition.Contains($needle,[StringComparison]::Ordinal)) 'stale-part mutation target missing'
  & {
    . ([scriptblock]::Create("function New-CiExecutionItems {`n$($definition.Replace($needle,'elseif ($false)').Replace('$PSScriptRoot',"'$PSScriptRoot'"))`n}"))
    $mutantTasks=New-CiExecutionItems $partItem $partManifest @{records=$staleRecords} $stalePartRoot $stamp
    Refuses-Sharding {Assert-Ci (@($mutantTasks|Where-Object identity -CEQ 'test:synthetic.test.ps1#left')[0].estimatedMs-eq27000) 'equal-split mutant accepted'}
  }
}finally{
  $resolved=[IO.Path]::GetFullPath($stalePartRoot)
  Assert-Ci ((Split-Path -Parent $resolved)-ceq[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\','/')) 'unsafe stale-part fixture cleanup'
  Remove-Item -LiteralPath $resolved -Recurse -Force
}
# Estimates only schedule work, including on a foreign candidate checkout.
$foreignCheckout='a'*40;$foreignRunner='b'*40
$overBound=@(@{shard=0;estimatedMs=320251})
$boundTasks=@('recorded','recorded-part','local-only','stale-recorded','stale-recorded-part','fallback','fallback-split-estimate'|ForEach-Object{@{timingSource=$_}})
$candidateBound=Get-CiPlanBound 'candidate' $overBound $boundTasks $foreignCheckout $foreignRunner 300000
Assert-Ci ($candidateBound.role-ceq'candidate'-and$candidateBound.enforced-eq$true-and$candidateBound.measurement-ceq'actual-shard-wall/v1'-and
  $candidateBound.boundMs-eq300000-and$candidateBound.maxEstimatedMs-eq320251-and$candidateBound.nonCurrentEstimateCount-eq4-and
  $candidateBound.checkoutHead-ceq$foreignCheckout-and$candidateBound.runnerHead-ceq$foreignRunner) 'candidate plan did not retain advisory estimates and exact role/bound'
$baselineBound=Get-CiPlanBound 'baseline' $overBound $boundTasks $foreignCheckout $foreignRunner 300000
Assert-Ci ($baselineBound.role-ceq'baseline'-and$baselineBound.enforced-eq$false-and$baselineBound.maxEstimatedMs-eq320251) 'baseline acquired candidate authority'
foreach($badRole in @('','self','Candidate','BASELINE')){Refuses-Sharding {Get-CiPlanBound $badRole $overBound $boundTasks $foreignCheckout $foreignRunner 300000}}
$roleDefinition=(Get-Command Get-CiPlanBound).Definition
foreach($roleMutant in @(
  @('$enforced = $Role -cne ''baseline''','$enforced = $Role -cne ''baseline'' -and $RunnerHead -ceq $CheckoutHead'),
  @('$enforced = $Role -cne ''baseline''','$enforced = $false')
)){
  Assert-Ci ($roleDefinition.Contains($roleMutant[0],[StringComparison]::Ordinal)) 'plan role mutant anchor missing'
  & {
    . ([scriptblock]::Create("function Get-CiPlanBound {`n$($roleDefinition.Replace($roleMutant[0],$roleMutant[1]))`n}"))
    $mutantBound=Get-CiPlanBound 'candidate' $overBound $boundTasks $foreignCheckout $foreignRunner 300000
    Assert-Ci (-not $mutantBound.enforced) "plan role mutant did not strip candidate authority: $($roleMutant[1])"
  }
}

# Exercise the real aggregate entrypoint with exact synthetic plan and shard
# receipts, including an empty shard. No Actions runner or suite is launched.
$mergeRoot=Join-Path ([IO.Path]::GetTempPath()) ('ci-shard-wall-'+[guid]::NewGuid().ToString('N'))
$mergePlanPath=Join-Path $mergeRoot 'plan.json'
$mergeEntry=Join-Path $PSScriptRoot 'controller-ci.ps1'
$mergeHost=(Get-Process -Id $PID).Path
try {
  foreach($control in @(
    @{name='at-bound';elapsed=300000;item='PASS';coverage='full';timing='PASS';outcome='PASS';exit=0},
    @{name='over';elapsed=300000.1;item='PASS';coverage='full';timing='FAIL';reason='over-budget';outcome='FAIL';exit=1},
    @{name='missing';item='PASS';coverage='full';timing='FAIL';reason='missing-or-invalid';outcome='FAIL';exit=1},
    @{name='null';elapsed=$null;item='PASS';coverage='full';timing='FAIL';reason='missing-or-invalid';outcome='FAIL';exit=1},
    @{name='string';elapsed='1';item='PASS';coverage='full';timing='FAIL';reason='missing-or-invalid';outcome='FAIL';exit=1},
    @{name='functional-in-bound';elapsed=100;item='FAIL';coverage='full';timing='PASS';outcome='FAIL';exit=1},
    @{name='functional';elapsed=300001;item='FAIL';coverage='full';timing='FAIL';reason='over-budget';outcome='FAIL';exit=1},
    @{name='incomplete';elapsed=300001;item='PASS';coverage='partial';timing='FAIL';reason='over-budget';outcome='INCOMPLETE_CI';exit=1}
  )) {
    $caseDir=Join-Path $mergeRoot $control.name
    $selected=@(@{identity='test:pinned';shard=0})
    $required=$selected
    if($control.coverage-ceq'partial'){$required+=@(@{identity='test:not-run';shard=0})}
    $mergePlan=@{schemaVersion='controller-ci-plan/v1';controllerHead=('a'*40);checkoutHead=$foreignCheckout;runnerHead=$foreignRunner
      productSha=('c'*40);scope='full';inventory=$required;selected=$selected;startedUtc=[DateTime]::UtcNow.ToString('o')
      planning=@{bound=(Get-CiPlanBound 'candidate' $overBound $boundTasks $foreignCheckout $foreignRunner 999999)}}
    Write-CiJson $mergePlan $mergePlanPath
    $planDigest=(Get-FileHash -LiteralPath $mergePlanPath -Algorithm SHA256).Hash.ToLowerInvariant()
    for($n=0;$n-lt10;$n++){
      $receipt=@{schemaVersion='controller-ci-shard/v1';shard=$n;controllerHead=$mergePlan.controllerHead
        checkoutHead=$mergePlan.checkoutHead;productSha=$mergePlan.productSha;planSha256=$planDigest;elapsedMs=0;results=@()}
      if($n-eq0){
        $receipt.results=@(@{identity='test:pinned';result=$control.item;exitCode=$(if($control.item-ceq'PASS'){0}else{7});elapsedMs=1})
      }
      if($n-eq9){
        if($control.ContainsKey('elapsed')){$receipt.elapsedMs=$control.elapsed}else{$receipt.Remove('elapsedMs')}
      }
      Write-CiJson $receipt (Join-Path $caseDir "$n/shard.json")
    }
    $mergeOutput=@(& $mergeHost -NoProfile -NonInteractive -File $mergeEntry -Mode Merge -PlanPath $mergePlanPath -OutputDirectory $caseDir 2>&1)
    Assert-Ci ($LASTEXITCODE-eq$control.exit) "aggregate exit for $($control.name): $mergeOutput"
    $final=Get-Content -LiteralPath (Join-Path $caseDir 'final.json') -Raw | ConvertFrom-Json -Depth 40 -DateKind String
    Assert-Ci ($final.execution.outcome-ceq$control.outcome-and$final.ci.timing.status-ceq$control.timing-and$final.ci.timing.boundMs-eq300000-and
      $final.ci.timing.measurement-ceq'actual-shard-wall/v1'-and$final.ci.planSha256-ceq$planDigest-and$final.results[0].result-ceq$control.item) "aggregate evidence for $($control.name)"
    if($control.reason){
      Assert-Ci ($final.ci.timing.violations.Count-eq1-and$final.ci.timing.violations[0].shard-eq9-and
        $final.ci.timing.violations[0].reason-ceq$control.reason) "aggregate timing witness for $($control.name)"
    }
    if($control.coverage-ceq'partial'){
      Assert-Ci ($final.execution.notRun.Count-eq1-and$final.execution.notRun[0]-ceq'test:not-run') 'timing failure hid incomplete coverage'
    }
  }
} finally {
  $resolved=[IO.Path]::GetFullPath($mergeRoot)
  Assert-Ci ((Split-Path -Parent $resolved)-ceq[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\','/')) 'unsafe merge fixture cleanup'
  if(Test-Path -LiteralPath $resolved){Remove-Item -LiteralPath $resolved -Recurse -Force}
}
foreach($invalid in @([double]::NaN,[double]::PositiveInfinity,[double]::NegativeInfinity,-1,$true,@(1,2))){
  $timing=Get-CiShardTiming @(@{shard=1;elapsedMs=$invalid})
  Assert-Ci ($timing.status-ceq'FAIL'-and$timing.violations[0].reason-ceq'missing-or-invalid') 'invalid scalar timing accepted'
}
$ciTokens=$null;$ciErrors=$null
$ciAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'controller-ci.ps1'),[ref]$ciTokens,[ref]$ciErrors)
Assert-Ci ($ciErrors.Count-eq0) 'controller-ci parse failed'
function Assert-ShardParameterRange($Ast,$PlannerAst){
  $planner=@($PlannerAst.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name-ceq'Get-CiShardCount'},$true))
  Assert-Ci ($planner.Count-eq1) 'planner shard count function missing'
  $ceilings=@($planner[0].FindAll({param($n) $n -is [Management.Automation.Language.BinaryExpressionAst] -and $n.Operator-eq'Ile' -and $n.Left.Extent.Text-ceq'$Plan.shardCount'},$true))
  Assert-Ci ($ceilings.Count-eq1) 'planner shard count ceiling missing'
  $maxCount=$ceilings[0].Right.SafeGetValue()
  $parameter=@($Ast.ParamBlock.Parameters|Where-Object{$_.Name.VariablePath.UserPath-ceq'Shard'})
  Assert-Ci ($parameter.Count-eq1) 'Shard parameter missing'
  $range=@($parameter[0].Attributes|Where-Object{$_.TypeName.FullName-ceq'ValidateRange'})
  Assert-Ci ($range.Count-eq1-and$range[0].PositionalArguments.Count-eq2) 'Shard ValidateRange missing'
  Assert-Ci ($range[0].PositionalArguments[0].SafeGetValue()-eq0-and$range[0].PositionalArguments[1].SafeGetValue()-eq($maxCount-1)) "Shard ValidateRange must be 0..$($maxCount-1) for planner maximum shard count $maxCount"
}
$plannerAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'controller-ci-planning.ps1'),[ref]$ciTokens,[ref]$ciErrors)
Assert-Ci ($ciErrors.Count-eq0) 'controller-ci-planning parse failed'
Assert-ShardParameterRange $ciAst $plannerAst
$shardRange=@($ciAst.ParamBlock.Parameters|Where-Object{$_.Name.VariablePath.UserPath-ceq'Shard'})[0].Attributes|Where-Object{$_.TypeName.FullName-ceq'ValidateRange'}
$shardMax=[int]$shardRange.PositionalArguments[1].SafeGetValue()
foreach($rangeMutant in @('',"[ValidateRange(1,$shardMax)]","[ValidateRange(0,$($shardMax-1))]","[ValidateRange(0,$($shardMax+1))]")){
  $mutantAst=[Management.Automation.Language.Parser]::ParseInput($ciAst.Extent.Text.Replace($shardRange.Extent.Text,$rangeMutant),[ref]$ciTokens,[ref]$ciErrors)
  Assert-Ci ($ciErrors.Count-eq0) 'Shard range mutant parse failed'
  Refuses-Sharding {Assert-ShardParameterRange $mutantAst $plannerAst}
}
$plannerMutant=$plannerAst.Extent.Text.Replace('-le '+($shardMax+1),'-le '+($shardMax+2))
Assert-Ci ($plannerMutant-cne$plannerAst.Extent.Text) 'planner ceiling mutant anchor missing'
Refuses-Sharding {Assert-ShardParameterRange $ciAst ([Management.Automation.Language.Parser]::ParseInput($plannerMutant,[ref]$ciTokens,[ref]$ciErrors))}
function Assert-PredictionRange([string]$Source,[int]$PlannerMax){
  foreach($setting in @{targetMs=200000;boundMs=300000;maxShards=$PlannerMax}.GetEnumerator()){
    $assignment=[regex]::Escape('$'+$setting.Key+'=')+$setting.Value+'L?(?=[;\r\n])'
    Assert-Ci ([regex]::Matches($Source,$assignment).Count-eq1) "prediction setting drift: $($setting.Key)"
  }
}
$predictionSource=[IO.File]::ReadAllText((Join-Path $PSScriptRoot 'controller-ci-prediction.ps1'))
Assert-PredictionRange $predictionSource ($shardMax+1)
foreach($anchor in @('$maxShards=','$targetMs=','$boundMs=')){
  Refuses-Sharding {Assert-PredictionRange ($predictionSource.Replace($anchor,$anchor+'9')) ($shardMax+1)}
}
Write-Output "PASS Shard ValidateRange 0..$shardMax matches planner maximum shard count $($shardMax+1) minus one; missing/narrow/wide/nonzero range and planner-ceiling drift mutants refused"
$workflowText=[IO.File]::ReadAllText((Join-Path (Split-Path -Parent $PSScriptRoot) '.github/workflows/controller-battery.yml')).Replace("`r`n","`n")
function Assert-PlanBoundWired($Ast,[string]$Workflow){
  $roleParameter=@($Ast.ParamBlock.Parameters|Where-Object{$_.Name.VariablePath.UserPath-ceq'Role'})
  Assert-Ci ($roleParameter.Count-eq1-and$roleParameter[0].Extent.Text-ceq"[ValidateSet('candidate','baseline')][string]`$Role = 'candidate'") 'Plan role parameter/default changed'
  $planBlock=@($Ast.EndBlock.Statements|Where-Object{$_ -is [Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -ceq "`$Mode -ceq 'Plan'"})
  Assert-Ci ($planBlock.Count-eq1) 'Plan mode block missing'
  $calls=@($planBlock[0].FindAll({param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ceq'Get-CiPlanBound'},$true))
  Assert-Ci ($calls.Count-eq1-and$calls[0].Extent.Text-ceq'Get-CiPlanBound $Role $planShards $executionItems $checkoutHead ([string]$env:GITHUB_SHA) 300000') 'Plan mode does not bound the plan by its role'
  $guard=$calls[0].Parent;while($guard-and$guard-isnot[Management.Automation.Language.IfStatementAst]-and$guard-ne$planBlock[0]){$guard=$guard.Parent}
  Assert-Ci ($guard-eq$planBlock[0]) 'Plan bound is conditional inside Plan mode'
  Assert-Ci ($planBlock[0].Extent.Text.Contains('planning=@{algorithm=''LPT'';fallbackMs=30000;maxAgeDays=30;shards=$planShards;bound=$bound}')) 'Plan does not record its role/bound'
  Assert-Ci (-not [regex]::IsMatch($planBlock[0].Extent.Text,'GITHUB_SHA\s*-c?(in|eq)|selfPlan')) 'Plan bound keyed to commit identity'
  Assert-Ci ($Workflow.Contains("      role:`n        description: ") -and $Workflow.Contains("        type: choice`n        options: [candidate, baseline]`n        default: candidate`n")) 'workflow role input missing'
  Assert-Ci ($Workflow.Contains('          CI_ROLE: ${{ inputs.role || (github.event_name == ''push'' && ''baseline'') || ''candidate'' }}'+"`n") -and $Workflow.Contains('-Mode Plan ') -and $Workflow.Contains(' -Role $env:CI_ROLE ')) 'workflow does not pass role to Plan mode'
}
# #225: evaluate the workflow's CI_ROLE expression (the GitHub Actions subset it
# uses: string literals, inputs.role, github.event_name, ==, &&, || and
# parentheses, with JavaScript-style truthiness) for each trigger.
function Resolve-CiWorkflowRole([string]$Workflow,[string]$EventName,[string]$InputRole){
  $m=[regex]::Match($Workflow,'(?m)^          CI_ROLE: \$\{\{ (.+) \}\}$')
  Assert-Ci $m.Success 'workflow CI_ROLE expression missing'
  $tokens=@([regex]::Matches($m.Groups[1].Value,"'[^']*'|\|\||&&|==|\(|\)|[A-Za-z_][A-Za-z0-9_.]*|\S")|ForEach-Object Value)
  $state=@{i=0}
  $peek={if($state.i-lt$tokens.Count){$tokens[$state.i]}else{''}}
  $or=$null;$and=$null;$cmp=$null;$atom=$null
  $atom={
    $t=&$peek;$state.i++
    if($t-ceq'('){$v=&$or;Assert-Ci ((&$peek)-ceq')') 'workflow role expression: missing )';$state.i++;return ,$v}
    if($t.StartsWith("'")){return ,$t.Substring(1,$t.Length-2)}
    if($t-ceq'inputs.role'){return ,$InputRole}
    if($t-ceq'github.event_name'){return ,$EventName}
    throw "CONTROLLER_CI: unsupported workflow role token: $t"
  }
  $cmp={$l=&$atom;while((&$peek)-ceq'=='){$state.i++;$r=&$atom;$l=[bool]([string]$l-ieq[string]$r)};,$l}
  $and={$l=&$cmp;while((&$peek)-ceq'&&'){$state.i++;$r=&$cmp;$l=if([string]$l-and$l-ne$false){$r}else{$l}};,$l}
  $or={$l=&$and;while((&$peek)-ceq'||'){$state.i++;$r=&$and;$l=if([string]$l-and$l-ne$false){$l}else{$r}};,$l}
  $value=&$or
  Assert-Ci ($state.i-eq$tokens.Count) 'workflow role expression: trailing tokens'
  [string]$value
}
function Assert-CiWorkflowRoles([string]$Workflow){
  foreach($case in @(@('push','','baseline'),@('workflow_dispatch','','candidate'),@('workflow_dispatch','candidate','candidate'),@('workflow_dispatch','baseline','baseline'),@('push','candidate','candidate'))){
    $actual=Resolve-CiWorkflowRole $Workflow $case[0] $case[1]
    Assert-Ci ($actual-ceq$case[2]) "workflow role for $($case[0]) role='$($case[1])' is '$actual', expected $($case[2])"
  }
}
Assert-PlanBoundWired $ciAst $workflowText
Assert-CiWorkflowRoles $workflowText
$ciText=$ciAst.Extent.Text
foreach($wiringMutant in @(
  @('ci','$bound = Get-CiPlanBound $Role $planShards $executionItems $checkoutHead ([string]$env:GITHUB_SHA) 300000','$bound = if ([string]$env:GITHUB_SHA -cin @($checkoutHead,$sourceHead)) { Get-CiPlanBound $Role $planShards $executionItems $checkoutHead ([string]$env:GITHUB_SHA) 300000 } else { @{enforced=$false} }'),
  @('ci','Get-CiPlanBound $Role $planShards','Get-CiPlanBound ''baseline'' $planShards'),
  @('ci',"[string]`$Role = 'candidate'","[string]`$Role = 'baseline'"),
  @('ci',';bound=$bound}','}'),
  @('workflow',' -Role $env:CI_ROLE ',' '),
  @('workflow',"        default: candidate`n","        default: baseline`n"),
  # #225: a push run has no inputs; it must plan as an unenforced baseline.
  @('workflow'," || (github.event_name == 'push' && 'baseline') || 'candidate' }}"," || 'candidate' }}"),
  @('workflow',"(github.event_name == 'push' && 'baseline')","(github.event_name == 'push' && 'candidate')"),
  @('workflow',"(github.event_name == 'push' && 'baseline')","(github.event_name == 'workflow_dispatch' && 'baseline')")
)){
  if($wiringMutant[0]-ceq'ci'){
    Assert-Ci ($ciText.Contains($wiringMutant[1])) "plan wiring mutant anchor missing: $($wiringMutant[1])"
    Refuses-Sharding {Assert-PlanBoundWired ([Management.Automation.Language.Parser]::ParseInput($ciText.Replace($wiringMutant[1],$wiringMutant[2]),[ref]$ciTokens,[ref]$ciErrors)) $workflowText}
  } else {
    Assert-Ci ($workflowText.Contains($wiringMutant[1])) "workflow wiring mutant anchor missing: $($wiringMutant[1])"
    Refuses-Sharding {Assert-PlanBoundWired $ciAst $workflowText.Replace($wiringMutant[1],$wiringMutant[2])}
    if($wiringMutant[1].Contains('event_name')-or$wiringMutant[1].Contains("|| 'candidate' }}")){Refuses-Sharding {Assert-CiWorkflowRoles $workflowText.Replace($wiringMutant[1],$wiringMutant[2])}}
  }
}
Write-Output 'PASS advisory estimates and actual shard wall bound: 300000 ms accepted, fractionally over/missing/invalid refused; functional failure and incomplete coverage retained; baseline stays comparison-only'
. (Join-Path $PSScriptRoot 'suite-parts.ps1')
Refuses-Sharding {Assert-SuiteSelection 'unknown' @('left','right') @{Part='unknown'} @('Case')}
Refuses-Sharding {Assert-SuiteSelection 'left' @('left','right') @{Part='left';Case='all'} @('Case')}
Assert-Ci (@(Get-HeavySuitePartSelector '' @{}).Count-eq0) 'default heavy selection changed'
foreach($entry in (Get-HeavySuitePartMap).GetEnumerator()){
  Assert-Ci ((Get-HeavySuitePartSelector $entry.Key @{Part=$entry.Key})-ceq$entry.Value) 'heavy selector mapping changed'
}
Refuses-Sharding {Get-HeavySuitePartSelector 'legacy' @{Part='legacy';PrecursorOnly=$true}}
if($EvidenceDirectory){Write-CiJson $receipts (Join-Path $EvidenceDirectory 'sharding-controls.json')}
Write-Output 'PASS plan-bound 16..64, 15/65 refused with range mutants red, role/wiring mutants red, legacy-ten, stale part observations over equal-weight split (mutant red), exact/empty receipt replay, deterministic ties/fallback and count/mapping/selector/exclusion bypass controls'
