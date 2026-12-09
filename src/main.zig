//! The `zigdep` command: reports uses of names the Zig in use has
//! deprecated or removed, with what to use in their place.

const std = @import("std");
const Io = std.Io;

const build_options = @import("build_options");
const test_options = @import("test_options");
const baseline = @import("baseline.zig");
const check = @import("check.zig");
const cli = @import("cli.zig");
const diff = @import("diff.zig");
const fix = @import("fix.zig");
const history = @import("history.zig");
const judge = @import("judge.zig");
const Index = @import("index.zig").Index;
const query = @import("query.zig");
const report = @import("report.zig");
const skill = @import("skill.zig");
const slash = @import("slash.zig");
const walk = @import("walk.zig");
const World = @import("world.zig").World;
const write = @import("write.zig");
const zig_env = @import("zig_env.zig");

/// `Ast` offsets are 32-bit.
const max_source_bytes = std.math.maxInt(u32);

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;

    // Streaming: a positional writer writes a file stdout is redirected to
    // from byte 0, over what it held and under what is written after.
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer: Io.File.Writer = .initStreaming(.stdout(), io, &stdout_buffer);
    const out = &stdout_writer.interface;

    const all = try init.minimal.args.toSlice(arena);
    // Run with no argv at all, there is no name to step past.
    const args = all[@min(1, all.len)..];
    const command = try cli.parseArgs(arena, args);
    const from: cli.From = switch (command) {
        .run => |run| .{ .zig_exe = run.zig_exe, .zig_lib_dir = run.zig_lib_dir },
        .ask => |ask| .{ .zig_exe = ask.zig_exe, .zig_lib_dir = ask.zig_lib_dir },
        .skill => |what| return printSkill(arena, io, out, what),
        else => return answer(out, command),
    };

    const cwd = Io.Dir.cwd();
    const listed: Listed = switch (command) {
        .run => |run| try listTargets(arena, io, run) orelse return 2,
        else => .{},
    };
    var unreadable = listed.unreadable;

    const found = try judge.stdDir(gpa, arena, io, .{
        .lib_dir = from.zig_lib_dir,
        .environment_lib_dir = init.environ_map.get("ZIG_LIB_DIR"),
        .zig_exe = from.zig_exe,
    }, command == .run) orelse return 2;
    const std_path = found.std_dir;
    const source = try judge.stdSource(io, found) orelse return 2;
    defer if (source == .dir) source.dir.dir.close(io);
    var index: Index = .init(gpa, source);
    defer index.deinit();
    // What a checked file imports by path is read from where it is.
    index.project = .{ .io = io, .dir = cwd };
    // The `builtin` module is the compiler's to write: the zig that said
    // where std is, or one named. A std named by its directory alone has
    // no zig known to match it, and `builtin` is then not read.
    const zig_exe: ?[]const u8 = from.zig_exe orelse if (found.how == .zig) "zig" else null;
    var world = try World.init(arena, &index, if (zig_exe) |exe| .{ .gpa = gpa, .io = io, .zig_exe = exe } else null) orelse {
        std.debug.print("zigdep: {s}: no std.zig there that parses, so it is not a standard library this zigdep can read\n", .{std_path});
        return 2;
    };
    if (found.version) |version| world.zig_version = check.parseVersion(version);

    const run = switch (command) {
        .run => |run| run,
        .ask => |ask| {
            const fine = try answerAsk(arena, &world, .{ .version = found.version, .std_dir = std_path }, ask, out);
            try out.flush();
            return @intFromBool(!fine);
        },
        else => unreachable,
    };
    if (!try judge.against(arena, io, &world, run, found)) return 2;
    if (try checkFiles(gpa, io, listed.targets, &world, run, found, out)) unreadable = true;
    return if (unreadable) 2 else @intFromBool(world.reported > 0);
}

/// A file to check, and with `--diff` the lines of it the change touched.
const Target = struct {
    path: []const u8,
    /// Null for every line.
    changed: ?diff.Lines.Some = null,
};

/// What a run's paths name to check.
const Listed = struct {
    targets: []const Target = &.{},
    /// A path could not be read, or holds nothing to check.
    unreadable: bool = false,
};

/// Lists what the paths of `run` name, as `collect` does: with `--diff`,
/// only the files the change touched, each with its lines. Null, having
/// said why, when git cannot say what changed.
fn listTargets(arena: std.mem.Allocator, io: Io, run: cli.Run) !?Listed {
    var files: std.ArrayList([]const u8) = .empty;
    const unreadable = try collect(arena, io, Io.Dir.cwd(), run, &files);
    const targets = try arena.alloc(Target, files.items.len);
    const ref = run.diff orelse {
        for (files.items, targets) |path, *target| target.* = .{ .path = path };
        return .{ .targets = targets, .unreadable = unreadable };
    };
    const changes = try diff.since(arena, io, ref, files.items) orelse return null;
    var kept: usize = 0;
    for (files.items) |path| {
        const lines = try changes.of(arena, io, path) orelse continue;
        targets[kept] = .{ .path = path, .changed = switch (lines) {
            .all => null,
            .some => |some| some,
        } };
        kept += 1;
    }
    return .{ .targets = targets[0..kept], .unreadable = unreadable };
}

/// Checks `targets` as `run` asks and writes what is found to `out`. Says
/// of each file that cannot be read, and returns whether there was one.
fn checkFiles(gpa: std.mem.Allocator, io: Io, targets: []const Target, world: *World, run: cli.Run, found: zig_env.Found, out: *Io.Writer) !bool {
    var unreadable = false;
    var reports: report.Out = .init(out, run.format);
    reports.zig = judge.judgedName(world, found);
    // A dry run prints what would change, and no reports.
    const reporting = !run.dry_run;
    if (reporting) try reports.begin();
    var checked: usize = 0;
    var mended: Mended = .{};
    var run_arena: std.heap.ArenaAllocator = .init(gpa);
    defer run_arena.deinit();
    var held: ?baseline.Run = null;
    var only = run.only;
    if (run.check or run.update_baseline) {
        held = try baseline.open(run_arena.allocator(), io, if (run.check) .check else .update) orelse return true;
        only.baseline = &held.?;
    }
    const checking: Checking = .{ .gpa = gpa, .io = io, .world = world, .run = run, .out = out, .reports = if (reporting) &reports else null, .mended = &mended };
    for (targets) |target| {
        if (try checking.file(target, only)) {
            checked += 1;
        } else unreadable = true;
    }
    if (reporting) try reports.end();
    try out.flush();
    if (run.fix) mended.say(run.dry_run);
    const closed = if (held) |*with| try closeHeld(io, with, run, world) else true;
    if (run.summary) summarize(checked, run.diff, world, found, reports.tally);
    return unreadable or mended.failed or !closed;
}

/// What checking each file of a run takes: the same for all of them.
const Checking = struct {
    gpa: std.mem.Allocator,
    io: Io,
    world: *World,
    run: cli.Run,
    /// Where a dry run's diff goes.
    out: *Io.Writer,
    /// Where reports go; none for a dry run.
    reports: ?*report.Out,
    mended: *Mended,

    /// Checks the file `target` names, after making `--fix`'s rewrites in
    /// it when the run has them, and writes what is found to the reports
    /// when there are. Returns false, having said why, if the file cannot
    /// be read.
    fn file(c: Checking, target: Target, only_run: check.Only) !bool {
        const read = try readSource(c.gpa, c.io, Io.Dir.cwd(), target.path) orelse return false;
        defer c.gpa.free(read);
        var arena_state: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var only = only_run;
        if (target.changed) |some| only.changed = try diff.spans(arena, read, some);
        c.world.checked_path = target.path;
        defer c.world.checked_path = null;
        // What is checked: the file, or with --fix what it becomes.
        const source = if (c.run.fix) try c.mend(arena, target.path, read, &only) else read;
        if (c.reports) |to| c.world.reported += try check.checkSource(c.gpa, target.path, source, c.world, only, to);
        return true;
    }

    /// Makes the rewrites `--fix` makes in the file at `path`, whose text is
    /// `source`, among what `only` takes: writes the file, or for a dry run
    /// its diff to `out`. Returns the text the file has after, `source`
    /// itself when nothing was written, and moves `only.changed` to go with
    /// it.
    fn mend(c: Checking, arena: std.mem.Allocator, path: []const u8, source: [:0]const u8, only: *check.Only) ![:0]const u8 {
        const mended = c.mended;
        const fixed = check.fixSource(c.gpa, arena, source, c.world, only.*) catch |err| switch (err) {
            error.FixDidNotHold => {
                std.debug.print("zigdep: {s}: a rewrite did not hold when its result was checked, so the file is left as it was\n", .{path});
                mended.failed = true;
                return source;
            },
            else => |e| return e,
        };
        for (std.enums.values(report.Finding.Left)) |left| mended.left.getPtr(left).* += fixed.left.get(left);
        const rewritten = fixed.source orelse return source;
        // Written over, a link would become a file holding the rewrite, and
        // what it points to would be left as it was. A dry run says the same,
        // so that it shows what a run would do.
        if (try write.isSymlink(c.io, path)) {
            std.debug.print("zigdep: {s}: a symlink, so not rewritten: --fix rewrites regular files only, so name the file it points to\n", .{path});
            mended.failed = true;
            return source;
        }
        if (c.run.dry_run) {
            try fix.writeDiff(arena, c.out, path, source, rewritten);
        } else write.replaceFile(c.io, path, rewritten) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => {
                std.debug.print("zigdep: {s}: {t}: not rewritten\n", .{ path, err });
                mended.failed = true;
                return source;
            },
        };
        mended.rewritten += fixed.rewritten;
        mended.files += 1;
        if (c.run.dry_run) return source;
        only.changed = fixed.changed;
        return rewritten;
    }
};

/// The text of the file at `path`. Null, having said why, if it cannot be
/// read.
fn readSource(gpa: std.mem.Allocator, io: Io, cwd: Io.Dir, path: []const u8) !?[:0]u8 {
    return cwd.readFileAllocOptions(io, path, gpa, .limited(max_source_bytes), .of(u8), 0) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => {
            std.debug.print("zigdep: {s}: {t}\n", .{ path, err });
            return null;
        },
    };
}

/// Ends the run's dealings with the baseline `with` (baseline.close),
/// and returns false when it could not be written. A refused update
/// counts as a finding: there are uses to fix.
fn closeHeld(io: Io, with: *baseline.Run, run: cli.Run, world: *World) !bool {
    // Narrowed, the run did not see all a file has.
    const narrowed = run.only.prefix != null or run.only.removed_by != null;
    switch (try baseline.close(io, with, narrowed, run.raise)) {
        .done => return true,
        .refused => {
            world.reported += 1;
            return true;
        },
        .unwritten => return false,
    }
}

