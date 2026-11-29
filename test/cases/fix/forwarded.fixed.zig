const std = @import("std");
const fmt = std.fmt;

pub const Self = @This();
gpa: std.mem.Allocator,
arena: std.heap.ArenaAllocator,

/// A function that passes its parameters on, all and in their order: the
/// function it passes them to is written in its place.
pub fn sameArguments(buf: []u8, text: []const u8) ![]u8 {
    return std.mem.print(buf, "{s}", .{text});
}

/// One that passes them on to a method of its first: the call is turned
/// about, and what is after the first argument stays as written.
pub fn method(self: *Self, gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    const a = try gpa.print("{s}", .{text});
    defer gpa.free(a);
    const b = try self.gpa.print("{d}", .{std.mem.find(u8, a, "x") orelse a.len});
    defer self.gpa.free(b);
    return gpa.print(
        "{s}{s}",
        .{ a, b },
    );
}

/// Left: a first argument that is a call would be called at another
/// time, or twice, and a function kept in a name is not a call.
pub fn left(self: *Self, text: []const u8) ![]u8 {
    const print = std.fmt.allocPrint;
    _ = &print;
    return std.fmt.allocPrint(self.arena.allocator(), "{s}", .{text});
}

// error
//
// :30:27: error: deprecated: std.fmt.allocPrint, use std.mem.Allocator.print
// :32:20: error: deprecated: std.fmt.allocPrint, use std.mem.Allocator.print
