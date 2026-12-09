//! `docs/output.md` and the JSON form name the same fields: every key a
//! report holds is listed there, and every name listed there is a key a
//! report holds. And `docs/agents.md` shows the hook script as it is.
//! And what a document's console blocks are made of, for the test in
//! main.zig that runs each command the README and the pages of docs/ show.

const std = @import("std");
const Allocator = std.mem.Allocator;

const report = @import("report.zig");

const doc_path = "docs/output.md";

/// The names a section of the document lists: each `name` in backticks at
/// the start of a list item, and those after it joined by `, ` (as in
/// `- `line`, `column`: ...`).
fn listed(arena: Allocator, doc: []const u8, heading: []const u8) !std.array_hash_map.String(void) {
    var names: std.array_hash_map.String(void) = .empty;
    const start = (std.mem.find(u8, doc, heading) orelse return error.NoSection) + heading.len;
    const end = std.mem.findPos(u8, doc, start, "\n## ") orelse doc.len;
    var it = std.mem.splitScalar(u8, doc[start..end], '\n');
    while (it.next()) |line| {
        var rest = std.mem.trimStart(u8, line, " ");
        if (!std.mem.startsWith(u8, rest, "- `")) continue;
        rest = rest[2..];
        while (std.mem.startsWith(u8, rest, "`")) {
            const close = std.mem.findScalarPos(u8, rest, 1, '`') orelse return error.Unclosed;
            try names.put(arena, rest[1..close], {});
            rest = rest[close + 1 ..];
            if (!std.mem.startsWith(u8, rest, ", `")) break;
            rest = rest[2..];
        }
    }
    return names;
}

/// Every object key anywhere in `value`.
fn keys(arena: Allocator, value: std.json.Value, out: *std.array_hash_map.String(void)) !void {
    switch (value) {
        .object => |object| {
            var it = object.iterator();
            while (it.next()) |entry| {
                try out.put(arena, entry.key_ptr.*, {});
                try keys(arena, entry.value_ptr.*, out);
            }
        },
        .array => |array| for (array.items) |item| try keys(arena, item, out),
        else => {},
    }
}

test "docs/output.md lists every field of a JSON report, and no other" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const doc = try std.Io.Dir.cwd().readFileAlloc(io, doc_path, arena, .limited(1 << 20));

    // Reports with every field filled between them.
    var out: std.Io.Writer.Allocating = .init(arena);
    try report.writeSample(arena, &out.writer, .json, "a.zig", "const i = std.mem.indexOf;\nconst m: std.Mode = 1;\n");
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, out.written(), .{});
    var found: std.array_hash_map.String(void) = .empty;
    try keys(arena, value, &found);

    const names = try listed(arena, doc, "## JSON");
    var ok = true;
    for (found.keys()) |key| if (!names.contains(key)) {
        std.debug.print("{s}: `{s}` is in the json but not listed\n", .{ doc_path, key });
        ok = false;
    };
    for (names.keys()) |name| if (!found.contains(name)) {
        std.debug.print("{s}: `{s}` is listed but not in the json\n", .{ doc_path, name });
        ok = false;
    };
    try std.testing.expect(ok);
    try std.testing.expect(found.count() >= 13);
}

test "docs/agents.md shows scripts/claude-hook.sh as it is" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const doc = try std.Io.Dir.cwd().readFileAlloc(io, "docs/agents.md", arena, .limited(1 << 20));
    const script = try std.Io.Dir.cwd().readFileAlloc(io, "scripts/claude-hook.sh", arena, .limited(1 << 20));
    const fence = "\n```sh\n";
    const start = (std.mem.find(u8, doc, fence) orelse return error.NoScriptShown) + fence.len;
    const end = std.mem.findPos(u8, doc, start, "\n```\n") orelse return error.Unclosed;
    try std.testing.expectEqualStrings(script, doc[start .. end + 1]);
}

/// A command a document shows in a ```console block, and what it shows
/// printed under it.
pub const Shown = struct {
    /// The command's line in the document, from 1.
    line: usize,
    /// Whether it is the first of its block.
    opens: bool,
    /// Without its `$ `, and without a `  # comment` after it.
    command: []const u8,
    /// The lines under it, to the next command or the block's end, each
    /// with its line break.
    printed: []const u8,
};

/// Every command `doc` shows in a ```console block, in the order shown.
pub fn shown(arena: Allocator, doc: []const u8) ![]Shown {
    var all: std.ArrayList(Shown) = .empty;
    var in_block = false;
    var opens = false;
    var number: usize = 0;
    var it = std.mem.splitScalar(u8, doc, '\n');
    while (it.next()) |line| {
        number += 1;
        if (!in_block) {
            in_block = std.mem.eql(u8, line, "```console");
            opens = in_block;
        } else if (std.mem.eql(u8, line, "```")) {
            in_block = false;
        } else if (std.mem.startsWith(u8, line, "$ ")) {
            const command = line[2 .. std.mem.find(u8, line, "  #") orelse line.len];
            try all.append(arena, .{ .line = number, .opens = opens, .command = std.mem.trimEnd(u8, command, " "), .printed = "" });
            opens = false;
        } else {
            if (opens) return error.PrintedBeforeACommand;
            const last = &all.items[all.items.len - 1];
            last.printed = try std.mem.concat(arena, u8, &.{ last.printed, line, "\n" });
        }
    }
    if (in_block) return error.Unclosed;
    return all.items;
}

/// Whether a command of the block that `all[first]` opens is given
/// `option`, as an argument of its own.
pub fn given(all: []const Shown, first: usize, option: []const u8) bool {
    for (all[first..], 0..) |one, i| {
        if (i != 0 and one.opens) break;
        var it = std.mem.tokenizeScalar(u8, one.command, ' ');
        while (it.next()) |argument| if (std.mem.eql(u8, argument, option)) return true;
    }
    return false;
}

