---
title: What it reports
nav_order: 3
---

# What zigdep reports, and how it knows
{: .no_toc }

1. TOC
{:toc}

zigdep parses each file with `std.zig.Ast`, the compiler's own parser, and
follows each name it uses into the standard library of the Zig in use
([zig-versions.md](zig-versions.md) says which). What is deprecated is
read from that std, so it is true for the compiler that builds the code.
Nothing is matched by name alone: `allocator.dupe` is not
`std.Build.dupe`. Where zigdep cannot tell what a name is, it says
nothing.

## Paths from std and builtin

A path written out from `std` (`std.mem.indexOf`), or through a name bound
to part of it (`const mem = std.mem;`, then `mem.indexOf`), is reported
when it passes through a declaration the standard library marks
deprecated. The same goes for the compiler's `builtin` module
(`builtin.os`).

## Methods and fields through a value

A deprecated method or field reached through a value is reported when the
file says what the value is:

```console
$ zigdep build.zig
build.zig:11:11: deprecated: std.Build.lazyDependency (b is a std.Build), use std.Build.dependencyLazy
build.zig:15:9: deprecated: std.Build.Step.Run.addDirectoryArg (run is a std.Build.Step.Run), use std.Build.Step.Run.addDirectoryArg2
```

The type is read from:

- a parameter's type, or an annotation;
- an initializer that names it: `T{ ... }`, `@as(T, ...)`, `T.init(...)`;
- the return type of the function called: `b.addRunArtifact(exe)`;
- a field's type;
- what an `if` or a `while` captures.

A value whose type would take running code to know is not reported: an
`anytype`, what a `for` captures, the result of a generic's method. Nor is
a type from another file of the project.

## Fields, enum tags and decl literals

A field, an enum tag or a decl literal written with no path is reported
where the code says what it is a member of:

- an annotation, on a declaration or on a field with a default, or
  `T{ ... }`;
- an argument of a function whose parameter type is written:
  `b.createModule(.{ .optimize = .ReleaseSafe })` reaches
  `std.lang.Optimize.ReleaseSafe`, use `.safe`;
- an assignment;
- a comparison, where a decl literal does not compile at all:
  `builtin.mode == .Debug` is `removed`, use `.debug`.

An `anytype` parameter says nothing: the options of `b.dependency` are not
checked.

## Optimize modes named in a flag

A string literal that is a whole flag naming an optimize mode by a
declaration std marks deprecated is reported, and `--fix` writes the
mode's own name: `"-Doptimize=ReleaseSafe"`, use `"-Doptimize=safe"`, and
`"-OReleaseFast"`, use `"-Ofast"`. std.Build reads `-Doptimize=` with
`std.lang.Optimize.fromString`, which is deprecated with those names, and
`zig build-exe --help` lists only the new ones. Only the whole literal: a
name with nothing around it (`"ReleaseSafe"`) could be anything, and a
flag built up from parts (`"-O" ++ mode`), or one in a shell script or a
CI workflow, is not seen.

## Default initialization, and hints from std's source

`T{}` or `.{}` is reported for the types std says are to be made with
`.empty` or `.init`, as a field's default too. Which types those are is
the Zig's to say: none before 0.14, and under `--zig 0.15.2`, those 0.15.2
names:

```
src/map.zig:13:13: deprecated: std.hash_map.HashMapUnmanaged: default initialization is deprecated, use .empty
```

A deprecation std gives no word on ends with a hint from std's source:
`std.array_list.Managed`, use `std.ArrayList`, the allocator passed to
each method. So does one whose words are too little to write from:
`std.unicode.utf8Decode`, which std calls an awkward API, gets what to
use for each way it is used, and `std.meta.fieldNames`, "use
@typeInfo", gets the field to read. So does one whose replacement is
another declaration, made or used another way: `std.heap.DebugAllocator`,
use `std.heap.SafeAllocator`, gets how to make the new one and what its
`deinit` returns. All come from a list the tests hold to the std it names,
`src/overlay.zon`, and `explain` prints the hint too.

## Builtin functions

- Deprecated ones are reported with what to use (`@intFromEnum`, use
  `@backingInt` or `@bitCast`), and a hint for those `zig fmt` rewrites
  on its own.
- One the language no longer has (`@Type`, `@cImport`, `@setCold`) is
  `removed`, with what the release notes say to write:

```
src/meta.zig:8:5: removed: @setCold was removed in 0.14.0, use @branchHint(.cold)
```

## Syntax that is gone

A parse error caused by syntax the language dropped (`a ** n`,
`usingnamespace`, the capture of `errdefer`) gets a hint saying so. The
parser's own message for `**` is only that `*` has whitespace on one
side.

## Names that are gone

A name the Zig in use no longer has is reported as `removed`, with when it
went and what took its place, where the history zigdep is built with has
it (every release from 0.11.0):

```console
$ zigdep src
src/main.zig:5:21: removed: std.io.getStdOut was removed in 0.15.1, use std.Io.File.stdout
src/text.zig:6:22: removed: std.mem.split was removed in 0.15.1 (deprecated since 0.11.0), use std.mem.splitSequence
```

The history is read from the std of every release when zigdep is built.
Where a name went with no word from std of what replaced it
(`std.io.getStdOut`, `std.fs.cwd`), the replacement comes from the release
notes, in a list the tests hold to the history. A name no release had is a
typo or the code's own, and is left to the compiler.

## A project's own deprecated declarations

A project's own names are held to its own doc comments the same way. What
a checked file imports by path is read beside it, and a use of a
declaration marked deprecated there is reported, in any file that reaches
it and in the one that declares it, with what the comment says to use.

A doc line is a marker when it:

- starts `Deprecated`, then punctuation or `in favor of`
  (`Deprecated: use parseFast.`);
- starts `DEPRECATED` or `@deprecated`;
- says "This function is deprecated".

"Deprecated options are left out" is the word, not a marker. A use from
inside another deprecated declaration is not reported: the two go
together. Named imports, wired in `build.zig`, are not followed, so a
dependency's deprecations are not seen.
