//! `--fix`: the rewrites the findings carry, made in a file's text, and
//! the unified diff of what they change.
//!
//! A rewrite is only ever a deprecated name's own new name, written in its
//! place: `std.mem.indexOf` to `std.mem.find`. Which uses get one is the
//! rule's to say (`deprecated.zig`); here they are bytes to replace.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const Fix = @import("report.zig").Finding.Fix;

/// `source` with `fixes` made. They are in source order, and one that
/// starts before the one before it ends is not made. Allocated with
/// `arena`.
pub fn apply(arena: Allocator, source: []const u8, fixes: []const Fix) Allocator.Error![:0]u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    for (fixes) |fix| {
        if (fix.start < at) continue;
        try out.appendSlice(arena, source[at..fix.start]);
        try out.appendSlice(arena, fix.text);
        at = fix.end;
    }
    try out.appendSlice(arena, source[at..]);
    return out.toOwnedSliceSentinel(arena, 0);
}

/// Lines of the old text that `fixes` change, and the lines of the new
/// text they become: a rewrite that takes in a line break joins lines.
const Region = struct {
    /// From 0, both ends in.
    old_first: usize,
    old_last: usize,
    new_first: usize,
    /// How many line breaks its fixes take out.
    joined: usize,

    fn newCount(region: Region) usize {
        return region.old_last - region.old_first + 1 - region.joined;
    }
};

const context = 3;

/// Writes the unified diff from `old` to `new`, which is `old` with
/// `fixes` made as `apply` makes them, naming the file `path`.
pub fn writeDiff(arena: Allocator, w: *Writer, path: []const u8, old: []const u8, new: []const u8, fixes: []const Fix) (Allocator.Error || Writer.Error)!void {
    const regions = try regionsOf(arena, old, fixes);
    if (regions.len == 0) return;
    const old_lines = try linesOf(arena, old);
    const new_lines = try linesOf(arena, new);
    try w.print("--- a/{s}\n+++ b/{s}\n", .{ path, path });

    var first: usize = 0;
    while (first < regions.len) {
        // A hunk takes in the regions whose context would touch.
        var last = first;
        while (last + 1 < regions.len and regions[last + 1].old_first <= regions[last].old_last + 2 * context) last += 1;
        try writeHunk(w, old_lines, new_lines, regions[first .. last + 1]);
        first = last + 1;
    }
}

fn writeHunk(w: *Writer, old_lines: []const []const u8, new_lines: []const []const u8, regions: []const Region) Writer.Error!void {
    const head = regions[0];
    const tail = regions[regions.len - 1];
    const before = @min(context, head.old_first);
    const old_start = head.old_first - before;
    const old_end = @min(old_lines.len, tail.old_last + 1 + context);
    const new_start = head.new_first - before;
    const new_end = tail.new_first + tail.newCount() + (old_end - (tail.old_last + 1));
    try w.print("@@ -{d},{d} +{d},{d} @@\n", .{ old_start + 1, old_end - old_start, new_start + 1, new_end - new_start });

    var at = old_start;
    for (regions) |region| {
        for (old_lines[at..region.old_first]) |line| try w.print(" {s}\n", .{line});
        for (old_lines[region.old_first .. region.old_last + 1]) |line| try w.print("-{s}\n", .{line});
        for (new_lines[region.new_first..][0..region.newCount()]) |line| try w.print("+{s}\n", .{line});
        at = region.old_last + 1;
    }
    for (old_lines[at..old_end]) |line| try w.print(" {s}\n", .{line});
}

/// The regions `fixes` change in `old`, in order, the fixes on lines that
/// touch taken together.
fn regionsOf(arena: Allocator, old: []const u8, fixes: []const Fix) Allocator.Error![]Region {
    var regions: std.ArrayList(Region) = .empty;
    var at: usize = 0;
    var line: usize = 0;
    // How many line breaks the fixes so far took out.
    var joined: usize = 0;
    for (fixes) |fix| {
        if (fix.start < at) continue;
        line += std.mem.countScalar(u8, old[at..fix.start], '\n');
        const breaks = std.mem.countScalar(u8, old[fix.start..fix.end], '\n');
        const first = line;
        line += breaks;
        at = fix.end;
        if (regions.items.len > 0 and first <= regions.items[regions.items.len - 1].old_last) {
            const region = &regions.items[regions.items.len - 1];
            region.old_last = line;
            region.joined += breaks;
        } else {
            try regions.append(arena, .{ .old_first = first, .old_last = line, .new_first = first - joined, .joined = breaks });
        }
        joined += breaks;
    }
    return regions.items;
}

/// The lines of `text`, without their line breaks: a last line with no
/// break is a line, and the nothing after a final break is not.
fn linesOf(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| try lines.append(arena, line);
    if (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) _ = lines.pop();
    return lines.items;
}

