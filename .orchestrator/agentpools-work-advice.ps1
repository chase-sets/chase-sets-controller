# Transport and exact-candidate interpretation of work-advice/v1.
# Neither step reserves work or replaces registry, ownership, or host admission.
function Read-AgentPoolsWorkAdvice([string]$Path) {
  $result = [ordered]@{source=$(if ($Path) { 'fixture' } else { 'live' });reason=$null;snapshot=$null}
  try {
    $body = if ($Path) {
      [IO.File]::ReadAllText([IO.Path]::GetFullPath($Path))
    } else {
      . (Join-Path $PSScriptRoot 'agentpools-endpoint.ps1')
      $origin = Get-AgentPoolsOrigin
      (Invoke-WebRequest -Uri "$origin/api/work" -TimeoutSec 3 -NoProxy -MaximumRedirection 0 -ErrorAction Stop).Content
    }
  } catch { $result.reason = 'WORK_ADVICE_UNREACHABLE'; return $result }
  try {
    $document = [Text.Json.JsonDocument]::Parse($body)
    try { Assert-AgentPoolsAdviceJsonMembers $document.RootElement } finally { $document.Dispose() }
    $result.snapshot = ConvertFrom-Json -InputObject $body -AsHashtable -Depth 30 -DateKind String -NoEnumerate -ErrorAction Stop
  } catch { $result.reason = 'WORK_ADVICE_INVALID' }
  return $result
}

function Assert-AgentPoolsAdviceJsonMembers($Element) {
  if ($Element.ValueKind -eq [Text.Json.JsonValueKind]::Object) {
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($member in $Element.EnumerateObject()) {
      if (-not $seen.Add($member.Name)) { throw 'Duplicate work-advice member' }
      Assert-AgentPoolsAdviceJsonMembers $member.Value
    }
  } elseif ($Element.ValueKind -eq [Text.Json.JsonValueKind]::Array) {
    foreach ($item in $Element.EnumerateArray()) { Assert-AgentPoolsAdviceJsonMembers $item }
  }
}

function Get-AgentPoolsAdviceField($Object, [string]$Name, $IfMissing = $null) {
  if ($Object -is [Collections.IDictionary]) {
    foreach ($key in $Object.Keys) {
      if ($key -is [string] -and [StringComparer]::Ordinal.Equals($key, $Name)) {
        return ,$Object[$key]
      }
    }
  }
  return ,$IfMissing
}

