//! `@import("builtin")` is a module the compiler writes, and it marks its
//! own names deprecated as std does.

const std = @import("std");
const builtin = @import("builtin");
const native_os = builtin.os.tag;

pub fn isLinux() bool {
    return builtin.os.tag == .linux;
}

pub fn isArm() bool {
    return builtin.cpu.arch == .aarch64;
}

pub fn isDebug() bool {
    return builtin.mode == .debug;
}

pub fn isMusl() bool {
    return builtin.abi == .musl;
}

pub fn isElf() bool {
    return builtin.object_format == .elf;
}

/// What they became is not deprecated.
pub fn isWindows() bool {
    return builtin.target.os.tag == .windows and builtin.optimize != .debug and native_os != .wasi;
}

/// `std.builtin` is another thing: std's old name for `std.lang`.
pub const Endian = std.builtin.Endian;

pub fn Wrapper(comptime builtin_like: type) type {
    return struct {
        /// A member named as the module's is, of something that is not it.
        pub const os = builtin_like.os;
    };
}

// error
//
// :6:27: error: deprecated: builtin.os, use builtin.target.os
// :9:20: error: deprecated: builtin.os, use builtin.target.os
// :13:20: error: deprecated: builtin.cpu, use builtin.target.cpu
// :17:20: error: deprecated: builtin.mode, use builtin.optimize
// :21:20: error: deprecated: builtin.abi, use builtin.target.abi
// :25:20: error: deprecated: builtin.object_format, use builtin.target.ofmt
// :34:24: error: deprecated: std.builtin, use std.lang
