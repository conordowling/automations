#!/bin/bash
# Check that a proposal marked done is done (docs/plans/2026-12-06-brain-stage-2.md): a
# headless Haiku session with read-only tools looks at the evidence and returns a verdict.
#   brain-verify.sh <proposal id>
# Read to the end before running, so editing this file mid-run can't break the run.
{
set -u
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
DIR="$HOME/.local/state/brain"
RUNS="$DIR/runs"
SERVER=${BRAIN_SERVER:-$HOME/.local/bin/inbox-server.py}
SHARE=${BRAIN_SHARE:-$HOME/.local/share/brain}
mkdir -p "$DIR/run" "$RUNS"
id=${1:?proposal id}

log() { echo "$(date '+%F %T') verify $id: $*"; }

ts=$(date +%Y%m%d-%H%M%S)
msg="$RUNS/$ts-verify-$id-input.json"
transcript="$RUNS/$ts-verify-$id.jsonl"
reply="$RUNS/$ts-verify-$id-reply.txt"
"$SERVER" brain-verify-input "$id" > "$msg" || { log "no input"; "$SERVER" brain-verdict "$id" --error "couldn't build the check's input"; exit 1; }

cd "$DIR/run" || { "$SERVER" brain-verdict "$id" --error "couldn't enter the run dir"; exit 1; }
# Read-only: gh reads, Linear and Slack reads. Anything else is denied in -p mode.
gtimeout -k 10 180 claude -p --model claude-haiku-5-5 --max-turns 12 \
  --tools "Bash" \
  --allowedTools "Bash(gh pr view:*)" "Bash(gh pr checks:*)" "Bash(gh issue view:*)" \
    "mcp__claude_ai_Runlayer_-_Linear__get_issue" "mcp__claude_ai_Runlayer_-_Linear__list_comments" \
    "mcp__claude_ai_Runlayer_-_Slack__slack_search_public_and_private" "mcp__claude_ai_Runlayer_-_Slack__slack_read_thread" \
  --append-system-prompt "$(cat "$SHARE/verify-prompt.md")" \
  --output-format stream-json --verbose < "$msg" > "$transcript" 2> "$RUNS/$ts-verify-$id.err"
rc=$?
jq -rs 'map(select(.type == "result")) | last | .result // empty' "$transcript" > "$reply" 2>/dev/null

err=""
if [ $rc -eq 124 ]; then err="timed out after 3 min"
elif [ $rc -ne 0 ]; then err="claude exited $rc: $(tr '\n' ' ' < "$RUNS/$ts-verify-$id.err" | head -c 200)"
elif [ ! -s "$reply" ]; then err="no result in the transcript"; fi

args=(--reply "$reply")
[ -n "$err" ] && args+=(--error "$err")
out=$("$SERVER" brain-verdict "$id" "${args[@]}")
log "$out"
exit
}
