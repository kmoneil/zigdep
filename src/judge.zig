//! Which Zig a run judges the code against: the standard library it reads,
//! found as `zig_env` says, and with `--zig`, or with no zig at all, a
//! release of the history zigdep embeds.

const std = @import("std");
const Io = std.Io;

const check = @import("check.zig");
const cli = @import("cli.zig");
const history = @import("history.zig");
const Source = @import("index.zig").Source;
const World = @import("world.zig").World;
const zig_env = @import("zig_env.zig");

/// What the code is judged against, on stderr: the Zig whose std was
/// read, and before it the release `--zig` names.
pub fn writeAgainst(world: *const World, found: zig_env.Found) void {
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
pub fn against(arena: std.mem.Allocator, io: Io, world: *World, run: cli.Run, found: zig_env.Found) !bool {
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
pub fn judgedName(world: *const World, found: zig_env.Found) ?[]const u8 {
    const target = world.target orelse return found.version;
    return world.past.?.found.?.table.releases[target];
}

/// The standard library to read: what `found` names, or with no zig found
/// an empty one. Null, having said why, when the directory cannot be
/// opened.
pub fn stdSource(io: Io, found: zig_env.Found) !?Source {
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
pub fn stdDir(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: Io, options: zig_env.Options, checking: bool) !?zig_env.Found {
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
