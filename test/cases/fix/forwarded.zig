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
/// about, and what is after the first argument stays as written. The
/// first argument may itself be a call: it is still made once, and first.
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

pub fn called(self: *Self, text: []const u8) ![]u8 {
    return std.fmt.allocPrint(self.arena.allocator(), "{?d}", .{std.mem.indexOf(u8, text, "x")});
}

/// Left: a first argument that would need parentheses to have a method
/// called on it, and a function kept in a name, which is no call.
pub fn left(self: *Self, other: ?std.mem.Allocator, text: []const u8) ![]u8 {
    const print = std.fmt.allocPrint;
    _ = &print;
    return std.fmt.allocPrint(other orelse self.gpa, "{s}", .{text});
}

// error
//
// :11:20: error: deprecated: std.fmt.bufPrint, use std.mem.print
// :18:27: error: deprecated: std.fmt.allocPrint, use std.mem.Allocator.print
// :20:23: error: deprecated: std.fmt.allocPrint, use std.mem.Allocator.print
// :20:61: error: deprecated: std.mem.indexOf, use std.mem.find
// :22:20: error: deprecated: std.fmt.allocPrint, use std.mem.Allocator.print
// :30:20: error: deprecated: std.fmt.allocPrint, use std.mem.Allocator.print
// :30:73: error: deprecated: std.mem.indexOf, use std.mem.find
// :36:27: error: deprecated: std.fmt.allocPrint, use std.mem.Allocator.print
// :38:20: error: deprecated: std.fmt.allocPrint, use std.mem.Allocator.print
