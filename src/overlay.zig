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
//! for a declaration std now names a rename for, a marker with no word of
//! std's own and no entry, and a way of using std marks with no entry.
//! An older Zig's entries are held to its std where `_std/` has it.

const std = @import("std");
const Allocator = std.mem.Allocator;

const catalog = @import("catalog.zig");
const index_zig = @import("index.zig");
const Index = index_zig.Index;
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

/// The usage entries for the std `world` reads when its version is not
/// known, as when it is named by its directory: those of the newest Zig
/// all of whose entries hold in it, the std taken for that Zig's. Then it
/// is told what that Zig would be, and not what a newer or an older one
/// marks and it does not. None when no Zig's entries hold: a std from
/// before std marked any.
pub fn usageGuessed(world: *World, overlay: Overlay) Index.Error![]const Usage {
    const arena = world.arena;
    var versions: std.ArrayList(std.SemanticVersion) = .empty;
    for (overlay.usage) |entry| {
        const version = std.SemanticVersion.parse(entry.zig) catch continue;
        for (versions.items) |seen| {
            if (applies(entry.zig, seen)) break;
        } else try versions.append(arena, version);
    }
    std.mem.sort(std.SemanticVersion, versions.items, {}, newerFirst);
    for (versions.items) |version| {
        const entries = try usageFor(arena, overlay, version);
        for (entries) |entry| {
            const id = try resolve(world, entry.path) orelse break;
            if (!try marksUsage(world, id)) break;
        } else return entries;
    }
    return &.{};
}

fn newerFirst(_: void, a: std.SemanticVersion, b: std.SemanticVersion) bool {
    return a.order(b) == .gt;
}

/// Whether the std `world` reads marks a way of using `id` deprecated, on
/// it or on what it is another name for: `std.ArrayHashMapUnmanaged` is
/// `std.array_hash_map.ArrayHashMapUnmanaged`, which 0.15 marks.
pub fn marksUsage(world: *World, id: DeclId) Index.Error!bool {
    var at: ?DeclId = id;
    // An alias of an alias, and so on: a few at most, and no cycle.
    var left: usize = 8;
    while (at) |decl| : (left -= 1) {
        if (left == 0) return false;
        if (try catalog.markerOf(world.arena, world.index, decl)) |marker| {
            if (marker.class == .usage) return true;
        }
        at = try world.index.aliasOf(decl);
    }
    return false;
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
        if (!try marksUsage(world, id))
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
        t.arena_state = .init(std.testing.allocator);
        errdefer t.arena_state.deinit();
        const found = try zig_env.find(std.testing.allocator, t.arena_state.allocator(), std.testing.io, .{ .zig_exe = test_options.zig_exe });
        try t.open(found.std_dir);
        t.world.zig_version = @import("check.zig").parseVersion(found.version.?);
    }

    /// Over the std in `std_dir`, of no version said.
    fn initDir(t: *TestStd, std_dir: []const u8) !void {
        t.arena_state = .init(std.testing.allocator);
        errdefer t.arena_state.deinit();
        try t.open(std_dir);
    }

    fn open(t: *TestStd, std_dir: []const u8) !void {
        const io = std.testing.io;
        t.dir = try std.Io.Dir.cwd().openDir(io, std_dir, .{});
        t.index = .init(std.testing.allocator, .{ .dir = .{ .io = io, .dir = t.dir } });
        t.world = (try World.init(t.arena_state.allocator(), &t.index, null)).?;
    }

    fn deinit(t: *TestStd) void {
        t.index.deinit();
        t.dir.close(std.testing.io);
        t.arena_state.deinit();
    }
};

test "overlay.zon: every entry for this Zig holds to its std, which with no version said is taken for this Zig's" {
    var t: TestStd = undefined;
    try t.init();
    defer t.deinit();
    const found = try problems(&t.world, data);
    for (found) |problem| std.debug.print("overlay.zon: {s}\n", .{problem});
    try std.testing.expectEqual(0, found.len);
    // As with --zig-lib-dir: not what another Zig marks and this one does
    // not, and a Zig with none of its own is not told an older one's.
    try expectSameUsage(try usageFor(t.world.arena, data, t.world.zig_version), try usageGuessed(&t.world, data));
}

