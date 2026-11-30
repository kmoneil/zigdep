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

/// `source` with `fixes` made, and how many were: those `chosen` gives.
/// Allocated with `arena`.
pub fn apply(arena: Allocator, source: []const u8, fixes: []const Fix) Allocator.Error!struct { [:0]u8, usize } {
    const made = try chosen(arena, fixes);
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    for (made) |fix| {
        try out.appendSlice(arena, source[at..fix.start]);
        try out.appendSlice(arena, fix.text);
        at = fix.end;
    }
    try out.appendSlice(arena, source[at..]);
    return .{ try out.toOwnedSliceSentinel(arena, 0), made.len };
}

/// The fixes `apply` makes, in the order they start in. One that starts
/// before the one before it ends is not made: it is inside what that one
/// rewrote, and is there to make again in what comes of it. Allocated
/// with `arena`.
pub fn chosen(arena: Allocator, fixes: []const Fix) Allocator.Error![]const Fix {
    const ordered = try arena.dupe(Fix, fixes);
    std.mem.sort(Fix, ordered, {}, struct {
        fn before(_: void, a: Fix, b: Fix) bool {
            return a.start < b.start;
        }
    }.before);
    var kept: usize = 0;
    var at: usize = 0;
    for (ordered) |fix| {
        if (fix.start < at) continue;
        ordered[kept] = fix;
        kept += 1;
        at = fix.end;
    }
    return ordered[0..kept];
}

/// What becomes of a line from one text to the other.
const Op = enum { keep, delete, insert };

const context = 3;

/// Writes the unified diff from `old` to `new`, naming the file `path`.
/// Nothing when they are the same.
pub fn writeDiff(arena: Allocator, w: *Writer, path: []const u8, old: []const u8, new: []const u8) (Allocator.Error || Writer.Error)!void {
    const old_lines = try linesOf(arena, old);
    const new_lines = try linesOf(arena, new);
    const ops = try script(arena, old_lines, new_lines) orelse try replaced(arena, old_lines.len, new_lines.len);
    var header = false;

    var i: usize = 0;
    var old_at: usize = 0;
    var new_at: usize = 0;
    while (i < ops.len) {
        if (ops[i] == .keep) {
            i += 1;
            old_at += 1;
            new_at += 1;
            continue;
        }
        const end = hunkEnd(ops, i);
        const before = @min(context, i);
        const after = @min(context, ops.len - end);
        if (!header) try w.print("--- a/{s}\n+++ b/{s}\n", .{ path, path });
        header = true;
        try writeHunk(w, ops[i - before .. end + after], old_lines[old_at - before ..], new_lines[new_at - before ..], old_at - before, new_at - before);
        for (ops[i..end]) |op| {
            if (op != .insert) old_at += 1;
            if (op != .delete) new_at += 1;
        }
        i = end;
    }
}

/// Where the hunk whose first change is `ops[start]` ends: past every
/// change that fewer than seven kept lines part from the one before, so
/// that their context of three lines each side joins up.
fn hunkEnd(ops: []const Op, start: usize) usize {
    var end = start;
    var kept: usize = 0;
    for (ops[start..], start..) |op, at| {
        if (op != .keep) {
            end = at + 1;
            kept = 0;
        } else {
            kept += 1;
            if (kept > 2 * context) break;
        }
    }
    return end;
}

/// One hunk: `ops` over the lines of each text from where it starts.
fn writeHunk(w: *Writer, ops: []const Op, old_lines: []const []const u8, new_lines: []const []const u8, old_start: usize, new_start: usize) Writer.Error!void {
    var old_count: usize = 0;
    var new_count: usize = 0;
    for (ops) |op| {
        if (op != .insert) old_count += 1;
        if (op != .delete) new_count += 1;
    }
    try w.print("@@ -{d},{d} +{d},{d} @@\n", .{ old_start + 1, old_count, new_start + 1, new_count });
    var old_at: usize = 0;
    var new_at: usize = 0;
    for (ops) |op| switch (op) {
        .keep => {
            try writeLine(w, ' ', old_lines[old_at]);
            old_at += 1;
            new_at += 1;
        },
        .delete => {
            try writeLine(w, '-', old_lines[old_at]);
            old_at += 1;
        },
        .insert => {
            try writeLine(w, '+', new_lines[new_at]);
            new_at += 1;
        },
    };
}

