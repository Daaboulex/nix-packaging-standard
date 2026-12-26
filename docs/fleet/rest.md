# Resting a repo

A repo kept only for reference is put to rest. It stays a consumer, and nothing runs for it or counts it until it is woken.

## Put a repo to rest

Add the reason to its `.github/update.json` and push:

```json
{
  "package": "example",
  "upstream": { "type": "none" },
  "dormant": "kept for reference"
}
```

- The reason is free text and must not be empty.
- A repo archived on GitHub is dormant too, with no field.
- Archive a repo only after a table states what it still adds over nixpkgs.
- A clone with no remote rests by the field alone.

## What rests

| Part | With a dormant repo |
|---|---|
| A scheduled Update or Maintenance run | Ends at its gate with a notice, as on a day the cadence skips. |
| An Update or Maintenance run a person dispatches | Runs. |
| CI on a push or a pull request | Runs. |
| `scripts/fleet-roll.sh` | Names it `rest` and counts it as dormant. |
| `sync.sh` | Skips it. |
| `scripts/fleet-audit.sh` | Names it under "at rest" and audits nothing of it. |
| `scripts/release.sh` | Leaves it out of the fleet check and lists it in the tag message. |
| The weekly watch | Lists it as dormant, not as red or missing. |

- `scripts/fleet-repos.sh` is the one list of the fleet: it prints every consumer as `active` or `dormant` with the reason, and each script above reads it.
- `scripts/fleet-repos.sh --local` asks GitHub nothing and goes by the field alone.
- A dormant repo keeps its pin and its synced files as they were, so it falls behind the standard until it is woken.

## Wake a repo

1. Remove `dormant` from `.github/update.json` and commit.
2. Roll it to the current release: `scripts/fleet-roll.sh --execute --notes notes.md <repo>`.
3. Check its workflows in the Actions tab. GitHub stops the schedules of a public repo after 60 days without activity, and they must be enabled again there.
