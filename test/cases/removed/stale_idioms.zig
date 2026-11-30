//! What a model writes from an older Zig and this one no longer has: the
//! std paths among the stale idioms most cited (t1), each in a function of
//! its own so that the compiler says so of each. The history says when
//! each went and what took its place, from std's own word or the release
//! notes'.

const std = @import("std");

/// Gone with no word from std of what replaced it: the release notes say.
pub fn stdout() !void {
    try std.io.getStdOut().writer().print("hi\n", .{});
}

/// Deprecated for three releases, a compile error in a fourth, then gone.
pub fn words(text: []const u8) usize {
    var it = std.mem.split(u8, text, " ");
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    return n;
}

pub fn here() void {
    _ = std.fs.cwd();
}

/// Through the call that makes the type: `init` of what it returns.
pub fn list() void {
    var l = std.ArrayList(u8).init(std.heap.page_allocator);
    l.deinit();
}

pub fn bounded() !void {
    var b = try std.BoundedArray(u8, 4).init(0);
    _ = &b;
}

pub fn now() i64 {
    return std.time.timestamp();
}

pub fn lock() void {
    var m: std.Thread.Mutex = .{};
    m.lock();
}

pub fn entropy() u8 {
    return std.crypto.random.int(u8);
}

pub fn stream() void {
    var fbs = std.io.fixedBufferStream("abc");
    _ = &fbs;
}

/// What std said to use is deprecated in turn: the finding says what is
/// to use now.
pub fn allocator() void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    _ = &gpa;
}

pub fn format(w: *std.Io.Writer) !void {
    try std.fmt.format(w, "{d}", .{1});
}

/// A name no release had: a typo, the compiler's to say. Not reported.
pub fn misspelled(text: []const u8) void {
    _ = std.mem.splitt(u8, text, " ");
}

// error
//
// :11:13: error: removed: std.io.getStdOut was removed in 0.15.1, use std.Io.File.stdout
// :16:22: error: removed: std.mem.split was removed in 0.15.1 (deprecated since 0.11.0), use std.mem.splitSequence
// :23:16: error: removed: std.fs.cwd was removed in 0.16.0, use std.Io.Dir.cwd
// :28:31: error: removed: std.ArrayList.init was removed in 0.15.1, use .empty, passing the allocator to each method
// :33:21: error: removed: std.BoundedArray was removed in 0.15.1, use std.ArrayList.initBuffer
// :38:21: error: removed: std.time.timestamp was removed in 0.16.0, use std.Io.Timestamp.now
// :42:23: error: removed: std.Thread.Mutex was removed in 0.16.0, use std.Io.Mutex
// :47:23: error: removed: std.crypto.random was removed in 0.16.0, use std.Io.random
// :51:19: error: removed: std.io.fixedBufferStream was removed in 0.16.0 (deprecated since 0.15.1), use std.Io.Reader
// :58:24: error: removed: std.heap.GeneralPurposeAllocator was removed in 0.16.0 (deprecated since 0.14.0), use std.heap.SafeAllocator
// :63:17: error: removed: std.fmt.format was removed in 0.16.0 (deprecated since 0.15.1), use std.Io.Writer.print
