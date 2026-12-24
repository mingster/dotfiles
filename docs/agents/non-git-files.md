# Non-Git File Standard

Owner approved the 4-tier non-git file standard on 2026-12-20 so files outside git do not drift silently across fleet Macs.

Never commit private hostnames, project names, or secret values to this public repo. Real hosts and paths live in a gitignored local manifest (`script/non-git-manifest.local.json`) or the private state repo (`~/agent-state/non-git-manifest.json`). Copy `script/non-git-manifest.example.json` as the starting point.

## The four tiers

| Tier | Name | Examples | Mode | Canonical source | Sync command | Drift check |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | Secret gate | `/opt/secrets-gate/folder` | `0700` (root owned) | Coordinator host | `bash script/secrets-sync.sh` (via `sudo -n /opt/secrets-gate/secrets-gate sync`) | Directory presence and mode metadata only |
| 2 | Owner signing keys and local envs | `.p8`, `.p12`, `.jks`, `play-publisher.json`, `.env*` | `0600` (owner only) | Coordinator host | Manual owner transfer (for example `script/secrets-pack.sh` and `script/secrets-unpack.sh`) | Presence, owner, mode (`0600`), and SHA-256 hash comparison (never contents) |
| 3 | Large uncommitted assets | `fileServer/` subdirectories (excluding `secrets/`), including `fileServer/support/` and `fileServer/sales/` | `0755` (dirs) | Coordinator host (bot host for `support/` and `sales/`) | `bash script/sync-fileserver.sh` (`rsync -a --exclude=.DS_Store --exclude=secrets/`, or `rsync -rtum` for bidirectional entries) | Presence, mode, and directory digest hash comparison excluding `.DS_Store` and `secrets/` |
| 4 | Ephemeral runtime state | Caches, logs, sockets, locks, PID files, scratch outputs | Unenforced | Local host only | Never synced | Skipped |

### Tier 1: Secret gate (`/opt/secrets-gate/`)

Root owns `/opt/secrets-gate/folder` at mode `0700`. Agent workers cannot read inside it. `docs/agents/credential-folder.md` covers the full root gate design, forced SSH command, sudoers rules, and owner setup steps. `script/secrets-sync.sh` mirrors this folder from the coordinator host to receiver hosts. `script/check-non-git-drift.sh` checks only directory presence and `0700` mode metadata and never tries to read inside it.

### Tier 2: Owner signing keys and local envs

Files such as `.p8`, `.p12`, `.jks`, `play-publisher.json`, and `.env*` belong to the owner user at mode `0600`. They are never synced by `rsync` and never read by agents. `script/check-non-git-drift.sh` catches missing files, wrong ownership (such as `root:staff` on a `.p8` file), overly permissive modes (such as `0644`), and SHA-256 hash drift across target hosts without printing file contents.

To move Tier 2 files between Macs, the owner uses `script/secrets-pack.sh` and `script/secrets-unpack.sh` (AES-256 encrypted image with a prompted passphrase) or another owner-controlled channel, then sets mode `0600` and owner to the local user.

### Tier 3: Large uncommitted assets (`fileServer/`)

Shared binary assets and generated media under `fileServer/` (screenshots, previews, galleries, design outputs) stay outside git and outside the secret gate. `script/sync-fileserver.sh` syncs Tier 3 entries from the coordinator host to target fleet Macs with `rsync -a --exclude=.DS_Store --exclude=secrets/`.

Safety boundaries enforced by `script/sync-fileserver.sh`:
- Always excludes `.DS_Store` and `secrets/`.
- Refuses any entry whose path or resolved symlink target lies inside `secrets/` or `/opt/secrets-gate/`.
- Refuses paths containing `..` segments or shell metacharacters.
- Validates target hostnames before calling `ssh` or `rsync`.

#### Central bot folders (`fileServer/support/` and `fileServer/sales/`)

Owner decision (2026-12-24): the support bot saves its files in `fileServer/support/` and the sales bot in `fileServer/sales/`. Both folders live centrally on the bot host, sync across the fleet, and are never committed to git. List both in the project's `.gitignore`. Without that line a file can be committed by mistake, and `script/fleet-pull.sh` deletes it on an agent host, because it runs `git clean -fd` there.

In the manifest, each folder is a Tier 3 `rsync` entry with the bot host as `source_host`, the other fleet hosts as `targets`, and `"bidirectional": true`. `script/sync-fileserver.sh` then uses `rsync -rtum`:

