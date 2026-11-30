//! `zig build history`: reads the standard library of every release
//! `tools/zig-versions.zon` names, as `tools/fetch-std` left it in
//! `_std/`, and folds what each one has into the table zigdep embeds.
//!
//!     history-gen <std root> <manifest> <out> [--stats | --check | --unmarked]
//!
//! Writes the table, deflated, to <out>: src/history.bin. With `--check`,
//! writes nothing and exits 1 if <out> is not what it would write. With `--stats`,
//! says per release how many files it read, how many had to be mended to
//! parse, and how many public paths and marked declarations it has, and
//! how large the table is. A file that does not parse even mended is
//! always said, with where it stops. With `--unmarked`, also lists on
//! stdout each path the newest release no longer has that no release
//! marked and no entry of src/history_overlay.zon covers: what the release
//! notes must say took its place (tools/new-zig asks for it).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const catalog = @import("catalog.zig");
const history = @import("history.zig");
const Index = @import("index.zig").Index;
const markers = @import("markers.zig");
const mend = @import("mend.zig");
const versions = @import("versions.zig");
const World = @import("world.zig").World;

/// What a release says of a public path.
pub const Mark = struct {
    class: ?markers.Class = null,
    /// What to write in its place, as a user would write it.
    replacement: ?[]const u8 = null,
    reason: ?[]const u8 = null,
    removal: ?markers.Removal = null,
};

/// What one release has.
pub const Release = struct {
    version: []const u8,
    /// Every public path that is not a field, and its marker.
    paths: std.array_hash_map.String(Mark) = .empty,
    /// The containers that re-exported another's declarations with
    /// `pub usingnamespace`: what is under them is not all known.
    reexports: std.ArrayList([]const u8) = .empty,
    files: usize = 0,
    mended: usize = 0,
    /// Files that did not parse even mended.
    unreadable: []const []const u8 = &.{},
};

/// Reads the release whose std is `dir`.
/// Allocated with `arena`; `gpa` holds the index while it is read.
pub fn read(gpa: Allocator, arena: Allocator, io: Io, dir: Io.Dir, version: []const u8) !?Release {
    var index: Index = .init(gpa, .{ .dir = .{ .io = io, .dir = dir } });
    defer index.deinit();
    index.tolerant = true;
    // A world's arena outlives the index: what is kept is copied out.
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    var world = try World.init(scratch, &index, null) orelse return null;
    const reach = try world.paths();

    var release: Release = .{ .version = try arena.dupe(u8, version) };
    for (reach.order.items) |at| {
        const prefix = reach.paths.get(at).?;
        for (index.container(at).order) |id| {
            const decl = index.decl(id);
            if (!decl.is_pub or decl.kind == .field) continue;
            if (std.mem.eql(u8, decl.name, mend.using_name)) {
                try release.reexports.append(arena, try arena.dupe(u8, prefix));
                continue;
            }
            const path = try arena.print("{s}.{s}", .{ prefix, decl.name });
            const entry = try release.paths.getOrPut(arena, path);
            // A container reached by two names lists its members once.
            if (entry.found_existing) continue;
            entry.value_ptr.* = try markOf(arena, scratch, &index, reach, id);
        }
    }
    try addAliases(arena, scratch, &index, reach, &release);
    release.files = index.files.items.len;
    release.mended = index.mended;
    const unreadable = try arena.alloc([]const u8, index.unreadable.items.len);
    for (index.unreadable.items, unreadable) |from, *to| to.* = try arena.dupe(u8, from);
    release.unreadable = unreadable;
    return release;
}

/// Adds to `release` what is under each name for a container that the
/// catalog knows by another path, as it is under that path: `std.builtin`
/// is `std.lang` in 0.17, so `std.builtin.OptimizeMode` is there as
/// `std.lang.OptimizeMode` is, though a container's members are listed
/// under one path. A name for a container above its own is left alone:
/// what is under it is all that is under it.
fn addAliases(arena: Allocator, scratch: Allocator, index: *Index, reach: *const catalog.Reach, release: *Release) !void {
    for (reach.order.items) |at| {
        const prefix = reach.paths.get(at).?;
        for (index.container(at).order) |id| {
            const decl = index.decl(id);
            if (!decl.is_pub or decl.kind == .field) continue;
            const to = try index.leadsTo(id) orelse continue;
            const canonical = reach.paths.get(to) orelse continue;
            const alias = try scratch.print("{s}.{s}", .{ prefix, decl.name });
            if (std.mem.eql(u8, alias, canonical) or within(prefix, canonical)) continue;
            try addUnder(arena, index, reach, release, alias, canonical);
        }
    }
}

