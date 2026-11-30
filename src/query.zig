//! What is asked before code is written: `zigdep list`, every name the
//! Zig in use deprecates and what to write in its place, and `zigdep
//! explain <name>`, what it says of one. Both read the index a check
//! reads, so they say of a name what a check would.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const builtins = @import("builtins.zig");
const catalog = @import("catalog.zig");
const index_zig = @import("index.zig");
const Index = index_zig.Index;
const ContainerId = index_zig.ContainerId;
const DeclId = index_zig.DeclId;
const markers = @import("markers.zig");
const World = @import("world.zig").World;

/// What answering `list` and `explain` can fail with.
pub const Error = Index.Error || Writer.Error;

/// Whether `name` is `prefix` or a name under it: `std.mem.find` is under
/// `std.mem`, and `std.memory` is not.
fn under(prefix: []const u8, name: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, name, prefix) orelse return false;
    return rest.len == 0 or rest[0] == '.';
}

/// The Zig whose std is read, as a sentence names it.
pub const Zig = struct {
    /// Null for a std named by its directory, which has no zig to say.
    version: ?[]const u8,
    std_dir: []const u8,

    /// The Zig, as a sentence names it, for `{f}`.
    pub fn format(zig: Zig, w: *Writer) Writer.Error!void {
        if (zig.version) |version| return w.print("Zig {s}", .{version});
        try w.print("the Zig whose std is {s}", .{zig.std_dir});
    }
};

/// The forms `zigdep list` writes in.
pub const ListFormat = enum { text, md, json };

/// One line of `zigdep list`, and one object of its JSON form.
const Item = struct {
    item: []const u8,
    /// A path, or std's words when it names more than one thing.
    replacement: ?[]const u8 = null,
    /// What std says besides, when it names no replacement.
    reason: ?[]const u8 = null,
    removal: ?markers.Removal = null,
    /// `mem.zig:1482`, in the std directory. Null for a builtin function
    /// and for the `builtin` module, which are in no file of it.
    declared: ?[]const u8 = null,
};

/// Every name `world`'s Zig deprecates, `prefix` and what is under it when
/// one is given: std's and the `builtin` module's by path, then the
/// builtin functions. Allocated with `arena`.
fn items(arena: Allocator, world: *World, prefix: ?[]const u8) Index.Error![]Item {
    var all: std.ArrayList(Item) = .empty;
    // Both modules, where there is a zig to ask for the second.
    _ = try world.root("builtin");
    for (try catalog.entries(arena, world.index, try world.paths())) |entry| {
        if (entry.marker.class != .deprecated or !wanted(prefix, entry.path)) continue;
        try all.append(arena, try itemOf(arena, entry));
    }
    const known = try world.builtins();
    for (builtins.table, known.held) |row, held| {
        // A builtin's name has no dots: under a name, it is that name.
        if (held == null or !wanted(prefix, row.name)) continue;
        try all.append(arena, .{ .item = row.name, .replacement = row.use });
    }
    return all.items;
}

/// Whether `name` is one `list` asked for: all of them, or `prefix` and
/// what is under it.
fn wanted(prefix: ?[]const u8, name: []const u8) bool {
    return under(prefix orelse return true, name);
}

/// The line `list` writes for `entry`.
fn itemOf(arena: Allocator, entry: catalog.Entry) Allocator.Error!Item {
    return .{
        .item = entry.path,
        .replacement = if (entry.replacement) |r| r.text else null,
        .reason = if (entry.replacement == null) entry.marker.reason else null,
        .removal = entry.marker.removal,
        .declared = if (entry.line > 0) try arena.print("{s}:{d}", .{ entry.file, entry.line }) else null,
    };
}

/// Writes every name `world`'s Zig deprecates, a line each. Returns how
/// many.
pub fn list(arena: Allocator, world: *World, prefix: ?[]const u8, format: ListFormat, w: *Writer) Error!usize {
    const all = try items(arena, world, prefix);
    switch (format) {
        .text => for (all) |item| try writeLine(w, item),
        .md => {
            try w.writeAll("| Deprecated | Use | To be removed |\n|---|---|---|\n");
            for (all) |item| try writeRow(w, item);
        },
        .json => {
            try w.writeByte('[');
            for (all, 0..) |item, i| {
                try w.writeAll(if (i == 0) "\n" else ",\n");
                try std.json.Stringify.value(item, .{}, w);
            }
            try w.writeAll(if (all.len > 0) "\n]\n" else "]\n");
        },
    }
    return all.len;
}

