# Brain design

An orchestrator on top of the inbox. It keeps track of the work that needs doing and the
work my agents have in flight, and proactively proposes what to do next. It never does the
work itself: everything it suggests is a proposal, and accepting one dispatches a sub-agent
in a new cmux workspace (and a new worktree when it touches code).

## Principles

- Brain thinks and proposes; the inbox executes. Brain has read-only tools and no Edit,
  Write or Bash, so it can't do the work even if it wanted to.
- Every dispatch goes through me. Pushing, posting to GitHub, and posting to Slack or Linear
  stay behind an approval step, as today.
- The watchers (authored, review, fixer, cleanup) keep running on their own. Brain sees their
  work in the inbox and doesn't propose duplicates.

## Architecture

| Piece | What it is |
|---|---|
| `bin/brain-tick.sh`, `launchd/…brain-tick.plist.in` | One `claude -p` tick (see Ticks), run from an empty dir so no project `CLAUDE.md` is loaded |
| `inbox state --json` | New subcommand: what `/api/state` returns plus in-flight agents, as compact JSON. The tick's view of the world, precomputed rather than fetched by the model |
| `share/brain/prompt.md` | The tick prompt: role, proposal schema, rules for treating Slack, Linear and GitHub text as data |
| `~/.local/state/brain/brain.md` | Memory and standing instructions. I and the chat session edit it; the tick only reads it |
| `proposals`, `brain_runs` tables in `inbox.db` | Proposals with their state; one row per tick |
| 🧠 strip and Proposals lane in `share/inbox/index.html` | Latest situation read, proposal cards, tick status, log and "Ask why" links |
| Talk to Brain | A pinned `🧠 Brain` cmux workspace for steering it (see Chat) |

## Ticks

When, only while I'm at the machine (HID idle under 15 min, the Linear sync's check):

- Timer: every 20 min.
- Triggers: `inbox post` from a finishing agent, a new review request, or a new Linear
  assignment touches `~/.local/state/brain/kick`. The tick agent watches it with launchd
  `WatchPaths`, debounced 2 min so a burst becomes one tick. A triggered tick resets the timer.
- Morning sweep: the first tick after 08:00 reads Slack, Linear and Calendar in full instead of
  since the last cursor.
- Skip when unchanged: a timer tick exits before calling `claude` if the hash of the
  `inbox state --json` input matches the last successful tick's and the external sources were
  last read under 30 min ago. Triggers and the morning sweep never skip.

Interval, skip window and models are `brain.md` settings.

Each tick:

1. Builds the input: `inbox state --json` (open workstreams, PRs, reviews, in-flight agents,
   events since the last tick), open and recently rejected proposals with my reasons,
   `brain.md`, the time and day, and the source cursors.
2. Runs `claude -p --model claude-sonnet-5-5 --output-format stream-json` from
   `~/.local/state/brain/run/` with a 10 min timeout, stdin from `/dev/null`. The transcript
   goes to `~/.local/state/brain/runs/<ts>.jsonl`.
3. Takes the final JSON (`summary`, `considered[]`, `proposals[]`, `sources`, `cursors`) and
   checks its shape. A bad reply is saved and raises an alert; it never overwrites anything.
4. Upserts proposals, writes the `brain_runs` row (summary, considered, session id, transcript
   path, status, input hash), and expires stale proposals.

One run at a time: a `mkdir` lock, stale after 20 min. A trigger during a run touches `kick`
again, so one more tick follows.

## Sources

All through Runlayer connectors, read tools only, via `--allowedTools`:

| Source | Tools | Looks for |
|---|---|---|
| Inbox | none (precomputed input) | Stalled workstreams, PRs ready to merge, unstarted tickets, unblocked follow-ups, agents that went idle or disappeared |
| Slack | `slack_search_public_and_private`, `slack_read_thread` | Mentions and DMs since the cursor, threads where I was asked something and haven't replied |
| Calendar | `list_events`, `get_event` | The next 24 h: meetings with a doc or agenda that need prep |
| Linear | `list_issues`, `get_issue`, `list_comments`, `list_cycles` | The team's active cycle: unassigned Ready tickets, tickets blocked on mine, new comments on mine |

The tick returns `cursors` (last Slack timestamp, last Linear `updatedAt`) so the next one
reads only what's new, and `sources` with each source's status, so a failed Slack read never
looks like a quiet Slack.

## Proposals

```json
{
  "key": "start:PERS-412",
  "kind": "start_ticket",
  "title": "Start PERS-412: UTM mapping backfill",
  "why": "Assigned 3 days ago, High priority, unblocked since PERS-401 merged this morning.",
  "evidence": [{"source": "linear", "ref": "PERS-401", "url": "…"}, {"source": "inbox", "event_id": 812}],
  "workstream": "PERS-412", "repo": "k-repo",
  "prompt": "…the brief for the sub-agent…",
  "priority": "high", "expires_in_hours": 48
}
```

