//! What a run knows of the Zig the checked code is built with: the index
//! of its std, the `builtin` module its compiler writes, and for each
//! declaration asked about, whether it is marked deprecated and what to
//! write in its place.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const builtins_zig = @import("builtins.zig");
const catalog = @import("catalog.zig");
const history_zig = @import("history.zig");
const overlay = @import("overlay.zig");
const index_zig = @import("index.zig");
const Index = index_zig.Index;
const ContainerId = index_zig.ContainerId;
const DeclId = index_zig.DeclId;
const markers = @import("markers.zig");
const zig_env = @import("zig_env.zig");

/// What a run knows of the Zig the code is judged by. Not threadsafe.
pub const World = struct {
    /// What is learned is kept here, for the run.
    arena: Allocator,
    index: *Index,
    /// The modules a checked file can import by name, as far as they have
    /// been asked for.
    roots: std.ArrayList(catalog.Root) = .empty,
    /// How to get the `builtin` module, until a file imports it: asking
    /// costs a run of the compiler, and most files do not.
    builtin_from: ?BuiltinFrom = null,
    /// Every container's path, worked out the first time a replacement has
    /// to be written out: it reads all of std.
    reach: ?catalog.Reach = null,
    known: std.AutoHashMapUnmanaged(DeclId, ?Deprecation) = .empty,
    /// How many reports the run has written.
    reported: usize = 0,
    /// The Zig the std is of, when something said: `zig env` does, a
    /// directory does not.
    zig_version: ?std.SemanticVersion = null,
    /// Which builtin functions this Zig deprecates, read the first time a
    /// file uses one that some Zig does.
    deprecated_builtins: ?builtins_zig.Known = null,
    /// The history, and which of its releases this std is: read the first
    /// time a name is missing here. Null in it when there is none to read,
    /// or this Zig is older than the history.
    past: ?struct { found: ?Past } = null,
    /// The containers a way of using is deprecated for, as the overlay
    /// says: default initialization of them. Worked out when first asked.
    usage: ?std.AutoHashMapUnmanaged(ContainerId, overlay.Usage) = null,
    /// The path of the file being checked, as the project's files are read
    /// by: what it imports by path is read beside it. Null when the file is
    /// in no directory.
    checked_path: ?[]const u8 = null,

    /// With `--zig`: the release of the history the checked code is judged
    /// against, where it is not the one the std read is. What that std
    /// resolves under `std` is then said of as the history has it in that
    /// release: deprecated, a compile error left in its place, gone, or
    /// not there yet. Set by `judgeAgainst`.
    target: ?u8 = null,
    /// What the history has, in the target release, of each declaration
    /// asked about; null for one not std's, of which this std says.
    at_target: std.AutoHashMapUnmanaged(DeclId, ?AtTarget) = .empty,

    /// The history, and the release of it the std read is: one past its
    /// newest for a std newer than all it has.
    pub const Past = struct { table: history_zig.Table, release: u8 };

    /// What the history has of a declaration in the release judged against.
    pub const AtTarget = struct {
        path: []const u8,
        /// The span that has the target release; null when it is not there.
        span: ?history_zig.Span,
    };

    /// Judges what is checked against release `release` of `table`, rather
    /// than the one the std read is.
    pub fn judgeAgainst(world: *World, table: history_zig.Table, release: u8) void {
        world.target = release;
        world.past = .{ .found = .{ .table = table, .release = release } };
    }

    /// The version of the Zig the code is judged against: the target's,
    /// or the std's when there is none and it is known.
    pub fn judgedVersion(world: *const World) ?std.SemanticVersion {
        const target = world.target orelse return world.zig_version;
        return std.SemanticVersion.parse(world.past.?.found.?.table.releases[target]) catch null;
    }

    /// What the history has of `id` in the target release, when there is a
    /// target and `id` has a pub path under `std`.
    fn atTarget(world: *World, id: DeclId) Index.Error!?AtTarget {
        const target = world.target orelse return null;
        if (world.at_target.get(id)) |said| return said;
        const said: ?AtTarget = said: {
            const path = try (try world.paths()).pathOf(world.arena, world.index, id) orelse break :said null;
            // What the history does not hold is as this std marks it: a
            // field or an enum tag, the `builtin` module, a declaration in
            // every release and never marked.
            if (!std.mem.startsWith(u8, path, "std.")) break :said null;
            const entry = world.past.?.found.?.table.find(path) orelse break :said null;
            break :said .{ .path = path, .span = history_zig.spanAt(entry, target) };
        };
        try world.at_target.put(world.arena, id, said);
        return said;
    }

    /// What the target release had of the std path `path`, which the std
    /// read need not have. Null with no target, or when it did not have it.
    pub fn pathAtTarget(world: *const World, path: []const u8) ?AtTarget {
        const target = world.target orelse return null;
        const entry = world.past.?.found.?.table.find(path) orelse return null;
        return .{ .path = path, .span = history_zig.spanAt(entry, target) orelse return null };
    }

    /// The marker the target release had on what `said` is of, of `class`
    /// `.deprecated` or `.tombstone`, if it had that one.
    pub fn markerAt(world: *const World, said: AtTarget, class: markers.Class) ?markers.Marker {
        const span = said.span orelse return null;
        const target = world.target.?;
        const compile_error = if (span.compile_error) |first| first <= target else false;
        const holds = switch (class) {
            .tombstone => compile_error,
            // From `since`, and up to `ended` where std took it back.
            .deprecated => !compile_error and if (span.since) |since| since <= target and target < (span.ended orelse std.math.maxInt(u8)) else false,
            else => false,
        };
        if (!holds) return null;
        return .{ .class = class, .replacement = span.replacement, .reason = span.reason, .removal = if (class == .deprecated) span.removal else null };
    }

    /// When the target release no longer has `id`, which this std has: as
    /// the history says, when it went and what to use. Null with no target.
    pub fn goneAt(world: *World, id: DeclId) Index.Error!?history_zig.Gone {
        const said = try world.atTarget(id) orelse return null;
        return history_zig.goneBy(world.past.?.found.?.table, said.path, world.target.?);
    }

    /// The overlay's usage entry for `container`, if a way of using it is
    /// deprecated.
    pub fn usageOf(world: *World, container: ContainerId) Index.Error!?overlay.Usage {
        if (world.usage == null) {
            var map: std.AutoHashMapUnmanaged(ContainerId, overlay.Usage) = .empty;
            // The release judged against: with --zig, not the std read. A
            // std named by its directory says no version, and is taken for
            // the newest whose entries all hold in it.
            const entries = if (world.judgedVersion()) |version|
                try overlay.usageFor(world.arena, overlay.data, version)
            else
                try overlay.usageGuessed(world, overlay.data);
            for (entries) |entry| {
                const id = try overlay.resolve(world, entry.path) orelse continue;
                const deprecated_for = try world.index.leadsTo(id) orelse continue;
                // Only where the std read has what it says to use: under
                // --zig, one from before `.empty` must not be told to
                // write it.
                if (std.mem.cutPrefix(u8, entry.use, ".")) |decl| {
                    if (world.index.member(deprecated_for, decl) == null) continue;
                }
                try map.put(world.arena, deprecated_for, entry);
            }
            world.usage = map;
        }
        return world.usage.?.get(container);
    }

    /// The overlay's hint for the deprecated `path`, where std gives none.
    pub fn hint(world: *const World, path: []const u8) ?[]const u8 {
        return overlay.hintFor(overlay.data, path, world.judgedVersion());
    }

    /// The zig that writes the `builtin` module, and what running it takes.
    pub const BuiltinFrom = struct { gpa: Allocator, io: Io, zig_exe: []const u8 };

    /// That a declaration is deprecated, and what to write in its place.
    pub const Deprecation = struct {
        marker: markers.Marker,
        /// What to write in its place, as a user would write it.
        replacement: ?catalog.Replacement,
    };

    /// A world over `index`, whose directory is a std. `builtin_from` is
    /// null when no zig is known to match that std: `builtin` is then not
    /// read. Null if the directory has no `std.zig` that parses.
    pub fn init(arena: Allocator, index: *Index, builtin_from: ?BuiltinFrom) Index.Error!?World {
        var world: World = .{ .arena = arena, .index = index, .builtin_from = builtin_from };
        try world.roots.append(arena, .{ .name = "std", .container = try index.addModule("std", "std.zig") orelse return null });
        return world;
    }

    /// The module a file gets from `@import(name)`, if it is one read here.
    pub fn root(world: *World, name: []const u8) Index.Error!?ContainerId {
        for (world.roots.items) |r| {
            if (std.mem.eql(u8, r.name, name)) return r.container;
        }
        if (!std.mem.eql(u8, name, "builtin")) return null;
        const from = world.builtin_from orelse return null;
        // Asked once, whatever comes of it.
        world.builtin_from = null;
        const source = try zig_env.builtinSource(from.gpa, world.arena, from.io, from.zig_exe) orelse return null;
        const added: catalog.Root = .{ .name = "builtin", .container = try world.index.addModuleText("builtin", source) orelse return null };
        try world.roots.append(world.arena, added);
        if (world.reach) |*reach| try reach.grow(world.arena, world.index, added);
        return added.container;
    }

    /// Every container's path from the modules read so far.
    pub fn paths(world: *World) Index.Error!*const catalog.Reach {
        if (world.reach == null) world.reach = try .build(world.arena, world.index, world.roots.items);
        return &world.reach.?;
    }

    /// Which of the builtin functions in `builtins.table` this Zig
    /// deprecates.
    pub fn builtins(world: *World) Index.Error!*const builtins_zig.Known {
        if (world.deprecated_builtins == null) world.deprecated_builtins = if (world.target != null)
            try .readAt(world.index, world.judgedVersion())
        else
            try .read(world.index, world.zig_version);
        return &world.deprecated_builtins.?;
    }

    /// The history, and the release of it this std is. Null when it cannot
    /// be read, or this Zig is older than all it holds.
    pub fn history(world: *World) Allocator.Error!?*const Past {
        if (world.past == null) world.past = .{ .found = try world.readPast() };
        return if (world.past.?.found) |*found| found else null;
    }

    fn readPast(world: *World) Allocator.Error!?Past {
        const table = history_zig.load(world.arena) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.NotAHistory => return null,
        };
        if (history_zig.newerThanAll(table, world.zig_version)) return .{ .table = table, .release = @intCast(table.releases.len) };
        // A std whose version nothing said is taken for the newest.
        const version = world.zig_version orelse return .{ .table = table, .release = @intCast(table.releases.len - 1) };
        return .{ .table = table, .release = history_zig.releaseOf(table, version) orelse return null };
    }

    /// What is said of `id`, if a `@compileError` was left in its place:
    /// a use of it does not compile.
    pub fn tombstone(world: *World, id: DeclId) Index.Error!?markers.Marker {
        if (try world.atTarget(id)) |said| return world.markerAt(said, .tombstone);
        const marker = try catalog.markerOf(world.arena, world.index, id) orelse return null;
        return if (marker.class == .tombstone) marker else null;
    }

    /// What is said of `id`, if it is marked deprecated.
    pub fn deprecation(world: *World, id: DeclId) Index.Error!?Deprecation {
        if (world.known.get(id)) |known| return known;
        const found: ?Deprecation = found: {
            const marker = if (try world.atTarget(id)) |said|
                world.markerAt(said, .deprecated) orelse break :found null
            else
                try catalog.markerOf(world.arena, world.index, id) orelse break :found null;
            if (marker.class != .deprecated) break :found null;
            break :found .{
                .marker = marker,
                .replacement = try catalog.replacementFor(world.arena, world.index, try world.paths(), id, marker),
            };
        };
        try world.known.put(world.arena, id, found);
        return found;
    }
};