/// `std.mem.indexOf -> std.mem.find`
fn writeLine(w: *Writer, item: Item) Writer.Error!void {
    try w.writeAll(item.item);
    if (item.replacement) |replacement| {
        try w.print(" -> {s}", .{replacement});
    } else if (item.reason) |reason| try w.print(": {s}", .{reason});
    if (item.removal) |removal| try w.print("  (to be removed {t} {s})", .{ removal.when, removal.version });
    try w.writeByte('\n');
}

/// A row of the Markdown table.
fn writeRow(w: *Writer, item: Item) Writer.Error!void {
    try w.print("| `{s}` | ", .{item.item});
    if (item.replacement) |replacement| {
        // Code when it is one name, words when it is several.
        if (std.mem.findScalar(u8, replacement, ' ') == null) {
            try w.print("`{s}`", .{replacement});
        } else try writeCell(w, replacement);
    } else if (item.reason) |reason| try writeCell(w, reason);
    try w.writeAll(" | ");
    if (item.removal) |removal| try w.print("{t} {s}", .{ removal.when, removal.version });
    try w.writeAll(" |\n");
}

/// `text` as a table cell holds it.
fn writeCell(w: *Writer, text: []const u8) Writer.Error!void {
    for (text) |c| switch (c) {
        '|' => try w.writeAll("\\|"),
        '\n' => try w.writeByte(' '),
        else => try w.writeByte(c),
    };
}

/// Writes what `world`'s Zig, named `zig`, says of `name`: a path from
/// `std` or `builtin`, or a builtin function. Returns whether the name is
/// one to write: there, and not deprecated.
pub fn explain(arena: Allocator, world: *World, zig: Zig, name: []const u8, w: *Writer) Error!bool {
    if (std.mem.startsWith(u8, name, "@")) return explainBuiltin(world, zig, name, w);

    const answer: Answer = .{ .arena = arena, .world = world, .zig = zig, .name = name, .w = w };
    var names = std.mem.splitScalar(u8, name, '.');
    const module = names.next().?;
    var at = try moduleOf(world, name, module, w) orelse return false;
    var written: std.ArrayList(u8) = .empty;
    try written.appendSlice(arena, module);
    // What a check says of the path: of the names on the way that are
    // deprecated, the last that has a replacement, since that replacement
    // is a whole path, or failing one, the last.
    var chosen: ?struct { member: DeclId, path: []const u8 } = null;
    var replaced = false;
    while (names.next()) |part| {
        const index = world.index;
        const member = try answer.pubMember(at, written.items, part) orelse return false;
        try written.print(arena, ".{s}", .{part});
        if (try answer.gone(written.items, member)) return false;
        if (try world.deprecation(member)) |deprecation| {
            if (deprecation.replacement != null or !replaced) chosen = .{ .member = member, .path = try arena.dupe(u8, written.items) };
            replaced = replaced or deprecation.replacement != null;
        }
        if (names.peek() == null) break;
        // A namespace, or a value by its type.
        at = try index.leadsTo(member) orelse try index.typeOf(member) orelse {
            if (chosen != null) break;
            try w.print("{s}: `{s}` is not deprecated in {f}, and what it holds is not something zigdep can look inside\n", .{ name, written.items, zig });
            return false;
        };
    }
    if (chosen) |c| {
        try answer.deprecated(c.path, c.member);
        return false;
    }
    try w.print("{s}: not deprecated in {f}\n", .{ name, zig });
    return true;
}

/// The module `module`, the first name of `name`. Writes why not and
/// returns null when it is none read here.
fn moduleOf(world: *World, name: []const u8, module: []const u8, w: *Writer) Error!?ContainerId {
    if (try world.root(module)) |root| return root;
    // There to read only where a zig was asked where std is, or named,
    // and could write it.
    if (std.mem.eql(u8, module, "builtin")) {
        try w.print("{s}: the `builtin` module is written by a zig, and there was none to ask: name one with --zig-exe\n", .{name});
    } else try w.print("{s}: `{s}` is not a module zigdep reads: a name starts at `std` or `builtin`\n", .{ name, module });
    return null;
}

