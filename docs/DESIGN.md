# Design

The decisions that shape the standard, each with its reason. What a part does is on its own page.

| Decision | Reason |
|---|---|
| A rule is a check, and a check has a case that fails. | A rule in prose is forgotten. A check that never failed proves nothing. |
| A page says only what the code cannot. | A count, a version or a restated message goes stale the day the code moves. |
| Consumers follow the `release` branch, never `main` and never a tag. | `main` is where the standard is developed. A tag pin never moves, so a fix never reaches the repo. `release` moves only to a commit that passed CI and the fleet check. |
| Workflows and scripts are fetched at the workflow's commit, not copied into repos. | One fix reaches every repo on its next run, and a script and its workflow are always one version. |
| `update.sh` runs from the standard the repo's lock pins. | It writes files the pinned `lib` reads, so the two must be one version. |
| A repo carries only the files GitHub or a tool must find in the repo itself. | Callers, issue forms and rule files cannot be fetched at run time. A check holds each to its source, so a copy cannot drift. |
| Updates are declared in one JSON file and applied by one updater. | One place to fix a fault for every repo, one exit-code contract, one set of failure classes. |
| A verified change is pushed straight to the default branch. | The commit that was built on every system is the commit that lands. A pull request would add a merge nobody reviews. |
| A failure is one issue that is rewritten, and a clean run closes it. | An issue per run buries the first one. An open issue then always means a failure that still stands. |
| Declared is built: every system a flake declares is built by CI. | A system that is listed and never built reads as supported and is not. |
| Every package is also a check. | `nix flake check` and CI then build the same set, and nothing is proven in one place only. |
| A divergence from nixpkgs is a file that removes itself. | A fix kept after upstream fixed the fault hides the next fault under it. |
| A dev shell writes one ignored folder and never the home directory. | A clone can be deleted whole, and two clones never share state. |
| An exception is a baseline entry that may only shrink. | A rule can start strict in a repo that already breaks it, and the debt cannot grow. |
| A repo that cannot be built in CI is proven to evaluate and is named as unbuilt. | A green run must never read as a build that did not happen. |
| A repo at rest says so in its own `update.json`, and one script lists the fleet. | The state travels with the clone, also one with no remote, and sits in git with its reason. Scripts that each decide the fleet for themselves can disagree. |
| A program is run in a machine or a session that nixpkgs tests itself. | nixpkgs keeps its test driver and its desktop tests working. A harness of our own would have to follow every desktop alone. |
| Where a runner has no KVM, a test machine runs on an emulated processor and not as a container. | nixpkgs' driver starts a container in seconds. But every machine that runs `nix flake check` then needs `auto-allocate-uids`, an experimental Nix setting. An emulated machine takes about four minutes, has a kernel of its own and runs everywhere. |
| A program is confined from outside, by jail.nix. | Wine, Proton and an FHS environment are no boundary. jail.nix takes binds that are only known at launch and lets a container start inside. nixpak and nix-bwrapper do not do both. |