/// What `--fix` did over a run.
const Mended = struct {
    rewritten: usize = 0,
    files: usize = 0,
    left: std.EnumArray(report.Finding.Left, usize) = .initFill(0),
    /// A file's rewrite did not hold, or could not be written.
    failed: bool = false,

    /// One line on stderr: how many uses were rewritten, and how many
    /// were left for a person, by why.
    fn say(mended: Mended, dry_run: bool) void {
        std.debug.print("zigdep: {s} {d} use{s} in {d} file{s}", .{
            if (dry_run) "would rewrite" else "rewrote",
            mended.rewritten,
            if (mended.rewritten == 1) "" else "s",
            mended.files,
            if (mended.files == 1) "" else "s",
        });
        var total: usize = 0;
        for (mended.left.values) |n| total += n;
        if (total > 0) {
            std.debug.print(", left {d} (", .{total});
            var separator: []const u8 = "";
            for (std.enums.values(report.Finding.Left)) |left| {
                const n = mended.left.get(left);
                if (n == 0) continue;
                std.debug.print("{s}{s} {d}", .{ separator, left.text(), n });
                separator = ", ";
            }
            std.debug.print(")", .{});
        }
        std.debug.print("\n", .{});
    }
};

/// Lists what the paths of `run` name into `files`, sorted, each file
/// once. Says of each path that cannot be read, or names nothing to
/// check, and returns whether there was one.
fn collect(arena: std.mem.Allocator, io: Io, cwd: Io.Dir, run: cli.Run, files: *std.ArrayList([]const u8)) std.mem.Allocator.Error!bool {
    var unreadable = false;
    // The current directory's own path, asked once a path leaves it.
    var here: ?[]const u8 = null;
    for (run.paths) |given| {
        const before = files.items.len;
        const arg = try nameFor(arena, io, &here, given);
        walk.collect(arena, io, cwd, arg, run.excludes, files) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => {
                std.debug.print("zigdep: {s}: {t}\n", .{ arg, err });
                unreadable = true;
                continue;
            },
        };
        // Checking nothing would read exactly like a clean run.
        if (files.items.len == before) {
            std.debug.print("zigdep: {s}: no .zig file to check (hidden files and directories, symlinks, zig-out, zig-pkg and excluded paths are skipped)\n", .{arg});
            unreadable = true;
        }
    }
    walk.sortUnique(files);
    return unreadable;
}

/// `given` as zigdep names it: a path that leaves the current directory
/// and comes back into it from there (`../sub/a.zig` from `sub`) as the
/// path from here (`a.zig`), so one file has one name, checked once and
/// held once in a baseline. `here` is the current directory's path,
/// asked the first time it is needed.
fn nameFor(arena: std.mem.Allocator, io: Io, here: *?[]const u8, given: []const u8) std.mem.Allocator.Error![]const u8 {
    if (!walk.leaves(try slash.resolve(arena, &.{given}))) return given;
    if (here.* == null) here.* = std.process.currentPathAlloc(io, arena) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return given,
    };
    return try walk.fromHere(arena, here.*.?, given) orelse given;
}

/// Answers `zigdep explain` and `zigdep list`. Returns whether every name
/// explained is one to write.
fn answerAsk(arena: std.mem.Allocator, world: *World, zig: query.Zig, ask: cli.Ask, out: *Io.Writer) !bool {
    // Read the first time a name is one it could hold.
    var table: ?history.Table = null;
    switch (ask.what) {
        .list => |prefix| {
            const listed = try query.list(arena, world, prefix, ask.format, out);
            const name = prefix orelse return true;
            if (listed > 0) return true;
            // Nothing deprecated under it, as nothing is under a name that
            // is gone or never was: say which, as explain does, and fail
            // as it does for a name not to write.
            var said: Io.Writer.Allocating = .init(arena);
            const fine = try explainName(arena, world, zig, name, &table, &said.writer);
            const text = if (fine) try arena.print("{s}: nothing under it is deprecated in {f}\n", .{ name, zig }) else said.written();
            // Beside the JSON or the table, which stay what they are.
            if (ask.format == .text) try out.writeAll(text) else std.debug.print("{s}", .{text});
            return fine;
        },
        .explain => |names| {
            var fine = true;
            for (names) |name| {
                if (!try explainName(arena, world, zig, name, &table, out)) fine = false;
            }
            return fine;
        },
    }
}

/// What `zigdep explain` says of `name`, and of a std path its history,
/// read into `table` the first time. Returns whether it is one to write.
fn explainName(arena: std.mem.Allocator, world: *World, zig: query.Zig, name: []const u8, table: *?history.Table, out: *Io.Writer) !bool {
    const fine = try query.explain(arena, world, zig, name, out);
    if (!std.mem.startsWith(u8, name, "std.")) return fine;
    if (table.* == null) table.* = history.load(arena) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        // A build with a broken table says nothing of history.
        error.NotAHistory => return fine,
    };
    _ = try history.describe(out, table.*.?, name);
    return fine;
}

/// What `--summary` says: how much was checked, and with `--diff` since
/// what, against which Zig, and what was reported. A clean run against the
/// wrong Zig means nothing, so it says which.
fn summarize(checked: usize, since: ?[]const u8, world: *const World, found: zig_env.Found, tally: report.Tally) void {
    std.debug.print("zigdep: checked {d} file{s} ", .{ checked, if (checked == 1) "" else "s" });
    if (since) |ref| std.debug.print("changed since {s} ", .{ref});
    std.debug.print("against ", .{});
    judge.writeAgainst(world, found);
    std.debug.print(", {f}", .{tally});
    // Names declared in them are not checked, and nothing else says so.
    const unparsed = world.index.unparsed;
    if (unparsed > 0) std.debug.print("; {d} file{s} of the std read did not parse, so the names in {s} are not checked", .{
        unparsed, if (unparsed == 1) "" else "s", if (unparsed == 1) "it" else "them",
    });
    std.debug.print("\n", .{});
}

/// A command that is not a run: the usage, the version, or why the command
/// line cannot be run. Returns the exit status.
fn answer(out: *Io.Writer, command: cli.Command) !u8 {
    switch (command) {
        .run, .ask, .skill => unreachable,
        .help => try out.writeAll(cli.usage),
        .version => try out.print("zigdep {s}\n", .{build_options.version}),
        .usage_error => |message| {
            if (message.len > 0) std.debug.print("zigdep: {s}\n\n", .{message});
            std.debug.print("{s}", .{cli.usage});
            return 2;
        },
    }
    try out.flush();
    return 0;
}

/// `zigdep skill`: prints what of the guide was asked for, or installs
/// the stub that hands over to it. Returns the exit status.
fn printSkill(arena: std.mem.Allocator, io: Io, out: *Io.Writer, what: cli.Skill) !u8 {
    switch (what) {
        .short => for (skill.short) |piece| try out.writeAll(piece),
        .all => try out.writeAll(skill.text),
        .topics => |names| for (names, 0..) |name, i| {
            if (i > 0) try out.writeByte('\n');
            try out.print("{s}\n", .{std.mem.trimEnd(u8, skill.partOf(name).?, "\n")});
        },
        .install => |dir| {
            const path = skill.install(arena, io, dir) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |e| return e,
                else => {
                    std.debug.print("zigdep: {s}: {t}\n", .{ dir, err });
                    return 2;
                },
            };
            try out.print("wrote {s}\n", .{path});
        },
    }
    try out.flush();
    return 0;
}

/// What one run of zigdep in `dir` did.
const Ran = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,

    fn deinit(ran: Ran, gpa: std.mem.Allocator) void {
        gpa.free(ran.stdout);
        gpa.free(ran.stderr);
    }
};

/// Runs the zigdep the build made, with `args`, in `dir`, reading the std
/// of the zig that built it.
fn runIn(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, args: []const []const u8) !Ran {
    const with_zig = try std.mem.concat(gpa, []const u8, &.{ args, &.{ "--zig-exe", test_options.zig_exe } });
    defer gpa.free(with_zig);
    return runAsGiven(gpa, io, dir, with_zig);
}

/// Runs the zigdep the build made, with `args` and no more, in `dir`.
fn runAsGiven(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, args: []const []const u8) !Ran {
    return runWith(gpa, io, dir, args, null);
}

/// Runs the zigdep the build made, with `args` and no more, in `dir`, in
/// `environment` or this one.
fn runWith(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, args: []const []const u8, environment: ?*const std.process.Environ.Map) !Ran {
    const exe = try Io.Dir.cwd().realPathFileAlloc(io, test_options.zigdep_exe, gpa);
    defer gpa.free(exe);
    const argv = try std.mem.concat(gpa, []const u8, &.{ &.{exe}, args });
    defer gpa.free(argv);
    const result = try std.process.run(gpa, io, .{ .argv = argv, .cwd = .{ .dir = dir }, .environ_map = environment });
    return .{ .term = result.term, .stdout = result.stdout, .stderr = result.stderr };
}

/// Runs git in `dir` for a test, with what a commit needs set whatever
/// this machine's settings are.
fn gitIn(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, args: []const []const u8) !void {
    const settings = [_][]const u8{ "git", "-c", "user.name=zigdep", "-c", "user.email=zigdep@example.invalid", "-c", "commit.gpgsign=false", "-c", "core.autocrlf=false" };
    const argv = try std.mem.concat(gpa, []const u8, &.{ &settings, args });
    defer gpa.free(argv);
    const result = try std.process.run(gpa, io, .{ .argv = argv, .cwd = .{ .dir = dir } });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) std.debug.print("git {s}: {s}\n", .{ args[0], result.stderr });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
}

/// A git repository in `dir` with what is there committed.
fn commitAll(gpa: std.mem.Allocator, io: Io, dir: Io.Dir) !void {
    try gitIn(gpa, io, dir, &.{ "add", "-A" });
    try gitIn(gpa, io, dir, &.{ "commit", "-q", "--no-verify", "-m", "zigdep test" });
}

test "a clean tree prints nothing and exits 0" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.zig", .data = "fn f() void {}\n" });

    const ran = try runIn(gpa, io, tmp.dir, &.{"src"});
    defer ran.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, ran.term);
    try std.testing.expectEqualStrings("", ran.stdout);
    try std.testing.expectEqualStrings("", ran.stderr);
}

test "a chain of 50,000 names, as generated code has: no crash, and what is at its end found" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const n = 50_000;
    var text: Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    const w = &text.writer;

    // Through a file of the project: its aliases, to a typed value.
    try w.print("const S = struct {{ x: u8 = 0 }};\npub const a0 = a1;\n", .{});
    for (1..n) |i| try w.print("const a{d} = a{d};\n", .{ i, i + 1 });
    try w.print("const a{d}: S = .{{}};\n", .{n});
    try tmp.dir.writeFile(io, .{ .sub_path = "b.zig", .data = text.written() });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "const b = @import(\"b.zig\");\npub fn f() u8 {\n    return b.a0.x;\n}\n" });
    // Through a function's locals.
    text.clearRetainingCapacity();
    try w.print("const S = struct {{ x: u8 = 0 }};\npub fn f() u8 {{\n    const a0: S = .{{}};\n", .{});
    for (1..n + 1) |i| try w.print("    const a{d} = a{d};\n", .{ i, i - 1 });
    try w.print("    return a{d}.x;\n}}\n", .{n});
    try tmp.dir.writeFile(io, .{ .sub_path = "locals.zig", .data = text.written() });
    // A path through names bound to names, to a deprecated one.
    text.clearRetainingCapacity();
    try w.print("const a0 = @import(\"std\");\n", .{});
    for (1..n + 1) |i| try w.print("const a{d} = a{d};\n", .{ i, i - 1 });
    try w.print("pub const x = a{d}.mem.indexOf;\n", .{n});
    try tmp.dir.writeFile(io, .{ .sub_path = "paths.zig", .data = text.written() });

    const ran = try runIn(gpa, io, tmp.dir, &.{ "a.zig", "locals.zig", "paths.zig" });
    defer ran.deinit(gpa);
    try std.testing.expectEqualStrings("paths.zig:50002:26: deprecated: std.mem.indexOf, use std.mem.find\n", ran.stdout);
    try std.testing.expectEqualStrings("", ran.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, ran.term);
}