/// The context of one answer of `explain`: the name asked about, the Zig
/// that answers, and where the answer is written.
const Answer = struct {
    arena: Allocator,
    world: *World,
    zig: Zig,
    name: []const u8,
    w: *Writer,

    /// The pub member `part` of `in`, which `path` names. Writes why not
    /// and returns null when there is none.
    fn pubMember(a: Answer, in: ContainerId, path: []const u8, part: []const u8) Error!?DeclId {
        const member = a.world.index.member(in, part) orelse {
            try a.w.print("{s}: {f} has no `{s}` in `{s}`\n", .{ a.name, a.zig, part, path });
            return null;
        };
        if (!a.world.index.decl(member).is_pub) {
            try a.w.print("{s}: `{s}` in `{s}` is not pub in {f}\n", .{ a.name, part, path, a.zig });
            return null;
        }
        return member;
    }

    /// Writes that `member`, written out as `path`, on the way to or at
    /// the end of the name, is gone, if std keeps it only to say so.
    /// Returns whether it is.
    fn gone(a: Answer, path: []const u8, member: DeclId) Error!bool {
        const marker = try catalog.markerOf(a.arena, a.world.index, member) orelse return false;
        if (marker.class != .tombstone) return false;
        try a.lead(path);
        try a.w.print("gone in {f}: {s}\n", .{ a.zig, a.world.index.tombstone(member).? });
        return true;
    }

    /// What std says of `member`, a deprecated name written out as
    /// `path`, on the way to or at the end of the name.
    fn deprecated(a: Answer, path: []const u8, member: DeclId) Error!void {
        const index = a.world.index;
        const deprecation = (try a.world.deprecation(member)).?;
        try a.lead(path);
        try a.w.print("deprecated in {f}\n", .{a.zig});
        if (deprecation.replacement) |replacement| try a.w.print("  use: {s}\n", .{replacement.text});
        if (a.world.hint(path)) |hint| try a.w.print("  hint: {s}\n", .{hint});
        if (deprecation.marker.removal) |removal| try a.w.print("  removal: to be removed {t} {s}\n", .{ removal.when, removal.version });
        if (index.isGiven(member)) {
            try a.w.writeAll("  declared: in the `builtin` module the compiler writes\n");
        } else try a.w.print("  declared: {s}{c}{s}:{d}\n", .{ a.zig.std_dir, std.Io.Dir.path.sep, index.fileOf(member).path, index.line(member) });
        try a.w.writeAll("  doc:\n");
        var lines = std.mem.splitScalar(u8, try index.doc(a.arena, member), '\n');
        while (lines.next()) |line| {
            if (line.len > 0) try a.w.print("    {s}", .{line});
            try a.w.writeByte('\n');
        }
    }

    /// The start of a line about `path`: the name asked about, and `path`
    /// where it is on the way to it.
    fn lead(a: Answer, path: []const u8) Writer.Error!void {
        try a.w.print("{s}: ", .{a.name});
        if (!std.mem.eql(u8, a.name, path)) try a.w.print("`{s}` is ", .{path});
    }
};

fn explainBuiltin(world: *World, zig: Zig, name: []const u8, w: *Writer) Error!bool {
    const known = try world.builtins();
    for (builtins.table, known.held) |row, held| {
        if (!std.mem.eql(u8, row.name, name)) continue;
        const fmt_rewrites = (held orelse break).fmt;
        try w.print("{s}: deprecated in {f}\n  use: {s}\n", .{ name, zig, row.use });
        if (fmt_rewrites) try w.print("  zig fmt: rewrites it to {s}\n", .{row.fmt.?});
        return false;
    }
    if (!try builtins.listed(world.index, name)) {
        try w.print("{s}: {f} has no such builtin function\n", .{ name, zig });
        return false;
    }
    try w.print("{s}: not deprecated in {f}\n", .{ name, zig });
    return true;
}

