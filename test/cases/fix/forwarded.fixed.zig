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
/// about, and what is after the first argument stays as written. The
/// first argument may itself be a call: it is still made once, and first.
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

pub fn called(self: *Self, text: []const u8) ![]u8 {
    return self.arena.allocator().print("{?d}", .{std.mem.find(u8, text, "x")});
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
// :35:27: error: deprecated: std.fmt.allocPrint, use std.mem.Allocator.print
// :37:20: error: deprecated: std.fmt.allocPrint, use std.mem.Allocator.print
