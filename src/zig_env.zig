//! Finds the standard library the checked code is built with: the one a
//! directory given names, or the one the `zig` on the PATH says it uses.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// The standard library to read, and how it was found.
pub const Found = struct {
    /// The directory `std.zig` is in.
    std_dir: []const u8,
    /// The Zig it belongs to, as `zig env` gives it. Null for a directory
    /// that was given: nothing in it says.
    version: ?[]const u8,
    how: How,

    /// How it was found.
    pub const How = enum {
        /// `--zig-lib-dir`.
        flag,
        /// `ZIG_LIB_DIR`.
        environment,
        /// `zig env`.
        zig,
        /// No zig was found and none named: a check is judged against a
        /// release of the history alone, with no std to read.
        none,
    };
};

/// Where to look for it.
pub const Options = struct {
    /// `--zig-lib-dir`: the directory that holds `std/`.
    lib_dir: ?[]const u8 = null,
    /// `ZIG_LIB_DIR`, the same.
    environment_lib_dir: ?[]const u8 = null,
    /// `--zig-exe`: the `zig` to ask, in place of the one on the PATH.
    zig_exe: ?[]const u8 = null,
};

/// What finding it can fail with.
pub const Error = error{
    /// No `zig` to run: not on the PATH, or not at the path given.
    ZigNotFound,
    /// `zig env` ran and did not say where std is.
    ZigEnvUnreadable,
} || Allocator.Error || Io.Cancelable;

/// What is found is allocated with `arena`.
pub fn find(gpa: Allocator, arena: Allocator, io: Io, options: Options) Error!Found {
    if (options.lib_dir) |dir| return given(arena, dir, .flag);
    if (options.environment_lib_dir) |dir| if (dir.len > 0) return given(arena, dir, .environment);

    const result = std.process.run(gpa, io, .{ .argv = &.{ options.zig_exe orelse "zig", "env" } }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Canceled => |e| return e,
        else => return error.ZigNotFound,
    };
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) return error.ZigEnvUnreadable;
    return parseEnv(gpa, arena, result.stdout);
}

/// The source of the module `@import("builtin")` gives, as `zig_exe`
/// writes it for the host: the compiler makes it, and no file holds it.
/// Its values are the host's; its names and doc comments, which are what
/// is read, are every target's. Null if the zig cannot be asked. Allocated
/// with `arena`.
pub fn builtinSource(gpa: Allocator, arena: Allocator, io: Io, zig_exe: []const u8) (Allocator.Error || Io.Cancelable)!?[:0]const u8 {
    const result = std.process.run(gpa, io, .{ .argv = &.{ zig_exe, "build-exe", "--show-builtin" } }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Canceled => |e| return e,
        else => return null,
    };
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    if (!result.term.success()) return null;
    return try arena.dupeSentinel(u8, result.stdout, 0);
}

fn given(arena: Allocator, lib_dir: []const u8, how: Found.How) Allocator.Error!Found {
    return .{ .std_dir = try Io.Dir.path.join(arena, &.{ lib_dir, "std" }), .version = null, .how = how };
}

/// What `zig env` printed, read for the two fields wanted.
fn parseEnv(gpa: Allocator, arena: Allocator, printed: []const u8) Error!Found {
    const source = try arena.dupeSentinel(u8, printed, 0);
    // Parsed into its own arena: a failure leaves a diagnostic there.
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const env = std.zon.parse.fromSlice(struct { std_dir: []const u8, version: []const u8 }, .{
        .gpa = gpa,
        .arena = scratch.allocator(),
        .source = source,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.ParseZon => return error.ZigEnvUnreadable,
    };
    return .{ .std_dir = try arena.dupe(u8, env.std_dir), .version = try arena.dupe(u8, env.version), .how = .zig };
}

test "parseEnv: std_dir and version, among fields it does not know" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const found = try parseEnv(std.testing.allocator, arena_state.allocator(),
        \\.{
        \\    .zig_exe = "/opt/zig/bin/zig",
        \\    .lib_dir = "/opt/zig/lib/zig",
        \\    .std_dir = "/opt/zig/lib/zig/std",
        \\    .global_cache_dir = "/home/me/.cache/zig",
        \\    .version = "0.17.1",
        \\    .target = "aarch64-macos.27.2.1...27.2.1-none",
        \\    .env = .{
        \\        .ZIG_LIB_DIR = null,
        \\    },
        \\}
        \\
    );
    try std.testing.expectEqualStrings("/opt/zig/lib/zig/std", found.std_dir);
    try std.testing.expectEqualStrings("0.17.1", found.version.?);
    try std.testing.expectEqual(.zig, found.how);
}

test "parseEnv: what is not zig env's output is unreadable" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectError(error.ZigEnvUnreadable, parseEnv(std.testing.allocator, arena, "zig: command not understood\n"));
    try std.testing.expectError(error.ZigEnvUnreadable, parseEnv(std.testing.allocator, arena, ".{ .version = \"0.17.1\" }\n"));
}

test "find: a directory given wins, the flag over the environment" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sep = Io.Dir.path.sep_str;

    const by_flag = try find(std.testing.allocator, arena, std.testing.io, .{ .lib_dir = "a", .environment_lib_dir = "b", .zig_exe = "no-such-zig" });
    try std.testing.expectEqualStrings("a" ++ sep ++ "std", by_flag.std_dir);
    try std.testing.expectEqual(.flag, by_flag.how);
    try std.testing.expectEqual(null, by_flag.version);

    const by_environment = try find(std.testing.allocator, arena, std.testing.io, .{ .environment_lib_dir = "b", .zig_exe = "no-such-zig" });
    try std.testing.expectEqualStrings("b" ++ sep ++ "std", by_environment.std_dir);
    try std.testing.expectEqual(.environment, by_environment.how);

    // Set and empty is unset.
    try std.testing.expectError(error.ZigNotFound, find(std.testing.allocator, arena, std.testing.io, .{ .environment_lib_dir = "", .zig_exe = "no-such-zig" }));
}

test "builtinSource: the zig that built this writes its builtin module" {
    const test_options = @import("test_options");
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = (try builtinSource(std.testing.allocator, arena, std.testing.io, test_options.zig_exe)).?;
    try std.testing.expect(std.mem.find(u8, source, "pub const zig_version_string = \"" ++ @import("builtin").zig_version_string ++ "\";") != null);
    try std.testing.expectEqual(null, try builtinSource(std.testing.allocator, arena, std.testing.io, "no-such-zig-anywhere"));
}

test "find: the zig that built this says where its std is" {
    const test_options = @import("test_options");
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const found = try find(std.testing.allocator, arena_state.allocator(), std.testing.io, .{ .zig_exe = test_options.zig_exe });
    try std.testing.expectEqual(.zig, found.how);
    try std.testing.expectEqualStrings(@import("builtin").zig_version_string, found.version.?);
    var dir = try Io.Dir.cwd().openDir(std.testing.io, found.std_dir, .{});
    defer dir.close(std.testing.io);
    _ = try dir.statFile(std.testing.io, "std.zig", .{});
}
