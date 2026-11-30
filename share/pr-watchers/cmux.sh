# cmux helpers sourced by the watchers. Need $CM and CMUX_SOCKET_PATH.

# ws_uuid <ref>: the UUID of the workspace with that short ref, or the ref itself if it
# isn't listed. Save UUIDs, not refs: cmux renumbers refs (workspace:N) every launch, but
# keeps UUIDs through its session restore.
ws_uuid() {
  local u
  u=$("$CM" list-workspaces --id-format both 2>/dev/null | awk -v r="$1" '{if ($1=="*") $1=""; $0=$0; if ($1==r) {print $2; exit}}')
  echo "${u:-$1}"
}

# ws_group <workspace name>: prints the ref of the sidebar group for that name's type
# (share/pr-watchers/workspace-groups), creating the group on first use, or nothing for a
# name with no group.
ws_group() {
  local g id name ref
  g=$(awk -F'\t' -v n="$1" '!/^#/ && NF == 3 && index(n, $1) == 1 {print $2 "\t" $3; exit}' \
    "$HOME/.local/share/pr-watchers/workspace-groups" 2>/dev/null)
  [ -n "$g" ] || return 0
  id=${g%%$'\t'*}; name=${g#*$'\t'}
  # By id, or by name in case cmux forgot the id across a restart.
  ref=$("$CM" workspace-group list --json 2>/dev/null |
    jq -r --arg id "$id" --arg n "$name" '[.groups[] | select(.external_id == $id or .name == $n)][0].ref // empty')
  [ -n "$ref" ] || ref=$("$CM" workspace-group create --external-id "$id" --name "$name" --json 2>/dev/null | jq -r '.group.ref // empty')
  echo "$ref"
}
