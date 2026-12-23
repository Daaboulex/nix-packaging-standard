# A repo's own keys

A repo whose program reads API keys or tokens at run time declares them with [SecretSpec](https://secretspec.dev) and keeps the values age-encrypted. It is opt-in.

## When it applies

| Secret | Kept by |
|---|---|
| A key or token the repo's own program reads at run time | SecretSpec, this page |
| A secret of a system service | The machine's configuration, for example agenix |
| A secret a workflow reads | The forge's own secret store |

## The switch

```nix
perSystem.std.secretspec = {
  enable = true;
  references = [ "API_KEY" ];
};
```

| With the switch on | |
|---|---|
| The default dev shell | Carries `secretspec` and `age`. A shell of the repo's own adds the two itself. |
| `std-secretspec` | Loads `secretspec.toml` with `secretspec schema`, which reads no secret and no provider. It fails where the tool refuses the file or warns about it, since a field the tool ignores has no effect. |
| `references` | Every secret name the repo's code and config read. `std-secretspec` fails on one the manifest does not declare. |
| The hooks | The whitespace hooks and the spell check leave every `*.age` file as it is. |

- `references` is a list the repo computes from its own source of truth, so a renamed secret fails the check instead of the program.
- The switch covers the dev shell. A packaged program gets `secretspec` and `age` on its own `PATH` from its wrapper.

## The files

| File | Tracked | Holds |
|---|---|---|
| `secretspec.toml` | Yes | Every secret's name and description. No value. |
| The vault, a `*.age` file | Yes | The values, as one age-encrypted file. |
| The recipients file | Yes | One public key per line: who can decrypt the vault. |
| The identity | Never | The private key. It lives outside the repo, in the user's config folder. |

The provider that ties them together is one URI, set by the program or by the user, never with a value in it:

```text
age://<vault>?identity=<identity file>&recipients-file=<recipients file>
```

- Every write encrypts the whole vault again, to the recipients file as it is at that moment.
- A recipient can decrypt every secret in the vault, not single entries.
- A vault cannot be encrypted to post-quantum and classic keys at once.

## Post-quantum keys

- `age-keygen` writes a post-quantum identity, and `age` reads it natively.
- SecretSpec reads post-quantum keys through `age-plugin-pq`, which the `age` package ships. It does not read the native identity form.
- So the identity is converted once to the plugin form, and both tools read that file:

```bash
age-plugin-pq -identity -o plugin-identity.txt identity.txt
```

## The reason

- SecretSpec asks for a reason before it hands out a secret to a process it takes for an AI agent. `require_reason = true` under `[project]` asks every caller.
- The reason is given as `--reason` or `SECRETSPEC_REASON`.
- Each read is written to the user's audit log with the name and the reason, never the value. The log is set in the user's own config, so a repo cannot turn it off.
- The detection of an agent is a heuristic. A program that reads secrets for the user passes its own command as the reason on every read.

## What it does not protect

- Any process running as the user can read what the user can: the identity file, and a secret once it is in a process's environment.
- Encryption at rest has no forward secrecy. Whoever later obtains an identity can decrypt every old vault that still exists in the git history or a backup, so a leaked identity means new keys and new secrets.
- The reason is a record, not an approval. Nothing waits for a person.
