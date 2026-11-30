//! The history: what the standard library of each Zig release had, from
//! 0.11.0, so that zigdep can say of a name what it was and when it went.
//! `zig build history` writes it (`history_gen.zig`) from every release's
//! std that `tools/fetch-std` fetched, and the binary embeds it, deflated,
//! to be read the first time it is asked for.
//!
//! For each path, the spans of releases it was in, and for each span the
//! first of them that marked it deprecated and what the last said of it.
//! A path that is in every release and never marked says nothing, and is
//! not held. A container that re-exported another's declarations with
//! `pub usingnamespace` is held with the release: what was under it then
//! is not all known.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Reader = std.Io.Reader;
const flate = std.compress.flate;

const markers = @import("markers.zig");

pub const Class = markers.Class;
pub const Removal = markers.Removal;

/// Releases `first` up to `last`, indexes into the table's releases.
pub const Span = struct {
    first: u8,
    last: u8,
    /// The first of them that marked the path deprecated.
    since: ?u8 = null,
    /// The first after `since` that no longer marked it, where std took
    /// the deprecation back: deprecated from `since` up to it.
    ended: ?u8 = null,
    /// The first of them where it was a `@compileError` left in its place.
    compile_error: ?u8 = null,
    /// The marker of the last of them.
    class: ?Class = null,
    /// What to use instead and when it goes: as the last of them that
    /// marked it deprecated said, or a compile error left in its place.
    replacement: ?[]const u8 = null,
    reason: ?[]const u8 = null,
    removal: ?Removal = null,
};

pub const Entry = struct {
    path: []const u8,
    /// In order, none touching another.
    spans: []const Span,
};

pub const Reexport = struct { release: u8, container: []const u8 };

pub const Table = struct {
    /// The versions, oldest first.
    releases: []const []const u8,
    /// Sorted by path.
    entries: []const Entry,
    reexports: []const Reexport = &.{},

    /// What the history holds of `path`. Null when it held nothing: the
    /// path was in every release, never marked, or in none.
    pub fn find(table: Table, path: []const u8) ?Entry {
        const at = std.sort.binarySearch(Entry, table.entries, path, struct {
            fn order(p: []const u8, entry: Entry) std.math.Order {
                return std.mem.order(u8, p, entry.path);
            }
        }.order) orelse return null;
        return table.entries[at];
    }

    /// Whether the table has `path` in the newest release. A path in
    /// every release and never marked is not held: false for it too.
    pub fn inNewest(table: Table, path: []const u8) bool {
        const entry = table.find(path) orelse return false;
        return entry.spans[entry.spans.len - 1].last == table.releases.len - 1;
    }

    /// Whether what was under `path` in `release` is not all known: a
    /// container above it re-exported another's declarations.
    pub fn reexported(table: Table, release: u8, path: []const u8) bool {
        for (table.reexports) |r| {
            if (r.release != release) continue;
            const rest = std.mem.cutPrefix(u8, path, r.container) orelse continue;
            if (rest.len > 0 and rest[0] == '.') return true;
        }
        return false;
    }
};

// 2: a span says when a deprecation was taken back.
const magic = "ZDH2";
/// What a byte holds when there is nothing: `since`, `class`.
const none: u8 = 0xff;

/// Writes `table` in the form `decode` reads, not deflated.
pub fn encode(w: *Writer, table: Table) Writer.Error!void {
    try w.writeAll(magic);
    try w.writeByte(@intCast(table.releases.len));
    for (table.releases) |version| try string8(w, version);
    try w.writeInt(u32, @intCast(table.entries.len), .little);
    // Front-coded: each path as how much it shares with the one before,
    // and the rest.
    var before: []const u8 = "";
    for (table.entries) |entry| {
        const shared = std.mem.findDiff(u8, before, entry.path) orelse entry.path.len;
        try w.writeInt(u16, @intCast(shared), .little);
        try string16(w, entry.path[shared..]);
        before = entry.path;
        try w.writeByte(@intCast(entry.spans.len));
        for (entry.spans) |span| try encodeSpan(w, span);
    }
    try w.writeInt(u32, @intCast(table.reexports.len), .little);
    for (table.reexports) |r| {
        try w.writeByte(r.release);
        try string16(w, r.container);
    }
}

