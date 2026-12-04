#!/bin/bash
# Exports my assigned, open Linear issues to ~/.local/state/inbox/linear.json for the inbox
# server, straight from the Runlayer Linear connector (the approved, org-owned path; no
# personal API key) through bin/runlayer.py, with no Claude session in between. Skipped
# while I'm away unless --force.
# Read to the end before running, so editing this file mid-run can't break the run.
{
set -u
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
DIR="$HOME/.local/state/inbox"
OUT="$DIR/linear.json"
ERR="$DIR/linear-error.txt"
RUNLAYER=${RUNLAYER:-$HOME/.local/bin/runlayer.py}
mkdir -p "$DIR"

log() { echo "$(date '+%F %T') $*"; }

if [ "${1:-}" != "--force" ]; then
  idle=$(ioreg -c IOHIDSystem | awk '/HIDIdleTime/ {print int($NF/1000000000); exit}')
  [ "${idle:-0}" -gt 900 ] && { log "away (idle ${idle}s), skipping"; exit 0; }
fi

LOCK="$DIR/linear-lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  if [ -n "$(find "$LOCK" -maxdepth 0 -mmin +20 2>/dev/null)" ]; then rmdir "$LOCK"; mkdir "$LOCK" || exit 0; else exit 0; fi
fi
trap 'rmdir "$LOCK"' EXIT

raw=$("$RUNLAYER" call list_issues '{"assignee": "me", "limit": 100}' --all issues 2> "$DIR/linear-runlayer.err")
rc=$?
if [ $rc -eq 2 ]; then
  echo "Runlayer sign-in needed: run runlayer.py login" > "$ERR"; log "sign-in needed"; exit 1
elif [ $rc -ne 0 ]; then
  echo "$(head -c 300 "$DIR/linear-runlayer.err")" > "$ERR"; log "runlayer failed"; exit 1
fi
issues=$(printf '%s' "$raw" | jq -c '[.issues[] | select(.statusType != "completed" and .statusType != "canceled")]') \
  || { echo "unexpected reply from list_issues" > "$ERR"; log "bad reply"; exit 1; }
jq -n --argjson issues "$issues" --arg at "$(date -u +%Y-%m-%dT%H:%M:%S+00:00)" '{synced_at: $at, issues: $issues}' > "$OUT.tmp" \
  && mv "$OUT.tmp" "$OUT" && rm -f "$ERR"
log "synced $(printf '%s' "$issues" | jq length) issues"
exit
}
