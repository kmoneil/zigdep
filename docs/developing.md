---
title: Developing
nav_order: 8
---

# Developing zigdep

Zig 0.17.1, no dependencies. `zig build test` runs the tests, `zig fmt
--check`, zigdep and [zigvet](https://github.com/kmoneil/zigvet) over the
source and [gnarl](https://github.com/kmoneil/gnarl)'s complexity check,
so zigvet and gnarl need to be on the PATH.

## Tests and expectations

- `test/cases/` holds the cases, in the form of the Zig compiler's own:
  source, then `// error` and the findings expected, or `// compile`. Each
  is compiled too: one under `deprecated/` has to compile.
- `test/golden/` holds how every deprecation marker in std is read, a line
  a declaration.
- `zig build test -Dupdate` rewrites expectations that moved and the
  golden list; read the diff.
- Each command in a console block of the README, and of every page under
  `docs/`, is run in the small project those blocks show (`readme_project`
  in `src/main.zig`, and `findings_project` for `docs/findings.md`), every
  block from that project as it was, and has to print what is under it:
  stdout, then stderr. A line that is `...` stands for any lines. A block
  may add a line to a file with `echo '...' >> path`; no other command is
  run. Where a command of a block is given `--diff`, the block starts with
  the project committed in git. The blocks are written for the Zig
  `build.zig.zon` names, and under another the test is skipped.

## Measuring on code nobody here wrote

- `scripts/wild-corpus.sh` makes shallow clones of fourteen public Zig
  projects in `.wild/` and prints their directories.
- `scripts/corpus-diff.sh --base <ref> <dir>...` runs two builds of zigdep
  over them and prints only the findings that differ, and each build's
  time: run it before a change to the index, the markers or the resolver.
- Before a release, `scripts/read-sample.sh` picks fifty findings at
  random, exact and inferred, each with the lines above it, to be read by
  hand and marked right or wrong.

## The compiler as ground truth

A read sample says whether findings are right, not what is missing.
`scripts/ground-truth/` asks the compiler:

1. every deprecated declaration of the installed std is made a
   `@compileError` in a copy of the lib dir (a function an inline one, so
   each call errors where it is), its value kept under a twin's name;
2. each round compiles a project against the copy and rewrites each use
   the compiler names to the twin, until a round names none;
3. then the uses are held to zigdep's findings.

Only code the build analyses counts, and the project is one of the user's
own, since building it runs its build.zig. On memcap (37 files, 103
findings) it saw 83 uses and zigdep reported 82; the one missed, an enum
literal in `[_]T{ ... }`, is now found.

## The history and a new Zig

`tools/fetch-std` fetches the standard library of every release
`tools/zig-versions.zon` names into `_std/<version>/`, each tarball
checked against the SHA-256 pinned there before anything in it is read,
for the history of what each release had. `--master` adds the newest
master build.

`scripts/zig-vs-libdir.sh` holds `--zig X`, which judges by that history,
to `--zig-lib-dir _std/X`, which reads X's own std, over each release's
std, which that release compiles: their exact findings outside `builtin`
must differ only as `test/zig-vs-libdir.txt` holds, each kind with its
card (the script's head says which). A new difference is a finding one
of them gets wrong; a fix that removes some is taken out with `--update`.
CI's history job runs it.

`tools/new-zig <version>` is the pass to make when a Zig is released, done
the same way each time, and `tools/new-zig master` is a look at the next
one. It:

1. adds the release to the manifest and fetches its std;
2. downloads that compiler for this machine, checked against index.json;
3. writes the golden list of its std (`zig build golden`) with the diff
   against the last, and holds the table of deprecated builtins to its
   language reference;
4. builds and tests zigdep with it;
5. makes the history with it newest and lists the paths it dropped that
   nothing marked (`history-gen --unmarked`);
6. compiles each deprecated and fix case with it;
7. checks the wild corpus against it;
8. says where the `@deprecated` builtin proposal (Zig issue 36703) stands.

It ends with a checklist: what it did, what to read, what to do by hand.

## The build cache

Zig keeps every build it makes in `.zig-cache` and lets none go.
`tools/cache_trim.sh` empties it once it is over 8 GB
(`tools/cache_trim.sh 2` for another cap, `0` to empty it now), which
costs the next build its full time. The scripts that build into it
(`scripts/corpus-diff.sh`, `scripts/read-sample.sh`,
`scripts/zig-vs-libdir.sh`, `tools/new-zig`) run it first; before a long
run of `zig build test` it is run by hand, and never while a build runs.
With the cache go the builds `corpus-diff.sh` keeps there and what
`tools/new-zig` left to read under `.zig-cache/new-zig/`: read that
first, or run it again.
