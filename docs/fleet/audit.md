# Auditing the fleet

`scripts/fleet-audit.sh` is the one verdict on every repo at once.
It joins the checks each repo runs with the conditions no single repo can prove.

```bash
export PKG_REPOS_DIR=/path/to/repos
./scripts/fleet-audit.sh
./scripts/fleet-audit.sh --local
./scripts/fleet-audit.sh --remote
./scripts/fleet-audit.sh ripgrep-nix
```

The options are in the script's header.

## The verdict

| Exit | Verdict | Means |
|---|---|---|
| 0 | Green | Every dimension ran and passed. |
| 1 | Red | A real defect. |
| 2 | | It could not run: usage or environment. |
| 3 | Partial | It ran clean but did not cover everything, and names what it left out. |

- Only a full run is green: `--local`, `--remote` or `--skip-nix` gives partial at best.
- A GitHub call that fails is red.
- Anything that wants certification checks for 0.
- A missing tool, an unreadable file or an ambiguous answer is a failure, never a pass.

## Which repos are audited

| Repo | Audited |
|---|---|
| A directory under `PKG_REPOS_DIR` with a `.github/update.json` | Locally and on GitHub |
| The same, with no git remote | Locally only |
| On GitHub with a `.github/update.json`, not dormant, and no clone | Red: no sync, roll or audit reaches it |
| [Dormant](rest.md), by its `update.json` or archived on GitHub | No: it is named as at rest |
| A repo with no `.github/update.json` | No |

The fleet is what GitHub holds, not what happens to be cloned.

## What it checks in a clone

- The synced files match (`sync.sh --check`).
- GitHub's description, topics and labels match `.github/update.json` (`sync-meta.sh --check`).
- The installed commit hook still points at programs and a config that exist (`scripts/hook-live.sh`).
- No local branch beyond `main` and `testing`, and no remote but `origin`.
- `.github/update.json` holds to the schema, with a known `upstream.type`, a description and at least one topic.
- The first-party duties. See [adopting](../adopt.md#which-kind-of-repo).
- Every system of the standard's set is built or carries a reason. See [adopting](../adopt.md#systems).
- No `.github/dependabot.yml`.
- Every `.#attr` the README shows is an output of the flake.
- The README's License section names the license the `LICENSE` file holds.
- Every temporary fix has its shape, and is named with its reason and its age.
- No overlay returns the flake's own packages. See [overlays](../packaging/overlays.md).
- A custom updater gates on the full check suite.
- Nothing untracked or ignored sits in the clone, at any depth, beside `.devshell/`, the names the baseline `.gitignore` enforces and the ones the repo [declares as generated](../dev-state.md#what-a-tool-must-create-elsewhere), and no worktree sits outside `.devshell/`.
- `nix flake check`.

It also lists each package CI never builds, so green is not read as that build working. This fails nothing.

## Reviewing one repo by hand

Every open issue, failed run and finding gets one class, with its evidence:

| Class | Where it is settled |
|---|---|
| Handled by the standard | Nowhere, it is done. |
| A gap in the standard | Here, so every repo gets it. |
| Upstream | An issue labelled `upstream` in the repo. |
| The repo's own | In the repo. |

## What it checks on GitHub

- Issues are enabled.
- Only `main`, and `testing` for a next release.
- The clone holds what GitHub holds: no local commit GitHub lacks, no local branch behind its namesake. The audit never fetches.
- The lock's `std` input pins the head of the branch it follows.
- No open `update-failed` or `maintenance` issue.
- The latest run that did work of CI, Maintenance and Update on `main` is green. A day a cadence skipped is not a run, and a repo of type `none` has no Update to judge.
- No schedule has been silent for more than three days, and no run was refused at the account's spending limit.
- An open issue from a person that does not carry exactly one type label is named, without failing the audit.

## The weekly watch

`fleet-watch.yml` runs in the standard's own repo once a week and keeps one issue open while any consumer has an open failure issue, a red or missing workflow, a schedule gone silent, or a `std` input that does not follow `release`.
It runs with this repo's token, so it does not see private repos.
