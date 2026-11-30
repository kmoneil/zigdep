//! The overlay: what std's doc comments do not give, written by hand in
//! `overlay.zon` and checked against the std of the Zig each entry names.
//!
//! - A way of using a declaration that is itself fine: "Default
//!   initialization of this struct is deprecated; use `.empty`." The
//!   marker is std's (the `usage` class); the entry says the shape to
//!   report, `T{}` or `.{}` where the type is known, and what to write.
//! - A hint where std names no replacement and gives no reason, or a note
//!   that none is named anywhere; or where what it names is too little to
//!   write from: words, or another declaration that is no rename.
//!
//! So that it cannot rot, the tests fail on an entry whose path does not
//! resolve in that Zig's std, a usage entry std no longer marks so, a hint
//! for a declaration std now names a rename for, and a marker with no word
//! of std's own and no entry.

const std = @import("std");
const Allocator = std.mem.Allocator;

const catalog = @import("catalog.zig");
const index_zig = @import("index.zig");
const DeclId = index_zig.DeclId;
const World = @import("world.zig").World;

/// A way of using a type std deprecates, as the overlay says.
pub const Usage = struct {
    zig: []const u8,
    path: []const u8,
    /// What to write in place of default initialization.
    use: []const u8,
    source: []const u8,
};

/// A hint for a deprecation std names no replacement for, or one that is
/// too little to write from.
pub const Hint = struct {
    zig: []const u8,
    path: []const u8,
    /// The sentence a finding ends with.
    hint: ?[]const u8 = null,
    /// Why there is none: nothing is named anywhere.
    note: ?[]const u8 = null,
    source: []const u8,
};

/// What `overlay.zon` holds.
pub const Overlay = struct { usage: []const Usage, hints: []const Hint };

/// The overlay zigdep is built with.
pub const data: Overlay = @import("overlay.zon");

/// Whether an entry for Zig `zig` is for the std of `version`: one of the
/// same minor, or any when the version is not known.
fn applies(zig: []const u8, version: ?std.SemanticVersion) bool {
    const v = version orelse return true;
    const named = std.SemanticVersion.parse(zig) catch return false;
    return named.major == v.major and named.minor == v.minor;
}

/// The hint for the deprecated `path`, in the std of `version`.
pub fn hintFor(overlay: Overlay, path: []const u8, version: ?std.SemanticVersion) ?[]const u8 {
    for (overlay.hints) |entry| {
        if (std.mem.eql(u8, entry.path, path) and applies(entry.zig, version)) return entry.hint;
    }
    return null;
}

/// The usage entries for the std of `version`.
pub fn usageFor(arena: Allocator, overlay: Overlay, version: ?std.SemanticVersion) Allocator.Error![]const Usage {
    var out: std.ArrayList(Usage) = .empty;
    for (overlay.usage) |entry| {
        if (applies(entry.zig, version)) try out.append(arena, entry);
    }
    return out.items;
}

/// The declaration the std path `path` names in `world`, if it resolves.
pub fn resolve(world: *World, path: []const u8) !?DeclId {
    const root = try world.root("std") orelse return null;
    const rest = std.mem.cutPrefix(u8, path, "std.") orelse return null;
    var names: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, rest, '.');
    while (it.next()) |name| try names.append(world.arena, name);
    const out = try world.arena.alloc(DeclId, names.items.len);
    if (try world.index.resolve(root, names.items, true, out) != names.items.len) return null;
    return out[out.len - 1];
}

