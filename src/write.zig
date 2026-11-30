//! Writes a file whole or not at all, and says which paths it will not
//! write through.

const std = @import("std");
const Io = std.Io;

/// Whether `path` is a symlink itself, rather than what it points to.
pub fn isSymlink(io: Io, path: []const u8) Io.Cancelable!bool {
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
pub fn replaceFile(io: Io, path: []const u8, text: []const u8) !void {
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
