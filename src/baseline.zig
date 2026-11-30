//! The baseline: the uses of deprecated names a tree had when it took
//! zigdep up, so that a check can fail on what is new and pass over what
//! was there.
//!
//! `deprecated.baseline` holds, for each file, each deprecated name it
//! uses and how many times: counts, not lines, so code that moves does not
//! fail a check, and the file is short enough to read in review. `zigdep
//! --check` reports a name's uses in a file only when there are more than
//! the baseline holds, and says where there are fewer, so that `zigdep
//! --update-baseline` can take the baseline down to what is left.
//!
//! Only deprecated names are held. A file that does not parse, an allow
//! comment that suppresses nothing and a name that is gone are reported
//! whatever the baseline says.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = std.Io.Writer;

const Finding = @import("report.zig").Finding;
const slash = @import("slash.zig");
const walk = @import("walk.zig");
const write = @import("write.zig");

/// The baseline's file, read and written in the current directory.
pub const file_name = "deprecated.baseline";

const heading =
    \\# zigdep's baseline: the uses of deprecated names that were here when it
    \\# was written, by file and name. `zigdep --check` fails on a use it does
    \\# not hold; `zigdep --update-baseline` rewrites it. Tab-separated: file,
    \\# name, uses.
    \\
;

/// How many uses of each name a file has.
const Counts = std.array_hash_map.String(usize);

/// For each file, by its path as zigdep prints it, its counts.
pub const Baseline = struct {
    files: std.array_hash_map.String(Counts) = .empty,

    /// Reads a baseline's text. Returns the number, from 1, of the first
    /// line that is not one of a baseline's, in `bad_line`, with
    /// `error.BadBaseline`. Allocated with `arena`, and keeps `text`.
    pub fn parse(arena: Allocator, text: []const u8, bad_line: *usize) (Allocator.Error || error{BadBaseline})!Baseline {
        var baseline: Baseline = .{};
        var lines = std.mem.splitScalar(u8, text, '\n');
        var number: usize = 0;
        while (lines.next()) |raw| {
            number += 1;
            bad_line.* = number;
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0 or line[0] == '#') continue;
            const entry = try parseLine(line);
            // One written on Windows before paths had `/` there (t39)
            // holds `src\a.zig`: on Windows that is `src/a.zig`.
            const path = if (slash.windows) try slash.dupe(arena, entry.path) else entry.path;
            // Each file and name once: of two counts, neither is the one.
            if (baseline.held(path, entry.item) != 0) return error.BadBaseline;
            try baseline.set(arena, path, entry.item, entry.count);
        }
        return baseline;
    }

    /// A line of a baseline: a file, a name and a count, tabs between.
    fn parseLine(line: []const u8) error{BadBaseline}!struct { path: []const u8, item: []const u8, count: u32 } {
        var fields = std.mem.splitScalar(u8, line, '\t');
        const path = fields.next().?;
        const item = fields.next() orelse return error.BadBaseline;
        // No file zigdep reads, at most maxInt(u32) bytes, has more uses
        // than that, and held to it no sum of counts can overflow.
        const count = std.fmt.parseInt(u32, fields.next() orelse return error.BadBaseline, 10) catch return error.BadBaseline;
        if (fields.next() != null or path.len == 0 or item.len == 0 or count == 0) return error.BadBaseline;
        return .{ .path = path, .item = item, .count = count };
    }

    fn set(baseline: *Baseline, arena: Allocator, path: []const u8, item: []const u8, count: usize) Allocator.Error!void {
        const file = try baseline.files.getOrPut(arena, path);
        if (!file.found_existing) file.value_ptr.* = .empty;
        try file.value_ptr.put(arena, item, count);
    }

    /// How many uses of `item` the baseline holds for the file at `path`.
    pub fn held(baseline: *const Baseline, path: []const u8, item: []const u8) usize {
        const file = baseline.files.getPtr(path) orelse return 0;
        return file.get(item) orelse 0;
    }

    /// Writes the baseline, files and names in order, so that the same
    /// tree gives the same bytes.
    pub fn write(baseline: *const Baseline, arena: Allocator, w: *Writer) (Allocator.Error || Writer.Error)!void {
        try w.writeAll(heading);
        const paths = try arena.dupe([]const u8, baseline.files.keys());
        std.mem.sort([]const u8, paths, {}, lessThan);
        for (paths) |path| {
            const file = baseline.files.getPtr(path).?;
            const items = try arena.dupe([]const u8, file.keys());
            std.mem.sort([]const u8, items, {}, lessThan);
            for (items) |item| {
                const count = file.get(item).?;
                if (count > 0) try w.print("{s}\t{s}\t{d}\n", .{ path, item, count });
            }
        }
    }

    /// A path or a name the file cannot hold, if there is one, and why: one
    /// with a tab or a line break, which split it; a path starting with `#`,
    /// which would be read back as a comment; and one outside the current
    /// directory, where the baseline is read, which no run elsewhere names.
    pub fn unwritable(baseline: *const Baseline) ?Unwritable {
        for (baseline.files.keys(), baseline.files.values()) |path, file| {
            if (pathUnwritable(path)) |why| return .{ .name = path, .why = why };
            for (file.keys()) |item| {
                if (splits(item)) return .{ .name = item, .why = split_why };
            }
        }
        return null;
    }

    /// A name the baseline cannot hold, and why.
    pub const Unwritable = struct { name: []const u8, why: []const u8 };

    const split_why = "has a tab or a line break in it";

    /// Why the baseline cannot hold `path`, if it cannot.
    fn pathUnwritable(path: []const u8) ?[]const u8 {
        if (splits(path)) return split_why;
        if (path[0] == '#') return "starts with #, so would read as a comment";
        if (std.Io.Dir.path.isAbsolute(path) or walk.leaves(path)) return "is outside the current directory, where the baseline is read";
        return null;
    }

    /// Whether `text` would split a line of the baseline.
    fn splits(text: []const u8) bool {
        return std.mem.findAny(u8, text, "\t\r\n") != null;
    }

    /// How many uses it holds, of how many names in how many files.
    pub fn totals(baseline: *const Baseline) struct { uses: u64, entries: usize, files: usize } {
        var uses: u64 = 0;
        var entries: usize = 0;
        var files: usize = 0;
        for (baseline.files.values()) |file| {
            var any = false;
            for (file.values()) |count| {
                if (count == 0) continue;
                uses += count;
                entries += 1;
                any = true;
            }
            files += @intFromBool(any);
        }
        return .{ .uses = uses, .entries = entries, .files = files };
    }
};