/// A fix that makes the first `old` in `source` after byte `from` into
/// `new`, for tests.
fn fixAt(source: []const u8, from: usize, old: []const u8, new: []const u8) Fix {
    const start = std.mem.findPos(u8, source, from, old).?;
    return .{ .start = start, .end = start + old.len, .text = new };
}

fn expectDiff(old: []const u8, fixes: []const Fix, expected_new: []const u8, expected_diff: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const new = try apply(arena, old, fixes);
    try std.testing.expectEqualStrings(expected_new, new);
    var out: Writer.Allocating = .init(arena);
    try writeDiff(arena, &out.writer, "src/a.zig", old, new, fixes);
    try std.testing.expectEqualStrings(expected_diff, out.written());
}

test "apply and writeDiff: one name on one line, with three lines around it" {
    const old = "1\n2\n3\n4\nconst i = std.mem.indexOf(u8, a, b);\n6\n7\n8\n9\n";
    try expectDiff(old, &.{fixAt(old, 0, "indexOf", "find")}, "1\n2\n3\n4\nconst i = std.mem.find(u8, a, b);\n6\n7\n8\n9\n",
        \\--- a/src/a.zig
        \\+++ b/src/a.zig
        \\@@ -2,7 +2,7 @@
        \\ 2
        \\ 3
        \\ 4
        \\-const i = std.mem.indexOf(u8, a, b);
        \\+const i = std.mem.find(u8, a, b);
        \\ 6
        \\ 7
        \\ 8
        \\
    );
}

test "writeDiff: two on a line are one change, near ones share a hunk, far ones do not" {
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(std.testing.allocator);
    for (0..30) |i| {
        switch (i) {
            0 => try lines.appendSlice(std.testing.allocator, "a(indexOf, indexOf);\n"),
            4 => try lines.appendSlice(std.testing.allocator, "b(indexOf);\n"),
            29 => try lines.appendSlice(std.testing.allocator, "c(indexOf)"),
            else => try lines.print(std.testing.allocator, "{d}\n", .{i}),
        }
    }
    const old = lines.items;
    const first = fixAt(old, 0, "indexOf", "find");
    const second = fixAt(old, first.end, "indexOf", "find");
    const third = fixAt(old, second.end, "indexOf", "find");
    const fourth = fixAt(old, third.end, "indexOf", "find");
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fixes = [_]Fix{ first, second, third, fourth };
    const new = try apply(arena, old, &fixes);
    var out: Writer.Allocating = .init(arena);
    try writeDiff(arena, &out.writer, "a.zig", old, new, &fixes);
    try std.testing.expectEqualStrings(
        \\--- a/a.zig
        \\+++ b/a.zig
        \\@@ -1,8 +1,8 @@
        \\-a(indexOf, indexOf);
        \\+a(find, find);
        \\ 1
        \\ 2
        \\ 3
        \\-b(indexOf);
        \\+b(find);
        \\ 5
        \\ 6
        \\ 7
        \\@@ -27,4 +27,4 @@
        \\ 26
        \\ 27
        \\ 28
        \\-c(indexOf)
        \\+c(find)
        \\
    , out.written());
}

test "writeDiff: a rewrite across a line break joins the lines, and what follows moves up" {
    const old = "x\nconst j = std\n    .fs\n    .path.join;\ny\nconst k = old;\nz\n";
    const chain = fixAt(old, 0, "\n    .fs\n    .path", ".Io.Dir.path");
    try expectDiff(old, &.{ chain, fixAt(old, chain.end, "old", "new") }, "x\nconst j = std.Io.Dir.path.join;\ny\nconst k = new;\nz\n",
        \\--- a/src/a.zig
        \\+++ b/src/a.zig
        \\@@ -1,7 +1,5 @@
        \\ x
        \\-const j = std
        \\-    .fs
        \\-    .path.join;
        \\+const j = std.Io.Dir.path.join;
        \\ y
        \\-const k = old;
        \\+const k = new;
        \\ z
        \\
    );
}

test "apply: a fix that starts inside the one before it is not made, and none is no change" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const old = "std.fs.path.join";
    const outer: Fix = .{ .start = 3, .end = 11, .text = ".Io.Dir.path" };
    const inner: Fix = .{ .start = 7, .end = 11, .text = "nothing" };
    try std.testing.expectEqualStrings("std.Io.Dir.path.join", try apply(arena, old, &.{ outer, inner }));
    try std.testing.expectEqualStrings(old, try apply(arena, old, &.{}));
    var out: Writer.Allocating = .init(arena);
    try writeDiff(arena, &out.writer, "a.zig", old, old, &.{});
    try std.testing.expectEqualStrings("", out.written());
}
