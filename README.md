# automations

My macOS launchd automations: the daily morning brief and end-of-day report, and
the PR watchers. Each one opens a Claude session in a cmux workspace.

| Agent | Runs | Script |
|---|---|---|
| `daily-rhythm-watcher` | every 10 min, when I'm at the machine: morning brief from 08:00 and end-of-day report from 16:30 on weekdays; PRISM weekly update from 09:30 on Fridays (drafts it, posts to the thread only after I approve). The morning brief also picks 1-3 overnight agent tasks, drafts their prompts and plans a "Queue overnight agents" block that ends by 16:45 (I queue them myself; the brief is read-only). Also opens the 📥 Inbox workspace once per cmux launch | `bin/daily-rhythm-watcher.sh` → `bin/daily-brief-session.sh` |
| `pr-authored-watcher` | every 5 min | `bin/pr-authored-watcher.sh` |
| `pr-review-watcher` | every 5 min | `bin/pr-review-watcher.sh` |
| `pr-fixer-watcher` | every 5 min | `bin/pr-fixer-watcher.sh` |
| `pr-cleanup-watcher` | every 15 min: files workspaces into collapsible sidebar groups by type (📝 Self-review, 👀 Reviews, 🔧 Fixer, 🎫 Tickets; see `share/pr-watchers/workspace-groups`); when a PR is merged or closed, closes its 📝/👀/🔧 workspaces and removes the fixer worktree and `fix/pr-<num>` branch (keeps a worktree with unpushed or uncommitted work, and skips the workspace I'm in) | `bin/pr-cleanup-watcher.sh` |
| `inbox-server` | always (launchd `KeepAlive`): the inbox on http://localhost:8765, polling GitHub every 2 min. `inbox open` focuses its pinned 📥 Inbox workspace in cmux; `daily-rhythm-watcher` runs it once per cmux launch (within 10 min of starting cmux). Design in `docs/plans/2026-11-27-inbox-design.md` | `bin/inbox-server.py`, `bin/inbox` |
| `inbox-linear-sync` | every 30 min when I'm at the machine: exports my assigned open Linear issues for the inbox, straight from the Runlayer Linear connector through `bin/runlayer.py` (no Claude session). The inbox also uses it to fetch a ticket's full description when I open its page | `bin/inbox-linear-sync.sh` |
| `brain-tick` | every 20 min when I'm at the machine, skipped when the inbox hasn't changed: Brain, a headless Claude session with no tools, reads the inbox and proposes what to do next, shown in the inbox's 🧠 strip and Proposals lane. It never does the work itself. Accepting, rejecting, snoozing and marking done are buttons on the proposal cards; marking done is checked first by `bin/brain-verify.sh`, a read-only Haiku session (transcripts in `~/.local/state/brain/runs`, log in `~/.local/state/inbox/brain-verify.log`). Tick transcripts are in `~/.local/state/brain/runs`, its standing instructions in `~/.local/state/brain/brain.md`. Design in `docs/plans/2026-12-02-brain-design.md` | `bin/brain-tick.sh` |
| `automations-sync` | whenever this repo changes | `install.sh --sync` |

## Launching prompts from the morning brief

The brief has a **Morning prompts** section (quick, shovel-ready work to start now) and an
**Overnight queue** (long-running exploratory work). Each prompt is a card with an editable prompt
box. Tick the ones you want and press **Launch selected**: the inbox server opens each in its own
cmux workspace (🌅 Morning prompts / 🌙 Overnight groups), in a fresh worktree
(`~/.local/share/inbox/worktrees/brief-<repo>-<id>`, branch `brief/<id>`, off the card's branch),
with a footer that forbids posting, merging and editing GitHub, Linear and Slack. Overnight prompts commit locally only. A morning prompt marked simple (`data-push`) may also push to the card's own PR branch (`conordowling/` or `conor/` only; `--force-with-lease` only after a rebase) when its checks pass. Cards without a repo
run in `~/Klaviyo/Repos` with no worktree and write findings only.

- The inbox has a **🌅 Briefs** page (button in the header, `#page=briefs`): a list of the briefs on disk with prompt and launch counts, and the chosen brief shown in place. Launches are remembered in `~/.local/state/inbox/brief-launches.json`, so a card stays marked as launched after a reload.
- `brief-open` opens the brief through `http://localhost:8765/brief/<date>.html` when the inbox is up,
  which serves the file same-origin with the action token. Opened as a plain file, the launch buttons
  are off and only **Copy selected** works.
- Set `INBOX_OVERNIGHT_CLAUDE_FLAGS` / `INBOX_MORNING_CLAUDE_FLAGS` in the inbox-server's environment to
  pass flags to `claude` (e.g. `--permission-mode acceptEdits`). Unset, the sessions use your normal
  permission prompts, so an unattended overnight run can stall on the first command it isn't allowed.
- After editing `bin/inbox-server.py`, restart it: `launchctl kickstart -k gui/$(id -u)/com.conordowling.inbox-server`.

## Install

```sh
git clone <this repo> ~/repos/automations   # any location works
~/repos/automations/install.sh
```

Needs `git`, `gh` (logged in), `jq`, `claude`, GNU `coreutils` and the cmux app. The Claude
sessions use the Runlayer Linear, Slack and Google Calendar connectors on my
claude.ai account. The scripts expect work repos under `~/Klaviyo/Repos`.

`brain-tick.sh` and `brain-verify.sh` time out their Claude sessions with `gtimeout`, which
macOS doesn't ship. Install it with `brew install coreutils`. Without it every Brain tick
fails with `gtimeout: command not found` (see `~/.local/state/brain/tick.log`).

### cmux socket access

The agents are started by launchd, outside cmux, and talk to it over its control socket. cmux's
default socket mode, `cmuxOnly`, refuses them ("only processes started inside cmux can connect"),
so no workspace opens and the watchers log `cmux not reachable`. In cmux, open **Settings >
Automation** and set the socket control mode to **Automation** (or set
`automation.socketControlMode` to `"automation"` in `~/.config/cmux/cmux.json`). Check it from
launchd's side with `launchctl submit -l t -o /tmp/t.txt -- cmux ping`; it should print `PONG`.
Run it again after a cmux update, which can reset the setting.

Automation mode lets any process running as me drive cmux without a password. For stricter
access, use **Password** mode instead and store the password in the Keychain, where the scripts
look for it: `security add-generic-password -a "$USER" -s cmux-socket -w`.

The inbox calls the Runlayer Linear connector directly, with no Claude session, through
`bin/runlayer.py`. Sign in to it once with `runlayer.py login`. That opens the browser, keeps
the token in the macOS Keychain (`inbox-runlayer`), and refreshes it on its own. If the sign-in
ever lapses, the inbox header says so; run `runlayer.py login` again.

## How edits go live

- `bin/*` and `share/**` are symlinked into `~/.local/bin` and `~/.local/share`,
  so an edit is live on the agent's next run.
- `launchd/*.plist.in` are templates (`__HOME__`, `__REPO__`). launchd only reads
  a plist when it's loaded, so the `automations-sync` agent watches the repo and
  reruns `install.sh --sync`. That re-renders the plists and reloads just the
  agents that changed. It also links new files and unloads or unlinks anything
  deleted from the repo. This includes changes from `git pull`.
- Sync activity is logged to `~/.local/state/automations/sync.log`.

Adding an agent: drop `launchd/<label>.plist.in` (and its script in `bin/`) into
the repo. It loads within a few seconds.

Runtime state (stamps, logs, generated briefs) stays outside the repo, in
`~/.local/state`, `~/.local/share/pr-fixer-watcher/worktrees`, `~/morning-briefs` and `~/eod-reports`.