/// What is wrong with `overlay` against the std `world` reads, as
/// sentences: an entry for that Zig whose path does not resolve, a usage
/// entry std no longer marks so, a hint for what std now names a rename
/// for. Allocated with the world's arena.
fn problems(world: *World, overlay: Overlay) ![]const []const u8 {
    const arena = world.arena;
    var out: std.ArrayList([]const u8) = .empty;
    for (overlay.usage) |entry| {
        if (!applies(entry.zig, world.zig_version)) continue;
        const id = try resolve(world, entry.path) orelse {
            try out.append(arena, try arena.print("{s}: not in this std", .{entry.path}));
            continue;
        };
        const marker = try catalog.markerOf(arena, world.index, id);
        if (marker == null or marker.?.class != .usage)
            try out.append(arena, try arena.print("{s}: std no longer marks a way of using it deprecated", .{entry.path}));
    }
    for (overlay.hints) |entry| {
        if (!applies(entry.zig, world.zig_version)) continue;
        const id = try resolve(world, entry.path) orelse {
            try out.append(arena, try arena.print("{s}: not in this std", .{entry.path}));
            continue;
        };
        const deprecation = try world.deprecation(id) orelse {
            try out.append(arena, try arena.print("{s}: std does not mark it deprecated", .{entry.path}));
            continue;
        };
        // A rename, which --fix writes, is all a hint would say. Words
        // (`@typeInfo`) may want one, and so may another declaration that
        // is made or used another way (DebugAllocator, use SafeAllocator).
        if (deprecation.replacement) |instead| if (instead.resolved != .none and instead.renames)
            try out.append(arena, try arena.print("{s}: std names {s} now, a rename, so the entry is not needed", .{ entry.path, instead.text }));
    }
    return out.items;
}

/// A world over the std of the zig that built the tests.
const TestStd = struct {
    arena_state: std.heap.ArenaAllocator,
    dir: std.Io.Dir,
    index: index_zig.Index,
    world: World,

    fn init(t: *TestStd) !void {
        const test_options = @import("test_options");
        const zig_env = @import("zig_env.zig");
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        t.arena_state = .init(gpa);
        const arena = t.arena_state.allocator();
        const found = try zig_env.find(gpa, arena, io, .{ .zig_exe = test_options.zig_exe });
        t.dir = try std.Io.Dir.cwd().openDir(io, found.std_dir, .{});
        t.index = .init(gpa, .{ .dir = .{ .io = io, .dir = t.dir } });
        t.world = (try World.init(arena, &t.index, null)).?;
        t.world.zig_version = @import("check.zig").parseVersion(found.version.?);
    }

    fn deinit(t: *TestStd) void {
        t.index.deinit();
        t.dir.close(std.testing.io);
        t.arena_state.deinit();
    }
};

test "overlay.zon: every entry for this Zig holds to its std" {
    var t: TestStd = undefined;
    try t.init();
    defer t.deinit();
    const found = try problems(&t.world, data);
    for (found) |problem| std.debug.print("overlay.zon: {s}\n", .{problem});
    try std.testing.expectEqual(0, found.len);
}

test "problems: a stale entry of each kind is named" {
    var t: TestStd = undefined;
    try t.init();
    defer t.deinit();
    const version = "0.17.1";
    if (!applies(version, t.world.zig_version)) return error.SkipZigTest;
    const stale: Overlay = .{
        .usage = &.{
            .{ .zig = version, .path = "std.mem.Allocator", .use = ".init", .source = "test" },
            .{ .zig = version, .path = "std.no.such", .use = ".init", .source = "test" },
        },
        .hints = &.{
            // std names std.mem.find for it.
            .{ .zig = version, .path = "std.mem.indexOf", .hint = "use find", .source = "test" },
            .{ .zig = version, .path = "std.mem.eql", .hint = "nothing to hint", .source = "test" },
            // Another Zig's: not checked here.
            .{ .zig = "0.11.0", .path = "std.no.such", .hint = "x", .source = "test" },
        },
    };
    const found = try problems(&t.world, stale);
    try std.testing.expectEqual(4, found.len);
    try std.testing.expectEqualStrings("std.mem.Allocator: std no longer marks a way of using it deprecated", found[0]);
    try std.testing.expectEqualStrings("std.no.such: not in this std", found[1]);
    try std.testing.expectEqualStrings("std.mem.indexOf: std names std.mem.find now, a rename, so the entry is not needed", found[2]);
    try std.testing.expectEqualStrings("std.mem.eql: std does not mark it deprecated", found[3]);
}