/// The line that stands for any lines, none too, in what a block shows
/// printed.
const elided = "...";

/// The lines of `text`, without their line breaks.
fn linesOf(arena: Allocator, text: []const u8) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    // The last line's break ends it; it does not begin another.
    const whole = if (std.mem.endsWith(u8, text, "\n")) text[0 .. text.len - 1] else text;
    var it = std.mem.splitScalar(u8, whole, '\n');
    if (text.len != 0) while (it.next()) |line| try lines.append(arena, line);
    return lines.items;
}

/// Whether `got` is what `printed` shows: line for line, a line that is
/// `...` standing for any lines.
pub fn sameAs(arena: Allocator, printed: []const u8, got: []const u8) !bool {
    const want = try linesOf(arena, printed);
    const have = try linesOf(arena, got);
    var w: usize = 0;
    var h: usize = 0;
    // Where the last `...` was, and the line of `have` it is tried up to.
    var after_elided: ?usize = null;
    var taken: usize = 0;
    while (h < have.len) {
        if (w < want.len and std.mem.eql(u8, want[w], elided)) {
            w += 1;
            after_elided = w;
            taken = h;
        } else if (w < want.len and std.mem.eql(u8, want[w], have[h])) {
            w += 1;
            h += 1;
        } else if (after_elided) |resume_at| {
            w = resume_at;
            taken += 1;
            h = taken;
        } else return false;
    }
    while (w < want.len and std.mem.eql(u8, want[w], elided)) w += 1;
    return w == want.len;
}

test "shown: the commands of console blocks, each with what is under it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const doc =
        \\Text, and a block of another kind:
        \\```sh
        \\$ not this
        \\```
        \\```console
        \\$ zigdep src     # every use
        \\src/a.zig:1:1: deprecated: x
        \\    hint: y
        \\$ zigdep list std.mem
        \\```
        \\More text.
        \\```console
        \\$ zigdep skill
        \\the guide
        \\```
        \\
    ;
    const all = try shown(arena, doc);
    try std.testing.expectEqual(3, all.len);
    try std.testing.expectEqualDeep(Shown{ .line = 6, .opens = true, .command = "zigdep src", .printed = "src/a.zig:1:1: deprecated: x\n    hint: y\n" }, all[0]);
    try std.testing.expectEqualDeep(Shown{ .line = 9, .opens = false, .command = "zigdep list std.mem", .printed = "" }, all[1]);
    try std.testing.expectEqualDeep(Shown{ .line = 13, .opens = true, .command = "zigdep skill", .printed = "the guide\n" }, all[2]);

    try std.testing.expectError(error.PrintedBeforeACommand, shown(arena, "```console\nprinted\n```\n"));
    try std.testing.expectError(error.Unclosed, shown(arena, "```console\n$ zigdep src\n"));

    // An option of one block's commands is not one of the next block's,
    // and part of another argument is not it.
    try std.testing.expect(given(all, 0, "list"));
    try std.testing.expect(given(all, 0, "src"));
    try std.testing.expect(!given(all, 0, "skill"));
    try std.testing.expect(!given(all, 0, "std"));
    try std.testing.expect(given(all, 2, "skill"));
    try std.testing.expect(!given(all, 2, "list"));
}

test "sameAs: line for line, and `...` for any lines" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expect(try sameAs(arena, "", ""));
    try std.testing.expect(try sameAs(arena, "a\nb\n", "a\nb\n"));
    try std.testing.expect(!try sameAs(arena, "a\nb\n", "a\n"));
    try std.testing.expect(!try sameAs(arena, "a\n", "a\nb\n"));
    try std.testing.expect(!try sameAs(arena, "", "a\n"));
    try std.testing.expect(!try sameAs(arena, "a\n", ""));
    // None, one or many lines, at the start, in the middle and at the end.
    try std.testing.expect(try sameAs(arena, "a\n...\nd\n", "a\nd\n"));
    try std.testing.expect(try sameAs(arena, "a\n...\nd\n", "a\nb\nc\nd\n"));
    try std.testing.expect(try sameAs(arena, "...\nd\n", "a\nd\n"));
    try std.testing.expect(try sameAs(arena, "a\n...\n", "a\n"));
    try std.testing.expect(try sameAs(arena, "a\n...\n", "a\nb\nc\n"));
    try std.testing.expect(try sameAs(arena, "...\n", ""));
    // The line after it is looked for again where it was first met too early.
    try std.testing.expect(try sameAs(arena, "a\n...\nb\nc\n", "a\nb\nx\nb\nc\n"));
    try std.testing.expect(try sameAs(arena, "...\nb\n...\nd\n", "a\nb\nc\nd\n"));
    try std.testing.expect(!try sameAs(arena, "a\n...\nd\n", "a\nb\nc\n"));
    try std.testing.expect(!try sameAs(arena, "a\n...\nd\n", "b\nc\nd\n"));
    // Only a whole line is one: a line that ends in dots is itself.
    try std.testing.expect(!try sameAs(arena, "a...\n", "ab\n"));
    // A blank line shown is a blank line printed.
    try std.testing.expect(try sameAs(arena, "a\n\nb\n", "a\n\nb\n"));
    try std.testing.expect(!try sameAs(arena, "a\n\nb\n", "a\nb\n"));
    try std.testing.expect(!try sameAs(arena, "a\n", "a\n\n"));
    try std.testing.expect(try sameAs(arena, "\n", "\n"));
}
