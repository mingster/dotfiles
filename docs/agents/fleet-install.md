# Fleet install: the shared node_modules store

Read this before changing `script/lib/node-modules-store.sh`, the install step of `script/worktree-setup.sh`,
`script/worker-startup.sh` or `script/remote-heavy.sh`, or before cleaning a host's store.

## What it does

Every worktree of a project used to run its own `bun install`, which cost minutes and gigabytes per worktree. Now each
package folder (the repo root, or one folder down such as `web/`) gets a `node_modules` that is a symbolic link to one
shared store entry per dependency key.

| Part | Value |
|------|-------|
| Store root | `NODE_MODULES_STORE`, default `~/.node-modules-store` (one per host) |
| Entry | `<store>/<project>/<key>/`, with the packages in `<key>/node_modules` |
| Project | repo name, plus the package folder (`myrepo-web`) |
| Key | hash of `bun.lock` (or `bun.lockb`) plus the hash of `prisma/schema.prisma` when present |
| Worktree link | `<package folder>/node_modules -> <store>/<project>/<key>/node_modules` |

Node resolves a package through its real path, so the entry folder must be named `node_modules`. The entry also holds a
copy of the project's files (tracked and untracked, not ignored). Links that a postinstall writes inside
`node_modules` (for example `.prisma/client -> ../../prisma/generated/client`) therefore resolve inside the entry.

## When it links

| Caller | Behaviour |
|--------|-----------|
| `worktree-setup.sh` (new worktree) | links each package folder that has no `node_modules`. A real folder stays |
| `worker-startup.sh --host-check` | links each fleet repo package folder; when its lockfile changed since the last check, a real folder also moves aside |
| `worker-startup.sh --run` (local) | relinks the worker's worktree when its lockfile or schema moved to a new key |
| `remote-heavy.sh` | the helper text is sent ahead of the remote script; a legacy real folder stays while its `.remote-heavy-lock-sha` stamp still matches |

A package folder with no bun lockfile is skipped with a note. After a new link the project's own `postinstall` runs in
the package folder (with a placeholder `DATABASE_URL` when none is set), so generated code such as the Prisma client
sits beside the worktree's sources. A failed postinstall removes the new link (never the entry), so the next run tries
again.

## Build, lock and failure

The first caller for a key takes the lock `<store>/<project>/.lock-<key>` (a folder with the builder's pid). It copies
the project into `<store>/<project>/.tmp-<key>.XXXXXX`, runs `bun install --frozen-lockfile` there, and renames the
folder to `<key>` only when the install succeeded. Other callers wait, then link. A lock whose pid is dead is taken
over. A failed install prints the last 20 lines, removes its temp folder, links nothing and exits non zero.

## Read only entries, and adding a package

After the build the package folders are made read only (files keep their mode, because tools such as `prisma generate` copy files out and must overwrite those copies later). Top level dot folders other than `.bin` (`.prisma`, `.cache`) stay
writable for postinstall steps. A plain `bun add` through the link therefore fails with `EACCES` and changes nothing,
so one worktree can never change a sibling's packages. To add a package in a worktree:

```bash
bun add <pkg> --lockfile-only     # changes package.json and bun.lock only
bash -c '. ~/dotfiles/script/lib/node-modules-store.sh && nm_store_link .'   # links the new key's entry
```

The next worker startup relinks it as well.

## Git

The link must not show in `git status`. When the project's own ignore rule does not cover it (a `node_modules/`
rule with a slash does not match a link), the helper appends `/<folder>/node_modules` to the repo's shared
`info/exclude`, once.

## Cleaning up (owner only)

Nothing deletes store entries or retired folders automatically. Unused entries are only reported.

- An old real `node_modules` that was relinked moves to `<store>/retired/<project>-<timestamp>-<pid>`.
- To remove an entry or a retired folder, make it writable first: `chmod -R u+w <path> && rm -rf <path>`.
- Remove an entry only when no worktree links to it: `find <worktrees> -maxdepth 3 -name node_modules -type l -exec readlink {} +`.
