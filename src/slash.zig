//! Every path zigdep makes, walks to, resolves or prints has `/` between
//! its parts, on Windows too (t39). So a report, `deprecated.baseline`,
//! the golden list and the index's keys read the same on every system:
//! `src/a.zig`, never `src\a.zig`. Windows takes `/` wherever it takes
//! `\`, so a path made here opens there as it is. Elsewhere `\` is a
//! letter a name may hold, and stays one.
//!
//! Each function here has a twin taking the system as a comptime bool, so
//! the tests run the Windows rules on every system.

const std = @import("std");
const Allocator = std.mem.Allocator;
const path = std.Io.Dir.path;

/// Whether `\` separates a path's parts, as on Windows.
pub const windows = @import("builtin").target.os.tag == .windows;

/// `parts` joined and cleaned on the text alone, as
/// `std.Io.Dir.path.resolveAlloc` does it: `.`, `..` and repeated
/// separators collapse. Allocated with `arena`.
pub fn resolve(arena: Allocator, parts: []const []const u8) Allocator.Error![]u8 {
    return resolveOn(windows, arena, parts);
}

fn resolveOn(comptime on_windows: bool, arena: Allocator, parts: []const []const u8) Allocator.Error![]u8 {
    if (!on_windows) return path.resolveAllocPosix(arena, parts);
    return slashOn(true, try path.resolveAllocWindows(arena, parts));
}

/// The path from `from` to `to`, both whole: empty when they are one,
/// and `to` itself when it is on another drive. Allocated with `arena`.
pub fn relative(arena: Allocator, from: []const u8, to: []const u8) Allocator.Error![]u8 {
    return relativeOn(windows, arena, from, to);
}

fn relativeOn(comptime on_windows: bool, arena: Allocator, from: []const u8, to: []const u8) Allocator.Error![]u8 {
    if (!on_windows) return path.relativeAllocPosix(arena, from, from, to);
    return slashOn(true, try path.relativeAllocWindows(arena, from, null, from, to));
}

/// `parts` joined, as `std.Io.Dir.path.join` joins them, with `/`.
/// Allocated with `arena`.
pub fn join(arena: Allocator, parts: []const []const u8) Allocator.Error![]u8 {
    return inPlace(try path.join(arena, parts));
}

/// A copy of `name`, with `/`. Allocated with `arena`.
pub fn dupe(arena: Allocator, name: []const u8) Allocator.Error![]u8 {
    return inPlace(try arena.dupe(u8, name));
}

/// `name` with each `\` made `/` where it separates parts, in place.
pub fn inPlace(name: []u8) []u8 {
    return slashOn(windows, name);
}

fn slashOn(comptime on_windows: bool, name: []u8) []u8 {
    if (on_windows) std.mem.replaceScalar(u8, name, '\\', '/');
    return name;
}

test "resolve: Windows paths come out with /, a drive's included" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A file beside the one importing it, as the index resolves an import.
    try std.testing.expectEqualStrings("mem/Allocator.zig", try resolveOn(true, arena, &.{ "mem", "Allocator.zig" }));
    try std.testing.expectEqualStrings("src/a.zig", try resolveOn(true, arena, &.{"src\\lib\\..\\a.zig"}));
    try std.testing.expectEqualStrings("src/a.zig", try resolveOn(true, arena, &.{".\\src//a.zig\\"}));
    try std.testing.expectEqualStrings("C:/x/sub/a.zig", try resolveOn(true, arena, &.{ "c:\\x\\sub", "..\\sub\\a.zig" }));
    try std.testing.expectEqualStrings("../a.zig", try resolveOn(true, arena, &.{"..\\a.zig"}));
}

test "resolve: elsewhere \\ is a letter of a name, and stays" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("src/a\\b.zig", try resolveOn(false, arena, &.{"./src//a\\b.zig"}));
    try std.testing.expectEqualStrings("/x/sub/a.zig", try resolveOn(false, arena, &.{ "/x/sub", "../sub/a.zig" }));
}

test "relative: from a directory to a path under it, with /" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("src/a.zig", try relativeOn(true, arena, "C:\\x\\sub", "C:/x/sub/src/a.zig"));
    try std.testing.expectEqualStrings("", try relativeOn(true, arena, "C:\\x\\sub", "c:\\x\\sub"));
    try std.testing.expectEqualStrings("../other/a.zig", try relativeOn(true, arena, "C:\\x\\sub", "C:\\x\\other\\a.zig"));
    try std.testing.expectEqualStrings("src/a.zig", try relativeOn(false, arena, "/x/sub", "/x/sub/src/a.zig"));
}

test "join and dupe: / between the parts, on this system" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("skills/zigdep/SKILL.md", try join(arena, &.{ "skills", "zigdep", "SKILL.md" }));
    try std.testing.expectEqualStrings("lib/std", try join(arena, &.{ "lib", "std" }));
    try std.testing.expectEqualStrings(if (windows) "a/b.zig" else "a\\b.zig", try dupe(arena, "a\\b.zig"));
}
