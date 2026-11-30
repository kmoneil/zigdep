//! The command line: what zigdep is asked to do, read from its arguments.
//! `usage` is what `zigdep --help` prints, and says it all.

const std = @import("std");
const Io = std.Io;

const check = @import("check.zig");
const query = @import("query.zig");
const report = @import("report.zig");
const skill = @import("skill.zig");

pub const usage =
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

/// What of the guide `zigdep skill` asks for.
pub const Skill = union(enum) {
    /// The guide with its topics left out.
    short,
    all,
    /// Each a topic the guide has.
    topics: []const []const u8,
    /// The directory to write `zigdep/SKILL.md` under.
    install: []const u8,
};

/// What the command line asks for.
pub const Command = union(enum) {
    run: Run,
    ask: Ask,
    skill: Skill,
    help,
    version,
    /// Why the command line cannot be run; empty when the usage alone says.
    usage_error: []const u8,
};

/// Which standard library to read.
pub const From = struct {
    zig_exe: ?[]const u8,
    zig_lib_dir: ?[]const u8,
};

/// `zigdep explain <name>...` or `zigdep list [<prefix>]`.
pub const Ask = struct {
    what: union(enum) {
        explain: []const []const u8,
        list: ?[]const u8,
    },
    format: query.ListFormat = .text,
    zig_exe: ?[]const u8 = null,
    zig_lib_dir: ?[]const u8 = null,
};

/// A run over paths, and the options that take a value.
pub const Run = struct {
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
pub fn parseArgs(arena: std.mem.Allocator, args: []const []const u8) std.mem.Allocator.Error!Command {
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
