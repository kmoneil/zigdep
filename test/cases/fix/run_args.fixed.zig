const std = @import("std");

/// std.Build.Step.Run's add*Arg methods do nothing but call add*Arg2 with
/// their other parameters, `.{}` or the prefix and suffix as its options.
pub fn args(b: *std.Build, run: *std.Build.Step.Run, exe: *std.Build.Step.Compile) std.Build.LazyPath {
    run.addArtifactArg2(exe, .{});
    run.addDirectoryArg2(b.path("."), .{});
    run.addArtifactArg2(exe, .{ .prefix = "--bin=" });
    run.addDirectoryArg2(b.path("inc"), .{ .prefix = "-I", .suffix = "/" });
    // Read in another order: one call, and a literal that is only read.
    run.addDirectoryArg2(exe.getEmittedDocs(), .{ .prefix = "--docs=" });
    return run.addOutputFileArg2("out.txt", .{});
}

/// Left: both arguments calls, which the rewrite would read in another
/// order.
pub fn left(b: *std.Build, run: *std.Build.Step.Run) void {
    run.addPrefixedDirectoryArg(b.fmt("--{s}=", .{"d"}), b.path("."));
}

// error
//
// :18:9: error: deprecated: std.Build.Step.Run.addPrefixedDirectoryArg (run is a std.Build.Step.Run), use std.Build.Step.Run.addDirectoryArg2
