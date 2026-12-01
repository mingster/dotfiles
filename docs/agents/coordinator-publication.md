# Coordinator publication

`~/dotfiles/script/coordinator-publication.sh` pushes a branch and opens its PR. The PR owner runs it (or pushes and opens the PR itself) and carries the PR to merge with `ship.sh` (`templates/agent-team/docs/agents/team.md`, Publication).

## Command

```bash
~/dotfiles/script/coordinator-publication.sh \
  --repo owner/name \
  --branch <engineering-branch> \
  --body-file /path/to/pr-body.md \
  [--title "<title>"] \
  [--worktree /path/to/worktree]
```

The worktree must already be checked out on `--branch`. The helper never reads `@{upstream}` or the current branch name without an explicit `--branch`.

## PR body file

- `Closes #N` on its own line when closing an issue (at most one issue per line).
- `## Verification` with exactly three bullets (command or path and observed outcome).
- No `## Test plan` heading and no tool credit (`Generated with Claude Code`, `Generated with Cursor`, `Co-Authored-By:`).
- It must also pass `script/check-pr-body.sh` (the same pr-body-gate review, with the title issue check when `--title` is given), which runs before any push (#1676, #1688).

## Existing pull requests

When an open PR already matches `--branch` and HEAD, the helper reads the remote body before reporting success. If the remote body fails validation, it reconciles the PR with `--body-file` via `gh pr edit` and re-validates; publication never succeeds while a prohibited remote body remains.

## Refusals

Protected branch names (`main`, `master`, `staging`, `production`), `--force`, invalid bodies, and secret env files in the outgoing publish range exit before push or `gh` mutations. After origin URL preflight, a read-only `git fetch --no-tags --refmap= origin refs/heads/main` loads the destination `main` tip into `FETCH_HEAD`; env inspection uses `<FETCH_HEAD-sha>..HEAD` (never a cached `origin/main` tracking ref or a generic `git fetch origin` fallback) so unpublished local `main` commits are included when the fetched tip is older than a stale tracking ref. Non-fast-forward pushes are refused after that fetch when the remote feature tip is known and not an ancestor of HEAD. Secret env files (`.env` and `.env.*` except documented templates such as `.env.example`) are refused when any path touching them appears anywhere in those outgoing commits, including add-then-delete history, merge-resolution-only paths, and non-ASCII path segments; inspection uses raw NUL-delimited paths from `git log --name-only -z --diff-merges=combined` and does not read file contents. Fetch or base discovery failure is fail-closed. Branch names must pass `git check-ref-format --branch` and match the receipt scalar charset (including embedded `+` and `@` when Git-valid) before fetch, push, or receipt write. The worktree `origin` fetch URL (`git remote get-url origin`) and every Git-resolved effective push URL (`git remote get-url --push --all origin`; includes `pushurl`, `insteadOf`, and `pushInsteadOf`) must identify the same GitHub `owner/name` as `--repo` when the URL is GitHub-shaped. All `gh` calls pass `--repo github.com/owner/name` so an inherited `GH_HOST` cannot redirect API operations away from the validated GitHub origin. Resolution errors fail closed. For disposable `file:` or absolute-path fixture remotes with `COORDINATOR_PUBLICATION_FIXTURE_ORIGIN=1`, every resolved push URL must canonicalize to the same path as the fetch URL. Fixture tests export `GIT_ALLOW_PROTOCOL=file` and the git stub refuses fetch/push when any resolved remote URL is not file-local.

## Secops-finops Verdict

`ship.sh` also needs a secops-finops Verdict when a PR touches a money path (the one regex in `script/lib/money-paths.sh`) or when an issue it closes has a line that is exactly `Secops: required`. A qa Verdict alone is refused with `needs secops-finops Verdict at <head12>`. A `Closes #N` line whose issue `gh` cannot read is refused with `cannot read linked issue #N for the secops check`. The check runs in every lane except `--verdict-from`, and `--dry-run` reports it too.

The secops verifier posts its own Verdict, before or after the qa Verdict:

```bash
~/dotfiles/script/post-verdict.sh --repo owner/name --pr N --result PASS --head <40 hex sha> \
  --verifier <dispatch id> --author <builder id> --agent <agent> --model <model> --role secops-finops [--ship]
```

The newest secops Verdict at the current head decides: a PASS counts only when unedited and unminimized with a verifier different from its author, and a later secops FAIL (even edited) beats an older PASS. The linked issue is found from `Closes #N`, `Closes: #N`, `Closes owner/repo#N` and a full issue URL (also `Fixes` and `Resolves`). `--role` takes only `secops-finops` and needs `--agent` and `--model`.

## Retries and resume

Push and `gh pr create` each retry at most three times. A receipt under the worktree git directory records progress with a fixed six-field schema (no shell evaluation on read); writes use a temp file and rename inside the git directory so interruption leaves the last complete receipt. A completed run prints `PUBLISHED <url>`.

## Fixture tests

```bash
bash ~/dotfiles/script/tests/coordinator-publication.test.sh
```

Uses disposable local remotes and a stub `gh`; no real GitHub mutations.
