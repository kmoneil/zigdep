//! A name bound to part of std, and a path that starts at it.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const zig_std = @import("std");
const fmt = zig_std.fmt;

pub fn firstSpace(text: []const u8) ?usize {
    return mem.indexOfScalar(u8, text, ' ');
}

/// `Allocator` is bound through `mem`, and is not deprecated.
pub fn copy(gpa: Allocator, text: []const u8) Allocator.Error![]u8 {
    return gpa.dupe(u8, text);
}

/// The module under another name.
pub fn greeting(gpa: Allocator, name: []const u8) Allocator.Error![]u8 {
    return fmt.allocPrint(gpa, "hello {s}", .{name});
}

/// Bound inside a function.
pub fn lastSpace(text: []const u8) ?usize {
    const m = @import("std").mem;
    return m.lastIndexOfScalar(u8, text, ' ');
}

/// The import written where it is used.
pub fn anySpace(text: []const u8) bool {
    return @import("std").mem.indexOfAny(u8, text, " \t") != null;
}

pub const Inner = struct {
    /// Bound in a container, used in a function of it.
    const ascii = std.ascii;

    pub fn find(text: []const u8) ?usize {
        return mem.indexOf(u8, text, "x") orelse ascii.findIgnoreCase(text, "y");
    }
};

// error
//
// :10:16: error: deprecated: std.mem.indexOfScalar, use std.mem.findScalar
// :20:16: error: deprecated: std.fmt.allocPrint, use std.mem.Allocator.print
// :26:14: error: deprecated: std.mem.lastIndexOfScalar, use std.mem.findScalarLast
// :31:31: error: deprecated: std.mem.indexOfAny, use std.mem.findAny
// :39:20: error: deprecated: std.mem.indexOf, use std.mem.find