test "a file that does not parse is reported, and exits 1" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.zig", .data = "const a = 1;\nfn f( {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ok.zig", .data = "fn f() void {}\n" });

    const ran = try runIn(gpa, io, tmp.dir, &.{"."});
    defer ran.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, ran.term);
    try std.testing.expectEqualStrings("bad.zig:2:7: error: expected type expression, found '{'\n", ran.stdout);
    try std.testing.expectEqualStrings("", ran.stderr);
}

test "a named path that yields no file to check is an error, not a clean run" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "empty");
    for ([_][]const u8{ "only-hidden/.cache/a.zig", "only-hidden/._a.zig", "gen/a.zig", "notes.txt" }) |sub_path| {
        try tmp.dir.createDirPath(io, Io.Dir.path.dirname(sub_path) orelse ".");
        try tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = "" });
    }

    // A file named outright is checked whatever its extension, and a hidden
    // directory named outright is walked.
    const ran = try runIn(gpa, io, tmp.dir, &.{ "empty", "only-hidden", "only-hidden/.cache", "notes.txt", "gen", "--exclude", "gen/a.zig", "nowhere" });
    defer ran.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, ran.term);
    try std.testing.expectEqualStrings("", ran.stdout);
    try std.testing.expectEqualStrings(
        \\zigdep: empty: no .zig file to check (hidden files and directories, symlinks, zig-out, zig-pkg and excluded paths are skipped)
        \\zigdep: only-hidden: no .zig file to check (hidden files and directories, symlinks, zig-out, zig-pkg and excluded paths are skipped)
        \\zigdep: gen: no .zig file to check (hidden files and directories, symlinks, zig-out, zig-pkg and excluded paths are skipped)
        \\zigdep: nowhere: FileNotFound
        \\
    , ran.stderr);
}

test "--version prints build.zig.zon's version; --help the usage; no path is a usage error" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const version = try runIn(gpa, io, tmp.dir, &.{"--version"});
    defer version.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, version.term);
    try std.testing.expectEqualStrings("zigdep " ++ build_options.version ++ "\n", version.stdout);

    const help = try runIn(gpa, io, tmp.dir, &.{"--help"});
    defer help.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, help.term);
    try std.testing.expectEqualStrings(cli.usage, help.stdout);

    const none = try runIn(gpa, io, tmp.dir, &.{});
    defer none.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, none.term);
    try std.testing.expectEqualStrings("", none.stdout);
    try std.testing.expectEqualStrings(cli.usage, none.stderr);

    const unknown = try runIn(gpa, io, tmp.dir, &.{ "--formats", "src" });
    defer unknown.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, unknown.term);
    try std.testing.expectEqualStrings("zigdep: unknown option '--formats'\n\n" ++ cli.usage, unknown.stderr);
}

test "a deprecated name is a finding, and exits 1" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data =
        \\const std = @import("std");
        \\pub fn firstSpace(text: []const u8) ?usize {
        \\    return std.mem.indexOfScalar(u8, text, ' ');
        \\}
        \\
    });

    const ran = try runIn(gpa, io, tmp.dir, &.{"a.zig"});
    defer ran.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, ran.term);
    try std.testing.expectEqualStrings("a.zig:3:20: deprecated: std.mem.indexOfScalar, use std.mem.findScalar\n", ran.stdout);
    try std.testing.expectEqualStrings("", ran.stderr);
}

test "no standard library to read is exit 2, and says the ways to name one" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "lib/std");
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "fn f() void {}\n" });

    const no_zig = try runAsGiven(gpa, io, tmp.dir, &.{ "a.zig", "--zig-exe", "no-such-zig-anywhere" });
    defer no_zig.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, no_zig.term);
    try std.testing.expectEqualStrings("", no_zig.stdout);
    try std.testing.expectEqualStrings("zigdep: no zig to ask where its standard library is (no-such-zig-anywhere): put zig on the PATH, name one with --zig-exe, or name its lib directory with --zig-lib-dir or ZIG_LIB_DIR\n", no_zig.stderr);

    // A directory with no std.zig in its std.
    const empty = try runAsGiven(gpa, io, tmp.dir, &.{ "a.zig", "--zig-lib-dir", "lib" });
    defer empty.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, empty.term);
    try std.testing.expectEqualStrings("zigdep: lib/std: no std.zig there that parses, so it is not a standard library this zigdep can read\n", empty.stderr);

    // One that is not there at all.
    const missing = try runAsGiven(gpa, io, tmp.dir, &.{ "a.zig", "--zig-lib-dir", "nowhere" });
    defer missing.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, missing.term);
    try std.testing.expectEqualStrings("zigdep: nowhere/std: FileNotFound\n", missing.stderr);
}

test "--summary says on stderr what was checked, against which Zig, and what was reported, in every format" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data =
        \\const std = @import("std");
        \\pub const Mode = std.builtin.OptimizeMode;
        \\// zigdep: allow deprecated kept for 0.16
        \\pub const index = std.mem.indexOf;
        \\pub const scalar = std.mem.indexOfScalar;
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.zig", .data = "fn f() void {}\n" });
    const found = try zig_env.find(gpa, arena, io, .{ .zig_exe = test_options.zig_exe });
    const against = try arena.print("against Zig {s} ({s})", .{ found.version.?, found.std_dir });

    const clean = try runIn(gpa, io, tmp.dir, &.{ "--summary", "--format", "json", "b.zig" });
    defer clean.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, clean.term);
    try std.testing.expectEqualStrings("[]\n", clean.stdout);
    try std.testing.expectEqualStrings(try arena.print("zigdep: checked 1 file {s}, no findings\n", .{against}), clean.stderr);

    const github = try runIn(gpa, io, tmp.dir, &.{ ".", "--summary", "--format", "github" });
    defer github.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, github.term);
    try std.testing.expectEqualStrings(
        \\::error file=a.zig,line=2,col=22,title=zigdep deprecated::std.builtin.OptimizeMode, use std.lang.Optimize. hint: to be removed after 0.18.0
        \\::error file=a.zig,line=5,col=28,title=zigdep deprecated::std.mem.indexOfScalar, use std.mem.findScalar
        \\
    , github.stdout);
    try std.testing.expectEqualStrings(try arena.print("zigdep: checked 2 files {s}, 2 findings (deprecated 2)\n", .{against}), github.stderr);

    // Narrowed to what is under one name: the other finding is not counted.
    const only = try runIn(gpa, io, tmp.dir, &.{ ".", "--summary", "--only", "std.mem" });
    defer only.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, only.term);
    try std.testing.expectEqualStrings("a.zig:5:28: deprecated: std.mem.indexOfScalar, use std.mem.findScalar\n", only.stdout);
    try std.testing.expectEqualStrings(try arena.print("zigdep: checked 2 files {s}, 1 finding (deprecated 1)\n", .{against}), only.stderr);

    // Nothing here is gone by 0.18.0: `OptimizeMode` goes after it.
    const by = try runIn(gpa, io, tmp.dir, &.{ ".", "--removed-by", "0.18.0" });
    defer by.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, by.term);
    try std.testing.expectEqualStrings("", by.stdout);

    // A std named by its directory has no version to say.
    const lib_dir = Io.Dir.path.dirname(found.std_dir).?;
    const named = try runAsGiven(gpa, io, tmp.dir, &.{ "b.zig", "--summary", "--zig-lib-dir", lib_dir });
    defer named.deinit(gpa);
    try std.testing.expectEqualStrings(try arena.print("zigdep: checked 1 file against the std in {s}, no findings\n", .{found.std_dir}), named.stderr);
}

test "--summary says when a file of the std read did not parse" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "lib/std");
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/std/std.zig", .data = "pub const os = @import(\"os.zig\");\n" });
    // A release older than the parser: what it declares is not known.
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/std/os.zig", .data = "pub usingnamespace @import(\"std.zig\");\npub const x = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "const std = @import(\"std\");\npub const y = std.os.x;\n" });

    const ran = try runAsGiven(gpa, io, tmp.dir, &.{ "--summary", "--zig-lib-dir", "lib", "a.zig" });
    defer ran.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, ran.term);
    try std.testing.expectEqualStrings("zigdep: checked 1 file against the std in lib/std, no findings; 1 file of the std read did not parse, so the names in it are not checked\n", ran.stderr);
}

test "--fix rewrites the renames and reports what is left; --dry-run shows the diff and writes nothing" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const before =
        \\const std = @import("std");
        \\pub fn f(text: []const u8) void {
        \\    _ = std.mem.indexOfScalar(u8, text, ' ');
        \\    _ = std.array_list.Managed(u8);
        \\}
        \\
    ;
    const after =
        \\const std = @import("std");
        \\pub fn f(text: []const u8) void {
        \\    _ = std.mem.findScalar(u8, text, ' ');
        \\    _ = std.array_list.Managed(u8);
        \\}
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = before });
    try tmp.dir.writeFile(io, .{ .sub_path = "clean.zig", .data = "pub fn g() void {}\n" });

    const dry = try runIn(gpa, io, tmp.dir, &.{ "--fix", "--dry-run", "." });
    defer dry.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, dry.term);
    try std.testing.expectEqualStrings(
        \\--- a/a.zig
        \\+++ b/a.zig
        \\@@ -1,5 +1,5 @@
        \\ const std = @import("std");
        \\ pub fn f(text: []const u8) void {
        \\-    _ = std.mem.indexOfScalar(u8, text, ' ');
        \\+    _ = std.mem.findScalar(u8, text, ' ');
        \\     _ = std.array_list.Managed(u8);
        \\ }
        \\
    , dry.stdout);
    try std.testing.expectEqualStrings("zigdep: would rewrite 1 use in 1 file, left 1 (no replacement named 1)\n", dry.stderr);
    const untouched = try tmp.dir.readFileAlloc(io, "a.zig", gpa, .limited(1 << 16));
    defer gpa.free(untouched);
    try std.testing.expectEqualStrings(before, untouched);

    const fixed = try runIn(gpa, io, tmp.dir, &.{ "--fix", "." });
    defer fixed.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, fixed.term);
    try std.testing.expectEqualStrings("a.zig:4:24: deprecated: std.array_list.Managed\n    hint: use std.ArrayList, the allocator passed to each method\n", fixed.stdout);
    try std.testing.expectEqualStrings("zigdep: rewrote 1 use in 1 file, left 1 (no replacement named 1)\n", fixed.stderr);
    const written = try tmp.dir.readFileAlloc(io, "a.zig", gpa, .limited(1 << 16));
    defer gpa.free(written);
    try std.testing.expectEqualStrings(after, written);

    const again = try runIn(gpa, io, tmp.dir, &.{ "--fix", "." });
    defer again.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, again.term);
    try std.testing.expectEqualStrings("zigdep: rewrote 0 uses in 0 files, left 1 (no replacement named 1)\n", again.stderr);

    // Narrowed away from what is left: nothing to rewrite, nothing to report.
    const narrowed = try runIn(gpa, io, tmp.dir, &.{ "--fix", "--only", "std.fmt", "." });
    defer narrowed.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, narrowed.term);
    try std.testing.expectEqualStrings("zigdep: rewrote 0 uses in 0 files\n", narrowed.stderr);
}

