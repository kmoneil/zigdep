//! `zig build golden -- <zig exe> <out dir>`: the golden list (src/golden.zig)
//! for the std of a Zig that need not be the one building this, written to
//! `<out dir>/markers-<version>.txt`, whose path it prints. tools/new-zig
//! reads a new release's list with it before zigdep builds with that Zig.
//! It then holds src/builtins.zig's table to that Zig's language
//! reference, as a test does for the Zig building this: exit 1 when they
//! disagree, each disagreement on stderr, the list written all the same.

const std = @import("std");
const Io = std.Io;

const builtins = @import("builtins.zig");
const golden = @import("golden.zig");
const Index = @import("index.zig").Index;
const zig_env = @import("zig_env.zig");

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;
    const args = (try init.minimal.args.toSlice(arena))[1..];
    if (args.len != 2) {
        std.debug.print("usage: golden-gen <zig exe> <out dir>\n", .{});
        return 2;
    }
    const found = try zig_env.find(gpa, arena, io, .{ .zig_exe = args[0] });
    const version = found.version orelse {
        std.debug.print("golden-gen: {s} env gives no version\n", .{args[0]});
        return 2;
    };
    var dir = try Io.Dir.cwd().openDir(io, found.std_dir, .{ .iterate = true });
    defer dir.close(io);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try golden.render(gpa, arena, io, dir, version, args[0], &out.writer);

    const path = try Io.Dir.path.join(arena, &.{ args[1], try arena.print("markers-{s}.txt", .{version}) });
    try Io.Dir.cwd().createDirPath(io, args[1]);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.written() });
    var buffer: [256]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buffer);
    try stdout.interface.print("{s}\n", .{path});
    try stdout.interface.flush();

    // `lib/std` in a release's archive, `lib/zig/std` where a package
    // manager installs it: `doc` is beside `lib` in both.
    const html: []const u8 = for ([_][]const u8{ "../../doc/langref.html", "../../../doc/langref.html" }) |beside| {
        const html_path = try Io.Dir.path.resolveAlloc(arena, &.{ found.std_dir, beside });
        break Io.Dir.cwd().readFileAlloc(io, html_path, arena, .limited(1 << 24)) catch continue;
    } else {
        std.debug.print("golden-gen: no doc/langref.html beside {s}: the table of deprecated builtins is not held to it\n", .{found.std_dir});
        return 1;
    };
    var index: Index = .init(gpa, .{ .dir = .{ .io = io, .dir = dir } });
    defer index.deinit();
    return if (try builtins.agreesWithLangref(arena, &index, version, html)) 0 else 1;
}