test "overlay.zon: each Zig's usage entries hold in its own std, where _std/ has it" {
    var held: usize = 0;
    for (data.usage, 0..) |entry, i| {
        // Each Zig once.
        const first = for (data.usage[0..i]) |before| {
            if (std.mem.eql(u8, before.zig, entry.zig)) break false;
        } else true;
        if (!first) continue;
        // What tools/fetch-std put there; not in every checkout.
        var path_buffer: [64]u8 = undefined;
        const std_dir = try std.mem.print(&path_buffer, "_std/{s}/std", .{entry.zig});
        var t: TestStd = undefined;
        t.initDir(std_dir) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        };
        defer t.deinit();
        const version = std.SemanticVersion.parse(entry.zig) catch unreachable;
        t.world.zig_version = version;
        const found = try problems(&t.world, .{ .usage = data.usage, .hints = &.{} });
        for (found) |problem| std.debug.print("overlay.zon, _std/{s}: {s}\n", .{ entry.zig, problem });
        try std.testing.expectEqual(0, found.len);
        // A std of no version is taken for its own Zig, and no other.
        t.world.zig_version = null;
        try expectSameUsage(try usageFor(t.world.arena, data, version), try usageGuessed(&t.world, data));
        held += 1;
    }
    if (held == 0) return error.SkipZigTest;
}

/// That `found` says what `expected` does, whichever Zig each is filed
/// under: a Zig whose entries are another's would be told the same.
fn expectSameUsage(expected: []const Usage, found: []const Usage) !void {
    try std.testing.expectEqual(expected.len, found.len);
    for (expected, found) |e, f| {
        try std.testing.expectEqualStrings(e.path, f.path);
        try std.testing.expectEqualStrings(e.use, f.use);
    }
}

test "usageGuessed: a std of no version is taken for the newest Zig all of whose entries hold in it" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const overlay: Overlay = .{
        .usage = &.{
            .{ .zig = "0.1.0", .path = "std.Map", .use = ".empty", .source = "test" },
            // 0.3 marks Set as well, which this std does not: it is no 0.3.
            .{ .zig = "0.3.0", .path = "std.Map", .use = ".empty", .source = "test" },
            .{ .zig = "0.3.0", .path = "std.Set", .use = ".empty", .source = "test" },
            // By a name that is another for what is marked.
            .{ .zig = "0.2.0", .path = "std.Alias", .use = ".empty", .source = "test" },
        },
        .hints = &.{},
    };
    const marked = "/// Default initialization of this struct is deprecated; use `.empty` instead.\n";
    const rest =
        \\pub fn Map() type {
        \\    return struct {
        \\        pub const empty: @This() = .{};
        \\    };
        \\}
        \\pub const Alias = Map;
        \\pub fn Set() type {
        \\    return struct {
        \\        pub const empty: @This() = .{};
        \\    };
        \\}
        \\
    ;
    var index: Index = .init(gpa, .{ .memory = &.{.{ .path = "std.zig", .text = marked ++ rest }} });
    defer index.deinit();
    var world = (try World.init(arena_state.allocator(), &index, null)).?;
    const found = try usageGuessed(&world, overlay);
    try std.testing.expectEqual(1, found.len);
    try std.testing.expectEqualStrings("0.2.0", found[0].zig);

    // One that marks none: from before any of them.
    var unmarked: Index = .init(gpa, .{ .memory = &.{.{ .path = "std.zig", .text = rest }} });
    defer unmarked.deinit();
    var before = (try World.init(arena_state.allocator(), &unmarked, null)).?;
    try std.testing.expectEqual(0, (try usageGuessed(&before, overlay)).len);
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

test "every way of using a declaration this std marks deprecated has an entry for this Zig" {
    // Or it goes unreported, as default initialization went before 0.17
    // while the entries were 0.17's alone (t79).
    var t: TestStd = undefined;
    try t.init();
    defer t.deinit();
    const arena = t.world.arena;
    const usage = try usageFor(arena, data, t.world.zig_version);
    var missing: usize = 0;
    for (try catalog.entries(arena, t.world.index, try t.world.paths())) |entry| {
        if (entry.marker.class != .usage) continue;
        const said = for (usage) |known| {
            if (std.mem.eql(u8, known.path, entry.path)) break true;
        } else false;
        if (said) continue;
        std.debug.print("overlay.zon: std marks a way of using {s} deprecated, and no usage entry for this Zig names it\n", .{entry.path});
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