/// How many uses of each deprecated name `findings` has. Allocated with
/// `arena`.
fn countHeld(arena: Allocator, findings: []const Finding) Allocator.Error!Counts {
    var counts: Counts = .empty;
    for (findings) |finding| {
        const item = heldItem(finding) orelse continue;
        const entry = try counts.getOrPut(arena, item);
        if (!entry.found_existing) {
            entry.key_ptr.* = try arena.dupe(u8, item);
            entry.value_ptr.* = 0;
        }
        entry.value_ptr.* += 1;
    }
    return counts;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// A name a file uses another number of times than the baseline holds.
pub const Change = struct {
    path: []const u8,
    item: []const u8,
    now: usize,
    held: usize,
};

/// A run's dealings with the baseline: what it holds, what the run found,
/// and what of that is passed over.
pub const Run = struct {
    arena: Allocator,
    mode: Mode,
    /// What the baseline file holds: nothing, for an update with no file.
    held: Baseline = .{},
    /// Whether there was a baseline file: one being written for the
    /// first time takes in all there is.
    existed: bool = false,
    /// What this run found in each file it checked.
    seen: Baseline = .{},
    /// More uses than held, in the order met.
    over: std.ArrayList(Change) = .empty,
    /// The current directory's own path, where the baseline is: a file
    /// named whole under it is held by its path from here.
    here: ?[]const u8 = null,

    /// What a run does with the baseline.
    pub const Mode = enum {
        /// Pass over what the baseline holds.
        check,
        /// Report no deprecated name: the baseline is being written.
        update,
    };

    /// Counts `findings`, a file's, and returns those to report: in an
    /// update, what is not a deprecated name; in a check, those and the
    /// uses of each name the file has more of than the baseline holds,
    /// all of them, since which are the new ones no count can say.
    pub fn take(run: *Run, path: []const u8, findings: []const Finding) Allocator.Error![]const Finding {
        const arena = run.arena;
        const key = try run.keyOf(path);
        const counts = try countHeld(arena, findings);
        try run.seen.files.put(arena, key, counts);

        var kept: std.ArrayList(Finding) = .empty;
        for (findings) |finding| {
            const item = heldItem(finding) orelse {
                try kept.append(arena, finding);
                continue;
            };
            if (run.mode == .update) continue;
            if (counts.get(item).? > run.held.held(key, item)) try kept.append(arena, finding);
        }
        if (run.mode == .check) {
            for (counts.keys(), counts.values()) |item, now| {
                const was = run.held.held(key, item);
                if (now > was) try run.over.append(arena, .{ .path = key, .item = item, .now = now, .held = was });
            }
        }
        return kept.items;
    }

    /// The key the baseline holds the file at `path` by: its path from the
    /// current directory, however it was named, where it is under it.
    fn keyOf(run: *const Run, path: []const u8) Allocator.Error![]const u8 {
        const here = run.here orelse return run.arena.dupe(u8, path);
        return try walk.fromHere(run.arena, here, path) orelse try run.arena.dupe(u8, path);
    }

    /// Takes the file at `path`, which the baseline holds and is gone, as
    /// checked and holding none: an update leaves it out, and a check says
    /// its uses are gone.
    pub fn markGone(run: *Run, path: []const u8) Allocator.Error!void {
        try run.seen.files.put(run.arena, path, .empty);
    }

    /// Keeps of the names `take` found more uses of than held, from the
    /// `from`th on, those `reported` has a use of: a run narrowed to some
    /// lines says nothing of a name it reports no use of.
    pub fn keepOver(run: *Run, from: usize, reported: []const Finding) void {
        var kept = from;
        for (run.over.items[from..]) |change| {
            for (reported) |finding| {
                const item = heldItem(finding) orelse continue;
                if (!std.mem.eql(u8, item, change.item)) continue;
                run.over.items[kept] = change;
                kept += 1;
                break;
            }
        }
        run.over.shrinkRetainingCapacity(kept);
    }

    /// The names with fewer uses than the baseline holds, in the files
    /// this run checked: what an update would take out. Allocated with
    /// the run's arena.
    pub fn fell(run: *const Run) Allocator.Error![]const Change {
        var changes: std.ArrayList(Change) = .empty;
        for (run.held.files.keys(), run.held.files.values()) |path, file| {
            // A file the run did not check is as the baseline left it.
            const seen = run.seen.files.getPtr(path) orelse continue;
            for (file.keys(), file.values()) |item, was| {
                const now = seen.get(item) orelse 0;
                if (now < was) try changes.append(run.arena, .{ .path = path, .item = item, .now = now, .held = was });
            }
        }
        return changes.items;
    }

    /// The names with more uses than the baseline holds, in the files
    /// this run checked: what an update would take in, and a check
    /// fails. Allocated with the run's arena.
    pub fn rose(run: *const Run) Allocator.Error![]const Change {
        var changes: std.ArrayList(Change) = .empty;
        for (run.seen.files.keys(), run.seen.files.values()) |path, file| {
            for (file.keys(), file.values()) |item, now| {
                const was = run.held.held(path, item);
                if (now > was) try changes.append(run.arena, .{ .path = path, .item = item, .now = now, .held = was });
            }
        }
        return changes.items;
    }

    /// The baseline to write after an update: what this run found in the
    /// files it checked, and for a file it did not check, what was held.
    pub fn updated(run: *const Run) Allocator.Error!Baseline {
        var next: Baseline = .{};
        for (run.held.files.keys(), run.held.files.values()) |path, file| {
            if (run.seen.files.contains(path)) continue;
            try next.files.put(run.arena, path, file);
        }
        for (run.seen.files.keys(), run.seen.files.values()) |path, file| {
            if (file.count() > 0) try next.files.put(run.arena, path, file);
        }
        return next;
    }
};

/// The name a baseline counts `finding` under, if it is one a baseline
/// holds: a deprecated name.
fn heldItem(finding: Finding) ?[]const u8 {
    if (finding.kind != .deprecated) return null;
    return finding.item;
}

fn use(item: []const u8, offset: usize) Finding {
    return .{ .offset = offset, .kind = .deprecated, .message = item, .item = item };
}

/// Reads `deprecated.baseline` for a run in `mode`. A check needs one; an
/// update starts from nothing where there is none. Null, having said why,
/// when it cannot be used.
pub fn open(arena: Allocator, io: Io, mode: Run.Mode) !?Run {
    var with: Run = .{ .arena = arena, .mode = mode };
    // Where it is read: a file named whole under here is held by its path
    // from here.
    with.here = std.process.currentPathAlloc(io, arena) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => null,
    };
    const text = Io.Dir.cwd().readFileAlloc(io, file_name, arena, .limited(1 << 26)) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        error.FileNotFound => {
            if (mode == .update) return with;
            std.debug.print("zigdep: no {s} here to check against: zigdep --update-baseline <paths> writes it\n", .{file_name});
            return null;
        },
        else => {
            std.debug.print("zigdep: {s}: {t}\n", .{ file_name, err });
            return null;
        },
    };
    var bad_line: usize = 0;
    with.held = Baseline.parse(arena, text, &bad_line) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.BadBaseline => {
            // What it held cannot be read, so an update takes in all
            // there is, as it does where there is none.
            if (mode == .update) {
                std.debug.print("zigdep: {s}:{d}: not a line of a baseline, so it is written anew from what is found\n", .{ file_name, bad_line });
                return with;
            }
            std.debug.print("zigdep: {s}:{d}: not a line of a baseline, which is a file, a name and a count with tabs between: zigdep --update-baseline writes it anew\n", .{ file_name, bad_line });
            return null;
        },
    };
    with.existed = true;
    return with;
}

