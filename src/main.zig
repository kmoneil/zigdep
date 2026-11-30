//! The `zigdep` command: reports uses of names the Zig in use has
//! deprecated or removed, with what to use in their place.

const std = @import("std");
const Io = std.Io;

const build_options = @import("build_options");
const test_options = @import("test_options");
const baseline = @import("baseline.zig");
const check = @import("check.zig");
const diff = @import("diff.zig");
const fix = @import("fix.zig");
const history = @import("history.zig");
const Index = @import("index.zig").Index;
const query = @import("query.zig");
const report = @import("report.zig");
const skill = @import("skill.zig");
const walk = @import("walk.zig");
const World = @import("world.zig").World;
const zig_env = @import("zig_env.zig");

const usage =
    \\Usage: zigdep [--exclude <path>]... [--format <format>] [--summary]
    \\              [--only <name>] [--removed-by <version>] [--diff <ref>]
    \\              [--fix [--dry-run]] [--check | --update-baseline [--raise]]
    \\              [--zig-exe <path> | --zig-lib-dir <dir>] [--zig <version>]
    \\              <path>...
    \\       zigdep list [--format text|md|json] [<name>]
    \\       zigdep explain <name>...
    \\       zigdep skill [<topic>... | --all | --install <dir>]
    \\       zigdep --version | --help
    \\
    \\Checks each file named, and every .zig file under each directory named,
    \\for uses of names the Zig in use has deprecated or removed.
    \\Under a directory, hidden files and directories, symlinks, zig-out and
    \\zig-pkg are skipped.
    \\
    \\zigdep list prints every name the Zig in use deprecates and what to
    \\write in its place, a line each, or only <name> and what is under it:
    \\zigdep list std.Build. zigdep explain says what that Zig says of each
    \\name given, std.mem.indexOf or @intFromEnum, and exits 1 if one of them
    \\is deprecated or is not there. Both take --zig-exe and --zig-lib-dir.
    \\A file or directory named list, explain or skill is checked as ./list.
    \\
    \\zigdep skill prints what an AI agent needs to work with zigdep: when to
    \\ask it, how to read and fix a finding, and what it does not see. zigdep
    \\skill <topic> prints a part of it, --all the whole, and --install <dir>
    \\writes <dir>/zigdep/SKILL.md, which has the agent run zigdep skill, so
    \\it is never older than the zigdep installed.
    \\
    \\What is deprecated is read from the standard library of the Zig in use:
    \\the one the zig on the PATH says it has (zig env), unless ZIG_LIB_DIR or
    \\an option names another. With no zig at all, a check is judged by the
    \\history zigdep embeds alone, against --zig's release or the one
    \\build.zig.zon's minimum_zig_version names, and sees fewer names.
    \\
    \\  --exclude <path>      Skip this file or directory, named as zigdep
    \\                        prints paths: relative to the current directory.
    \\                        May be given more than once.
    \\  --format <format>     How to write reports: text (the default), github
    \\                        (GitHub Actions annotations) or json.
    \\  --summary             Then say on stderr how many files were checked,
    \\                        against which Zig, and what was reported.
    \\  --only <name>         Report only uses of this name and of what is
    \\                        under it: std.mem, or std.fs.path.
    \\  --removed-by <version>
    \\                        Report only uses of what the standard library
    \\                        says is gone by this Zig: 0.18.0.
    \\  --diff <ref>          Report only what is on a line changed since this
    \\                        commit, as git diff <ref> shows it: HEAD for
    \\                        what is not committed yet, origin/main... for a
    \\                        branch, from where it left origin/main. A file
    \\                        git does not track, and does not ignore, has
    \\                        every line changed. An allow comment is reported
    \\                        when its line or the one it excuses changed, and
    \\                        a parse error in a changed file always.
    \\  --fix                 Rewrite each use of a name that is the same
    \\                        declaration under a new name (std.mem.indexOf
    \\                        to std.mem.find), then report what is left. On
    \\                        stderr: how many it rewrote, and how many it
    \\                        left for a person and why.
    \\  --dry-run             With --fix: print the diff of what it would
    \\                        write, and write and report nothing.
    \\  --update-baseline     Write deprecated.baseline: for each file checked,
    \\                        each deprecated name it uses and how many
    \\                        times. For a tree that cannot be clean yet.
    \\                        Over one that is there it only takes counts
    \\                        down: it is not written if it would hold more.
    \\  --raise               With --update-baseline: let it hold more than it
    \\                        did, as when a new Zig deprecates more names.
    \\  --check               Pass over what deprecated.baseline holds: report
    \\                        a name's uses in a file only when there are
    \\                        more than it holds, and say where there are
    \\                        fewer.
    \\  --zig-exe <path>      Ask this zig where its standard library is, in
    \\                        place of the one on the PATH.
    \\  --zig-lib-dir <dir>   Read the standard library in <dir>/std, and ask
    \\                        no zig.
    \\  --zig <version>       Judge the code against this Zig release, as the
    \\                        history zigdep embeds has it, before that Zig
    \\                        is installed: what it deprecates, and what it no
    \\                        longer has. The standard library read still
    \\                        says what the code's names are.
    \\
    \\`// zigdep: allow deprecated <reason>` on the line above a use keeps it
    \\from being reported. One that suppresses nothing is reported itself.
    \\
    \\Exit status: 0 if nothing was reported, 1 if a finding or parse error
    \\was, 2 on a usage error, a path that could not be read or holds no .zig
    \\file to check, or with --diff when git cannot say what changed.
    \\
