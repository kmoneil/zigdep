const std = @import("std");
const fmt = std.fmt;

pub const Self = @This();
gpa: std.mem.Allocator,
arena: std.heap.ArenaAllocator,

/// A function that passes its parameters on, all and in their order: the
/// function it passes them to is written in its place.
pub fn sameArguments(buf: []u8, text: []const u8) ![]u8 {
    return std.fmt.bufPrint(buf, "{s}", .{text});
}

/// One that passes them on to a method of its first: the call is turned
/// about, and what is after the first argument stays as written.
pub fn method(self: *Self, gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    const a = try std.fmt.allocPrint(gpa, "{s}", .{text});
    defer gpa.free(a);
    const b = try fmt.allocPrint(self.gpa, "{d}", .{std.mem.indexOf(u8, a, "x") orelse a.len});
    defer self.gpa.free(b);
    return std.fmt.allocPrint(
        gpa,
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
// :11:20: error: deprecated: std.fmt.bufPrint, use std.mem.print
// :17:27: error: deprecated: std.fmt.allocPrint, use std.mem.Allocator.print
// :19:23: error: deprecated: std.fmt.allocPrint, use std.mem.Allocator.print
// :19:61: error: deprecated: std.mem.indexOf, use std.mem.find
// :21:20: error: deprecated: std.fmt.allocPrint, use std.mem.Allocator.print
// :31:27: error: deprecated: std.fmt.allocPrint, use std.mem.Allocator.print
// :33:20: error: deprecated: std.fmt.allocPrint, use std.mem.Allocator.print