test "every deprecation in this std with no word of its own has an entry" {
    var t: TestStd = undefined;
    try t.init();
    defer t.deinit();
    const arena = t.world.arena;
    const reach = try t.world.paths();
    var missing: usize = 0;
    for (try catalog.entries(arena, t.world.index, reach)) |entry| {
        if (entry.marker.class != .deprecated or entry.replacement != null or entry.marker.reason != null) continue;
        const said = for (data.hints) |hint| {
            if (std.mem.eql(u8, hint.path, entry.path) and applies(hint.zig, t.world.zig_version)) break true;
        } else false;
        // `pub const ReleaseSafe: @This() = .safe;` says it by what it is.
        if (said or literalDecl(&t.world, entry.path)) continue;
        std.debug.print("overlay.zon: {s} is deprecated with no replacement and no reason, and has no hint or note\n", .{entry.path});
        missing += 1;
    }
    try std.testing.expectEqual(0, missing);
}

/// Whether `path` is a declaration initialized to an enum literal of its
/// own type, which is what it says to use.
fn literalDecl(world: *World, path: []const u8) bool {
    const id = (resolve(world, path) catch return false) orelse return false;
    const index = world.index;
    const decl = index.decl(id);
    if (decl.kind != .constant) return false;
    const tree = &index.fileOf(id).tree;
    const var_decl = tree.fullVarDecl(decl.node) orelse return false;
    const init_node = var_decl.ast.init_node.unwrap() orelse return false;
    return tree.nodeTag(init_node) == .enum_literal;
}

test "a deprecation with no word of std's own ends with the overlay's hint" {
    const check = @import("check.zig");
    const report = @import("report.zig");
    var t: TestStd = undefined;
    try t.init();
    defer t.deinit();
    if (!applies("0.17.1", t.world.zig_version)) return error.SkipZigTest;
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var reports: report.Out = .init(&out.writer, .text);
    _ = try check.checkSource(std.testing.allocator, "a.zig", "const std = @import(\"std\");\npub const L = std.array_list.Managed(u8);\n", &t.world, .{}, &reports);
    try std.testing.expectEqualStrings(
        \\a.zig:2:30: deprecated: std.array_list.Managed
        \\    hint: use std.ArrayList, the allocator passed to each method
        \\
    , out.written());

    // std's reason, or words that are no path to write: the hint as well.
    out.clearRetainingCapacity();
    _ = try check.checkSource(std.testing.allocator, "b.zig", "const std = @import(\"std\");\nconst d = std.unicode.utf8Decode;\nconst f = std.meta.fieldNames;\n", &t.world, .{}, &reports);
    const written = out.written();
    try std.testing.expect(std.mem.find(u8, written, "b.zig:2:23: deprecated: std.unicode.utf8Decode: This function has an awkward API that is too easy to use incorrectly\n    hint: to read one sequence,") != null);
    try std.testing.expect(std.mem.find(u8, written, "b.zig:3:20: deprecated: std.meta.fieldNames, use @typeInfo\n    hint: @typeInfo(T).@\"struct\".field_names,") != null);

    // A path std names that is no rename: the hint says how they differ.
    out.clearRetainingCapacity();
    _ = try check.checkSource(std.testing.allocator, "c.zig", "const std = @import(\"std\");\npub const A = std.heap.DebugAllocator(.{});\n", &t.world, .{}, &reports);
    try std.testing.expect(std.mem.startsWith(u8, out.written(), "c.zig:2:24: deprecated: std.heap.DebugAllocator, use std.heap.SafeAllocator\n    hint: not a function of a config: made with .init(backing, options),"));
}
