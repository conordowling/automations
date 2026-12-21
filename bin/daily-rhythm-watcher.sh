#!/bin/bash
# Opens the morning brief (from 08:00) and end-of-day parking report (from
# 16:30) on weekdays, and the PRISM weekly update (from 09:30) on Fridays, as
# cmux workspaces. Runs often; a per-day stamp makes each run at most once, and
# a cutoff skips a session that would be too late to matter.
# Usage: daily-rhythm-watcher.sh [--force morning|eod|weekly]
set -u
export CMUX_QUIET=1
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"

CM=/Applications/cmux.app/Contents/Resources/bin/cmux
STATE_DIR="$HOME/.local/state/daily-rhythm"
mkdir -p "$STATE_DIR"
log() { echo "$(date '+%F %T') $*"; }

# kind  start  cutoff  (HHMM)  days (1=Mon..7=Sun)
SCHEDULE="morning 0800 1200 12345
eod 1630 2000 12345
weekly 0930 1300 5"

today=$(date +%F); dow=$(date +%u); now=$(date +%H%M)
force=""; [ "${1:-}" = "--force" ] && force=${2:-}

export CMUX_SOCKET_PATH
CMUX_SOCKET_PATH=$(cat "$HOME/Library/Application Support/cmux/last-socket-path" 2>/dev/null)
# Password mode: launchd jobs authenticate with the Keychain item added by `security add-generic-password -s cmux-socket`.
export CMUX_SOCKET_PASSWORD="${CMUX_SOCKET_PASSWORD:-$(security find-generic-password -s cmux-socket -w 2>/dev/null)}"

# Open the pinned 📥 Inbox workspace once per cmux launch. The socket is recreated each
# time cmux starts, so its creation time identifies the launch; closing the Inbox later
# doesn't reopen it until cmux restarts (run `inbox open` by hand for that).
if [ -z "$force" ] && [ -S "$CMUX_SOCKET_PATH" ] && "$CM" ping >/dev/null 2>&1; then
  launch=$(stat -f %B "$CMUX_SOCKET_PATH" 2>/dev/null)
  if [ -n "$launch" ] && [ "$(cat "$STATE_DIR/inbox-launch" 2>/dev/null)" != "$launch" ]; then
    if "$HOME/.local/bin/inbox" open >/dev/null 2>&1; then
      echo "$launch" > "$STATE_DIR/inbox-launch"; log "inbox: opened for cmux launch $launch"
    else
      log "inbox: open failed, will retry"
    fi
  fi
fi

printf '%s\n' "$SCHEDULE" | while read -r kind start cutoff days; do
  [ -n "$force" ] && [ "$force" != "$kind" ] && continue
  stamp="$STATE_DIR/$kind-$today"
  if [ -z "$force" ]; then
    case $days in *"$dow"*) ;; *) continue;; esac
    [ -e "$stamp" ] && continue
    # 10#: HHMM like 0800 is not octal.
    [ $((10#$now)) -lt $((10#$start)) ] && continue
    if [ $((10#$now)) -ge $((10#$cutoff)) ]; then
      touch "$stamp"; log "$kind: past cutoff $cutoff, skipped for $today"; continue
    fi
  fi

  # Am I at the machine? launchd also fires during DarkWake (lid shut, no user),
  # where the network and cmux look fine but the Mac sleeps again mid-run and
  # the typed session command is lost. Keyboard/mouse idle time tells them apart.
  if [ -z "$force" ]; then
    idle=$(ioreg -c IOHIDSystem | awk '/HIDIdleTime/ {print int($NF/1000000000); exit}')
    [ "${idle:-0}" -gt 300 ] && { log "$kind: away (idle ${idle}s), will retry"; continue; }
  fi

  # Online and cmux reachable? If not, a later run retries until the cutoff.
  gh api user -q .login >/dev/null 2>&1 || { log "$kind: offline, will retry"; continue; }
  "$CM" ping >/dev/null 2>&1 || { log "$kind: cmux not reachable, will retry"; continue; }

  case $kind in
    morning) name="☀️ Morning brief $today"; label="Morning brief";;
    eod) name="🌙 End of day $today"; label="End-of-day parking";;
    weekly) name="🗓️ PRISM weekly update $today"; label="PRISM weekly update";;
  esac
  layout=$(jq -nc --arg cmd "$HOME/.local/bin/daily-brief-session.sh $kind" '{pane:{surfaces:[{type:"terminal",command:$cmd}]}}')
  if out=$("$CM" new-workspace --name "$name" --cwd "$HOME/Klaviyo/Repos" --layout "$layout" --focus false 2>&1); then
    ws=$(echo "$out" | awk '/^OK/ {print $2}')
    [ -z "$force" ] && touch "$stamp"
    [ -n "$ws" ] && "$CM" set-status daily_brief "$label" --icon sun.max --color "#007aff" --priority 85 --workspace "$ws" >/dev/null 2>&1
    "$CM" notify --title "$label ready" --body "Claude is putting it together in cmux" ${ws:+--workspace "$ws"} >/dev/null 2>&1
    osascript -e "display notification \"Claude is putting it together in cmux\" with title \"$label\"" >/dev/null 2>&1
    log "$kind: opened ($out)"
  else
    log "$kind: failed to open: $out"
  fi
done
exit 0