/// A line of a hunk, `line` with its line break: one with none, the last
/// of a text, is marked as patch(1) reads it, or the patch would add one.
fn writeLine(w: *Writer, mark: u8, line: []const u8) Writer.Error!void {
    try w.writeByte(mark);
    try w.writeAll(line);
    if (!std.mem.endsWith(u8, line, "\n")) try w.writeAll("\n\\ No newline at end of file\n");
}

/// How many edits `script` looks for at most. Its memory grows with
/// their square: at this many it is about 32 MB.
const max_edits = 2000;

/// The shortest run of keeps, deletes and inserts that makes `a` into
/// `b`, by Myers' algorithm: the work grows with how much differs, which
/// here is a few lines of a file. Deletes come before the inserts that
/// replace them. Null when it takes more than `max_edits`.
fn script(arena: Allocator, a: []const []const u8, b: []const []const u8) Allocator.Error!?[]Op {
    const trace = try rounds(arena, a, b) orelse return null;
    // Back from the end, an edit at a time.
    var ops: std.ArrayList(Op) = .empty;
    var x = a.len;
    var y = b.len;
    var d = trace.len - 1;
    while (d > 0) : (d -= 1) {
        const edits: isize = @intCast(d);
        const k = @as(isize, @intCast(x)) - @as(isize, @intCast(y));
        // The round before kept its diagonals from `-(d - 1)` on.
        const before = trace[d - 1];
        const down = fromAbove(before, edits - 1, k, edits);
        const from_k = if (down) k + 1 else k - 1;
        const from_x = before[@intCast(from_k + edits - 1)];
        const from_y: usize = @intCast(@as(isize, @intCast(from_x)) - from_k);
        while (x > from_x + @intFromBool(!down) and y > from_y + @intFromBool(down)) {
            try ops.append(arena, .keep);
            x -= 1;
            y -= 1;
        }
        try ops.append(arena, if (down) .insert else .delete);
        x = from_x;
        y = from_y;
    }
    for (0..x) |_| try ops.append(arena, .keep);
    std.mem.reverse(Op, ops.items);
    settle(ops.items);
    return ops.items;
}

/// For each number of edits up to the fewest that make `a` into `b`: how
/// far along `a` a path with that many gets on each diagonal it reaches,
/// from diagonal `-edits` on. A diagonal is a line of `x - y`: going
/// down it keeps a line of both. Null past `max_edits`.
fn rounds(arena: Allocator, a: []const []const u8, b: []const []const u8) Allocator.Error!?[]const []const usize {
    const max = a.len + b.len;
    const middle: isize = @intCast(max);
    const furthest = try arena.alloc(usize, 2 * max + 2);
    @memset(furthest, 0);
    var trace: std.ArrayList([]const usize) = .empty;
    for (0..max + 1) |round| {
        if (round > max_edits) return null;
        const edits: isize = @intCast(round);
        var done = false;
        var k = -edits;
        while (k <= edits and !done) : (k += 2) {
            const down = fromAbove(furthest, middle, k, edits);
            var x = if (down) furthest[@intCast(k + 1 + middle)] else furthest[@intCast(k - 1 + middle)] + 1;
            var y: usize = @intCast(@as(isize, @intCast(x)) - k);
            while (x < a.len and y < b.len and std.mem.eql(u8, a[x], b[y])) {
                x += 1;
                y += 1;
            }
            furthest[@intCast(k + middle)] = x;
            done = x >= a.len and y >= b.len;
        }
        try trace.append(arena, try arena.dupe(usize, furthest[max - round .. max + round + 1]));
        if (done) break;
    }
    return trace.items;
}

/// Whether the furthest path on diagonal `k` after `edits` edits comes
/// down from the diagonal above, an insert, rather than across from the
/// one below, a delete. `row[k + offset]` is how far diagonal `k` got
/// the round before.
fn fromAbove(row: []const usize, offset: isize, k: isize, edits: isize) bool {
    if (k == -edits) return true;
    if (k == edits) return false;
    return row[@intCast(k - 1 + offset)] < row[@intCast(k + 1 + offset)];
}

/// The run that takes out each of `old` lines and puts in each of `new`:
/// a diff that holds whatever the texts are, for when finding the
/// shortest costs too much.
fn replaced(arena: Allocator, old: usize, new: usize) Allocator.Error![]Op {
    const ops = try arena.alloc(Op, old + new);
    @memset(ops[0..old], .delete);
    @memset(ops[old..], .insert);
    return ops;
}

