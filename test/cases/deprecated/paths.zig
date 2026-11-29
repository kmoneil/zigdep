//! A path written out from `std`: the plainest use.

const std = @import("std");

pub fn firstSpace(text: []const u8) ?usize {
    return std.mem.indexOfScalar(u8, text, ' ');
}

/// In a type, with the call that makes it one.
pub fn sum(list: std.ArrayListUnmanaged(u32)) u32 {
    var total: u32 = 0;
    for (list.items) |item| total += item;
    return total;
}

/// Two deprecated names in one path: one finding, at the first, saying
/// what the whole path is now.
pub fn isDebug(mode: std.builtin.OptimizeMode) bool {
    return mode == .debug;
}

/// A deprecated namespace, and a name in it that is not.
pub fn extension(path: []const u8) []const u8 {
    return std.fs.path.extension(path);
}

/// No replacement in std's doc comment, only a reason.
pub const decode = std.unicode.utf8Decode;

/// No replacement and no reason.
pub const Managed = std.array_list.Managed(u8);

/// One that is not deprecated, beside one that is.
pub fn both(text: []const u8) bool {
    return std.mem.findScalar(u8, text, ' ') != null and std.mem.indexOf(u8, text, "  ") == null;
}

// error
//
// :6:20: error: deprecated: std.mem.indexOfScalar, use std.mem.findScalar
// :10:22: error: deprecated: std.ArrayListUnmanaged, use std.ArrayList
// :18:26: error: deprecated: std.builtin.OptimizeMode, use std.lang.Optimize
// :24:19: error: deprecated: std.fs.path, use std.Io.Dir.path
// :28:32: error: deprecated: std.unicode.utf8Decode: This function has an awkward API that is too easy to use incorrectly
// :31:36: error: deprecated: std.array_list.Managed
// :35:66: error: deprecated: std.mem.indexOf, use std.mem.find
