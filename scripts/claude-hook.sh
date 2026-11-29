#!/usr/bin/env bash
# zigdep as a Claude Code PostToolUse hook: after an edit to a .zig file,
# what zigdep finds on the lines changed since the last commit goes back
# to the model. docs/agents.md says how to install it.
#
# The hook's JSON is on stdin, the file edited at .tool_input.file_path.
# Exit 2 with the findings on stderr is how a PostToolUse hook hands the
# model something to act on; exit 0 says nothing; exit 1 is an error the
# user sees and the model does not. ZIGDEP names the zigdep to run.
zigdep=${ZIGDEP:-zigdep}
if ! command -v jq >/dev/null; then
	echo "zigdep hook: jq is not on the PATH, so the file edited cannot be read" >&2
	exit 1
fi
if ! command -v "$zigdep" >/dev/null; then
	echo "zigdep hook: $zigdep is not on the PATH" >&2
	exit 1
fi
file=$(jq -r '.tool_input.file_path // empty')
case "$file" in *.zig) ;; *) exit 0 ;; esac
[ -f "$file" ] || exit 0
# git is asked about the file's own work tree, whatever the session's.
cd "$(dirname "$file")" || exit 0
found=$("$zigdep" --diff HEAD "$file" 2>/dev/null)
status=$?
if [ "$status" -eq 2 ]; then
	# No work tree, or no commit yet: the file whole.
	found=$("$zigdep" "$file" 2>&1)
	status=$?
fi
case "$status" in
0) exit 0 ;;
1)
	printf '%s\n' "$found" >&2
	exit 2
	;;
*)
	printf 'zigdep hook: %s could not be checked: %s\n' "$file" "$found" >&2
	exit 1
	;;
esac