;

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
    const command = try parseArgs(arena, args);
    const from: From = switch (command) {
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

    const found = try stdDir(gpa, arena, io, .{
        .lib_dir = from.zig_lib_dir,
        .environment_lib_dir = init.environ_map.get("ZIG_LIB_DIR"),
        .zig_exe = from.zig_exe,
    }, command == .run) orelse return 2;
    const std_path = found.std_dir;
    const source = try stdSource(io, found) orelse return 2;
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
    if (!try judge(arena, io, &world, run, found)) return 2;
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
fn listTargets(arena: std.mem.Allocator, io: Io, run: Run) !?Listed {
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
fn checkFiles(gpa: std.mem.Allocator, io: Io, targets: []const Target, world: *World, run: Run, found: zig_env.Found, out: *Io.Writer) !bool {
    var unreadable = false;
    var reports: report.Out = .init(out, run.format);
    reports.zig = judgedName(world, found);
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
        held = try openBaseline(run_arena.allocator(), io, if (run.check) .check else .update) orelse return true;
        only.baseline = &held.?;
    }
    for (targets) |target| {
        if (try checkFile(gpa, io, target, world, run, only, if (reporting) &reports else null, out, &mended)) {
            checked += 1;
        } else unreadable = true;
    }
    if (reporting) try reports.end();
    try out.flush();
    if (run.fix) mended.say(run.dry_run);
    const closed = if (held) |*with| try closeBaseline(io, with, run, world) else true;
    if (run.summary) summarize(checked, run.diff, world, found, reports.tally);
    return unreadable or mended.failed or !closed;
}

/// Checks the file `target` names, after making `--fix`'s rewrites in it
/// when the run has them, and writes what is found to `reports` when
/// there is one. Returns false, having said why, if the file cannot be
/// read.
fn checkFile(gpa: std.mem.Allocator, io: Io, target: Target, world: *World, run: Run, only_run: check.Only, reports: ?*report.Out, out: *Io.Writer, mended: *Mended) !bool {
    const read = try readSource(gpa, io, Io.Dir.cwd(), target.path) orelse return false;
    defer gpa.free(read);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var only = only_run;
    if (target.changed) |some| only.changed = try diff.spans(arena, read, some);
    world.checked_path = target.path;
    defer world.checked_path = null;
    // What is checked: the file, or with --fix what it becomes.
    const source = if (run.fix) try mend(gpa, arena, io, target.path, read, world, run, &only, out, mended) else read;
    if (reports) |to| world.reported += try check.checkSource(gpa, target.path, source, world, only, to);
    return true;
}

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

/// Reads `deprecated.baseline` for a run in `mode`. A check needs one; an
/// update starts from nothing where there is none. Null, having said why,
/// when it cannot be used.
fn openBaseline(arena: std.mem.Allocator, io: Io, mode: baseline.Run.Mode) !?baseline.Run {
    var with: baseline.Run = .{ .arena = arena, .mode = mode };
    // Where it is read: a file named whole under here is held by its path
    // from here.
    with.here = std.process.currentPathAlloc(io, arena) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => null,
    };
    const text = Io.Dir.cwd().readFileAlloc(io, baseline.file_name, arena, .limited(1 << 26)) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        error.FileNotFound => {
            if (mode == .update) return with;
            std.debug.print("zigdep: no {s} here to check against: zigdep --update-baseline <paths> writes it\n", .{baseline.file_name});
            return null;
        },
        else => {
            std.debug.print("zigdep: {s}: {t}\n", .{ baseline.file_name, err });
            return null;
        },
    };
    var bad_line: usize = 0;
    with.held = baseline.Baseline.parse(arena, text, &bad_line) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.BadBaseline => {
            // What it held cannot be read, so an update takes in all
            // there is, as it does where there is none.
            if (mode == .update) {
                std.debug.print("zigdep: {s}:{d}: not a line of a baseline, so it is written anew from what is found\n", .{ baseline.file_name, bad_line });
                return with;
            }
            std.debug.print("zigdep: {s}:{d}: not a line of a baseline, which is a file, a name and a count with tabs between: zigdep --update-baseline writes it anew\n", .{ baseline.file_name, bad_line });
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
fn markGone(io: Io, with: *baseline.Run) !void {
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

/// Ends a run's dealings with the baseline: after a check, says on
/// stderr where there are more uses than it holds, and where fewer;
/// after an update, writes it. Returns false, having said why, if it
/// could not be written.
fn closeBaseline(io: Io, with: *baseline.Run, run: Run, world: *World) !bool {
    try markGone(io, with);
    if (with.mode == .update) {
        if (try refusedRise(with, run)) {
            // As a finding is: there are uses to fix.
            world.reported += 1;
            return true;
        }
        return writeBaseline(io, with);
    }
    for (with.over.items) |change| {
        std.debug.print("zigdep: {s}: {d} use{s} of {s}, and {s} holds {d}\n", .{
            change.path, change.now, if (change.now == 1) "" else "s", change.item, baseline.file_name, change.held,
        });
    }
    // Narrowed, the run did not see all a file has.
    if (run.only.prefix != null or run.only.removed_by != null) return true;
    const fell = try with.fell();
    if (fell.len == 0) return true;
    var gone: u64 = 0;
    for (fell, 0..) |change, i| {
        gone += change.held - change.now;
        if (i < fell_shown) std.debug.print("zigdep: {s}: {d} use{s} of {s} now, and {s} holds {d}\n", .{
            change.path, change.now, if (change.now == 1) "" else "s", change.item, baseline.file_name, change.held,
        });
    }
    if (fell.len > fell_shown) std.debug.print("zigdep: and {d} more like these\n", .{fell.len - fell_shown});
    std.debug.print("zigdep: {s} holds {d} use{s} that {s} gone: zigdep --update-baseline takes it down to what is left\n", .{
        baseline.file_name, gone, if (gone == 1) "" else "s", if (gone == 1) "is" else "are",
    });
    return true;
}

/// Whether an update is refused, having said why: a baseline that is
/// there is only taken down, so one that would hold more uses of a name
/// in a file than it does is not written, unless `--raise` lets them in.
fn refusedRise(with: *const baseline.Run, run: Run) !bool {
    if (!with.existed or run.raise) return false;
    const rose = try with.rose();
    if (rose.len == 0) return false;
    var more: u64 = 0;
    for (rose, 0..) |change, i| {
        more += change.now - change.held;
        if (i < fell_shown) std.debug.print("zigdep: {s}: {d} use{s} of {s}, and {s} holds {d}\n", .{
            change.path, change.now, if (change.now == 1) "" else "s", change.item, baseline.file_name, change.held,
        });
    }
    if (rose.len > fell_shown) std.debug.print("zigdep: and {d} more like these\n", .{rose.len - fell_shown});
    std.debug.print("zigdep: {s} is not written: it would hold {d} more use{s} than it does. Fix what was added, or let it in with --update-baseline --raise\n", .{
        baseline.file_name, more, if (more == 1) "" else "s",
    });
    return true;
}

/// Writes the baseline an update gives, and says what it holds. Returns
/// false, having said why, if it could not be written.
fn writeBaseline(io: Io, with: *baseline.Run) !bool {
    const arena = with.arena;
    const next = try with.updated();
    if (next.unwritable()) |bad| {
        std.debug.print("zigdep: {s} is not written: it cannot hold '{s}', which {s}: leave it out with --exclude, or rename it\n", .{ baseline.file_name, bad.name, bad.why });
        return false;
    }
    var text: Io.Writer.Allocating = .init(arena);
    try next.write(arena, &text.writer);
    // Whole or not at all: a baseline cut short by a full disk would read,
    // and fail the next check on every use it lost.
    replaceFile(io, baseline.file_name, text.written()) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => {
            std.debug.print("zigdep: {s}: {t}\n", .{ baseline.file_name, err });
            return false;
        },
    };
    const totals = next.totals();
    std.debug.print("zigdep: wrote {s}: {d} use{s} of deprecated names in {d} file{s}\n", .{
        baseline.file_name, totals.uses, if (totals.uses == 1) "" else "s", totals.files, if (totals.files == 1) "" else "s",
    });
    return true;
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

/// Makes the rewrites `--fix` makes in the file at `path`, whose text is
/// `source`, among what `only` takes: writes the file, or for a dry run
/// its diff to `out`. Returns the text the file has after, `source`
/// itself when nothing was written, and moves `only.changed` to go with
/// it.
fn mend(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: Io, path: []const u8, source: [:0]const u8, world: *World, run: Run, only: *check.Only, out: *Io.Writer, mended: *Mended) ![:0]const u8 {
    const fixed = check.fixSource(gpa, arena, source, world, only.*) catch |err| switch (err) {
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
    if (try isSymlink(io, path)) {
        std.debug.print("zigdep: {s}: a symlink, so not rewritten: --fix rewrites regular files only, so name the file it points to\n", .{path});
        mended.failed = true;
        return source;
    }
    if (run.dry_run) {
        try fix.writeDiff(arena, out, path, source, rewritten);
    } else replaceFile(io, path, rewritten) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => {
            std.debug.print("zigdep: {s}: {t}: not rewritten\n", .{ path, err });
            mended.failed = true;
            return source;
        },
    };
    mended.rewritten += fixed.rewritten;
    mended.files += 1;
    if (run.dry_run) return source;
    only.changed = fixed.changed;
    return rewritten;
}

/// Whether `path` is a symlink itself, rather than what it points to.
fn isSymlink(io: Io, path: []const u8) Io.Cancelable!bool {
    const stat = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.Canceled => |e| return e,
        // The write that follows says what is wrong with the path.
        else => return false,
    };
    return stat.kind == .sym_link;
}

/// Writes `text` as the file at `path`, whole or not at all: to a file
/// beside it, which then takes its name, and the permissions of the file
/// it replaces when there is one.
fn replaceFile(io: Io, path: []const u8, text: []const u8) !void {
    const cwd = Io.Dir.cwd();
    var options: Io.Dir.CreateFileAtomicOptions = .{ .replace = true };
    if (cwd.statFile(io, path, .{})) |stat| options.permissions = stat.permissions else |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    }
    var atomic = try cwd.createFileAtomic(io, path, options);
    defer atomic.deinit(io);
    var buffer: [4096]u8 = undefined;
    var writer = atomic.file.writer(io, &buffer);
    writer.interface.writeAll(text) catch return writer.err.?;
    writer.interface.flush() catch return writer.err.?;
    try atomic.replace(io);
}

