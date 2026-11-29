//! The Zig releases the history is read from: `tools/zig-versions.zon`,
//! whose standard libraries `tools/fetch-std` fetches into `_std/`.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const manifest_path = "tools/zig-versions.zon";

/// A release, and the source tarball its standard library comes from.
pub const Release = struct {
    version: []const u8,
    url: []const u8,
    /// The tarball's, from ziglang.org's index.json.
    sha256: []const u8,
};

/// The releases `text`, a manifest, names, in its order. Allocated with
/// `arena`; `gpa` holds what parsing it needs. `path` names it in the log
/// when it is not a manifest.
pub fn parse(gpa: Allocator, arena: Allocator, path: []const u8, text: [:0]const u8) error{ OutOfMemory, ParseZon }![]const Release {
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice([]const Release, .{ .gpa = gpa, .arena = arena, .source = text, .diagnostics = &diagnostics }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.ParseZon => {
            diagnostics.log(path);
            return error.ParseZon;
        },
    };
}

test "tools/zig-versions.zon: releases in order, each a ziglang.org source tarball and its SHA-256, a line each as fetch-std reads them" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try std.Io.Dir.cwd().readFileAllocOptions(io, manifest_path, arena, .limited(1 << 20), .of(u8), 0);
    const releases = try parse(std.testing.allocator, arena, manifest_path, text);

    // From 0.11.0, the eleven the history starts with, and none taken out.
    try std.testing.expect(releases.len >= 11);
    try std.testing.expectEqualStrings("0.11.0", releases[0].version);
    var before: ?std.SemanticVersion = null;
    for (releases) |release| {
        const version = try std.SemanticVersion.parse(release.version);
        try std.testing.expect(version.pre == null and version.build == null);
        if (before) |b| try std.testing.expectEqual(.lt, b.order(version));
        before = version;
        try std.testing.expectEqualStrings(try arena.print("https://ziglang.org/download/{s}/zig-{s}.tar.xz", .{ release.version, release.version }), release.url);
        try std.testing.expectEqual(64, release.sha256.len);
        for (release.sha256) |c| try std.testing.expect(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'));
    }

    // fetch-std reads a release a line: as many lines name a version as
    // there are releases.
    var lines = std.mem.splitScalar(u8, text, '\n');
    var named: usize = 0;
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, ".version = ") != null) named += 1;
    }
    try std.testing.expectEqual(releases.len, named);
}
