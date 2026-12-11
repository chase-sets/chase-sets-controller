# Exercise canonical pacing as a caller; use no network or machine-local data.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'routing-data-test-support.ps1')
$reducer = Join-Path $PSScriptRoot 'capacity-pacing.ps1'
$root = [IO.Directory]::CreateTempSubdirectory('capacity-pacing-test-').FullName
$now = [DateTimeOffset]'2026-12-04T20:30:00Z'
$script:cases = 0

function Write-FixtureJson([string]$Path, $Object) {
  [IO.File]::WriteAllText($Path, (ConvertTo-Json -InputObject $Object -Depth 20))
}

function New-WorkAdvice {
  @{
    format='work-advice/v1';advisoryOnly=$true;generatedAt='2026-12-04T20:28:00Z'
    inputs=@{forecastStaleAfter='2026-12-04T20:41:00Z'}
    providers=@{
      codex=@{advice=@{mode='burn';source='guidance';from='2026-12-04T19:00:00Z';until='2026-12-04T21:00:00Z';ceilingUnitsPerHour=47.6};costs=@()}
      claude=@{advice=@{mode='pace';source='natural';pendingUnknown=1;pendingUnestimated=0;spareUnitsPerHour=2;conservativeSpareUnitsPerHour=1}
        costs=@(@{project='chase-sets';kind='product-lane';model='claude-opus';effort='high';unitsPerHour=1;samples=2;fitsInSpare=2;fitsInConservativeSpare=1})}
    }
  }
}

function Test-LiveAdviceOrigin {
  . $reducer -Library
  $saved = $env:AGENT_POOLS_URL
  $script:getRequests = [Collections.Generic.List[object]]::new()
  function Invoke-WebRequest {
    [CmdletBinding()]
    param($Uri,$TimeoutSec,[switch]$NoProxy,$MaximumRedirection)
    $script:getRequests.Add(@{uri=$Uri;timeout=$TimeoutSec;noProxy=[bool]$NoProxy;redirects=$MaximumRedirection})
    [pscustomobject]@{Content=('{"format":"work-advice/v1"}')}
  }
  try {
    foreach ($case in @(
      @{setting=$null; origin='https://ms-a2-1.tail1b83c7.ts.net:8443'},
      @{setting='https://pool.example.invalid:9443/'; origin='https://pool.example.invalid:9443'},
      @{setting='http://pool.example.invalid:9443'},
      @{setting='https://user@pool.example.invalid:9443'},
      @{setting='https://pool.example.invalid:9443/elsewhere'},
      @{setting='https://pool.example.invalid:9443/?query'}
    )) {
      $env:AGENT_POOLS_URL = $case.setting
      $script:getRequests.Clear()
      $result = Read-AgentPoolsWorkAdvice ''
      if ($case.origin) {
        if ($result.reason -or $result.snapshot.format -cne 'work-advice/v1' -or
            $script:getRequests.Count -ne 1 -or $script:getRequests[0].uri -cne "$($case.origin)/api/work" -or
            $script:getRequests[0].timeout -ne 3 -or -not $script:getRequests[0].noProxy -or
            $script:getRequests[0].redirects -ne 0) { throw 'GET must use the resolved, bounded HTTPS work endpoint' }
      } elseif ($result.reason -cne 'WORK_ADVICE_UNREACHABLE' -or $script:getRequests.Count) {
        throw 'invalid Agent Pools origin must fail pacing closed before transport'
      }
    }
  } finally {
    $env:AGENT_POOLS_URL = $saved
  }
}

function Assert-Decision {
  param([string]$Name, [scriptblock]$Change, [string]$Expected, [int]$Codex = 0, [int]$Claude = 0,
    [scriptblock]$RawAdvice)
  $argsForRun = @{
    CandidateProject='chase-sets';CandidateKind='product-lane';CandidateModel='gpt-6.2-sol';CandidateEffort='high'
    StateRoot=$fixture.stateRoot;LkgPath=$fixture.lkgPath;NowUtc=$now.ToString('o')
    AdvicePath=$advicePath;CensusPath=$censusPath
  }
  $advice = New-WorkAdvice
  $census = @{activeLanes=@(@{family='sol'},@{slot='claude.fallback'});health=@{status='ok'}}
  & $Change
  if ($RawAdvice) {
    $serialized = ConvertTo-Json -InputObject $advice -Depth 20 -Compress
    [IO.File]::WriteAllText($advicePath, (& $RawAdvice $serialized))
  } else { Write-FixtureJson $advicePath $advice }
  Write-FixtureJson $censusPath $census
  $raw = & $reducer @argsForRun
  $result = ConvertFrom-Json -InputObject $raw -AsHashtable
  if ($result.format -cne 'capacity-pacing/v1' -or $result.reason -cne $Expected -or
      $result.providers.codex.newLaneAllowance -ne $Codex -or $result.providers.claude.newLaneAllowance -ne $Claude) {
    throw "$Name expected $Expected ${Codex}/${Claude}, got $raw"
  }
  if ($result.censusReason -eq $null -and ($result.providers.codex.liveLanes -ne 1 -or $result.providers.claude.liveLanes -ne 1)) {
    throw "$Name did not preserve verified live ownership counts"
  }
  if ($raw -cne (& $reducer @argsForRun)) { throw "$Name is not a deterministic replay" }
  $script:cases++
  return $raw
}