/// Adds every path under `canonical` again under `alias`, marked as it is.
fn addUnder(arena: Allocator, index: *Index, reach: *const catalog.Reach, release: *Release, alias: []const u8, canonical: []const u8) !void {
    for (reach.order.items) |at| {
        const path = reach.paths.get(at).?;
        if (!within(path, canonical)) continue;
        const renamed = try arena.print("{s}{s}", .{ alias, path[canonical.len..] });
        for (index.container(at).order) |id| {
            const decl = index.decl(id);
            if (!decl.is_pub or decl.kind == .field) continue;
            const mark = release.paths.get(try arena.print("{s}.{s}", .{ path, decl.name })) orelse continue;
            const entry = try release.paths.getOrPut(arena, try arena.print("{s}.{s}", .{ renamed, decl.name }));
            if (!entry.found_existing) entry.value_ptr.* = mark;
        }
    }
}

/// Whether `path` is `container` or under it.
fn within(path: []const u8, container: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, path, container) orelse return false;
    return rest.len == 0 or rest[0] == '.';
}

/// What the marker on `id` says, copied into `arena`.
fn markOf(arena: Allocator, scratch: Allocator, index: *Index, reach: *const catalog.Reach, id: @import("index.zig").DeclId) !Mark {
    const marker = try catalog.markerOf(scratch, index, id) orelse return .{};
    var mark: Mark = .{
        .class = marker.class,
        .replacement = if (marker.replacement) |r| try arena.dupe(u8, r) else null,
        .reason = if (marker.reason) |r| try arena.dupe(u8, r) else null,
        .removal = if (marker.removal) |r| .{ .when = r.when, .version = try arena.dupe(u8, r.version) } else null,
    };
    if (marker.class == .deprecated) {
        if (try catalog.replacementFor(scratch, index, reach, id, marker)) |instead| mark.replacement = try arena.dupe(u8, instead.text);
    }
    return mark;
}

/// Says on stderr where the file at `path` in `dir` stops parsing once
/// mended.
fn sayUnreadable(gpa: Allocator, arena: Allocator, io: Io, dir: Io.Dir, path: []const u8) !void {
    const text = try dir.readFileAllocOptions(io, path, arena, .limited(1 << 26), .of(u8), 0);
    var tree = try std.zig.Ast.parse(gpa, (try mend.mend(arena, text, .all)).?, .{});
    defer tree.deinit(gpa);
    if (tree.errors.len == 0) return std.debug.print("  unreadable: {s}\n", .{path});
    const first = tree.errors[0];
    const loc = tree.tokenLocation(0, first.token);
    var message: Io.Writer.Allocating = .init(arena);
    try tree.renderError(first, &message.writer);
    const line = tree.source[loc.line_start..loc.line_end];
    std.debug.print("  unreadable: {s}:{d}: {s} ({d} errors): {s}\n", .{ path, loc.line + 1, message.written(), tree.errors.len, std.mem.trim(u8, line, " ") });
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;
    const args = (try init.minimal.args.toSlice(arena))[1..];
    const flag = flagOf(args) orelse {
        std.debug.print("usage: history-gen <std root> <manifest> <out> [--stats | --check | --unmarked]\n", .{});
        return 2;
    };
    const stats = flag == .stats;
    const cwd = Io.Dir.cwd();
    const manifest_text = try cwd.readFileAllocOptions(io, args[1], arena, .limited(1 << 20), .of(u8), 0);
    const listed = try versions.parse(gpa, arena, args[1], manifest_text);
    var root = cwd.openDir(io, args[0], .{}) catch |err| {
        std.debug.print("history-gen: {s}: {t}: tools/fetch-std fills it\n", .{ args[0], err });
        return 2;
    };
    defer root.close(io);

    const releases = try arena.alloc(Release, listed.len);
    for (listed, releases) |manifest_release, *release| {
        var dir = root.openDir(io, try arena.print("{s}/std", .{manifest_release.version}), .{}) catch |err| {
            std.debug.print("history-gen: {s}/{s}/std: {t}: tools/fetch-std fills it\n", .{ args[0], manifest_release.version, err });
            return 2;
        };
        defer dir.close(io);
        release.* = try read(gpa, arena, io, dir, manifest_release.version) orelse {
            std.debug.print("history-gen: {s}: no std.zig that parses\n", .{manifest_release.version});
            return 2;
        };
        if (stats) sayRead(release.*);
        for (release.unreadable) |path| try sayUnreadable(gpa, arena, io, dir, path);
    }

    const table = try fold(arena, releases);
    var plain: Io.Writer.Allocating = .init(gpa);
    defer plain.deinit();
    try history.encode(&plain.writer, table);
    const deflated = try history.deflate(gpa, plain.written());
    defer gpa.free(deflated);
    if (flag == .check) return checkAgainst(arena, io, args[2], deflated);
    try cwd.writeFile(io, .{ .sub_path = args[2], .data = deflated });
    if (flag == .unmarked) try listUnmarked(io, table);
    if (stats) std.debug.print("{s}: {d} paths of {d} releases, {d} re-exports; {d} bytes, {d} deflated\n", .{
        args[2], table.entries.len, table.releases.len, table.reexports.len, plain.written().len, deflated.len,
    });
    return 0;
}