/// Marks the files `with` holds that this run did not check and that are
/// not there any more: their uses went with them. An update leaves them
/// out, so that a new file by the name does not take their count over,
/// and a check says they are gone.
fn markGoneHeld(io: Io, with: *Run) !void {
    for (with.held.files.keys()) |path| {
        if (with.seen.files.contains(path)) continue;
        Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
            error.Canceled => |e| return e,
            error.FileNotFound => try with.markGone(path),
            // There, as far as can be told: kept.
            else => {},
        };
    }
}

/// How many of the names with fewer uses than held are said one by one.
const fell_shown = 20;

/// How a run's dealings with the baseline ended.
pub const Closed = enum {
    done,
    /// An update that would have held more uses than it did, not
    /// written: there are uses to fix, as there are after a finding.
    refused,
    /// An update that could not be written.
    unwritten,
};

/// Ends a run's dealings with the baseline: after a check, says on
/// stderr where there are more uses than it holds, and where fewer
/// (unless the run was `narrowed` and did not see all a file has); after
/// an update, writes it unless it would rise without `raise`. Says why
/// when it does not write it.
pub fn close(io: Io, with: *Run, narrowed: bool, raise: bool) !Closed {
    try markGoneHeld(io, with);
    if (with.mode == .update) {
        if (try refusedRise(with, raise)) return .refused;
        return if (try writeHeld(io, with)) .done else .unwritten;
    }
    for (with.over.items) |change| {
        std.debug.print("zigdep: {s}: {d} use{s} of {s}, and {s} holds {d}\n", .{
            change.path, change.now, if (change.now == 1) "" else "s", change.item, file_name, change.held,
        });
    }
    // Narrowed, the run did not see all a file has.
    if (narrowed) return .done;
    const fell = try with.fell();
    if (fell.len == 0) return .done;
    var gone: u64 = 0;
    for (fell, 0..) |change, i| {
        gone += change.held - change.now;
        if (i < fell_shown) std.debug.print("zigdep: {s}: {d} use{s} of {s} now, and {s} holds {d}\n", .{
            change.path, change.now, if (change.now == 1) "" else "s", change.item, file_name, change.held,
        });
    }
    if (fell.len > fell_shown) std.debug.print("zigdep: and {d} more like these\n", .{fell.len - fell_shown});
    std.debug.print("zigdep: {s} holds {d} use{s} that {s} gone: zigdep --update-baseline takes it down to what is left\n", .{
        file_name, gone, if (gone == 1) "" else "s", if (gone == 1) "is" else "are",
    });
    return .done;
}

