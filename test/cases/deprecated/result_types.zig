//! A field, an enum tag or a decl literal, written with no path: found
//! where syntax gives what it is a member of, its result type.

const std = @import("std");
const builtin = @import("builtin");

/// An annotation: a decl literal std marks, and what it is to be.
pub const fast: std.lang.Optimize = .ReleaseFast;

/// The elements of an array of a type written out (memcap's build.zig had
/// one, found by the compiler-as-ground-truth spike).
pub const modes = [_]std.lang.Optimize{ .safe, .ReleaseSmall };

pub fn build(b: *std.Build) void {
    // An argument of a std function whose parameter type the index has,
    // a field of it, and a union's field in that.
    const module = b.createModule(.{
        .root_source_file = .{ .cwd_relative = "src/main.zig" },
        .optimize = .ReleaseSafe,
    });
    const exe = b.addExecutable(.{ .name = "app", .root_module = module });
    const run = b.addRunArtifact(exe);
    // Assigned to a field whose type is known: a union's tag.
    run.stdio = .zig_test;
    // `anytype`: the options' type is not known, so nothing is said of
    // what is in them.
    _ = b.dependency("x", .{ .optimize = .ReleaseSmall });
}

/// A field's default, as the field's type says: a decl literal std marks,
/// and one it does not.
pub const Options = struct {
    optimize: std.lang.Optimize = .ReleaseSafe,
    size: std.lang.Optimize = .small,
};

// error
//
// :8:38: error: deprecated: std.lang.Optimize.ReleaseFast, use .fast
// :12:49: error: deprecated: std.lang.Optimize.ReleaseSmall, use .small
// :18:33: error: deprecated: std.Build.LazyPath.cwd_relative, use std.Build.Graph.cwdRelativePath
// :19:22: error: deprecated: std.lang.Optimize.ReleaseSafe, use .safe
// :24:18: error: deprecated: std.Build.Step.Run.StdIo.zig_test, use std.Build.Step.Run.StdIo.protocol
// :33:36: error: deprecated: std.lang.Optimize.ReleaseSafe, use .safe