test "--fix --dry-run: the diff applies, and gives what --fix writes, a file with no final line break too" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = "const std = @import(\"std\");\nconst a = std.mem.indexOfScalar;\nconst b = std.mem.indexOf;";
    try tmp.dir.createDirPath(io, "dry");
    try tmp.dir.createDirPath(io, "wet");
    try tmp.dir.writeFile(io, .{ .sub_path = "dry/a.zig", .data = source });
    try tmp.dir.writeFile(io, .{ .sub_path = "wet/a.zig", .data = source });
    var dry = try tmp.dir.openDir(io, "dry", .{});
    defer dry.close(io);
    var wet = try tmp.dir.openDir(io, "wet", .{});
    defer wet.close(io);

    const diff_run = try runIn(gpa, io, dry, &.{ "--fix", "--dry-run", "a.zig" });
    defer diff_run.deinit(gpa);
    try std.testing.expect(std.mem.endsWith(u8, diff_run.stdout, "+const b = std.mem.find;\n\\ No newline at end of file\n"));
    try dry.writeFile(io, .{ .sub_path = "fix.patch", .data = diff_run.stdout });
    try gitIn(gpa, io, dry, &.{ "apply", "fix.patch" });
    const fix_run = try runIn(gpa, io, wet, &.{ "--fix", "a.zig" });
    defer fix_run.deinit(gpa);

    const applied = try dry.readFileAlloc(io, "a.zig", gpa, .limited(1 << 16));
    defer gpa.free(applied);
    const written = try wet.readFileAlloc(io, "a.zig", gpa, .limited(1 << 16));
    defer gpa.free(written);
    try std.testing.expectEqualStrings(written, applied);
    try std.testing.expect(!std.mem.endsWith(u8, written, "\n"));

    // A diff is no report: --format does not go with it.
    const formatted = try runIn(gpa, io, dry, &.{ "--fix", "--dry-run", "--format", "json", "a.zig" });
    defer formatted.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, formatted.term);
    try std.testing.expect(std.mem.startsWith(u8, formatted.stderr, "zigdep: --dry-run prints a diff, not reports: --format does not go with it\n"));
}

test "--fix leaves a symlink as it is, says why, and exits 2" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const source =
        \\const std = @import("std");
        \\const at = std.mem.indexOfScalar;
        \\
    ;
    try tmp.dir.createDirPath(io, "real");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/a.zig", .data = source });
    try tmp.dir.symLink(io, "real/a.zig", "link.zig", .{});
    const refused = "zigdep: link.zig: a symlink, so not rewritten: --fix rewrites regular files only, so name the file it points to\n";

    // A dry run says what a run would do.
    for ([_][]const []const u8{ &.{ "--fix", "--dry-run", "link.zig" }, &.{ "--fix", "link.zig" } }) |args| {
        const ran = try runIn(gpa, io, tmp.dir, args);
        defer ran.deinit(gpa);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, ran.term);
        try std.testing.expect(std.mem.startsWith(u8, ran.stderr, refused));
    }
    const link = try tmp.dir.statFile(io, "link.zig", .{ .follow_symlinks = false });
    try std.testing.expectEqual(.sym_link, link.kind);
    const kept = try tmp.dir.readFileAlloc(io, "real/a.zig", gpa, .limited(1 << 16));
    defer gpa.free(kept);
    try std.testing.expectEqualStrings(source, kept);

    // What it points to, named, is rewritten.
    const real = try runIn(gpa, io, tmp.dir, &.{ "--fix", "real/a.zig" });
    defer real.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, real.term);
    const fixed = try tmp.dir.readFileAlloc(io, "real/a.zig", gpa, .limited(1 << 16));
    defer gpa.free(fixed);
    try std.testing.expectEqualStrings("const std = @import(\"std\");\nconst at = std.mem.findScalar;\n", fixed);
}

test "a baseline: --update-baseline writes it, --check passes over what it holds and fails on more" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    const old =
        \\const std = @import("std");
        \\pub fn f(text: []const u8) ?usize {
        \\    const a = std.mem.indexOfScalar(u8, text, ' ') orelse return null;
        \\    return std.mem.indexOf(u8, text[a..], "b");
        \\}
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.zig", .data = old });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/b.zig", .data = "pub fn g() void {}\n" });

    const none = try runIn(gpa, io, tmp.dir, &.{ "--check", "src" });
    defer none.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, none.term);
    try std.testing.expectEqualStrings("zigdep: no deprecated.baseline here to check against: zigdep --update-baseline <paths> writes it\n", none.stderr);

    const wrote = try runIn(gpa, io, tmp.dir, &.{ "--update-baseline", "src" });
    defer wrote.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, wrote.term);
    try std.testing.expectEqualStrings("", wrote.stdout);
    try std.testing.expectEqualStrings("zigdep: wrote deprecated.baseline: 2 uses of deprecated names in 1 file\n", wrote.stderr);
    const held = try tmp.dir.readFileAlloc(io, "deprecated.baseline", gpa, .limited(1 << 16));
    defer gpa.free(held);
    try std.testing.expect(std.mem.endsWith(u8, held, "# name, uses.\nsrc/a.zig\tstd.mem.indexOf\t1\nsrc/a.zig\tstd.mem.indexOfScalar\t1\n"));

    // What it holds is passed over, wherever in the file it has moved to.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.zig", .data = "// moved down a line\n" ++ old });
    const passes = try runIn(gpa, io, tmp.dir, &.{ "--check", "src" });
    defer passes.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, passes.term);
    try std.testing.expectEqualStrings("", passes.stdout);
    try std.testing.expectEqualStrings("", passes.stderr);

    // One more use of a name it holds, and a name it does not, in a file
    // it has nothing for: every use of each is shown, with the counts.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.zig", .data = old ++ "pub const again = std.mem.indexOf;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/b.zig", .data = "const std = @import(\"std\");\npub const last = std.mem.lastIndexOf;\n" });
    const more = try runIn(gpa, io, tmp.dir, &.{ "--check", "src" });
    defer more.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, more.term);
    try std.testing.expectEqualStrings(
        \\src/a.zig:4:20: deprecated: std.mem.indexOf, use std.mem.find
        \\src/a.zig:6:27: deprecated: std.mem.indexOf, use std.mem.find
        \\src/b.zig:2:26: deprecated: std.mem.lastIndexOf, use std.mem.findLast
        \\
    , more.stdout);
    try std.testing.expectEqualStrings(
        \\zigdep: src/a.zig: 2 uses of std.mem.indexOf, and deprecated.baseline holds 1
        \\zigdep: src/b.zig: 1 use of std.mem.lastIndexOf, and deprecated.baseline holds 0
        \\
    , more.stderr);

    // Fewer than it holds passes, and says the baseline can come down.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.zig", .data = "const std = @import(\"std\");\npub const one = std.mem.indexOf;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/b.zig", .data = "pub fn g() void {}\n" });
    const fewer = try runIn(gpa, io, tmp.dir, &.{ "--check", "src" });
    defer fewer.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, fewer.term);
    try std.testing.expectEqualStrings("", fewer.stdout);
    try std.testing.expectEqualStrings(
        \\zigdep: src/a.zig: 0 uses of std.mem.indexOfScalar now, and deprecated.baseline holds 1
        \\zigdep: deprecated.baseline holds 1 use that is gone: zigdep --update-baseline takes it down to what is left
        \\
    , fewer.stderr);

    // An update only takes it down: one that would hold more is refused,
    // and the file is as it was.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/b.zig", .data = "const std = @import(\"std\");\npub const last = std.mem.lastIndexOf;\n" });
    const refused = try runIn(gpa, io, tmp.dir, &.{ "--update-baseline", "src/b.zig" });
    defer refused.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, refused.term);
    try std.testing.expectEqualStrings(
        \\zigdep: src/b.zig: 1 use of std.mem.lastIndexOf, and deprecated.baseline holds 0
        \\zigdep: deprecated.baseline is not written: it would hold 1 more use than it does. Fix what was added, or let it in with --update-baseline --raise
        \\
    , refused.stderr);
    const unchanged = try tmp.dir.readFileAlloc(io, "deprecated.baseline", gpa, .limited(1 << 16));
    defer gpa.free(unchanged);
    try std.testing.expectEqualStrings(held, unchanged);

    // Taken down over one file, it keeps what it holds for the others.
    const down = try runIn(gpa, io, tmp.dir, &.{ "--update-baseline", "src/a.zig" });
    defer down.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, down.term);
    try std.testing.expectEqualStrings("zigdep: wrote deprecated.baseline: 1 use of deprecated names in 1 file\n", down.stderr);

    // --raise lets more in, said by the person who runs it.
    const raised = try runIn(gpa, io, tmp.dir, &.{ "--update-baseline", "--raise", "src/b.zig" });
    defer raised.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, raised.term);
    try std.testing.expectEqualStrings("zigdep: wrote deprecated.baseline: 2 uses of deprecated names in 2 files\n", raised.stderr);

    // A baseline that is not one is not checked against.
    try tmp.dir.writeFile(io, .{ .sub_path = "deprecated.baseline", .data = "# mine\nsrc/a.zig std.mem.indexOf 1\n" });
    const bad = try runIn(gpa, io, tmp.dir, &.{ "--check", "src" });
    defer bad.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, bad.term);
    try std.testing.expectEqualStrings("zigdep: deprecated.baseline:2: not a line of a baseline, which is a file, a name and a count with tabs between: zigdep --update-baseline writes it anew\n", bad.stderr);
}

/// For the --diff tests: a file with a use on lines 3, 5 and 6, the one
/// on 5 allowed, and `last` in place of line 6's last argument.
fn diffSource(comptime last: []const u8, comptime allowed: bool) []const u8 {
    return "const std = @import(\"std\");\n" ++
        "pub fn f(text: []const u8) ?usize {\n" ++
        "    const a = std.mem.indexOfScalar(u8, text, ' ') orelse return null;\n" ++
        (if (allowed) "    // zigdep: allow deprecated kept for 0.16\n" else "") ++
        "    _ = std.mem.indexOf(u8, text, \"x\");\n" ++
        "    return std.mem.indexOf(u8, text[a..], " ++ last ++ ");\n" ++
        "}\n";
}