const Flag = enum { none, stats, check, unmarked };

/// The flag after the three paths, or null when the arguments are not
/// those `main` takes.
fn flagOf(args: []const []const u8) ?Flag {
    if (args.len == 3) return .none;
    if (args.len != 4 or !std.mem.startsWith(u8, args[3], "--")) return null;
    const flag = std.meta.stringToEnum(Flag, args[3][2..]) orelse return null;
    return if (flag == .none) null else flag;
}

test flagOf {
    try std.testing.expectEqual(Flag.none, flagOf(&.{ "a", "b", "c" }).?);
    try std.testing.expectEqual(Flag.unmarked, flagOf(&.{ "a", "b", "c", "--unmarked" }).?);
    try std.testing.expectEqual(null, flagOf(&.{ "a", "b", "c", "--none" }));
    try std.testing.expectEqual(null, flagOf(&.{ "a", "b", "c", "stats" }));
    try std.testing.expectEqual(null, flagOf(&.{ "a", "b" }));
}

/// `--unmarked`: the list on stdout, how many on stderr.
fn listUnmarked(io: Io, table: history.Table) !void {
    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buffer);
    const count = try sayUnmarked(&stdout.interface, table);
    try stdout.interface.flush();
    std.debug.print("{d} paths gone from {s} unmarked, with no overlay entry\n", .{ count, table.releases[table.releases.len - 1] });
}

/// Whether the table at `path` is `made`, byte for byte: 0 when it is,
/// 1 when not, having said so.
fn checkAgainst(arena: Allocator, io: Io, path: []const u8, made: []const u8) !u8 {
    const there = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 26)) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => {
            std.debug.print("history-gen: {s}: {t}\n", .{ path, err });
            return 1;
        },
    };
    if (std.mem.eql(u8, there, made)) return 0;
    std.debug.print("history-gen: {s} is not what _std/ gives ({d} bytes there, {d} made): zig build history writes it anew\n", .{ path, there.len, made.len });
    return 1;
}

/// Writes to `w` each path the newest release of `table` no longer has,
/// that no release marked and src/history_overlay.zon does not cover, with
/// the last release that had it, a line each; returns how many. A member
/// of a container that went too, marked or not, is left to its container.
fn sayUnmarked(w: *Io.Writer, table: history.Table) !usize {
    if (table.releases.len < 2) return 0;
    const newest: u8 = @intCast(table.releases.len - 1);
    var count: usize = 0;
    for (table.entries) |entry| {
        if (!goneUnmarked(entry, newest)) continue;
        if (std.mem.findScalarLast(u8, entry.path, '.')) |dot| {
            if (table.find(entry.path[0..dot])) |parent| if (goneIn(parent, newest)) continue;
        }
        if (history.instead(table, entry.path) != null) continue;
        try w.print("{s}\t{s}\n", .{ entry.path, table.releases[newest - 1] });
        count += 1;
    }
    return count;
}

