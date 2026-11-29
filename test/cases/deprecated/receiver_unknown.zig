const std = @import("std");

/// The name alone says nothing: `dupe` is deprecated on `std.Build`, and
/// is what every allocator has.
pub fn allocator(gpa: std.mem.Allocator, b: *std.Build) ![]u8 {
    _ = try b.allocator.dupe(u8, "a");
    return gpa.dupe(u8, "b");
}

/// A struct of this file with a method of the same name.
pub const Mine = struct {
    pub fn dupe(mine: Mine, text: []const u8) []const u8 {
        _ = mine;
        return text;
    }

    /// Deprecated: use `dupe`.
    pub fn copy(mine: Mine, text: []const u8) []const u8 {
        return mine.dupe(text);
    }
};

pub fn own(mine: Mine) []const u8 {
    // What this file marks deprecated is not std's to report.
    return mine.copy(mine.dupe("a"));
}

/// A type the file does not say: `anytype`, and a parameter of a generic.
pub fn untyped(b: anytype) []const u8 {
    return b.dupe("a");
}

pub fn generic(comptime T: type, b: T) []const u8 {
    return b.dupe("a");
}

/// Values whose type would take evaluating code: these are deprecated
/// names in use, and are not reported.
pub fn unread(b: *std.Build, lists: []std.ArrayList(u8), flag: bool) ?u8 {
    const picked = if (flag) b else b;
    _ = picked.dupe("a");
    const blocked = blk: {
        break :blk b;
    };
    _ = blocked.dupe("b");
    for (lists) |list| _ = list.getLastOrNull();
    return lists[0].getLastOrNull();
}

/// What a generic's function returns is written with its parameter: `pop`
/// returns `?T`, and which `T` is not followed.
pub fn element(lists: *std.ArrayList(std.ArrayList(u8))) void {
    while (lists.pop()) |list| _ = list.getLastOrNull();
}

// compile