test "a baseline that is hand-edited, cut short, or cannot hold a path: no crash, no torn file, advice that works" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = "const std = @import(\"std\");\nconst a = std.mem.indexOf;\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = source });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.zig", .data = source });

    // The largest counts it takes: their sums do not overflow.
    try tmp.dir.writeFile(io, .{ .sub_path = baseline.file_name, .data = "a.zig\tstd.mem.indexOf\t4294967295\nb.zig\tstd.mem.indexOf\t4294967295\n" });
    const huge = try runIn(gpa, io, tmp.dir, &.{ "--check", "a.zig", "b.zig" });
    defer huge.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, huge.term);
    try std.testing.expect(std.mem.endsWith(u8, huge.stderr, "holds 8589934588 uses that are gone: zigdep --update-baseline takes it down to what is left\n"));

    // One it cannot read: the check's advice is what an update does.
    try tmp.dir.writeFile(io, .{ .sub_path = baseline.file_name, .data = "a.zig\tstd.mem.indexOf\tlots\n" });
    const unread = try runIn(gpa, io, tmp.dir, &.{ "--check", "a.zig" });
    defer unread.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, unread.term);
    try std.testing.expect(std.mem.endsWith(u8, unread.stderr, "zigdep --update-baseline writes it anew\n"));
    const anew = try runIn(gpa, io, tmp.dir, &.{ "--update-baseline", "a.zig" });
    defer anew.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, anew.term);
    try std.testing.expectEqualStrings(
        \\zigdep: deprecated.baseline:1: not a line of a baseline, so it is written anew from what is found
        \\zigdep: wrote deprecated.baseline: 1 use of deprecated names in 1 file
        \\
    , anew.stderr);
    const passes = try runIn(gpa, io, tmp.dir, &.{ "--check", "a.zig" });
    defer passes.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, passes.term);

    // A path its form cannot hold: not written, and said.
    try tmp.dir.writeFile(io, .{ .sub_path = "#hash.zig", .data = source });
    const held = try tmp.dir.readFileAlloc(io, baseline.file_name, gpa, .limited(1 << 16));
    defer gpa.free(held);
    const hash = try runIn(gpa, io, tmp.dir, &.{ "--update-baseline", "--raise", "a.zig", "#hash.zig" });
    defer hash.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, hash.term);
    try std.testing.expectEqualStrings("zigdep: deprecated.baseline is not written: it cannot hold '#hash.zig', which starts with #, so would read as a comment: leave it out with --exclude, or rename it\n", hash.stderr);
    const unchanged = try tmp.dir.readFileAlloc(io, baseline.file_name, gpa, .limited(1 << 16));
    defer gpa.free(unchanged);
    try std.testing.expectEqualStrings(held, unchanged);

    // A write that fails partway leaves the baseline as it was: here, no
    // file may grow past 0 bytes.
    if (@import("builtin").target.os.tag == .windows) return;
    const exe = try Io.Dir.cwd().realPathFileAlloc(io, test_options.zigdep_exe, gpa);
    defer gpa.free(exe);
    const script = try gpa.print("ulimit -f 0; trap '' XFSZ; exec '{s}' --update-baseline --raise --zig-exe '{s}' b.zig", .{ exe, test_options.zig_exe });
    defer gpa.free(script);
    const cut = try std.process.run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", script }, .cwd = .{ .dir = tmp.dir } });
    defer gpa.free(cut.stdout);
    defer gpa.free(cut.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, cut.term);
    try std.testing.expect(std.mem.startsWith(u8, cut.stderr, "zigdep: deprecated.baseline: "));
    const after = try tmp.dir.readFileAlloc(io, baseline.file_name, gpa, .limited(1 << 16));
    defer gpa.free(after);
    try std.testing.expectEqualStrings(held, after);
}

test "a baseline's paths: a file gone takes its count with it, a path whole or from outside is held from here" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = "const std = @import(\"std\");\nconst a = std.mem.indexOf;\n";
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = source });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.zig", .data = source });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/s.zig", .data = source });

    // Named whole, held by its path from here.
    const absolute = try tmp.dir.realPathFileAlloc(io, "a.zig", arena);
    const first = try runIn(gpa, io, tmp.dir, &.{ "--update-baseline", absolute, "b.zig" });
    defer first.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, first.term);
    const held = try tmp.dir.readFileAlloc(io, baseline.file_name, arena, .limited(1 << 16));
    try std.testing.expect(std.mem.endsWith(u8, held, "\na.zig\tstd.mem.indexOf\t1\nb.zig\tstd.mem.indexOf\t1\n"));
    const relative = try runIn(gpa, io, tmp.dir, &.{ "--check", "a.zig", "b.zig" });
    defer relative.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, relative.term);

    // Gone: a check says so, an update leaves it out, and a new file by
    // the name does not take its count over.
    try tmp.dir.deleteFile(io, "a.zig");
    const gone = try runIn(gpa, io, tmp.dir, &.{ "--check", "b.zig" });
    defer gone.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, gone.term);
    try std.testing.expect(std.mem.startsWith(u8, gone.stderr, "zigdep: a.zig: 0 uses of std.mem.indexOf now, and deprecated.baseline holds 1\n"));
    const update = try runIn(gpa, io, tmp.dir, &.{ "--update-baseline", "b.zig" });
    defer update.deinit(gpa);
    try std.testing.expectEqualStrings("zigdep: wrote deprecated.baseline: 1 use of deprecated names in 1 file\n", update.stderr);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = source });
    const new = try runIn(gpa, io, tmp.dir, &.{ "--check", "a.zig", "b.zig" });
    defer new.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, new.term);

    // From a directory under it: one file named two ways is one file, and
    // one outside the directory is no path a baseline here can hold.
    var sub = try tmp.dir.openDir(io, "sub", .{});
    defer sub.close(io);
    const twice = try runIn(gpa, io, sub, &.{ "s.zig", "../sub/s.zig" });
    defer twice.deinit(gpa);
    try std.testing.expectEqualStrings("s.zig:2:19: deprecated: std.mem.indexOf, use std.mem.find\n", twice.stdout);
    const outside = try runIn(gpa, io, sub, &.{ "--update-baseline", "s.zig", "../b.zig" });
    defer outside.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, outside.term);
    try std.testing.expectEqualStrings("zigdep: deprecated.baseline is not written: it cannot hold '../b.zig', which is outside the current directory, where the baseline is read: leave it out with --exclude, or rename it\n", outside.stderr);
}

test "--diff: what is on a line changed since a commit, all of a file git does not track, and the allow comments the change left" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = diffSource("\"b\"", true) });
    try gitIn(gpa, io, tmp.dir, &.{ "init", "-q", "." });
    try commitAll(gpa, io, tmp.dir);

    // Nothing changed: nothing reported, whatever is there.
    const clean = try runIn(gpa, io, tmp.dir, &.{ "--diff", "HEAD", "." });
    defer clean.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, clean.term);
    try std.testing.expectEqualStrings("", clean.stdout);
    try std.testing.expectEqualStrings("", clean.stderr);

    // One line changed, and a file git does not track.
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = diffSource("\"c\"", true) });
    try tmp.dir.writeFile(io, .{ .sub_path = "new.zig", .data = "const std = @import(\"std\");\npub const x = std.mem.lastIndexOf;\npub const y = std.mem.indexOf;\n" });
    const found = try zig_env.find(gpa, arena, io, .{ .zig_exe = test_options.zig_exe });
    const one = try runIn(gpa, io, tmp.dir, &.{ "--diff", "HEAD", "--summary", "." });
    defer one.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, one.term);
    try std.testing.expectEqualStrings(
        \\a.zig:6:20: deprecated: std.mem.indexOf, use std.mem.find
        \\new.zig:2:23: deprecated: std.mem.lastIndexOf, use std.mem.findLast
        \\new.zig:3:23: deprecated: std.mem.indexOf, use std.mem.find
        \\
    , one.stdout);
    try std.testing.expectEqualStrings(try arena.print("zigdep: checked 2 files changed since HEAD against Zig {s} ({s}), 3 findings (deprecated 3)\n", .{ found.version.?, found.std_dir }), one.stderr);
    try tmp.dir.deleteFile(io, "new.zig");

    // The allow comment deleted: the use it excused is reported, as the
    // change brought it out.
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = diffSource("\"b\"", false) });
    const unallowed = try runIn(gpa, io, tmp.dir, &.{ "--diff", "HEAD", "." });
    defer unallowed.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, unallowed.term);
    try std.testing.expectEqualStrings("a.zig:4:17: deprecated: std.mem.indexOf, use std.mem.find\n", unallowed.stdout);

    // Left over a use the change fixed: the allow comment is reported.
    const fixed_source = try std.mem.replaceOwned(u8, arena, diffSource("\"b\"", true), "_ = std.mem.indexOf(", "_ = std.mem.find(");
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = fixed_source });
    const left = try runIn(gpa, io, tmp.dir, &.{ "--diff", "HEAD", "." });
    defer left.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, left.term);
    try std.testing.expectEqualStrings(
        \\a.zig:4:5: allow: suppresses nothing: no deprecated finding on the line below it
        \\    hint: delete it, or move it directly above the line it excuses
        \\
    , left.stdout);

    // A commit git does not know.
    const nope = try runIn(gpa, io, tmp.dir, &.{ "--diff", "nope", "." });
    defer nope.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, nope.term);
    try std.testing.expectEqualStrings("", nope.stdout);
    try std.testing.expectEqualStrings("zigdep: --diff nope: not a commit git knows here\n", nope.stderr);
}

test "a project's own deprecated names: across files and an import cycle, in the file itself, and not from inside another" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/lib");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data =
        \\const util = @import("util.zig");
        \\const deep = @import("lib/deep.zig");
        \\
        \\pub fn main() void {
        \\    util.oldName();
        \\    util.newName();
        \\    _ = deep.Legacy;
        \\    util.wrapped();
        \\}
        \\
    });
    // It imports main.zig back: a cycle.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/util.zig", .data =
        \\const main = @import("main.zig");
        \\
        \\/// Deprecated: use `newName`.
        \\pub fn oldName() void {
        \\    newName();
        \\}
        \\
        \\pub fn newName() void {}
        \\
        \\/// DEPRECATED: call `newName`.
        \\pub fn wrapped() void {
        \\    oldName();
        \\}
        \\
        \\pub fn here() void {
        \\    oldName();
        \\}
        \\
        \\/// Deprecated options are left out: the word, and no marker.
        \\pub fn flags() void {}
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/lib/deep.zig", .data =
        \\const util = @import("../util.zig");
        \\
        \\/// @deprecated use `Modern`
        \\pub const Legacy = struct {};
        \\pub const Modern = struct {};
        \\
        \\pub fn f() void {
        \\    util.oldName();
        \\    util.flags();
        \\}
        \\
    });
    const ran = try runIn(gpa, io, tmp.dir, &.{"src"});
    defer ran.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, ran.term);
    // From deep.zig, three files away; from main.zig; in util.zig itself.
    // Not wrapped's own use of oldName: both go together.
    try std.testing.expectEqualStrings(
        \\src/lib/deep.zig:8:10: deprecated: oldName (src/util.zig), use newName
        \\src/main.zig:5:10: deprecated: oldName (src/util.zig), use newName
        \\src/main.zig:7:14: deprecated: Legacy (src/lib/deep.zig), use Modern
        \\src/main.zig:8:10: deprecated: wrapped (src/util.zig), use newName
        \\src/util.zig:16:5: deprecated: oldName, use newName
        \\
    , ran.stdout);
}