/// Lists what the paths of `run` name into `files`, sorted, each file
/// once. Says of each path that cannot be read, or names nothing to
/// check, and returns whether there was one.
fn collect(arena: std.mem.Allocator, io: Io, cwd: Io.Dir, run: Run, files: *std.ArrayList([]const u8)) std.mem.Allocator.Error!bool {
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
    if (!walk.leaves(try Io.Dir.path.resolveAlloc(arena, &.{given}))) return given;
    if (here.* == null) here.* = std.process.currentPathAlloc(io, arena) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return given,
    };
    return try walk.fromHere(arena, here.*.?, given) orelse given;
}

/// Answers `zigdep explain` and `zigdep list`. Returns whether every name
/// explained is one to write.
fn answerAsk(arena: std.mem.Allocator, world: *World, zig: query.Zig, ask: Ask, out: *Io.Writer) !bool {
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
    writeAgainst(world, found);
    std.debug.print(", {f}", .{tally});
    // Names declared in them are not checked, and nothing else says so.
    const unparsed = world.index.unparsed;
    if (unparsed > 0) std.debug.print("; {d} file{s} of the std read did not parse, so the names in {s} are not checked", .{
        unparsed, if (unparsed == 1) "" else "s", if (unparsed == 1) "it" else "them",
    });
    std.debug.print("\n", .{});
}

/// What the code is judged against, on stderr: the Zig whose std was
/// read, and before it the release `--zig` names.
fn writeAgainst(world: *const World, found: zig_env.Found) void {
    if (world.target) |target| {
        const release = world.past.?.found.?.table.releases[target];
        if (found.how == .none) return std.debug.print("Zig {s} as zigdep's history has it, with no zig found and no standard library read", .{release});
        std.debug.print("Zig {s} as zigdep's history has it, reading the std of ", .{release});
    }
    if (found.version) |version| {
        std.debug.print("Zig {s} ({s})", .{ version, found.std_dir });
    } else std.debug.print("the std in {s}", .{found.std_dir});
}

/// With `--zig`, sets `world` to judge against that release of the history
/// this zigdep embeds, and says so unless `--summary` will. False, having
/// said which releases it has, when it has no such one.
fn judge(arena: std.mem.Allocator, io: Io, world: *World, run: Run, found: zig_env.Found) !bool {
    if (found.how == .none and (run.fix or run.update_baseline)) {
        std.debug.print("zigdep: no zig found: --fix and --update-baseline go with the Zig the code is built with\n", .{});
        return false;
    }
    const from_zon = run.zig == null and found.how == .none;
    const version = run.zig orelse if (!from_zon) return true else try zonVersion(arena, io) orelse {
        std.debug.print("zigdep: no zig to ask where its standard library is, and no release to judge against: put zig on the PATH, name one with --zig-exe or its lib directory with --zig-lib-dir, or name a release with --zig (or run where build.zig.zon has a minimum_zig_version) to judge by zigdep's history alone\n", .{});
        return false;
    };
    const table = history.load(arena) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.NotAHistory => {
            std.debug.print("zigdep: --zig: the history this zigdep embeds cannot be read\n", .{});
            return false;
        },
    };
    const release = releaseFor(table, version, from_zon) orelse return false;
    world.judgeAgainst(table, release);
    // Not the Zig that will build the code, so said every run.
    if (!run.summary) sayJudged(world, found, from_zon);
    return true;
}

/// The release of `table` that `version` names, where a zon's may be a
/// dev build of it. Null, having said which it has, when it has none.
fn releaseFor(table: history.Table, version: []const u8, from_zon: bool) ?u8 {
    if (history.releaseNamed(table, version)) |release| return release;
    // A version that does not parse is no release: not the newest.
    if (from_zon) if (check.parseVersion(version)) |parsed| if (history.releaseOf(table, parsed)) |release| return release;
    std.debug.print("zigdep: {s} {s}: the history this zigdep embeds has no such release. It has ", .{ if (from_zon) "build.zig.zon's minimum_zig_version" else "--zig", version });
    for (table.releases, 0..) |name, i| std.debug.print("{s}{s}", .{ if (i == 0) "" else ", ", name });
    std.debug.print(". For any other Zig, name its standard library with --zig-lib-dir.\n", .{});
    return null;
}

