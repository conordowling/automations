#!/bin/bash
# Opens a cmux workspace running a Claude self-review for each newly opened
# PR you authored (draft or ready), then notifies via cmux and macOS.
# Read to the end before running, so editing this file mid-run can't break the run.
{
set -u
export CMUX_QUIET=1
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

CM=/Applications/cmux.app/Contents/Resources/bin/cmux
STATE_DIR="$HOME/.local/state/pr-authored-watcher"
SEEN="$STATE_DIR/seen.txt"
REPOS_DIR="$HOME/Klaviyo/Repos"
WS_DIR="$STATE_DIR/workspaces"  # PR -> workspace id, for pr-cleanup-watcher
mkdir -p "$STATE_DIR" "$WS_DIR"

# --only <owner/repo#num>: handle just that PR, now (the inbox's Start buttons).
ONLY=""; [ "${1:-}" = "--only" ] && ONLY=${2:-}

log() { echo "$(date '+%F %T') $*"; }

# Add an update to the inbox (bin/inbox). Never lets an inbox problem fail the watcher.
inbox_post() { "$HOME/.local/bin/inbox" post "$@" >/dev/null 2>&1 || true; }

# ws_uuid and ws_group (sidebar group per workspace type). A missing helper only loses
# the grouping, and saves short refs, which go stale when cmux restarts.
. "$HOME/.local/share/pr-watchers/cmux.sh" 2>/dev/null || { ws_group() { :; }; ws_uuid() { echo "$1"; }; }

# Short name for a repo in workspace names, from share/pr-watchers/repo-short-names.
short_repo() {
  awk -v r="$1" '!/^#/ && $1==r {print $2; f=1; exit} END {if (!f) print r}' \
    "$HOME/.local/share/pr-watchers/repo-short-names" 2>/dev/null || echo "$1"
}

# PR title without a leading ticket id ("[PERS-123]: ", "PERS-123 "), for workspace names.
short_title() {
  local t
  t=$(printf '%s' "$1" | sed -E 's/^\[?[A-Z][A-Z0-9]*-[A-Z0-9]+\]?:?[[:space:]]*//')
  echo "${t:-$1}"
}

LOGIN=$(gh api user -q .login) || { log "gh auth failed"; exit 1; }
CURRENT=$(gh search prs --state=open --limit 200 --json number,repository,title,isDraft \
  -q '.[] | "\(.repository.nameWithOwner)#\(.number)\t\(.title)\t\(if .isDraft then "draft" else "ready" end)"' \
  -- "author:$LOGIN" "archived:false") || { log "search failed"; exit 1; }

if [ -n "$ONLY" ]; then
  CURRENT=$(printf '%s\n' "$CURRENT" | awk -F'\t' -v r="$ONLY" '$1 == r')
  [ -n "$CURRENT" ] || { log "--only $ONLY: not in this watcher's open PRs"; inbox_post "$ONLY" "session didn't start: PR isn't open for this watcher" --source inbox; exit 1; }
fi

# First run: baseline everything currently open, open nothing.
if [ ! -f "$SEEN" ] && [ -z "$ONLY" ]; then
  printf '%s\n' "$CURRENT" | cut -f1 | sed '/^$/d' > "$SEEN"
  log "baselined $(wc -l < "$SEEN") PRs"
  exit 0
fi

export CMUX_SOCKET_PATH
CMUX_SOCKET_PATH=$(cat "$HOME/Library/Application Support/cmux/last-socket-path" 2>/dev/null)
# Password mode: launchd jobs authenticate with the Keychain item added by `security add-generic-password -s cmux-socket`.
export CMUX_SOCKET_PASSWORD="${CMUX_SOCKET_PASSWORD:-$(security find-generic-password -s cmux-socket -w 2>/dev/null)}"

printf '%s\n' "$CURRENT" | sed '/^$/d' | while IFS=$'\t' read -r ref title state; do
  [ -z "$ONLY" ] && grep -qxF "$ref" "$SEEN" && continue
  repo_full=${ref%#*}; num=${ref##*#}; repo=${repo_full#*/}
  url="https://github.com/$repo_full/pull/$num"

  if ! "$CM" ping >/dev/null 2>&1; then
    log "cmux not reachable; will retry $ref next run"
    continue
  fi

  cwd="$REPOS_DIR/$repo"; [ -d "$cwd" ] || cwd="$REPOS_DIR"
  prompt="Self-review my GitHub PR $url ($state). Use gh pr view and gh pr diff, and read surrounding code in this repo as needed. Review it as a skeptical reviewer would and give me a list of anything that should be fixed before reviewers see it, in priority order (most severe first), with file:line references and a short reason for each. This is read-only: DO NOT post comments, reviews, or approvals on GitHub, and do not push or modify anything. When you're done, run \`~/.local/bin/inbox post $ref '<one line: how many issues, how many must be fixed before review>' --source self-review\` so the result shows in my inbox. That local command is the one exception to read-only."

  # Left: Claude self-review. Right: the PR in a cmux browser pane.
  cmd="cd $(printf '%q' "$cwd") && claude $(printf '%q' "$prompt")"
  layout=$(jq -nc --arg cmd "$cmd" --arg url "$url" '{direction:"horizontal",split:0.5,children:[
    {pane:{surfaces:[{type:"terminal",command:$cmd}]}},
    {pane:{surfaces:[{type:"browser",url:$url}]}}]}')

  name="📝 [$(short_repo "$repo")] $(short_title "$title")"; group=$(ws_group "$name")
  if out=$("$CM" new-workspace --name "$name" --cwd "$cwd" ${group:+--group "$group"} \
        --layout "$layout" --focus false 2>&1); then
    ws=$(echo "$out" | awk '/^OK/ {print $2}'); [ -n "$ws" ] && ws=$(ws_uuid "$ws")
    [ -n "$ws" ] && echo "$ws" > "$WS_DIR/${repo_full%/*}__${repo}__${num}"
    [ -n "$ws" ] && "$CM" set-status pr_authored "self-review ($state)" --icon pencil --color "#34c759" --priority 90 --workspace "$ws" >/dev/null 2>&1
    "$CM" notify --title "PR opened: $repo #$num ($state)" --body "$title" ${ws:+--workspace "$ws"} >/dev/null 2>&1
    osascript -e "display notification \"${title//\"/\\\"}\" with title \"PR opened: $repo #$num ($state)\" subtitle \"Claude self-review opened in cmux\"" >/dev/null 2>&1
    echo "$ref" >> "$SEEN"
    inbox_post "$ref" "self-review session opened ($state)" --source self-review
    log "opened $ref ($out)"
  else
    log "failed to open $ref: $out"
  fi
done
exit
}
