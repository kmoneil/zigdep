---
name: zigdep
description: Finds uses of names the Zig in use has deprecated (std.mem.indexOf, std.ArrayListUnmanaged, b.lazyDependency, @intFromEnum) and says what to write instead, read from that Zig's own standard library. Use before writing Zig against an API known from memory, after writing or changing any .zig file or build.zig, when a zigdep finding needs reading, fixing or allowing, and when moving code to a newer Zig.
---

# zigdep: names Zig has deprecated, and what to write instead

Zig's standard library and language change with every release. What a
model knows of them was learned from code written for older ones, so a
name it is sure of may be deprecated in the Zig on this machine, or gone.
A deprecated name still compiles, and nothing says so: the build is
green, and the code breaks at the next release.

zigdep reads the standard library of the Zig in use and reports each use
of a name it marks deprecated, with what to write in its place. It reads
source only, with no build and nothing to configure, in well under a
second, so run it after every change to a `.zig` file or a `build.zig`.

## Before writing: ask

Asking costs less than a finding after, and far less than a failed build.

`zigdep list <name>` prints every deprecated name under one part of the
standard library with what replaced it, a line each. Read the part you
are about to write against: `zigdep list std.Build` before a build
script, `zigdep list std.mem`, `zigdep list std.fmt`. `zigdep list` alone
is the whole of it, a few hundred lines. An empty answer is never silent:
where nothing is under the name, it says whether the name is there, gone
(and what to use), or never was, and exits 1 for the last two.

```console
$ zigdep list std.mem.indexOfScalar
std.mem.indexOfScalar -> std.mem.findScalar
```

`zigdep explain <name>...` says what this Zig says of each name: that it
is not deprecated, or what to use, when it goes, where it is declared and
its doc comment, or that this Zig has no such name. It takes paths from
`std` and `builtin`, and builtin functions: `zigdep explain
std.fs.path.join @intFromEnum`. It exits 1 if a name given is deprecated,
gone or not there, and 0 if every one is a name to write. For a std path
it adds a `history:` line: which releases from 0.11.0 had the name, from
when they deprecated it and what they said to use, and when it went. So
a name you remember and this Zig has not is told when it went, and what
took its place where std said.

## The loop

Run it from the project's root over everything that holds Zig: `zigdep
build.zig src`. Silence and exit 0 mean nothing was found. A finding says
where, what is used and what to use:

```zig
const std = @import("std");

pub fn firstWord(text: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, text, ' ') orelse text.len;
    return text[0..end];
}
```

```console
$ zigdep a.zig
a.zig:4:25: deprecated: std.mem.indexOfScalar, use std.mem.findScalar
```

Write what it says, and run it again until it is silent:

```zig
const std = @import("std");

pub fn firstWord(text: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, text, ' ') orelse text.len;
    return text[0..end];
}
```

For many findings, `zigdep --fix <paths>` rewrites the ones that are a
plain rename and reports the rest (`zigdep skill fix`).

In a tree with old uses all over it, `zigdep --diff HEAD <paths>` reports
only what is on a line changed since the last commit, and all of a file
git does not track yet: the uses you wrote, not those that were there.
`--diff origin/main...` covers a branch, from where it left `main`. Committing a finding does not fix
it; it only takes it out of what `--diff HEAD` sees. `--summary` ends
a run with a line on stderr: how many files were checked, against which
Zig, and what was found. Check that line names the Zig the project
builds with: a clean run against another Zig says nothing. `--zig-exe
<path>` reads another zig's standard library.

**Exit status:** 0 nothing reported, 1 a finding or a file that does not
parse, 2 a usage error, a path that could not be read, or with `--diff`
no git, no work tree or no such commit.

## What it does not see

zigdep reports only what it can look up, and never matches a name alone:
`allocator.dupe` is not `std.Build.dupe`. So silence is not proof. It
does not report a deprecated member reached through a value whose type
the file does not write (an `anytype`, what a `for` captures, the result
of a generic's method, a type from another file). A field, an enum tag
or a decl literal written with no path (`.optimize = .ReleaseSafe`) is
reported where the code says what it is a member of: an annotation,
`T{ ... }`, an argument of a function whose parameter type is written, an
assignment, a comparison. Not through an `anytype` parameter, such as the
options of `b.dependency`. A string literal that is a whole optimize flag,
`"-Doptimize=ReleaseSafe"` or `"-OReleaseFast"`, is reported (use
`"-Doptimize=safe"`); one in a shell script or a workflow is not seen. A
name that is gone is reported as `removed` when the history zigdep is
built with has it (releases from 0.11.0), with what took its place; one
gone from a Zig newer than that history, or never in std, is left to the
compiler, and `zigdep explain <name>` says whether this Zig has it.

## Topics

`zigdep skill <topic>` prints one of these; `zigdep skill --all` the
whole guide.

### findings

Every finding is `path:line:column: deprecated: <name>, use <what>`, the
name written out from its module whatever the file calls it. A second
line, `hint:`, says when std will remove it, if std says.

```zig
const std = @import("std");

