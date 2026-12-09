const std = @import("std");

pub fn take(mode: std.lang.Optimize) std.lang.Optimize {
    return mode;
}

/// Declarations initialized to an enum literal of their own type, written
/// as literals where the result is of that type: each is that literal.
pub fn modes() [3]std.lang.Optimize {
    const one: std.lang.Optimize = .ReleaseFast;
    const all = [_]std.lang.Optimize{ .Debug, .ReleaseSmall, one };
    _ = take(.ReleaseSafe);
    return all;
}

/// A field's default is such a place, its type being the field's.
pub const Options = struct {
    optimize: std.lang.Optimize = .ReleaseSafe,
};

// error
//
// :10:37: error: deprecated: std.lang.Optimize.ReleaseFast, use .fast
// :11:40: error: deprecated: std.lang.Optimize.Debug, use .debug
// :11:48: error: deprecated: std.lang.Optimize.ReleaseSmall, use .small
// :12:15: error: deprecated: std.lang.Optimize.ReleaseSafe, use .safe
// :18:36: error: deprecated: std.lang.Optimize.ReleaseSafe, use .safe
