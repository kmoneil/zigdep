//! `docs/output.md` and the JSON form name the same fields: every key a
//! report holds is listed there, and every name listed there is a key a
//! report holds. And `docs/agents.md` shows the hook script as it is.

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