pub const Mode = std.builtin.OptimizeMode;
```

```console
$ zigdep a.zig
a.zig:3:22: deprecated: std.builtin.OptimizeMode, use std.lang.Optimize
    hint: to be removed after 0.18.0
```

A name reached through a value is reported when the file says what the
value is: a parameter's type, an annotation, the return type of the
function called, a field's type. The finding says what it took the value
for, so read that first: if it is wrong, the finding is.

```zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const exe = b.addExecutable(.{ .name = "app", .root_module = b.createModule(.{}) });
    const run = b.addRunArtifact(exe);
    run.addDirectoryArg(b.path("assets"));
}
```

```console
$ zigdep a.zig
a.zig:6:9: deprecated: std.Build.Step.Run.addDirectoryArg (run is a std.Build.Step.Run), use std.Build.Step.Run.addDirectoryArg2
```

A deprecated builtin function is reported with what the language
reference says to use, and whether `zig fmt` rewrites it:

```zig
pub const Color = enum(u8) { red, green };

pub fn code(color: Color) u8 {
    return @intFromEnum(color);
}
```

```console
$ zigdep a.zig
a.zig:4:12: deprecated: @intFromEnum, use @backingInt or @bitCast
    hint: zig fmt rewrites it to @backingInt
```

When std names no replacement the finding gives its reason, or a hint
read from std's source, or the name alone: `zigdep explain <name>` prints
the doc comment, which is all std says. Default initialization, `.{}` or
`T{}`, is a finding for the types std says to make with `.empty` or
`.init`.

A name this Zig no longer has is `removed`: the code does not compile,
and the finding says when the name went and what took its place, from
std's own word or the release notes:

```zig
const std = @import("std");

pub fn main() !void {
    try std.io.getStdOut().writer().print("hi\n", .{});
}
```

```console
$ zigdep a.zig
a.zig:4:13: removed: std.io.getStdOut was removed in 0.15.1, use std.Io.File.stdout
```

What took its place is seldom the old name under a new one: here a
`File` whose writer wants a buffer, and a flush. Read the declaration
(`zigdep explain std.Io.File.stdout` says where it is) before writing the
call, rather than renaming.

### fix

`zigdep --fix <paths>` rewrites a use only where the code keeps its
meaning: the new name is the same declaration under another name, the
old function does nothing but pass its arguments on, as
`std.fmt.allocPrint(gpa, f, args)` does to `gpa.print(f, args)`, or what
std says to use does the same, as `@memmove(dest[0..source.len],
source)` does for `std.mem.copyForwards(T, dest, source)`.
`--fix --dry-run` prints the diff and writes nothing. It reports no
findings, so it exits 0 whatever it would leave; `--fix` exits 1 when it
leaves any:

```zig
const std = @import("std");
pub fn label(gpa: std.mem.Allocator, buf: []u8, name: []const u8) ![]u8 {
    const dot = std.mem.indexOfScalar(u8, name, '.') orelse name.len;
    std.mem.copyForwards(u8, buf, name[0..dot]);
    return std.fmt.allocPrint(gpa, "{s}!", .{buf[0..dot]});
}
```

```console
$ zigdep --fix --dry-run a.zig
--- a/a.zig
+++ b/a.zig
@@ -1,6 +1,6 @@
 const std = @import("std");
 pub fn label(gpa: std.mem.Allocator, buf: []u8, name: []const u8) ![]u8 {
-    const dot = std.mem.indexOfScalar(u8, name, '.') orelse name.len;
-    std.mem.copyForwards(u8, buf, name[0..dot]);
-    return std.fmt.allocPrint(gpa, "{s}!", .{buf[0..dot]});
+    const dot = std.mem.findScalar(u8, name, '.') orelse name.len;
+    @memmove(buf[0..dot], name[0..dot]);
+    return gpa.print("{s}!", .{buf[0..dot]});
 }