fn encodeSpan(w: *Writer, span: Span) Writer.Error!void {
    try w.writeByte(span.first);
    try w.writeByte(span.last);
    try w.writeByte(span.since orelse none);
    try w.writeByte(span.ended orelse none);
    try w.writeByte(span.compile_error orelse none);
    try w.writeByte(if (span.class) |class| @backingInt(class) else none);
    try string16(w, span.replacement orelse "");
    try string16(w, span.reason orelse "");
    const removal = span.removal orelse return w.writeByte(0);
    try w.writeByte(switch (removal.when) {
        .after => 1,
        .in => 2,
    });
    try string8(w, removal.version);
}

fn string8(w: *Writer, text: []const u8) Writer.Error!void {
    try w.writeByte(@intCast(text.len));
    try w.writeAll(text);
}

fn string16(w: *Writer, text: []const u8) Writer.Error!void {
    try w.writeInt(u16, @intCast(text.len), .little);
    try w.writeAll(text);
}

pub const DecodeError = Allocator.Error || error{NotAHistory};

/// The table `bytes`, as `encode` wrote it, holds. Its strings point into
/// `bytes`; the rest is allocated with `arena`.
pub fn decode(arena: Allocator, bytes: []const u8) DecodeError!Table {
    var r: Reader = .fixed(bytes);
    return decodeFrom(arena, &r) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.EndOfStream, error.ReadFailed, error.NotAHistory => return error.NotAHistory,
    };
}

const ReadError = Allocator.Error || Reader.Error || error{NotAHistory};

fn decodeFrom(arena: Allocator, r: *Reader) ReadError!Table {
    if (!std.mem.eql(u8, try r.take(magic.len), magic)) return error.NotAHistory;
    // Each check below is one the readers index on: a release, a span
    // of an entry, a release of a span. The embedded table is ours, so a
    // failure here is a generator bug, said at once rather than read out
    // of bounds later.
    const releases = try arena.alloc([]const u8, try r.takeByte());
    if (releases.len == 0) return error.NotAHistory;
    for (releases) |*version| version.* = try take8(r);
    const entries = try arena.alloc(Entry, try r.takeInt(u32, .little));
    var before: []const u8 = "";
    for (entries) |*entry| {
        const shared = try r.takeInt(u16, .little);
        if (shared > before.len) return error.NotAHistory;
        const path = try std.mem.concat(arena, u8, &.{ before[0..shared], try take16(r) });
        // Sorted, as `find` searches them.
        if (std.mem.order(u8, before, path) != .lt) return error.NotAHistory;
        before = path;
        const spans = try arena.alloc(Span, try r.takeByte());
        if (spans.len == 0) return error.NotAHistory;
        for (spans, 0..) |*span, i| {
            span.* = try decodeSpan(r, releases.len);
            // In order, none touching another.
            if (i > 0 and span.first <= @as(usize, spans[i - 1].last) + 1) return error.NotAHistory;
        }
        entry.* = .{ .path = path, .spans = spans };
    }
    const reexports = try arena.alloc(Reexport, try r.takeInt(u32, .little));
    for (reexports) |*re| {
        re.* = .{ .release = try r.takeByte(), .container = try take16(r) };
        if (re.release >= releases.len) return error.NotAHistory;
    }
    if (r.bufferedLen() != 0) return error.NotAHistory;
    return .{ .releases = releases, .entries = entries, .reexports = reexports };
}

fn decodeSpan(r: *Reader, releases: usize) ReadError!Span {
    var span: Span = .{ .first = try r.takeByte(), .last = try r.takeByte() };
    if (span.first > span.last or span.last >= releases) return error.NotAHistory;
    const since = try r.takeByte();
    if (since != none) span.since = since;
    const ended = try r.takeByte();
    if (ended != none) span.ended = ended;
    const compile_error = try r.takeByte();
    if (compile_error != none) span.compile_error = compile_error;
    if (!releasesFit(span)) return error.NotAHistory;
    const class = try r.takeByte();
    if (class != none) span.class = std.enums.fromInt(Class, class) orelse return error.NotAHistory;
    span.replacement = nonEmpty(try take16(r));
    span.reason = nonEmpty(try take16(r));
    const when: Removal.When = switch (try r.takeByte()) {
        0 => return span,
        1 => .after,
        2 => .in,
        else => return error.NotAHistory,
    };
    span.removal = .{ .when = when, .version = try take8(r) };
    return span;
}

