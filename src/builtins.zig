//! Deprecated builtin functions: `@intFromEnum`, where `@backingInt` is
//! what to write. No doc comment says so, since a builtin has none: the
//! language reference does, and that is a page, not a file std reads. So
//! there is a table here, and what makes a row hold is read from the std
//! in use:
//!
//! - the builtin is still in `std/zig/BuiltinFn.zig`, the compiler's list;
//! - the builtin that arrived to replace it is there too, or, where none
//!   did, the Zig is known to be the one that marks it or a later one;
//! - `zig fmt` is said to rewrite it only when `std/zig/Ast/Render.zig`,
//!   which is `zig fmt`, names it.
//!
//! A test holds the table to the language reference of the Zig that builds
//! zigdep, where the distribution has one: a builtin a new Zig deprecates
//! fails it.

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;

const Index = @import("index.zig").Index;
const Finding = @import("report.zig").Finding;
const World = @import("world.zig").World;

/// A builtin function some Zig deprecates, and what to use.
pub const Row = struct {
    name: []const u8,
    /// What the language reference says to use.
    use: []const u8,
    /// The first Zig whose language reference marks it.
    since: std.SemanticVersion,
    /// A builtin that came with the deprecation: a std lists it exactly
    /// when the row holds for it. Null when none did.
    arrived: ?[]const u8 = null,
    /// What `zig fmt` writes in its place, in a Zig whose `zig fmt`
    /// rewrites it.
    fmt: ?[]const u8 = null,
};

/// Read from the language reference of 0.15.2, 0.16.0 and 0.17.0: none of
/// the three is marked before 0.17.0.
pub const table = [_]Row{
    .{
        .name = "@intFromFloat",
        .use = "@trunc",
        .since = .{ .major = 0, .minor = 17, .patch = 0 },
    },
    .{
        .name = "@intFromEnum",
        .use = "@backingInt or @bitCast",
        .since = .{ .major = 0, .minor = 17, .patch = 0 },
        .arrived = "@backingInt",
        .fmt = "@backingInt",
    },
    .{
        .name = "@enumFromInt",
        .use = "@fromBackingInt or @bitCast",
        .since = .{ .major = 0, .minor = 17, .patch = 0 },
        .arrived = "@fromBackingInt",
        .fmt = "@fromBackingInt(@intCast(...))",
    },
};

const list_path = "zig/BuiltinFn.zig";
const render_path = "zig/Ast/Render.zig";

/// Which rows hold for a std.
pub const Known = struct {
    held: [table.len]?Held = @splat(null),

    /// How a row holds for the std read.
    pub const Held = struct {
        /// Whether this Zig's `zig fmt` rewrites it.
        fmt: bool,
    };

    /// Reads which rows hold for the std `index` is over, of Zig `version`
    /// if that is known. None holds for a std with no list of builtins.
    pub fn read(index: *Index, version: ?std.SemanticVersion) Index.Error!Known {
        var known: Known = .{};
        const list = try index.sourceText(list_path) orelse return known;
        const render = try index.sourceText(render_path) orelse "";
        const at_least = versionFloor(list, version);
        for (table, &known.held) |row, *held| {
            if (!lists(list, row.name)) continue;
            const holds = if (row.arrived) |arrived|
                lists(list, arrived)
            else if (at_least) |zig|
                zig.order(row.since) != .lt
            else
                false;
            if (holds) held.* = .{ .fmt = row.fmt != null and lists(render, row.name) };
        }
        return known;
    }

    /// Which rows hold for Zig `version`, judged against with `--zig`, for
    /// code read with the std `index` is over: a row holds when that std
    /// has the builtin and `version` is the one that deprecated it, or
    /// later. None does when the version is not known.
    pub fn readAt(index: *Index, version: ?std.SemanticVersion) Index.Error!Known {
        var known: Known = .{};
        const zig = version orelse return known;
        const list = try index.sourceText(list_path) orelse return known;
        const render = try index.sourceText(render_path) orelse "";
        for (table, &known.held) |row, *held| {
            if (!lists(list, row.name) or zig.order(row.since) == .lt) continue;
            held.* = .{ .fmt = row.fmt != null and lists(render, row.name) };
        }
        return known;
    }
};

/// Whether the std `index` is over lists the builtin function `name`.
pub fn listed(index: *Index, name: []const u8) Index.Error!bool {
    return lists(try index.sourceText(list_path) orelse return false, name);
}

/// The oldest Zig a std that lists `list` can be of: `version`, or the
/// newest that added a builtin the list has, if later. A std that has a
/// builtin is of the Zig that added it, or a later one.
fn versionFloor(list: []const u8, version: ?std.SemanticVersion) ?std.SemanticVersion {
    var at_least = version;
    for (table) |row| {
        if (!lists(list, row.arrived orelse continue)) continue;
        if (at_least == null or at_least.?.order(row.since) == .lt) at_least = row.since;
    }
    return at_least;
}

