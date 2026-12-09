# nsecret

Run on Rocky with Python 3.12 and the distro's `python3-cryptography` package. From the infrastructure checkout:

```sh
install -D -m 0755 tools/nsecret/nsecret.py ~/.local/bin/nsecret
```

The operator runs interactive commands in their own terminal and types secrets and the master passphrase at the hidden prompts. Agents can prepare commands and batch plans using only names, paths, and destination keys. Avoid inspecting the resulting environment files or Kubernetes Secret data in agent sessions.

## Initialize and store values

```sh
nsecret init
nsecret add DOCKERHUB_TOKEN
nsecret generate GHA_CI_PASSWORD --length 32 --alphabet urlsafe
nsecret list
nsecret verify DOCKERHUB_TOKEN
```

Use a master passphrase of at least 12 characters. The key pair and encrypted envelopes live in `$NSECRET_HOME`, defaulting to `~/.local/share/nsecret`. The directory is mode 0700 and files are mode 0600. Back up the encrypted store and keep the passphrase separately. Adding or generating values needs only the public key. Each envelope uses ephemeral P-384 (secp384r1) ECDH, HKDF-SHA256, and AES-256-GCM authenticated against the secret name. Version 2 stores the ephemeral key as an uncompressed X9.62 point. Existing X25519 stores require the previous executable in a non-FIPS environment to recover their values. Initialize a new store for P-384.

Use `--force` to replace a value or `nsecret remove NAME` to remove one from the store. Removing a stored value does not revoke it or remove it from any destination. `verify` displays only `ok` and the character count.

To store a generated token without displaying it, run the pipeline from your own workstation terminal. The Rocky account needs `~/.local/bin` on its noninteractive SSH PATH for this example.

```sh
gh api --method POST repos/israel2403/identity-service/actions/runners/registration-token --jq .token \
  | ssh rocky nsecret add RUNNER_TOKEN --stdin
```

The stdin mode takes UTF-8 and strips one trailing newline. Getpass commands require a terminal that supports hidden input. For remote injection, open an interactive SSH session to Rocky first.

## Inject into Compose, Kubernetes, or GitHub Actions

```sh
nsecret inject DOCKERHUB_TOKEN --env-file /opt/nahuatl-ci/docker/.env --var DOCKERHUB_TOKEN
nsecret inject DUCKDNS_TOKEN --env-file ~/.config/duckdns/env --var DUCKDNS_TOKEN
nsecret inject IDENTITY_SECURITY_PASSWORD --k8s-secret identity-staging/identity-app --key security-password
nsecret inject JENKINS_API_TOKEN --github-secret israel2403/identity-service:JENKINS_API_TOKEN
nsecret inject STAGING_JENKINS_API_TOKEN --github-secret israel2403/identity-service:STAGING_JENKINS_API_TOKEN --github-env staging
```

The env-file target updates a single variable using Compose dotenv syntax and refuses values with line breaks. Its parent directory must already exist. Kubernetes injection uses the current kubectl context and sends the value through stdin. It creates the Secret if needed or merge-patches the specified key. The caller needs permission to get, create, and patch Secrets as applicable.

GitHub injection uses the authenticated `gh` CLI and sends the value through stdin. The caller needs permission to set the repository or environment Actions secret.

A batch plan is a JSON array with one entry per destination. It contains names and destinations only. Relative file paths are resolved from the current working directory. Kubernetes entries can specify a `kubectl` executable path. GitHub entries can specify a `gh` executable path and a `github_env` environment.

```json
[
  {"name": "DOCKERHUB_TOKEN", "env_file": "/opt/nahuatl-ci/docker/.env", "var": "DOCKERHUB_TOKEN"},
  {"name": "DUCKDNS_TOKEN", "env_file": "~/.config/duckdns/env", "var": "DUCKDNS_TOKEN"},
  {"name": "STAGING_JENKINS_API_TOKEN", "github_secret": "israel2403/identity-service:STAGING_JENKINS_API_TOKEN", "github_env": "staging"}
]
```

Run `nsecret inject-batch plan.json` and enter the passphrase once. The tool decrypts all requested names first, then writes the destinations in order. If a destination fails, earlier writes remain in place. A batch can be retried once the problem is corrected.

Exit status is 0 for success, 1 for command, validation, or I/O errors, and 2 for decryption failures. Run the unit tests with `cd tools/nsecret && python3 -m unittest`.
