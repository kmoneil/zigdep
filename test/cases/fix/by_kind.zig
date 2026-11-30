const std = @import("std");
const E = enum { a, b };
const S = struct { x: u8 };
const U = union(enum) { a: u8 };

/// `std.meta.fieldNames`, by the kind of type it is given: what its own
/// body reads for that kind.
pub fn names() usize {
    var n: usize = 0;
    inline for (comptime std.meta.fieldNames(E)) |_| n += 1;
    n += std.meta.fieldNames(S).len;
    n += std.meta.fieldNames(U).len;
    return n;
}

/// Left: a type whose kind the file does not say, and rewrites through
/// names local to the function, which would leave them unused.
pub fn left(comptime T: type, gpa: std.mem.Allocator) ![]u8 {
    const meta = std.meta;
    const fmt = std.fmt;
    _ = std.meta.fieldNames(T).len + meta.fieldNames(E).len;
    return fmt.allocPrint(gpa, "x", .{});
}

// error
//
// :10:35: error: deprecated: std.meta.fieldNames, use @typeInfo
// :11:19: error: deprecated: std.meta.fieldNames, use @typeInfo
// :12:19: error: deprecated: std.meta.fieldNames, use @typeInfo
// :21:18: error: deprecated: std.meta.fieldNames, use @typeInfo
// :21:43: error: deprecated: std.meta.fieldNames, use @typeInfo
// :22:16: error: deprecated: std.fmt.allocPrint, use std.mem.Allocator.print
