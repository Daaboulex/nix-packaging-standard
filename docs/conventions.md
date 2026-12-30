# Conventions

What every repo on the standard holds to.
Each rule names what enforces it; a rule with no check is read by a person.

## The repository

| Matter | Rule | Enforced by |
|---|---|---|
| Name | A repo that brings someone else's program to Nix is named after the program and ends in `-nix`. Your own software, or a collection of your own, carries its own name without the ending. | A person |
| Branches | `main`, and no other. `testing` is allowed while a release is out and the next one is in work; CI runs on it as on `main`. | `fleet-audit` |
| Update branches | An `update/*` branch whose head is older than 30 days is deleted. | Maintenance |
| Lock without a remote | A clone with no remote gets no Maintenance run, so its lock is refreshed by hand: its nixpkgs is no older than 30 days. | `fleet-audit` |
| Outside pull requests | An accepted one lands so that GitHub shows it as merged, with the contributor as author. | A person |
| Dependabot | A consumer carries no `.github/dependabot.yml`: its callers pin no action, and the actions the standard's workflows pin are bumped here. | `fleet-audit` |
| Issues | GitHub Issues stay enabled, because Update and Maintenance report a failure by filing one. | `fleet-audit` |
| Rule files | `AGENTS.md` and `CONTRIBUTING.md` begin with the standard's text from `heads/` and keep the repo's own rules under `## This project`. | `std-rule-files` |
| Assistant files | `AGENTS.md` is the one tracked file written for an assistant. `CLAUDE.md` and `GEMINI.md` are ignored, and a `CLAUDE.md` tracked at the top of a repo is refused. | `std-rule-files`, `.gitignore` |
| Keys | A file that holds what reads as a key or a token is refused at the commit. | `ripsecrets` |
| Large files | A newly added file over 500 kB is refused at the commit. | `check-added-large-files` |
| Maintainers | An entry of `meta.maintainers` is an attribute set with a `name`, the nixpkgs shape. | `std-meta-maintainers` |

## Where things live

| What | Where |
|---|---|
| Why the repo exists | The first sentence of its README |
| A decision and its reason | The commit body; a decision that shapes the project also gets one short file in `docs/` |
| Open work | One issue per matter, made from the bug, request or task form |
| What was done | The git history |
| How to work in the repo | `CONTRIBUTING.md` |

The issue forms and their six labels (`type/bug`, `type/feature`, `type/task`, `later`, `waiting`, `upstream`) come from the standard: the forms are synced files and `sync-meta.sh` creates the labels.

## Metadata

Description and topics are declared in `.github/update.json` and applied to GitHub by `sync-meta.sh`.
`fleet-audit` fails a repo whose GitHub metadata differs from the file.

| Field | Rule |
|---|---|
| Description | `<Upstream Name> packaged for NixOS - <one clause>`, at most 120 characters. |
| Description, module only | `... Home Manager module - ...` |
| Description, fork | Leads with what the fork adds. |
| Description, own project | Describes the project directly. |
| Description, never | A reference to another repo, or marketing words. |
| Topics | `nix`, `nixos`, `flake`; `nixos-module` or `home-manager` when the repo ships one; then the software's name and a few domain topics. Lowercase, hyphenated. |

## License

- The repo's `LICENSE` is MIT. It licenses the packaging code.
- The packaged software's license is the derivation's `meta.license`, and it must be accurate.
- A proprietary upstream keeps MIT packaging and an unfree `meta.license`.
- Two kinds of repo keep upstream's license in `LICENSE` instead: a fork, which holds upstream's source, and a transcription, such as a module that re-expresses GPL configuration.
- The README's License section names the license the `LICENSE` file holds (`fleet-audit`).
- No check compares `meta.license` with upstream: a module repo has no derivation and an overlay repo inherits its `meta`. A person reads it.

## Commit messages

`check-commit-message` reads every message and says what it refuses in its own words. The shape:

```text
type(scope): summary

Why the change was made.

Test: what ran, or "none, <why>"
Cause: on a fix, what let the defect through
```

