---
title: For AI agents
nav_order: 6
---

# zigdep for AI agents

A model writes the Zig it learned, and the Zig it learned is older than
the Zig on the machine. zigdep is worth most at the moment a stale name is
written, before the model builds on it. Two ways to put it there: the
skill, which tells an agent when to run zigdep and how to read it, and a
hook, which runs it after every edit whether the agent thought to or not.

## The skill

```console
$ zigdep skill --install .claude/skills
wrote .claude/skills/zigdep/SKILL.md
```

The file says when to load the skill and has the agent run `zigdep
skill`, which prints the guide of the zigdep installed, so the skill is
never older than the binary.

## A Claude Code hook

After each edit to a `.zig` file, the hook runs `zigdep --diff HEAD` on it
and hands what it finds back to the model, which fixes it in its next
step. Only the lines changed since the last commit are reported, so a
file with old uses in it does not bury the one just written. A file git
does not track is new, and all of it is checked; outside a git work tree,
or before the first commit, the file is checked whole.

It needs `jq` and a zigdep built for release on the PATH: a Debug build
takes about a second a run, a release build about 0.13 s, and 0.23 s when
it has a finding to print (an M-series Mac, Zig 0.17.1).

Save the script below as `.claude/hooks/zigdep.sh` in the project and make
it executable (`chmod +x`). It is
[scripts/claude-hook.sh](https://github.com/kmoneil/zigdep/blob/main/scripts/claude-hook.sh)
in zigdep's repository, and the tests run it.

```sh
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
```

Then hook it to the edit tools in `.claude/settings.json`, merged into any
`hooks` the file has already:

```json
{
  "hooks": {
    "PostToolUse": [
      {
        "matcher": "Edit|Write",
        "hooks": [
          { "type": "command", "command": "\"$CLAUDE_PROJECT_DIR\"/.claude/hooks/zigdep.sh", "timeout": 30 }
        ]
      }
    ]
  }
}
```

`/hooks` in a session lists it. Claude Code runs a project's hooks once
the folder is trusted; `claude -p` runs them without asking.

What the model is handed, after an edit that wrote `std.mem.indexOfScalar`
on line 9 of a file whose line 4 already had one from before the last
commit:

```
PostToolUse:Edit hook blocking error from command: ...: /home/me/app/src/text.zig:9:20: deprecated: std.mem.indexOfScalar, use std.mem.findScalar
```

It is "blocking" in name only: a PostToolUse hook runs after the edit is
made, and its report is put beside the result. In the session this is
taken from, the model's next edit wrote `std.mem.findScalar`, and the
hook's second run had nothing to say.

To read another zig's standard library than the one on the PATH, add
`--zig-exe <path>` to both zigdep lines. With a `deprecated.baseline`,
nothing changes: `--diff HEAD` already leaves out what was there.

The hook format, the tools' names and how a hook's output reaches the
model are Claude Code's. This was checked against
[its hooks reference](https://code.claude.com/docs/en/hooks) and Claude
Code 2.1.332 on 2026-11-29. If the hook stops reporting, `claude --debug`
logs each hook's run and its exit status.