/// Whether each release `span` names is one of its own, and a
/// deprecation ends after it began.
fn releasesFit(span: Span) bool {
    for ([_]?u8{ span.since, span.ended, span.compile_error }) |release| {
        const at = release orelse continue;
        if (at < span.first or at > span.last) return false;
    }
    const ended = span.ended orelse return true;
    const since = span.since orelse return false;
    return ended > since;
}

fn nonEmpty(text: []const u8) ?[]const u8 {
    return if (text.len == 0) null else text;
}

fn take8(r: *Reader) Reader.Error![]const u8 {
    return r.take(try r.takeByte());
}

fn take16(r: *Reader) Reader.Error![]const u8 {
    return r.take(try r.takeInt(u16, .little));
}

/// `plain` deflated, as the binary embeds it. Allocated with `gpa`, the
/// caller's to free.
pub fn deflate(gpa: Allocator, plain: []const u8) (Allocator.Error || Writer.Error)![]u8 {
    // The compressor needs room to write its header.
    var out: Writer.Allocating = try .initCapacity(gpa, @max(64, plain.len / 2));
    errdefer out.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var compress: flate.Compress = try .init(&out.writer, window, .raw, .best);
    try compress.writer.writeAll(plain);
    try compress.finish();
    return out.toOwnedSlice();
}

/// `deflated` inflated. Allocated with `arena`.
pub fn inflate(arena: Allocator, deflated: []const u8) DecodeError![]const u8 {
    var in: Reader = .fixed(deflated);
    var decompress: flate.Decompress = .init(&in, .raw, &.{});
    var out: Writer.Allocating = .init(arena);
    _ = decompress.reader.streamRemaining(&out.writer) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.ReadFailed => return error.NotAHistory,
    };
    return out.written();
}

/// The table `zig build history` last wrote: `history.bin`.
pub const embedded = @embedFile("history.bin");

/// The embedded table, inflated and read. Allocated with `arena`.
pub fn load(arena: Allocator) DecodeError!Table {
    return decode(arena, try inflate(arena, embedded));
}

/// What took the place of a path that went with no marker naming a
/// replacement, as the release notes or std's source say: one entry of
/// `history_overlay.zon`.
pub const Said = struct {
    path: []const u8,
    /// A path in the newest release, or words.
    use: []const u8,
    /// `path` is a namespace that was renamed `use`: what was under it is
    /// under `use`, where the newest release has it.
    moved: bool = false,
    /// Where it is said.
    source: []const u8,
};

pub const overlay: []const Said = @import("history_overlay.zon");

/// What the overlay says to write in place of `path`, gone with nothing
/// of its own to say so: `use` and the rest of the path after it, for a
/// path under a namespace that moved, when the newest release has that.
pub fn instead(table: Table, path: []const u8) ?struct { use: []const u8, rest: []const u8 } {
    var under: ?struct { use: []const u8, rest: []const u8 } = null;
    var longest: usize = 0;
    for (overlay) |said| {
        if (std.mem.eql(u8, said.path, path)) return .{ .use = said.use, .rest = "" };
        if (!said.moved or said.path.len <= longest) continue;
        const rest = std.mem.cutPrefix(u8, path, said.path) orelse continue;
        if (rest.len == 0 or rest[0] != '.') continue;
        longest = said.path.len;
        under = .{ .use = said.use, .rest = rest };
    }
    const found = under orelse return null;
    // Only where the newest release has it: the new namespace is younger
    // than the history, so all it has is in the table.
    var buffer: [256]u8 = undefined;
    const moved = std.mem.print(&buffer, "{s}{s}", .{ found.use, found.rest }) catch return null;
    if (!table.inNewest(moved)) return null;
    return .{ .use = found.use, .rest = found.rest };
}

