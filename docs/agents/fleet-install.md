# Fleet install

Read this before changing `script/lib/node-modules-store.sh`, the install step of `script/worktree-setup.sh`,
`script/worker-startup.sh`, `script/remote-heavy.sh` or `script/prune-node-versions.sh`, or before cleaning a host's store.

## Node versions

The daily wrap-up (`script/wrap-up.sh --daily`) calls `script/prune-node-versions.sh`, which removes asdf node versions that no project needs (#2215 decision 2A).

The keep set is the union of:

- every pinned `nodejs` version in `.tool-versions` of each repo wrap-up visits, each live worktree of those repos, and `~/.tool-versions`;
- the highest installed version below each pin (the previous pin);
- any version a running process uses (found by its path under `installs/nodejs/<version>/`).

Every other installed version is removed with `asdf uninstall nodejs <version>`. The daily round log lists each version as `node: keep ...`, `node: uninstalled ...` or `node: [dry-run] would uninstall ...`. A removed version comes back with `asdf install nodejs <version>`.

Safe by design:

- No asdf on PATH, or no pin found in any project: the step prints `skipped` and wrap-up does not fail.
- Only asdf versions are touched. A system or brew node is never removed.
- `--dry-run` lists what would go. `--keep-set` prints the kept versions, for the toolchain report.

## The shared node_modules store

### What it does

Every worktree of a project used to run its own `bun install`, which cost minutes and gigabytes per worktree. Now each
package folder (the repo root, or one folder down such as `web/`) is installed once per dependency key into a shared
store entry, and each worktree's `node_modules` is a copy on write clone of that entry.

| Part | Value |
|------|-------|
| Store root | `NODE_MODULES_STORE`, default `~/.node-modules-store` (one per host) |
| Entry | `<store>/<project>/<key>/`, with the packages in `<key>/node_modules` |
| Project | repo name, plus the package folder (`myrepo-web`) |
| Key | hash of `bun.lock` (or `bun.lockb`) plus the hash of `prisma/schema.prisma` when present |
| Worktree copy | `<package folder>/node_modules`, a clone of the entry with a `.node-modules-store-key` stamp (`<project>/<key>`) |

The clone is `cp -c` on macOS and `cp --reflink=always` on Linux: it shares the entry's disk blocks until a file
changes, so it costs seconds and little disk. Where the filesystem cannot clone, the helper says so and makes a full
copy. It is never a hard link, because a write through a hard link would change every worktree.

Why not a symbolic link: Turbopack's `next build` cannot resolve packages through a `node_modules` link that points
outside the project, so every production build failed. A clone is a real folder inside the project.

The entry also holds a copy of the project's files (tracked and untracked, not ignored), so the install and its
postinstall run in a full project.

### When it clones

| Caller | Behaviour |
|--------|-----------|
| `worktree-setup.sh` (new worktree) | clones into each package folder that has no `node_modules`. A real folder stays |
| `worker-startup.sh --host-check` | clones into each fleet repo package folder; when its lockfile changed since the last check, a real folder also moves aside |
| `worker-startup.sh --run` (local) | clones again when the worktree's lockfile or schema moved to a new key |
| `remote-heavy.sh` | the helper text is sent ahead of the remote script; a legacy real folder stays while its `.remote-heavy-lock-sha` stamp still matches |

A clone whose stamp matches the key is left alone. A clone of another key, or a symbolic link from the first version
of the store, is replaced; an old clone moves to `retired/`. A real folder with no stamp is the worker's own and stays
unless the caller saw its lockfile change. A package folder with no bun lockfile is skipped with a note.

After a new clone the project's own `postinstall` runs in the package folder (with a placeholder `DATABASE_URL` when
none is set), so generated code such as the Prisma client sits beside the worktree's sources. A failed postinstall
removes the clone it just made (never the entry), so the next run tries again.

### Build, lock and failure

The first caller for a key takes the lock `<store>/<project>/.lock-<key>` (a folder with the builder's pid). It copies
the project into `<store>/<project>/.tmp-<key>.XXXXXX`, runs `bun install --frozen-lockfile` there, and renames the
folder to `<key>` only when the install succeeded. Other callers wait, then clone. A lock whose pid is dead is taken
over. A failed install prints the last 20 lines, removes its temp folder, clones nothing and exits non zero.

### Read only entries, and adding a package

After the build the entry's package folders are made read only (files keep their mode, because tools such as
`prisma generate` copy files out and must overwrite those copies later). Top level dot folders other than `.bin`
(`.prisma`, `.cache`) stay writable. The worktree's clone is made writable, so `bun add <pkg>` in a worktree works as
usual and changes only that worktree. The next worker startup sees the new lockfile and clones the new key's entry,
moving the changed clone to `retired/`.

### Git

`node_modules` must not show in `git status`. When the project's own ignore rule does not cover it, the helper appends
`/<folder>/node_modules` to the repo's shared `info/exclude`, once.

### Cleaning up (owner only)

Nothing deletes store entries or retired folders automatically. Unused entries are only reported.

- An old clone or real `node_modules` moves to `<store>/retired/<project>-<timestamp>.XXXXXX/node_modules`.
- To remove an entry or a retired folder, make it writable first: `chmod -R u+w <path> && rm -rf <path>`.
- Remove an entry only when no worktree uses it: `find <worktrees> -maxdepth 3 -name .node-modules-store-key -path '*/node_modules/*' -exec cat {} +`.
