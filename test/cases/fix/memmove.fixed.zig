const std = @import("std");

/// `std.mem.copyForwards` and `copyBackwards` copy all of source to the
/// start of dest, which may be longer: `@memmove` of dest cut to source's
/// length, or of the two as they are where they end alike.
pub fn shift(items: []u32, at: usize, n: usize) void {
    @memmove(items[at + 1 ..][0..n], items[at..][0..n]);
    @memmove(items[at..][0..n], items[at + 1 ..][0..n]);
}

pub fn remove(all: []u32, i: usize) void {
    @memmove(all[i .. all.len - 1], all[i + 1 ..]);
}

pub fn put(buf: []u8, text: []const u8) void {
    @memmove(buf[0..text.len], text);
}

pub fn label(buf: []u8, text: []const u8, dot: usize) void {
    @memmove(buf[0..dot], text[0..dot]);
}

var store: [16]u8 = undefined;

pub fn name(self: *const struct { name: []const u8 }) void {
    @memmove(store[0..self.name.len], self.name);
    @memmove(store[2..][0.."ab".len], "ab");
}

pub fn next() []const u8 {
    return "x";
}

/// Left: a source that is read twice and does more than be read, and a
/// rewrite through a name local to the function.
pub fn left(buf: []u8) void {
    std.mem.copyForwards(u8, buf, next());
    const mem = std.mem;
    mem.copyForwards(u8, buf, "a");
}

// error
//
// :37:13: error: deprecated: std.mem.copyForwards: use @memmove instead
// :39:9: error: deprecated: std.mem.copyForwards: use @memmove instead