- On the bot host it pulls from every target, then pushes to every target. One run brings all reachable hosts level.
- On a target host it pushes to the bot host, then pulls from it. The other targets get those files on the next run on the bot host.
- On any other host it prints `skip <label>`.
- The copy with the newer modification time wins. Nothing is ever deleted, so a file removed on one host comes back on the next sync. To remove a file, remove it on every host.
- Besides `.DS_Store` and `secrets/`, it never copies a file or folder named like `.env*`, `*secret*`, `*credential*`, `*token*`, `*.key` or `*.pem`, in upper or lower case. Symlinks inside the folder are not copied. The drift check does not know these name rules, so such a file on one host shows as digest drift.
- A host without the project checkout (the folder above `fileServer/`) is skipped. Creating the folder there would block a later `git clone`.
- The path must be a directory, start with `/` or `~/`, and use only letters, digits, `.`, `_`, `-` and `/`. A path on the other host that resolves inside `secrets/` or `/opt/secrets-gate/` is refused.

`script/fleet-pull.sh` runs this sync, without blocking, for the host it is started on. Started on a target host, it brings only that host and the bot host level. To reach every host, run it (or `script/sync-fileserver.sh`) on the bot host.

#### Automatic sales asset sync

Owner addendum (2026-12-20): `fileServer/sales/` (all Sales bot generated assets, screenshots, previews, and galleries) always syncs automatically from its source host to every fleet Mac inside `script/fleet-pull.sh`. The source host is the bot host when the manifest has the central bot entries above, and the coordinator host when no manifest exists.

- When a non-git manifest exists, `script/fleet-pull.sh` invokes `script/sync-fileserver.sh --non-blocking --config <manifest>` after repo pulls complete.
- When no manifest exists yet, if `coordinator.conf` identifies the current host as the coordinator and a configured repo ends in `/fileServer` with a `sales/` subdirectory, `script/fleet-pull.sh` generates a temporary Tier 3 manifest for that `sales/` directory and calls `script/sync-fileserver.sh --non-blocking`.
- Offline target hosts log a warning and do not fail the pull.
- `secrets/` and `/opt/secrets-gate/` are never synced.

### Tier 4: Ephemeral runtime state

Caches, logs, temp directories, locks, PID files, and local build outputs live strictly on each host. They are never synced and are skipped by drift checks.

## Manifest schema

`script/non-git-manifest.example.json` defines the schema. Top-level object contains `version` (`1`) and `entries` (array of entry objects). Each entry has:

| Field | Type | Description |
| --- | --- | --- |
| `tier` | integer | `1`, `2`, `3`, or `4` |
| `label` | string | Short unique identifier used in logs and JSON output |
| `path` | string | File or directory path (leading `~` expands on each host) |
| `source_host` | string | Hostname holding the canonical copy (or `local`) |
| `targets` | array | Target SSH hostnames to compare or sync |
| `mode` | string | Expected octal mode (for example `"0700"`, `"0600"`, `"0755"`, or `""` for Tier 4) |
| `exclude` | array | Exclude patterns for Tier 3 directory digest and `rsync` |
| `sync_mode` | string | `"secrets-gate"`, `"manual"`, `"rsync"`, or `"none"` |
| `bidirectional` | boolean | Optional, Tier 3 `rsync` entries only. `true` merges both ways between `source_host` and `targets`. Default `false` copies one way from `source_host` |

Config resolution order for both `script/check-non-git-drift.sh` and `script/sync-fileserver.sh`:
1. `--config FILE`
2. `$NON_GIT_MANIFEST`
3. `${AGENT_STATE_DIR:-$HOME/agent-state}/non-git-manifest.json`
4. `script/non-git-manifest.local.json`
5. `script/non-git-manifest.json`

## Commands

Check drift locally (presence, owner, and mode only, no SSH):

```bash
bash script/check-non-git-drift.sh --local-only
```

Check drift across all target hosts (presence, owner, mode, and SHA-256 digest):

```bash
bash script/check-non-git-drift.sh --config ~/agent-state/non-git-manifest.json
```

Emit machine-readable JSON for automation or dashboards:

```bash
bash script/check-non-git-drift.sh --json
```

Preview Tier 3 `fileServer/` sync without contacting target hosts:

```bash
bash script/sync-fileserver.sh --dry-run
```

Run Tier 3 `fileServer/` sync from the source host (or from a target host, for bidirectional entries):

```bash
bash script/sync-fileserver.sh --config ~/agent-state/non-git-manifest.json
```

Run non-blocking sync (warn and continue when a target host is offline):

```bash
bash script/sync-fileserver.sh --non-blocking --config ~/agent-state/non-git-manifest.json
```

## Security rules

- Drift checks inspect only metadata (`stat`) and SHA-256 digests (`shasum -a 256` or `sha256sum`). They never print file contents.
- Never bypass `script/secrets-gate.sh` root sudoers boundaries for Tier 1 files.
- Never add `secrets/` or `/opt/secrets-gate/` to a Tier 3 `rsync` entry. `script/sync-fileserver.sh` refuses them before calling `rsync`.
- Verify changes with `bash script/check-non-git-drift.test.sh`, `bash script/sync-fileserver.test.sh`, and `bash script/shellcheck-dotfiles.sh`.
