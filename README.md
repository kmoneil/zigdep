# zigdep

**Uses of names Zig has deprecated or removed, with what to use instead.**

Zig's standard library and language change with every release, and code
written from memory of an older one, a person's or a model's, keeps using
names that are deprecated or gone. zigdep reads `.zig` files with
`std.zig.Ast`, the compiler's own parser, and reports each such use: no
build, nothing to configure, and nothing printed when there is nothing to
say.

```console
$ zigdep src build.zig
src/text.zig:12:20: deprecated: std.mem.indexOfScalar, use std.mem.findScalar
src/text.zig:31:25: deprecated: std.fmt.allocPrint, use std.mem.Allocator.print
build.zig:9:26: deprecated: std.builtin.OptimizeMode, use std.lang.Optimize
    hint: to be removed after 0.18.0
```

In development. What it reports today: a path written out from `std`
(`std.mem.indexOf`), or through a name bound to part of it (`const mem =
std.mem;`, then `mem.indexOf`), that passes through a declaration the
standard library marks deprecated, and the same for the compiler's
`builtin` module (`builtin.os`). What is deprecated is read from the std of
the Zig in use, so it is true for the compiler that builds the code.
Nothing is matched by name: `allocator.dupe` is not `std.Build.dupe`.

A deprecated method or field reached through a value is reported when the
file says what the value is:

```console
$ zigdep build.zig
build.zig:31:11: deprecated: std.Build.lazyDependency (b is a std.Build), use std.Build.dependencyLazy
build.zig:44:9: deprecated: std.Build.Step.Run.addDirectoryArg (run is a std.Build.Step.Run), use std.Build.Step.Run.addDirectoryArg2
```

