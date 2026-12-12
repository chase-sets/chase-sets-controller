# Watcher failure and lane recovery

Read this section for a watcher failure, membership transition or refused relaunch.
`lane-stall-watchdog-batch.ps1` and `lane-stall-watchdog.ps1` own result schemas.

The native PS7 batch defaults to 120-second polls, three unchanged observations,
7200-second window. Growth resets the unchanged count, not unresolved reducer
failure. `WINDOW_EXPIRED` means expiry only; re-arm while work remains.
`TRANSPORT_FAILURE` requires manual bounded observation until restored; the
retained shell shim is not an alternative health monitor.

Per-lane reducer failures (`REDUCER_EXIT`, `RESULT_INVALID`,
`WATCHDOG_RELAUNCH_WINDOW_EXPIRED`) do not stop sibling observation. Diagnose
the named lane; only a later valid non-duplicate reduction clears its unresolved
failure. Positive `unresolvedReducerFailures` is nonzero exit, not health or
`ALL_TERMINAL`. Preserve actual exit reason. A membership edit makes old watcher
exit `MEMBERSHIP_CHANGED` at next boundary; wait before replacement. A canonical
relaunch follows its replacement transcript; re-arm with new progress path.

The reducer observes every role. `LIVE_SLOW`, `LAUNCH_PENDING`, `LAUNCH_FAILED`,
`STARTED_UNACKNOWLEDGED`, and `OWNERSHIP_UNKNOWN` keep observation active.
A stopped, proven-dead planning, review or decision lane is `OBSERVATION_ONLY`,
not vacancy/relaunch authority.
Implementation mechanical death uses retained canonical launch provenance and
same partial work. Missing/ambiguous/wrong-head dispatch bindings refuse rather
than invent row/fallback. No account on source provider permits only the current
qualified other-provider fallback. `NO_QUALIFIED_FALLBACK` and `HARNESS_CEILING`
go to host diagnosis. A recovery counts only after exact start/ownership ack.
An exact start without that ack is reported only for the wrapper just waited
for. It records neither a successful relaunch nor a closed obligation.
Ownership fences across observations are unchanged. A failed launch stays
retryable without relaunch/attempt increments.

Ownership schema-v4 (ordinary) and v5 (interrupted integration) retain launchId,
label, canonical runtime/transcript and launcher/child creation identity. Only
exact owner exit releases occupancy. Reused PID alone, malformed/legacy-live
records, multiple candidates or possible descendants retain unknown occupancy.
Never infer safety from transcript silence or wrapper exit.

## Ranked product dispatch

After applying the platform handoff contract, run the trusted default-branch
`main/scripts/next-work.mjs` once in cycle step 7. Use unused paths for both
outputs directly under the product container's `.orchestrator/logs`. The
files and their ancestors must be local and not reparse points. From the container:

```powershell
$stamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffffffZ')
$frontier = ".orchestrator/logs/next-work-$stamp.json"
$diagnostics = ".orchestrator/logs/next-work-$stamp.stderr"
$failure = ".orchestrator/logs/next-work-$stamp.failure.json"
New-Item -ItemType File -Path $diagnostics -ErrorAction Stop | Out-Null
& (Get-Command node -CommandType Application -ErrorAction Stop).Source ./main/scripts/next-work.mjs --json $frontier 2>> $diagnostics
$producerExit = $LASTEXITCODE
if ($producerExit -ne 0) {
  $observedAt = [DateTime]::UtcNow.ToString('o')
  @{
    schemaVersion = 'next-work-producer-failure/v1'
    observedAt = $observedAt
    exitCode = $producerExit
    stderrSha256 = (Get-FileHash -LiteralPath $diagnostics -Algorithm SHA256).Hash.ToLowerInvariant()
  } | ConvertTo-Json -Compress | Set-Content -LiteralPath $failure -Encoding utf8NoBOM -ErrorAction Stop
}
```