test "--diff: the edges of what git can show, each read for the lines it changed" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const std_line = "const std = @import(\"std\");\n";
    // Each file as committed, then as changed.
    const files = [_]struct { path: []const u8, before: []const u8, after: []const u8 }{
        // git takes it for binary: `-diff` in .gitattributes.
        .{ .path = "bin.zig", .before = std_line, .after = std_line ++ "pub const a = std.mem.indexOf;\n" },
        // git takes it for binary: a NUL byte. It no longer parses. (Not
        // nul.zig: Windows takes NUL, whatever its extension, for a device.)
        .{ .path = "nulbyte.zig", .before = "pub fn f() void {}\n", .after = "pub fn f() void {}\nconst s = \"\x00\";\n" },
        // A deleted line that says `zigdep:` but is no allow comment.
        .{ .path = "label.zig", .before = std_line ++ "const label = \"zigdep: allow deprecated why\";\nconst a = std.mem.indexOf;\n", .after = std_line ++ "const a = std.mem.indexOf;\n" },
        .{ .path = "a b.zig", .before = std_line, .after = std_line ++ "pub const b = std.mem.lastIndexOf;\n" },
        .{ .path = "sub/c.zig", .before = std_line, .after = std_line ++ "pub const c = std.mem.indexOfAny;\n" },
        // Named outright, whatever its extension.
        .{ .path = "notes.txt", .before = std_line, .after = std_line ++ "pub const n = std.mem.indexOf;\n" },
    };
    const moved_before = std_line ++ "pub const one = 1;\npub const two = 2;\npub const three = 3;\npub const four = std.mem.indexOf;\n";
    const moved_after = std_line ++ "pub const one = 1;\npub const two = std.mem.indexOfScalar;\npub const three = 3;\npub const four = std.mem.indexOf;\n";

    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitattributes", .data = "bin.zig -diff\n" });
    for (files) |file| try tmp.dir.writeFile(io, .{ .sub_path = file.path, .data = file.before });
    try tmp.dir.writeFile(io, .{ .sub_path = "old.zig", .data = moved_before });
    try gitIn(gpa, io, tmp.dir, &.{ "init", "-q", "." });
    try commitAll(gpa, io, tmp.dir);
    for (files) |file| try tmp.dir.writeFile(io, .{ .sub_path = file.path, .data = file.after });
    // Moved, with one line changed: only that line.
    try gitIn(gpa, io, tmp.dir, &.{ "mv", "old.zig", "new.zig" });
    try tmp.dir.writeFile(io, .{ .sub_path = "new.zig", .data = moved_after });

    const top = try runIn(gpa, io, tmp.dir, &.{ "--diff", "HEAD", ".", "notes.txt" });
    defer top.deinit(gpa);
    try std.testing.expectEqualStrings(
        \\a b.zig:2:23: deprecated: std.mem.lastIndexOf, use std.mem.findLast
        \\bin.zig:2:23: deprecated: std.mem.indexOf, use std.mem.find
        \\new.zig:3:25: deprecated: std.mem.indexOfScalar, use std.mem.findScalar
        \\notes.txt:2:23: deprecated: std.mem.indexOf, use std.mem.find
        \\nulbyte.zig:2:11: error: expected expression, found 'invalid token'
        \\sub/c.zig:2:23: deprecated: std.mem.indexOfAny, use std.mem.findAny
        \\
    , top.stdout);
    try std.testing.expectEqualStrings("", top.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, top.term);

    // From a directory under the top: paths from there, `..` too.
    var sub = try tmp.dir.openDir(io, "sub", .{});
    defer sub.close(io);
    const below = try runIn(gpa, io, sub, &.{ "--diff", "HEAD", ".", "../bin.zig" });
    defer below.deinit(gpa);
    try std.testing.expectEqualStrings(
        \\../bin.zig:2:23: deprecated: std.mem.indexOf, use std.mem.find
        \\c.zig:2:23: deprecated: std.mem.indexOfAny, use std.mem.findAny
        \\
    , below.stdout);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, below.term);
}

test "--diff ref...: only what the branch changed since it left ref" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = diffSource("\"b\"", true) });
    try gitIn(gpa, io, tmp.dir, &.{ "init", "-q", "-b", "main", "." });
    try commitAll(gpa, io, tmp.dir);
    // The branch adds a use on line 7; main, after it left, changes line 3.
    try gitIn(gpa, io, tmp.dir, &.{ "checkout", "-q", "-b", "topic" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = comptime diffSource("\"b\"", true) ++ "pub const y = std.mem.lastIndexOf;\n" });
    try commitAll(gpa, io, tmp.dir);
    try gitIn(gpa, io, tmp.dir, &.{ "checkout", "-q", "main" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = try std.mem.replaceOwned(u8, arena, diffSource("\"b\"", true), "' ')", "0x20)") });
    try commitAll(gpa, io, tmp.dir);
    try gitIn(gpa, io, tmp.dir, &.{ "checkout", "-q", "topic" });

    // Against main itself, line 3 differs too: main changed it.
    const tip = try runIn(gpa, io, tmp.dir, &.{ "--diff", "main", "a.zig" });
    defer tip.deinit(gpa);
    try std.testing.expectEqualStrings(
        \\a.zig:3:23: deprecated: std.mem.indexOfScalar, use std.mem.findScalar
        \\a.zig:8:23: deprecated: std.mem.lastIndexOf, use std.mem.findLast
        \\
    , tip.stdout);
    const left = try runIn(gpa, io, tmp.dir, &.{ "--diff", "main...", "a.zig" });
    defer left.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, left.term);
    try std.testing.expectEqualStrings("a.zig:8:23: deprecated: std.mem.lastIndexOf, use std.mem.findLast\n", left.stdout);

    const none = try runIn(gpa, io, tmp.dir, &.{ "--diff", "nope...", "a.zig" });
    defer none.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, none.term);
    try std.testing.expectEqualStrings("zigdep: --diff nope...: not a commit git knows here\n", none.stderr);
}

test "--diff outside a git work tree exits 2 and says so" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "fn f() void {}\n" });
    // The test's directory is in zigdep's own work tree: git is not to
    // look above it.
    var environment = try std.testing.environ.createMap(gpa);
    defer environment.deinit();
    try environment.put("GIT_CEILING_DIRECTORIES", try Io.Dir.cwd().realPathFileAlloc(io, ".zig-cache/tmp", arena));
    const outside = try runWith(gpa, io, tmp.dir, &.{ "--diff", "HEAD", "a.zig", "--zig-exe", test_options.zig_exe }, &environment);
    defer outside.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, outside.term);
    try std.testing.expectEqualStrings("", outside.stdout);
    try std.testing.expectEqualStrings("zigdep: --diff: the current directory is not in a git work tree\n", outside.stderr);
}

test "--diff with --check: the baseline has the file whole, then the lines; with --fix: only what is on a changed line is rewritten" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = diffSource("\"b\"", true) });
    try gitIn(gpa, io, tmp.dir, &.{ "init", "-q", "." });
    try commitAll(gpa, io, tmp.dir);
    const wrote = try runIn(gpa, io, tmp.dir, &.{ "--update-baseline", "a.zig" });
    defer wrote.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, wrote.term);

    // A line holding a use edited, the count the same: the baseline holds it.
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = diffSource("\"c\"", true) });
    const held = try runIn(gpa, io, tmp.dir, &.{ "--check", "--diff", "HEAD", "a.zig" });
    defer held.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, held.term);
    try std.testing.expectEqualStrings("", held.stdout);
    try std.testing.expectEqualStrings("", held.stderr);

    // One use more: of the two the baseline cannot tell apart, the one on
    // the line changed.
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = comptime diffSource("\"b\"", true) ++ "pub const y = std.mem.indexOf;\n" });
    const more = try runIn(gpa, io, tmp.dir, &.{ "--check", "--diff", "HEAD", "a.zig" });
    defer more.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, more.term);
    try std.testing.expectEqualStrings("a.zig:8:23: deprecated: std.mem.indexOf, use std.mem.find\n", more.stdout);
    try std.testing.expectEqualStrings("zigdep: a.zig: 2 uses of std.mem.indexOf, and deprecated.baseline holds 1\n", more.stderr);

    // --fix rewrites the use on line 3, which changed, and not the one on
    // line 6, which did not.
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = try std.mem.replaceOwned(u8, arena, diffSource("\"b\"", true), "' ')", "0x20)") });
    const fixed = try runIn(gpa, io, tmp.dir, &.{ "--fix", "--diff", "HEAD", "a.zig" });
    defer fixed.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, fixed.term);
    try std.testing.expectEqualStrings("", fixed.stdout);
    try std.testing.expectEqualStrings("zigdep: rewrote 1 use in 1 file\n", fixed.stderr);
    const written = try tmp.dir.readFileAlloc(io, "a.zig", gpa, .limited(1 << 16));
    defer gpa.free(written);
    try std.testing.expect(std.mem.find(u8, written, "std.mem.findScalar(u8, text, 0x20)") != null);
    try std.testing.expect(std.mem.find(u8, written, "return std.mem.indexOf(u8, text[a..], \"b\")") != null);
}

/// Runs scripts/claude-hook.sh in `dir` as Claude Code runs a PostToolUse
/// hook: the hook's JSON, for an edit of `file`, on stdin.
fn runHook(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, file: []const u8, environment: *const std.process.Environ.Map) !Ran {
    const script = try Io.Dir.cwd().realPathFileAlloc(io, "scripts/claude-hook.sh", gpa);
    defer gpa.free(script);
    var json: Io.Writer.Allocating = .init(gpa);
    defer json.deinit();
    try std.json.Stringify.value(.{ .tool_name = "Edit", .tool_input = .{ .file_path = file } }, .{}, &json.writer);
    const result = try std.process.run(gpa, io, .{
        .argv = &.{ "bash", "-c", "printf '%s' \"$1\" | \"$2\"", "hook", json.written(), script },
        .cwd = .{ .dir = dir },
        .environ_map = environment,
    });
    return .{ .term = result.term, .stdout = result.stdout, .stderr = result.stderr };
}

test "the Claude Code hook: what is on the lines an edit changed goes back to the model, with exit 2" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // zigdep as the build made it, and the zig that built it on the PATH.
    var environment = try std.testing.environ.createMap(gpa);
    defer environment.deinit();
    try environment.put("ZIGDEP", try Io.Dir.cwd().realPathFileAlloc(io, test_options.zigdep_exe, arena));
    try environment.put("PATH", try arena.print("{s}:{s}", .{ Io.Dir.path.dirname(test_options.zig_exe).?, environment.get("PATH") orelse "/usr/bin:/bin" }));
    const jq = std.process.run(gpa, io, .{ .argv = &.{ "bash", "-c", "command -v jq" }, .environ_map = &environment }) catch return error.SkipZigTest;
    gpa.free(jq.stdout);
    gpa.free(jq.stderr);
    if (jq.term != .exited or jq.term.exited != 0) return error.SkipZigTest;

    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = diffSource("\"b\"", true) });
    try gitIn(gpa, io, tmp.dir, &.{ "init", "-q", "." });
    try commitAll(gpa, io, tmp.dir);
    const file = try tmp.dir.realPathFileAlloc(io, "a.zig", arena);

    // Its old uses, unchanged since the commit, are not the edit's.
    const old = try runHook(gpa, io, tmp.dir, file, &environment);
    defer old.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, old.term);
    try std.testing.expectEqualStrings("", old.stderr);

    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = comptime diffSource("\"b\"", true) ++ "pub const y = std.mem.lastIndexOf;\n" });
    const new = try runHook(gpa, io, tmp.dir, file, &environment);
    defer new.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, new.term);
    try std.testing.expectEqualStrings("", new.stdout);
    try std.testing.expectEqualStrings(try arena.print("{s}:8:23: deprecated: std.mem.lastIndexOf, use std.mem.findLast\n", .{file}), new.stderr);

    // Not Zig: nothing to say.
    const other = try runHook(gpa, io, tmp.dir, try arena.print("{s}.md", .{file}), &environment);
    defer other.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, other.term);
    try std.testing.expectEqualStrings("", other.stderr);

    // No zigdep: an error the user sees, not the model.
    try environment.put("ZIGDEP", "no-such-zigdep");
    const missing = try runHook(gpa, io, tmp.dir, file, &environment);
    defer missing.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, missing.term);
    try std.testing.expectEqualStrings("zigdep hook: no-such-zigdep is not on the PATH\n", missing.stderr);
}