/// Whether `entry` was last in the release before `newest`.
fn goneIn(entry: history.Entry, newest: u8) bool {
    return entry.spans[entry.spans.len - 1].last + 1 == newest;
}

/// Whether `entry` was last in the release before `newest`, and that
/// release did not mark it or leave a compile error in its place.
fn goneUnmarked(entry: history.Entry, newest: u8) bool {
    const last = entry.spans[entry.spans.len - 1];
    return goneIn(entry, newest) and last.since == null and last.compile_error == null and last.class == null;
}

test sayUnmarked {
    const spans = [_]history.Span{.{ .first = 0, .last = 0 }};
    const marked = [_]history.Span{.{ .first = 0, .last = 0, .since = 0, .class = .deprecated }};
    const table: history.Table = .{
        .releases = &.{ "0.1.0", "0.2.0" },
        .entries = &.{
            .{ .path = "std.gone", .spans = &spans },
            .{ .path = "std.gone.member", .spans = &spans },
            .{ .path = "std.marked", .spans = &marked },
            .{ .path = "std.marked.member", .spans = &spans },
            .{ .path = "std.thing.left", .spans = &spans },
        },
    };
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expectEqual(2, try sayUnmarked(&out.writer, table));
    try std.testing.expectEqualStrings("std.gone\t0.1.0\nstd.thing.left\t0.1.0\n", out.written());
}

/// Says on stderr what was read of `release`.
fn sayRead(release: Release) void {
    var marked: std.EnumArray(markers.Class, usize) = .initFill(0);
    for (release.paths.values()) |mark| {
        if (mark.class) |class| marked.getPtr(class).* += 1;
    }
    std.debug.print("{s}: {d} files read, {d} mended, {d} unreadable; {d} paths, deprecated {d}, tombstone {d}, usage {d}; {d} re-exports\n", .{
        release.version,             release.files,           release.mended,         release.unreadable.len,
        release.paths.count(),       marked.get(.deprecated), marked.get(.tombstone), marked.get(.usage),
        release.reexports.items.len,
    });
}

/// What `releases`, oldest first, have, folded into the history: every
/// path that is not in all of them unmarked, sorted, with its spans.
/// Allocated with `arena`.
pub fn fold(arena: Allocator, releases: []const Release) Allocator.Error!history.Table {
    var all: std.array_hash_map.String(void) = .empty;
    for (releases) |release| {
        for (release.paths.keys()) |path| try all.put(arena, path, {});
    }
    const paths = try arena.dupe([]const u8, all.keys());
    std.mem.sort([]const u8, paths, {}, lessThan);
    var entries: std.ArrayList(history.Entry) = .empty;
    for (paths) |path| {
        const spans, const marked = try spansOf(arena, releases, path);
        const everywhere = spans.len == 1 and spans[0].first == 0 and spans[0].last == releases.len - 1;
        if (everywhere and !marked) continue;
        try entries.append(arena, .{ .path = path, .spans = spans });
    }
    var reexports: std.ArrayList(history.Reexport) = .empty;
    for (releases, 0..) |release, i| {
        const containers = try arena.dupe([]const u8, release.reexports.items);
        std.mem.sort([]const u8, containers, {}, lessThan);
        for (containers, 0..) |container, n| {
            if (n > 0 and std.mem.eql(u8, containers[n - 1], container)) continue;
            try reexports.append(arena, .{ .release = @intCast(i), .container = container });
        }
    }
    const names = try arena.alloc([]const u8, releases.len);
    for (releases, names) |release, *name| name.* = release.version;
    return .{ .releases = names, .entries = entries.items, .reexports = reexports.items };
}

