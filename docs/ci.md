# CI, Update and Maintenance

Four reusable workflows in `.github/workflows/`, called by every repo through its three callers.

| Workflow | Runs on | Does | Writes to the default branch |
|---|---|---|---|
| CI, `package-ci.yml` | Every push, pull request and manual run | Evaluates every declared system, builds every check on a runner per system, checks the commit messages again. | Never |
| Update, `package-update.yml` | The repo's `UPDATE_CADENCE` | Runs the [updater](updater.md), then builds the change on every other declared system. | The exact commit that was verified |
| Maintenance, `package-maintenance.yml` | The repo's `MAINTENANCE_CADENCE` | Refreshes `flake.lock`, heals [temporary fixes](packaging/temporary-fixes.md), rehearses the update, builds every check on every declared system. | The lock and what was rewritten with it, only when every system is green |
| Caches, `package-caches.yml` | After a Maintenance run its gate let through, from the Maintenance caller | Deletes every cache no later run restores. | Never |

- Every job fetches the standard at the commit of the reusable workflow it runs, so a script and the workflow that calls it always come from one commit.
- A fix to a workflow or a script reaches every repo on its next run once it is released. Nothing is copied into the repos.
- The one exception is `update.sh`, which runs from the standard the repo's lock pins.
- Only the jobs that push, report or clean up may write to the repo. A job that builds or runs upstream's code holds a token that can only read, and no checkout leaves a token on the disk.
- Update and Maintenance share one concurrency group, so the two writers of the default branch never push over each other.
- Both run on the default branch only. Started on another one they stop before any work, because what they build is pushed to the default branch.
- When someone pushes to the default branch while one of the two builds, nothing is pushed, because the result was verified on the older commit. The run starts once more on the new one (`push-verified.sh`).
- What the two push starts no CI run, because GitHub starts none for a push made with the default `GITHUB_TOKEN`. The run that pushed has built it on every system.
- A scheduled Update or Maintenance run of a [dormant](fleet/rest.md) repo ends at its gate, as on a day the cadence skips.
- The timeouts, cache sizes and retry delays are in the workflow files and are not repeated here.

## What CI builds

- A tracked file that `.gitignore` matches fails the run before anything is built.
- A `.std/baseline` that grew against the base commit fails it too (`scripts/check-baselines-shrink.sh`).
- Declared is built. A plan job names a runner for every system the flake declares checks on (`declared-runners.sh`), so no runner starts for a system the repo does not build.
- Both systems run on one version of Ubuntu. GitHub has no latest label for ARM, so the plan job asks for the ARM image of the version it runs on itself.
- A flake that does not evaluate fails the plan. It never reads as nothing declared.
- Before the build, every declared system is evaluated with import from derivation forbidden (`evaluate-every-system.sh`). A check that reads a built file at evaluation passes on a store that holds the file and fails on any other; forbidden, it fails everywhere alike and names the file.
- Every build goes through `build-checks.sh`, which sizes the evaluation to the machine's memory and names the machine on its first line.
- A push builds only the checks whose derivation differs from the commit before it, when that commit is proven green (`scripts/checks-to-build.sh`). Every other run builds every check: a pull request, a manual run, and a push whose base is unknown, unproven or does not evaluate.
- A check that reads only the tree runs on every declared system too, so a run on the machine a change is written on already gives its verdict.
- No binary cache token is needed: `cache.nixos.org` serves every unmodified dependency.

## What a green run means

A green run means every output builds and every test the repo declares passes. It says nothing about what no test looks at.

| A runner has | x86_64-linux | aarch64-linux |
|---|---|---|
| KVM | Yes, so every [test in a virtual machine](packaging/testing.md) runs there. | No. A test that says `emulate` runs on a processor QEMU emulates. |
| A display | No. A program gets a headless one from [its test](packaging/testing.md). | The same. |
| A GPU | No | No |

- Turn each failure you find by running a program into the smallest [test](packaging/testing.md) that shows it, in the same change.

Outside a check, a built binary runs on a runner in the smoke test of a custom updater only.

- Ubuntu's AppArmor refuses the unprivileged user namespace a `buildFHSEnv` wrapper needs, so `allow-user-namespaces.sh` lifts that limit before any job builds or verifies.
- A smoke test added to a custom updater is proven on a runner, by dispatching the Update workflow once, before the change is called done.

## A package CI cannot build

A package whose closure no public cache holds and no free runner can build, such as a CUDA or ROCm toolchain:

1. Expose it as `flake.packages.<system>`, a real build target, instead of `perSystem.packages`, which `base` would turn into a check.
2. Gate it with `lib.drvEvalCheck`: CI proves the whole build graph evaluates.
3. Build it elsewhere against a project cache, and name that substituter in the repo's README.

`fleet-audit` lists every such package, so a green audit is never read as that build working.

## Memory

- Evaluation and builds share one budget (`within-build-budget.sh`): the Nix daemon and the step's command run in one systemd slice capped at the memory available when the step starts.
- The kernel ends the largest process in the slice, and the runner lives. A hosted runner that ran out of memory would only report that it lost contact, with no log.
- A build the kernel ended is classed `out-of-memory`. `retry-transient.sh` then runs the step again narrower: one build at a time, then one build on one core.
- A run that passed only narrowed leaves a notice naming the width it fit at.
- When a single build on one core is ended too, the run fails and says this runner cannot build it.

