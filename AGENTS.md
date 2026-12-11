## Which checkout is this

Tell the checkouts apart by what sits beside this file. In the product
container, `main/` beside this file is a chase-sets checkout; that is where
`controller-v*` release tags are installed, and the rest of this file applies
as written. Any other clone or worktree of `chase-sets/chase-sets-controller`
has no `main/` beside this file and is a controller development checkout.
There, `main/`, the lanes and the other paths named below belong to the product
container, not to this checkout. Follow the controller dev container's
`AGENTS.md` and the controller-orchestrator skill, and never edit or install
into the product container from a development checkout.

An issue lives in the repository its change merges into (Repository routing in
the chase-sets `docs/contributing/backlog-model.md`).

# chase-sets container

This directory is NOT the chase-sets repository. It is the container that holds the repo and all of its worktrees, so selecting this one directory grants an agent access to everything.

## Layout

- `main/` — canonical checkout of chase-sets and a **read-only reference**. Never edit, commit, or install dependencies here. A scheduled task syncs it to `origin/main` through `./UPDATE_MAIN_FROM_ORIGIN.ps1`, discarding local changes and all ignored or untracked clutter; only `.env.*.local` files survive.
- `lane-01/` … `lane-NN/` — persistent delivery-lane worktrees.
- `YYYYMMDD-<topic>/` — ad-hoc worktrees. Spawn siblings with `git -C main worktree add ../<name> <ref>` or `node main/scripts/worktree-add.mjs`.
- `.orchestrator/` — delivery-loop state. Scripts and reviewed controller-skill releases under `.orchestrator/controller-skills/` are tracked; logs, lease, and salvage are machine-local. Never edit this checkout of `.orchestrator` directly; install controller releases only with `.orchestrator/install-controller-skills.ps1 -ReleaseTag controller-vX.Y` (tags on `chase-sets/chase-sets-controller` released by the controller loop). Controller work happens in `D:\Users\ToddS\Source\Repos\chase-sets-controller`.
- `.agents/` — directory junction into `main/` so Codex at the container root sees the repo's skills; recreate it with `./bootstrap-container.ps1`. Never copy files into it; edit the repo instead.
- `.claude/` — reserved for container-level Claude Code settings (machine-local state only so far). Repo skills are discovered from `main/.claude/skills` as `main:<skill>`.

## Git identity

This container is itself a small meta-repo that tracks container config (this file, the sync/bootstrap scripts, orchestrator scripts). Any git or gh operation concerning chase-sets itself must run with `-C main` or inside a lane worktree — never against the container repo.

## Background process windows

Background orchestration jobs never open console windows. Hide the outer launcher, not just its PowerShell or worker child, and keep stdout/stderr logging and the canonical dispatch/verification paths. Pass `-WindowStyle Hidden` to `Start-Process`; for WMI/CIM, pass a `Win32_ProcessStartup` with `ShowWindow = [uint16]0` as `ProcessStartupInformation` to `Win32_Process.Create`, or visible windows open even with redirected output. Do not terminate or restart active workers just to hide their windows.

## Dependencies

Every checkout on this drive shares pnpm's content-addressed store (`D:\.pnpm-store`), so `pnpm run deps:install` in a worktree is cheap after the first install. Set `CHASE_SETS_PNPM_STORE_DIR` only to move the store.

Repo-wide engineering instructions live in `main/AGENTS.md`.
