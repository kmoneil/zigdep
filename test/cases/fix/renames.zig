const std = @import("std");
const mem = std.mem;
const fs = std.fs;
const indexOf = std.mem.indexOf;

/// The same declaration under a new name: the name is rewritten where it
/// is written, whatever the file calls what is before it.
pub fn renamed(text: []const u8) ?usize {
    const space = std.mem.indexOfScalar(u8, text, ' ') orelse return null;
    const at = mem.indexOf(u8, text[space..], "at") orelse return null;
    return indexOf(u8, text[at..], "b");
}

/// A new name in another part of std: written from as much of the path as
/// leads there, or whole from `std`.
pub fn moved(path: []const u8) []const u8 {
    const mode: std.builtin.OptimizeMode = .Debug;
    _ = mode;
    var list: std.ArrayListUnmanaged(u8) = .empty;
    _ = &list;
    return std.fs.path.basename(fs.path.dirname(path) orelse path);
}

/// A path over several lines keeps its lines.
pub fn chained(text: []const u8) ?usize {
    return std
        .mem
        .lastIndexOf(u8, text, "c");
}

/// What is not a rename is left as it is.
pub fn left(buf: []u8, b: *std.Build, text: []const u8) []const u8 {
    // std names no one thing to write in its place.
    _ = std.unicode.utf8Decode(buf) catch 0;
    // Reached through a value.
    _ = b.dupe(text);
    // zigdep: allow deprecated an allowed use is not reported or rewritten
    _ = std.mem.indexOfAny(u8, text, "d");
    return text;
}

// error
//
// :4:25: error: deprecated: std.mem.indexOf, use std.mem.find
// :9:27: error: deprecated: std.mem.indexOfScalar, use std.mem.findScalar
// :10:20: error: deprecated: std.mem.indexOf, use std.mem.find
// :17:21: error: deprecated: std.builtin.OptimizeMode, use std.lang.Optimize
// :17:45: error: deprecated: std.lang.Optimize.Debug, use .debug
// :19:19: error: deprecated: std.ArrayListUnmanaged, use std.ArrayList
// :21:19: error: deprecated: std.fs.path, use std.Io.Dir.path
// :21:36: error: deprecated: std.fs.path, use std.Io.Dir.path
// :28:10: error: deprecated: std.mem.lastIndexOf, use std.mem.findLast
// :34:21: error: deprecated: std.unicode.utf8Decode: This function has an awkward API that is too easy to use incorrectly
// :36:11: error: deprecated: std.Build.dupe (b is a std.Build), use std.Build.Graph.dupeString