- Subject: lowercase after the prefix, at most 72 characters, no full stop.
- Body lines wrap at 72. The `Test:` and `Cause:` lines and a line holding a URL are exempt.
- A message says what changed and why. It does not narrate the work, name where it ran or speak in the first person.
- A message never holds an email address, a path under `/home`, a date standing alone, a network hardware address, a key or token, or an AI trailer.
- A person whose work a commit carries is credited as `Co-authored-by: Name <id+login@users.noreply.github.com>`. Any other address, a bot or a tool there is refused.
- The author and committer address is a GitHub noreply address.

The check runs three times, because a name is kept out before it is public or not at all:

| When | Hook or job | Over |
|---|---|---|
| At the commit | `check-commit-message` | The message being written |
| At the push | `check-pushed-commits` | Every outgoing commit the remote does not hold, which catches a commit made with the hook skipped |
| In CI | `scripts/check-commit-messages-ci.sh` | Every commit of the push or pull request the default branch does not hold |

By hand: `nix run .#std-check-commit-messages -- <base> <head>`.

GitHub holds the CI of a first pull request from outside back until the run is approved.
Run the check by hand over its commits before merging: a contributor's own email address fails it and leaves `main` red.

### Private names

Machine and person names never enter a repository, so no list of them is published.

- The check derives names on the computer where the commit is made: its own host name and the machines in its Nix builders file, whole and in parts of five characters or more.
- `git config std.privateWords <file>` names a file of further words, one per line. A configured file that cannot be read refuses the commit.
- A word is matched in any spelling of its separators.
- A name inside an identifier passes.
- CI derives nothing: a runner knows no private name.
- Words that are not private can be listed in the flake, where they are public:

```nix
pre-commit.settings.hooks.check-commit-message.args = [ "word" ];
```

## The README of a repo

A README documents its own flake and nothing else.

| Rule | Enforced by |
|---|---|
| It has a title and an install section (`## Install`, `## Installation` or `## Quick Start`). | `check-readme-sections` |
| Every relative link in every `.md` file resolves. A file of the same repo is written as a link. | `lychee`, offline |
| Every `nix` code block parses, as an expression or as the body of an attribute set. | `std-nix-blocks-parse` |
| Every `.#attr` it shows is an output of the flake. | `fleet-audit` |
| An open point is a question, never a line about who asks, waits for or confirms something. Fenced blocks and inline code are not read. | `check-no-errands` |
| Options are listed in `docs/OPTIONS.md`, written from the modules, and the README links to it. | `std-option-reference` |

What no tool can judge, and a person reads:

- The page is written for someone who has never seen the repo.
- It answers in this order: what it is and who it is for, whether it works and on what, how to install it, how to use it, what does not work, what to do when it breaks.
- One idea to a paragraph, four sentences at most.
- The proof stays out of the page: a check's name, a measurement, an issue number, the reason for a design. Those go under `docs/` (`DESIGN.md`, `COMPATIBILITY.md`, `DEVELOPMENT.md`), linked from a closing "More" section.
- No history: a page says what is true now. What a release changed lives in its tag message.
- No maintainer attribution and no personal line; links to upstream and the clone URL stay.
- Concrete terms, no hype adjectives, no CI boilerplate, no emoji.
- No section twice, and no marker pair that nothing fills.
- A table that restates the code is generated from it.

The README of `steam-arm64-nix` is the worked example.

### The option reference

A flake that exports a module names it in `perSystem`, under the heading its options are listed under:

```nix
std.option-reference."NixOS module" = ./module.nix;
```

- `nix run .#std-write-option-reference` writes `docs/OPTIONS.md`: every visible option with its description, type and default, and its example unless it is a boolean.
- The README shows the few options a person sets first and links to the file. It carries no option table.
- A default or example that shows a store path or a derivation is refused, because it would change with every lock update. Write it with `lib.literalExpression`.
- An option without a description is refused.
- Maintenance and the fleet roll rewrite the file after the lock moves, so a type nixpkgs words differently cannot leave it behind.
- A flake that names no module gets neither the check nor the app.

## Files written for an assistant

| Rule | Enforced by |
|---|---|
| `AGENTS.md` and `CONTRIBUTING.md` stay at 200 lines or under. | `check-assistant-files` |
| They name no path under `/home` and no email address but a GitHub noreply one. | `check-assistant-files` |

- The README and `docs/` are the one source, for a person and a tool alike.
- `AGENTS.md` holds only what the code cannot show.
- A rule that must hold becomes a hook or a check, never a sentence in that file.
