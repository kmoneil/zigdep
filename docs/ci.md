---
title: In a build and in CI
nav_order: 7
---

# zigdep in a build and in CI

## In zig build

With zigdep on the PATH, a step `zig build test` runs too:

```zig
const zigdep = b.addSystemCommand(&.{ "zigdep", "build.zig", "src", "--zig-exe", b.graph.zig_exe });
zigdep.setCwd(b.path("."));
zigdep.has_side_effects = true;
b.step("zigdep", "Fail on a use of a name Zig has deprecated").dependOn(&zigdep.step);
test_step.dependOn(&zigdep.step);
```

- `--zig-exe b.graph.zig_exe` reads the standard library of the zig
  running the build, which is the one that compiles the code.
- `setCwd` makes paths print from the project's root, and is where
  `deprecated.baseline` is read.
- `has_side_effects` runs it every time: the build does not know which
  files zigdep reads.

zigdep prints nothing on a pass. A tree with a `deprecated.baseline` adds
`"--check"` to the arguments, so the step fails only on what is new.

With nothing installed, as a package: `zig fetch --save
git+https://github.com/kmoneil/zigdep`, pinned to a release tag once there
is one, then

```zig
const dep = b.dependency("zigdep", .{ .target = b.graph.host, .optimize = .safe });
const zigdep = b.addRunArtifact(dep.artifact("zigdep"));
zigdep.setCwd(b.path("."));
zigdep.addArgs(&.{ "build.zig", "src", "--zig-exe", b.graph.zig_exe });
zigdep.has_side_effects = true;
b.step("zigdep", "Fail on a use of a name Zig has deprecated").dependOn(&zigdep.step);
```

[scripts/dependency-build.sh](https://github.com/kmoneil/zigdep/blob/main/scripts/dependency-build.sh)
builds zigdep this way in an empty project and runs the step over a clean
file and over one with a deprecated name.

## In a pull request

`--format github` writes each finding as a GitHub Actions annotation, so
it shows on the pull request's diff:

```sh
zigdep --format github build.zig src            # every finding
zigdep --check --format github build.zig src    # with a deprecated.baseline: what is new
```

`--diff` reports only what is on the lines the pull request changed. A
`pull_request` workflow checks out the merge of the branch into its base;
with `fetch-depth: 2` on `actions/checkout`, the base is `HEAD^1`:

```sh
zigdep --diff HEAD^1 --format github build.zig src
```

When the history the job fetched does not have the commit, `--diff` exits
2 and says so: it never passes for want of a commit to compare with.
zigdep's own CI runs the `--diff` line on every pull request: the
`changed-lines` job in
[ci.yml](https://github.com/kmoneil/zigdep/blob/main/.github/workflows/ci.yml).
