# Releasing the standard

`main` is where the standard is developed. Consumers follow `release`, which moves only through `scripts/release.sh`.

```bash
export PKG_REPOS_DIR=/path/to/repos
scripts/release.sh v3.0.1 --notes notes.md --dry-run
scripts/release.sh v3.0.1 --notes notes.md
```

`scripts/release.sh --help` lists every option.

## What a release needs

`release.sh` refuses unless all of these hold:

- The tree is clean, on `main`, and pushed.
- The standard's own CI passed on GitHub for that commit.
- The version is newer than every tag.
- A notes file says what the release changes. It is written for a person and opens the tag message, so `git show <tag>` is the record of a release.
- `release` fast-forwards to the commit.
- A dry run of the push passes the push hooks.
- The fleet check passes for every consumer not named with `--skip`.

## The fleet check

For each consumer:

1. It is cloned at its `origin/main`, or its `HEAD` when it has no remote.
2. The clone is rolled to the candidate: the pin and the synced files.
3. Every system it declares is evaluated with `std` overridden to the candidate.
4. Of the checks whose derivation changed, those the standard defines are built, on every system this host or its builders can build. `flake-modules/standard-checks.nix` marks them.
5. Every other changed check is evaluated only.

- A check whose derivation did not change cannot change its result, so only changed ones count.
- A release never builds a consumer's own package: a synced file changes the source of every consumer that builds from its whole tree, and with it every package check.
- The tag message records how many consumers passed, how many changed checks were built and evaluated per system, and every consumer left out.
- One failing consumer refuses the release.
- A check that needs a new field of `update.json` warns in one release and refuses in the next, because a consumer can state the field only once its pin knows it.
- A [dormant](rest.md) consumer is named and left out, and the tag message lists it.

## After the release

| The release changed | What reaches the fleet, and when |
|---|---|
| A workflow or a script the workflows run | Every repo, on its next run. |
| `lib`, a check, a hook or `update.sh` | Each repo, when its lock next moves. |
| A synced file, `synced-files.json`, a file under `heads/` or the baseline `.gitignore` | Nothing until a roll: each repo's next lock refresh fails `std-conformance`, `std-rule-files` or `std-devstate`. `release.sh` names the [roll](roll.md) to run. |
| The Update workflow or a script it runs | Every repo at its next Update. It has no canary here, so `release.sh` names the dispatch to run on one consumer first. |

CI and Maintenance do have a canary: this repo's own CI calls `package-ci.yml` from the same commit on every push, and its own Maintenance calls the local `package-maintenance.yml`.

## Trying a workflow before the release

1. On a branch of the standard, write `github.ref_name` for `github.event.repository.default_branch` in the workflows, so that a run writes to the branch it was started on.
2. On a branch of one consumer, add a workflow that calls them at that branch of the standard.
3. Read the runs, and delete both branches.

## Action pins

- The reusable workflows pin every action by commit, and dependabot bumps them here.
- Dependabot reads `.github/workflows` only, so a pin in `callers/*.yml` is moved by hand as part of a release.
- `move-action-pins.sh` moves the pins a consumer's own workflows hold to the ones the standard pins, in the change that moves its lock.
