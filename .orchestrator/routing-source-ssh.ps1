function ConvertFrom-RoutingSourceSnapshot([string]$Envelope) {
  try {
    if ($Envelope.Length -eq 0 -or $Envelope.Length -gt 6MB) { throw 'snapshot size' }
    $entries = ConvertFrom-Json -InputObject $Envelope -AsHashtable -NoEnumerate -Depth 4
    if ($entries -isnot [array] -or $entries.Count -ne 4) { throw 'snapshot files' }
    $encoding = [Text.UTF8Encoding]::new($false,$true)
    $files = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    foreach ($entry in $entries) {
      if ($entry -isnot [Collections.IDictionary] -or $entry.Count -ne 3 -or
          $entry.name -isnot [string] -or $entry.name -cnotmatch '\A(?:routing-policy[.]json|model-registry[.]json|benchmarks/[A-Za-z0-9._-]+[.]json)\z' -or
          $entry.sha256 -isnot [string] -or $entry.sha256 -cnotmatch '\A[a-f0-9]{64}\z' -or $entry.body -isnot [string]) {
        throw 'snapshot entry'
      }
      $bytes = [Convert]::FromBase64String($entry.body)
      if ($bytes.Length -eq 0 -or $bytes.Length -gt 1MB -or
          [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant() -cne $entry.sha256) {
        throw 'snapshot digest'
      }
      $sourceJson = $encoding.GetString($bytes)
      if ($sourceJson -cnotmatch '\A[ \t\r\n]*\{') { throw 'snapshot document' }
      $value = ConvertFrom-Json -InputObject $sourceJson -Depth 100 -DateKind String -NoEnumerate -ErrorAction Stop
      if ($value -is [array] -or $value -isnot [pscustomobject]) { throw 'snapshot document' }
      $files.Add($entry.name,$value)
    }
    foreach ($required in 'routing-policy.json','model-registry.json','benchmarks/latest.json') {
      if (-not $files.ContainsKey($required)) { throw 'snapshot missing input' }
    }
    $latest = $files['benchmarks/latest.json']
    if ($latest.file -isnot [string] -or $latest.file -cnotmatch '\A[A-Za-z0-9._-]+[.]json\z' -or
        $latest.file -ieq 'latest.json' -or -not $files.ContainsKey("benchmarks/$($latest.file)")) { throw 'snapshot benchmark' }
    return [pscustomobject]@{
      policy = $files['routing-policy.json']; registry = $files['model-registry.json']
      latest = $latest; snapshot = $files["benchmarks/$($latest.file)"]
    }
  } catch { throw 'ROUTING_SOURCE_SNAPSHOT_INVALID' }
}

function Read-RoutingSshEnvelope([IO.Stream]$Stream,[Threading.CancellationToken]$Cancellation,[int]$MaxBytes=6MB) {
  $buffer = [byte[]]::new(8192)
  $captured = [IO.MemoryStream]::new()
  try {
    while (($count = $Stream.ReadAsync($buffer,0,$buffer.Length,$Cancellation).WaitAsync($Cancellation).GetAwaiter().GetResult()) -gt 0) {
      if ($captured.Length + $count -gt $MaxBytes) { throw 'ROUTING_SOURCE_SNAPSHOT_INVALID' }
      $captured.Write($buffer,0,$count)
    }
    return [Text.UTF8Encoding]::new($false,$true).GetString($captured.ToArray())
  } finally { $captured.Dispose() }
}

function Invoke-RoutingSshCapture([Diagnostics.ProcessStartInfo]$Start,[string]$InputText,[int]$TimeoutMs=20000,[int]$MaxBytes=6MB) {
  $process = $null
  $deadline = [Threading.CancellationTokenSource]::new($TimeoutMs)
  try {
    $process = [Diagnostics.Process]::Start($Start)
    $discard = $process.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null,8192,$deadline.Token)
    [void]$process.StandardInput.WriteLineAsync($InputText).WaitAsync($deadline.Token).GetAwaiter().GetResult()
    [void]$process.StandardInput.FlushAsync($deadline.Token).GetAwaiter().GetResult()
    $process.StandardInput.Close()
    $stdout = Read-RoutingSshEnvelope $process.StandardOutput.BaseStream $deadline.Token $MaxBytes
    [void]$process.WaitForExitAsync($deadline.Token).GetAwaiter().GetResult()
    [void]$discard.WaitAsync($deadline.Token).GetAwaiter().GetResult()
    if ($process.ExitCode -ne 0) { throw 'ssh result' }
    return $stdout
  } catch {
    if ($_.Exception.Message -ceq 'ROUTING_SOURCE_SNAPSHOT_INVALID') { throw }
    throw 'ROUTING_SOURCE_SSH_UNAVAILABLE'
  } finally {
    try {
      $deadline.Cancel()
      if ($null -ne $process) {
        try {
          if (-not $process.HasExited) {
            # Only the transport child opened by this call is in scope.
            try { $process.Kill($true) } catch { if (-not $process.HasExited) { throw } }
            if (-not $process.WaitForExit(4000)) { throw 'transport still active' }
          }
        } catch { throw 'ROUTING_SOURCE_SSH_CLEANUP_FAILED' }
        finally {
          $process.StandardInput.Dispose()
          $process.StandardOutput.Dispose()
          $process.StandardError.Dispose()
          $process.Dispose()
        }
      }
    } finally { $deadline.Dispose() }
  }
}