/// Which release of the table a std of Zig `v` is: the newest the table
/// has that is not newer than `v`. Null for a Zig older than the history.
pub fn releaseOf(table: Table, v: std.SemanticVersion) ?u8 {
    var found: ?u8 = null;
    for (table.releases, 0..) |name, i| {
        const release = std.SemanticVersion.parse(name) catch continue;
        if (release.order(.{ .major = v.major, .minor = v.minor, .patch = v.patch }) != .gt) found = @intCast(i);
    }
    return found;
}

/// Whether `version` is newer than every release `table` has: a std of a
/// Zig released, or built, after this zigdep. What the newest release has
/// and that std does not went after it.
pub fn newerThanAll(table: Table, version: ?std.SemanticVersion) bool {
    const v = version orelse return false;
    const newest = std.SemanticVersion.parse(table.releases[table.releases.len - 1]) catch return false;
    return newest.order(.{ .major = v.major, .minor = v.minor, .patch = v.patch }) == .lt;
}

/// The span of `entry` that has release `release`, if one does.
pub fn spanAt(entry: Entry, release: u8) ?Span {
    for (entry.spans) |span| {
        if (span.first <= release and release <= span.last) return span;
    }
    return null;
}

/// The release of `table` that `version` names exactly, if it has it.
pub fn releaseNamed(table: Table, version: []const u8) ?u8 {
    for (table.releases, 0..) |name, i| {
        if (std.mem.eql(u8, name, version)) return @intCast(i);
    }
    return null;
}

/// A path that release `target` no longer has, as the history says: when
/// it went, and what to use. `target` may be one past the newest release,
/// for a std newer than all of them: `release` is then that too.
pub const Gone = struct {
    /// The first release without it.
    release: u8,
    since: ?u8 = null,
    /// What to write in its place: a path, or the replacement std named.
    use: ?[]const u8 = null,
    /// What std said besides, when it named no replacement: "use @Int".
    reason: ?[]const u8 = null,
    /// `use` and what follows it, for a path under a namespace that moved.
    use_rest: []const u8 = "",
};

/// Whether `path` was in a release before `target` and is gone by it, and
/// if so when, and what replaced it: as the last release with it said, or
/// the overlay. Null when the history has it in `target`, or never had it.
pub fn goneBy(table: Table, path: []const u8, target: u8) ?Gone {
    const entry = table.find(path) orelse return null;
    var before: ?Span = null;
    for (entry.spans) |span| {
        if (span.first > target) break;
        before = span;
    }
    const span = before orelse return null;
    if (span.last >= target) return null;
    // Deprecated since a release only where std did not take it back.
    var gone: Gone = .{ .release = span.last + 1, .since = if (span.ended == null) span.since else null, .use = span.replacement, .reason = span.reason };
    if (gone.use == null and gone.reason == null) {
        if (instead(table, path)) |said| {
            gone.use = said.use;
            gone.use_rest = said.rest;
        }
    }
    return gone;
}

test "releaseOf and goneBy: what a release no longer has, from when, and what to use" {
    const table = sample();
    try std.testing.expectEqual(2, releaseOf(table, .{ .major = 0, .minor = 13, .patch = 9 }).?);
    try std.testing.expectEqual(3, releaseOf(table, .{ .major = 0, .minor = 18, .patch = 0 }).?);
    try std.testing.expectEqual(null, releaseOf(table, .{ .major = 0, .minor = 10, .patch = 1 }));

    const split = goneBy(table, "std.mem.split", 3).?;
    try std.testing.expectEqual(3, split.release);
    try std.testing.expectEqual(1, split.since.?);
    try std.testing.expectEqualStrings("std.mem.splitSequence", split.use.?);
    // There in the release asked about, or not yet: not gone.
    try std.testing.expectEqual(null, goneBy(table, "std.mem.split", 2));
    try std.testing.expectEqual(null, goneBy(table, "std.mem.find", 3));
    try std.testing.expectEqual(null, goneBy(table, "std.mem.find", 1));
    // Gone between two spans of it.
    try std.testing.expectEqual(1, goneBy(table, "std.x.back", 1).?.release);
    try std.testing.expectEqual(null, goneBy(table, "std.nothing", 3));
    // Gone after std took its deprecation back: not deprecated since then.
    try std.testing.expectEqual(null, goneBy(table, "std.mem.took", 4).?.since);
    // A std newer than every release: what the newest had went after it.
    try std.testing.expectEqual(4, goneBy(table, "std.mem.find", 4).?.release);
    try std.testing.expectEqual(3, goneBy(table, "std.mem.split", 4).?.release);
}

