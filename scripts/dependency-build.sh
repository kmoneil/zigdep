#!/usr/bin/env bash
# Builds zigdep the way a project that depends on it does, and runs it the
# way docs/ci.md says to: the tree packed as `zig fetch` packs it,
# build.zig.zon's .paths and nothing else, saved into an empty project
# whose build.zig has a zigdep step over its own source. A file zigdep's
# build.zig reads that .paths leaves out fails it here. Taken from
# zigvet's script of the same name.
#
#   scripts/dependency-build.sh
#
# Packs the working tree's tracked files, changes not yet committed
# included. Exit status: 0 when the dependency builds, prints
# build.zig.zon's version, and its step passes a clean file and fails one
# with a deprecated name; 1 when not.
set -euo pipefail

root=$(git rev-parse --show-toplevel)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# The working tree as a commit, or HEAD when nothing tracked has changed.
tree=$(git -C "$root" stash create)
git -C "$root" archive --format=tar.gz --prefix=zigdep/ "${tree:-HEAD}" >"$tmp/zigdep.tar.gz"

mkdir -p "$tmp/consumer/src"
cd "$tmp/consumer"
cat >build.zig <<'EOF'
const std = @import("std");

pub fn build(b: *std.Build) void {
    const dep = b.dependency("zigdep", .{ .target = b.graph.host, .optimize = .safe });
    b.installArtifact(dep.artifact("zigdep"));

    const zigdep = b.addRunArtifact(dep.artifact("zigdep"));
    zigdep.setCwd(b.path("."));
    zigdep.addArgs(&.{ "build.zig", "src", "--zig-exe", b.graph.zig_exe });
    zigdep.has_side_effects = true;
    b.step("zigdep", "Fail on a use of a name Zig has deprecated").dependOn(&zigdep.step);
}
EOF
# The fingerprint is the one Zig gives a package named consumer.
cat >build.zig.zon <<'EOF'
.{
    .name = .consumer,
    .version = "0.0.0",
    .fingerprint = 0x705b372782049a91,
    .dependencies = .{},
    .paths = .{""},
}
EOF
printf 'pub fn f() void {}\n' >src/main.zig

zig fetch --save=zigdep "$tmp/zigdep.tar.gz"
if ! zig build; then
	echo "dependency-build: zigdep does not build as a dependency" >&2
	exit 1
fi
want="zigdep $(sed -n 's/^    \.version = "\(.*\)",$/\1/p' "$root/build.zig.zon")"
got=$(zig-out/bin/zigdep --version)
if [ "$got" != "$want" ]; then
	echo "dependency-build: the dependency's zigdep prints '$got', not '$want'" >&2
	exit 1
fi
if ! zig build zigdep; then
	echo "dependency-build: the zigdep step fails on a clean tree" >&2
	exit 1
fi
printf 'const std = @import("std");\npub fn f(s: []const u8) ?usize {\n    return std.mem.indexOf(u8, s, "x");\n}\n' >src/main.zig
if zig build zigdep >"$tmp/step.txt" 2>&1; then
	echo "dependency-build: the zigdep step passes a use of std.mem.indexOf" >&2
	exit 1
fi
if ! grep -q 'src/main.zig:3:20: deprecated: std.mem.indexOf, use std.mem.find' "$tmp/step.txt"; then
	echo "dependency-build: the zigdep step failed without the finding:" >&2
	cat "$tmp/step.txt" >&2
	exit 1
fi
echo "dependency-build: $got builds as a dependency, and its step fails on a deprecated name"
