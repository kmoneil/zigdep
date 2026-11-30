//! A decl literal std marks, compared: a comparison takes one of the
//! enum's tags, and `Debug` of `std.lang.Optimize` is a declaration now,
//! not a tag, so the code does not compile.

const std = @import("std");
const builtin = @import("builtin");

pub fn isDebug(m: std.lang.Optimize) bool {
    return m == .Debug;
}

/// Through `builtin.mode`, another name for a typed value, itself
/// deprecated.
pub fn notSafe() bool {
    return builtin.mode != .ReleaseSafe;
}

// error
//
// :9:18: error: removed: std.lang.Optimize.Debug is a declaration, and a comparison takes a tag: use .debug
// :15:20: error: deprecated: builtin.mode, use builtin.optimize
// :15:29: error: removed: std.lang.Optimize.ReleaseSafe is a declaration, and a comparison takes a tag: use .safe
