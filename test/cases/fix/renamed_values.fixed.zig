const std = @import("std");
const builtin = @import("builtin");

/// A field of `builtin.target` set from the deprecated name itself: the
/// same value under its new path, from `@import("builtin")` written in
/// place too.
pub fn host() bool {
    _ = builtin.target.cpu.arch;
    _ = builtin.target.abi;
    _ = builtin.target.ofmt;
    return builtin.target.os.tag == .linux or @import("builtin").target.os.tag == .macos;
}

/// A method that is another name for one of the same type, on a value of
/// that type.
pub fn read(r: *std.Io.Reader, gpa: std.mem.Allocator) ![]u8 {
    return r.readAllocAll(gpa, 4);
}

pub fn lastOf(list: std.ArrayList(u8)) ?u8 {
    return list.last();
}

// error
