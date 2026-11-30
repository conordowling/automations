# Sourced by the watchers. ws_group <workspace name>: prints the ref of the sidebar group
# for that name's type (share/pr-watchers/workspace-groups), creating the group on first
# use, or nothing for a name with no group. Needs $CM.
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
