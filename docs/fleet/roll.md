# Rolling a release into the fleet

A roll makes every consumer adopt the head of `release` now, instead of at its next lock refresh.
It is needed after a release that changes what consumers carry. See [releasing](release.md#after-the-release).

```bash
export PKG_REPOS_DIR=/path/to/repos
scripts/fleet-roll.sh
scripts/fleet-roll.sh --execute --notes roll-notes.md
```

Without `--execute` it is a dry run: each repo is bumped, synced and verified, then restored.
`scripts/fleet-roll.sh --help` lists every option.

The notes file is the body of the commit each repo gets, so it follows the [commit rules](../conventions.md#commit-messages).
The roll checks it against the commit hook before it touches a repo.
A release's notes are written for the tag and need not fit a commit.

## What a roll does to one repo

1. Sets its `std` input to follow the release branch and moves its lock to that commit.
2. Copies the synced files from that same commit, never from the working tree of the standard.
3. Rewrites what the repo derives from the standard (`follow-the-standard.sh`).
4. Installs the hook set of the adopted release.
5. Builds every check for this host's system (`build-checks.sh`). A repo with no output for this host is evaluated on every declared system instead, and its build is left to its CI.
6. Commits and pushes.

- A failure at any step restores the repo and counts as failed. A roll never goes past one.
- A dirty clone, or one out of step with its remote, is a failure. `--sync` fast-forwards a clone that is clean and strictly behind.
- A repo that already follows the release head and is in sync is left alone.

## Which repos a roll reaches

| Repo | Rolled |
|---|---|
| A directory under `PKG_REPOS_DIR` with a `.github/update.json` | Yes |
| The same, with no git remote | Locally, and pushed nowhere |
| [Dormant](rest.md), by its `update.json` or archived on GitHub | No: it is named as at rest |
| Named on the command line | Only those |
| Prepared on `testing` | With `--branch testing`, where that branch is checked out |

## A roll left to run unattended

`--build-on-ci` evaluates every declared system here and leaves the build to each repo's CI on the push.
A repo with no output for this host always takes that path.

## `sync.sh` alone

`sync.sh` does step 2 without the rest:

```bash
./sync.sh
./sync.sh ripgrep-nix
./sync.sh --check
```

- It writes each synced file and deletes each retired copy.
- It writes a missing `AGENTS.md` or `CONTRIBUTING.md`, rewrites only what stands above `## This project` in an existing one, and fails on one with no such heading.
- `--check` reports what differs, changes nothing and exits 1 when anything does. It is the comparison `std-conformance`, `std-no-retired-copies` and `std-rule-files` make.