/// The line that says what the run is judged against, when `--summary`
/// does not.
fn sayJudged(world: *const World, found: zig_env.Found, from_zon: bool) void {
    if (found.how == .none) {
        std.debug.print("zigdep: no zig found, so judging against Zig {s}{s} as zigdep's history has it, with no standard library: only std names written out in full are checked, and nothing of `builtin`\n", .{
            world.past.?.found.?.table.releases[world.target.?], if (from_zon) " (build.zig.zon's minimum_zig_version)" else "",
        });
        return;
    }
    std.debug.print("zigdep: judging against ", .{});
    writeAgainst(world, found);
    std.debug.print("\n", .{});
}

/// The `minimum_zig_version` of the build.zig.zon in the current
/// directory, if there is one that has it. Read as ZON, so a comment that
/// names the field is not it; a zon that does not parse has none.
fn zonVersion(arena: std.mem.Allocator, io: Io) !?[]const u8 {
    const text = Io.Dir.cwd().readFileAllocOptions(io, "build.zig.zon", arena, .limited(1 << 20), .of(u8), 0) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return null,
    };
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const zon = std.zon.parse.fromSlice(struct { minimum_zig_version: ?[]const u8 = null }, .{
        // Its scratch too: a run reads one zon, once.
        .gpa = arena,
        .arena = arena,
        .source = text,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.ParseZon => return null,
    };
    return zon.minimum_zig_version;
}

/// The Zig release the code is judged against, for JSON: `--zig`'s, or
/// that of the std read.
fn judgedName(world: *const World, found: zig_env.Found) ?[]const u8 {
    const target = world.target orelse return found.version;
    return world.past.?.found.?.table.releases[target];
}

/// The standard library to read: what `found` names, or with no zig found
/// an empty one. Null, having said why, when the directory cannot be
/// opened.
fn stdSource(io: Io, found: zig_env.Found) !?@import("index.zig").Source {
    if (found.how == .none) return .{ .memory = &.{.{ .path = "std.zig", .text = "" }} };
    const dir = Io.Dir.cwd().openDir(io, found.std_dir, .{}) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => {
            std.debug.print("zigdep: {s}: {t}\n", .{ found.std_dir, err });
            return null;
        },
    };
    return .{ .dir = .{ .io = io, .dir = dir } };
}

/// The directory of the standard library to read, or null, having said
/// why, when there is none to be found. A check with no zig found and none
/// named gets none (`how == .none`), and is judged by the history alone.
fn stdDir(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: Io, options: zig_env.Options, checking: bool) !?zig_env.Found {
    return zig_env.find(gpa, arena, io, options) catch |err| switch (err) {
        error.ZigNotFound => {
            if (checking and options.zig_exe == null) return .{ .std_dir = "", .version = null, .how = .none };
            std.debug.print("zigdep: no zig to ask where its standard library is ({s}): put zig on the PATH, name one with --zig-exe, or name its lib directory with --zig-lib-dir or ZIG_LIB_DIR\n", .{options.zig_exe orelse "zig"});
            return null;
        },
        error.ZigEnvUnreadable => {
            std.debug.print("zigdep: `{s} env` did not say where its standard library is: name its lib directory with --zig-lib-dir or ZIG_LIB_DIR\n", .{options.zig_exe orelse "zig"});
            return null;
        },
        else => |e| return e,
    };
}

/// A command that is not a run: the usage, the version, or why the command
/// line cannot be run. Returns the exit status.
fn answer(out: *Io.Writer, command: Command) !u8 {
    switch (command) {
        .run, .ask, .skill => unreachable,
        .help => try out.writeAll(usage),
        .version => try out.print("zigdep {s}\n", .{build_options.version}),
        .usage_error => |message| {
            if (message.len > 0) std.debug.print("zigdep: {s}\n\n", .{message});
            std.debug.print("{s}", .{usage});
            return 2;
        },
    }
    try out.flush();
    return 0;
}

