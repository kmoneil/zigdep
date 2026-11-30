//! `zigdep skill`: what an agent needs to work with zigdep, printed by the
//! binary itself, and tested here against what zigdep does: each example
//! in it is checked, and what the guide shows printed is what is printed.
//!
//! The guide is printed in parts. An agent reads it as a command's
//! output, and of a long one sees only the start, so `zigdep skill` prints
//! the guide with the topics left out, `zigdep skill fix` that topic, and
//! `--all` the whole. skill.md stays one file: a topic is a `### ` heading
//! under `## Topics` and what follows it, up to the next.

const std = @import("std");
const Io = std.Io;
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// The whole guide, frontmatter first: `zigdep skill --all` prints it.
pub const text = @embedFile("skill.md");

/// The frontmatter, from its first `---` line through its last.
const frontmatter = text[0 .. (std.mem.find(u8, text[4..], "\n---\n") orelse @compileError("skill.md: no end to the frontmatter")) + 4 + "\n---\n".len];

/// Where the guide starts after its frontmatter and the blank line under it.
const body_start = std.mem.findNonePos(u8, text, frontmatter.len, "\n") orelse text.len;

/// Where the topics start: the first `### ` heading under `## Topics`.
const parts_start = blk: {
    @setEvalBranchQuota(100_000);
    const topics_at = std.mem.find(u8, text, "\n## Topics\n") orelse @compileError("skill.md: no ## Topics");
    break :blk (std.mem.findPos(u8, text, topics_at + 1, "\n### ") orelse @compileError("skill.md: no topic under ## Topics")) + 1;
};

/// Where the topics end: the `## ` heading after them, or the end.
const parts_end = blk: {
    @setEvalBranchQuota(1_000_000);
    break :blk if (std.mem.findPos(u8, text, parts_start, "\n## ")) |at| at + 1 else text.len;
};

/// What `zigdep skill` prints, in two pieces: the guide after its
/// frontmatter, the topics left out.
pub const short: [2][]const u8 = .{ text[body_start..parts_start], text[parts_end..] };

/// What `zigdep skill --install` writes: the frontmatter, so an agent
/// knows when to load the skill, and a line handing over to `zigdep
/// skill`, so an installed skill is never older than the zigdep that
/// prints it.
pub const stub = frontmatter ++
    \\
    \\Run `zigdep skill` and follow what it prints: it is the guide to the zigdep installed on this machine, current for its version.
    \\
;

/// A topic of the guide: its `### ` heading and what follows it, up to
/// the next.
const Part = struct {
    name: []const u8,
    text: []const u8,
};

/// The topics, in the guide's order.
const Parts = struct {
    at: usize = parts_start,

    /// The next topic, or null after the last.
    pub fn next(it: *Parts) ?Part {
        if (it.at >= parts_end) return null;
        const end = if (std.mem.findPos(u8, text[0..parts_end], it.at + 1, "\n### ")) |at| at + 1 else parts_end;
        const part = text[it.at..end];
        it.at = end;
        const name_end = std.mem.findScalar(u8, part, '\n') orelse part.len;
        return .{ .name = part["### ".len..name_end], .text = part };
    }
};

/// The topic named `name`, or null when the guide has none.
pub fn partOf(name: []const u8) ?[]const u8 {
    var it: Parts = .{};
    while (it.next()) |part| {
        if (std.mem.eql(u8, part.name, name)) return part.text;
    }
    return null;
}

/// Every topic's name, in the guide's order, for a message:
/// `findings, fix, ...`.
pub fn names(arena: Allocator) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it: Parts = .{};
    while (it.next()) |part| {
        if (out.items.len > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, part.name);
    }
    return out.items;
}

/// Writes the stub to `dir/zigdep/SKILL.md`, making the directories, and
/// returns the path written.
pub fn install(arena: Allocator, io: Io, dir: []const u8) ![]const u8 {
    const sub = try Io.Dir.path.join(arena, &.{ dir, "zigdep" });
    try Io.Dir.cwd().createDirPath(io, sub);
    const path = try Io.Dir.path.join(arena, &.{ sub, "SKILL.md" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = stub });
    return path;
}

/// A fenced block of the guide: what follows the fence's backticks on its
/// line, and the lines inside, the last one's line break included.
const Block = struct { language: []const u8, body: []const u8 };

/// The fenced blocks of `doc`, in order.
fn blocks(arena: Allocator, doc: []const u8) ![]const Block {
    var found: std.ArrayList(Block) = .empty;
    var at: usize = 0;
    while (std.mem.findPos(u8, doc, at, "\n```")) |fence| {
        const language_start = fence + "\n```".len;
        const line_end = std.mem.findScalarPos(u8, doc, language_start, '\n') orelse return error.UnclosedBlock;
        const close = std.mem.findPos(u8, doc, line_end, "\n```") orelse return error.UnclosedBlock;
        try found.append(arena, .{ .language = doc[language_start..line_end], .body = doc[line_end + 1 .. close + 1] });
        at = close + "\n```".len;
    }
    return found.items;
}

test "the short guide fits in what an agent is shown of a command's output" {
    // Claude Code shows about 30,000 characters; well under it.
    const size = short[0].len + short[1].len;
    try std.testing.expect(size < 12_000);
    // And it says how to get the rest.
    try std.testing.expect(std.mem.find(u8, short[0], "zigdep skill <topic>") != null);
    try std.testing.expect(std.mem.find(u8, short[0], "\n### ") == null);
    try std.testing.expect(std.mem.startsWith(u8, short[0], "# zigdep"));
}

