[繁體中文](README.zh-TW.md)

# Dotfiles and AI agent team

> [!NOTE]
> This is a personal development environment and multi-agent engineering harness, kept public for reference. You are welcome to fork it and adapt it freely. External pull requests, issues and support requests are not actively solicited.

## What this is

This repository does two things:

1. **Sets up a computer for software work.** One command installs the tools, settings and editor setup on macOS, Arch Linux or Debian.
2. **Runs a team of AI agents.** It holds the roles, rules, scripts and skills that let a small team of AI agents build and ship software for any project, with a person stepping in only for the decisions that matter.

## Who it is for

* **Newcomers** who want to know what this repo does before reading code.
* **Project owners** who want AI agents to take care of the day to day building, testing and releasing.
* **Developers** who want the same machine setup on every computer.

## The agent team in everyday words

Think of a small software company where every employee is an AI agent:

* **The owner** (a person) sets direction and makes the few calls only a person should make, such as prices or going live.
* **The coordinator** acts like a manager. It reads the to do list, hands out work and answers questions, so the owner is not interrupted.
* **Builders** each take one task, work on their own copy of the code so they never get in each other's way, and hand back a finished change.
* **Reviewers** check every change. A reviewer always uses a different AI model from the one that wrote the change, so no one grades their own work.
* **Release and test roles** put the newest version on a test site every day and check it the way a user would. One of them, the **muggle**, plays an ordinary first-day customer who never sees the code.

The team has ten roles:

| Role | Everyday job |
| --- | --- |
| `elon` | The coordinator: the owner's only contact, sets priorities and hands out work |
| `architect-pm` | The planner: turns a request into a clear design and small tasks. Always a different AI model from the coordinator, so they do not share a blind spot |
| `fullstack-dev` | The builder: makes one change with its own tests and sees it through to the merge |
| `qa-sdet` | The tester: gives the pass or fail on a change, runs the test scripts and confirms what the muggle found |
| `secops-finops` | The security and money checker |
| `release-manager` | Puts versions on the test site and the live site |
| `ux-uat` | The designer: clickable mockups and design review before anything is built |
| `muggle` | The ordinary person: uses the finished app on a real screen, blind to the code, and says what was confusing |
| `sales-marketing` | Positioning, public prices and marketing copy, store listings |
| `support-csm` | Sorts customer messages and drafts replies the owner approves |