/// `zigdep skill`: prints what of the guide was asked for, or installs
/// the stub that hands over to it. Returns the exit status.
fn printSkill(arena: std.mem.Allocator, io: Io, out: *Io.Writer, what: Skill) !u8 {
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

/// What of the guide `zigdep skill` asks for.
const Skill = union(enum) {
    /// The guide with its topics left out.
    short,
    all,
    /// Each a topic the guide has.
    topics: []const []const u8,
    /// The directory to write `zigdep/SKILL.md` under.
    install: []const u8,
};

/// What the command line asks for.
const Command = union(enum) {
    run: Run,
    ask: Ask,
    skill: Skill,
    help,
    version,
    /// Why the command line cannot be run; empty when the usage alone says.
    usage_error: []const u8,
};

/// Which standard library to read.
const From = struct {
    zig_exe: ?[]const u8,
    zig_lib_dir: ?[]const u8,
};

/// `zigdep explain <name>...` or `zigdep list [<prefix>]`.
const Ask = struct {
    what: union(enum) {
        explain: []const []const u8,
        list: ?[]const u8,
    },
    format: query.ListFormat = .text,
    zig_exe: ?[]const u8 = null,
    zig_lib_dir: ?[]const u8 = null,
};

/// A run over paths, and the options that take a value.
const Run = struct {
    paths: []const []const u8 = &.{},
    /// Cleaned, as `walk.collect` cleans the paths it lists.
    excludes: []const []const u8 = &.{},
    zig_exe: ?[]const u8 = null,
    zig_lib_dir: ?[]const u8 = null,
    /// `--zig`: the release of the history to judge against.
    zig: ?[]const u8 = null,
    format: report.Format = .text,
    summary: bool = false,
    only: check.Only = .{},
    /// Report only what is on a line changed since this commit.
    diff: ?[]const u8 = null,
    /// Rewrite the uses that are a rename, then check what is left.
    fix: bool = false,
    /// With `fix`: print the diff of what it would write, and write and
    /// report nothing.
    dry_run: bool = false,
    /// Pass over what `deprecated.baseline` holds.
    check: bool = false,
    /// Write `deprecated.baseline` from what is found.
    update_baseline: bool = false,
    /// With `update_baseline`: let it hold more than it did.
    raise: bool = false,
};

/// `-h` and `--help`, `--version`, and an unknown option take effect where
/// they stand; anything after them is not read.
fn parseArgs(arena: std.mem.Allocator, args: []const []const u8) std.mem.Allocator.Error!Command {
    if (args.len > 0) {
        if (std.mem.eql(u8, args[0], "explain")) return parseAsk(arena, .explain, args[1..]);
        if (std.mem.eql(u8, args[0], "list")) return parseAsk(arena, .list, args[1..]);
        if (std.mem.eql(u8, args[0], "skill")) return parseSkill(arena, args[1..]);
    }
    return parseRun(arena, args);
}

/// `zigdep skill`, given what follows that word.
fn parseSkill(arena: std.mem.Allocator, args: []const []const u8) std.mem.Allocator.Error!Command {
    const takes = "zigdep skill takes topics, --all or --install <dir>, or nothing";
    if (args.len == 0) return .{ .skill = .short };
    if (std.mem.eql(u8, args[0], "-h") or std.mem.eql(u8, args[0], "--help")) return .help;
    if (std.mem.eql(u8, args[0], "--all")) return if (args.len == 1) .{ .skill = .all } else .{ .usage_error = takes };
    var i: usize = 0;
    if (optionValue(args, &i, "--install")) |dir| {
        if (dir.len == 0) return .{ .usage_error = "--install needs a directory, such as .claude/skills" };
        return if (i + 1 == args.len) .{ .skill = .{ .install = dir } } else .{ .usage_error = takes };
    }
    for (args) |name| {
        if (name.len > 0 and name[0] == '-') return .{ .usage_error = takes };
        if (skill.partOf(name) == null)
            return .{ .usage_error = try arena.print("zigdep skill has no topic '{s}'; it has {s}", .{ name, try skill.names(arena) }) };
    }
    return .{ .skill = .{ .topics = args } };
}

/// The command line of a check.
fn parseRun(arena: std.mem.Allocator, args: []const []const u8) std.mem.Allocator.Error!Command {
    var paths: std.ArrayList([]const u8) = .empty;
    var excludes: std.ArrayList([]const u8) = .empty;
    var run: Run = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) return .help;
        if (std.mem.eql(u8, arg, "--version")) return .version;
        if (switched(&run, arg)) continue;
        const valued = optionWithValue(args, &i) orelse {
            if (arg.len > 1 and arg[0] == '-') return .{ .usage_error = try arena.print("unknown option '{s}'", .{arg}) };
            try paths.append(arena, arg);
            continue;
        };
        if (valued.value.len == 0) return .{ .usage_error = valued.option.needs() };
        if (try set(arena, &run, &excludes, valued.option, valued.value)) |why| return .{ .usage_error = why };
    }
    run.paths = paths.items;
    run.excludes = excludes.items;
    return whole(run);
}

/// `run` as a command, or what is wrong with it as a whole.
fn whole(run: Run) Command {
    if (run.paths.len == 0) return .{ .usage_error = "" };
    if (dryRunWith(run)) |why| return .{ .usage_error = why };
    if (run.check and run.update_baseline) return .{ .usage_error = "--check reads the baseline and --update-baseline writes it: give one" };
    if (run.raise and !run.update_baseline) return .{ .usage_error = "--raise goes with --update-baseline: it lets the baseline hold more than it did" };
    if (narrowedBaseline(run)) return .{ .usage_error = "--update-baseline writes all a file has: it does not go with --only, --removed-by or --diff" };
    if (run.zig != null and (run.fix or run.update_baseline))
        return .{ .usage_error = "--zig judges against a release other than the standard library read: --fix and --update-baseline go with that Zig installed" };
    return .{ .run = run };
}

/// Why `--dry-run` does not go with what else `run` asks, if it does not.
fn dryRunWith(run: Run) ?[]const u8 {
    if (!run.dry_run) return null;
    if (!run.fix) return "--dry-run goes with --fix: it shows what --fix would write";
    if (run.format != .text) return "--dry-run prints a diff, not reports: --format does not go with it";
    if (run.check or run.update_baseline) return "--dry-run writes and reports nothing, so it does not go with --check or --update-baseline";
    return null;
}

/// Whether `run` writes the baseline from less than all a file has.
fn narrowedBaseline(run: Run) bool {
    return run.update_baseline and (run.only.prefix != null or run.only.removed_by != null or run.diff != null);
}

/// Sets in `run` what `arg` asks for, if it is an option that takes no
/// value, and says whether it was.
fn switched(run: *Run, arg: []const u8) bool {
    const options = [_]struct { []const u8, *bool }{
        .{ "--summary", &run.summary },
        .{ "--fix", &run.fix },
        .{ "--dry-run", &run.dry_run },
        .{ "--check", &run.check },
        .{ "--update-baseline", &run.update_baseline },
        .{ "--raise", &run.raise },
    };
    for (options) |option| {
        if (!std.mem.eql(u8, arg, option[0])) continue;
        option[1].* = true;
        return true;
    }
    return false;
}

/// The command line of `zigdep explain` and `zigdep list`, after that word.
fn parseAsk(arena: std.mem.Allocator, which: Asked, args: []const []const u8) std.mem.Allocator.Error!Command {
    var names: std.ArrayList([]const u8) = .empty;
    var ask: Ask = .{ .what = undefined };
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) return .help;
        const valued = optionWithValue(args, &i) orelse {
            if (arg.len > 1 and arg[0] == '-') return .{ .usage_error = try arena.print("unknown option '{s}'", .{arg}) };
            try names.append(arena, arg);
            continue;
        };
        if (valued.value.len == 0) return .{ .usage_error = valued.option.needs() };
        if (try setAsk(arena, &ask, which, valued.option, valued.value)) |why| return .{ .usage_error = why };
    }
    if (setNames(&ask, which, names.items)) |why| return .{ .usage_error = why };
    return .{ .ask = ask };
}

/// Sets what `ask` is of from the names given to `which`. Returns why
/// they will not do, or null.
fn setNames(ask: *Ask, which: Asked, names: []const []const u8) ?[]const u8 {
    switch (which) {
        .explain => {
            if (names.len == 0) return "explain needs a name, such as std.mem.indexOf or @intFromEnum";
            ask.what = .{ .explain = names };
        },
        .list => {
            if (names.len > 1) return "list takes one name to list what is under, such as std.Build";
            const name = if (names.len == 1) std.mem.trimEnd(u8, names[0], ".") else null;
            if (name != null and name.?.len == 0) return "list takes a name to list what is under, such as std.Build, or none for every name";
            ask.what = .{ .list = name };
        },
    }
    return null;
}

const Asked = enum { explain, list };

