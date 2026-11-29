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

Not yet: a method or field reached through a value (`b.lazyDependency`),
deprecated builtin functions, names that are gone, `--fix`, and the output
formats.

## Usage

```
zigdep [--exclude <path>]... [--zig-exe <path> | --zig-lib-dir <dir>] <path>...
zigdep --version | --help
```

A file is checked whatever its extension. A directory is walked for `.zig`
files, skipping hidden files and directories, `zig-out` and `zig-pkg`.

The standard library read is the one the `zig` on the PATH says it has
(`zig env`). `--zig-exe` asks another zig; `--zig-lib-dir`, or `ZIG_LIB_DIR`
in the environment, names the directory that holds `std/` and asks none.

**Exit status:** 0 if nothing was reported, 1 if a finding or parse error
was, 2 on a usage error or a path that could not be read or holds no `.zig`
file to check.

## Developing

Zig 0.17.1, no dependencies. `zig build test` runs the tests, `zig fmt
--check`, zigdep and [zigvet](https://github.com/kmoneil/zigvet) over the
source and [gnarl](https://github.com/kmoneil/gnarl)'s complexity check, so
zigvet and gnarl need to be on the PATH.

`test/cases/` holds the cases, in the form of the Zig compiler's own: source,
then `// error` and the findings expected, or `// compile`. Each is compiled
too: one under `deprecated/` has to compile. `test/golden/` holds how every
deprecation marker in std is read, a line a declaration. `zig build test
-Dupdate` rewrites expectations that moved and the golden list; read the
diff.

## License

Apache-2.0; see [LICENSE](LICENSE).
