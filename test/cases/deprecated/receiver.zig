const std = @import("std");
const Build = std.Build;
const Run = Build.Step.Run;

/// A parameter's type says what `b` is.
pub fn parameter(b: *std.Build) []const u8 {
    return b.dupe("name");
}

/// Through names bound to parts of std.
pub fn boundNames(b: *Build, run: *Run) void {
    run.addDirectoryArg(b.path(b.dupe("dir")));
}

/// A local's annotation.
pub fn annotated() ?u8 {
    var list: std.ArrayList(u8) = .empty;
    const view: *const std.ArrayList(u8) = &list;
    return list.getLastOrNull() orelse view.getLastOrNull();
}

/// What a call returns, kept in a local or used where it stands.
pub fn returned(b: *std.Build, exe: *std.Build.Step.Compile) void {
    const run = b.addRunArtifact(exe);
    run.addDirectoryArg(b.path("a"));
    b.addRunArtifact(exe).addDirectoryArg(b.path("b"));
    const again = run;
    again.addDirectoryArg(b.path("c"));
}

/// An initializer that says its type.
pub fn initialized(gpa: std.mem.Allocator) !?u8 {
    var made = try std.ArrayList(u8).initCapacity(gpa, 4);
    defer made.deinit(gpa);
    const cast = @as(std.ArrayList(u8), .empty);
    const literal = Holder{ .list = .empty, .builder = null };
    return made.getLastOrNull() orelse cast.getLastOrNull() orelse literal.list.getLastOrNull();
}

/// A field of std's, and one of a struct of this file.
pub const Holder = struct {
    list: std.ArrayList(u8),
    builder: ?*std.Build,

    const Self = @This();

    pub fn last(self: *const Self) ?u8 {
        return self.list.getLastOrNull();
    }

    pub fn name(holder: Holder) []const u8 {
        return holder.builder.?.dupe("name");
    }
};

pub fn field(run: *Run, holder: *Holder) []const u8 {
    _ = holder.list.getLastOrNull();
    return run.step.owner.dupe("name");
}

/// `?T`, `*T` and `E!T` are read as `T`.
pub fn peeled(maybe: ?*std.Build, fallback: *std.Build, list: *std.ArrayList(u8), gpa: std.mem.Allocator) ![]const u8 {
    _ = list.*.getLastOrNull();
    _ = (try list.clone(gpa)).getLastOrNull();
    _ = (list.clone(gpa) catch return "").getLastOrNull();
    _ = maybe.?.dupe("a");
    return (maybe orelse fallback).dupe("b");
}

/// What an `if` or a `while` captures, and what a function of this file
/// returns.
pub fn captured(maybe: ?*std.Build, b: *std.Build) void {
    if (maybe) |builder| _ = builder.dupe("a");
    if (b.lazyDependency("dep", .{})) |dep| _ = dep.builder.dupe("b") else _ = b.dupe("c");
    while (parent(b)) |*above| _ = above.*.dupe("d");
    _ = parent(b).?.dupe("e");
}

pub fn parent(b: *std.Build) ?*std.Build {
    return if (b.dep_prefix.len == 0) null else b;
}

/// A value a namespace declares with its type.
pub var global: std.ArrayList(u8) = .empty;

pub fn declared() ?u8 {
    return global.getLastOrNull();
}

// error
//
// :7:14: error: deprecated: std.Build.dupe (b is a std.Build), use std.Build.Graph.dupeString
// :12:9: error: deprecated: std.Build.Step.Run.addDirectoryArg (run is a std.Build.Step.Run), use std.Build.Step.Run.addDirectoryArg2
// :12:34: error: deprecated: std.Build.dupe (b is a std.Build), use std.Build.Graph.dupeString
// :19:17: error: deprecated: std.ArrayList.getLastOrNull (list is a std.ArrayList), use std.ArrayList.last
// :19:45: error: deprecated: std.ArrayList.getLastOrNull (view is a std.ArrayList), use std.ArrayList.last
// :25:9: error: deprecated: std.Build.Step.Run.addDirectoryArg (run is a std.Build.Step.Run), use std.Build.Step.Run.addDirectoryArg2
// :26:27: error: deprecated: std.Build.Step.Run.addDirectoryArg (b.addRunArtifact(exe) is a std.Build.Step.Run), use std.Build.Step.Run.addDirectoryArg2
// :28:11: error: deprecated: std.Build.Step.Run.addDirectoryArg (again is a std.Build.Step.Run), use std.Build.Step.Run.addDirectoryArg2
// :37:17: error: deprecated: std.ArrayList.getLastOrNull (made is a std.ArrayList), use std.ArrayList.last
// :37:45: error: deprecated: std.ArrayList.getLastOrNull (cast is a std.ArrayList), use std.ArrayList.last
// :37:81: error: deprecated: std.ArrayList.getLastOrNull (literal.list is a std.ArrayList), use std.ArrayList.last
// :48:26: error: deprecated: std.ArrayList.getLastOrNull (self.list is a std.ArrayList), use std.ArrayList.last
// :52:33: error: deprecated: std.Build.dupe (holder.builder.? is a std.Build), use std.Build.Graph.dupeString
// :57:21: error: deprecated: std.ArrayList.getLastOrNull (holder.list is a std.ArrayList), use std.ArrayList.last
// :58:27: error: deprecated: std.Build.dupe (run.step.owner is a std.Build), use std.Build.Graph.dupeString
// :63:16: error: deprecated: std.ArrayList.getLastOrNull (list.* is a std.ArrayList), use std.ArrayList.last
// :64:31: error: deprecated: std.ArrayList.getLastOrNull (try list.clone(gpa) is a std.ArrayList), use std.ArrayList.last
// :65:43: error: deprecated: std.ArrayList.getLastOrNull (list.clone(gpa) catch return "" is a std.ArrayList), use std.ArrayList.last
// :66:17: error: deprecated: std.Build.dupe (maybe.? is a std.Build), use std.Build.Graph.dupeString
// :67:36: error: deprecated: std.Build.dupe (maybe orelse fallback is a std.Build), use std.Build.Graph.dupeString
// :73:38: error: deprecated: std.Build.dupe (builder is a std.Build), use std.Build.Graph.dupeString
// :74:11: error: deprecated: std.Build.lazyDependency (b is a std.Build), use std.Build.dependencyLazy
// :74:61: error: deprecated: std.Build.dupe (dep.builder is a std.Build), use std.Build.Graph.dupeString
// :74:82: error: deprecated: std.Build.dupe (b is a std.Build), use std.Build.Graph.dupeString
// :75:44: error: deprecated: std.Build.dupe (above.* is a std.Build), use std.Build.Graph.dupeString
// :76:21: error: deprecated: std.Build.dupe (parent(b).? is a std.Build), use std.Build.Graph.dupeString
// :87:19: error: deprecated: std.ArrayList.getLastOrNull (global is a std.ArrayList), use std.ArrayList.last