/// Sets in `ask` what `option` given `value` asks for. Returns why it will
/// not do, or null.
fn setAsk(arena: std.mem.Allocator, ask: *Ask, which: Asked, option: Valued, value: []const u8) std.mem.Allocator.Error!?[]const u8 {
    switch (option) {
        .zig_exe => ask.zig_exe = value,
        .zig_lib_dir => ask.zig_lib_dir = value,
        .format => {
            if (which != .list) return "explain has one format: --format is list's";
            ask.format = std.meta.stringToEnum(query.ListFormat, value) orelse
                return try arena.print("list's --format takes text, md or json, not '{s}'", .{value});
        },
        .exclude, .only, .removed_by, .diff, .zig => return try arena.print("{s} is an option of a check, not of {t}", .{ option.flag(), which }),
    }
    return null;
}

/// Sets in `run`, or adds to `excludes`, what `option` given `value` asks
/// for. Returns why the value will not do, or null.
fn set(arena: std.mem.Allocator, run: *Run, excludes: *std.ArrayList([]const u8), option: Valued, value: []const u8) std.mem.Allocator.Error!?[]const u8 {
    switch (option) {
        .exclude => try excludes.append(arena, try Io.Dir.path.resolveAlloc(arena, &.{value})),
        .zig_exe => run.zig_exe = value,
        .zig_lib_dir => run.zig_lib_dir = value,
        .format => run.format = std.meta.stringToEnum(report.Format, value) orelse
            return try arena.print("--format takes text, github or json, not '{s}'", .{value}),
        // `std.mem.` is `std.mem`.
        .only => run.only.prefix = std.mem.trimEnd(u8, value, "."),
        .removed_by => run.only.removed_by = check.parseVersion(value) orelse
            return try arena.print("--removed-by takes a Zig version such as 0.18.0, not '{s}'", .{value}),
        .diff => run.diff = value,
        .zig => run.zig = value,
    }
    return null;
}

/// The options that take a value.
const Valued = enum {
    exclude,
    zig_exe,
    zig_lib_dir,
    format,
    only,
    removed_by,
    diff,
    zig,

    fn flag(option: Valued) []const u8 {
        return switch (option) {
            .exclude => "--exclude",
            .zig_exe => "--zig-exe",
            .zig_lib_dir => "--zig-lib-dir",
            .format => "--format",
            .only => "--only",
            .removed_by => "--removed-by",
            .diff => "--diff",
            .zig => "--zig",
        };
    }

    /// What to say when the value is missing.
    fn needs(option: Valued) []const u8 {
        return switch (option) {
            .exclude => "--exclude needs a path",
            .zig_exe => "--zig-exe needs a path",
            .zig_lib_dir => "--zig-lib-dir needs a directory",
            .format => "--format needs text, github or json",
            .only => "--only needs a name, such as std.mem",
            .removed_by => "--removed-by needs a Zig version, such as 0.18.0",
            .diff => "--diff needs a commit: HEAD, origin/main, a hash",
            .zig => "--zig needs a Zig release, such as 0.16.0",
        };
    }
};

/// The option `args[i.*]` is, if it is one that takes a value, and the
/// value: "" when it is missing.
fn optionWithValue(args: []const []const u8, i: *usize) ?struct { option: Valued, value: []const u8 } {
    for (std.enums.values(Valued)) |option| {
        if (optionValue(args, i, option.flag())) |value| return .{ .option = option, .value = value };
    }
    return null;
}

/// The value of option `name` if `args[i.*]` is it, given as `name value`
/// or `name=value`; "" when the value is missing. Moves `i` past a value
/// given on its own.
fn optionValue(args: []const []const u8, i: *usize, name: []const u8) ?[]const u8 {
    const arg = args[i.*];
    if (std.mem.eql(u8, arg, name)) {
        i.* += 1;
        return if (i.* < args.len) args[i.*] else "";
    }
    return std.mem.cutPrefix(u8, std.mem.cutPrefix(u8, arg, name) orelse return null, "=");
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
    try std.testing.expectEqualStrings(usage, help.stdout);

    const none = try runIn(gpa, io, tmp.dir, &.{});
    defer none.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, none.term);
    try std.testing.expectEqualStrings("", none.stdout);
    try std.testing.expectEqualStrings(usage, none.stderr);

    const unknown = try runIn(gpa, io, tmp.dir, &.{ "--formats", "src" });
    defer unknown.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, unknown.term);
    try std.testing.expectEqualStrings("zigdep: unknown option '--formats'\n\n" ++ usage, unknown.stderr);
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
    try std.testing.expectEqualStrings("zigdep: lib" ++ Io.Dir.path.sep_str ++ "std: no std.zig there that parses, so it is not a standard library this zigdep can read\n", empty.stderr);

    // One that is not there at all.
    const missing = try runAsGiven(gpa, io, tmp.dir, &.{ "a.zig", "--zig-lib-dir", "nowhere" });
    defer missing.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, missing.term);
    try std.testing.expectEqualStrings("zigdep: nowhere" ++ Io.Dir.path.sep_str ++ "std: FileNotFound\n", missing.stderr);
}

test "parseArgs: paths and excludes, in any order" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const run = (try parseArgs(arena, &.{ "src", "--exclude", "./_tmp/", "--exclude=src/vendor", "build.zig" })).run;
    try std.testing.expectEqual(2, run.paths.len);
    try std.testing.expectEqualStrings("src", run.paths[0]);
    try std.testing.expectEqualStrings("build.zig", run.paths[1]);
    try std.testing.expectEqual(2, run.excludes.len);
    try std.testing.expectEqualStrings("_tmp", run.excludes[0]);
    try std.testing.expectEqualStrings(try Io.Dir.path.resolveAlloc(arena, &.{"src/vendor"}), run.excludes[1]);
    try std.testing.expectEqual(null, run.zig_exe);
    try std.testing.expectEqual(null, run.zig_lib_dir);

    const named = (try parseArgs(arena, &.{ "--zig-exe", "/opt/zig/zig", "src", "--zig-lib-dir=/opt/zig/lib" })).run;
    try std.testing.expectEqualStrings("/opt/zig/zig", named.zig_exe.?);
    try std.testing.expectEqualStrings("/opt/zig/lib", named.zig_lib_dir.?);
    try std.testing.expectEqualStrings("--zig-exe needs a path", (try parseArgs(arena, &.{ "src", "--zig-exe" })).usage_error);
    try std.testing.expectEqualStrings("--zig-lib-dir needs a directory", (try parseArgs(arena, &.{ "src", "--zig-lib-dir=" })).usage_error);
}