/// Whether an update is refused, having said why: a baseline that is
/// there is only taken down, so one that would hold more uses of a name
/// in a file than it does is not written, unless `--raise` lets them in.
fn refusedRise(with: *const Run, raise: bool) !bool {
    if (!with.existed or raise) return false;
    const rose = try with.rose();
    if (rose.len == 0) return false;
    var more: u64 = 0;
    for (rose, 0..) |change, i| {
        more += change.now - change.held;
        if (i < fell_shown) std.debug.print("zigdep: {s}: {d} use{s} of {s}, and {s} holds {d}\n", .{
            change.path, change.now, if (change.now == 1) "" else "s", change.item, file_name, change.held,
        });
    }
    if (rose.len > fell_shown) std.debug.print("zigdep: and {d} more like these\n", .{rose.len - fell_shown});
    std.debug.print("zigdep: {s} is not written: it would hold {d} more use{s} than it does. Fix what was added, or let it in with --update-baseline --raise\n", .{
        file_name, more, if (more == 1) "" else "s",
    });
    return true;
}

/// Writes the baseline an update gives, and says what it holds. Returns
/// false, having said why, if it could not be written.
fn writeHeld(io: Io, with: *Run) !bool {
    const arena = with.arena;
    const next = try with.updated();
    if (next.unwritable()) |bad| {
        std.debug.print("zigdep: {s} is not written: it cannot hold '{s}', which {s}: leave it out with --exclude, or rename it\n", .{ file_name, bad.name, bad.why });
        return false;
    }
    var text: Io.Writer.Allocating = .init(arena);
    try next.write(arena, &text.writer);
    // Whole or not at all: a baseline cut short by a full disk would read,
    // and fail the next check on every use it lost.
    write.replaceFile(io, file_name, text.written()) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => {
            std.debug.print("zigdep: {s}: {t}\n", .{ file_name, err });
            return false;
        },
    };
    const totals = next.totals();
    std.debug.print("zigdep: wrote {s}: {d} use{s} of deprecated names in {d} file{s}\n", .{
        file_name, totals.uses, if (totals.uses == 1) "" else "s", totals.files, if (totals.files == 1) "" else "s",
    });
    return true;
}

