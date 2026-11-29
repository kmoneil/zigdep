const lib = @import("std");
const fs = lib.fs;

/// The module under another name: the new path is written from that name.
pub fn base(path: []const u8) []const u8 {
    return lib.fs.path.basename(path);
}

/// Nothing written leads to `std.Io.Dir.path`, and this file has no `std`
/// to write it from: left as it is.
pub fn dir(path: []const u8) ?[]const u8 {
    return fs.path.dirname(path);
}

/// The path does not start with a name, and only its last name changes.
pub fn find(text: []const u8) ?usize {
    return @import("std").mem.indexOfScalar(u8, text, ' ');
}

// error
//
// :6:19: error: deprecated: std.fs.path, use std.Io.Dir.path
// :12:15: error: deprecated: std.fs.path, use std.Io.Dir.path
// :17:31: error: deprecated: std.mem.indexOfScalar, use std.mem.findScalar