The producer reads the live platform labels. Do not pass `--exclude-milestone`:
a whole-milestone exclusion can hide product work still owned by this loop.
On exit zero, pass `-NextWorkPath` with that file to fresh implementation
route preparation and launch. Use rank within each lane class with the product
floor, ops cap and backfill unchanged. Resolve reported placement defects that
cycle. Request readiness for higher `readiness-check` entries before moving
below them; `pr-open` repairs need not wait behind uncovered implementation.
Use the next fresh frontier after readiness changes. A current structural
failure is `planning-repair` and no longer blocks lower implementation by rank.
If citing the exclusion, use `-OutOfOrderReason not-dispatchable` with comma-separated
`<issue>:STRUCTURAL_NOT_READY` pairs for those higher-ranked entries only.
Missing, stale or unknown readiness remains `readiness-check`: do not edit the
artifact or claim `not-dispatchable` to skip it.
Refresh after 30 minutes. Missing, malformed or stale output after exit zero
is not an outage and cannot activate the fallback.

To continue a standing program on an open product-owned issue with no milestone
and no entry in the frontier, keep the fresh `-NextWorkPath` and pass
`-OutOfOrderReason program-continuation -OutOfOrderEvidence program:<slug>`.
The label must match exactly, including case. The slug is 1 to 48 lowercase
ASCII letters, digits or hyphens. For ranked work, follow rank order or use
another applicable override. All other dispatch guards still apply.

To repair a published product PR, supply `-RepairPr <PR number> -Issue <issue number>`
instead of ranked or producer-failure inputs. The runtime checks the open
same-repository PR (drafts qualify), open issue and native ownership labels.
Its title or body must contain a visible top-level, unindented directive such as
`Part of #N`, `Refs #N` or `Fixes #N`. A Markdown link may replace `#N` when its
text starts with the same `#N` and its target is exactly
`https://github.com/chase-sets/chase-sets/issues/N`. An optional final period or
exclamation mark is accepted. Write it outside comments, code and blockquotes; raw HTML anywhere in the PR body refuses the exemption, except complete HTML comments.
Use the PR's local head branch in a clean
product worktree containing the published head; commit partial edits first.
Duplicate live owners still refuse. This exempts rank only, not other launch
checks; the adjacent `exempt:pr-repair` receipt records the PR and published head.

Only an observed nonzero producer exit with its exact paired failure receipt
allows `-NextWorkUnavailable <stderr path>` instead. Empty stderr is valid for
a recorded failure. The launcher checks the local pair, its age and hash,
and logs `producerExitCode` only, not stderr. File the matched controller
ops repair that cycle (bounded symptom and exit code, no raw stderr). Use this
fallback only for otherwise qualified work; quota, readiness, ownership and
safety still bind. Do not reuse stderr from a prior run or fabricate evidence.
A `breaker-repair` override names the dispatch target as the issue carrying
an open canonical pipeline breaker. An issue missing from the frontier must
still be natively open, product-owned and supported by its named exception.
Planning, integration, resume and watchdog relaunch do not consume the frontier.
Leave the adjacent selection receipt to the runtime; never log it separately.

## Fresh-lane pacing

Evaluate each prepared fresh-lane route with `capacity-pacing.ps1` and
`-CandidateProject chase-sets -CandidateKind product-lane`, passing its
exact `-CandidateModel` and `-CandidateEffort`. It reads fresh
`GET <origin>/api/work`, using the shared `AGENT_POOLS_URL` HTTPS origin
(the workstation's mini PC by default). Burn permits ready work subject to
existing gates, and idle admits no fresh work. Pace needs positive
`conservativeSpareUnitsPerHour` and measured exact-cohort
`fitsInConservativeSpare` of at least one. The pool already estimates pending
cost, so unpriced pending work alone does not block a fit. Null conservative
spare means pace capacity is unknown.
Unknown advice or census means zero. No local burn or headroom math.
Provider `newLaneAllowance` is for this candidate only. Require the pacing
result's candidate provider/model/effort and
`registryAuthorityDigest` to match `-PrepareRoute` (the digest is under
`routing`). Positive allowance and ready work calls for dispatch. Launch with
the same request plus `-ExpectedPacedRoute` set to its `pacedRouteIdentity`.
On `PACED_ROUTE_CHANGED`, prepare and pace again before retrying. Prepare and
pace separately for each fresh start. Require live unambiguous ownership,
safe memory/verifier capacity, healthy queue/deploy. Product/reviews/repairs
first; backfill before scaling. Model-routing owns quotas.

`dispatch-lane.ps1` declares each acknowledged model child under `chase-sets`,
attaches the root session and ends the same launch ID. Do not post a second
declaration for a dispatched lane. The launcher uses the same HTTPS origin
for the POST URL and `Origin` header. Declaration failures warn, never block.