test "zigdep skill prints the guide, a topic, or the whole" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // No standard library is read for it: no zig is asked.
    const short = try runAsGiven(gpa, io, tmp.dir, &.{"skill"});
    defer short.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, short.term);
    try std.testing.expectEqualStrings(skill.short[0] ++ skill.short[1], short.stdout);

    const topic = try runAsGiven(gpa, io, tmp.dir, &.{ "skill", "allow", "output" });
    defer topic.deinit(gpa);
    try std.testing.expect(std.mem.startsWith(u8, topic.stdout, "### allow\n"));
    try std.testing.expect(std.mem.find(u8, topic.stdout, "\n\n### output\n") != null);
    try std.testing.expect(std.mem.find(u8, topic.stdout, "### build") == null);

    const all = try runAsGiven(gpa, io, tmp.dir, &.{ "skill", "--all" });
    defer all.deinit(gpa);
    try std.testing.expectEqualStrings(skill.text, all.stdout);

    const installed = try runAsGiven(gpa, io, tmp.dir, &.{ "skill", "--install", "skills" });
    defer installed.deinit(gpa);
    try std.testing.expectEqualStrings("wrote skills/zigdep/SKILL.md\n", installed.stdout);
    const stub = try tmp.dir.readFileAlloc(io, "skills/zigdep/SKILL.md", gpa, .limited(1 << 16));
    defer gpa.free(stub);
    try std.testing.expectEqualStrings(skill.stub, stub);
}

test "list and explain say what the zig's own std says, and explain exits 1 for a name not to write" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const found = try zig_env.find(gpa, arena, io, .{ .zig_exe = test_options.zig_exe });
    const version = found.version.?;

    const listed = try runIn(gpa, io, tmp.dir, &.{ "list", "std.mem.indexOf" });
    defer listed.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, listed.term);
    try std.testing.expectEqualStrings("std.mem.indexOf -> std.mem.find\n", listed.stdout);
    try std.testing.expectEqualStrings("", listed.stderr);

    // A name every release had, never marked, has no history to tell.
    const fine = try runIn(gpa, io, tmp.dir, &.{ "explain", "std.mem.eql", "@intCast" });
    defer fine.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, fine.term);
    try std.testing.expectEqualStrings(try arena.print("std.mem.eql: not deprecated in Zig {s}\n@intCast: not deprecated in Zig {s}\n", .{ version, version }), fine.stdout);

    // The history, of the releases zigdep was built with, whatever the Zig.
    const old = try runIn(gpa, io, tmp.dir, &.{ "explain", "std.mem.find", "builtin.os", "std.mem.split", "std.nothing" });
    defer old.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, old.term);
    try std.testing.expectEqualStrings(try arena.print(
        \\std.mem.find: not deprecated in Zig {s}
        \\  history: in 0.16.0 to now (of the releases from 0.11.0 to 0.17.1)
        \\builtin.os: deprecated in Zig {s}
        \\  use: builtin.target.os
        \\  removal: to be removed in 0.18.0
        \\  declared: in the `builtin` module the compiler writes
        \\  doc:
        \\    Deprecated; to be removed in 0.18.0. Use `target.os` instead.
        \\std.mem.split: Zig {s} has no `split` in `std.mem`
        \\  history: in 0.11.0 or before to 0.14.1, deprecated from 0.11.0 (use std.mem.splitSequence), a compile error from 0.14.0; gone in 0.15.1 (of the releases from 0.11.0 to 0.17.1)
        \\std.nothing: Zig {s} has no `nothing` in `std`
        \\
    , .{ version, version, version, version }), old.stdout);

    const usage_error = try runIn(gpa, io, tmp.dir, &.{"explain"});
    defer usage_error.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, usage_error.term);
    try std.testing.expectEqualStrings("zigdep: explain needs a name, such as std.mem.indexOf or @intFromEnum\n\n" ++ cli.usage, usage_error.stderr);

    // Nothing listed under a name: what it is, as explain says it, and
    // exit 1 for one that is gone or never was.
    const gone = try runIn(gpa, io, tmp.dir, &.{ "list", "std.io" });
    defer gone.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, gone.term);
    try std.testing.expectEqualStrings(try arena.print(
        \\std.io: Zig {s} has no `io` in `std`
        \\  history: in 0.11.0 or before to 0.15.2, deprecated from 0.15.1 (use std.Io); gone in 0.16.0 (of the releases from 0.11.0 to 0.17.1)
        \\
    , .{version}), gone.stdout);
    const typo = try runIn(gpa, io, tmp.dir, &.{ "list", "std.Bulid" });
    defer typo.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, typo.term);
    try std.testing.expectEqualStrings(try arena.print("std.Bulid: Zig {s} has no `Bulid` in `std`\n", .{version}), typo.stdout);
    const none = try runIn(gpa, io, tmp.dir, &.{ "list", "std.crypto" });
    defer none.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, none.term);
    try std.testing.expectEqualStrings(try arena.print("std.crypto: nothing under it is deprecated in Zig {s}\n", .{version}), none.stdout);
    // JSON stays JSON; what the name is goes beside it.
    const json = try runIn(gpa, io, tmp.dir, &.{ "list", "--format", "json", "std.Bulid" });
    defer json.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, json.term);
    try std.testing.expectEqualStrings("[]\n", json.stdout);
    try std.testing.expectEqualStrings(typo.stdout, json.stderr);
    const empty = try runIn(gpa, io, tmp.dir, &.{ "list", "." });
    defer empty.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, empty.term);

    // `builtin` is a zig's to write: with none to ask, said so.
    const lib_dir = Io.Dir.path.dirname(found.std_dir).?;
    const unwritten = try runAsGiven(gpa, io, tmp.dir, &.{ "explain", "--zig-lib-dir", lib_dir, "builtin.os" });
    defer unwritten.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, unwritten.term);
    try std.testing.expectEqualStrings("builtin.os: the `builtin` module is written by a zig, and there was none to ask: name one with --zig-exe\n", unwritten.stdout);
}

/// A file of a project that a document's console blocks are run in.
const ProjectFile = struct { path: []const u8, source: []const u8 };

/// The project the console blocks of the README and of the pages under
/// docs/ are run in, each block from this: a build.zig and two files that
/// use names Zig 0.17.1 has deprecated, and one it no longer has.
const readme_project = [_]ProjectFile{
    .{ .path = "build.zig", .source =
    \\const std = @import("std");
    \\
    \\pub fn build(b: *std.Build) void {
    \\    const exe = b.addExecutable(.{
    \\        .name = "words",
    \\        .root_module = b.createModule(.{
    \\            .root_source_file = b.path("src/main.zig"),
    \\            .target = b.graph.host,
    \\            .optimize = b.option(std.builtin.OptimizeMode, "optimize", "How to build") orelse .Debug,
    \\        }),
    \\    });
    \\    b.installArtifact(exe);
    \\}
    \\
    },
    .{ .path = "src/main.zig", .source =
    \\const std = @import("std");
    \\const text = @import("text.zig");
    \\
    \\pub fn main() !void {
    \\    const out = std.io.getStdOut().writer();
    \\    try out.print("{s}\n", .{text.first("a few words")});
    \\}
    \\
    },
    .{ .path = "src/text.zig", .source =
    \\const std = @import("std");
    \\
    \\/// The first word of `line`, or all of it.
    \\pub fn first(line: []const u8) []const u8 {
    \\    const end = std.mem.indexOfScalar(u8, line, ' ') orelse line.len;
    \\    return line[0..end];
    \\}
    \\
    \\/// The words of `line`, for the caller to free.
    \\pub fn words(gpa: std.mem.Allocator, line: []const u8) ![][]const u8 {
    \\    var list = std.array_list.Managed([]const u8).init(gpa);
    \\    errdefer list.deinit();
    \\    var it = std.mem.tokenizeScalar(u8, line, ' ');
    \\    while (it.next()) |word| try list.append(word);
    \\    return list.toOwnedSlice();
    \\}
    \\
    \\/// "<n> words", for the caller to free.
    \\pub fn count(gpa: std.mem.Allocator, n: usize) ![]u8 {
    \\    return std.fmt.allocPrint(gpa, "{d} words", .{n});
    \\}
    \\
    },
};

/// The project docs/findings.md's console blocks are run in: a build.zig
/// with two deprecated methods, each reached through a value, and two
/// files that each use a name Zig 0.17.1 no longer has. Nothing else in
/// it is reported, so a block shows one kind of finding alone.
const findings_project = [_]ProjectFile{
    .{ .path = "build.zig", .source =
    \\const std = @import("std");
    \\
    \\pub fn build(b: *std.Build) void {
    \\    const exe = b.addExecutable(.{
    \\        .name = "words",
    \\        .root_module = b.createModule(.{
    \\            .root_source_file = b.path("src/main.zig"),
    \\            .target = b.graph.host,
    \\        }),
    \\    });
    \\    if (b.lazyDependency("zlib", .{})) |zlib| {
    \\        exe.root_module.linkLibrary(zlib.artifact("z"));
    \\    }
    \\    const run = b.addRunArtifact(exe);
    \\    run.addDirectoryArg(b.path("data"));
    \\    b.step("run", "Count the words under data/").dependOn(&run.step);
    \\}
    \\
    },
    .{ .path = "src/main.zig", .source =
    \\const std = @import("std");
    \\const text = @import("text.zig");
    \\
    \\pub fn main() !void {
    \\    const out = std.io.getStdOut().writer();
    \\    try out.print("{d} words\n", .{text.count("a few words")});
    \\}
    \\
    },
    .{ .path = "src/text.zig", .source =
    \\const std = @import("std");
    \\
    \\/// How many words `line` holds, a space between each two.
    \\pub fn count(line: []const u8) usize {
    \\    var n: usize = 0;
    \\    var it = std.mem.split(u8, line, " ");
    \\    while (it.next()) |_| n += 1;
    \\    return n;
    \\}
    \\
    },
};

/// The project the console blocks of the document at `doc_path` are run in.
fn projectOf(doc_path: []const u8) []const ProjectFile {
    return if (std.mem.eql(u8, doc_path, "docs/findings.md")) &findings_project else &readme_project;
}

/// The documents whose console blocks are run: the README and every page
/// under docs/, by name.
fn documents(arena: std.mem.Allocator, io: Io) ![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    try paths.append(arena, "README.md");
    var dir = try Io.Dir.cwd().openDir(io, "docs", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".md")) try paths.append(arena, try arena.print("docs/{s}", .{entry.name}));
    }
    walk.sortUnique(&paths);
    return paths.items;
}

/// Writes `project` under `sub` of `dir`: a git work tree with all of it
/// committed where `committed`, for a command that asks git what changed.
fn writeProject(arena: std.mem.Allocator, io: Io, dir: Io.Dir, sub: []const u8, project: []const ProjectFile, committed: bool) !void {
    try dir.createDirPath(io, try arena.print("{s}/src", .{sub}));
    for (project) |file| try dir.writeFile(io, .{ .sub_path = try arena.print("{s}/{s}", .{ sub, file.path }), .data = file.source });
    if (!committed) return;
    var in = try dir.openDir(io, sub, .{});
    defer in.close(io);
    try gitIn(arena, io, in, &.{ "init", "-q", "." });
    try commitAll(arena, io, in);
}