test "the builtin module is asked for when a file first imports it, and its paths join the others" {
    const test_options = @import("test_options");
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

    try std.testing.expectEqual(1, world.roots.items.len);
    try std.testing.expectEqual(null, try world.root("root"));
    // The paths are worked out before `builtin` is there, as when a file
    // that uses std is checked before one that imports it.
    const std_root = (try world.root("std")).?;
    const index_of = index.member((try index.leadsTo(index.member(std_root, "mem").?)).?, "indexOf").?;
    try std.testing.expectEqualStrings("std.mem.find", (try world.deprecation(index_of)).?.replacement.?.text);

    const builtin_root = (try world.root("builtin")).?;
    try std.testing.expectEqual(2, world.roots.items.len);
    try std.testing.expectEqual(builtin_root, (try world.root("builtin")).?);
    const os = (try world.deprecation(index.member(builtin_root, "os").?)).?;
    try std.testing.expectEqualStrings("builtin.target.os", os.replacement.?.text);
    try std.testing.expectEqualStrings("0.18.0", os.marker.removal.?.version);
}

test "with no zig to ask, builtin is not read" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var index: Index = .init(gpa, .{ .memory = &.{.{ .path = "std.zig", .text = "pub const x = 1;\n" }} });
    defer index.deinit();
    var world = (try World.init(arena_state.allocator(), &index, null)).?;
    try std.testing.expectEqual(null, try world.root("builtin"));
    try std.testing.expect(try world.root("std") != null);

    var empty: Index = .init(gpa, .{ .memory = &.{} });
    defer empty.deinit();
    try std.testing.expectEqual(null, try World.init(arena_state.allocator(), &empty, null));
}
