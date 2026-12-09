# zigdep

**Finds uses of names Zig has deprecated or removed, and says what to use
instead.**

Zig's standard library and language change with every release. Code
written from memory of an older one, by a person or a model, keeps using
names that are deprecated or gone. zigdep reads your `.zig` files with the
compiler's own parser and reports each such use, judged by the standard
library of the Zig you build with.

```console
$ zigdep src build.zig
build.zig:9:38: deprecated: std.builtin.OptimizeMode, use std.lang.Optimize
    hint: to be removed after 0.18.0
src/main.zig:5:21: removed: std.io.getStdOut was removed in 0.15.1, use std.Io.File.stdout
src/text.zig:5:25: deprecated: std.mem.indexOfScalar, use std.mem.findScalar
src/text.zig:11:31: deprecated: std.array_list.Managed
    hint: use std.ArrayList, the allocator passed to each method
src/text.zig:20:20: deprecated: std.fmt.allocPrint, use std.mem.Allocator.print
```

No build step, nothing to configure, and no output when there is nothing
to report.

> **Status:** early (0.3), for Zig 0.17.1.

## Install

| Where | How |
|---|---|
| macOS, Linux | `brew install kmoneil/tap/zigdep` |
| Windows | `scoop bucket add kmoneil https://github.com/kmoneil/scoop-bucket` then `scoop install kmoneil/zigdep` |
| Anywhere | a binary from the [latest release](https://github.com/kmoneil/zigdep/releases/latest) |
| From source | `zig build -Doptimize=safe` with Zig 0.17.1, which leaves it in `zig-out/bin/` |
| In your `zig build` | as a package, with nothing installed: [docs/ci.md](docs/ci.md) |

Homebrew and Scoop move to each release by themselves, after checking every
file's build provenance. Each release carries a binary for Linux, macOS and
Windows on x86-64 and arm64, named
`zigdep-<linux|darwin|windows>-<amd64|arm64>` (`.exe` on Windows), with
`SHA256SUMS` and a build-provenance attestation for every file.

<details>
<summary>Verify a download</summary>

On an Apple-silicon Mac, for example:

```sh
curl -fLO https://github.com/kmoneil/zigdep/releases/latest/download/zigdep-darwin-arm64
curl -fLO https://github.com/kmoneil/zigdep/releases/latest/download/SHA256SUMS
shasum -a 256 --check --ignore-missing SHA256SUMS
gh attestation verify zigdep-darwin-arm64 --repo kmoneil/zigdep
chmod +x zigdep-darwin-arm64 && mv zigdep-darwin-arm64 /usr/local/bin/zigdep
```

A binary downloaded with a browser on macOS is quarantined; clear it with
`xattr -d com.apple.quarantine zigdep`. `curl` does not set the flag.

Releases are reproducible: a tag built with the Zig its `build.zig.zon`
names as `minimum_zig_version`, from ziglang.org, gives the same bytes
wherever it is built (`zig build release`), and CI builds every change
on Linux and on macOS and compares them.

</details>

## Quick start

```sh
zigdep src build.zig            # report every use
zigdep --fix src build.zig      # rewrite the uses that can be rewritten safely
zigdep --diff HEAD src          # only what your uncommitted edits touched
zigdep list std.mem             # what is deprecated under a name, before writing code
zigdep explain std.mem.split    # one name: what it is now, and its history
```

## What it finds

| What | Example | Reported |
|---|---|---|
| std names marked deprecated, written out or through an alias | `std.mem.indexOf`, `mem.indexOf` | use `std.mem.find` |
| Methods and fields through a value of a known type | `b.lazyDependency(...)` | use `std.Build.dependencyLazy` |
| Fields, enum tags and decl literals | `.optimize = .ReleaseSafe` | use `.safe` |
| Optimize modes by their old names in a flag | `"-Doptimize=ReleaseSafe"`, `"-OReleaseFast"` | use `"-Doptimize=safe"` |
| `T{}` for types made with `.empty` or `.init` | `std.AutoHashMapUnmanaged(u32, u32){}` | use `.empty` |
| Deprecated builtins | `@intFromEnum(x)` | use `@backingInt` or `@bitCast` |
| Builtins the language dropped | `@setCold(true)` | removed in 0.14.0, use `@branchHint(.cold)` |
| Syntax the language dropped | `a ** n`, `usingnamespace` | a hint on the parse error |
| std names that are gone | `std.io.getStdOut()` | removed in 0.15.1, use `std.Io.File.stdout` |
| Your project's own deprecated declarations | `/// Deprecated: use parseFast.` | use `parseFast` |

Removed names are known for every release from 0.11.0, from a history of
each release's standard library built into zigdep.

What it does not see:

- a value whose type would take running code to know: an `anytype`, what
  a `for` captures, the result of a generic's method;
- a type from another file of your project;
- deprecations in your dependencies;
- a file reached through a symlink under a directory named, as zigvet
  and gnarl do not follow one either (named outright, it is checked).

Nothing is matched by name alone (`allocator.dupe` is not
`std.Build.dupe`), and where zigdep cannot tell what a name is, it says
nothing. [docs/findings.md](docs/findings.md) has the details.

## Fixing findings

`--fix` rewrites a use only where the code keeps its meaning:

- the new name is the same declaration renamed: `std.mem.indexOf` to
  `std.mem.find`;
- the old function only passes its arguments on:
  `std.fmt.allocPrint(gpa, f, args)` to `gpa.print(f, args)`, and
  `run.addPrefixedArtifactArg("--bin=", exe)` to
  `run.addArtifactArg2(exe, .{ .prefix = "--bin=" })`;
- `@intFromFloat(x)` to `@trunc(x)`;
- `std.mem.copyForwards(u8, buf, text)` to
  `@memmove(buf[0..text.len], text)`.

```console
$ zigdep --fix --dry-run src     # show the diff, write nothing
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

The rest is left for you, and reported. Run `zig fmt` afterwards, since
new names are seldom the old ones' length.

## Adopting it on an existing codebase

You don't have to fix everything first.

**Hold today's findings in a baseline**, so only new ones fail. Commit
`deprecated.baseline`: its diff is the debt going down.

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

A baseline holds deprecated names. One that is gone, as
`std.io.getStdOut` is here, is reported until it is changed.

**Or check only the lines a change touched:**

```sh
zigdep --diff HEAD src             # uncommitted edits
zigdep --diff origin/main... src   # this branch's changes
```

**Or take a big tree a part at a time:** `--only std.mem` reports only
uses under one name, and `--removed-by 0.18.0` only what is gone by that
release.

## Allowing a use

A use that has to stay says why, on the line above it:

```zig
// zigdep: allow deprecated this file is also built with 0.16
const at = std.mem.indexOfScalar(u8, text, ' ');
```

The reason is required. An allow comment that suppresses nothing is
reported itself.

[docs/usage.md](docs/usage.md) has the whole of `--fix`, the baseline,
`--diff` and allow comments.

## Looking names up

Before writing code, ask what to use. `zigdep list` prints every name the
Zig in use deprecates, a line each, short enough to hand a model as
context; `zigdep explain` tells one name's story.

```console
$ zigdep list std.Build.Step.Run
std.Build.Step.Run.StdIo.zig_test -> std.Build.Step.Run.StdIo.protocol
std.Build.Step.Run.addArtifactArg -> std.Build.Step.Run.addArtifactArg2
std.Build.Step.Run.addDecoratedDirectoryArg -> std.Build.Step.Run.addDirectoryArg2
...
$ zigdep explain std.builtin.OptimizeMode std.mem.split
std.builtin.OptimizeMode: deprecated in Zig 0.17.1
  use: std.lang.Optimize
  removal: to be removed after 0.18.0
  declared: /usr/lib/zig/std/lang.zig:109
  doc:
    Deprecated, to be removed after 0.18.0
  history: in 0.11.0 or before to now, deprecated from 0.17.0 (use std.lang.Optimize) (of the releases from 0.11.0 to 0.17.1)
std.mem.split: Zig 0.17.1 has no `split` in `std.mem`
  history: in 0.11.0 or before to 0.14.1, deprecated from 0.11.0 (use std.mem.splitSequence), a compile error from 0.14.0; gone in 0.15.1 (of the releases from 0.11.0 to 0.17.1)
```

`zigdep explain` exits 1 if a name is deprecated, gone or not there.

## Which Zig it checks against

By default, the standard library of the `zig` on your PATH.

| Option | What it does |
|---|---|
| `--zig-exe <path>` | ask another zig |
| `--zig-lib-dir <dir>`, or `ZIG_LIB_DIR` | read `<dir>/std`, and ask no zig |
| `--zig <version>` | judge against a release zigdep knows, without installing it: the upgrade's to-do list |

With no zig at all (a CI job that only lints), zigdep judges against
`build.zig.zon`'s `minimum_zig_version` by its history alone, and sees
fewer names. [docs/zig-versions.md](docs/zig-versions.md) has the details.

## Output and exit status

`--format github` writes GitHub Actions annotations, and `--format json`
one array ([docs/output.md](docs/output.md)). `--summary` adds a line on
stderr: how many files were checked, against which Zig, and what was
reported.

| Exit | When |
|---|---|
| 0 | nothing was reported |
| 1 | a finding or a parse error was |
| 2 | a usage error, a path that could not be read or holds no `.zig` file, or `--diff` when git cannot say what changed |

## In CI and `zig build`

[docs/ci.md](docs/ci.md) has a `zig build` step, with zigdep on the PATH
or as a package, and the commands for a pull request.

## For AI agents

A model's knowledge of Zig is older than the Zig it writes for, so the
names it is surest of are the ones most likely to be deprecated. `zigdep
skill` prints what an agent needs: to ask before writing, to run zigdep
after each change, and how to read and fix a finding.

```console
$ zigdep skill --install .claude/skills
wrote .claude/skills/zigdep/SKILL.md
```

The file written has the agent run `zigdep skill`, so it is never older
than the zigdep installed. [docs/agents.md](docs/agents.md) also has a
Claude Code hook that runs `zigdep --diff HEAD` after each edit and hands
the findings to the model.

## Developing

Zig 0.17.1, no dependencies. `zig build test` runs the tests and the
project's own checks, and needs [zigvet](https://github.com/kmoneil/zigvet)
and [gnarl](https://github.com/kmoneil/gnarl) on the PATH.
[docs/developing.md](docs/developing.md) covers the test cases, the corpus
of public projects, the compiler as ground truth, and the pass for a new
Zig release.

## License

Apache-2.0; see [LICENSE](LICENSE).