/// Whether `source`, Zig code, has `name` as a string literal.
pub fn lists(source: []const u8, name: []const u8) bool {
    var from: usize = 0;
    while (std.mem.findPos(u8, source, from, name)) |at| : (from = at + 1) {
        if (at > 0 and source[at - 1] == '"' and at + name.len < source.len and source[at + name.len] == '"') return true;
    }
    return false;
}

/// The row for the builtin `name`, by its place in the table.
fn rowOf(name: []const u8) ?usize {
    for (table, 0..) |row, i| {
        if (std.mem.eql(u8, row.name, name)) return i;
    }
    return null;
}

/// Appends a finding to `out` for each use in `tree` of a builtin function
/// the Zig in use deprecates. Allocated with `arena`.
pub fn check(arena: Allocator, tree: *const Ast, world: *World, out: *std.ArrayList(Finding)) Index.Error!void {
    // By the call, rather than its name's token: `@intFromFloat`'s rewrite
    // reads its arguments.
    for (tree.nodes.items(.tag), 0..) |tag, n| {
        switch (tag) {
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {},
            else => continue,
        }
        const call: Ast.Node.Index = @fromBackingInt(@intCast(n));
        const token = tree.nodeMainToken(call);
        const at = rowOf(tree.tokenSlice(token)) orelse continue;
        // Asked only now: most files use none of them.
        const held = (try world.builtins()).held[at] orelse continue;
        const row = table[at];
        var finding: Finding = .{
            .offset = tree.tokenStart(token),
            .kind = .deprecated,
            .message = try arena.print("{s}, use {s}", .{ row.name, row.use }),
            .hint = if (held.fmt) try arena.print("zig fmt rewrites it to {s}", .{row.fmt.?}) else null,
            .item = row.name,
            .replacement = row.use,
            .confidence = .exact,
            .left = .builtin,
        };
        if (std.mem.eql(u8, row.name, "@intFromFloat")) try truncFix(arena, tree, call, &finding);
        try out.append(arena, finding);
    }
}

/// The builtins that give an integer when the result type is one, as
/// `@intFromFloat` does: around one of them it says nothing more.
const rounding = [_][]const u8{ "@floor", "@ceil", "@round", "@trunc" };

/// The rewrite for the `@intFromFloat` call `call`, which the language
/// reference says is `@trunc` itself: `@trunc(x)` for `@intFromFloat(x)`,
/// and `@floor(x)` alone for `@intFromFloat(@floor(x))`, since `@floor`
/// gives an integer where the result is one.
fn truncFix(arena: Allocator, tree: *const Ast, call: Ast.Node.Index, finding: *Finding) Allocator.Error!void {
    const token = tree.nodeMainToken(call);
    var buffer: [2]Ast.Node.Index = undefined;
    const params = tree.builtinCallParams(&buffer, call) orelse return;
    if (params.len != 1) return;
    finding.left = null;
    const inner = params[0];
    const inner_tag = tree.nodeTag(inner);
    const rounds = (inner_tag == .builtin_call_two or inner_tag == .builtin_call_two_comma) and for (rounding) |name| {
        if (std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(inner)), name)) break true;
    } else false;
    if (!rounds) {
        finding.fix = .{ .start = tree.tokenStart(token), .end = tree.tokenStart(token) + "@intFromFloat".len, .text = "@trunc" };
        return;
    }
    const last = tree.lastToken(call);
    finding.fix = .{ .start = tree.tokenStart(token), .end = tree.tokenStart(last) + tree.tokenSlice(last).len, .text = tree.getNodeSource(inner) };
    finding.hint = try arena.print("{s} alone does it here: it gives an integer where the result is one", .{tree.tokenSlice(tree.nodeMainToken(inner))});
}

/// A std that lists `builtins`, and whose `zig fmt` names `rewritten`.
fn fixture(arena: Allocator, builtins: []const []const u8, rewritten: []const []const u8) ![2]@import("index.zig").Source.MemoryFile {
    var list: std.ArrayList(u8) = .empty;
    try list.appendSlice(arena, "pub const list = .{\n");
    for (builtins) |name| try list.print(arena, "    .{{ \"{s}\", .{{}} }},\n", .{name});
    try list.appendSlice(arena, "};\n");
    var render: std.ArrayList(u8) = .empty;
    for (rewritten) |name| try render.print(arena, "const x{d} = \"{s}\";\n", .{ render.items.len, name });
    return .{
        .{ .path = list_path, .text = try arena.dupeSentinel(u8, list.items, 0) },
        .{ .path = render_path, .text = try arena.dupeSentinel(u8, render.items, 0) },
    };
}

