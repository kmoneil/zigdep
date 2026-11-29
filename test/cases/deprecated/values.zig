//! A value's method is not a path: nothing here is matched by its name.

const std = @import("std");

/// `dupe` is deprecated on `std.Build` and right on an allocator.
pub fn copy(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    return gpa.dupe(u8, text);
}

pub const Words = struct {
    mem: []const u8,

    /// A field named as a module is.
    pub fn first(words: Words) u8 {
        return words.mem[0];
    }

    pub fn indexOf(words: Words, byte: u8) ?usize {
        return std.mem.findScalar(u8, words.mem, byte);
    }
};

/// A parameter named as a module is, with a method named as a deprecated
/// function is.
pub fn where(mem: Words) ?usize {
    return mem.indexOf(' ');
}

/// A `var`, and a name bound to a value.
pub fn pop(gpa: std.mem.Allocator) !?u8 {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try list.append(gpa, 1);
    const items = list.items;
    return if (items.len > 0) list.pop() else null;
}

// compile
