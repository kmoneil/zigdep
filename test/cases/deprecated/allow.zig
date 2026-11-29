const std = @import("std");

/// An allow comment directly above the use, with its reason, keeps the use
/// from being reported.
pub fn excused(text: []const u8) ?usize {
    // zigdep: allow deprecated this file is also built with 0.16,
    // which has no findScalar
    return std.mem.indexOfScalar(u8, text, ' ');
}

pub fn notExcused(text: []const u8) ?usize {
    // zigdep: allow deprecated the use it excused became findScalar
    const at = std.mem.findScalar(u8, text, ' ');

    // zigdep: allow deprecated a blank line ends the comments above a line

    return at orelse std.mem.indexOfScalar(u8, text, '\t');
}

pub fn unreasoned(text: []const u8) ?usize {
    // zigdep: allow deprecated
    return std.mem.indexOfScalar(u8, text, ' '); // zigdep: allow deprecated not here
}

// error
//
// :12:5: error: allow: suppresses nothing: no deprecated finding on the line below it
// :15:5: error: allow: suppresses nothing: no deprecated finding on the line below it
// :17:30: error: deprecated: std.mem.indexOfScalar, use std.mem.findScalar
// :21:5: error: allow: gives no reason, so it suppresses nothing
// :22:20: error: deprecated: std.mem.indexOfScalar, use std.mem.findScalar
// :22:50: error: allow: applies to the line below it, not its own line