/// The spans of `releases` that have `path`, and whether one of them
/// marks it.
fn spansOf(arena: Allocator, releases: []const Release, path: []const u8) Allocator.Error!struct { []const history.Span, bool } {
    var spans: std.ArrayList(history.Span) = .empty;
    var open: ?history.Span = null;
    var marked = false;
    for (releases, 0..) |release, i| {
        const mark = release.paths.get(path) orelse {
            if (open) |span| try spans.append(arena, span);
            open = null;
            continue;
        };
        if (mark.class != null) marked = true;
        var span = open orelse history.Span{ .first = @intCast(i), .last = @intCast(i) };
        span.last = @intCast(i);
        span.class = mark.class;
        take(&span, mark, @intCast(i));
        open = span;
    }
    if (open) |span| try spans.append(arena, span);
    return .{ spans.items, marked };
}

/// Takes into `span` what release `i` marks of its path: a deprecation's
/// word is the newest, a compile error left in its place keeps what the
/// deprecation said when it says nothing itself, and a release that no
/// longer marks a deprecated path took the deprecation back. Marked again
/// after that, it is a deprecation of its own.
fn take(span: *history.Span, mark: Mark, i: u8) void {
    switch (mark.class orelse .foreign) {
        .deprecated => {
            if (span.since == null or span.ended != null) {
                span.since = i;
                span.ended = null;
            }
            span.replacement = mark.replacement;
            span.reason = mark.reason;
            span.removal = mark.removal;
        },
        .tombstone => {
            if (span.compile_error == null) span.compile_error = i;
            span.replacement = span.replacement orelse mark.replacement;
            span.reason = span.reason orelse mark.reason;
        },
        .foreign => if (span.since != null and span.ended == null and span.compile_error == null) {
            span.ended = i;
        },
        .usage => {},
    }
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

test "fold: spans, the first release to deprecate, what the last said, and nothing for what never changed" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var releases = [_]Release{ .{ .version = "0.11.0" }, .{ .version = "0.12.0" }, .{ .version = "0.13.0" }, .{ .version = "0.14.0" } };
    for (&releases, 0..) |*release, i| {
        try release.paths.put(arena, "std.mem.same", .{});
        if (i < 3) try release.paths.put(arena, "std.mem.split", if (i == 0) .{} else .{ .class = .deprecated, .replacement = if (i == 1) "splitSeq" else "std.mem.splitSequence" });
        if (i != 1) try release.paths.put(arena, "std.mem.back", .{});
        // Marked in 0.12.0, taken back in 0.13.0, marked again in 0.14.0.
        try release.paths.put(arena, "std.mem.took", if (i == 1 or i == 3) .{ .class = .deprecated, .replacement = "took2" } else .{});
    }
    try releases[0].reexports.append(arena, "std.os");
    try releases[0].reexports.append(arena, "std.os");
    const table = try fold(arena, &releases);
    try std.testing.expectEqual(3, table.entries.len);
    try std.testing.expectEqualStrings("std.mem.back", table.entries[0].path);
    try std.testing.expectEqualDeep(&[_]history.Span{ .{ .first = 0, .last = 0 }, .{ .first = 2, .last = 3 } }, table.entries[0].spans);
    const split = table.entries[1];
    try std.testing.expectEqualStrings("std.mem.split", split.path);
    try std.testing.expectEqualDeep(&[_]history.Span{.{ .first = 0, .last = 2, .since = 1, .class = .deprecated, .replacement = "std.mem.splitSequence" }}, split.spans);
    // Taken back, then marked anew: a deprecation of its own from 0.14.0.
    try std.testing.expectEqualDeep(&[_]history.Span{.{ .first = 0, .last = 3, .since = 3, .class = .deprecated, .replacement = "took2" }}, table.entries[2].spans);
    // Taken back, and not marked again.
    var taken: history.Span = .{ .first = 0, .last = 0 };
    take(&taken, .{ .class = .deprecated, .replacement = "took2" }, 1);
    take(&taken, .{}, 2);
    take(&taken, .{}, 3);
    try std.testing.expectEqual(1, taken.since.?);
    try std.testing.expectEqual(2, taken.ended.?);
    try std.testing.expectEqualStrings("took2", taken.replacement.?);
    try std.testing.expectEqual(1, table.reexports.len);
}
