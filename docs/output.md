---
title: Output
nav_order: 5
---

# What zigdep writes

Reports go to stdout, in one of three forms, the same reports in the same
order in each: by file, and within a file by where they are. `--summary`
adds one line on stderr in every form:

```
zigdep: checked 12 files against Zig 0.17.1 (/usr/lib/zig/std), 3 findings (deprecated 2, allow 1)
```

With `--diff HEAD` it counts only the files the change touched: `checked
2 files changed since HEAD against ...`.

The Zig is the one whose standard library was read. A clean run against
another Zig than the one that builds the code says nothing about the code,
so the line names it. A standard library named by `--zig-lib-dir` or
`ZIG_LIB_DIR` has no version to give, and the line says `against the std in
<dir>`. With `--zig`, it names that release first: `against Zig 0.16.0 as
zigdep's history has it, reading the std of Zig 0.17.1 (/usr/lib/zig/std)`,
and a run without `--summary` says the same on a line of its own.

A file of that standard library that did not parse, as an older release's
may not with the parser of a newer Zig, is one whose names zigdep cannot
check, and the line ends by saying how many there were: `; 2 files of the
std read did not parse, so the names in them are not checked`.

## Text

The default. A line a report, and a second when there is a hint:

```
src/text.zig:12:20: deprecated: std.mem.indexOfScalar, use std.mem.findScalar
build.zig:9:26: deprecated: std.builtin.OptimizeMode, use std.lang.Optimize
    hint: to be removed after 0.18.0
```

`path:line:column`, lines and columns from 1 and a column a byte, then what
the report is of: a rule (`deprecated`, `removed`), `allow` for an allow
comment that suppresses nothing, or `error` for a file that does not parse.

## GitHub

`--format github` writes each report as a GitHub Actions workflow command,
which annotates the line in a pull request's diff:

```
::error file=build.zig,line=9,col=26,title=zigdep deprecated::std.builtin.OptimizeMode, use std.lang.Optimize. hint: to be removed after 0.18.0
```

## JSON

`--format json` writes one array, an object a report, and `[]` when there
is nothing to report. Every object has every field; one that does not apply
is `null`.

- `path`: the file, as zigdep was given it or found it, with `/` between
  its parts on every system, Windows too. A path that is not UTF-8, as a
  file name on Linux can be, is still a string, each byte of it that is
  not part of a UTF-8 sequence written as U+FFFD.
- `line`, `column`: from 1; a column is a byte.
- `rule`: `deprecated`, `removed`, `allow` or `error`.
- `item`: the name used, written out from its module: `std.mem.indexOf`,
  whatever the file calls `std.mem`. `null` for `allow` and `error`.
- `replacement`: what to write in its place when the standard library says:
  a path (`std.mem.find`), or its words when it names more than one thing.
- `removal`: when the standard library says the name goes, or `null`.
  - `when`: `in` or `after`. `in` 0.18.0 is gone in 0.18.0; `after` 0.18.0
    is still there in 0.18.0.
  - `version`: as the standard library writes it: `0.18.0`.
- `since`: for `deprecated`, the first release the history has marking
  the name deprecated (`0.16.0`; `0.11.0` for one marked in the first it
  read), or `null` when it has none.
- `confidence`: `exact` when every name in the path was looked up in the
  standard library read; `inferred` when the type of a value on the way was
  worked out from the file. `null` for `allow` and `error`.
- `fixable`: whether `zigdep --fix` rewrites this use: only a name that is
  the same declaration under a new name, written where the file has a name
  to write the new path from.
- `message`: the report's text, as the text form has it after the rule.
- `hint`: the second line of the text form, or `null`.
- `zig`: the Zig release the code was judged against: the one `--zig`
  names, or else that of the standard library read, or `null` when that is
  not known (`--zig-lib-dir`).

```json
[
{"path":"build.zig","line":9,"column":26,"rule":"deprecated","item":"std.builtin.OptimizeMode","replacement":"std.lang.Optimize","removal":{"when":"after","version":"0.18.0"},"since":null,"confidence":"exact","message":"std.builtin.OptimizeMode, use std.lang.Optimize","hint":"to be removed after 0.18.0","zig":"0.17.1"}
]
```