fn expectHeld(builtins: []const []const u8, rewritten: []const []const u8, version: ?std.SemanticVersion, expected: [table.len]?Known.Held) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const files = try fixture(arena_state.allocator(), builtins, rewritten);
    var index: Index = .init(std.testing.allocator, .{ .memory = &files });
    defer index.deinit();
    try std.testing.expectEqual(expected, (try Known.read(&index, version)).held);
}

test "Known.read: a row holds when the std says so, whatever the version is said to be" {
    const old = [_][]const u8{ "@intFromFloat", "@intFromEnum", "@enumFromInt", "@trunc" };
    const new = old ++ [_][]const u8{ "@backingInt", "@fromBackingInt" };
    const both = [_][]const u8{ "@intFromEnum", "@enumFromInt" };
    const v16: std.SemanticVersion = .{ .major = 0, .minor = 16, .patch = 0 };
    const v17: std.SemanticVersion = .{ .major = 0, .minor = 17, .patch = 1 };

    // 0.17: all three, and zig fmt rewrites two.
    try expectHeld(&new, &both, v17, .{ .{ .fmt = false }, .{ .fmt = true }, .{ .fmt = true } });
    // The same std named by its directory: its builtins say it is 0.17.
    try expectHeld(&new, &both, null, .{ .{ .fmt = false }, .{ .fmt = true }, .{ .fmt = true } });
    // A zig fmt that no longer rewrites them.
    try expectHeld(&new, &.{}, v17, .{ .{ .fmt = false }, .{ .fmt = false }, .{ .fmt = false } });
    // 0.16 and before: `@backingInt` is not there to use.
    try expectHeld(&old, &.{}, v16, @splat(null));
    try expectHeld(&old, &.{}, null, @splat(null));
    // A Zig that has removed one of them: gone is not deprecated.
    try expectHeld(&.{ "@intFromEnum", "@backingInt", "@fromBackingInt" }, &both, null, .{ null, .{ .fmt = true }, null });
    // No list of builtins to read.
    var index: Index = .init(std.testing.allocator, .{ .memory = &.{} });
    defer index.deinit();
    try std.testing.expectEqual(@as([table.len]?Known.Held, @splat(null)), (try Known.read(&index, v17)).held);
}

test "lists: the name as a whole string literal" {
    try std.testing.expect(lists(".{ \"@trunc\", .{} }", "@trunc"));
    try std.testing.expect(!lists(".{ \"@truncate\", .{} }", "@trunc"));
    try std.testing.expect(!lists("// @trunc is one", "@trunc"));
    try std.testing.expect(lists("\"@truncate\", \"@trunc\"", "@trunc"));
}

/// The builtins the language reference at `html` marks: those whose
/// section starts, after the signature, with a paragraph that starts
/// "Deprecated". Allocated with `arena`.
fn marked(arena: Allocator, html: []const u8) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    const heading = "<h3 id=\"";
    var from: usize = 0;
    while (std.mem.findPos(u8, html, from, heading)) |at| {
        from = at + heading.len;
        const end = std.mem.findPos(u8, html, from, "<h") orelse html.len;
        const section = html[at..end];
        // `<h3 id="x"><a href="#toc-x">@x</a>`
        const name_start = (std.mem.find(u8, section, "\">@") orelse continue) + 2;
        const name_end = std.mem.findPos(u8, section, name_start, "</a>") orelse continue;
        const signature_end = std.mem.find(u8, section, "</pre>") orelse continue;
        const paragraph = (std.mem.findPos(u8, section, signature_end, "<p>") orelse continue) + 3;
        if (!std.mem.startsWith(u8, std.mem.trimStart(u8, section[paragraph..], " \t\r\n"), "Deprecated")) continue;
        try names.append(arena, section[name_start..name_end]);
    }
    return names.items;
}

test "marked: the builtins a language reference says are deprecated" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const names = try marked(arena_state.allocator(),
        \\<h2 id="Builtin-Functions"><a href="#toc-Builtin-Functions">Builtin Functions</a></h2>
        \\<h3 id="intFromEnum"><a href="#toc-intFromEnum">@intFromEnum</a> <a class="hdr" href="#intFromEnum">§</a></h3>
        \\      <pre><code><span class="tok-builtin">@intFromEnum</span>(e: anytype) anytype</code></pre>
        \\      <p>
        \\      Deprecated. Use <a href="#backingInt">@backingInt</a> instead.
        \\      </p>
        \\<h3 id="intFromFloat"><a href="#toc-intFromFloat">@intFromFloat</a></h3>
        \\      <pre><code>@intFromFloat(float: anytype) anytype</code></pre>
        \\      <p>Deprecated. Equivalent to <a href="#trunc">@trunc</a>.</p>
        \\<h3 id="trunc"><a href="#toc-trunc">@trunc</a></h3>
        \\      <pre><code>@trunc(value: anytype) anytype</code></pre>
        \\      <p>Rounds toward zero. <code>@intFromFloat</code> is deprecated.</p>
        \\<h3 id="Deprecated"><a href="#toc-Deprecated">Deprecated things</a></h3>
        \\      <p>Deprecated.</p>
        \\
    );
    try std.testing.expectEqual(2, names.len);
    try std.testing.expectEqualStrings("@intFromEnum", names[0]);
    try std.testing.expectEqualStrings("@intFromFloat", names[1]);
}

