[CmdletBinding()]
param([string]$Part='')
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'suite-parts.ps1')
Assert-SuiteSelection $Part @('first-append','second-append','claim') $PSBoundParameters @()
$large=Join-Path $PSScriptRoot 'dispatch-history-large.test.ps1'
if(-not $Part){& $large -CheckpointOnly}
elseif([string]::Equals($Part,'first-append',[StringComparison]::Ordinal)){& $large -CheckpointOnly -CheckpointAppendLeg first}
elseif([string]::Equals($Part,'second-append',[StringComparison]::Ordinal)){& $large -CheckpointOnly -CheckpointAppendLeg second}
elseif([string]::Equals($Part,'claim',[StringComparison]::Ordinal)){& $large -Part claim}
else{throw 'SUITE_PART: non-ordinal part name'}