test "parse and write: the same bytes back, in order whatever order they were in" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bad: usize = 0;
    const baseline = try Baseline.parse(arena, "src/b.zig\tstd.mem.indexOf\t2\r\n# a comment\n\nsrc/a.zig\tstd.fmt.allocPrint\t7\nsrc/a.zig\t@intFromEnum\t1\n", &bad);
    try std.testing.expectEqual(2, baseline.held("src/b.zig", "std.mem.indexOf"));
    try std.testing.expectEqual(0, baseline.held("src/b.zig", "std.mem.find"));
    try std.testing.expectEqual(0, baseline.held("src/c.zig", "std.mem.indexOf"));
    const totals = baseline.totals();
    try std.testing.expectEqual(10, totals.uses);
    try std.testing.expectEqual(3, totals.entries);
    try std.testing.expectEqual(2, totals.files);

    var out: Writer.Allocating = .init(arena);
    try baseline.write(arena, &out.writer);
    try std.testing.expectEqualStrings(heading ++ "src/a.zig\t@intFromEnum\t1\nsrc/a.zig\tstd.fmt.allocPrint\t7\nsrc/b.zig\tstd.mem.indexOf\t2\n", out.written());
    const again = try Baseline.parse(arena, out.written(), &bad);
    var second: Writer.Allocating = .init(arena);
    try again.write(arena, &second.writer);
    try std.testing.expectEqualStrings(out.written(), second.written());
}

