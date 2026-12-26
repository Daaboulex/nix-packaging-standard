# Shell in packages, modules and workflows

## Errors stay visible

No package, module or activation step hides a failure.

| Shape that hides a failure | Write instead |
|---|---|
| `cmd \|\| true` | Test for the case that may have nothing to do (`[ -e ... ]`) and fail on anything else. |
| `cmd 2>/dev/null` in front of a failure | Let the error print. |
| An empty `except` | Catch the one error that is expected. |
| `ls "$out"/lib/*.so` in a build | `[ -e "$out/lib/foo.so" ]`, or read what `find` prints. The build shell sets `nullglob`, so a pattern without a match vanishes and `ls` succeeds. |

- `std-no-fail-open` refuses the shapes `lib.failOpenPatterns` lists and prints the bad and the good form of each.
- A line marked `std:fail-open-ok: <reason>` is exempt from those.
- No check refuses `|| true` and `2>/dev/null` in general: `update.sh` still holds them, and a custom updater may. A person reads for them.

## Pipelines that stop early under `pipefail`

- `grep -q` exits on its first match and `head -n` stops reading as early.
- The pipe closes, the producer takes SIGPIPE, and under `set -o pipefail` the pipeline reports failure.
- A successful match then reads as a failed test, and the wrong branch is taken.

Capture first, then match a here-string:

```bash
out=$(producer)
if grep -q PATTERN <<<"$out"; then
```

- The capture must not swallow the producer's failure: `$(producer || true)` turns an error into an empty value that reads as no match.
- `writeShellApplication` always sets `pipefail`, so every shell string inside a Nix file is in scope.
- In a workflow, a step with `shell: bash` runs under `bash -eo pipefail`. A step with no `shell:` runs under `bash -e` alone, so a step that pipes sets `pipefail` itself.

`check-shell-pipelines` reads every tracked `*.sh`, `*.nix` and workflow file.

| Line | Verdict |
|---|---|
| Ends in `\|\| true` | Accepted: its status is discarded either way. |
| Carries `pipefail-safe` | Accepted as a deliberate exception. |