## The store cache

- The Nix store of each declared system is kept in the Actions cache, keyed by the system and a hash of `flake.lock` and every `*.nix` file.
- Every build and verify job restores the newest one for its runner.
- Only the Maintenance verify of the weekly refresh saves one, trimmed first: it builds every check of the refreshed lock, which is the store the week's runs restore.
- The reason is [GitHub's cache limit](https://docs.github.com/en/actions/reference/workflows-and-actions/dependency-caching): past it the least recently used cache is evicted without a word, and a saved cache is never overwritten.
- A run restores by the prefix of a key and gets the newest match, so an older cache of the same family is never restored again. The families are one store per system and the Update workflow's failure streak.
- After a refresh, also a failed one, the `caches` job of the Maintenance caller deletes all but the newest of each family. GitHub does not reliably remove a cache left unused for seven days, so nothing else keeps a repo under the limit.
- That job alone holds `actions: write`, which deleting a cache needs. It sits in the caller and not in the Maintenance workflow, because a workflow that asks for a permission its caller does not grant fails before its first job, and a repo with an older caller would lose its refresh.

## Maintenance, step by step

1. `nix flake update`.
2. The flake's `apps.<system>.after-lock-update`, when it declares one. A repo that pins something outside `flake.lock` rewrites it from the new lock there. The app may only rewrite tracked files.
3. `follow-the-standard.sh`: the files a repo derives from the standard it pins, its own workflows' action pins and `docs/OPTIONS.md`.
4. The heal probe of every temporary fix.
5. Every declared system evaluated.
6. A rehearsal of the update on a runner that restores no store, so every pinned source no cache holds is fetched from upstream.
7. Every check built on a runner per declared system.
8. One commit with the lock and everything rewritten with it, pushed only when all of it is green.

- A refresh that changes no input and heals no fix pushes nothing. The rehearsal still runs.
- Where the updater cannot be rehearsed, `fetch-uncached-sources.sh` fetches the pinned sources instead, for the runner's system only.

## When a run fails

- A failed Update or Maintenance run ends red and keeps one open issue, labelled `update-failed` or `maintenance` (`report-failure.sh`).
- The first failing run files it. Every later failing run rewrites its title and body with the days since it opened, and comments only when the failure itself changes.
- The next clean run closes it.
- A failed Update also pushes a recovery branch, named in the issue.
- Once a week the standard's own repo sweeps every consumer (`fleet-watch.yml`) and keeps one issue naming each repo with an open failure issue or a red or missing workflow.
- A private repo past its included Actions minutes cannot report anything: GitHub starts no job. `fleet-audit` names such a run.
- A failed lock refresh moved nixpkgs and the standard together. To see which of them broke a check, build that check with one input held at its old commit: `nix build .#checks.<system>.<name> --override-input std github:Daaboulex/nix-packaging-standard/<commit>`.
- Watch a run with `gh run watch --interval 60`. Its default asks GitHub every three seconds, and a few at once use up the 5000 requests of an hour, after which every `gh` call fails with HTTP 403.

### Failure classes

The step that failed gives the class, and a line of the log may refine it (`classify-build-failure.sh`).

| Class | Means |
|---|---|
| `eval-error` | The flake does not evaluate. |
| `build-error` | A package failed to build. |
| `check-error` | Only checks failed, no package. |
| `updater-error` | The updater itself failed. |
| `runner-error` | A setup step failed. |
| `runner-lost` | A failed job sent no log, so its runner stopped before the job could keep one. The report dispatches the run once more. |
| `transient-infra` | A network, fetch or store race on the runner. Retried with a backoff inside the job's time budget. |
| `out-of-memory` | The kernel ended a build that passed the memory budget. |
| `source-not-found` | A pinned source is gone. The issue names its URL. |
| `upstream-rerelease-hash-mismatch` | A pinned source's content changed under its version. |
| `updater-missed-hash` | In an update, a hash the updater did not rewrite. |
| `compile-error` | A compiler error in the packaged source. |
| `sandbox-download` | The build tried to download inside the sandbox. |
| `setup-hook-error` | A setup hook ended the build with its own message. |
| `nixpkgs-package-drop` | A dependency is marked broken or unsupported in the new nixpkgs. |
| `missing-python-dep`, `requirements-coverage` | A Python requirement is not in the environment. |
| `python-metadata-version-mismatch` | A declared version differs from the wheel's. |
| `substitution-pattern-drift` | A substitution's pattern no longer matches upstream's source. |
| `import-from-derivation` | A check reads a built file at evaluation. |
| `stalled` | A week of transient exits in a row. |
| `unclassified` | A caller named no step. |

The updater's own classes, such as `config-error` and `hash-extraction`, are in [the updater](updater.md).

## Running the same build locally

```bash
bash /path/to/nix-packaging-standard/build-checks.sh x86_64-linux
```

- On a host with binfmt emulation, `nix flake check` treats a foreign system as buildable and builds its checks under emulation. Build for the native system and let each system's runner prove its own.