test "parse: a path written with \\ is held with / on Windows, and is a name of its own elsewhere" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bad: usize = 0;
    const baseline = try Baseline.parse(arena, "src\\lib\\a.zig\tstd.mem.indexOf\t2\n", &bad);
    try std.testing.expectEqual(@as(usize, if (slash.windows) 2 else 0), baseline.held("src/lib/a.zig", "std.mem.indexOf"));
    try std.testing.expectEqual(@as(usize, if (slash.windows) 0 else 2), baseline.held("src\\lib\\a.zig", "std.mem.indexOf"));
}

test "parse: a line that is not a baseline's is named" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "# ok\nsrc/a.zig\tstd.mem.indexOf\n",
        "# ok\nsrc/a.zig std.mem.indexOf 2\n",
        "# ok\nsrc/a.zig\tstd.mem.indexOf\ttwo\n",
        "# ok\nsrc/a.zig\tstd.mem.indexOf\t2\textra\n",
        "# ok\nsrc/a.zig\tstd.mem.indexOf\t0\n",
        "# ok\n\tstd.mem.indexOf\t1\n",
        // More than any file read can have.
        "# ok\nsrc/a.zig\tstd.mem.indexOf\t4294967296\n",
        // A file and name twice.
        "src/a.zig\tstd.mem.indexOf\t1\nsrc/a.zig\tstd.mem.indexOf\t2\n",
    }) |text| {
        var bad: usize = 0;
        try std.testing.expectError(error.BadBaseline, Baseline.parse(arena, text, &bad));
        try std.testing.expectEqual(2, bad);
    }
}

/// Reads `text`, takes a file's findings in an update and writes what it
/// gives, every allocation from `gpa`, for `checkAllAllocationFailures`.
fn readAndUpdate(gpa: Allocator, text: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bad: usize = 0;
    var run: Run = .{ .arena = arena, .mode = .update, .held = try Baseline.parse(arena, text, &bad), .existed = true };
    _ = try run.take("a.zig", &.{ use("std.old", 1), use("std.new", 2) });
    try run.markGone("gone.zig");
    var out: Writer.Allocating = .init(arena);
    (try run.updated()).write(arena, &out.writer) catch |err| switch (err) {
        // An Allocating writer says OutOfMemory so.
        error.WriteFailed => return error.OutOfMemory,
        else => |e| return e,
    };
}

test "parse, take, updated and write: no allocation that fails leaves memory behind" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, readAndUpdate, .{"a.zig\tstd.old\t3\ngone.zig\tstd.old\t1\nb.zig\tstd.old\t2\n"});
}

test "parse and totals: the largest counts it takes add up" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bad: usize = 0;
    const baseline = try Baseline.parse(arena, "a.zig\tstd.old\t4294967295\nb.zig\tstd.old\t4294967295\n", &bad);
    try std.testing.expectEqual(2 * @as(u64, std.math.maxInt(u32)), baseline.totals().uses);
}

test "unwritable: a path or name the form cannot hold" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "t\tab.zig", "std.old" },
        .{ "a\nb.zig", "std.old" },
        .{ "#hash.zig", "std.old" },
        .{ "../out.zig", "std.old" },
        .{ "/abs/a.zig", "std.old" },
        .{ "ok.zig", "x (tab\t.zig)" },
    }) |pair| {
        var baseline: Baseline = .{};
        try baseline.set(arena, "fine.zig", "std.old", 1);
        try baseline.set(arena, pair[0], pair[1], 1);
        try std.testing.expectEqualStrings(if (std.mem.eql(u8, pair[0], "ok.zig")) pair[1] else pair[0], baseline.unwritable().?.name);
    }
    var fine: Baseline = .{};
    try fine.set(arena, "src/a b.zig", "std.old", 1);
    try std.testing.expectEqual(null, fine.unwritable());
}