test "newerThanAll, spanAt and releaseNamed" {
    const table = sample();
    try std.testing.expect(newerThanAll(table, .{ .major = 0, .minor = 15, .patch = 0, .pre = "dev.1" }));
    try std.testing.expect(!newerThanAll(table, .{ .major = 0, .minor = 14, .patch = 0 }));
    try std.testing.expect(!newerThanAll(table, null));
    const split = table.find("std.mem.split").?;
    try std.testing.expectEqual(1, spanAt(split, 1).?.since.?);
    try std.testing.expectEqual(null, spanAt(split, 3));
    try std.testing.expectEqual(2, releaseNamed(table, "0.13.0").?);
    try std.testing.expectEqual(null, releaseNamed(table, "0.13"));
}

/// Writes what `table` holds of `path` as a line of `zigdep explain`:
/// the releases it was in, from when they marked it deprecated and what
/// they said to use, and the release it was gone from. Nothing when the
/// table holds nothing of it. Returns whether it wrote.
pub fn describe(w: *Writer, table: Table, path: []const u8) Writer.Error!bool {
    const entry = table.find(path) orelse return false;
    try w.writeAll("  history: ");
    for (entry.spans, 0..) |span, i| {
        if (i > 0) try w.writeAll("; ");
        try writeSpan(w, table, span);
        // What the release notes say took its place, when std did not.
        const gone = span.last != table.releases.len - 1;
        if (i == entry.spans.len - 1 and gone and span.replacement == null and span.reason == null) {
            if (instead(table, path)) |said| try w.print(" (use {s}{s})", .{ said.use, said.rest });
        }
    }
    try w.print(" (of the releases from {s} to {s})\n", .{ table.releases[0], table.releases[table.releases.len - 1] });
    return true;
}

/// One span of `describe`'s line: the releases, from when they deprecated
/// the path and what they said to use, and the release it was gone from.
fn writeSpan(w: *Writer, table: Table, span: Span) Writer.Error!void {
    const newest = table.releases.len - 1;
    try w.print("in {s}", .{table.releases[span.first]});
    if (span.first == 0) try w.writeAll(" or before");
    if (span.last != span.first) try w.print(" to {s}", .{if (span.last == newest) "now" else table.releases[span.last]});
    if (span.since) |since| try w.print(", deprecated from {s}", .{table.releases[since]});
    if (span.since != null or span.compile_error != null) {
        if (span.replacement) |use| {
            try w.print(" (use {s})", .{use});
        } else if (span.reason) |reason| try w.print(" ({s})", .{reason});
    }
    if (span.ended) |ended| try w.print(", not deprecated from {s}", .{table.releases[ended]});
    if (span.compile_error) |from| try w.print(", a compile error from {s}", .{table.releases[from]});
    if (span.last != newest) try w.print("; gone in {s}", .{table.releases[span.last + 1]});
}