# Keep the live ownership call's established time bound and default record cap.
function Test-LiveCensusBounds {
  param([string]$Name, [bool]$RemoveDeadline)
  $dir = [IO.Directory]::CreateDirectory((Join-Path $root $Name)).FullName
  foreach ($name in 'routing-data.ps1','agentpools-work-advice.ps1','agentpools-endpoint.ps1') {
    [IO.File]::Copy((Join-Path $PSScriptRoot $name), (Join-Path $dir $name))
  }
  $source = [IO.File]::ReadAllText($reducer)
  if ($RemoveDeadline) {
    $mutated = $source.Replace(' -DeadlineMs (Get-DispatchFleetCensusDeadlineMs)','')
    if ($mutated -ceq $source) { throw 'live census deadline mutant is not anchored' }
    $source = $mutated
  }
  [IO.File]::WriteAllText((Join-Path $dir 'capacity-pacing.ps1'), $source)
  [IO.File]::WriteAllText((Join-Path $dir 'dispatch-ownership.ps1'), @'
function Get-DispatchFleetCensusDeadlineMs { 60000 }
function Get-LiveDispatchOwnership {
  param([string]$RuntimeRoot, [string]$TempRoot, [string]$ContainerRoot, [int]$MaxRecords=64, [int]$DeadlineMs=5000, [switch]$IncludeAttachedProduct)
  if ($DeadlineMs -ne 60000 -or $MaxRecords -ne 64 -or $PSBoundParameters.ContainsKey('MaxRecords') -or $IncludeAttachedProduct) { throw 'wrong bounds or scope' }
  [pscustomobject]@{activeLanes=@([ordered]@{family='sol'});health=[ordered]@{status='ok'}}
}
'@)
  & {
    . (Join-Path $dir 'capacity-pacing.ps1') -Library
    Get-PacingCensus '' $dir $dir @{sol='codex'}
  }
}

function Test-AttachedProductCensus {
  . $reducer -Library
  . (Join-Path $PSScriptRoot 'dispatch-ownership.ps1')
  . (Join-Path $PSScriptRoot 'product-census-test-support.ps1')
  $fixture = New-CensusFixture (Join-Path $root 'attached product')
  $origin = 'https://github.com/chase-sets/chase-sets.git'
  [void](Invoke-CensusFixtureGit $fixture.main @('remote','add','origin',$origin))
  $onlyPlatform = New-CensusFixtureOwner $fixture
  Invoke-DeterministicBudget -Probe {
    $readGit = ${function:Invoke-ProductCensusGit}
    function Invoke-ProductCensusGit([string]$Checkout, [string[]]$Arguments, $Budget) {
      $Budget.watch.Charge(335)
      & $readGit $Checkout $Arguments $Budget
    }
    foreach ($includeAttached in @($false, $true)) {
      $platformOnly = Get-LiveDispatchOwnership $fixture.runtime $fixture.temp $fixture.container `
        -ProductCensus -IncludeAttachedProduct:$includeAttached
      Assert-CensusFixture ($platformOnly.health.status -ceq 'ok' -and $platformOnly.activeLanes.Count -eq 0 -and
        @($platformOnly.health.diagnostics | Where-Object code -CEQ 'worktree-outside-product-repository').Count -eq 1) `
        "platform-only proof fits the shared deadline (include attached=$includeAttached; $(Get-DispatchBlockingDiagnostics $platformOnly))"
    }
  }
  [IO.File]::Delete($onlyPlatform.path)
  $seat = Join-Path $fixture.parent 'attached-seat'
  [void](Invoke-CensusFixtureGit $fixture.main @('worktree','add','-q','-b','synthetic/attached',$seat,'HEAD'))
  $owner = New-CensusFixtureOwner $fixture $seat
  $owner.record | Add-Member -NotePropertyMembers @{
    policyGeneration=1L; registryAuthorityDigest=('a'*64); family='sol'; slot='codex.primary'; usedLastKnownGood=$false
  }
  Write-DispatchOwnershipRecord $owner.path $owner.record
  $before = [IO.File]::ReadAllText($owner.path)

  # Model the retained Git admin roster without spawning hundreds of checkouts.
  # Git itself enumerates these unrelated, locked registrations and the real seat.
  $adminRoot = Invoke-CensusFixtureGit $fixture.main @('rev-parse','--path-format=absolute','--git-path','worktrees')
  $head = Invoke-CensusFixtureGit $seat @('rev-parse','HEAD')
  $retained = [Collections.Generic.List[string]]::new()
  foreach ($i in 1..820) {
    $admin = [IO.Directory]::CreateDirectory((Join-Path $adminRoot ('retained-{0:D4}' -f $i))).FullName
    $retained.Add($admin)
    $target = Join-Path $fixture.parent ('retained-unrelated-worktree-{0:D4}/.git' -f $i)
    [IO.File]::WriteAllText((Join-Path $admin 'gitdir'), $target + "`n")
    [IO.File]::WriteAllText((Join-Path $admin 'HEAD'), $head + "`n")
    [IO.File]::WriteAllText((Join-Path $admin 'commondir'), "../..`n")
    [IO.File]::WriteAllText((Join-Path $admin 'locked'), "synthetic retained worktree`n")
  }
  $nativeRoster = Invoke-CensusFixtureGit $fixture.main @('worktree','list','--porcelain','-z')
  $nul = [string][char]0
  $boundary = $nul + $nul
  $records = $nativeRoster.Split([string[]]@($boundary), [StringSplitOptions]::RemoveEmptyEntries)
  $rosterCount = $records.Count
  Assert-CensusFixture ($rosterCount -ge 822 -and $nativeRoster.Length -gt 131072) "native oversized roster: rows=$rosterCount chars=$($nativeRoster.Length)"
  $direct = Get-LiveDispatchOwnership $fixture.runtime $fixture.temp $fixture.container -IncludeAttachedProduct -DeadlineMs 60000
  Assert-CensusFixture ($direct.health.status -ceq 'ok') "oversized native roster ($rosterCount rows) cannot resolve linked owner ($(Get-DispatchBlockingDiagnostics $direct))"
  $paced = Get-PacingCensus '' $fixture.runtime $fixture.container @{sol='codex'} 'chase-sets'
  Assert-CensusFixture ($null -eq $paced.reason -and $paced.liveLanes.codex -eq 1) "real pacing counts one linked product owner (reason=$($paced.reason), count=$($paced.liveLanes.codex))"
  $unscoped = Get-PacingCensus '' $fixture.runtime $fixture.container @{sol='codex'} 'chase-sets-controller'
  Assert-CensusFixture ($unscoped.reason -ceq 'CENSUS_UNHEALTHY') 'nonproduct pacing stays strict'

  # Execute the stock handoff observation, without running the orchestration
  # entry point or connecting to a provider.
  $tokens = $null; $errors = $null
  $ast = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $PSScriptRoot 'landed-integration-dispatch.ps1'), [ref]$tokens, [ref]$errors)
  $definitions = @($ast.FindAll({param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
    $n.Name -ceq 'Get-HandoffOwnership'}, $false))
  Assert-CensusFixture ($errors.Count -eq 0 -and $definitions.Count -eq 1) 'unique stock handoff observation'
  . ([scriptblock]::Create($definitions[0].Extent.Text))
  $Repository = 'chase-sets/chase-sets'; $RuntimeRoot = $fixture.runtime; $ContainerRoot = $fixture.container
  $observed = Get-HandoffOwnership
  Assert-CensusFixture ($observed.activeLanes.Count -eq 1 -and $observed.activeLanes[0].launchId -ceq $owner.record.launchId) 'stock handoff retains the linked product owner'
  Assert-CensusFixture ([IO.File]::ReadAllText($owner.path) -ceq $before) 'both observations leave owner bytes unchanged'
  Write-Output "CONTROL oversized native worktree roster PASS: rows=$rosterCount chars=$($nativeRoster.Length), pacing and handoff agree."
  $Repository = 'chase-sets/chase-sets-controller'
  try { [void](Get-HandoffOwnership); throw 'expected nonproduct handoff refusal' }
  catch { if ($_.Exception.Message -cnotmatch '^CENSUS_UNKNOWN_ACTIVE_WRITERS diagnostics=worktree-outside-container:') { throw } }
  $Repository = 'chase-sets/chase-sets'

  $withTruncatedRoster = {
    param([scriptblock]$Observe)
    $readRoster = ${function:Read-ProductCensusAttachedRoster}
    function Read-ProductCensusAttachedRoster([IO.TextReader]$Reader, [string]$Worktree, $Budget) {
      $text = $Reader.ReadToEnd()
      $short = [IO.StringReader]::new($text.Substring(0, $text.Length - 1))
      try { & $readRoster $short $Worktree $Budget } finally { $short.Dispose() }
    }
    & $Observe
  }
  & $withTruncatedRoster {
    $incomplete = Get-LiveDispatchOwnership $fixture.runtime $fixture.temp $fixture.container -IncludeAttachedProduct -DeadlineMs 60000
    Assert-CensusFixture ($incomplete.health.status -ceq 'partial' -and $incomplete.activeLanes.Count -eq 0) 'truncated native roster cannot admit an attached owner'
  }
  $opaqueDiagnostic = @{health=@{diagnostics=@([ordered]@{
    code='worktree-outside-container'; lane='fixture'; attachedProofReason='unclassified Git error with private path'
  })}}
  foreach ($reason in @('unclassified Git error with private path', ('git-roster'+[char]0), ('git-'+[char]0x00AD+'roster'), 'GIT-ROSTER')) {
    $opaqueDiagnostic.health.diagnostics[0].attachedProofReason = $reason
    Assert-CensusFixture ([string]::Equals((Get-DispatchBlockingDiagnostics $opaqueDiagnostic),
      'worktree-outside-container:fixture', [StringComparison]::Ordinal)) 'formatter must omit non-exact Git reasons'
  }
  $opaqueDiagnostic.health.diagnostics[0].attachedProofReason = 'git-roster'
  Assert-CensusFixture ([string]::Equals((Get-DispatchBlockingDiagnostics $opaqueDiagnostic),
    'worktree-outside-container:fixture:attached=git-roster', [StringComparison]::Ordinal)) 'formatter keeps the exact Git reason'
  $matching = @($records | Where-Object {
    Test-DispatchSameCanonicalPath ($_.Split([char]0)[0].Substring(9)) $seat
  })
  Assert-CensusFixture ($matching.Count -eq 1) 'native roster contains only one exact linked seat'
  $lockedRow = $matching[0] + $nul + 'locked '
  $splitRow = $lockedRow.PadRight(4095, 'a') + $boundary
  $split = [IO.StringReader]::new($splitRow)
  try {
    $proof = Read-ProductCensusAttachedRoster $split $seat @{watch=[Diagnostics.Stopwatch]::StartNew();deadline=5000}
    Assert-CensusFixture ($proof.head -ceq $head -and $proof.branch -ceq 'synthetic/attached') 'exact match with NUL boundary split across chunks'
  } finally { $split.Dispose() }
  foreach ($case in @(
    @{ name='duplicate exact seat at EOF'; text=($nativeRoster + $matching[0] + $boundary); reason='git-roster' },
    @{ name='malformed row after match'; text=($nativeRoster + 'unexpected' + $boundary); reason='git-roster' },
    @{ name='prunable exact seat'; text=($matching[0] + $nul + 'prunable missing backlink' + $boundary); reason='git-roster' },
    @{ name='oversized single row'; text=($lockedRow.PadRight(65537, 'a') + $boundary); reason='git-output-bound' }
  )) {
    $reader = [IO.StringReader]::new($case.text)
    $refusal = $null
    try { [void](Read-ProductCensusAttachedRoster $reader $seat @{watch=[Diagnostics.Stopwatch]::StartNew();deadline=5000}) }
    catch { $refusal = $_.Exception.Message }
    finally { $reader.Dispose() }
    Assert-CensusFixture ($refusal -ceq $case.reason) "roster refusal: $($case.name); got $refusal"
  }
  # Restore the source fixture's small topology for the independent mixed
  # housekeeper proof. Both real large-roster consumers ran above.
  foreach ($admin in $retained) {
    foreach ($file in @('gitdir','HEAD','commondir','locked')) { [IO.File]::Delete((Join-Path $admin $file)) }
    [IO.Directory]::Delete($admin)
  }
  & $withTruncatedRoster {
    $expectedRefusal = '^CENSUS_UNKNOWN_ACTIVE_WRITERS diagnostics=worktree-outside-container:[^:,]+:attached=git-roster$'
    try { [void](Get-HandoffOwnership); throw 'expected truncated handoff roster refusal' }
    catch { if ($_.Exception.Message -cnotmatch $expectedRefusal) { throw } }
    Assert-CensusFixture ([IO.File]::ReadAllText($owner.path) -ceq $before) 'a typed handoff refusal leaves owner bytes unchanged'
  }
  function Invoke-CensusOverlayFixture([System.Collections.IDictionary]$Overlay, [scriptblock]$Observe) {
    $saved = @{}
    try {
      foreach ($name in $Overlay.psbase.Keys) {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name)
        if ($null -eq $Overlay[$name]) { Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue }
        else { [Environment]::SetEnvironmentVariable($name,$Overlay[$name]) }
      }
      & $Observe
    } finally {
      foreach ($name in $saved.psbase.Keys) {
        if ($null -eq $saved[$name]) { Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue }
        else { [Environment]::SetEnvironmentVariable($name,$saved[$name]) }
      }
    }
  }
  $overlay = [ordered]@{
    GIT_CONFIG_COUNT='4'
    GIT_CONFIG_KEY_0='credential.https://transport.example.invalid/a/b.helper'; GIT_CONFIG_VALUE_0='inert-fixture'
    GIT_CONFIG_KEY_1='credential.https://transport.example.invalid/a/b.useHttpPath'; GIT_CONFIG_VALUE_1='true'
    GIT_CONFIG_KEY_2='http.https://transport.example.invalid/a/b.followRedirects'; GIT_CONFIG_VALUE_2='false'
    GIT_CONFIG_KEY_3='http.https://transport.example.invalid/a/b.proactiveAuth'; GIT_CONFIG_VALUE_3='none'
  }
  $shadowed = [ordered]@{} + $overlay
  $shadowed['Keys'] = 'inert-fixture'
  Invoke-CensusOverlayFixture $shadowed {
    $pacedOverlay = Get-PacingCensus '' $fixture.runtime $fixture.container @{sol='codex'} 'chase-sets'
    Assert-CensusFixture ($null -eq $pacedOverlay.reason -and $pacedOverlay.liveLanes.codex -eq 1) `
      'transport-only Git overlay with a Keys variable preserves the exact attached owner in ordinary pacing'
    $handoffOverlay = Get-HandoffOwnership
    Assert-CensusFixture ($handoffOverlay.activeLanes.Count -eq 1 -and $handoffOverlay.activeLanes[0].launchId -ceq $owner.record.launchId) `
      'transport-only Git overlay with a Keys variable preserves the exact attached owner in stock handoff'
    try { [void](Invoke-ProductCensusGit $fixture.main @('remote') @{watch=[Diagnostics.Stopwatch]::StartNew();deadline=5000}); throw 'expected out-of-scope Git command refusal' }
    catch { if ($_.Exception.Message -cne 'git-environment') { throw } }
  }
  foreach ($change in @(
    @{name='origin rewrite';key='GIT_CONFIG_KEY_3';value='url.https://example.invalid/.insteadOf'},
    @{name='included config';key='GIT_CONFIG_KEY_3';value='include.path'},
    @{name='unknown transport key';key='GIT_CONFIG_KEY_3';value='http.https://example.invalid/a.sslVerify'},
    @{name='unknown indexed member';key='GIT_CONFIG_VALUE_4';value='inert-fixture'},
    @{name='missing indexed value';key='GIT_CONFIG_VALUE_3';value=$null},
    @{name='same-count indexed substitution';key='GIT_CONFIG_VALUE_4';value='inert-fixture';remove='GIT_CONFIG_VALUE_3'},
    @{name='legacy config parameters';key='GIT_CONFIG_PARAMETERS';value='inert-fixture'},
    @{name='repository selector';key='GIT_WORK_TREE';value=$fixture.parent}
  )) {
    $invalid = [ordered]@{} + $shadowed
    if ($change.remove) { $invalid[$change.remove] = $null }
    $invalid[$change.key] = $change.value
    Invoke-CensusOverlayFixture $invalid {
      try { [void](Invoke-ProductCensusGit $fixture.main @('rev-parse','--absolute-git-dir') @{watch=[Diagnostics.Stopwatch]::StartNew();deadline=5000}); throw 'accepted unsafe Git overlay' }
      catch { Assert-CensusFixture ($_.Exception.Message -ceq 'git-environment') "native proof refuses $($change.name) before Git" }
      $refused = Get-PacingCensus '' $fixture.runtime $fixture.container @{sol='codex'} 'chase-sets'
      Assert-CensusFixture ($refused.reason -ceq 'CENSUS_UNHEALTHY') "pacing refuses $($change.name)"
      try { [void](Get-HandoffOwnership); throw 'expected unsafe Git overlay refusal' }
      catch { Assert-CensusFixture ($_.Exception.Message -cmatch '^CENSUS_UNKNOWN_ACTIVE_WRITERS diagnostics=worktree-outside-container:attached-seat(?::attached=git-environment)?$') "handoff refuses $($change.name)" }
    }
  }
  Assert-CensusFixture ([IO.File]::ReadAllText($owner.path) -ceq $before) 'overlay observations leave owner bytes unchanged'
  # Windows folds environment names ordinally. A culture-sensitive match (tr-TR
  # dotless i) must not let a lowercase config-family member escape the count.
  $cultureProbe = @(
    'param($Source)',
    '[Globalization.CultureInfo]::CurrentCulture = [Globalization.CultureInfo]::new(''tr-TR'')',
    '$ast = [Management.Automation.Language.Parser]::ParseFile($Source, [ref]$null, [ref]$null)',
    '$fn = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq ''Test-ProductCensusGitEnvironment'' }, $true)',
    '. ([scriptblock]::Create($fn.Extent.Text))',
    'function New-Env([hashtable]$Extra) {',
    '  $e = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::OrdinalIgnoreCase)',
    '  $e[''GIT_CONFIG_COUNT''] = ''1''; $e[''GIT_CONFIG_KEY_0''] = ''credential.helper''; $e[''GIT_CONFIG_VALUE_0''] = ''inert-fixture''',
    '  foreach ($k in $Extra.Keys) { $e[$k] = $Extra[$k] }',
    '  $e',
    '}',
    '$probe = [string[]]@(''rev-parse'',''--absolute-git-dir'')',
    '[ordered]@{',
    '  valid = Test-ProductCensusGitEnvironment (New-Env @{}) $probe',
    '  lowerNoSystem = Test-ProductCensusGitEnvironment (New-Env @{git_config_nosystem=''1''}) $probe',
    '  lowerWorkTree = Test-ProductCensusGitEnvironment (New-Env @{git_work_tree=''x''}) $probe',
    '  lowerGitDir = Test-ProductCensusGitEnvironment (New-Env @{git_dir=''x''}) $probe',
    '} | ConvertTo-Json -Compress'
  ) -join "`n"
  $cultureProbePath = Join-Path ([IO.Path]::GetTempPath()) ('census-culture-' + [guid]::NewGuid().ToString('N') + '.ps1')
  [IO.File]::WriteAllText($cultureProbePath, $cultureProbe, [Text.UTF8Encoding]::new($false))
  try {
    $cultureResult = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $cultureProbePath (Join-Path $PSScriptRoot 'dispatch-ownership.ps1') | ConvertFrom-Json
  } finally { [IO.File]::Delete($cultureProbePath) }
  Assert-CensusFixture ($cultureResult.valid -eq $true -and $cultureResult.lowerNoSystem -eq $false -and
    $cultureResult.lowerWorkTree -eq $false -and $cultureResult.lowerGitDir -eq $false) `
    "tr-TR overlay inventory folds environment names ordinally: $($cultureResult | ConvertTo-Json -Compress)"
  Write-Output 'CONTROL attached transport-only Git overlay PASS: both canonical consumers and eight refusals with a Keys variable.'
  $platform = New-CensusFixtureOwner $fixture
  $mixed = Get-HandoffOwnership
  Assert-CensusFixture ($mixed.activeLanes.Count -eq 1 -and $mixed.activeLanes[0].launchId -ceq $owner.record.launchId -and
    @($mixed.health.diagnostics | Where-Object code -CEQ 'worktree-outside-product-repository').Count -eq 1) 'handoff still excludes proven platform owners'
  [IO.File]::Delete($platform.path)

  $gitFile = Join-Path $seat '.git'
  $gitBytes = [IO.File]::ReadAllBytes($gitFile)
  $gitAttributes = [IO.File]::GetAttributes($gitFile)
  [IO.File]::SetAttributes($gitFile, [IO.FileAttributes]::Normal)
  try {
    [IO.File]::WriteAllBytes($gitFile, [IO.File]::ReadAllBytes((Join-Path $fixture.product '.git')))
    $misbound = Get-PacingCensus '' $fixture.runtime $fixture.container @{sol='codex'} 'chase-sets'
    Assert-CensusFixture ($misbound.reason -ceq 'CENSUS_UNHEALTHY') 'a seat pointing at a different linked admin is not admitted'
  } finally {
    [IO.File]::WriteAllBytes($gitFile, $gitBytes)
    [IO.File]::SetAttributes($gitFile, $gitAttributes)
  }
  [void](Invoke-CensusFixtureGit $fixture.main @('remote','set-url','origin','https://example.invalid/not-product.git'))
  $wrongAnchor = Get-PacingCensus '' $fixture.runtime $fixture.container @{sol='codex'} 'chase-sets'
  Assert-CensusFixture ($wrongAnchor.reason -ceq 'CENSUS_UNHEALTHY') 'a wrong anchor cannot admit an attached owner'
  Invoke-CensusOverlayFixture $overlay {
    $wrongAnchorOverlay = Get-PacingCensus '' $fixture.runtime $fixture.container @{sol='codex'} 'chase-sets'
    Assert-CensusFixture ($wrongAnchorOverlay.reason -ceq 'CENSUS_UNHEALTHY') 'a transport overlay does not excuse a wrong anchor'
    try { [void](Get-HandoffOwnership); throw 'expected wrong-anchor handoff refusal' }
    catch { if ($_.Exception.Message -cnotmatch '^CENSUS_UNKNOWN_ACTIVE_WRITERS diagnostics=worktree-outside-container:attached-seat(?::attached=linked-proof-incomplete)?$') { throw } }
  }
  [void](Invoke-CensusFixtureGit $fixture.main @('remote','set-url','origin',$origin))
  [IO.File]::Delete($owner.path)
  $lookalike = Join-Path $fixture.parent 'separate-clone'
  [void](Invoke-CensusFixtureGit $fixture.parent @('clone','-q',$fixture.main,$lookalike))
  [void](Invoke-CensusFixtureGit $lookalike @('remote','set-url','origin',$origin))
  [void](New-CensusFixtureOwner $fixture $lookalike)
  $notLinked = Get-PacingCensus '' $fixture.runtime $fixture.container @{sol='codex'} 'chase-sets'
  Assert-CensusFixture ($notLinked.reason -ceq 'CENSUS_UNHEALTHY') 'same origin without native membership is not a product owner'
  try { [void](Get-HandoffOwnership); throw 'expected handoff refusal' }
  catch { if ($_.Exception.Message -cnotmatch '^CENSUS_UNKNOWN_ACTIVE_WRITERS diagnostics=worktree-outside-container:') { throw } }
  $script:cases += 1
}

try {
  Test-LiveAdviceOrigin
  # The fixture owns its Git repositories and must not inherit harness-provided
  # config injection. Exercise the admissible and refused overlays explicitly.
  $savedGitConfig = @{}
  try {
    foreach ($key in [Environment]::GetEnvironmentVariables().Keys) {
      if ($key -notmatch '^GIT_CONFIG_') { continue }
      $savedGitConfig[$key] = [Environment]::GetEnvironmentVariable($key)
      Remove-Item -LiteralPath "Env:$key"
    }
    Test-AttachedProductCensus
  } finally {
    foreach ($key in $savedGitConfig.Keys) {
      [Environment]::SetEnvironmentVariable($key, $savedGitConfig[$key])
    }
  }
  $fixture = New-RoutingDataFixture -Root (Join-Path $root 'state') -NowUtc $now -Families @(
    @{name='sol';provider='codex';current='gpt-6.2-sol';historical=@('gpt-old')},
    @{name='opus';provider='claude';current='claude-opus';historical=@()}
  )
  $advicePath = Join-Path $root 'advice.json'
  $censusPath = Join-Path $root 'census.json'
  $baseline = Assert-Decision 'burn' {} WORK_ADVICE_BURN 1
  Write-FixtureJson (Join-Path $fixture.stateRoot 'capacity-forecast.json') @{
    providers=@{codex=@{demand=@{last168h=99999}}}
  }
  [IO.File]::WriteAllText((Join-Path $root 'dispatch-log.jsonl'), '{"fixture":"unrelated"}')
  $unrelated = Assert-Decision 'unrelated forecast and lane history' {} WORK_ADVICE_BURN 1
  if ($baseline -cne $unrelated) { throw 'Retired sizing inputs influenced allowance' }
  $null = Assert-Decision 'controller burn' {
    $argsForRun.CandidateProject='chase-sets-controller'; $argsForRun.CandidateKind='controller-lane'
  } WORK_ADVICE_BURN 1
  $null = Assert-Decision 'pace exact fit after accounting for unpriced work' {
    $argsForRun.CandidateModel='claude-opus'
  } WORK_ADVICE_PACE_FITS 0 1
  $null = Assert-Decision 'pace with null fit' {
    $argsForRun.CandidateModel='claude-opus'; $advice.providers.claude.costs[0].fitsInConservativeSpare=$null
  } WORK_ADVICE_COST_UNKNOWN
  $null = Assert-Decision 'pace with unestimated work and no conservative spare' {
    $argsForRun.CandidateModel='claude-opus'
    $advice.providers.claude.advice.pendingUnestimated=1
    $advice.providers.claude.advice.conservativeSpareUnitsPerHour=$null
    $advice.providers.claude.costs[0].fitsInConservativeSpare=$null
  } WORK_ADVICE_UNKNOWN
  $null = Assert-Decision 'duplicate mode cannot turn idle into burn' {} WORK_ADVICE_INVALID -RawAdvice {
    param($Json)
    $Json.Replace('"mode":"burn"','"mode":"idle","mo\u0064e":"burn"')
  }
  $null = Assert-Decision 'duplicate conservative spare cannot turn no-fit into fit' {
    $argsForRun.CandidateModel='claude-opus'
  } WORK_ADVICE_INVALID -RawAdvice {
    param($Json)
    $Json.Replace('"conservativeSpareUnitsPerHour":1','"conservativeSpareUnitsPerHour":0,"conservativeSpareUnitsPerHou\u0072":1')
  }
  $null = Assert-Decision 'pace wrong cost cohort' {
    $argsForRun.CandidateModel='claude-opus'; $argsForRun.CandidateEffort='medium'
  } WORK_ADVICE_COST_UNKNOWN
  $null = Assert-Decision 'pace insufficient spare' {
    $argsForRun.CandidateModel='claude-opus'; $advice.providers.claude.advice.conservativeSpareUnitsPerHour=0.01
  } WORK_ADVICE_NO_SPARE
  $null = Assert-Decision 'idle' { $advice.providers.codex.advice.mode='idle' } WORK_ADVICE_IDLE
  $null = Assert-Decision 'unknown' { $advice.providers.codex.advice.mode='unknown' } WORK_ADVICE_UNKNOWN
  $null = Assert-Decision 'stale advice' { $advice.generatedAt='2026-12-04T19:26:00Z' } WORK_ADVICE_STALE
  $null = Assert-Decision 'unavailable file' { $argsForRun.AdvicePath += '.missing' } WORK_ADVICE_UNREACHABLE
  $null = Assert-Decision 'bad advice shape' { $advice.advisoryOnly=@($true) } WORK_ADVICE_INVALID
  $null = Assert-Decision 'unknown registry' { $argsForRun.StateRoot += '.missing' } REGISTRY_UNAVAILABLE
  $null = Assert-Decision 'historical model' { $argsForRun.CandidateModel='gpt-old' } CANDIDATE_NOT_ADMITTED
  $null = Assert-Decision 'not an ordinal effort' { $argsForRun.CandidateEffort='hi'+[char]0x00ad+'gh' } CANDIDATE_NOT_ADMITTED
  $null = Assert-Decision 'missing cost identity even in burn' { $argsForRun.Remove('CandidateKind') } CANDIDATE_NOT_ADMITTED
  $null = Assert-Decision 'missing candidate' {
    foreach ($key in 'CandidateProject','CandidateKind','CandidateModel','CandidateEffort') { $argsForRun.Remove($key) }
  } CANDIDATE_NOT_ADMITTED
  $null = Assert-Decision 'partial census' { $census.health.status='partial' } CENSUS_UNHEALTHY
  $null = Assert-Decision 'unmapped owner' { $census.activeLanes += @{family='unmapped'} } CENSUS_FAMILY_UNMAPPED
  $null = Assert-Decision 'non-array census' { $census.activeLanes=$census.activeLanes[0] } CENSUS_MALFORMED
  $null = Assert-Decision 'unavailable census' { $argsForRun.CensusPath += '.missing' } CENSUS_UNAVAILABLE
  $live = Test-LiveCensusBounds 'live-census' $false
  if ($live.reason -or $live.liveLanes.codex -ne 1) { throw 'native census shape or bounds regressed' }
  $mutant = Test-LiveCensusBounds 'live-census-mutant' $true
  if ($mutant.reason -cne 'CENSUS_UNAVAILABLE') { throw 'census deadline mutant survived' }
  "Capacity pacing: $script:cases canonical caller cases passed, with exact replays; live HTTPS origin and census controls passed."
} finally {
  $resolved = [IO.Path]::GetFullPath($root)
  if ((Split-Path -Parent $resolved).TrimEnd('\','/') -cne ([IO.Path]::GetFullPath([IO.Path]::GetTempPath())).TrimEnd('\','/') -or
      (Split-Path -Leaf $resolved) -notlike 'capacity-pacing-test-*') { throw 'unsafe capacity-pacing cleanup target' }
  Remove-Item -LiteralPath $resolved -Recurse -Force
}