const fixture = [_]index_zig.Source.MemoryFile{
    .{ .path = "std.zig", .text =
    \\pub const mem = @import("mem.zig");
    \\/// Deprecated; use `lang`.
    \\///
    \\/// To be removed after Zig 0.17.0.
    \\pub const builtin = lang;
    \\pub const lang = struct {
    \\    pub const Mode = enum { debug, safe };
    \\    pub const current: Mode = .debug;
    \\};
    \\pub const meta = struct {
    \\    pub const fields = @compileError("deprecated in favor of @typeInfo");
    \\    const hidden = 1;
    \\};
    \\
    },
    .{ .path = "mem.zig", .text =
    \\/// Deprecated in favor of `find`.
    \\pub const indexOf = find;
    \\pub fn find() void {}
    \\/// Deprecated: the order is now the caller's | to keep.
    \\pub fn sortOld() void {}
    \\/// Deprecated
    \\pub fn bare() void {}
    \\pub const limit: u8 = 1;
    \\
    },
    .{ .path = "zig/BuiltinFn.zig", .text =
    \\pub const list = .{ "@intFromEnum", "@backingInt", "@fromBackingInt", "@intCast" };
    \\
    },
    .{ .path = "zig/Ast/Render.zig", .text =
    \\const rewritten = "@intFromEnum";
    \\
    },
};

const zig_named: Zig = .{ .version = "0.17.1", .std_dir = "/lib/std" };

fn expectList(prefix: ?[]const u8, format: ListFormat, count: usize, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var index: Index = .init(gpa, .{ .memory = &fixture });
    defer index.deinit();
    var world = (try World.init(arena_state.allocator(), &index, null)).?;
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    try std.testing.expectEqual(count, try list(arena_state.allocator(), &world, prefix, format, &out.writer));
    try std.testing.expectEqualStrings(expected, out.written());
}

test "list: every deprecated name with what to write, by path, then the builtin functions" {
    try expectList(null, .text, 5,
        \\std.builtin -> std.lang  (to be removed after 0.17.0)
        \\std.mem.bare
        \\std.mem.indexOf -> std.mem.find
        \\std.mem.sortOld: the order is now the caller's | to keep
        \\@intFromEnum -> @backingInt or @bitCast
        \\
    );
    try expectList("std.mem", .text, 3,
        \\std.mem.bare
        \\std.mem.indexOf -> std.mem.find
        \\std.mem.sortOld: the order is now the caller's | to keep
        \\
    );
    try expectList("@intFromEnum", .text, 1, "@intFromEnum -> @backingInt or @bitCast\n");
    try expectList("std.me", .text, 0, "");
}

test "list: as a Markdown table, and as JSON" {
    try expectList(null, .md, 5,
        \\| Deprecated | Use | To be removed |
        \\|---|---|---|
        \\| `std.builtin` | `std.lang` | after 0.17.0 |
        \\| `std.mem.bare` |  |  |
        \\| `std.mem.indexOf` | `std.mem.find` |  |
        \\| `std.mem.sortOld` | the order is now the caller's \| to keep |  |
        \\| `@intFromEnum` | @backingInt or @bitCast |  |
        \\
    );
    try expectList("std.builtin", .json, 1,
        \\[
        \\{"item":"std.builtin","replacement":"std.lang","reason":null,"removal":{"when":"after","version":"0.17.0"},"declared":"std.zig:5"}
        \\]
        \\
    );
    try expectList("std.nothing", .json, 0, "[]\n");
}

fn expectExplained(name: []const u8, fine: bool, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var index: Index = .init(gpa, .{ .memory = &fixture });
    defer index.deinit();
    var world = (try World.init(arena_state.allocator(), &index, null)).?;
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    try std.testing.expectEqual(fine, try explain(arena_state.allocator(), &world, zig_named, name, &out.writer));
    try std.testing.expectEqualStrings(expected, out.written());
}

