//! Checks one file: parse it, run the rules, print what they find.

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const deprecated = @import("deprecated.zig");
const Index = @import("index.zig").Index;
const report = @import("report.zig");
const Finding = report.Finding;
const World = @import("world.zig").World;

pub const Error = Index.Error || Writer.Error;

/// Writes `source`'s parse errors or, if it parses, its findings to `out`,
/// naming the file `path`. Returns how many it wrote.
pub fn checkSource(gpa: Allocator, path: []const u8, source: [:0]const u8, world: *World, out: *report.Out) Error!usize {
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);

    if (tree.errors.len > 0) {
        for (tree.errors) |parse_error| try out.parseError(path, tree, parse_error);
        return tree.errors.len;
    }

    // The rules' working memory and their findings live until the file is
    // written out.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();

    const found = try findings(arena_state.allocator(), &tree, world);
    for (found) |finding| try out.finding(path, report.location(source, finding.offset), finding);
    return found.len;
}

/// Every rule's findings in `tree`, in source order. Allocated with
/// `arena`.
pub fn findings(arena: Allocator, tree: *const Ast, world: *World) Index.Error![]Finding {
    var all: std.ArrayList(Finding) = .empty;
    try deprecated.check(arena, tree, world, &all);
    std.mem.sort(Finding, all.items, {}, before);
    return all.items;
}

fn before(_: void, a: Finding, b: Finding) bool {
    return a.offset < b.offset;
}

/// `checkSource`'s output for `source`, against a std of two declarations,
/// for tests.
fn expectChecked(path: []const u8, source: [:0]const u8, count: usize, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var index: Index = .init(gpa, .{ .memory = &.{.{ .path = "std.zig", .text =
        \\/// Deprecated in favor of `find`.
        \\pub const indexOf = find;
        \\pub fn find() void {}
        \\
    }} });
    defer index.deinit();
    var world = (try World.init(arena_state.allocator(), &index, null)).?;
    var buffer: Writer.Allocating = .init(gpa);
    defer buffer.deinit();
    var out: report.Out = .init(&buffer.writer);
    try std.testing.expectEqual(count, try checkSource(gpa, path, source, &world, &out));
    try std.testing.expectEqualStrings(expected, buffer.written());
}

test "a deprecated name is reported where it is used, in source order" {
    try expectChecked("src/a.zig",
        \\const std = @import("std");
        \\fn f() void {
        \\    g(std.indexOf, std.find);
        \\    std.indexOf();
        \\}
        \\
    , 2,
        \\src/a.zig:3:11: deprecated: std.indexOf, use std.find
        \\src/a.zig:4:9: deprecated: std.indexOf, use std.find
        \\
    );
}

test "a file that fails to parse reports the parse error with its path" {
    // Same location and message as `zig ast-check` on this source.
    try expectChecked("src/bad.zig", "const a = 1;\nfn f( {}\n", 1, "src/bad.zig:2:7: error: expected type expression, found '{'\n");
}

test "a file that parses and breaks no rule reports nothing" {
    try expectChecked("src/ok.zig", "fn f() void {}\n", 0, "");
}
