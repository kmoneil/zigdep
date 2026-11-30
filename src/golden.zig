//! The golden list: how zigdep reads every deprecation marker in the std
//! of the Zig that builds it, one line a declaration, held in
//! `test/golden/markers-<version>.txt` and compared by the tests.
//!
//! It is the record of the classifier's judgment. A new Zig, or a change
//! to the classifier, changes it in a diff a person reads:
//! `zig build test -Dupdate` rewrites it, and the diff is what to review.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const builtins = @import("builtins.zig");
const catalog = @import("catalog.zig");
const index_zig = @import("index.zig");
const Index = index_zig.Index;
const markers = @import("markers.zig");
const slash = @import("slash.zig");
const world_zig = @import("world.zig");
const zig_env = @import("zig_env.zig");

/// A doc comment in the source that has the word.
const Mention = struct {
    file: []const u8,
    /// The line after the comment: the declaration's.
    line: usize,
    /// The comment's first line, for a reader.
    text: []const u8,
};

/// Every doc comment with the word in the `.zig` files under `dir`, in
/// path order. Allocated with `arena`.
fn mentions(arena: Allocator, io: Io, dir: Io.Dir) ![]Mention {
    var found: std.ArrayList(Mention) = .empty;
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        const path = try slash.dupe(arena, entry.path);
        const source = try dir.readFileAlloc(io, path, arena, .limited(std.math.maxInt(u32)));
        var lines = std.mem.splitScalar(u8, source, '\n');
        var number: usize = 0;
        var first: ?[]const u8 = null;
        var has_word = false;
        while (lines.next()) |raw| {
            number += 1;
            const line = std.mem.trim(u8, raw, " \t\r");
            if (std.mem.startsWith(u8, line, "///") and !std.mem.startsWith(u8, line, "////")) {
                if (first == null) first = std.mem.trim(u8, line[3..], " ");
                has_word = has_word or std.ascii.findIgnoreCase(line, "deprecated") != null;
                continue;
            }
            if (has_word) try found.append(arena, .{ .file = path, .line = number, .text = first.? });
            first = null;
            has_word = false;
        }
    }
    std.mem.sort(Mention, found.items, {}, struct {
        fn before(_: void, a: Mention, b: Mention) bool {
            return switch (std.mem.order(u8, a.file, b.file)) {
                .lt => true,
                .gt => false,
                .eq => a.line < b.line,
            };
        }
    }.before);
    return found.items;
}

/// The whole list for the std in `dir`, of Zig `version`, whose `builtin`
/// module `zig_exe` writes.
pub fn render(gpa: Allocator, arena: Allocator, io: Io, dir: Io.Dir, version: []const u8, zig_exe: []const u8, w: *Io.Writer) !void {
    var index: Index = .init(gpa, .{ .dir = .{ .io = io, .dir = dir } });
    defer index.deinit();
    var world = (try world_zig.World.init(arena, &index, .{ .gpa = gpa, .io = io, .zig_exe = zig_exe })) orelse return error.NoStd;
    // The list holds both modules, so `builtin` is asked for outright.
    if (try world.root("builtin") == null) return error.NoBuiltinModule;
    const entries = try catalog.entries(arena, &index, try world.paths());

    var counts: std.EnumArray(markers.Class, usize) = .initFill(0);
    var declared: std.StringHashMapUnmanaged(void) = .empty;
    for (entries) |entry| {
        // A replacement written as a path names something: if the index
        // knows none of it, the index or the doc comment is wrong.
        if (entry.replacement) |r| if (r.resolved == .none and catalog.isPath(std.mem.trimStart(u8, r.text, "."))) {
            std.debug.print("{s}: its replacement `{s}` is a path, and none of it resolves\n", .{ entry.path, r.text });
            return error.ReplacementUnresolved;
        };
        counts.getPtr(entry.marker.class).* += 1;
        try declared.put(arena, try arena.print("{s}:{d}", .{ entry.file, entry.line }), {});
    }

    try w.print("# How zigdep reads the deprecation markers in the std of Zig {s}, and in the\n", .{version});
    try w.writeAll("# `builtin` module it writes.\n");
    try w.writeAll("# Written by `zig build test -Dupdate`; read its diff before committing it.\n");
    try w.writeAll("# Tab-separated: path, class, replacement, how much of it is a path the index\n");
    try w.writeAll("# knows, removal, alias or not, where it is declared.\n");
    try w.print("# {d} deprecated, {d} tombstone, {d} usage, {d} foreign.\n", .{
        counts.get(.deprecated), counts.get(.tombstone), counts.get(.usage), counts.get(.foreign),
    });
    for (entries) |entry| try catalog.writeEntry(w, entry);

    // What no doc comment says: the builtin functions.
    const known = try builtins.Known.read(&index, @import("check.zig").parseVersion(version));
    try w.writeAll("# The builtin functions this Zig deprecates, of those in src/builtins.zig:\n");
    try w.writeAll("# name, what to use, what zig fmt rewrites it to.\n");
    for (builtins.table, known.held) |row, held| {
        const fmt_rewrites = (held orelse continue).fmt;
        try w.print("{s}\tdeprecated\t{s}\t{s}\n", .{ row.name, row.use, if (fmt_rewrites) row.fmt.? else "-" });
    }

    const all = try mentions(arena, io, dir);
    var unreached: usize = 0;
    for (all) |mention| {
        if (!declared.contains(try arena.print("{s}:{d}", .{ mention.file, mention.line }))) unreached += 1;
    }
    try w.print("# {d} doc comments in std's source have the word. No pub path the index can\n", .{all.len});
    try w.print("# follow reaches these {d}: behind an `if` or a `switch`, in a function's\n", .{unreached});
    try w.writeAll("# body, or not pub. A use of one is not reported.\n");
    for (all) |mention| {
        if (declared.contains(try arena.print("{s}:{d}", .{ mention.file, mention.line }))) continue;
        try w.print("# {s}:{d}\t{s}\n", .{ mention.file, mention.line, mention.text });
    }
}