test "the table is what the language reference of the Zig that builds this marks" {
    const test_options = @import("test_options");
    const zig_env = @import("zig_env.zig");
    const Io = std.Io;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const found = try zig_env.find(gpa, arena, io, .{ .zig_exe = test_options.zig_exe });
    // `lib/std` in a release's archive, `lib/zig/std` where a package
    // manager installs it: `doc` is beside `lib` in both.
    const html: []const u8 = for ([_][]const u8{ "../../doc/langref.html", "../../../doc/langref.html" }) |beside| {
        const path = try Io.Dir.path.resolveAlloc(arena, &.{ found.std_dir, beside });
        break Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 24)) catch continue;
    } else {
        std.debug.print("no doc/langref.html beside {s}: the table of deprecated builtins is not checked against this Zig\n", .{found.std_dir});
        return error.SkipZigTest;
    };

    var dir = try Io.Dir.cwd().openDir(io, found.std_dir, .{});
    defer dir.close(io);
    var index: Index = .init(gpa, .{ .dir = .{ .io = io, .dir = dir } });
    defer index.deinit();
    try std.testing.expect(try agreesWithLangref(arena, &index, found.version.?, html));
}

/// Whether the table agrees with `html`, the language reference of Zig
/// `version`, on which builtin functions the std `index` reads deprecates:
/// the reference marks each row that holds, and only those. Each
/// disagreement is said on stderr.
pub fn agreesWithLangref(arena: Allocator, index: *Index, version: []const u8, html: []const u8) !bool {
    const known = try Known.read(index, @import("check.zig").parseVersion(version));
    const names = try marked(arena, html);
    var ok = true;
    for (names) |name| {
        const at = rowOf(name) orelse {
            std.debug.print("{s}: the language reference of Zig {s} marks it deprecated, and the table in src/builtins.zig has no row for it\n", .{ name, version });
            ok = false;
            continue;
        };
        if (known.held[at] == null) {
            std.debug.print("{s}: the language reference of Zig {s} marks it deprecated, and its row does not hold for this std\n", .{ name, version });
            ok = false;
        }
    }
    for (table, known.held) |row, held| {
        if (held == null) continue;
        for (names) |name| {
            if (std.mem.eql(u8, name, row.name)) break;
        } else {
            std.debug.print("{s}: its row holds for this std, and the language reference of Zig {s} does not mark it deprecated\n", .{ row.name, version });
            ok = false;
        }
    }
    return ok;
}

test "zig fmt rewrites exactly the builtins the hint says it does" {
    const test_options = @import("test_options");
    const zig_env = @import("zig_env.zig");
    const Io = std.Io;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const found = try zig_env.find(gpa, arena, io, .{ .zig_exe = test_options.zig_exe });
    var dir = try Io.Dir.cwd().openDir(io, found.std_dir, .{});
    defer dir.close(io);
    var index: Index = .init(gpa, .{ .dir = .{ .io = io, .dir = dir } });
    defer index.deinit();
    const known = try Known.read(&index, @import("check.zig").parseVersion(found.version.?));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (table, known.held) |row, held| {
        const fmt_rewrites = (held orelse continue).fmt;
        try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = try arena.print("pub fn f(x: anytype) void {{\n    _ = {s}(x);\n}}\n", .{row.name}) });
        const result = try std.process.run(gpa, io, .{ .argv = &.{ test_options.zig_exe, "fmt", "a.zig" }, .cwd = .{ .dir = tmp.dir } });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expect(result.term.success());
        const after = try tmp.dir.readFileAlloc(io, "a.zig", arena, .limited(1 << 16));
        const kept = std.mem.find(u8, after, row.name) != null;
        if (kept == fmt_rewrites) {
            std.debug.print("{s}: zig fmt {s} it, and the hint says the opposite\n", .{ row.name, if (kept) "keeps" else "rewrites" });
            return error.TestUnexpectedResult;
        }
        // What the hint says it becomes, up to its arguments.
        if (fmt_rewrites) {
            const becomes = row.fmt.?[0 .. std.mem.find(u8, row.fmt.?, "(...)") orelse row.fmt.?.len];
            try std.testing.expect(std.mem.find(u8, after, becomes) != null);
        }
    }
}