function ConvertTo-AgentPoolsAdviceInstant($Value) {
  if ($Value -isnot [string] -or
      $Value -cnotmatch '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,7})?Z\z') { return }
  $instant = [DateTimeOffset]::MinValue
  if ([DateTimeOffset]::TryParse($Value, [Globalization.CultureInfo]::InvariantCulture,
      [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$instant)) { $instant }
}

function Test-AgentPoolsAdviceNumber($Value) {
  ($Value -is [long] -or $Value -is [int] -or $Value -is [double] -or $Value -is [decimal]) -and
    [double]::IsFinite([double]$Value)
}

function Test-AgentPoolsAdviceText($Value, [string]$Expected) {
  $Value -is [string] -and [StringComparer]::Ordinal.Equals($Value, $Expected)
}

function Get-AgentPoolsCandidateAdvice {
  param(
    $Snapshot,
    [DateTimeOffset]$Now,
    [string]$Provider,
    [string]$Project,
    [string]$Kind,
    [string]$Model,
    [string]$Effort
  )
  $ordinal = [StringComparer]::Ordinal
  $mode = 'unknown'
  $allowsCandidate = $false
  $reason = & {
    if (-not (Test-AgentPoolsAdviceText $Provider 'codex') -and -not (Test-AgentPoolsAdviceText $Provider 'claude')) {
      return 'WORK_ADVICE_INVALID'
    }
    $format = Get-AgentPoolsAdviceField $Snapshot 'format'
    $advisory = Get-AgentPoolsAdviceField $Snapshot 'advisoryOnly'
    if ($format -isnot [string] -or -not $ordinal.Equals($format, 'work-advice/v1') -or
        $advisory -isnot [bool] -or -not $advisory) { return 'WORK_ADVICE_INVALID' }

    $generated = ConvertTo-AgentPoolsAdviceInstant (Get-AgentPoolsAdviceField $Snapshot 'generatedAt')
    # Allow small server-ahead skew on receipt, not on forecast or guidance deadlines.
    if ($null -eq $generated -or ($generated - $Now) -gt [TimeSpan]::FromSeconds(2) -or
        ($Now - $generated) -gt [TimeSpan]::FromMinutes(30)) {
      return 'WORK_ADVICE_STALE'
    }
    $providers = Get-AgentPoolsAdviceField $Snapshot 'providers'
    $providerData = Get-AgentPoolsAdviceField $providers $Provider
    $advice = Get-AgentPoolsAdviceField $providerData 'advice'
    $nativeMode = Get-AgentPoolsAdviceField $advice 'mode'
    if ($nativeMode -isnot [string] -or $ordinal.Equals($nativeMode, 'unknown')) { return 'WORK_ADVICE_UNKNOWN' }
    $inputs = Get-AgentPoolsAdviceField $Snapshot 'inputs'
    $staleAfter = ConvertTo-AgentPoolsAdviceInstant (Get-AgentPoolsAdviceField $inputs 'forecastStaleAfter')
    if ($null -eq $staleAfter -or $staleAfter -lt $Now -or $staleAfter -lt $generated) { return 'WORK_ADVICE_STALE' }

    $source = Get-AgentPoolsAdviceField $advice 'source'
    $fromRaw = Get-AgentPoolsAdviceField $advice 'from'
    $untilRaw = Get-AgentPoolsAdviceField $advice 'until'
    if (Test-AgentPoolsAdviceText $source 'guidance') {
      $from = ConvertTo-AgentPoolsAdviceInstant $fromRaw
      $until = ConvertTo-AgentPoolsAdviceInstant $untilRaw
      if ($null -eq $from -or $null -eq $until -or $from -gt $generated -or $from -gt $Now -or
          $from -ge $until -or $Now -ge $until) {
        return 'WORK_ADVICE_STALE'
      }
    } elseif (-not $ordinal.Equals($nativeMode, 'pace') -or
        (-not (Test-AgentPoolsAdviceText $source 'pace') -and -not (Test-AgentPoolsAdviceText $source 'natural')) -or
        $null -ne $fromRaw -or $null -ne $untilRaw) { return 'WORK_ADVICE_INVALID' }

    if ($ordinal.Equals($nativeMode, 'idle')) { return 'WORK_ADVICE_IDLE' }
    if ($ordinal.Equals($nativeMode, 'burn')) {
      $ceiling = Get-AgentPoolsAdviceField $advice 'ceilingUnitsPerHour'
      if (-not (Test-AgentPoolsAdviceNumber $ceiling) -or $ceiling -le 0) { return 'WORK_ADVICE_INVALID' }
      return 'WORK_ADVICE_BURN'
    }
    if (-not $ordinal.Equals($nativeMode, 'pace')) { return 'WORK_ADVICE_UNKNOWN' }

    # The pool has already charged estimated pending work to its serving
    # provider. Nominal spare and pending telemetry are not admission inputs.
    $spare = Get-AgentPoolsAdviceField $advice 'conservativeSpareUnitsPerHour' -IfMissing 'missing'
    if ($null -eq $spare) { return 'WORK_ADVICE_UNKNOWN' }
    if (-not (Test-AgentPoolsAdviceNumber $spare)) { return 'WORK_ADVICE_INVALID' }
    if ($spare -le 0) { return 'WORK_ADVICE_NO_SPARE' }
    if (@($Project, $Kind, $Model, $Effort | Where-Object { [string]::IsNullOrWhiteSpace($_) }).Count) {
      return 'WORK_ADVICE_COST_UNKNOWN'
    }
    $costs = Get-AgentPoolsAdviceField $providerData 'costs'
    if ($costs -isnot [array]) { return 'WORK_ADVICE_COST_UNKNOWN' }
    $matched = @($costs | Where-Object {
      (Test-AgentPoolsAdviceText (Get-AgentPoolsAdviceField $_ 'project') $Project) -and
      (Test-AgentPoolsAdviceText (Get-AgentPoolsAdviceField $_ 'kind') $Kind) -and
      (Test-AgentPoolsAdviceText (Get-AgentPoolsAdviceField $_ 'model') $Model) -and
      (Test-AgentPoolsAdviceText (Get-AgentPoolsAdviceField $_ 'effort') $Effort)
    })
    if ($matched.Count -ne 1) { return 'WORK_ADVICE_COST_UNKNOWN' }
    $cost = Get-AgentPoolsAdviceField $matched[0] 'unitsPerHour'
    $samples = Get-AgentPoolsAdviceField $matched[0] 'samples'
    $fit = Get-AgentPoolsAdviceField $matched[0] 'fitsInConservativeSpare'
    if (-not (Test-AgentPoolsAdviceNumber $cost) -or $cost -le 0 -or
        ($samples -isnot [int] -and $samples -isnot [long]) -or $samples -le 0 -or
        ($fit -isnot [int] -and $fit -isnot [long]) -or $fit -lt 0) {
      return 'WORK_ADVICE_COST_UNKNOWN'
    }
    if ($cost -gt $spare -or $fit -lt 1) { return 'WORK_ADVICE_NO_SPARE' }
    return 'WORK_ADVICE_PACE_FITS'
  }
  switch -CaseSensitive ($reason) {
    WORK_ADVICE_BURN { $mode = 'burn'; $allowsCandidate = $true }
    WORK_ADVICE_PACE_FITS { $mode = 'pace'; $allowsCandidate = $true }
    WORK_ADVICE_NO_SPARE { $mode = 'pace' }
    WORK_ADVICE_COST_UNKNOWN { $mode = 'pace' }
    WORK_ADVICE_IDLE { $mode = 'idle' }
  }
  [ordered]@{ mode = $mode; allowsCandidate = $allowsCandidate; reason = $reason }
}
