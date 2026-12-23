# Changing upstream source

Try in this order, and stop at the first that works.

## 1. Use upstream's own switch

Before writing a patch or a substitution, read upstream for the knob it already ships:

- a build option
- a command-line flag
- an environment variable
- a config key

A package built against nixpkgs-unstable switches off upstream's warnings-as-errors through upstream's option: a new compiler's new warning is not a defect of the package.

## 2. Read what upstream states, never copy it

| Upstream states | The package reads it with |
|---|---|
| A version in `Cargo.toml` | `lib.importTOML` |
| npm dependencies in a lock file | `importNpmLock` |
| Python requirements | `pythonRequirements` in `.github/update.json` |
| The hash of a second derivation | `subpackages` in `.github/update.json` |

- A copied value is correct for one release and wrong from the next.
- A package that overrides a nixpkgs derivation to track a branch does not inherit an edit written against one release's literal text. It passes the tool's own flag that skips the check instead.

## 3. `substituteInPlace --replace-fail`

It fails when its pattern is gone, so it is the first choice for an edit.
Bare `--replace` and `--replace-warn` are refused by `std-no-fail-open`.

## 4. An edit `substituteInPlace` cannot express

An insertion, a line-range rewrite or an `awk` pass through `sed -i` reports nothing.
When upstream renames what it matched, the edit applies to nothing and the package still builds.

Prepend `lib.patchAssertions` and assert after every edit:

```nix
packages.default = pkgs.callPackage ./package.nix {
  inherit (inputs.std.lib) patchAssertions;
};
```

```nix
postPatch = patchAssertions + ''
  sed -i 's/if (getuid()) {/if (false) {/' gui/main.cpp
  landed gui/main.cpp 'if (false) {' "main.cpp: privilege check disabled"
'';
```

| Assertion | Passes when | Use |
|---|---|---|
| `landed FILE TEXT LABEL` | What the edit produces is present. | After every edit |
| `gone FILE TEXT LABEL` | What the edit replaced is absent. | With `present`, since it also passes on a source that never held the text |
| `present FILE TEXT LABEL` | The text is there before the edit. | Before a `gone` |
| `exactly_one FILE ERE LABEL` | An insertion anchor matches once. | Before an insertion, so it cannot land twice |
| `landed_soft FILE TEXT LABEL` | Always; it warns when the text is absent. | An edit that is best-effort on purpose |

Assert the postcondition, not the precondition: a `grep -q` guard before the edit can pass while the edit itself matches nothing.

## What `std-no-fail-open` refuses

In every `.nix` file, in any phase:

- An edit that cannot fail on its own (`sed -i`, `perl -i`, `awk -i inplace`, `--replace-quiet`, a `patch` ending in `|| true`) of a relative path, unless the next command checks it with one of the assertions above or a `grep`.
- Consecutive edits share the check after the last of them.
- A path that starts with a variable, such as `$out` or `"$1"`, is a file the build wrote and is not judged.

What it does not see:

- An edit through a variable, such as `"$f"` in a loop.
- A script read from another file.
- Whether the check covers every edit of a run, or fails the build.

## A patch that stays

A patch carries its own retirement.

- A temporary patch is a [temporary fix](temporary-fixes.md) whose heal predicate is `lib.sourceContainsPatch`: the fix is removed by automation once upstream's source carries the change.
- A permanent edit gets a check that fails the build the day upstream adopts the change, with the step to take in its message.
- An edit with neither is permanent the moment it lands.