The type is read from a parameter's type or an annotation, from an
initializer that names it (`T{ ... }`, `@as(T, ...)`, `T.init(...)`), from
the return type of the function called (`b.addRunArtifact(exe)`), from a
field's type, and from what an `if` or a `while` captures. A value whose
type would take running code to know (an `anytype`, what a `for` captures,
the result of a generic's method) is not reported, and neither is a type
from another file of the project.

A field, an enum tag or a decl literal written with no path is reported
where the code says what it is a member of: an annotation, `T{ ... }`, an
argument of a function whose parameter type is written
(`b.createModule(.{ .optimize = .ReleaseSafe })` reaches
`std.lang.Optimize.ReleaseSafe`, use `.safe`), an assignment, or a
comparison, where a decl literal does not compile at all:
`builtin.mode == .Debug` is `removed`, use `.debug`. An `anytype`
parameter says nothing: the options of `b.dependency` are not checked.

A project's own names are held to its own doc comments the same way: what a
checked file imports by path is read beside it, and a use of a declaration
marked deprecated there is reported, in any file that reaches it and in the
one that declares it, with what the comment says to use. A doc line counts
when it starts `Deprecated` and then punctuation or `in favor of`
(`Deprecated: use parseFast.`), or starts `DEPRECATED` or `@deprecated`, or
says "This function is deprecated"; "Deprecated options are left out" is
the word, not a marker. A use from inside another deprecated declaration is
not reported: the two go together. Named imports, wired in `build.zig`, are
not followed.

Default initialization, `T{}` or `.{}`, is reported for the types std says
are to be made with `.empty` or `.init` (a hash map, `std.enums.EnumMap`,
`std.heap.ArenaAllocator.State`), and a deprecation std gives no word on
ends with a hint from std's source: `std.array_list.Managed`, use
`std.ArrayList`, the allocator passed to each method. Both come from a list
the tests hold to the std it names, `src/overlay.zon`.

The builtin functions the language deprecates are reported too
(`@intFromEnum`, use `@backingInt` or `@bitCast`), with a hint for those
`zig fmt` rewrites on its own.

A builtin function the language no longer has (`@Type`, `@cImport`,
`@setCold`) is reported as `removed` with what the release notes say to
write, and a parse error caused by syntax that is gone (`a ** n`,
`usingnamespace`, the capture of `errdefer`) gets a hint saying so: the
parser's own message for `**` is that `*` has whitespace on one side.

A name the Zig in use no longer has is reported as `removed`, with when it
went and what took its place, where the history zigdep is built with has
it (every release from 0.11.0):

```console
$ zigdep src
src/main.zig:9:16: removed: std.io.getStdOut was removed in 0.15.1, use std.Io.File.stdout
src/text.zig:14:20: removed: std.mem.split was removed in 0.15.1 (deprecated since 0.11.0), use std.mem.splitSequence
```

What replaced a name std removed without a word of it comes from the
release notes, in a list the tests hold to the history. A name no release
had is a typo or the code's own, and is left to the compiler.

## Usage

```
zigdep [--exclude <path>]... [--format <format>] [--summary]
       [--only <name>] [--removed-by <version>] [--diff <ref>]
       [--fix [--dry-run]] [--check | --update-baseline [--raise]]
       [--zig-exe <path> | --zig-lib-dir <dir>] [--zig <version>]
       <path>...
zigdep list [--format text|md|json] [<name>]
zigdep explain <name>...
zigdep skill [<topic>... | --all | --install <dir>]
zigdep --version | --help
```

A file is checked whatever its extension. A directory is walked for `.zig`
files, skipping hidden files and directories, `zig-out` and `zig-pkg`.

The standard library read is the one the `zig` on the PATH says it has
(`zig env`). `--zig-exe` asks another zig; `--zig-lib-dir`, or `ZIG_LIB_DIR`
in the environment, names the directory that holds `std/` and asks none.

`--zig 0.16.0` judges the code against a release of the history zigdep
embeds rather than the standard library read: what that release
deprecated, what it no longer had, and what was there then that the std
read has lost. The std read still says what each name in the code is, so
it is "what does this code look like to Zig 0.16.0" without that Zig
installed, and once a zigdep knows a newer release, `--zig` with it is the
upgrade's to-do list. What the history does not hold is as the std read
marks it: fields and enum tags, and the `builtin` module. A name newer
than the release is judged as the std read has it, and `--fix` and
`--update-baseline` are for the Zig installed, so do not go with it. The
run says on stderr which release it judged against, as `--summary` and
JSON's `zig` do. A release the history lacks is exit 2, naming those it
has.

With no zig on the PATH and none named (a CI job that only lints, a
hook in a container), a check is judged against the release `--zig`
names, or else the one `build.zig.zon`'s `minimum_zig_version` names, by
the history alone, and says so. With no std to read, only std names
written out in full are seen (`std.mem.indexOf`, not `mem.indexOf`
through a local alias, nor a method through a typed value), and nothing
of `builtin` or the builtin functions: on the author's projects that kept
72% to 99% of the findings, and reported none the full run did not; on
code heavy with `builtin.os` far fewer. `--fix` and `--update-baseline`
want the zig.

A std newer than every release the history has (a master build, its
version asked of its zig) is judged as it is, and a name the newest
release had that it lacks is `removed after` that release. A file of
another Zig's std in syntax zigdep's parser does not take (master's
`bitpack struct`, an older std's `a ** n`) is read mended; one with a
`usingnamespace` is left unread, since the names it brought in would
look gone.

`--format github` writes the reports as GitHub Actions annotations, and
`--format json` as one array; [docs/output.md](docs/output.md) lists its
fields. `--summary` adds a line on stderr: how many files were checked,
against which Zig, and what was reported.

On a large tree, `--only std.mem` reports only uses of that name and of
what is under it, and `--removed-by 0.18.0` only uses of what the standard
library says is gone by that Zig, so the work can be taken a part at a
time.

Before writing code, `zigdep list` prints every name the Zig in use
deprecates with what to write in its place, a line each (245 for Zig
0.17.1), and `zigdep list std.Build` only those under one name: short
enough to hand a model as context. `--format md` and `--format json` give
the same as a table and as an array.

```console
$ zigdep list std.Build.Step.Run
std.Build.Step.Run.StdIo.zig_test -> std.Build.Step.Run.StdIo.protocol
std.Build.Step.Run.addArtifactArg -> std.Build.Step.Run.addArtifactArg2
std.Build.Step.Run.addDecoratedDirectoryArg -> std.Build.Step.Run.addDirectoryArg2
(twelve more)
$ zigdep explain std.builtin.OptimizeMode @intFromEnum std.mem.find std.mem.split
std.builtin.OptimizeMode: deprecated in Zig 0.17.1
  use: std.lang.Optimize
  removal: to be removed after 0.18.0
  declared: /usr/lib/zig/std/lang.zig:109
  doc:
    Deprecated, to be removed after 0.18.0
  history: in 0.11.0 or before to now, deprecated from 0.17.0 (use std.lang.Optimize) (of the releases from 0.11.0 to 0.17.1)
@intFromEnum: deprecated in Zig 0.17.1
  use: @backingInt or @bitCast
  zig fmt: rewrites it to @backingInt
std.mem.find: not deprecated in Zig 0.17.1
  history: in 0.16.0 to now (of the releases from 0.11.0 to 0.17.1)
std.mem.split: Zig 0.17.1 has no `split` in `std.mem`
  history: in 0.11.0 or before to 0.14.1, deprecated from 0.11.0 (use std.mem.splitSequence), a compile error from 0.14.0; gone in 0.15.1 (of the releases from 0.11.0 to 0.17.1)
```

`zigdep explain` exits 1 if a name it was given is deprecated, gone or not
there, and 0 if every one is a name to write.

For a std path, `history:` says which releases from 0.11.0 had it, from
when they marked it deprecated and what they said to use, and the release
it was gone from: read from the std of every release when zigdep was
built, so it answers for a name the Zig in use no longer has. Where a name
went with no word from std of what replaced it (`std.io.getStdOut`,
`std.fs.cwd`), what the release notes say is added, from a list the tests
hold to the history.

`zigdep --fix` rewrites a use only where the code keeps its meaning:

- the new name is the same declaration under another name
  (`std.mem.indexOf` is `std.mem.find`, `std.fs.path` is
  `std.Io.Dir.path`);
- the old function does nothing but pass its arguments on, so a call of it
  is a call of what it calls: `std.fmt.bufPrint(buf, f, args)` becomes
  `std.mem.print(buf, f, args)`, and `std.fmt.allocPrint(gpa, f, args)`
  becomes `gpa.print(f, args)`;
- `@intFromFloat`, which the language reference says is `@trunc`: it
  becomes `@trunc`, and around `@floor`, `@ceil`, `@round` or `@trunc` it
  goes, as they give an integer where the result is one.

It then reports what is left, and says on stderr how many it rewrote and
how many it left, by why:

```console
$ zigdep --fix --dry-run src     # the diff, and nothing written
$ zigdep --fix src
src/text.zig:31:13: deprecated: std.mem.copyForwards: use @memmove instead
zigdep: rewrote 212 uses in 40 files, left 3 (reached through a value 2, no replacement named 1)
```

Left for a person: a replacement that is another declaration, a member
reached through a value, `@intFromEnum` and `@enumFromInt` (which `zig fmt`
rewrites), and a use under an allow comment. A file is written whole or not
at all, and only if what it becomes
still parses and has nothing left that `--fix` would rewrite. A new name is
seldom the old one's length, so run `zig fmt` after: a line it had set in
columns may need setting again.

A tree written before a deprecation cannot be clean on the day it takes
zigdep up. `zigdep --update-baseline <paths>` writes `deprecated.baseline`:
for each file, each deprecated name it uses and how many times. `zigdep
--check <paths>` then passes over what that holds and fails only on what
is new, a name a file did not use or more uses of one than it had:

```console
$ zigdep --update-baseline build.zig src
zigdep: wrote deprecated.baseline: 98 uses of deprecated names in 31 files
$ zigdep --check build.zig src
src/text.zig:12:20: deprecated: std.mem.indexOfScalar, use std.mem.findScalar
src/text.zig:40:22: deprecated: std.mem.indexOfScalar, use std.mem.findScalar
zigdep: src/text.zig: 2 uses of std.mem.indexOfScalar, and deprecated.baseline holds 1
```

It counts and does not hold lines, so code that moves does not fail the
check, and every use of the name is shown when there is one too many,
since no count says which is the new one. Where a file has fewer than the
baseline holds, `--check` says so and `--update-baseline` takes it down.
An update only takes it down: where it would hold more uses than it does,
it names them, writes nothing and exits 1. `--update-baseline --raise`
lets them in, for the day a new Zig deprecates more names. Commit the
file: its diff is the debt going down. A file that does not
parse and an allow comment that suppresses nothing are reported whatever it
holds.

The other way in is to look only at what a change touched. `zigdep --diff
<ref> <paths>` reports only what is on a line changed since a commit, as
`git diff <ref>` shows it, uncommitted edits included: `--diff HEAD` for an
edit not yet committed, `--diff origin/main` for a branch. A file git does
not track, and does not ignore, has every line changed; a file git sees
moved has only the lines it changed. It narrows as `--only` does: what is
not on a changed line is not reported, does not count toward the exit
status, and is not rewritten by `--fix`.

```console
$ zigdep --diff HEAD build.zig src
src/text.zig:40:22: deprecated: std.mem.indexOfScalar, use std.mem.findScalar
```

An allow comment that suppresses nothing is reported when its line, or the
line it excuses, changed, and one the change deleted brings out the use it
excused, which is reported. A changed file that does not parse is reported
whatever line its error is on. With `--check`, the baseline has the file
whole first, then the lines: a use moved onto a changed line is still held,
and where a name has one use too many, only its uses on changed lines are
shown. Outside a git work tree, or with a ref git does not know, it exits
2 and says which.

`--diff origin/main` holds what `main` changed since the branch left it, as
well as the branch's own changes, as `git diff origin/main` does. For the
branch's alone, `--diff origin/main...` compares with the commit it left
`main` from, as git's three dots do.

A use that has to stay says why, on the line above it:

```zig
// zigdep: allow deprecated this file is also built with 0.16
const at = std.mem.indexOfScalar(u8, text, ' ');
```

The reason is required, and may run on over the comment lines that follow.
An allow comment that suppresses nothing (the use is gone, it gives no
reason, it names no rule, or it sits at the end of a line of code) is
reported itself, as `allow`.

**Exit status:** 0 if nothing was reported, 1 if a finding or parse error
was, 2 on a usage error, a path that could not be read or holds no `.zig`
file to check, or with `--diff` when git cannot say what changed.

## For AI agents

A model's knowledge of Zig is older than the Zig it writes for, so the
names it is surest of are the ones most likely to be deprecated. `zigdep
skill` prints what an agent needs: to ask before writing (`zigdep list
std.Build`, `zigdep explain <name>`), to run zigdep after each change, how
to read and fix a finding, and what zigdep does not see. `zigdep skill
<topic>` prints a part (`findings`, `fix`, `allow`, `baseline`, `output`,
`build`), and
the tests run every example in it.

```console
$ zigdep skill --install .claude/skills
wrote .claude/skills/zigdep/SKILL.md
```

The file written says when to load the skill and has the agent run `zigdep
skill`, so it is never older than the zigdep installed.

A Claude Code hook runs `zigdep --diff HEAD` after each edit to a `.zig`
file and hands the findings to the model, which fixes them in its next
step: [docs/agents.md](docs/agents.md) has the script and the settings.
[docs/ci.md](docs/ci.md) has the `zig build` step, as a program on the
PATH or as a package, and the commands for a pull request.

## Developing

Zig 0.17.1, no dependencies. `zig build test` runs the tests, `zig fmt
--check`, zigdep and [zigvet](https://github.com/kmoneil/zigvet) over the
source and [gnarl](https://github.com/kmoneil/gnarl)'s complexity check, so
zigvet and gnarl need to be on the PATH.

Code nobody here wrote is the measure. `scripts/wild-corpus.sh` makes
shallow clones of fourteen public Zig projects in `.wild/` and prints
their directories. `scripts/corpus-diff.sh --base <ref> <dir>...` runs two
builds of zigdep over them and prints only the findings that differ, and
each build's time: run it before a change to the index, the markers or
the resolver. Before a release, `scripts/read-sample.sh` picks fifty
findings at random, exact and inferred, each with the lines above it, to
be read by hand and marked right or wrong.

A read sample says whether findings are right, not what is missing.
`scripts/ground-truth/` asks the compiler: every deprecated declaration
of the installed std is made a `@compileError` in a copy of the lib dir
(a function an inline one, so each call errors where it is), its value
kept under a twin's name; each round compiles a project against the copy
and rewrites each use the compiler names to the twin, until a round names
none, and then the uses are held to zigdep's findings. Only code the
build analyses counts, and the project is one of the user's own, since
building it runs its build.zig. On memcap (37 files, 103 findings) it saw
83 uses and zigdep reported 82; the one missed, an enum literal in
`[_]T{ ... }`, is now found.

`tools/fetch-std` fetches the standard library of every release
`tools/zig-versions.zon` names into `_std/<version>/`, each tarball
checked against the SHA-256 pinned there before anything in it is read,
for the history of what each release had. `--master` adds the newest
master build.

`tools/new-zig <version>` is the pass to make when a Zig is released, done
the same way each time, and `tools/new-zig master` is a look at the next
one. It adds the release to the manifest and fetches its std, downloads
that compiler for this machine (checked against index.json), writes the
golden list of its std (`zig build golden`) with the diff against the last,
holds the table of deprecated builtins to its language reference, builds
and tests zigdep with it, makes the history with it newest and lists the
paths it dropped that nothing marked (`history-gen --unmarked`), compiles
each deprecated and fix case with it, and checks the wild corpus against
it. It ends with a checklist: what it did, what to read, what to do by
hand.

`test/cases/` holds the cases, in the form of the Zig compiler's own: source,
then `// error` and the findings expected, or `// compile`. Each is compiled
too: one under `deprecated/` has to compile. `test/golden/` holds how every
deprecation marker in std is read, a line a declaration. `zig build test
-Dupdate` rewrites expectations that moved and the golden list; read the
diff.

## License

Apache-2.0; see [LICENSE](LICENSE).
