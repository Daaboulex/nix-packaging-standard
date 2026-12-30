# When a package is done

A package is done when all seven questions have a yes that comes from evidence, not from the repo's own text.
The checks answer what a program can answer. A person answers the rest once, and again when upstream publishes a new major version.

| Question | What a check holds | What a person does |
|---|---|---|
| Claims: does each stated limit, requirement and workaround name its reason, and does the reason hold today? | A [temporary fix](temporary-fixes.md) is removed once upstream carries it. | Take each workaround out once and run the checks. It stays only when something fails, and the failure is the reason. |
| Switched off: does each disabled test, patch, pin and left-out system still have its reason? | `platforms` in `update.json` names the reason for each system. `std-update-json` refuses a setting nothing reads. | Build once with the test on, the patch out or the pin released. |
| Reason to exist: does the repo add something nixpkgs lacks? | `std-nixpkgs-overlap` asks for one line per package nixpkgs also has. | Check that the line is true, and say it in the README's first lines. A repo with nothing left to add is [put to rest](../fleet/rest.md). |
| Current: is this upstream's latest version? | The Update run. A repository upstream moved fails it as `upstream-moved`. | For a repo of type `none` or `custom`, compare with upstream by hand. A source beside the main one is a [flake input](../updater.md#a-second-source). |
| Works: does it run on every system it names? | CI on each system, [`versionCheckHook`](testing.md#a-program-that-starts) in the package, the repo's own [tests of the running program](testing.md), and `std-module-options`: every option is evaluated turned on. | Run what needs a device on that device, and say in the README which one it was. |
| Whole: does the program find everything it looks for on a machine that has only this package? | [`runtimeLookups`](../lib.md#what-a-program-asks-for) names each command and library it asked for and did not get; for a GUI, `guiStartsBare` does with `absent`. | Compare with what upstream installs and what other distributions depend on: optional build features, `optdepends`, udev rules, D-Bus and systemd files, completions, man pages, and the `Exec` and `MimeType` lines of the desktop file. |
| Docs: does everything the README names exist? | `std-option-reference`, `std-nix-blocks-parse` and the link check. | Run each command the pages show, and read each sentence against the code. |

- A finding is fixed in its repo, or becomes an issue there when it cannot be fixed at once.
- A finding seen in two repos becomes a check here, with a fixture that fails.

## A module that configures a running program

Evaluating such a module proves nothing about the program: the commands it runs or the requests it sends can be ones the program dropped long ago.
Hold it to the packaged program itself:

- Give every command the module can generate to the packaged client, with every option set: [`commandsParse`](../lib.md#the-commands-a-module-generates).
- Where the daemon starts inside a build, start it, apply the configuration and read the result back. Applying it again must change nothing.
- Where the program publishes a description of its interface, hold the requests to the one in the packaged source.
- When the repo also exports a running configuration, read the export with the module: a field the module does not take is a field a user loses.
