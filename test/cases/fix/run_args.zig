const std = @import("std");

/// std.Build.Step.Run's add*Arg methods do nothing but call add*Arg2 with
/// their other parameters, `.{}` or the prefix and suffix as its options.
pub fn args(b: *std.Build, run: *std.Build.Step.Run, exe: *std.Build.Step.Compile) std.Build.LazyPath {
    run.addArtifactArg(exe);
    run.addDirectoryArg(b.path("."));
    run.addPrefixedArtifactArg("--bin=", exe);
    run.addDecoratedDirectoryArg("-I", b.path("inc"), "/");
    // Read in another order: one call, and a literal that is only read.
    run.addPrefixedDirectoryArg("--docs=", exe.getEmittedDocs());
    return run.addOutputFileArg("out.txt");
}

/// Left: both arguments calls, which the rewrite would read in another
/// order.
pub fn left(b: *std.Build, run: *std.Build.Step.Run) void {
    run.addPrefixedDirectoryArg(b.fmt("--{s}=", .{"d"}), b.path("."));
}

// error
//
// :6:9: error: deprecated: std.Build.Step.Run.addArtifactArg (run is a std.Build.Step.Run), use std.Build.Step.Run.addArtifactArg2
// :7:9: error: deprecated: std.Build.Step.Run.addDirectoryArg (run is a std.Build.Step.Run), use std.Build.Step.Run.addDirectoryArg2
// :8:9: error: deprecated: std.Build.Step.Run.addPrefixedArtifactArg (run is a std.Build.Step.Run), use std.Build.Step.Run.addArtifactArg2
// :9:9: error: deprecated: std.Build.Step.Run.addDecoratedDirectoryArg (run is a std.Build.Step.Run), use std.Build.Step.Run.addDirectoryArg2
// :11:9: error: deprecated: std.Build.Step.Run.addPrefixedDirectoryArg (run is a std.Build.Step.Run), use std.Build.Step.Run.addDirectoryArg2
// :12:16: error: deprecated: std.Build.Step.Run.addOutputFileArg (run is a std.Build.Step.Run), use std.Build.Step.Run.addOutputFileArg2
// :18:9: error: deprecated: std.Build.Step.Run.addPrefixedDirectoryArg (run is a std.Build.Step.Run), use std.Build.Step.Run.addDirectoryArg2
