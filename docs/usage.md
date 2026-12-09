---
title: Working through findings
nav_order: 2
---

# Working through findings
{: .no_toc }

1. TOC
{:toc}

The README shows each of these in short; this is the whole of it.

## `--fix`

`zigdep --fix` rewrites a use only where the code keeps its meaning:

- the new name is the same declaration under another name
  (`std.mem.indexOf` is `std.mem.find`, `std.fs.path` is
  `std.Io.Dir.path`), on a value of the type too (`r.readAlloc` is
  `r.readAllocAll` on a `*std.Io.Reader`, `list.getLastOrNull()` is
  `list.last()`), and from `@import("builtin")` written in place;
- the new path is a field of another declaration set from the old name
  itself, the same value: `builtin.os` is `builtin.target.os`, as
  `builtin.target` is `.{ .os = os, ... }`;
- a literal that names a declaration initialized to a literal of its own
  type, the same value: `.optimize = .ReleaseSafe` becomes `.safe`, as
  `std.lang.Optimize` has `pub const ReleaseSafe: @This() = .safe;`;
- the old function does nothing but pass its arguments on, so a call of it
  is a call of what it calls: `std.fmt.bufPrint(buf, f, args)` becomes
  `std.mem.print(buf, f, args)`, and `std.fmt.allocPrint(gpa, f, args)`
  becomes `gpa.print(f, args)`;
- a method of a value whose type the file says does nothing but call
  another of that type with its other parameters, some of them as the
  fields of a struct literal: `run.addArtifactArg(exe)` becomes
  `run.addArtifactArg2(exe, .{})` and `run.addPrefixedArtifactArg(p, exe)`
  becomes `run.addArtifactArg2(exe, .{ .prefix = p })`, for each of
  `std.Build.Step.Run`'s thirteen. Each argument lands where a value of
  its parameter's type is taken, so it coerces as it did; and as that can
  read them in another order, it is made there only where one of them at
  most does more than be read;
- `@intFromFloat`, which the language reference says is `@trunc`: it
  becomes `@trunc`, and around `@floor`, `@ceil`, `@round` or `@trunc` it
  goes, as they give an integer where the result is one;
- `std.meta.fieldNames(T)`, where the file says what kind of type `T` is:
  it becomes what its own body reads, `@typeInfo(T).@"enum".field_names`
  for an enum, and the same for a struct or a union;
- `std.mem.copyForwards(T, dest, source)` and `copyBackwards`, which say
  "use @memmove instead": each copies all of source to the start of dest,
  which may be longer, and `@memmove` takes two as long. So the call
  becomes `@memmove(dest, source)` where the code shows they are as long
  (`x[a..b]` is `b - a` long and `x[a..]` is `x.len - a`, so
  `all[i .. all.len - 1]` and `all[i + 1 ..]` are, as are
  `buf[0..text.len]` and `text`), and `@memmove(dest[0..n], source)`,
  with `n` source's length, where it does not. Either reads source again,
  so it is made only where source does nothing but be read: a name, a
  field, a literal, or a slice of those.

It then reports what is left, and says on stderr how many it rewrote and
how many it left, by why. `--dry-run` reports nothing, so it exits 0
whatever it would leave; `--fix` exits 1 when it leaves any:

```console
$ zigdep --fix --dry-run src     # the diff, and nothing written
--- a/src/text.zig
+++ b/src/text.zig
...
-    const end = std.mem.indexOfScalar(u8, line, ' ') orelse line.len;
+    const end = std.mem.findScalar(u8, line, ' ') orelse line.len;
...
-    return std.fmt.allocPrint(gpa, "{d} words", .{n});
+    return gpa.print("{d} words", .{n});
...
zigdep: would rewrite 2 uses in 1 file, left 2 (no replacement named 1, gone from this Zig 1)
$ zigdep --fix src
src/main.zig:5:21: removed: std.io.getStdOut was removed in 0.15.1, use std.Io.File.stdout
src/text.zig:11:31: deprecated: std.array_list.Managed
    hint: use std.ArrayList, the allocator passed to each method
zigdep: rewrote 2 uses in 1 file, left 2 (no replacement named 1, gone from this Zig 1)
```

Left for a person:

- a replacement that is another declaration;
- a rewrite that would take out a use of a name local to the function
  (`const fmt = std.fmt;` in a block), which may be its last: Zig rejects
  a local constant nothing uses;
- a member reached through a value, but for the methods above;
- a call of one of those methods whose arguments it would read in another
  order, more than one of them a call: put one in a `const` first;
- a source `@memmove` would read twice that does more than be read
  (`std.mem.copyForwards(u8, buf, next())`): put it in a `const` first;
- `@intFromEnum` and `@enumFromInt`, which `zig fmt` rewrites;
- a use under an allow comment.

A file is written whole or not at all, and only if what it becomes still
parses and has nothing left that `--fix` would rewrite. A symlink is not
rewritten, as writing it would replace the link with a file and leave
what it points to as it was: zigdep says so and exits 2, and the file it
points to, named, is rewritten. A new name is
seldom the old one's length, so run `zig fmt` after: a line it had set in
columns may need setting again.

## A baseline: `--update-baseline` and `--check`

A tree written before a deprecation cannot be clean on the day it takes
zigdep up. `zigdep --update-baseline <paths>` writes `deprecated.baseline`:
for each file, each deprecated name it uses and how many times. `zigdep
--check <paths>` then passes over what that holds and fails only on what
is new, a name a file did not use or more uses of one than it had:

```console
$ zigdep --update-baseline build.zig src
src/main.zig:5:21: removed: std.io.getStdOut was removed in 0.15.1, use std.Io.File.stdout
zigdep: wrote deprecated.baseline: 4 uses of deprecated names in 2 files
$ echo 'pub const at = std.mem.indexOfScalar(u8, "a b", 32);' >> src/text.zig
$ zigdep --check build.zig src
src/main.zig:5:21: removed: std.io.getStdOut was removed in 0.15.1, use std.Io.File.stdout
src/text.zig:5:25: deprecated: std.mem.indexOfScalar, use std.mem.findScalar
src/text.zig:22:24: deprecated: std.mem.indexOfScalar, use std.mem.findScalar
zigdep: src/text.zig: 2 uses of std.mem.indexOfScalar, and deprecated.baseline holds 1
```

- It holds deprecated names. One that is gone, as `std.io.getStdOut` is
  here, is reported by the update and by every check until it is changed.
- It counts and does not hold lines, so code that moves does not fail the
  check. Every use of the name is shown when there is one too many, since
  no count says which is the new one.
- Where a file has fewer than the baseline holds, `--check` says so and
  `--update-baseline` takes it down.
- An update only takes it down: where it would hold more uses than it
  does, it names them, writes nothing and exits 1. `--update-baseline
  --raise` lets them in, for the day a new Zig deprecates more names.
- A file that does not parse, and an allow comment that suppresses
  nothing, are reported whatever it holds.
- A file it holds that is gone has no uses: `--check` says they are
  gone, and an update leaves it out, so a new file by that name starts
  from nothing.
- It is read from the current directory and holds each file by its path
  from there, however it was named (`/home/me/proj/src/a.zig`, or
  `../proj/src/a.zig` from `proj`, is `src/a.zig`), with `/` on every
  system: a baseline written on Windows is read on Linux and macOS, and
  the other way. (zigdep 0.2.0 and earlier, built on Windows, wrote
  `src\a.zig`; read there, such a line is held as `src/a.zig`.) A file
  outside the current directory cannot be held: an update that would
  hold one says which, and writes nothing.

Commit the file: its diff is the debt going down.

## Changed lines only: `--diff <ref>`

`zigdep --diff <ref> <paths>` reports only what is on a line changed since
a commit, as `git diff <ref>` shows it, uncommitted edits included:
`--diff HEAD` for an edit not yet committed, `--diff origin/main...` for a
branch.

```console
$ echo 'pub const at = std.mem.indexOfScalar(u8, "a b", 32);' >> src/text.zig
$ zigdep --diff HEAD build.zig src
src/text.zig:22:24: deprecated: std.mem.indexOfScalar, use std.mem.findScalar
```

- A file git does not track, and does not ignore, has every line changed;
  a file git sees moved has only the lines it changed.
- It narrows as `--only` does: what is not on a changed line is not
  reported, does not count toward the exit status, and is not rewritten
  by `--fix`.
- An allow comment that suppresses nothing is reported when its line, or
  the line it excuses, changed. One the change deleted brings out the use
  it excused, which is reported.
- A changed file that does not parse is reported whatever line its error
  is on.
- With `--check`, the baseline has the file whole first, then the lines:
  a use moved onto a changed line is still held, and where a name has one
  use too many, only its uses on changed lines are shown.
- Outside a git work tree, or with a ref git does not know, it exits 2 and
  says which.

`--diff origin/main` holds what `main` changed since the branch left it,
as well as the branch's own changes, as `git diff origin/main` does. For
the branch's alone, `--diff origin/main...` compares with the commit it
left `main` from, as git's three dots do.

## A part at a time: `--only` and `--removed-by`

On a large tree, `--only std.mem` reports only uses of that name and of
what is under it, and `--removed-by 0.18.0` only uses of what the standard
library says is gone by that Zig.

## Allow comments

A use that has to stay says why, on the line above it:

```zig
// zigdep: allow deprecated this file is also built with 0.16
const at = std.mem.indexOfScalar(u8, text, ' ');
```

The reason is required, and may run on over the comment lines that
follow. An allow comment that suppresses nothing (the use is gone, it
gives no reason, it names no rule, or it sits at the end of a line of
code) is reported itself, as `allow`.

## `list` and `explain`

`zigdep list` prints every name the Zig in use deprecates with what to
write in its place, a line each (245 for Zig 0.17.1), and `zigdep list
std.Build` only those under one name: short enough to hand a model as
context. `--format md` and `--format json` give the same as a table and as
an array. Where nothing is listed under the name, `list` says what it is,
as `explain` does (beside the table or the array, on stderr), and exits 1
if it is gone or not there: `zigdep list std.io` says it was gone in
0.16.0 and to use `std.Io`.

`zigdep explain` exits 1 if a name it was given is deprecated, gone or not
there, and 0 if every one is a name to write. For a std path, `history:`
says which releases from 0.11.0 had it, from when they marked it
deprecated and what they said to use, the release that took the mark back
where one did (`std.mem.containsAtLeastScalar`, deprecated in 0.16.0
only), and the release it was gone from:
read from the std of every release when zigdep was built, so it answers
for a name the Zig in use no longer has. Where a name went with no word
from std of what replaced it (`std.io.getStdOut`, `std.fs.cwd`), what the
release notes say is added.