test "topics: each by its name, and the names the guide refers to are topics" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings("findings, fix, allow, baseline, output, build", try names(arena_state.allocator()));
    try std.testing.expect(std.mem.startsWith(u8, partOf("fix").?, "### fix\n"));
    try std.testing.expect(std.mem.find(u8, partOf("fix").?, "\n### ") == null);
    try std.testing.expectEqual(null, partOf("nothing"));
    // `zigdep skill fix` in the guide's prose names a topic.
    var at: usize = 0;
    const mention = "`zigdep skill ";
    while (std.mem.findPos(u8, text, at, mention)) |found| {
        at = found + mention.len;
        const name = text[at .. std.mem.findScalarPos(u8, text, at, '`') orelse text.len];
        if (std.mem.startsWith(u8, name, "<") or std.mem.startsWith(u8, name, "-")) continue;
        if (partOf(name) == null) {
            std.debug.print("skill.md refers to `zigdep skill {s}`, and has no such topic\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
}

test "install writes a stub that says when to load the skill and hands over to the binary" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try Io.Dir.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path, "skills" });
    const path = try install(arena, io, dir);
    try std.testing.expect(std.mem.endsWith(u8, path, Io.Dir.path.sep_str ++ "zigdep" ++ Io.Dir.path.sep_str ++ "SKILL.md"));
    const written = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 16));
    try std.testing.expectEqualStrings(stub, written);
    try std.testing.expect(std.mem.startsWith(u8, written, "---\nname: zigdep\ndescription: "));
    // What makes an agent load it when it has changed Zig code.
    const description = written[0..std.mem.find(u8, written[4..], "\n---\n").?];
    try std.testing.expect(std.mem.find(u8, description, ".zig file") != null);
    try std.testing.expect(std.mem.find(u8, description, "build.zig") != null);
    try std.testing.expect(std.mem.find(u8, written, "Run `zigdep skill`") != null);
}

test "every example in the guide: the code shown gives the output shown, and code shown alone gives none" {
    const test_options = @import("test_options");
    const check = @import("check.zig");
    const fix = @import("fix.zig");
    const Index = @import("index.zig").Index;
    const query = @import("query.zig");
    const World = @import("world.zig").World;
    const zig_env = @import("zig_env.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const found = try zig_env.find(gpa, arena, io, .{ .zig_exe = test_options.zig_exe });
    var std_dir = try Io.Dir.cwd().openDir(io, found.std_dir, .{});
    defer std_dir.close(io);
    var index: Index = .init(gpa, .{ .dir = .{ .io = io, .dir = std_dir } });
    defer index.deinit();
    var world = (try World.init(arena, &index, .{ .gpa = gpa, .io = io, .zig_exe = test_options.zig_exe })).?;
    world.zig_version = check.parseVersion(found.version.?);

    var examples: usize = 0;
    var outputs: usize = 0;
    // The Zig block last seen, until something says what it prints.
    var code: ?[:0]const u8 = null;
    var shown = true;
    for (try blocks(arena, text)) |block| {
        const is_code = std.mem.eql(u8, block.language, "zig");
        const is_output = std.mem.eql(u8, block.language, "console");
        if (!is_code and !is_output) continue;
        var out: Writer.Allocating = .init(arena);
        if (is_code) {
            // Code with no output shown after it reports nothing.
            if (!shown) try std.testing.expectEqualStrings("", try checked(arena, &world, code.?));
            code = try arena.dupeSentinel(u8, block.body, 0);
            shown = false;
            examples += 1;
            continue;
        }
        outputs += 1;
        const command_end = std.mem.findScalar(u8, block.body, '\n').?;
        const command = block.body[0..command_end];
        const printed = block.body[command_end + 1 ..];
        if (std.mem.eql(u8, command, "$ zigdep a.zig")) {
            try std.testing.expect(printed.len > 0);
            try std.testing.expectEqualStrings(printed, try checked(arena, &world, code.?));
            shown = true;
        } else if (std.mem.eql(u8, command, "$ zigdep --fix --dry-run a.zig")) {
            const fixed = try check.fixSource(gpa, arena, code.?, &world, .{});
            try fix.writeDiff(arena, &out.writer, "a.zig", code.?, fixed.source.?);
            try std.testing.expectEqualStrings(printed, out.written());
            shown = true;
        } else if (std.mem.cutPrefix(u8, command, "$ zigdep list ")) |name| {
            _ = try query.list(arena, &world, name, .text, &out.writer);
            try std.testing.expectEqualStrings(printed, out.written());
        } else {
            std.debug.print("skill.md shows `{s}`, which this test does not know how to run: show it some other way than a console block, or teach the test\n", .{command});
            return error.TestUnexpectedResult;
        }
    }
    if (!shown) try std.testing.expectEqualStrings("", try checked(arena, &world, code.?));
    try std.testing.expect(examples >= 8);
    try std.testing.expect(outputs >= 5);
}

/// What `zigdep a.zig` prints for `source`.
fn checked(arena: Allocator, world: *@import("world.zig").World, source: [:0]const u8) ![]const u8 {
    const check = @import("check.zig");
    const report = @import("report.zig");
    var out: Writer.Allocating = .init(arena);
    var reports: report.Out = .init(&out.writer, .text);
    _ = try check.checkSource(std.testing.allocator, "a.zig", source, world, .{}, &reports);
    return out.written();
}