test "the golden list for the std of the Zig that builds this" {
    const test_options = @import("test_options");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const found = try zig_env.find(gpa, arena, io, .{ .zig_exe = test_options.zig_exe });
    var dir = try Io.Dir.cwd().openDir(io, found.std_dir, .{ .iterate = true });
    defer dir.close(io);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try render(gpa, arena, io, dir, found.version.?, test_options.zig_exe, &out.writer);

    const path = try arena.print("test/golden/markers-{s}.txt", .{found.version.?});
    const held: []const u8 = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 24)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => |e| return e,
    };
    if (std.mem.eql(u8, held, out.written())) return;
    if (test_options.update) {
        try Io.Dir.cwd().createDirPath(io, "test/golden");
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.written() });
        std.debug.print("rewrote {s}: read its diff\n", .{path});
        return;
    }
    // The first line that differs says where to look.
    var want = std.mem.splitScalar(u8, held, '\n');
    var got = std.mem.splitScalar(u8, out.written(), '\n');
    var number: usize = 1;
    while (true) : (number += 1) {
        const w = want.next();
        const g = got.next();
        if (w == null and g == null) break;
        if (w != null and g != null and std.mem.eql(u8, w.?, g.?)) continue;
        std.debug.print("{s}:{d}: the list differs here\n  held: {s}\n  read: {s}\nzig build test -Dupdate rewrites it; read the diff\n", .{ path, number, w orelse "(end)", g orelse "(end)" });
        break;
    }
    return error.GoldenListDiffers;
}

test "every deprecated declaration in the list is reported when its path is written" {
    const test_options = @import("test_options");
    const check = @import("check.zig");
    const World = world_zig.World;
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
    try std.testing.expect(try world.root("builtin") != null);

    var deprecated: usize = 0;
    var missed: usize = 0;
    for (try catalog.entries(arena, &index, try world.paths())) |entry| {
        if (entry.marker.class != .deprecated) continue;
        deprecated += 1;
        // The module is the path's first name: `std`, or `builtin`.
        const module = entry.path[0..std.mem.findScalar(u8, entry.path, '.').?];
        const source = try arena.printSentinel("const {s} = @import(\"{s}\");\ncomptime {{\n    _ = {s};\n}}\n", .{ module, module, entry.path }, 0);
        var tree = try std.zig.Ast.parse(gpa, source, .{});
        defer tree.deinit(gpa);
        try std.testing.expectEqual(0, tree.errors.len);
        const findings = try check.findings(arena, &tree, &world);
        // The message starts with the path, and then says what to use.
        if (findings.len == 1 and std.mem.startsWith(u8, findings[0].message, entry.path) and
            (findings[0].message.len == entry.path.len or std.mem.findScalar(u8, ",:", findings[0].message[entry.path.len]) != null)) continue;
        missed += 1;
        std.debug.print("{s}: written out, it gives {d} finding(s){s}{s}\n", .{ entry.path, findings.len, if (findings.len > 0) ", the first: " else "", if (findings.len > 0) findings[0].message else "" });
    }
    try std.testing.expect(deprecated > 200);
    try std.testing.expectEqual(0, missed);
}