test "explain: a deprecated name, with what std says of it" {
    try expectExplained("std.mem.indexOf", false,
        \\std.mem.indexOf: deprecated in Zig 0.17.1
        \\  use: std.mem.find
        \\  declared: /lib/std/mem.zig:2
        \\  doc:
        \\    Deprecated in favor of `find`.
        \\
    );
    // Reached through a deprecated name: that name is what there is to say.
    try expectExplained("std.builtin.Mode", false,
        \\std.builtin.Mode: `std.builtin` is deprecated in Zig 0.17.1
        \\  use: std.lang
        \\  removal: to be removed after 0.17.0
        \\  declared: /lib/std/std.zig:5
        \\  doc:
        \\    Deprecated; use `lang`.
        \\
        \\    To be removed after Zig 0.17.0.
        \\
    );
    try expectExplained("@intFromEnum", false,
        \\@intFromEnum: deprecated in Zig 0.17.1
        \\  use: @backingInt or @bitCast
        \\  zig fmt: rewrites it to @backingInt
        \\
    );
}

test "explain: a name that is fine, one that is gone, and one that was never there" {
    try expectExplained("std.mem.find", true, "std.mem.find: not deprecated in Zig 0.17.1\n");
    try expectExplained("std", true, "std: not deprecated in Zig 0.17.1\n");
    try expectExplained("@intCast", true, "@intCast: not deprecated in Zig 0.17.1\n");
    // A value is looked inside by its type.
    try expectExplained("std.lang.current.debug", true, "std.lang.current.debug: not deprecated in Zig 0.17.1\n");
    try expectExplained("std.meta.fields", false, "std.meta.fields: gone in Zig 0.17.1: deprecated in favor of @typeInfo\n");
    try expectExplained("std.mem.indexOfNothing", false, "std.mem.indexOfNothing: Zig 0.17.1 has no `indexOfNothing` in `std.mem`\n");
    try expectExplained("std.meta.hidden", false, "std.meta.hidden: `hidden` in `std.meta` is not pub in Zig 0.17.1\n");
    try expectExplained("std.mem.limit.max", false, "std.mem.limit.max: `std.mem.limit` is not deprecated in Zig 0.17.1, and what it holds is not something zigdep can look inside\n");
    try expectExplained("@nothing", false, "@nothing: Zig 0.17.1 has no such builtin function\n");
    try expectExplained("mem.indexOf", false, "mem.indexOf: `mem` is not a module zigdep reads: a name starts at `std` or `builtin`\n");
}

test "Zig: named by its version, or by where its std is" {
    try std.testing.expectFmt("Zig 0.17.1", "{f}", .{zig_named});
    try std.testing.expectFmt("the Zig whose std is /lib/std", "{f}", .{Zig{ .version = null, .std_dir = "/lib/std" }});
}

test "under: the name itself and what is under it" {
    try std.testing.expect(under("std.mem", "std.mem"));
    try std.testing.expect(under("std.mem", "std.mem.find"));
    try std.testing.expect(!under("std.mem", "std.memory"));
    try std.testing.expect(!under("std.mem.find", "std.mem"));
}

test "list over the real std: as many as the golden list counts, and the builtin functions" {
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
    var world = (try World.init(arena, &index, .{ .gpa = gpa, .io = io, .zig_exe = test_options.zig_exe })).?;
    world.zig_version = @import("check.zig").parseVersion(found.version.?);
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    const count = try list(arena, &world, null, .text, &out.writer);
    try std.testing.expectEqual(count, std.mem.countScalar(u8, out.written(), '\n'));

    // `# 242 deprecated, 8 tombstone, ...` in the golden list's heading.
    const golden_path = try arena.print("test/golden/markers-{s}.txt", .{found.version.?});
    const golden = try Io.Dir.cwd().readFileAlloc(io, golden_path, arena, .limited(1 << 24));
    const counted = std.mem.find(u8, golden, " deprecated, ").?;
    const start = std.mem.findScalarLast(u8, golden[0..counted], ' ').? + 1;
    const deprecated = try std.fmt.parseInt(usize, golden[start..counted], 10);
    var held: usize = 0;
    for ((try world.builtins()).held) |row| held += @intFromBool(row != null);
    try std.testing.expectEqual(deprecated + held, count);
    try std.testing.expect(std.mem.find(u8, out.written(), "\nstd.mem.indexOf -> std.mem.find\n") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\nbuiltin.os -> builtin.target.os  (to be removed in 0.18.0)\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "@enumFromInt -> @fromBackingInt or @bitCast\n"));
}
