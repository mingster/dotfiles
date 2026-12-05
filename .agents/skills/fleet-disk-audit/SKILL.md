---
name: fleet-disk-audit
description: Read only disk space audit of the fleet hosts. Use when a LOW_DISK alert fires, a "toolchain: free disk" issue opens, or the owner asks to audit fleet disk space. Reports what takes space and prints commands for the owner. Never deletes.
---

# Fleet disk audit

Read only. This skill inspects and reports. It never deletes, moves or thins anything. Every command below only reads.

Run it when `LOW_DISK` fires, when a `toolchain: free disk under 50 GB on <host>` issue opens, or when the owner asks. Background on what the weekly cleanup already covers: `docs/agents/fleet-install.md`, sections "Weekly cache cleanup" and "The shared node_modules store".

## Rules

- Type each hostname literally in the command. No shell variables in an `ssh` line.
- Read only commands: `df`, `du`, `ls`, `tmutil listlocalsnapshots`, `xcrun simctl runtime list`. No `rm`, no `thinlocalsnapshots`, no `simctl delete`.
- Report sizes per host in one table. Name the biggest three items.
- The owner decides every removal. Print the command, never run it.

## Hosts

macOS: `blueDevil`, `miniu`. Linux: `niteking` (Arch). Skip a host that does not answer and say so.

## Steps for each macOS host

Shown for `blueDevil`. Repeat with `miniu`.

```bash
ssh blueDevil 'df -h /'
ssh blueDevil 'du -sh ~/.node-modules-store 2>/dev/null'
ssh blueDevil 'du -sh ~/Library/Developer/Xcode/DerivedData 2>/dev/null'
ssh blueDevil 'du -sh ~/Library/Developer/CoreSimulator/Devices 2>/dev/null'
ssh blueDevil 'xcrun simctl runtime list'
ssh blueDevil 'du -sh ~/Library/Caches 2>/dev/null'
ssh blueDevil 'tmutil listlocalsnapshots /'
```

## Steps for the Linux host

```bash
ssh niteking 'df -h /'
ssh niteking 'du -sh ~/.node-modules-store 2>/dev/null'
ssh niteking 'du -sh ~/.cache/yay 2>/dev/null'
ssh niteking 'du -sh ~/.cache 2>/dev/null'
```

## Time Machine local snapshots (owner decision C1)

Count the lines `tmutil listlocalsnapshots /` prints per host and report the count. Then print this exact command for the owner to run by hand on that host:

```bash
tmutil thinlocalsnapshots / 100000000000 4
```

Never run it. Never delete a snapshot automatically.

## Protected paths

Never delete these without explicit owner confirmation, and never suggest them as a first choice:

- `~/bin2`
- `~/backup`
- `~/MEGA`
- `~/.Trash`
- `~/Downloads`
- `Claude/vm_bundles` (under `~/Library/Application Support`)
- `Cursor/User` (under `~/Library/Application Support`)
- any active worktree (see `orca worktree list`)

## Report

One table: host, free space on `/`, then the size of each item above. Below it, a short list of safe candidates (for example old DerivedData, unused simulator runtimes, a large `yay` cache) with the exact command the owner would run. Mark each candidate "owner runs this".
