#!/bin/bash
# One Brain tick (docs/plans/2026-12-02-brain-design.md): read the inbox state, ask Claude
# (with no tools) what should happen next, and write its proposals to the inbox. Skipped
# while I'm away, and when the inbox hasn't changed since a recent tick, unless --force.
#   brain-tick.sh [--force] [--dry-run]   --dry-run prints the checked reply, writes nothing
# Read to the end before running, so editing this file mid-run can't break the run.
{
set -u
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
DIR="$HOME/.local/state/brain"
RUN="$DIR/run"     # an empty working dir, so no project CLAUDE.md is loaded; Ask why resumes here
RUNS="$DIR/runs"
# Overridable to try a worktree's copy against a scratch INBOX_DB.
SERVER=${BRAIN_SERVER:-$HOME/.local/bin/inbox-server.py}
SHARE=${BRAIN_SHARE:-$HOME/.local/share/brain}
DB=${INBOX_DB:-$HOME/.local/state/inbox/inbox.db}
mkdir -p "$RUN" "$RUNS"
FORCE=""; DRY=""
for a in "$@"; do case $a in --force) FORCE=1 ;; --dry-run) DRY=1 ;; esac; done

log() { echo "$(date '+%F %T') $*"; }
setting() { sed -nE "s/^- $1: *([0-9]+).*/\1/p" "$DIR/brain.md" | head -1; }

[ -f "$DIR/brain.md" ] || cp "$SHARE/brain.default.md" "$DIR/brain.md"

if [ -z "$FORCE" ]; then
  idle=$(ioreg -c IOHIDSystem | awk '/HIDIdleTime/ {print int($NF/1000000000); exit}')
  [ "${idle:-0}" -gt 900 ] && { log "away (idle ${idle}s), skipping"; exit 0; }
fi

LOCK="$DIR/lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  if [ -n "$(find "$LOCK" -maxdepth 0 -mmin +20 2>/dev/null)" ]; then rmdir "$LOCK"; mkdir "$LOCK" || exit 0; else exit 0; fi
fi
trap 'rmdir "$LOCK"' EXIT

ts=$(date +%Y%m%d-%H%M%S)
input="$RUNS/$ts-input.json"
"$SERVER" brain-input > "$input" || { log "brain-input failed"; rm -f "$input"; exit 1; }
hash=$(jq -r .hash "$input")

# Skip when the inbox is as it was at a good tick within the window. Stage 3 adds "and
# Slack, Calendar and Linear were read within it"; until then the inbox is the only source.
if [ -z "$FORCE" ]; then
  window=$(setting skip_window_minutes); window=${window:-30}
  last=$(sqlite3 "$DB" "select input_hash || '|' || cast((julianday('now') - julianday(started_at)) * 1440 as integer)
    from brain_runs where status = 'ok' order by id desc limit 1")
  if [ -n "$last" ] && [ "${last%%|*}" = "$hash" ] && [ "${last#*|}" -lt "$window" ]; then
    rm -f "$input"; log "unchanged, skipping"; exit 0
  fi
fi

sid=$(uuidgen | tr 'A-Z' 'a-z')
transcript="$RUNS/$ts.jsonl"
started=$(date -u +%Y-%m-%dT%H:%M:%S+00:00)
msg="$RUNS/$ts-message.txt"
{ cat "$DIR/brain.md"; printf '\n---\nInbox state (JSON):\n'; cat "$input"; } > "$msg"

cd "$RUN" || exit 1
# No tools at all in stage 1: Brain reasons over the input it's given. The message goes in
# on stdin; the session id is ours, so even a timed-out tick can be resumed to ask why.
gtimeout 600 claude -p --model claude-sonnet-5-5 --session-id "$sid" \
  --tools "" --strict-mcp-config --append-system-prompt "$(cat "$SHARE/prompt.md")" \
  --output-format stream-json --verbose < "$msg" > "$transcript" 2> "$RUNS/$ts.err"
rc=$?

reply="$RUNS/$ts-reply.txt"
jq -rs 'map(select(.type == "result")) | last | .result // empty' "$transcript" > "$reply" 2>/dev/null
status=ok; err=""
if [ $rc -eq 124 ]; then status=failed; err="timed out after 10 min"
elif [ $rc -ne 0 ]; then status=failed; err="claude exited $rc: $(tr '\n' ' ' < "$RUNS/$ts.err" | head -c 200)"
elif [ ! -s "$reply" ]; then status=failed; err="no result in the transcript"; fi

jq -n --arg s "$started" --arg st "$status" --arg e "$err" --arg sid "$sid" --arg t "$transcript" --arg h "$hash" \
  '{started_at: $s, status: $st, error: (if $e == "" then null else $e end), session_id: $sid, transcript: $t, input_hash: $h}' \
  > "$RUNS/$ts-run.json"
out=$("$SERVER" brain-ingest --run "$RUNS/$ts-run.json" --reply "$reply" ${DRY:+--dry-run})
rc=$?
if [ -n "$DRY" ]; then echo "$out"; else log "$out"; fi
exit $rc
exit
}
