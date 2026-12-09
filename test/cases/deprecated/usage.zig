//! Default initialization, deprecated for some types though the type is
//! not: `T{}` or `.{}` where the type is known, as src/overlay.zon says,
//! each with what std says to write.

const std = @import("std");

pub fn arena() void {
    var state: std.heap.ArenaAllocator.State = .{};
    _ = &state;
}

pub fn map() void {
    var m = std.AutoHashMapUnmanaged(u32, u32){};
    _ = &m;
}

pub fn array() void {
    var m: std.AutoArrayHashMapUnmanaged(u32, u32) = .{};
    _ = &m;
}

pub fn enums() void {
    const E = enum { a, b };
    var m: std.enums.EnumMap(E, u8) = .{};
    _ = &m;
}

pub fn fine() void {
    var m: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    _ = &m;
}

/// A field's default is one too, where the field's type is written.
pub const Fields = struct {
    by_name: std.StringHashMapUnmanaged(u32) = .{},
    by_id: std.AutoHashMapUnmanaged(u32, u32) = .empty,
};

// error
//
// :8:48: error: deprecated: std.heap.ArenaAllocator.State: default initialization is deprecated, use .init
// :13:13: error: deprecated: std.hash_map.HashMapUnmanaged: default initialization is deprecated, use .empty
// :18:16: error: deprecated: std.AutoArrayHashMapUnmanaged, use std.array_hash_map.Auto
// :18:54: error: deprecated: std.array_hash_map.Custom: default initialization is deprecated, use .empty
// :24:39: error: deprecated: std.enums.EnumMap: default initialization is deprecated, use .empty
// :35:48: error: deprecated: std.hash_map.HashMapUnmanaged: default initialization is deprecated, use .empty