test "describe: the spans, from when it was deprecated and what to use, and when it went" {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expect(try describe(&out.writer, sample(), "std.mem.split"));
    try std.testing.expect(try describe(&out.writer, sample(), "std.mem.find"));
    try std.testing.expect(try describe(&out.writer, sample(), "std.x.back"));
    try std.testing.expect(try describe(&out.writer, sample(), "std.mem.took"));
    try std.testing.expect(!try describe(&out.writer, sample(), "std.mem.splitScalar"));
    try std.testing.expectEqualStrings(
        \\  history: in 0.11.0 or before to 0.13.0, deprecated from 0.12.0 (use std.mem.splitSequence); gone in 0.14.0 (of the releases from 0.11.0 to 0.14.0)
        \\  history: in 0.14.0 (of the releases from 0.11.0 to 0.14.0)
        \\  history: in 0.11.0 or before; gone in 0.12.0; in 0.13.0 to now (the other), a compile error from 0.13.0 (of the releases from 0.11.0 to 0.14.0)
        \\  history: in 0.11.0 or before to now, deprecated from 0.12.0 (use std.mem.took2), not deprecated from 0.13.0 (of the releases from 0.11.0 to 0.14.0)
        \\
    , out.written());
}

fn sample() Table {
    const S = struct {
        const spans_split = [_]Span{.{ .first = 0, .last = 2, .since = 1, .class = .deprecated, .replacement = "std.mem.splitSequence", .removal = .{ .when = .in, .version = "0.14.0" } }};
        const spans_find = [_]Span{.{ .first = 3, .last = 3 }};
        const spans_back = [_]Span{ .{ .first = 0, .last = 0 }, .{ .first = 2, .last = 3, .compile_error = 2, .class = .tombstone, .reason = "the other" } };
        // Deprecated in 0.12.0 only: std took it back in 0.13.0.
        const spans_took = [_]Span{.{ .first = 0, .last = 3, .since = 1, .ended = 2, .replacement = "std.mem.took2" }};
        const entries = [_]Entry{
            .{ .path = "std.mem.find", .spans = &spans_find },
            .{ .path = "std.mem.split", .spans = &spans_split },
            .{ .path = "std.mem.took", .spans = &spans_took },
            .{ .path = "std.x.back", .spans = &spans_back },
        };
    };
    return .{
        .releases = &.{ "0.11.0", "0.12.0", "0.13.0", "0.14.0" },
        .entries = &S.entries,
        .reexports = &.{.{ .release = 0, .container = "std.os" }},
    };
}

test "encode and decode: the same table back, through deflate" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var plain: Writer.Allocating = .init(gpa);
    defer plain.deinit();
    try encode(&plain.writer, sample());
    const deflated = try deflate(gpa, plain.written());
    defer gpa.free(deflated);
    const table = try decode(arena, try inflate(arena, deflated));
    try std.testing.expectEqualDeep(sample(), table);

    try std.testing.expectEqualStrings("std.mem.splitSequence", table.find("std.mem.split").?.spans[0].replacement.?);
    try std.testing.expectEqual(null, table.find("std.mem.splitScalar"));
    try std.testing.expect(table.reexported(0, "std.os.linux.read"));
    try std.testing.expect(!table.reexported(1, "std.os.linux.read"));
    try std.testing.expect(!table.reexported(0, "std.osx"));
}

test "decode: what is not a table is said to be not one" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectError(error.NotAHistory, decode(arena, "ZDH0"));
    try std.testing.expectError(error.NotAHistory, decode(arena, "ZDH1\x01\x06"));
    var plain: Writer.Allocating = .init(std.testing.allocator);
    defer plain.deinit();
    try encode(&plain.writer, sample());
    try plain.writer.writeByte(0);
    try std.testing.expectError(error.NotAHistory, decode(arena, plain.written()));
}

