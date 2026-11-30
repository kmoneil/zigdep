//! Turns the path arguments into the list of files to check.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const slash = @import("slash.zig");

/// Appends what `arg`, relative to `base`, names to `files`: `arg` itself if
/// it is a file, whatever its extension, or every `.zig` file under it if it
/// is a directory, as `arg` joined with the path inside it. Hidden files
/// under it are not listed, and directories that are hidden or hold build
/// output or fetched packages are not walked into. A symlink under it, to a
/// file or a directory, is not followed, as zigvet and gnarl follow none;
/// one named as `arg` is.
///
/// Each path is cleaned by `slash.resolve`, on the text alone: `.`, `..`
/// and repeated separators collapse, and on Windows every separator
/// becomes `/`. So one file reached two ways, `zigdep . src/a.zig`, is one
/// string, and is checked and reported once, and written the same on every
/// system. The appended paths are allocated with `arena`.
///
/// Nothing that is one of `excludes`, or inside one, is listed or walked
/// into. They must be cleaned the same way.
pub fn collect(
    arena: Allocator,
    io: Io,
    base: Io.Dir,
    arg: []const u8,
    excludes: []const []const u8,
    files: *std.ArrayList([]const u8),
) !void {
    const stat = try base.statFile(io, arg, .{});
    const root = try slash.resolve(arena, &.{arg});
    if (excluded(root, excludes)) return;
    if (stat.kind != .directory) {
        try files.append(arena, root);
        return;
    }
    var dir = try base.openDir(io, arg, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walkSelectively(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| switch (entry.kind) {
        .directory => if (!skipDir(entry.basename)) {
            const path = try slash.resolve(arena, &.{ arg, entry.path });
            if (!excluded(path, excludes)) try walker.enter(io, entry);
        },
        .file => if (entry.basename[0] != '.' and std.mem.endsWith(u8, entry.basename, ".zig")) {
            const path = try slash.resolve(arena, &.{ arg, entry.path });
            if (!excluded(path, excludes)) try files.append(arena, path);
        },
        // A symlink among them, not followed: see above.
        else => {},
    };
}

/// Whether `path`, cleaned, starts by leaving the directory it is from:
/// `..` or `../x`.
pub fn leaves(path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, "..")) return false;
    return path.len == 2 or std.Io.Dir.path.isSep(path[2]);
}

/// `path`, whole or leaving `here` (the current directory's own path),
/// as it is from `here` when it is under it: `/x/sub/a.zig` and
/// `../sub/a.zig` from `/x/sub` are both `a.zig`. Null when it is not
/// under `here`, or neither whole nor leaving. Allocated with `arena`.
pub fn fromHere(arena: Allocator, here: []const u8, path: []const u8) Allocator.Error!?[]const u8 {
    if (!std.Io.Dir.path.isAbsolute(path) and !leaves(path)) return null;
    const whole = try slash.resolve(arena, &.{ here, path });
    const relative = try slash.relative(arena, here, whole);
    if (leaves(relative)) return null;
    return if (relative.len == 0) "." else relative;
}

test "fromHere: a path into here from outside it, or from the top, is from here" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (slash.windows) {
        // The current directory as Windows gives it, with `\`.
        try std.testing.expectEqualStrings("a.zig", (try fromHere(arena, "C:\\x\\sub", "..\\sub\\a.zig")).?);
        try std.testing.expectEqualStrings("src/a.zig", (try fromHere(arena, "C:\\x\\sub", "C:/x/sub/src/a.zig")).?);
        try std.testing.expectEqual(null, try fromHere(arena, "C:\\x\\sub", "../other/a.zig"));
        return;
    }
    try std.testing.expectEqualStrings("a.zig", (try fromHere(arena, "/x/sub", "../sub/a.zig")).?);
    try std.testing.expectEqualStrings("src/a.zig", (try fromHere(arena, "/x/sub", "/x/sub/src/a.zig")).?);
    try std.testing.expectEqualStrings(".", (try fromHere(arena, "/x/sub", "/x/sub")).?);
    try std.testing.expectEqual(null, try fromHere(arena, "/x/sub", "../other/a.zig"));
    try std.testing.expectEqual(null, try fromHere(arena, "/x/sub", "/y/a.zig"));
    try std.testing.expectEqual(null, try fromHere(arena, "/x/sub", "src/a.zig"));
    try std.testing.expect(leaves(".."));
    try std.testing.expect(!leaves("..a.zig"));
}

/// Whether `path` is one of `excludes`, or inside one.
fn excluded(path: []const u8, excludes: []const []const u8) bool {
    for (excludes) |exclude| {
        if (!std.mem.startsWith(u8, path, exclude)) continue;
        if (path.len == exclude.len or std.Io.Dir.path.isSep(path[exclude.len])) return true;
    }
    return false;
}

