const std = @import("std");
const mem = std.mem;
const fs = std.fs;
const indexOf = std.mem.find;

/// The same declaration under a new name: the name is rewritten where it
/// is written, whatever the file calls what is before it.
pub fn renamed(text: []const u8) ?usize {
    const space = std.mem.findScalar(u8, text, ' ') orelse return null;
    const at = mem.find(u8, text[space..], "at") orelse return null;
    return indexOf(u8, text[at..], "b");
}

/// A new name in another part of std: written from as much of the path as
/// leads there, or whole from `std`.
pub fn moved(path: []const u8) []const u8 {
    const mode: std.lang.Optimize = .debug;
    _ = mode;
    var list: std.ArrayList(u8) = .empty;
    _ = &list;
    return std.Io.Dir.path.basename(std.Io.Dir.path.dirname(path) orelse path);
}

/// A path over several lines keeps its lines.
pub fn chained(text: []const u8) ?usize {
    return std
        .mem
        .findLast(u8, text, "c");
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
// :34:21: error: deprecated: std.unicode.utf8Decode: This function has an awkward API that is too easy to use incorrectly
// :36:11: error: deprecated: std.Build.dupe (b is a std.Build), use std.Build.Graph.dupeString
