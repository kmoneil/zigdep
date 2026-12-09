const std = @import("std");

pub fn take(mode: std.lang.Optimize) std.lang.Optimize {
    return mode;
}

/// Declarations initialized to an enum literal of their own type, written
/// as literals where the result is of that type: each is that literal.
pub fn modes() [3]std.lang.Optimize {
    const one: std.lang.Optimize = .fast;
    const all = [_]std.lang.Optimize{ .debug, .small, one };
    _ = take(.safe);
    return all;
}

/// A field's default is such a place, its type being the field's.
pub const Options = struct {
    optimize: std.lang.Optimize = .safe,
};

// error