test "parseArgs: --format, --summary, --only and --removed-by" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plain = (try parseArgs(arena, &.{"src"})).run;
    try std.testing.expectEqual(.text, plain.format);
    try std.testing.expect(!plain.summary);
    try std.testing.expectEqual(null, plain.only.prefix);
    try std.testing.expectEqual(null, plain.only.removed_by);

    try std.testing.expectEqual(.github, (try parseArgs(arena, &.{ "--format", "github", "src" })).run.format);
    try std.testing.expectEqual(.json, (try parseArgs(arena, &.{ "src", "--format=json" })).run.format);
    try std.testing.expect((try parseArgs(arena, &.{ "src", "--summary" })).run.summary);
    try std.testing.expectEqualStrings("--format takes text, github or json, not 'xml'", (try parseArgs(arena, &.{ "--format", "xml", "src" })).usage_error);
    try std.testing.expectEqualStrings("--format needs text, github or json", (try parseArgs(arena, &.{ "src", "--format" })).usage_error);

    const narrowed = (try parseArgs(arena, &.{ "--only", "std.mem.", "src", "--removed-by=0.18" })).run;
    try std.testing.expectEqualStrings("std.mem", narrowed.only.prefix.?);
    try std.testing.expectEqual(std.SemanticVersion{ .major = 0, .minor = 18, .patch = 0 }, narrowed.only.removed_by.?);
    try std.testing.expectEqualStrings("--removed-by takes a Zig version such as 0.18.0, not 'next'", (try parseArgs(arena, &.{ "src", "--removed-by", "next" })).usage_error);
    try std.testing.expectEqualStrings("--only needs a name, such as std.mem", (try parseArgs(arena, &.{ "src", "--only" })).usage_error);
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
    const lib_std = try Io.Dir.path.join(gpa, &.{ "lib", "std" });
    defer gpa.free(lib_std);
    const said = try gpa.print("zigdep: checked 1 file against the std in {s}, no findings; 1 file of the std read did not parse, so the names in it are not checked\n", .{lib_std});
    defer gpa.free(said);
    try std.testing.expectEqualStrings(said, ran.stderr);
}

test "--fix rewrites the renames and reports what is left; --dry-run shows the diff and writes nothing" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const before =
        \\const std = @import("std");
        \\pub fn f(buf: []u8, text: []const u8) void {
        \\    _ = std.mem.indexOfScalar(u8, text, ' ');
        \\    std.mem.copyForwards(u8, buf, text);
        \\}
        \\
    ;
    const after =
        \\const std = @import("std");
        \\pub fn f(buf: []u8, text: []const u8) void {
        \\    _ = std.mem.findScalar(u8, text, ' ');
        \\    std.mem.copyForwards(u8, buf, text);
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
        \\ pub fn f(buf: []u8, text: []const u8) void {
        \\-    _ = std.mem.indexOfScalar(u8, text, ' ');
        \\+    _ = std.mem.findScalar(u8, text, ' ');
        \\     std.mem.copyForwards(u8, buf, text);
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
    try std.testing.expectEqualStrings("a.zig:4:13: deprecated: std.mem.copyForwards: use @memmove instead\n", fixed.stdout);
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
        // git takes it for binary: a NUL byte. It no longer parses.
        .{ .path = "nul.zig", .before = "pub fn f() void {}\n", .after = "pub fn f() void {}\nconst s = \"\x00\";\n" },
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
        \\nul.zig:2:11: error: expected expression, found 'invalid token'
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

test "parseArgs: --diff" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("origin/main", (try parseArgs(arena, &.{ "--diff", "origin/main", "src" })).run.diff.?);
    try std.testing.expectEqualStrings("HEAD", (try parseArgs(arena, &.{ "src", "--diff=HEAD", "--fix", "--check" })).run.diff.?);
    try std.testing.expectEqual(null, (try parseArgs(arena, &.{"src"})).run.diff);
    try std.testing.expectEqualStrings("--diff needs a commit: HEAD, origin/main, a hash", (try parseArgs(arena, &.{ "src", "--diff" })).usage_error);
    try std.testing.expectEqualStrings("--update-baseline writes all a file has: it does not go with --only, --removed-by or --diff", (try parseArgs(arena, &.{ "--update-baseline", "--diff", "HEAD", "src" })).usage_error);
    try std.testing.expectEqualStrings("--diff is an option of a check, not of list", (try parseArgs(arena, &.{ "list", "--diff", "HEAD" })).usage_error);
}

test "parseArgs: --check and --update-baseline" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expect((try parseArgs(arena, &.{ "--check", "src" })).run.check);
    try std.testing.expect((try parseArgs(arena, &.{ "src", "--update-baseline" })).run.update_baseline);
    try std.testing.expect((try parseArgs(arena, &.{ "src", "--check", "--fix", "--only", "std.mem" })).run.check);
    try std.testing.expectEqualStrings("--check reads the baseline and --update-baseline writes it: give one", (try parseArgs(arena, &.{ "--check", "--update-baseline", "src" })).usage_error);
    try std.testing.expectEqualStrings("--dry-run writes and reports nothing, so it does not go with --check or --update-baseline", (try parseArgs(arena, &.{ "--fix", "--dry-run", "--check", "src" })).usage_error);
    try std.testing.expectEqualStrings("--update-baseline writes all a file has: it does not go with --only, --removed-by or --diff", (try parseArgs(arena, &.{ "--update-baseline", "--only", "std.mem", "src" })).usage_error);
    try std.testing.expect((try parseArgs(arena, &.{ "--update-baseline", "--raise", "src" })).run.raise);
    try std.testing.expectEqualStrings("--raise goes with --update-baseline: it lets the baseline hold more than it did", (try parseArgs(arena, &.{ "--check", "--raise", "src" })).usage_error);
}

test "parseArgs: --fix, and --dry-run with it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expect(!(try parseArgs(arena, &.{"src"})).run.fix);
    const fixing = (try parseArgs(arena, &.{ "src", "--fix" })).run;
    try std.testing.expect(fixing.fix and !fixing.dry_run);
    const dry = (try parseArgs(arena, &.{ "--dry-run", "--fix", "src" })).run;
    try std.testing.expect(dry.fix and dry.dry_run);
    try std.testing.expectEqualStrings("--dry-run goes with --fix: it shows what --fix would write", (try parseArgs(arena, &.{ "--dry-run", "src" })).usage_error);
}