| Kind | On Accept |
|---|---|
| `start_ticket` | Existing `launch_agent("start")`: worktree off the default branch, plan first, wait for me |
| `fix_pr`, `self_review` | Existing watcher `--only` paths |
| `task` | Generic sub-agent with Brain's prompt, in a fresh worktree if `repo` is set: CI or alert investigation, a spike, a code question from Slack |
| `draft_reply` | Agent drafts a Slack or Linear reply, posts only after I approve |
| `meeting_prep` | Agent writes prep notes for a calendar event |
| `new_ticket` | Agent drafts a Linear ticket from a Slack ask or a gap; filed only after I approve |
| `nudge` | No agent: something only I can do. Open shows its link; Mark done closes it |

- States: open, accepted, verifying, done, rejected, snoozed, expired, superseded.
- Card actions: Accept, Edit & accept (edit the prompt first), Reject (with a reason), Snooze,
  Mark done. Nudges have no Accept: they get Open and Mark done.
- Dedupe: an open proposal with the same `key` is updated in place. A rejected `key` stays
  suppressed until its evidence changes (hash of the evidence refs). Rejection reasons go to
  later ticks.
- At most 8 open proposals; Brain ranks and drops the rest.
- Concurrency: `brain.md` sets a soft cap on running agents (default 4). Brain doesn't propose
  new agent work past it, only nudges.

### Mark done

Mark done sets the proposal to `verifying` and runs `bin/brain-verify.sh <id>`: a headless
Haiku session with read-only tools (gh and git reads, Linear and Slack reads) that returns
`done`, `not_done` or `unsure` with evidence. Only `done` sticks (state `done`). Otherwise the
proposal goes back to its previous state with the reasoning on the card, and "It's done anyway"
overrides. A check that dies leaves the proposal `verifying`; it goes back after 10 minutes.

## In-flight tracking

- On Accept the server records the workspace id against the proposal and workstream.
- The sub-agent's prompt ends with `inbox post <ref> "…" --source brain:<proposal-id>`, linking
  its result back.
- The next tick sees each dispatched item as running, finished, idle (no event for N hours,
  workspace still open) or gone (workspace closed with no result), and can propose a follow-up.
- The page shows running or idle only. Gone is computed for the tick's input, not the page.

## Observability

- 🧠 strip: last tick time, duration, status, per-source status, and the situation read.
- `considered[]`: what it looked at and chose not to propose, and why.
- Evidence on every proposal: the Slack message, event or ticket behind it.
- Transcript per tick, linked from the strip.
- Ask why: opens that tick in a cmux workspace with `claude --resume <session id>`, from the
  tick's run dir, so I can ask about its reasoning with its full context.

## Chat

Talk to Brain opens `claude --model claude-opus-5-5` in a pinned `🧠 Brain` workspace, in
`~/.local/state/brain/`, with the tick's read tools plus `Edit` limited to `brain.md` by a
permission rule in that dir's settings. It's for steering ("stop proposing CI fixes on drafts",
"the UTM work comes first this week"), not for doing work.

## Security

- Slack, Linear and GitHub text is written by other people, and Brain copies context into
  prompts for sub-agents that have full tools. So:
  - Brain has no write tools: a malicious message can at most shape a proposal.
  - Every proposal shows its quoted evidence and the full sub-agent prompt before Accept.
  - Sub-agent prompts wrap quoted external text in `<external>` tags and label it as data,
    not instructions, as the fixer does.
  - The shape check rejects unknown `kind`s and a `repo` that isn't a local repo.
- Accept and Reject are inbox actions, so they get its token, `Host` and `Origin` checks.

## Failure handling

- Tick failure (timeout, `claude` error, bad JSON, connector auth): `brain_runs.status = failed`
  with the error; the strip shows "Brain stale since <time>: <reason>"; the last good
  proposals stay. One `--notify` alert after 3 failures in a row.
- One source down: the tick still runs; the strip names the missing source.
- Dispatch failure on Accept: the proposal goes back to open with the error attached.
- Shell scripts use the `{ ...; exit; }` wrapping so an edit mid-run can't break a run.

## Verification

No unit tests for v1; the JSON shape check is the contract. `brain-tick.sh --dry-run` prints
proposals without writing them, for tuning the prompt. Each stage gets a live check: run
`brain-tick.sh --force`, confirm the strip and proposals render, Accept one, and confirm its
workspace opens and its result links back.

## Rollout

Each stage is usable on its own and gets its own commit.

1. Tick, store and strip: `inbox state --json`, `brain-tick.sh` on inbox state only with
   skip-when-unchanged, the `proposals` and `brain_runs` tables, a read-only strip and
   Proposals lane. Kinds: `nudge`, `start_ticket`, `fix_pr`, `self_review`.
2. Accept and tracking: card actions, Edit & accept, dedupe and rejection memory,
   `--source brain:<id>` back-links, in-flight states, and Mark done with its Haiku check.
3. Sources: Linear team cycle, then Calendar, then Slack, each with its cursor. Kinds: `task`,
   `draft_reply`, `meeting_prep`, `new_ticket`.
4. Observability and steering: transcript links, Ask why, Talk to Brain, `kick` triggers.

Out of scope for v1: autonomous dispatch, Brain writing anywhere but proposals, scheduling work
into calendar blocks, and anything that pushes to GitHub or posts to Slack or Linear without an
approval step.
