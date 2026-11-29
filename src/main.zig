//! The `zigdep` command: reports uses of names the Zig in use has
//! deprecated or removed, with what to use in their place.

const std = @import("std");
const Io = std.Io;

const build_options = @import("build_options");
const test_options = @import("test_options");
const check = @import("check.zig");
const Index = @import("index.zig").Index;
const report = @import("report.zig");
const walk = @import("walk.zig");
const World = @import("world.zig").World;
const zig_env = @import("zig_env.zig");

const usage =
    \\Usage: zigdep [--exclude <path>]... [--zig-exe <path> | --zig-lib-dir <dir>] <path>...
    \\       zigdep --version | --help
    \\
    \\Checks each file named, and every .zig file under each directory named,
    \\for uses of names the Zig in use has deprecated or removed.
    \\Hidden files and directories, zig-out and zig-pkg are skipped.
    \\
    \\What is deprecated is read from the standard library of the Zig in use:
    \\the one the zig on the PATH says it has (zig env), unless ZIG_LIB_DIR or
    \\an option names another.
    \\
    \\  --exclude <path>      Skip this file or directory, named as zigdep
    \\                        prints paths: relative to the current directory.
    \\                        May be given more than once.
    \\  --zig-exe <path>      Ask this zig where its standard library is, in
    \\                        place of the one on the PATH.
    \\  --zig-lib-dir <dir>   Read the standard library in <dir>/std, and ask
    \\                        no zig.
    \\
    \\Exit status: 0 if nothing was reported, 1 if a finding or parse error
    \\was, 2 on a usage error or a path that could not be read or holds no
    \\.zig file to check.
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

    const args = (try init.minimal.args.toSlice(arena))[1..];
    const run = switch (try parseArgs(arena, args)) {
        .run => |run| run,
        else => |command| return answer(out, command),
    };

    const cwd = Io.Dir.cwd();
    var files: std.ArrayList([]const u8) = .empty;
    var unreadable = try collect(arena, io, cwd, run, &files);

    const found = try stdDir(gpa, arena, io, .{
        .lib_dir = run.zig_lib_dir,
        .environment_lib_dir = init.environ_map.get("ZIG_LIB_DIR"),
        .zig_exe = run.zig_exe,
    }) orelse return 2;
    const std_path = found.std_dir;
    var std_dir = cwd.openDir(io, std_path, .{}) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => {
            std.debug.print("zigdep: {s}: {t}\n", .{ std_path, err });
            return 2;
        },
    };
    defer std_dir.close(io);
    var index: Index = .init(gpa, .{ .dir = .{ .io = io, .dir = std_dir } });
    defer index.deinit();
    // The `builtin` module is the compiler's to write: the zig that said
    // where std is, or one named. A std named by its directory alone has
    // no zig known to match it, and `builtin` is then not read.
    const zig_exe: ?[]const u8 = run.zig_exe orelse if (found.how == .zig) "zig" else null;
    var world = try World.init(arena, &index, if (zig_exe) |exe| .{ .gpa = gpa, .io = io, .zig_exe = exe } else null) orelse {
        std.debug.print("zigdep: {s}: no std.zig there that parses, so it is not a standard library this zigdep can read\n", .{std_path});
        return 2;
    };

    var reports: report.Out = .init(out);
    var reported: usize = 0;
    for (files.items) |path| {
        const source = cwd.readFileAllocOptions(io, path, gpa, .limited(max_source_bytes), .of(u8), 0) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => {
                std.debug.print("zigdep: {s}: {t}\n", .{ path, err });
                unreadable = true;
                continue;
            },
        };
        defer gpa.free(source);
        reported += try check.checkSource(gpa, path, source, &world, &reports);
    }
    try out.flush();

    if (unreadable) return 2;
    return @intFromBool(reported > 0);
}

/// Lists what the paths of `run` name into `files`, sorted, each file
/// once. Says of each path that cannot be read, or names nothing to
/// check, and returns whether there was one.
fn collect(arena: std.mem.Allocator, io: Io, cwd: Io.Dir, run: Run, files: *std.ArrayList([]const u8)) std.mem.Allocator.Error!bool {
    var unreadable = false;
    for (run.paths) |arg| {
        const before = files.items.len;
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
            std.debug.print("zigdep: {s}: no .zig file to check (hidden files and directories, zig-out, zig-pkg and excluded paths are skipped)\n", .{arg});
            unreadable = true;
        }
    }
    walk.sortUnique(files);
    return unreadable;
}

