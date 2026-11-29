//! A name bound to a deprecated declaration is reported once, where it is
//! bound, and not at each use of the name.

const std = @import("std");
const indexOf = std.mem.indexOf;
const path = std.fs.path;

pub fn has(text: []const u8, needle: []const u8) bool {
    return indexOf(u8, text, needle) != null;
}

pub fn twice(text: []const u8, needle: []const u8) bool {
    const at = indexOf(u8, text, needle) orelse return false;
    return indexOf(u8, text[at + 1 ..], needle) != null;
}

/// `path` was reported where it is bound; `basename` is not deprecated.
pub fn name(file: []const u8) []const u8 {
    return path.basename(file);
}

// error
//
// :5:25: error: deprecated: std.mem.indexOf, use std.mem.find
// :6:21: error: deprecated: std.fs.path, use std.Io.Dir.path