test "decode: a table whose readers would index past it is not one" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const three: []const []const u8 = &.{ "0.11.0", "0.12.0", "0.13.0" };
    const S = struct {
        const fine = [_]Span{.{ .first = 0, .last = 2 }};
        const far_since = [_]Span{.{ .first = 0, .last = 2, .since = 9 }};
        const before_first = [_]Span{.{ .first = 1, .last = 2, .compile_error = 0 }};
        const ended_first = [_]Span{.{ .first = 0, .last = 2, .since = 1, .ended = 1 }};
        const ended_alone = [_]Span{.{ .first = 0, .last = 2, .ended = 1 }};
        const touching = [_]Span{ .{ .first = 0, .last = 0 }, .{ .first = 1, .last = 2 } };
        const none = [_]Span{};
    };
    const bad = [_]Table{
        // A release past the table's (describe indexed releases[9]).
        .{ .releases = three, .entries = &.{.{ .path = "std.a", .spans = &S.far_since }} },
        .{ .releases = three, .entries = &.{.{ .path = "std.a", .spans = &S.before_first }} },
        .{ .releases = three, .entries = &.{.{ .path = "std.a", .spans = &S.ended_first }} },
        .{ .releases = three, .entries = &.{.{ .path = "std.a", .spans = &S.ended_alone }} },
        // No span (inNewest took spans[len - 1]), and spans that touch.
        .{ .releases = three, .entries = &.{.{ .path = "std.a", .spans = &S.none }} },
        .{ .releases = three, .entries = &.{.{ .path = "std.a", .spans = &S.touching }} },
        // No release (releaseOf took releases.len - 1).
        .{ .releases = &.{}, .entries = &.{} },
        // Out of order, which find's search cannot find.
        .{ .releases = three, .entries = &.{ .{ .path = "std.b", .spans = &S.fine }, .{ .path = "std.a", .spans = &S.fine } } },
        // A re-export of a release there is not.
        .{ .releases = three, .entries = &.{}, .reexports = &.{.{ .release = 3, .container = "std.os" }} },
    };
    for (bad) |table| {
        var plain: Writer.Allocating = .init(std.testing.allocator);
        defer plain.deinit();
        try encode(&plain.writer, table);
        try std.testing.expectError(error.NotAHistory, decode(arena, plain.written()));
    }
    var plain: Writer.Allocating = .init(std.testing.allocator);
    defer plain.deinit();
    try encode(&plain.writer, .{ .releases = three, .entries = &.{.{ .path = "std.a", .spans = &S.fine }} });
    _ = try decode(arena, plain.written());
}

/// What the embedded table may take of the binary: it is most of what the
/// history adds. 168 KB on 2026-11-29, for eleven releases, and the
/// release binaries 191 KB to 197 KB larger with it (darwin-arm64 815 KB
/// to 1,012 KB).
const budget = 192 * 1024;

test "the embedded table: under its budget, every release from 0.11.0, and std.mem.split as the releases had it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expect(embedded.len <= budget);
    const table = try load(arena);
    try std.testing.expect(table.releases.len >= 11);
    try std.testing.expectEqualStrings("0.11.0", table.releases[0]);

    // Deprecated from the first release read, a compile error left in its
    // place in 0.14.0, gone in the release after.
    const split = table.find("std.mem.split").?;
    try std.testing.expectEqual(1, split.spans.len);
    const span = split.spans[0];
    try std.testing.expectEqual(0, span.first);
    try std.testing.expectEqual(0, span.since.?);
    try std.testing.expectEqualStrings("std.mem.splitSequence", span.replacement.?);
    try std.testing.expectEqualStrings("0.14.0", table.releases[span.compile_error.?]);
    try std.testing.expectEqualStrings("0.15.1", table.releases[span.last + 1]);

    // A path in every release, never marked, is not held.
    try std.testing.expectEqual(null, table.find("std.mem.eql"));
    for (table.entries[1..], table.entries[0 .. table.entries.len - 1]) |entry, before|
        try std.testing.expectEqual(.gt, std.mem.order(u8, entry.path, before.path));
}

test "the embedded table: a deprecation std took back ends where it did" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const table = try load(arena_state.allocator());
    // 0.16.0 marked it "in favor of containsAtLeastScalar2"; 0.17.0 took
    // that back and dropped the 2.
    const scalar = table.find("std.mem.containsAtLeastScalar").?;
    const span = scalar.spans[scalar.spans.len - 1];
    try std.testing.expectEqualStrings("0.16.0", table.releases[span.since.?]);
    try std.testing.expectEqualStrings("0.17.0", table.releases[span.ended.?]);
    try std.testing.expectEqualStrings("std.mem.containsAtLeastScalar2", span.replacement.?);
}