/// The directory of the standard library to read, or null, having said
/// why, when there is none to be found.
fn stdDir(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: Io, options: zig_env.Options) !?zig_env.Found {
    return zig_env.find(gpa, arena, io, options) catch |err| switch (err) {
        error.ZigNotFound => {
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
        .run => unreachable,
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

/// What the command line asks for.
const Command = union(enum) {
    run: Run,
    help,
    version,
    /// Why the command line cannot be run; empty when the usage alone says.
    usage_error: []const u8,
};

/// A run over paths, and the options that take a value.
const Run = struct {
    paths: []const []const u8 = &.{},
    /// Cleaned, as `walk.collect` cleans the paths it lists.
    excludes: []const []const u8 = &.{},
    zig_exe: ?[]const u8 = null,
    zig_lib_dir: ?[]const u8 = null,
};

/// `-h` and `--help`, `--version`, and an unknown option take effect where
/// they stand; anything after them is not read.
fn parseArgs(arena: std.mem.Allocator, args: []const []const u8) std.mem.Allocator.Error!Command {
    var paths: std.ArrayList([]const u8) = .empty;
    var excludes: std.ArrayList([]const u8) = .empty;
    var run: Run = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) return .help;
        if (std.mem.eql(u8, arg, "--version")) return .version;
        const valued = optionWithValue(args, &i) orelse {
            if (arg.len > 1 and arg[0] == '-') return .{ .usage_error = try arena.print("unknown option '{s}'", .{arg}) };
            try paths.append(arena, arg);
            continue;
        };
        if (valued.value.len == 0) return .{ .usage_error = valued.option.needs() };
        switch (valued.option) {
            .exclude => try excludes.append(arena, try Io.Dir.path.resolveAlloc(arena, &.{valued.value})),
            .zig_exe => run.zig_exe = valued.value,
            .zig_lib_dir => run.zig_lib_dir = valued.value,
        }
    }
    if (paths.items.len == 0) return .{ .usage_error = "" };
    run.paths = paths.items;
    run.excludes = excludes.items;
    return .{ .run = run };
}

/// The options that take a value.
const Valued = enum {
    exclude,
    zig_exe,
    zig_lib_dir,

    fn flag(option: Valued) []const u8 {
        return switch (option) {
            .exclude => "--exclude",
            .zig_exe => "--zig-exe",
            .zig_lib_dir => "--zig-lib-dir",
        };
    }

    /// What to say when the value is missing.
    fn needs(option: Valued) []const u8 {
        return switch (option) {
            .exclude => "--exclude needs a path",
            .zig_exe => "--zig-exe needs a path",
            .zig_lib_dir => "--zig-lib-dir needs a directory",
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
    const exe = try Io.Dir.cwd().realPathFileAlloc(io, test_options.zigdep_exe, gpa);
    defer gpa.free(exe);
    const argv = try std.mem.concat(gpa, []const u8, &.{ &.{exe}, args });
    defer gpa.free(argv);
    const result = try std.process.run(gpa, io, .{ .argv = argv, .cwd = .{ .dir = dir } });
    return .{ .term = result.term, .stdout = result.stdout, .stderr = result.stderr };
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
        \\zigdep: empty: no .zig file to check (hidden files and directories, zig-out, zig-pkg and excluded paths are skipped)
        \\zigdep: only-hidden: no .zig file to check (hidden files and directories, zig-out, zig-pkg and excluded paths are skipped)
        \\zigdep: gen: no .zig file to check (hidden files and directories, zig-out, zig-pkg and excluded paths are skipped)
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
    _ = @import("cases.zig");
    _ = @import("catalog.zig");
    _ = @import("check.zig");
    _ = @import("deprecated.zig");
    _ = @import("children.zig");
    _ = @import("golden.zig");
    _ = @import("index.zig");
    _ = @import("markers.zig");
    _ = @import("report.zig");
    _ = @import("walk.zig");
    _ = @import("world.zig");
    _ = @import("zig_env.zig");
}