/// Sorts `files` and drops repeats, so output order is stable and a file
/// named twice is checked once.
pub fn sortUnique(files: *std.ArrayList([]const u8)) void {
    std.mem.sort([]const u8, files.items, {}, lessThan);
    var kept: usize = 0;
    for (files.items) |path| {
        if (kept > 0 and std.mem.eql(u8, files.items[kept - 1], path)) continue;
        files.items[kept] = path;
        kept += 1;
    }
    files.shrinkRetainingCapacity(kept);
}

fn skipDir(name: []const u8) bool {
    return name[0] == '.' or
        std.mem.eql(u8, name, "zig-out") or
        std.mem.eql(u8, name, "zig-pkg") or
        std.mem.eql(u8, name, "zig-cache");
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

test "collect: .zig files under a directory, skipping build output and hidden files and dirs" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{
        "proj/a.zig",
        "proj/._a.zig",
        "proj/notes.txt",
        "proj/build.zig.zon",
        "proj/sub/b.zig",
        "proj/sub/.#b.zig",
        "proj/zig-out/c.zig",
        "proj/zig-pkg/d.zig",
        "proj/.zig-cache/e.zig",
        "proj/.git/f.zig",
    }) |sub_path| {
        if (std.Io.Dir.path.dirname(sub_path)) |parent| try tmp.dir.createDirPath(io, parent);
        try tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = "" });
    }

    var files: std.ArrayList([]const u8) = .empty;
    try collect(arena, io, tmp.dir, "proj", &.{}, &files);
    try collect(arena, io, tmp.dir, "proj/notes.txt", &.{}, &files);
    // Named outright, a hidden file is still listed.
    try collect(arena, io, tmp.dir, "proj/sub/.#b.zig", &.{}, &files);
    sortUnique(&files);

    try expectPaths(&.{ "proj/a.zig", "proj/notes.txt", "proj/sub/.#b.zig", "proj/sub/b.zig" }, files.items);
}

test "collect: one file reached several ways is listed once" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.createDirPath(io, "proj/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/a.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/sub/b.zig", .data = "" });

    var files: std.ArrayList([]const u8) = .empty;
    // A leading `./`, a trailing separator, `/` where Windows uses `\`, and
    // a file both walked to and named.
    try collect(arena, io, tmp.dir, "./proj/", &.{}, &files);
    try collect(arena, io, tmp.dir, "proj/a.zig", &.{}, &files);
    try collect(arena, io, tmp.dir, "proj", &.{}, &files);
    sortUnique(&files);

    try expectPaths(&.{ "proj/a.zig", "proj/sub/b.zig" }, files.items);
}

/// The paths listed are `expected`, with `/` on every system.
fn expectPaths(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "collect: a symlink under a directory is not followed; one named outright is" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.createDirPath(io, "real/sub");
    try tmp.dir.createDirPath(io, "proj");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/a.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "real/sub/b.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/c.zig", .data = "" });
    try tmp.dir.symLink(io, "../real/a.zig", "proj/link.zig", .{});
    try tmp.dir.symLink(io, "../real/sub", "proj/linked", .{ .is_directory = true });

    var files: std.ArrayList([]const u8) = .empty;
    try collect(arena, io, tmp.dir, "proj", &.{}, &files);
    try collect(arena, io, tmp.dir, "proj/link.zig", &.{}, &files);
    sortUnique(&files);

    try expectPaths(&.{ "proj/c.zig", "proj/link.zig" }, files.items);
}

test "collect: a missing path is an error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var files: std.ArrayList([]const u8) = .empty;
    try std.testing.expectError(
        error.FileNotFound,
        collect(std.testing.allocator, std.testing.io, tmp.dir, "nope", &.{}, &files),
    );
}

test "collect: an excluded directory is not walked into, an excluded file not listed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{
        "proj/a.zig",
        "proj/_tmp/wt/a.zig",
        "proj/_tmpfile.zig",
        "proj/gen/b.zig",
        "proj/gen/c.zig",
    }) |sub_path| {
        if (std.Io.Dir.path.dirname(sub_path)) |parent| try tmp.dir.createDirPath(io, parent);
        try tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = "" });
    }

    // As the command line makes them: cleaned, with `/`.
    const excludes = [_][]const u8{ "proj/_tmp", "proj/gen/c.zig" };
    var files: std.ArrayList([]const u8) = .empty;
    try collect(arena, io, tmp.dir, "proj", &excludes, &files);
    // Named outright, an excluded file is still skipped.
    try collect(arena, io, tmp.dir, "proj/_tmp/wt/a.zig", &excludes, &files);
    sortUnique(&files);

    // `_tmpfile.zig` shares `_tmp`'s first letters but is not inside it.
    try expectPaths(&.{ "proj/_tmpfile.zig", "proj/a.zig", "proj/gen/b.zig" }, files.items);
}