The agents run inside [Orca](https://github.com/stablyai/orca), a desktop app that starts them, shows them side by side and lets them message each other. Work is tracked as GitHub issues and pull requests.

## Goal

An agent team, run inside Orca, that follows the [Matt Pocock](https://github.com/mattpocock/skills) and [pstack](https://github.com/cursor/plugins/tree/main/pstack) skills and their design. Each role does its job by the shortest path, with the highest chance of success and as few bugs as possible.

* **Orca first:** Orca starts every agent and runs every schedule. One 5 minute Orca job (fleet watch) starts builders, reviewers and fixers. GitHub Actions runs only the automatic checks and one cold code review.
* **Skills first:** the Matt Pocock and pstack skills are the base process, used as they are. The team changes them only when it must, and records why.
* **Measured results:** half of all tasks go from start to merge in 60 minutes or less, checks fail on the first try 15% of the time or less, 2% or less of merged changes are reopened or need a hotfix, and no top priority (P0) bug reaches production in a month. A weekly audit measures these numbers.
* **Independent review:** no role reviews its own work. Every change gets a cold review and a pass or fail from a reviewer of a different AI model family. Small changes (only docs or tests, or a task sized small) merge on the cold review alone, with a weekly spot check of the docs and tests ones.
* **AI usage gate:** every way of starting an agent passes one gate, which refuses when a provider is near its weekly limit. With no recent reading it refuses (Antigravity is the one exception). When a provider runs out, the work moves to the next one (Claude, then Antigravity, then Grok) on the same branch. Limits on how busy each computer may get still apply.
* **Wrap-up:** when a change merges, its agent stops, its copy of the code and its branches are deleted, and its terminals close. A cleanup runs twice a day, at 10:00 and 22:00, on every computer to catch anything missed. Unmerged work is never deleted.
* **Daily staging:** every day at 19:00 Taiwan time, when the test site is behind, the newest version goes to the test site (staging). Automatic tests and a check of the changed pages at phone size run right after. Every page gets checked once a week.
* **Gate, Walk, Audit:** scripts check that nothing is broken, then a muggle checks that a real person can finish the job. Confirmed confusion on a changed screen holds the release. See [How changes are tested](#how-changes-are-tested).
* **Production:** a change reaches the live site only after staging tests pass. While the live site holds only test data, a full regression run must pass first. Once a real store is live, nothing goes to production without the owner's go. Production always takes a backup first.
* **Owner's time:** the owner decides only money rules and prices, spending and contracts, customer messages, deleting data for good, going to production once a real store is live, and one look at a new feature or page. The coordinator decides the rest and writes the decision down.

### Targets

| Measure | Target |
| --- | --- |
| Start to merge, median | 60 minutes or less |
| Checks fail on first pass | 15% or less |
| Reopened or hotfix | 2% or less |
| P0 reaching production | 0 per month |
| Ready to worker start | 15 minutes |
| Build | 40 minutes |
| Checks | 10 minutes |
| Review | 10 minutes |
| Daily staging tests | 15 minutes |

Missing data reads as unknown, never zero.

## How one task flows

```mermaid
flowchart TD
    Req["Request from the owner or the coordinator"] --> Intake["Intake: the planner asks questions until it is clear"]
    Intake --> Design["Design, features only: one document, one owner approval"]
    Intake & Design --> Ready["Issue is ready: it says what done means"]
    Ready --> Build["Builder: makes the change with its own tests, opens a pull request"]
    Build --> Checks["Automatic checks and cold review"]
    Checks --> Verdict["Pass or fail from a reviewer of another model family"]
    Verdict -->|"Fix needed"| Build
    Verdict --> Ship["Merge, then read it back"]
    Ship --> Wrap["Wrap-up: the agent stops, its copy and branches are deleted"]
    Ship --> Staging["Test site: daily at 19:00, automatic tests, and a muggle walk when screens changed"]
    Staging --> Gates["Gates: regression and walk pass, owner's go once a real store is live"] --> Prod["Production: backup, deploy, quick check"]
```

1. Someone writes an issue that says what "done" looks like.
2. The coordinator starts one builder on it, in its own copy of the code.
3. The builder makes the change, tests it and opens a pull request.
4. Automatic checks and a cold review run. Then a reviewer from a different model family gives a pass or fail (small changes skip this second step).
5. On a pass, the change merges and the builder cleans up after itself.
6. Each evening the newest version goes to the test site and gets tested. Production follows once the gates above are met.

## How changes are tested

Three tests, each with its own question:

* **Gate: is it broken?** Scripts run on every change, and a full regression run follows every test site update.
* **Walk: can a real person finish the job?** After each update that changes a screen, a muggle uses the app on a phone simulator or in a browser. The tester confirms each finding, then posts pass or hold. The full walk runs every week and before a major or app store release.
* **Audit: is this part too hard for a first-day user?** On demand, two muggles on different AI models try the same area on real simulators. It starts only when the scripts for that area are green, and it ends in one decision for the owner.

```mermaid
flowchart TD
    Change["Builder opens a change"] --> Gate["Gate: automatic checks, cold review, pass or fail"]
    Gate -->|"Fail"| Change
    Gate -->|"Pass"| Site["Merge, then the test site"]
    Site --> Reg["Full regression run"]
    Site --> Walk["Walk: a muggle uses the changed screens, blind to the code"]
    Walk --> Conf{"Confirmed confusion or failure?"}
    Conf -->|"Yes: HOLD"| Change
    Conf -->|"No: PASS, the rest is reported as warnings"| Both{"Regression and Walk both green?"}
    Reg --> Both
    Both -->|"No"| Change
    Both -->|"Yes"| Prod["Production, with the owner's go once a real store is live"]
    Ask["Audit on demand"] --> Area{"Area Gate: do the scripts for this area pass?"}
    Area -->|"No: stop and fix first"| Change
    Area -->|"Yes"| Two["Two muggles on different AI models, real simulators"]
    Two --> Owner["One owner decision, then new tasks"]
    Owner --> Change
```

The full flowchart, with every role, status and stop rule, is in [Pipeline gates](docs/agents/pipeline-gates.md#testing-process-gate-walk-audit).

## How the team checks itself

The team also tests its own machinery, so a broken rule is caught before it slows the work.

* **Self-regression suite:** `script/check-pipeline-regression.sh` runs on every change to this repo, offline, and stops the change if any of eight rules breaks:
  1. A change with an incomplete description is sent back.
  2. Passing checks start one review, never two.
  3. The strong review comes from a different AI model family than the builder.
  4. A failed change goes back to its builder, and a hold ends when the reason is gone.
  5. A task queue below 15 is reported.
  6. A long queue never uses up the time needed to start workers.
  7. A refill that got stuck clears itself after 10 minutes.
  8. The team size follows the real load of each computer, and two starved rounds in a row send an urgent alert.
* **Daily brief:** `script/self-regression-daily-brief.py` reports each day how full the team is, how many tasks are ready, and what slows the work.
* **Auto scaling:** The goal is to fill every free seat. With `"auto"`, the number of workers follows the free processor and memory room on each computer, so a quiet computer takes more work and a busy one takes less.
* **Task supply:** At least 15 tasks that touch different files should be ready at any time (`ready-for-agent`). Below that, the product manager agent sorts the open tasks, joins small ones on the same files, and refills the queue up to 24.
* **Cross-model verification:** One AI model family builds and a different one reviews and verifies, so no model approves its own work.

Details are in [Pipeline SLA and self-regression](docs/agents/pipeline-sla.md).

## Get started

On a brand new Mac, `git` does not work until the Command Line Tools are installed. Install them first, then clone:

```bash
xcode-select --install   # click Install in the dialog, wait for it to finish
git --version            # prints a version once the tools are in place
mkdir -p ~/GitHub && cd ~/GitHub
git clone https://github.com/mingster/dotfiles.git && cd dotfiles
```

Clone to `~/GitHub/dotfiles`, not `~/dotfiles`: `install.sh` makes `~/dotfiles` a link to the clone and stops if `~/dotfiles` is a real folder.

### Desktop Mac (your own computer)

Arch Linux still bootstraps with `sh install.sh`, using a headless agent team only setup (see [arch/README.md](arch/README.md)). Debian and Ubuntu bootstrap with `sh install.sh` as well, using a headless agent team only setup (see [debian/README.md](debian/README.md)):

```bash
sh install.sh
```

`install.sh` is safe to run again. It skips what is already installed and backs up any file it would replace.

### Fleet computer (macOS server or worker)

A Mac that runs agents for the team (a worker host or the coordinator) uses the server installer instead. It installs only what the agent team needs, keeps the Mac awake, and turns on Remote Login, Screen Sharing and File Sharing. It asks for the `sudo` password once at the start and never asks a yes or no question. Do not run plain `sh install.sh` on a fleet computer: that is the desktop installer (desktop apps, `softwareupdate`, an interactive `gh auth login`). The server installer links `~/dotfiles` to the clone and runs `agent-team.sh machine` itself. It also installs `lazygit` and links the `lazygit` and `starship` config from the repo:

```bash
cd ~/GitHub/dotfiles
bash mac/install_mac_server.sh --dry-run   # shows what it would do
bash mac/install_mac_server.sh
```

`sh install.sh --server` (or `DOTFILES_MAC_SERVER=1 sh install.sh`) runs the server installer too, then the Claude Code, Cursor, Orca, Antigravity and Grok setups, and skips the desktop apps (Claude Desktop, Obsidian, VS Code, Zed).

Then follow [Fleet host setup](docs/agents/fleet-host-setup.md) from Step 2 in order: sign ins and Orca pairing, then the System Settings steps a script cannot do, then SSH keys, repo registration and the first live test.

To give a project its own agent team, run `script/agent-team.sh project /path/to/project --project-name <name>`. The [technical overview](docs/technical-overview.md#adopt-the-team-in-a-project) walks through the rest.

To set up the Android SDK on an agent host (without Android Studio), run the opt-in setup script. It requires asdf to be installed first (run `script/install_asdf.sh` if not already done):

```bash
bash ~/dotfiles/script/setup-android-sdk.sh
```

Pass `--help` for all options, including `--check` (read-only verification), `--no-emulator` (build or adb-only hosts), and `--create-avd <name>` (create an emulator image).

## Read more

* [Technical overview](docs/technical-overview.md): setup options, fleet and load, team files, tools, engineering workflow, shared skills and the repository layout.
* [iOS and iPadOS UI standards](docs/standards/ios-ui-standards.md) and [Android UI standards](docs/standards/android-ui-standards.md): shared SwiftUI and Jetpack Compose (mobile and TV) fail criteria, visual review gates (`Design Parity: PASS/FAIL`), Play Store compliance, and standalone ratcheting linters (`script/check-ios-ui-standards.sh`, `script/check-android-ui-standards.sh`).
* [Fleet host setup guide](docs/agents/fleet-host-setup.md): automated CLI setup (`mac/install_mac_server.sh`), read-only host check (`script/check-fleet-host.sh`), and the human GUI checklist for macOS and Linux fleet machines.
* [Agent team reference](docs/agents/team-reference.md): every role, rule, target and tool in full.
* [Pipeline gates](docs/agents/pipeline-gates.md): every check between a change and production, with the Gate, Walk and Audit flowchart.
* [Coordinator operations](docs/agents/coordinator-operations.md) and [Agent team architecture](docs/agents/agent-team-architecture.md): how the coordinator runs the team.
* [RELEASE-NOTES.md](RELEASE-NOTES.md): what changed each week, in plain language.
* [CHANGELOG.md](CHANGELOG.md): the full technical list of changes.
