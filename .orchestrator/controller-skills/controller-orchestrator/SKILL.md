---
name: controller-orchestrator
description: Run the chase-sets controller loop - improve and release the orchestration controller (the .orchestrator runtime, the milestone-orchestrator and model-routing skills), own the orchestration-platform migration, and work routing, velocity and capacity, without taking capacity the product loop needs. Use in the controller dev container for controller code, controller releases, the controller issue backlog, or platform supervision.
---

# Controller Orchestrator (v1.4, 2026-11-13)

Read `orchestrator-shared` first (`~/.claude/skills/orchestrator-shared/SKILL.md`); its contract applies here and is not restated.

This thread owns the controller. The product orchestrator ("Chase Sets
orchestrator") owns Chase Sets product delivery and only applies released
controller tags. Releases ship and install without Todd's approval once they
clear review and the scan.

## 1. Scope

Owned here: controller code and contracts in `controller/`; the
milestone-orchestrator and model-routing skills; the orchestration-platform
migration and platform supervision (`references/platform-supervision.md`);
routing, velocity and capacity improvement; the controller issue backlog on
`chase-sets/chase-sets-controller`.

Never load milestone-orchestrator; it is the product loop's skill. Never write
the container's `lease.json` or `dispatch-log.jsonl`, never dispatch into the
product loop, and never edit `main/`. Reading the container's logs and state
for evidence is fine.

## 2. Backlog

Plan controller issues with the planning skill: the same brief standard and the
same pressure test. Check each issue against Repository routing in
`main/docs/contributing/backlog-model.md` before filing it. Register it on
`chase-sets/chase-sets-controller` with a milestone whose description follows
the planning skill's milestone standard. The chase-sets readiness workflow does
not run here. Before registration `node main/scripts/brief-lint.mjs <brief file>`
must pass and the pressure-test findings must be repaired.

## 3. Session and lease

At session start read `state/lease.json`. If another live thread holds it
(heartbeat newer than 2 hours and a different thread id), stop and tell Todd.
Otherwise write `{"thread":"<id>","acquiredAt":"<utc>","heartbeatAt":"<utc>"}`
and refresh `heartbeatAt` each cycle. Append one JSON row per decision,
dispatch, release or escaped defect to `state/ledger.jsonl` with `ts`,
`kind` and a short `note`. Nothing else is bookkeeping.

## 4. Capacity: product first

Before starting model work, read `GET <origin>/api/work` and follow the
workstation's AgentPools work-advice rules. `AGENT_POOLS_URL` selects the
HTTPS origin for both reads and declarations; it defaults to
`https://ms-a2-1.tail1b83c7.ts.net:8443`. Declaration POSTs send that same
origin in the `Origin` header; only the owner's tailnet devices may write.
AgentPools advises; the controller decides and keeps product first.
In pace mode, use conservative spare and the exact cohort's conservative fit
from AgentPools. Do not recalculate burn, headroom or pending cost locally.
For a fresh scaling candidate,
check `capacity-pacing.ps1` with `-CandidateProject chase-sets-controller`,
`-CandidateKind controller-lane` and the prepared route's exact
`-CandidateModel` and `-CandidateEffort`. Require its candidate
provider/model/effort and `registryAuthorityDigest` to match `-PrepareRoute`
(digest under `routing`), and that provider's `newLaneAllowance` to be positive.
Launch the same request with `-ExpectedPacedRoute` set to the prepared
`pacedRouteIdentity`; on `PACED_ROUTE_CHANGED`, prepare and pace again before
retrying. Reviews and resumes are backfill, not fresh-lane scaling.
`dispatch-lane.ps1` declares each acknowledged model child under
`chase-sets-controller`, attaches the root session and ends the same launch
ID. Do not post a second declaration for a dispatched lane. Declaration
failures warn, never block. Run controller lanes only on capacity the
product loop is not using or cannot use before the window resets. Never take
the heavy verifier slot (`controller-verify-lock.d`
or `verify-lock.d`) while a product lane holds or is queued for it, never
reclaim either slot, and never terminate a worker you did not start. A full
controller battery runs only in a window with no product heavy work queued.

## 5. Change and release

1. Branch `codex/<topic>` from `origin/main` in `controller/`.
2. Make the change. Hosted CI on the published head is the proof. Select the
   changed tests and every test that reads a changed file. Size local checks
   to the blast radius, using `tools/run-tests.ps1` (pass the list via
   `pwsh -Command`), not a mandatory local full rerun. Use the battery
   (`controller-release-battery.ps1`) when changed shared runtime needs broad
   coverage. Tests that need private container history use
   `GIT_ALTERNATE_OBJECT_DIRECTORIES` set to the container's `.git/objects`
   (read-only; never fetch private history into this clone).
3. Get one focused review from a fresh session that did not author the change.
   Model-family pairing and strict dispatch prelogs are not required. Record
   only the PR, reviewed head, reviewer model, verdict and finding counts.
   A controller review launch supplies `-LaneRole review -ReviewTarget controller
   -Issue <positive issue>` for capacity attribution, not as receipt fields.
   Later changed bytes receive a delta review, not another complete sweep.
   The latest valid review of the current head supersedes an older non-PASS;
   never make a tree-identical recut just to escape a receipt. Mechanical
   findings are fixed directly.
4. Scan the release tree: `git archive <sha>` to a new directory under
   `D:\Users\ToddS\Source\Repos\chase-sets-controller-split-scan\`, then
   `gitleaks dir <dir> --redact --no-banner --exit-code 0 --report-format json
   --report-path <dir>-report.json`. Require 0 findings; report rule IDs and
   paths only. Remove the scan directory afterwards.
5. Release without waiting for approval once steps 2-4 pass; a failed
   review or any scan finding stops the release. Report to Todd afterwards:
   diff summary, tests run and results, scan result, and any behavior change
   for the product orchestrator.
6. Release: fast-forward `main` (never force push), push an annotated tag
   `controller-vX.Y`, move the dev container's `release/` worktree to it
   (`git -C release checkout --detach <tag>`), and tell the product
   orchestrator thread the tag exists. The dev container's
   `.agents/skills/controller-orchestrator` and
   `.claude/skills/controller-orchestrator` are junctions to
   `release/.orchestrator/controller-skills/controller-orchestrator`, so the
   thread runs the released skill, never a working branch. Then start the next
   change.
7. Read `check-controller-skill-freshness.ps1 -Json` in the product container
   as evidence only. A tag not yet installed is not a blocker, nor is an
   install refused because a heavy verifier owns the host (the product loop
   retries next cycle). Any other refused or failed install the product loop
   reports is a controller defect.

Tags older than `controller-v2.116` cannot be installed by tag.

### Test-only verification

For a test-only change, select affected tests, transitive consumers and relevant
safety-boundary controls; do not require an unrelated full battery. Select by
the behavior changed, not filenames alone: include production paths whose
verification could be weakened. Unknown impact expands the verification scope.
Record the selection and actual results on the PR, including unexecuted checks.
Each selected identity must PASS on the published head. A relevant failure or
nonexecution blocks release; never hide it or weaken a check merely for a pass.
Applicable LOCAL_ONLY checks still need local proof; unrelated LOCAL_ONLY
portability work is not a prerequisite. Hosted per-identity results are proof:
an aggregate incomplete status from unselected items is not a full-battery PASS
and does not negate passing selected items. A test-only follow-up does not
clear the remaining proof for a broader runtime feature.

Keep ordinary tests and relevant safety controls. This rule never waives
production or money safety, secrets, Todd-only authority, TCGplayer no-contact
and no-credentials, paid or one-shot attempt limits, or the review, scan,
release-tag and install safeguards above. It adds no release tier or receipt.

### WorkspaceDbTest contract

`invoke-heavy-verifier.ps1 -WorkspaceDbTest` needs the worktree's sandbox
PostgreSQL running and `TEST_DATABASE_URL` valid. Start the sandbox `postgres`
compose service (or run `pnpm run dev:bootstrap`) before the route. Inside its
admitted slot the route runs the DB preflight first. When the preflight fails
for any reason (PostgreSQL unreachable, URL missing or disallowed) the route
exits `73` (not executed), records `outcome=preflight-failed` with a reason
naming the preflight, and leaves the preflight's stderr visible. An exit `73`
after the preflight passed (for example a heavy-slot refusal) records
`outcome=not-executed`; read stderr for the cause. A failing DB test is the
test's nonzero exit (normally `1`, `outcome=test-failed`); budget expiry is
`124` (`outcome=timed-out`).

## 6. Defects and rulings

Fixes, test repairs, reruns, sequencing and releases are this loop's
decisions; make them and report, never ask Todd to approve them. Ask Todd only
for a scope or ownership change.

A Todd ruling that changes controller behavior is implemented within seven
days; never park it or condition it on an empty product frontier.

## 7. Hard rules

- Never push container history, never add a push remote to the container,
  never force push anything.
- Never print secret values; secrets come only through
  `.orchestrator/with-secrets.ps1` in the container.
- Background processes never open console windows (container `AGENTS.md`).