/// Puts the deletes of each run of changes before its inserts, as a
/// unified diff is read.
fn settle(ops: []Op) void {
    var start: usize = 0;
    while (start < ops.len) {
        if (ops[start] == .keep) {
            start += 1;
            continue;
        }
        var end = start;
        var deletes: usize = 0;
        while (end < ops.len and ops[end] != .keep) : (end += 1) deletes += @intFromBool(ops[end] == .delete);
        @memset(ops[start..][0..deletes], .delete);
        @memset(ops[start + deletes .. end], .insert);
        start = end;
    }
}

/// The lines of `text`, each with its line break: a last line with none
/// is a line, and differs from the same text with one, and the nothing
/// after a final break is not a line.
fn linesOf(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    while (start < text.len) {
        const end = if (std.mem.findScalarPos(u8, text, start, '\n')) |at| at + 1 else text.len;
        try lines.append(arena, text[start..end]);
        start = end;
    }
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
    const new, const made = try apply(arena, old, fixes);
    try std.testing.expectEqual(fixes.len, made);
    try std.testing.expectEqualStrings(expected_new, new);
    var out: Writer.Allocating = .init(arena);
    try writeDiff(arena, &out.writer, "src/a.zig", old, new);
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
    const new, _ = try apply(arena, old, &fixes);
    var out: Writer.Allocating = .init(arena);
    try writeDiff(arena, &out.writer, "a.zig", old, new);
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
        \\\ No newline at end of file
        \\+c(find)
        \\\ No newline at end of file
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

test "writeDiff: past max_edits, one hunk that takes every line out and puts every line in" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Every other line changed: more edits than the search is let make.
    var old: std.ArrayList(u8) = .empty;
    var new: std.ArrayList(u8) = .empty;
    const lines = max_edits + 2;
    for (0..lines) |i| {
        try old.print(arena, "{s}{d}\n", .{ if (i % 2 == 0) "old" else "same", i });
        try new.print(arena, "{s}{d}\n", .{ if (i % 2 == 0) "new" else "same", i });
    }
    var out: Writer.Allocating = .init(arena);
    try writeDiff(arena, &out.writer, "a", old.items, new.items);
    const header = try arena.print("--- a/a\n+++ b/a\n@@ -1,{d} +1,{d} @@\n-old0\n", .{ lines, lines });
    try std.testing.expect(std.mem.startsWith(u8, out.written(), header));
    try std.testing.expectEqual(2 * lines, std.mem.count(u8, out.written(), "\n") - 3);
}

test "apply: a fix that starts inside the one before it is not made, and none is no change" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const old = "std.fs.path.join";
    const outer: Fix = .{ .start = 3, .end = 11, .text = ".Io.Dir.path" };
    const inner: Fix = .{ .start = 7, .end = 11, .text = "nothing" };
    // Whatever order they are given in.
    const nested, const made = try apply(arena, old, &.{ inner, outer });
    try std.testing.expectEqualStrings("std.Io.Dir.path.join", nested);
    try std.testing.expectEqual(1, made);
    const same, const none = try apply(arena, old, &.{});
    try std.testing.expectEqualStrings(old, same);
    try std.testing.expectEqual(0, none);
    var out: Writer.Allocating = .init(arena);
    try writeDiff(arena, &out.writer, "a.zig", old, old);
    try std.testing.expectEqualStrings("", out.written());
}

test "writeDiff: lines added, lines taken out, and a file with nothing in common" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: Writer.Allocating = .init(arena);
    try writeDiff(arena, &out.writer, "a", "1\n2\n3\n4\n5\n6\n7\n8\n", "1\n2\nnew\n3\n4\n5\n6\n8\n");
    try std.testing.expectEqualStrings(
        \\--- a/a
        \\+++ b/a
        \\@@ -1,8 +1,8 @@
        \\ 1
        \\ 2
        \\+new
        \\ 3
        \\ 4
        \\ 5
        \\ 6
        \\-7
        \\ 8
        \\
    , out.written());
    out.clearRetainingCapacity();
    try writeDiff(arena, &out.writer, "a", "x\ny\n", "p\nq\nr\n");
    try std.testing.expectEqualStrings("--- a/a\n+++ b/a\n@@ -1,2 +1,3 @@\n-x\n-y\n+p\n+q\n+r\n", out.written());
    out.clearRetainingCapacity();
    try writeDiff(arena, &out.writer, "a", "", "p\n");
    try std.testing.expectEqualStrings("--- a/a\n+++ b/a\n@@ -1,0 +1,1 @@\n+p\n", out.written());
}