function Read-RoutingSourceSsh {
  # Read exactly the producer's policy, registry, benchmark pointer and named
  # benchmark. A double read rejects a publication that moves during capture.
  $publisherRead = @'
import base64, hashlib, json, math, os, pathlib, re, stat

root = (pathlib.Path.home() / 'AgentPools/state').resolve(strict=True)

def unique_object(pairs):
    obj = {}
    for k, v in pairs:
        if k in obj:
            raise ValueError('duplicate member')
        obj[k] = v
    return obj

def reject_constant(_):
    raise ValueError('nonfinite constant')

def finite_float(raw):
    value = float(raw)
    if not math.isfinite(value):
        raise ValueError('nonfinite number')
    return value

def document(data):
    obj = json.loads(data.decode('utf-8'), object_pairs_hook=unique_object,
                     parse_constant=reject_constant, parse_float=finite_float)
    if not isinstance(obj, dict):
        raise ValueError('not a document')
    check_exportable(obj)
    return obj

def check_exportable(obj):
    if isinstance(obj, dict):
        for k, v in obj.items():
            if re.fullmatch(r'authorization|password|secret|credentials?|api[_-]?key|access[_-]?token|refresh[_-]?token|private[_-]?key|cookie|token', k, re.I):
                raise ValueError('excluded field')
            check_exportable(v)
    elif isinstance(obj, list):
        for v in obj:
            check_exportable(v)
    elif isinstance(obj, str) and re.search(r'-----BEGIN (?:[A-Z0-9 ]+ )?PRIVATE KEY-----|\b(?:ghp_|github_pat_|sk-proj-|sk-ant-)[A-Za-z0-9_-]{20,}', obj):
        raise ValueError('excluded value')

def read(name):
    path = root / name
    if path.resolve(strict=True) != path:
        raise ValueError('noncanonical input')
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as f:
        meta = os.fstat(f.fileno())
        if not stat.S_ISREG(meta.st_mode) or not 0 < meta.st_size <= 1048576:
            raise ValueError('invalid input')
        data = f.read(1048577)
        if len(data) != meta.st_size:
            raise ValueError('input changed')
        document(data)
        return data

try:
    latest = read('benchmarks/latest.json')
    leaf = document(latest)['file']
    if not re.fullmatch(r'[A-Za-z0-9._-]+[.]json', leaf) or leaf.lower() == 'latest.json':
        raise ValueError('invalid benchmark name')
    names = ['routing-policy.json', 'model-registry.json', 'benchmarks/latest.json', 'benchmarks/' + leaf]
    files = {n: read(n) for n in names}
    if files['benchmarks/latest.json'] != latest or any(read(n) != data for n, data in files.items()):
        raise ValueError('publication changed')
    print(json.dumps([
        {'name': n, 'sha256': hashlib.sha256(data).hexdigest(), 'body': base64.b64encode(data).decode('ascii')}
        for n, data in files.items()
    ], separators=(',', ':')))
except Exception:
    raise SystemExit('routing source unreadable')
'@
  $ssh = Get-Command ssh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($null -eq $ssh) { throw 'ROUTING_SOURCE_SSH_MISSING' }
  $start = [Diagnostics.ProcessStartInfo]::new($ssh.Source)
  $start.UseShellExecute = $false
  $start.CreateNoWindow = $true
  $start.RedirectStandardInput = $true
  $start.RedirectStandardOutput = $true
  $start.RedirectStandardError = $true
  $start.StandardInputEncoding = [Text.UTF8Encoding]::new($false)
  foreach ($arg in @('-T','-o','BatchMode=yes','-o','StrictHostKeyChecking=yes','-o','ForwardAgent=no',
      '-o','ProxyCommand=none','-o','ProxyJump=none','-o','ControlMaster=no','-o','ControlPath=none','-o','PermitLocalCommand=no',
      '-o','ClearAllForwardings=yes','-o','ConnectTimeout=5','-o','ServerAliveInterval=3','-o','ServerAliveCountMax=2',
      'minipc','timeout','12s','python3','-')) { [void]$start.ArgumentList.Add($arg) }
  $stdout = Invoke-RoutingSshCapture $start $publisherRead
  return ConvertFrom-RoutingSourceSnapshot $stdout
}
