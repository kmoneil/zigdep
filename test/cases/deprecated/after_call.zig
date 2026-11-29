//! A path is read as far as it resolves: what follows a call is the
//! value's, and is left alone.

const std = @import("std");

pub fn mustFind(text: []const u8) usize {
    return std.mem.indexOfScalar(u8, text, ' ').?;
}

pub fn orZero(text: []const u8) usize {
    return std.mem.indexOf(u8, text, "  ") orelse 0;
}

/// A path among the arguments of another.
pub fn nested(text: []const u8) ?usize {
    return std.mem.indexOfScalarPos(u8, text, std.mem.indexOfScalar(u8, text, ' ') orelse 0, '\t');
}

/// A field of what a deprecated function returns.
pub fn length(buffer: []u8) usize {
    const printed = std.fmt.bufPrint(buffer, "{d}", .{42}) catch return 0;
    return printed.len;
}

// error
//
// :7:20: error: deprecated: std.mem.indexOfScalar, use std.mem.findScalar
// :11:20: error: deprecated: std.mem.indexOf, use std.mem.find
// :16:20: error: deprecated: std.mem.indexOfScalarPos, use std.mem.findScalarPos
// :16:55: error: deprecated: std.mem.indexOfScalar, use std.mem.findScalar
// :21:29: error: deprecated: std.fmt.bufPrint, use std.mem.print
