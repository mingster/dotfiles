# Persistent Memory Protocol: active_run.md

Handoffs, compaction checkpoints, and decision logs follow `.agents/skills/poteto-mode/playbooks/pause-safely.md`, `.agents/skills/poteto-mode/playbooks/session-pickup.md`, and `show-me-your-work` (`~/.cache/agent-team/<project>/decisions.tsv`). Keep one ephemeral `active_run.md` in the worktree root for multi-slice units (write once before editing, update on blockers/handoff, delete after merge).

```markdown
# Active Run: <task>
- Scope: <verifiable goal>; Allowed files; Out of scope.
- Verify: `<unit test cmd>`; `~/dotfiles/script/heavy-gate.sh --measure -- bunx tsc --noEmit`; `bunx biome check <edited files>` (edited files only).
- Status: <active step, last command + output, decisions>.
- Strikes: <n>/3 (halt at strike 3 per `AGENTS.md`, Token budget).
- Turn checkpoint: <n>/10 (snapshot every 10 turns; pause only on strike 3 or `team.md`, Owner pauses).
```

Rules: specs live in `intent.md`/`spec.md`, not `active_run.md`; never write `.env` secrets or keys (`[Omitted/Configured via Env]`); re-read `active_run.md` on turn 1 after compaction/reset.