test "parseArgs: skill" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const takes = "zigdep skill takes topics, --all or --install <dir>, or nothing";

    try std.testing.expect((try parseArgs(arena, &.{"skill"})).skill == .short);
    try std.testing.expect((try parseArgs(arena, &.{ "skill", "--all" })).skill == .all);
    try std.testing.expectEqualStrings(".claude/skills", (try parseArgs(arena, &.{ "skill", "--install", ".claude/skills" })).skill.install);
    try std.testing.expectEqualStrings("out", (try parseArgs(arena, &.{ "skill", "--install=out" })).skill.install);
    const topics = (try parseArgs(arena, &.{ "skill", "fix", "allow" })).skill.topics;
    try std.testing.expectEqual(2, topics.len);
    try std.testing.expectEqualStrings("allow", topics[1]);

    try std.testing.expectEqualStrings(takes, (try parseArgs(arena, &.{ "skill", "--all", "fix" })).usage_error);
    try std.testing.expectEqualStrings(takes, (try parseArgs(arena, &.{ "skill", "--install", "a", "b" })).usage_error);
    try std.testing.expectEqualStrings(takes, (try parseArgs(arena, &.{ "skill", "--everything" })).usage_error);
    try std.testing.expectEqualStrings("--install needs a directory, such as .claude/skills", (try parseArgs(arena, &.{ "skill", "--install" })).usage_error);
    try std.testing.expectEqualStrings("zigdep skill has no topic 'fixes'; it has findings, fix, allow, baseline, output, build", (try parseArgs(arena, &.{ "skill", "fixes" })).usage_error);
    try std.testing.expectEqualStrings("skill", (try parseArgs(arena, &.{ "src", "skill" })).run.paths[1]);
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
    try std.testing.expectEqualStrings("wrote skills" ++ Io.Dir.path.sep_str ++ "zigdep" ++ Io.Dir.path.sep_str ++ "SKILL.md\n", installed.stdout);
    const stub = try tmp.dir.readFileAlloc(io, "skills/zigdep/SKILL.md", gpa, .limited(1 << 16));
    defer gpa.free(stub);
    try std.testing.expectEqualStrings(skill.stub, stub);
}

test "parseArgs: explain and list" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const explain = (try parseArgs(arena, &.{ "explain", "std.mem.indexOf", "--zig-exe", "/opt/zig", "@intFromEnum" })).ask;
    try std.testing.expectEqual(2, explain.what.explain.len);
    try std.testing.expectEqualStrings("@intFromEnum", explain.what.explain[1]);
    try std.testing.expectEqualStrings("/opt/zig", explain.zig_exe.?);

    try std.testing.expectEqual(null, (try parseArgs(arena, &.{"list"})).ask.what.list);
    const list = (try parseArgs(arena, &.{ "list", "--format=md", "std.Build.", "--zig-lib-dir", "/lib" })).ask;
    try std.testing.expectEqualStrings("std.Build", list.what.list.?);
    try std.testing.expectEqual(.md, list.format);
    try std.testing.expectEqualStrings("/lib", list.zig_lib_dir.?);

    try std.testing.expectEqualStrings("explain needs a name, such as std.mem.indexOf or @intFromEnum", (try parseArgs(arena, &.{"explain"})).usage_error);
    try std.testing.expectEqualStrings("explain has one format: --format is list's", (try parseArgs(arena, &.{ "explain", "std", "--format", "json" })).usage_error);
    try std.testing.expectEqualStrings("list takes one name to list what is under, such as std.Build", (try parseArgs(arena, &.{ "list", "std.mem", "std.fmt" })).usage_error);
    try std.testing.expectEqualStrings("list's --format takes text, md or json, not 'github'", (try parseArgs(arena, &.{ "list", "--format", "github" })).usage_error);
    try std.testing.expectEqualStrings("--only is an option of a check, not of list", (try parseArgs(arena, &.{ "list", "--only", "std.mem" })).usage_error);
    try std.testing.expectEqualStrings("unknown option '--summary'", (try parseArgs(arena, &.{ "explain", "--summary", "std" })).usage_error);
    try std.testing.expect(try parseArgs(arena, &.{ "list", "--help" }) == .help);
    // Only as the first word: after it, a path of that name.
    try std.testing.expectEqualStrings("list", (try parseArgs(arena, &.{ "src", "list" })).run.paths[1]);
    try std.testing.expectEqualStrings("./list", (try parseArgs(arena, &.{"./list"})).run.paths[0]);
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
    try std.testing.expectEqualStrings("zigdep: explain needs a name, such as std.mem.indexOf or @intFromEnum\n\n" ++ usage, usage_error.stderr);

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

test "parseArgs: help, version and usage errors" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expect(try parseArgs(arena, &.{ "src", "--help" }) == .help);
    try std.testing.expect(try parseArgs(arena, &.{ "-h", "-x" }) == .help);
    try std.testing.expect(try parseArgs(arena, &.{ "--version", "src" }) == .version);
    try std.testing.expectEqualStrings("--exclude needs a path", (try parseArgs(arena, &.{ "src", "--exclude" })).usage_error);
    try std.testing.expectEqualStrings("--exclude needs a path", (try parseArgs(arena, &.{ "src", "--exclude=" })).usage_error);
    try std.testing.expectEqualStrings("unknown option '-x'", (try parseArgs(arena, &.{ "-x", "--help" })).usage_error);
    try std.testing.expectEqualStrings("", (try parseArgs(arena, &.{})).usage_error);
    try std.testing.expectEqualStrings("", (try parseArgs(arena, &.{ "--exclude", "src" })).usage_error);
}

test {
    _ = @import("allow.zig");
    _ = @import("baseline.zig");
    _ = @import("builtins.zig");
    _ = @import("cases.zig");
    _ = @import("catalog.zig");
    _ = @import("check.zig");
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
    _ = @import("language.zig");
    _ = @import("markers.zig");
    _ = @import("overlay.zig");
    _ = @import("mend.zig");
    _ = @import("query.zig");
    _ = @import("report.zig");
    _ = @import("skill.zig");
    _ = @import("versions.zig");
    _ = @import("walk.zig");
    _ = @import("world.zig");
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
        \\a.zig:3:13: removed: std.mem.split was removed in 0.15.1 (deprecated since 0.11.0), use std.mem.splitSequence
        \\a.zig:4:16: deprecated: std.mem.indexOf, use std.mem.find
        \\
    , zon.stdout);
    try std.testing.expectEqualStrings("zigdep: no zig found, so judging against Zig 0.16.0 (build.zig.zon's minimum_zig_version) as zigdep's history has it, with no standard library: only std names written out in full are checked, and nothing of `builtin`\n", zon.stderr);

    // --zig names the release over the zon's.
    const named = try runWith(gpa, io, tmp.dir, &.{ "--zig", "0.12.0", "--summary", "a.zig" }, &environment);
    defer named.deinit(gpa);
    try std.testing.expectEqualStrings("a.zig:3:13: deprecated: std.mem.split, use std.mem.splitSequence\n", named.stdout);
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
