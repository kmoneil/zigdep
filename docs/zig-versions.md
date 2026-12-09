---
title: Which Zig
nav_order: 4
---

# Which Zig zigdep judges against

What is deprecated or gone depends on the Zig, so every check is made
against one:

| Run with | Standard library read | Judged against |
|---|---|---|
| nothing | the one the `zig` on the PATH has (`zig env`) | that Zig |
| `--zig-exe <path>` | the one that zig has | that Zig |
| `--zig-lib-dir <dir>`, or `ZIG_LIB_DIR` | `<dir>/std`, and no zig is asked | that std |
| `--zig <version>` | as above | that release, from the history zigdep embeds |
| no zig found and none named | none | `--zig`'s release, else `build.zig.zon`'s `minimum_zig_version`, from the history alone |

The run says on stderr which release it judged against, as `--summary`
and JSON's `zig` field do.

## `--zig <version>`: a release that is not installed

`--zig 0.16.0` judges the code against a release of the history zigdep
embeds rather than the standard library read: what that release
deprecated, what it no longer had, and what was there then that the std
read has lost. It is "what does this code look like to Zig 0.16.0"
without that Zig installed, and once a zigdep knows a newer release,
`--zig` with it is the upgrade's to-do list.

- The std read still says what each name in the code is.
- What the history does not hold is as the std read marks it: fields and
  enum tags, and the `builtin` module.
- A name newer than the release is judged as the std read has it.
- A path the std read no longer has (`std.io.Reader`, under `--zig
  0.13.0` with a 0.17 std) is judged as the release had it, written out:
  through a name bound to part of it (`const io = std.io;`, then
  `io.Reader`), it is not followed, as the std read cannot say what `io`
  is.
- `--fix` and `--update-baseline` are for the Zig installed, so do not go
  with it.
- A release the history lacks is exit 2, naming those it has.

## With no zig at all

With no zig on the PATH and none named (a CI job that only lints, a hook
in a container), a check is judged against the release `--zig` names, or
else the one `build.zig.zon`'s `minimum_zig_version` names, by the history
alone, and says so.

With no std to read, zigdep sees less:

- only std names written out in full (`std.mem.indexOf`, not `mem.indexOf`
  through a local alias, nor a method through a typed value);
- nothing of `builtin` or the builtin functions.

On the author's projects that kept 72% to 99% of the findings, and
reported none the full run did not; on code heavy with `builtin.os`, far
fewer. `--fix` and `--update-baseline` want the zig.

## A std newer than the history

A std newer than every release the history has (a master build, its
version asked of its zig) is judged as it is, and a name the newest
release had that it lacks is `removed after` that release.

A file of another Zig's std in syntax zigdep's parser does not take
(master's `bitpack struct`, an older std's `a ** n`) is read mended. One
with a `usingnamespace` is left unread, since the names it brought in
would look gone.