/// `echo '<text>' >> <path>`, as a console block shows a line added to a
/// file: done here, with no shell.
fn appendShown(arena: std.mem.Allocator, io: Io, dir: Io.Dir, command: []const u8) !void {
    const open = "echo '";
    const close = "' >> ";
    const end = std.mem.find(u8, command, close) orelse return error.NotACommandTheTestRuns;
    const path = command[end + close.len ..];
    const before = try dir.readFileAlloc(io, path, arena, .limited(1 << 16));
    try dir.writeFile(io, .{ .sub_path = path, .data = try std.mem.concat(arena, u8, &.{ before, command[open.len..end], "\n" }) });
}

/// What `command`, as a console block shows it, prints in `dir`: all of
/// its stdout, then all of its stderr. Either `zigdep` and its arguments,
/// none of them quoted, or an `echo` that adds a line to a file.
fn printedBy(arena: std.mem.Allocator, io: Io, dir: Io.Dir, command: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, command, "echo '")) {
        try appendShown(arena, io, dir, command);
        return "";
    }
    var args: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, command, ' ');
    if (!std.mem.eql(u8, it.next() orelse "", "zigdep")) return error.NotACommandTheTestRuns;
    while (it.next()) |arg| try args.append(arena, arg);
    // `skill` reads no standard library, and takes no zig to ask.
    const skill_asked = args.items.len != 0 and std.mem.eql(u8, args.items[0], "skill");
    const ran = if (skill_asked) try runAsGiven(arena, io, dir, args.items) else try runIn(arena, io, dir, args.items);
    try std.testing.expect(ran.term == .exited);
    return std.mem.concat(arena, u8, &.{ ran.stdout, ran.stderr });
}

test "the console blocks of the README and of every page under docs/: each command prints what is shown under it" {
    const docs = @import("docs.zig");
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // What is shown is what the std of one Zig marks: build.zig.zon's.
    const found = try zig_env.find(arena, arena, io, .{ .zig_exe = test_options.zig_exe });
    if (!std.mem.eql(u8, found.version.?, test_options.minimum_zig_version)) return error.SkipZigTest;

    var blocks: usize = 0;
    var ok = true;
    for (try documents(arena, io)) |doc_path| {
        const doc = try Io.Dir.cwd().readFileAlloc(io, doc_path, arena, .limited(1 << 20));
        const all = try docs.shown(arena, doc);
        for (all, 0..) |shown, i| {
            // Each block starts from the project as it was, committed
            // where a command of it asks git what changed.
            if (shown.opens) blocks += 1;
            const sub = try arena.print("{d}", .{blocks});
            if (shown.opens) try writeProject(arena, io, tmp.dir, sub, projectOf(doc_path), docs.given(all, i, "--diff"));
            var dir = try tmp.dir.openDir(io, sub, .{});
            defer dir.close(io);
            const printed = printedBy(arena, io, dir, shown.command) catch |err| {
                std.debug.print("{s}:{d}: `{s}`: {t}\n", .{ doc_path, shown.line, shown.command, err });
                return err;
            };
            // Where the std is differs by machine: shown as a Linux package has it.
            const got = try std.mem.replaceOwned(u8, arena, printed, found.std_dir, "/usr/lib/zig/std");
            if (try docs.sameAs(arena, shown.printed, got)) continue;
            std.debug.print("{s}:{d}: `{s}` is shown printing:\n{s}and prints:\n{s}", .{ doc_path, shown.line, shown.command, shown.printed, got });
            ok = false;
        }
    }
    try std.testing.expect(ok);
    // The README's five and seven under docs/: the home page's and
    // agents.md's one, usage.md's three, findings.md's two.
    try std.testing.expect(blocks >= 12);
}

test {
    _ = @import("allow.zig");
    _ = @import("baseline.zig");
    _ = @import("builtins.zig");
    _ = @import("cases.zig");
    _ = @import("catalog.zig");
    _ = @import("check.zig");
    _ = @import("cli.zig");
    _ = @import("deprecated.zig");
    _ = @import("diff.zig");
    _ = @import("children.zig");
    _ = @import("docs.zig");
    _ = @import("fix.zig");
    _ = @import("golden.zig");
    _ = @import("history.zig");
    _ = @import("golden_gen.zig");
    _ = @import("history_gen.zig");
    _ = @import("index.zig");
    _ = @import("judge.zig");
    _ = @import("language.zig");
    _ = @import("markers.zig");
    _ = @import("overlay.zig");
    _ = @import("memmove.zig");
    _ = @import("forward.zig");
    _ = @import("mend.zig");
    _ = @import("query.zig");
    _ = @import("report.zig");
    _ = @import("skill.zig");
    _ = @import("slash.zig");
    _ = @import("versions.zig");
    _ = @import("walk.zig");
    _ = @import("world.zig");
    _ = @import("write.zig");
    _ = @import("zig_env.zig");
}

test "--zig: judged against a release of the history and said so; one it lacks is exit 2 naming those it has" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data =
        \\const std = @import("std");
        \\pub fn f(s: []const u8) usize {
        \\    _ = std.mem.split(u8, s, ",");
        \\    return std.mem.indexOf(u8, s, "x") orelse 0;
        \\}
        \\
    });
    // 0.12.0 had split, deprecated, and indexOf unmarked.
    const old = try runIn(gpa, io, tmp.dir, &.{ "--zig", "0.12.0", "a.zig" });
    defer old.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, old.term);
    try std.testing.expectEqualStrings("a.zig:3:17: deprecated: std.mem.split, use std.mem.splitSequence\n", old.stdout);
    try std.testing.expect(std.mem.startsWith(u8, old.stderr, "zigdep: judging against Zig 0.12.0 as zigdep's history has it, reading the std of Zig "));

    // 0.16.0 had split gone and indexOf deprecated; JSON names the release.
    const json = try runIn(gpa, io, tmp.dir, &.{ "--zig", "0.16.0", "--format", "json", "--summary", "a.zig" });
    defer json.deinit(gpa);
    try std.testing.expect(std.mem.find(u8, json.stdout, "\"rule\":\"removed\",\"item\":\"std.mem.split\"") != null);
    try std.testing.expect(std.mem.find(u8, json.stdout, "\"item\":\"std.mem.indexOf\"") != null);
    try std.testing.expect(std.mem.find(u8, json.stdout, "\"zig\":\"0.16.0\"") != null);
    // --summary says it in place of the line of its own.
    try std.testing.expect(std.mem.startsWith(u8, json.stderr, "zigdep: checked 1 file against Zig 0.16.0 as zigdep's history has it, reading the std of Zig "));

    const none = try runIn(gpa, io, tmp.dir, &.{ "--zig", "9.9.9", "a.zig" });
    defer none.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, none.term);
    try std.testing.expectEqualStrings("", none.stdout);
    try std.testing.expect(std.mem.find(u8, none.stderr, "--zig 9.9.9: the history this zigdep embeds has no such release. It has 0.11.0, 0.12.0, ") != null);
    try std.testing.expect(std.mem.find(u8, none.stderr, "--zig-lib-dir") != null);

    const fixing = try runIn(gpa, io, tmp.dir, &.{ "--zig", "0.16.0", "--fix", "a.zig" });
    defer fixing.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, fixing.term);
    try std.testing.expect(std.mem.startsWith(u8, fixing.stderr, "zigdep: --zig judges against a release other than the standard library read"));
}

test "no zig found: judged against build.zig.zon's release by the history alone, and said so" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "empty");
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data =
        \\const std = @import("std");
        \\pub fn f(s: []const u8) usize {
        \\    _ = std.mem.split(u8, s, ",");
        \\    return std.mem.indexOf(u8, s, "x") orelse 0;
        \\}
        \\
    });
    var environment = try std.testing.environ.createMap(gpa);
    defer environment.deinit();
    // A PATH with no zig on it.
    try environment.put("PATH", try tmp.dir.realPathFileAlloc(io, "empty", arena));
    _ = environment.swapRemove("ZIG_LIB_DIR");

    // No zon, no --zig: nothing to judge against.
    const nothing = try runWith(gpa, io, tmp.dir, &.{"a.zig"}, &environment);
    defer nothing.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, nothing.term);
    try std.testing.expect(std.mem.startsWith(u8, nothing.stderr, "zigdep: no zig to ask where its standard library is, and no release to judge against"));

    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = ".{ .name = .x, .version = \"0.0.0\", .minimum_zig_version = \"0.16.0\", .paths = .{\"\"} }\n" });
    const zon = try runWith(gpa, io, tmp.dir, &.{"a.zig"}, &environment);
    defer zon.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, zon.term);
    try std.testing.expectEqualStrings(
        \\a.zig:3:17: removed: std.mem.split was removed in 0.15.1 (deprecated since 0.11.0), use std.mem.splitSequence
        \\a.zig:4:20: deprecated: std.mem.indexOf, use std.mem.find
        \\
    , zon.stdout);
    try std.testing.expectEqualStrings("zigdep: no zig found, so judging against Zig 0.16.0 (build.zig.zon's minimum_zig_version) as zigdep's history has it, with no standard library: only std names written out in full are checked, and nothing of `builtin`\n", zon.stderr);

    // --zig names the release over the zon's.
    const named = try runWith(gpa, io, tmp.dir, &.{ "--zig", "0.12.0", "--summary", "a.zig" }, &environment);
    defer named.deinit(gpa);
    try std.testing.expectEqualStrings("a.zig:3:17: deprecated: std.mem.split, use std.mem.splitSequence\n", named.stdout);
    try std.testing.expectEqualStrings("zigdep: checked 1 file against Zig 0.12.0 as zigdep's history has it, with no zig found and no standard library read, 1 finding (deprecated 1)\n", named.stderr);

    // The zon is read as ZON: a comment that names the field is not it.
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data =
        \\.{
        \\    .name = .x,
        \\    // .minimum_zig_version = "0.11.0" was the first we built with
        \\    .minimum_zig_version = "0.16.0",
        \\    .version = "0.0.0",
        \\    .dependencies = .{ .y = .{ .url = "git+https://example.invalid/y#0", .hash = "y-0.0.0-x", .lazy = true } },
        \\    .paths = .{""},
        \\}
        \\
    });
    const commented = try runWith(gpa, io, tmp.dir, &.{"a.zig"}, &environment);
    defer commented.deinit(gpa);
    try std.testing.expectEqualStrings(zon.stdout, commented.stdout);
    try std.testing.expectEqualStrings(zon.stderr, commented.stderr);

    // A version that is no release is not taken for the newest.
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = ".{ .name = .x, .version = \"0.0.0\", .minimum_zig_version = \"abc\", .paths = .{\"\"} }\n" });
    const bad = try runWith(gpa, io, tmp.dir, &.{"a.zig"}, &environment);
    defer bad.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, bad.term);
    try std.testing.expectEqualStrings("", bad.stdout);
    try std.testing.expect(std.mem.startsWith(u8, bad.stderr, "zigdep: build.zig.zon's minimum_zig_version abc: the history this zigdep embeds has no such release. It has 0.11.0, "));
}