test "Run.take: a check passes over what is held, and reports every use of a name there is more of" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bad: usize = 0;
    var run: Run = .{ .arena = arena, .mode = .check, .held = try Baseline.parse(arena, "a.zig\tstd.old\t2\na.zig\tstd.gone\t3\nb.zig\tstd.old\t1\nc.zig\tstd.old\t4\n", &bad) };

    const allow: Finding = .{ .offset = 9, .kind = .allow, .message = "names no rule" };
    // As many as held, more than held, one not held at all, and what no
    // baseline holds.
    const kept = try run.take("a.zig", &.{ use("std.old", 1), use("std.new", 2), use("std.gone", 3), use("std.gone", 4), use("std.gone", 5), use("std.gone", 6), use("std.old", 7), allow });
    try std.testing.expectEqual(6, kept.len);
    try std.testing.expectEqualStrings("std.new", kept[0].item.?);
    try std.testing.expectEqual(3, kept[1].offset);
    try std.testing.expectEqual(6, kept[4].offset);
    try std.testing.expectEqual(.allow, kept[5].kind);
    try std.testing.expectEqual(2, run.over.items.len);
    try std.testing.expectEqualStrings("std.new", run.over.items[0].item);
    try std.testing.expectEqual(1, run.over.items[0].now);
    try std.testing.expectEqual(0, run.over.items[0].held);
    try std.testing.expectEqualStrings("std.gone", run.over.items[1].item);
    try std.testing.expectEqual(4, run.over.items[1].now);
    try std.testing.expectEqual(3, run.over.items[1].held);

    // A file with none left, and one the run does not check.
    try std.testing.expectEqual(0, (try run.take("b.zig", &.{})).len);
    const fell = try run.fell();
    try std.testing.expectEqual(1, fell.len);
    try std.testing.expectEqualStrings("b.zig", fell[0].path);
    try std.testing.expectEqual(0, fell[0].now);
    try std.testing.expectEqual(1, fell[0].held);
}

test "Run.keepOver: a name over what is held stays said only if one of its uses is reported" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bad: usize = 0;
    var run: Run = .{ .arena = arena, .mode = .check, .held = try Baseline.parse(arena, "a.zig\tstd.old\t1\n", &bad) };
    _ = try run.take("z.zig", &.{use("std.old", 1)});
    const from = run.over.items.len;
    _ = try run.take("a.zig", &.{ use("std.old", 1), use("std.old", 2), use("std.new", 3) });
    try std.testing.expectEqual(3, run.over.items.len);
    run.keepOver(from, &.{use("std.new", 3)});
    // z.zig's, from before, is not touched.
    try std.testing.expectEqual(2, run.over.items.len);
    try std.testing.expectEqualStrings("z.zig", run.over.items[0].path);
    try std.testing.expectEqualStrings("std.new", run.over.items[1].item);
}

test "Run.take and updated: an update reports no deprecated name, and writes what is there now" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bad: usize = 0;
    var run: Run = .{ .arena = arena, .mode = .update, .held = try Baseline.parse(arena, "a.zig\tstd.old\t5\nb.zig\tstd.old\t1\nc.zig\tstd.old\t4\n", &bad) };
    const allow: Finding = .{ .offset = 9, .kind = .allow, .message = "names no rule" };
    const kept = try run.take("a.zig", &.{ use("std.old", 1), use("std.new", 2), allow, use("std.old", 3) });
    try std.testing.expectEqual(1, kept.len);
    try std.testing.expectEqual(.allow, kept[0].kind);
    _ = try run.take("b.zig", &.{});
    try std.testing.expectEqual(0, run.over.items.len);
    // What the update would take in that was not held.
    const rose = try run.rose();
    try std.testing.expectEqual(1, rose.len);
    try std.testing.expectEqualStrings("std.new", rose[0].item);
    try std.testing.expectEqual(1, rose[0].now);
    try std.testing.expectEqual(0, rose[0].held);

    var out: Writer.Allocating = .init(arena);
    try (try run.updated()).write(arena, &out.writer);
    // a.zig as it is now, b.zig gone from it, c.zig, not checked, as held.
    try std.testing.expectEqualStrings(heading ++ "a.zig\tstd.new\t1\na.zig\tstd.old\t2\nc.zig\tstd.old\t4\n", out.written());
}
