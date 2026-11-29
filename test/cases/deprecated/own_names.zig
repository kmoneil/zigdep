//! A project's own declarations that share a name with a deprecated one
//! in std are no use of it.

const std = @import("std");

pub fn indexOf(haystack: []const u8, needle: u8) ?usize {
    return std.mem.findScalar(u8, haystack, needle);
}

pub fn firstSpace(text: []const u8) ?usize {
    return indexOf(text, ' ');
}

pub const Text = struct {
    bytes: []const u8,

    pub fn lastIndexOf(text: Text, needle: u8) ?usize {
        return std.mem.findScalarLast(u8, text.bytes, needle);
    }
};

pub fn lastSpace(text: Text) ?usize {
    return text.lastIndexOf(' ');
}

// compile
