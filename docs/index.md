---
title: Home
nav_order: 1
permalink: /
---

# zigdep

**Finds uses of names Zig has deprecated or removed, and says what to use
instead.**
{: .fs-6 .fw-300 }

Zig's standard library and language change with every release. Code
written from memory of an older one, by a person or a model, keeps using
names that are deprecated or gone. zigdep reads your `.zig` files with the
compiler's own parser and reports each such use, judged by the standard
library of the Zig you build with.

[Get started](#get-started){: .btn .btn-primary .mr-2 }
[What it reports](findings.md){: .btn .mr-2 }
[GitHub](https://github.com/kmoneil/zigdep){: .btn }

- **True for your compiler.** What is deprecated is read from the
  standard library of the Zig in use, so a finding holds for the compiler
  that builds the code.
- **Names that are gone, too.** A history of each release's standard
  library from 0.11.0 is built in: a removed name is reported with the
  release that dropped it and what to use.
- **Nothing by name alone.** `allocator.dupe` is not `std.Build.dupe`,
  and where zigdep cannot tell what a name is, it says nothing.
- **`--fix` where the code keeps its meaning.** A declaration renamed, a
  function that only passes its arguments on: rewritten. The rest is left
  for you, and reported.
- **Adopted a part at a time.** A baseline holds today's findings so only
  new ones fail, and `--diff` checks only the lines a change touched.
- **For agents as for people.** `zigdep list` and `zigdep explain` answer
  before the code is written, and `zigdep skill` prints what an agent
  needs.

## A quick look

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

## Get started

```sh
brew install kmoneil/tap/zigdep   # macOS, Linux
```

```powershell
scoop bucket add kmoneil https://github.com/kmoneil/scoop-bucket   # Windows
scoop install kmoneil/zigdep
```

Or take a binary for Linux, macOS or Windows from the
[latest release](https://github.com/kmoneil/zigdep/releases/latest), each
with its `SHA256SUMS` line and a build-provenance attestation, or build it
from source with Zig 0.17.1:

```sh
git clone https://github.com/kmoneil/zigdep
cd zigdep
zig build -Doptimize=safe
cp zig-out/bin/zigdep ~/.local/bin/   # or anywhere on your PATH
```

Then, in any Zig project:

```sh
zigdep src build.zig            # report every use
zigdep --fix src build.zig      # rewrite the uses that can be rewritten safely
zigdep --diff HEAD src          # only what your uncommitted edits touched
zigdep list std.mem             # what is deprecated under a name, before writing code
zigdep explain std.mem.split    # one name: what it is now, and its history
```

{: .tip }
Run `zigdep skill` to print the guide an AI agent needs to work with
zigdep; `zigdep skill --install <dir>` writes a skill where your agent
reads them, which has it run `zigdep skill`, so it is never older than the
zigdep installed.

## The rest

| Page | Has |
|---|---|
| [Working through findings](usage.md) | `--fix`, the baseline, `--diff`, allow comments, `list` and `explain` |
| [What it reports](findings.md) | each kind of finding, and how zigdep knows |
| [Which Zig](zig-versions.md) | the Zig a check is made against, and `--zig` for one not installed |
| [Output](output.md) | the text, GitHub and JSON forms |
| [For AI agents](agents.md) | the skill, and a Claude Code hook |
| [In a build and in CI](ci.md) | a `zig build` step, and the commands for a pull request |
| [Developing](developing.md) | the tests, the corpus of public projects, and the pass for a new Zig |