test "the embedded table: a namespace's other name has what is under it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const table = try load(arena_state.allocator());
    // `std.builtin` is `std.lang` from 0.17.0: OptimizeMode is there
    // throughout, deprecated from then.
    const mode = table.find("std.builtin.OptimizeMode").?;
    try std.testing.expectEqual(1, mode.spans.len);
    try std.testing.expectEqual(0, mode.spans[0].first);
    try std.testing.expectEqual(table.releases.len - 1, mode.spans[0].last);
    try std.testing.expectEqualStrings("0.17.0", table.releases[mode.spans[0].since.?]);
}

test "the overlay: each path one the history has gone with nothing to say, and what it says to use there in the newest release" {
    const test_options = @import("test_options");
    const zig_env = @import("zig_env.zig");
    const Index = @import("index.zig").Index;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const table = try load(arena);
    // A path in every release is not in the table: the installed std
    // says whether it is there.
    const found = try zig_env.find(gpa, arena, io, .{ .zig_exe = test_options.zig_exe });
    var std_dir = try std.Io.Dir.cwd().openDir(io, found.std_dir, .{});
    defer std_dir.close(io);
    var index: Index = .init(gpa, .{ .dir = .{ .io = io, .dir = std_dir } });
    defer index.deinit();
    const root = (try index.addModule("std", "std.zig")).?;

    var ok = true;
    for (overlay, 0..) |said, n| {
        if (n > 0 and std.mem.order(u8, overlay[n - 1].path, said.path) != .lt) {
            std.debug.print("history_overlay.zon: {s} is not after {s}\n", .{ said.path, overlay[n - 1].path });
            ok = false;
        }
        const entry = table.find(said.path) orelse {
            std.debug.print("history_overlay.zon: {s} is not in the history\n", .{said.path});
            ok = false;
            continue;
        };
        const last = entry.spans[entry.spans.len - 1];
        if (last.last == table.releases.len - 1) {
            std.debug.print("history_overlay.zon: {s} is in the newest release: it is not gone\n", .{said.path});
            ok = false;
        }
        // A moved namespace is there for what is under it.
        if (!said.moved) if (last.replacement orelse last.reason) |own| {
            std.debug.print("history_overlay.zon: {s}: the history says {s} of its own, so the entry is not needed\n", .{ said.path, own });
            ok = false;
        };
        if (!std.mem.startsWith(u8, said.use, "std.")) continue;
        const there = if (said.moved) movedThere(table, said.use) else table.inNewest(said.use) or try resolves(&index, root, said.use);
        if (!there) {
            std.debug.print("history_overlay.zon: {s}: the newest release has no {s}\n", .{ said.path, said.use });
            ok = false;
        }
    }
    try std.testing.expect(ok);
    try std.testing.expect(overlay.len >= 60);
}

/// Whether the namespace `use`, which a moved entry names, is younger
/// than the history and in its newest release: so that the table holds
/// all that is under it.
fn movedThere(table: Table, use: []const u8) bool {
    const entry = table.find(use) orelse return false;
    return entry.spans[0].first > 0 and table.inNewest(use);
}

/// Whether `path`, a std path, resolves in the std whose root is `root`.
fn resolves(index: anytype, root: anytype, path: []const u8) !bool {
    var names: [32][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, path["std.".len..], '.');
    while (it.next()) |name| : (n += 1) names[n] = name;
    var out: [32]@import("index.zig").DeclId = undefined;
    return try index.resolve(root, names[0..n], true, &out) == n;
}

test "instead: an entry of its own, and a path under a namespace that moved where the newest release has it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const table = try load(arena_state.allocator());
    const getStdOut = instead(table, "std.io.getStdOut").?;
    try std.testing.expectEqualStrings("std.Io.File.stdout", getStdOut.use);
    try std.testing.expectEqualStrings("", getStdOut.rest);
    // std.fs.File.reader went in 0.16.0 with no word of its own:
    // std.Io.File.reader is where it is now.
    const reader = instead(table, "std.fs.File.reader").?;
    try std.testing.expectEqualStrings("std.Io.File", reader.use);
    try std.testing.expectEqualStrings(".reader", reader.rest);
    try std.testing.expectEqual(null, instead(table, "std.fs.File.nothingLikeThis"));
    try std.testing.expectEqual(null, instead(table, "std.mem.split"));
}
