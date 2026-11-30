const std = @import("std");
const builtin = @import("builtin");

/// A field of `builtin.target` set from the deprecated name itself: the
/// same value under its new path, from `@import("builtin")` written in
/// place too.
pub fn host() bool {
    _ = builtin.cpu.arch;
    _ = builtin.abi;
    _ = builtin.object_format;
    return builtin.os.tag == .linux or @import("builtin").os.tag == .macos;
}

/// A method that is another name for one of the same type, on a value of
/// that type.
pub fn read(r: *std.Io.Reader, gpa: std.mem.Allocator) ![]u8 {
    return r.readAlloc(gpa, 4);
}

pub fn lastOf(list: std.ArrayList(u8)) ?u8 {
    return list.getLastOrNull();
}

// error
//
// :8:17: error: deprecated: builtin.cpu, use builtin.target.cpu
// :9:17: error: deprecated: builtin.abi, use builtin.target.abi
// :10:17: error: deprecated: builtin.object_format, use builtin.target.ofmt
// :11:20: error: deprecated: builtin.os, use builtin.target.os
// :11:59: error: deprecated: builtin.os, use builtin.target.os
// :17:14: error: deprecated: std.Io.Reader.readAlloc (r is a std.Io.Reader), use std.Io.Reader.readAllocAll
// :21:17: error: deprecated: std.ArrayList.getLastOrNull (list is a std.ArrayList), use std.ArrayList.last