```

After a `--fix`, stderr says how many uses it rewrote and how many it
left, by why, and the findings left are printed as a check prints them.
Run `zig fmt` after: a new name is seldom the old one's length. Then do
the rest by hand. What is left is left because a rewrite could change
what the code does:

- **no replacement named**: std gives words, not a name.
  `std.array_list.Managed` says only "Deprecated."; the hint zigdep
  gives with it says what to write.
- **an argument it would read twice**: `@memmove(dest[0..source.len],
  source)` reads source twice, so a source that does more than be read,
  a call say, is left. Put it in a `const` first.
- **not a rename**: the replacement is another declaration, or the use is
  not a plain call of it: the old function kept in a `const`. Read both
  declarations before changing the call: `zigdep explain <name>` says
  where the old one is, and its body often shows the new call.
- **reached through a value**: the type was worked out, not looked up.
  Check it is right, then rename. A method that only calls another of
  its type, `run.addArtifactArg(exe)` to `run.addArtifactArg2(exe, .{})`,
  is rewritten all the same.
- **arguments it would read in another order**:
  `run.addPrefixedDirectoryArg(b.fmt(...), b.path("."))` becomes
  `run.addDirectoryArg2(b.path("."), .{ .prefix = b.fmt(...) })`, which
  reads the path first; with two calls that may matter, so it is left. Put
  one in a `const` first.
- **a builtin function**: `@intFromEnum` and `@enumFromInt`, which `zig
  fmt` rewrites. `--fix` rewrites `@intFromFloat` itself.

```zig
const std = @import("std");
pub fn label(gpa: std.mem.Allocator, buf: []u8, name: []const u8) ![]u8 {
    const dot = std.mem.findScalar(u8, name, '.') orelse name.len;
    @memmove(buf[0..dot], name[0..dot]);
    return gpa.print("{s}!", .{buf[0..dot]});
}
```

On a large tree take a part at a time: `--only std.mem` narrows a run,
and a `--fix`, to one name and what is under it, and `--removed-by
0.18.0` to what std says is gone by that Zig, which is what to do first.
`--zig <release>` judges the code against a release zigdep's history
has, without that Zig installed: `zigdep --zig 0.16.0 .` is what this
code looks like to 0.16.0. It is no `--fix`: fix with that Zig.

### allow

A use that has to stay says why, in a comment directly above its line:

```zig
const std = @import("std");

pub fn firstSpace(text: []const u8) ?usize {
    // zigdep: allow deprecated this file is also built with Zig 0.16
    return std.mem.indexOfScalar(u8, text, ' ');
}
```

The reason is required and may run on over the comment lines below it.
An allow comment that suppresses nothing (the use is gone, there is no
reason, it sits at the end of a line of code) is reported itself, as
`allow`, so it cannot outlive what it excused.

A project's own deprecations count too: mark one with a doc line that
starts `Deprecated:` (or `DEPRECATED:`, `@deprecated`) and names what to
use in backticks, and its callers, in files that import it by path, are
told.

Allow a use only when the new name cannot be written: the file is built
with an older Zig too, or the code is generated. "It still compiles" is
what deprecated means, and is no reason.

### baseline

A tree written before a deprecation has uses that cannot all be fixed
today. If the project has a `deprecated.baseline`, run `zigdep --check
<paths>` in place of `zigdep <paths>`: it passes over what the baseline
holds, a count for each file and name, and reports only what is new. Then:

- A finding under `--check` is yours to fix: you added a use of a
  deprecated name, or one more of a name the file already used. Every
  use of that name in the file is shown, since a count cannot say which
  is the new one; fix the one you wrote, or any of them.
- `--update-baseline` is for taking the baseline down after uses were
  fixed, which `--check` says on stderr when it can be done. It refuses
  to write a baseline that would hold more than it does. `--raise` lets
  more in, and is a person's call, not a way to make a finding go away:
  ask before using it.
- `zigdep --fix --check <paths>` rewrites what can be rewritten first.
- `zigdep --check --diff HEAD <paths>` narrows that to the lines you
  changed: where a name has one use too many, it shows those on changed
  lines, which is where the one you wrote is.

### output

`--format json` writes one array, an object a finding: `path`, `line`,
`column`, `rule`, `item` (the name, written out from its module),
`replacement`, `removal` (`when` and `version`, or null), `confidence`
(`exact`, or `inferred` for a name reached through a value), `fixable`
(whether `--fix` rewrites it), `message`, `hint`. `--format github`
writes GitHub Actions annotations. `zigdep list --format json` and
`--format md` give the list as an array and as a table.

### build

To make it part of the project's tests, run it from `build.zig`, with the
zig that runs the build, so that it reads that Zig's standard library:

```zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const zigdep = b.addSystemCommand(&.{ "zigdep", "build.zig", "src", "--zig-exe", b.graph.zig_exe });
    b.step("zigdep", "Fail on a use of a deprecated name").dependOn(&zigdep.step);
}
```

To have it run after every edit, without being asked, `docs/agents.md`
in zigdep's repository has a Claude Code hook: it runs `zigdep --diff
HEAD` on each `.zig` file edited and hands the findings to the model.

## What catches agents out

- **Writing from memory.** The name you are sure of is the one to ask
  about. `zigdep list <part>` first.
- **Trusting a green build.** Deprecated names compile. Only zigdep says.
- **`@typeInfo(T).Struct.fields`.** zigdep does not follow `@typeInfo`.
  Its tags are lowercase since 0.14 (`.@"struct"`), and since 0.17 a
  struct's fields are `field_names` and `field_types`, side by side
  (`zigdep explain std.lang.Type.Struct`).
- **Trusting silence.** See "What it does not see".
- **The wrong Zig.** zigdep reads the std of the `zig` on the PATH. If
  the project builds with another, name it with `--zig-exe`.
- **Renaming by hand what `--fix` does**, and renaming with a search and
  replace: `dupe` is deprecated on `std.Build` and fine on an allocator.
- **Allowing instead of fixing.** An allow comment is for a use that
  cannot change, with the reason why.
