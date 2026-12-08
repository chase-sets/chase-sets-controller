function Get-AgentPoolsOrigin {
  $configured = $env:AGENT_POOLS_URL
  if ([string]::IsNullOrEmpty($configured)) { $configured = 'https://ms-a2-1.tail1b83c7.ts.net:8443' }
  $uri = $null
  if ($configured -cnotmatch '\Ahttps://[^\s/\\@?#]+/?\z' -or
      -not [Uri]::TryCreate($configured, [UriKind]::Absolute, [ref]$uri) -or
      $uri.Scheme -cne 'https' -or -not $uri.Host) {
    throw 'AGENT_POOLS_URL must be an absolute HTTPS origin.'
  }
  $uri.GetLeftPart([UriPartial]::Authority)
}
