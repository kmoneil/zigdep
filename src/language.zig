//! What left the language, from the release notes: no source file says
//! it. A builtin function that is gone still parses as a call, and is
//! reported as `removed` where it is used, when the std in use does not
//! list it. Syntax that is gone does not parse at all; the parser's error
//! for it gets a hint naming what it was, since "binary operator '*' has
//! whitespace on one side" does not say that `**` is gone.
//!
//! Each row carries the release note it is from. The builtins are those
//! the fetched std of each release from 0.12.0 stops listing in
//! `zig/BuiltinFn.zig`.

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;
const Token = std.zig.Token;

const builtins_zig = @import("builtins.zig");
const Index = @import("index.zig").Index;
const Finding = @import("report.zig").Finding;
const World = @import("world.zig").World;

/// Something gone from the language: in which release, what to write
/// instead, and the release note that says so.
const Gone = struct {
    release: []const u8,
    use: []const u8,
    url: []const u8,
};

const notes = "https://ziglang.org/download/";

/// A builtin function the language dropped.
const Row = struct { name: []const u8, gone: Gone };

const builtins = [_]Row{
    .{ .name = "@fence", .gone = .{ .release = "0.14.0", .use = "an atomic operation with a stronger ordering", .url = notes ++ "0.14.0/release-notes.html#Removal-of-fence" } },
    .{ .name = "@setAlignStack", .gone = .{ .release = "0.14.0", .use = "the stack alignment of the function's calling convention", .url = notes ++ "0.14.0/release-notes.html#Calling-Convention-Enhancements-and-setAlignStack-Replaced" } },
    .{ .name = "@setCold", .gone = .{ .release = "0.14.0", .use = "@branchHint(.cold)", .url = notes ++ "0.14.0/release-notes.html#New-branchHint-Builtin-Replacing-setCold" } },
    .{ .name = "@asyncCall", .gone = .{ .release = "0.15.1", .use = "nothing in the language: async is std.Io's", .url = notes ++ "0.15.1/release-notes.html#async-and-await-keywords-removed" } },
    .{ .name = "@frameSize", .gone = .{ .release = "0.15.1", .use = "nothing in the language: async is std.Io's", .url = notes ++ "0.15.1/release-notes.html#async-and-await-keywords-removed" } },
    .{ .name = "@Type", .gone = .{ .release = "0.16.0", .use = "@Int, @Struct, @Union, @Enum, @Pointer, @Fn, @Tuple or @EnumLiteral", .url = notes ++ "0.16.0/release-notes.html#Type-Replaced-with-Individual-Type-Creating-Builtin-Functions" } },
    .{ .name = "@cImport", .gone = .{ .release = "0.17.0", .use = "a translate-c package, from build.zig", .url = notes ++ "0.17.0/release-notes.html#C-Translation-Moving-to-External-Package" } },
    .{ .name = "@cInclude", .gone = .{ .release = "0.17.0", .use = "a translate-c package, from build.zig", .url = notes ++ "0.17.0/release-notes.html#C-Translation-Moving-to-External-Package" } },
    .{ .name = "@cDefine", .gone = .{ .release = "0.17.0", .use = "a translate-c package, from build.zig", .url = notes ++ "0.17.0/release-notes.html#C-Translation-Moving-to-External-Package" } },
    .{ .name = "@cUndef", .gone = .{ .release = "0.17.0", .use = "a translate-c package, from build.zig", .url = notes ++ "0.17.0/release-notes.html#C-Translation-Moving-to-External-Package" } },
};

/// Whether the builtin of `row` is gone in the Zig judged: by the release
/// with `--zig`, else by the std read not listing it. Null when that std
/// has no list of builtins to say.
fn goneHere(world: *World, row: Row) Index.Error!?bool {
    if (world.target != null) {
        const zig = world.judgedVersion() orelse return false;
        // The table's own releases, each a version.
        return zig.order(std.SemanticVersion.parse(row.gone.release) catch unreachable) != .lt;
    }
    // Asked only now: most files use none of them.
    const list = try world.index.sourceText(list_path) orelse return null;
    return !builtins_zig.lists(list, row.name);
}

/// Syntax that is gone, as a hint on the parse error it causes.
pub const Syntax = enum {
    array_multiplication,
    usingnamespace,
    async_await,
    errdefer_capture,
    void_init,

    /// When it went, what to use, and where the release notes say so.
    pub fn gone(syntax: Syntax) Gone {
        return switch (syntax) {
            .array_multiplication => .{ .release = "0.17.0", .use = "@splat", .url = notes ++ "0.17.0/release-notes.html#Array-Multiplication-Syntax-Removed" },
            .usingnamespace => .{ .release = "0.15.1", .use = "each declaration where it is declared", .url = notes ++ "0.15.1/release-notes.html#usingnamespace-Removed" },
            .async_await => .{ .release = "0.15.1", .use = "std.Io, where they are now", .url = notes ++ "0.15.1/release-notes.html#async-and-await-keywords-removed" },
            .errdefer_capture => .{ .release = "0.17.0", .use = "a function whose error is caught with catch |err|", .url = notes ++ "0.17.0/release-notes.html#codeerrdefercode-Capture-Removed" },
            .void_init => .{ .release = "0.17.0", .use = "{}", .url = notes ++ "0.17.0/release-notes.html#codevoidcode-Syntax-Removed" },
        };
    }

    fn what(syntax: Syntax) []const u8 {
        return switch (syntax) {
            .array_multiplication => "array multiplication, a ** n,",
            .usingnamespace => "usingnamespace",
            .async_await => "async and await",
            .errdefer_capture => "the capture of errdefer, |err|,",
            .void_init => "void{}",
        };
    }

    /// The hint line for a parse error this syntax causes.
    pub fn hint(syntax: Syntax) []const u8 {
        return switch (syntax) {
            inline else => |s| comptime s.what() ++ " was removed in " ++ s.gone().release ++ ": write " ++ s.gone().use,
        };
    }
};

const list_path = "zig/BuiltinFn.zig";

/// Appends a `removed` finding for each use in `tree` of a builtin the
/// std in use no longer lists. Nothing when the std has no list to read.
pub fn check(arena: Allocator, tree: *const Ast, world: *World, out: *std.ArrayList(Finding)) Index.Error!void {
    for (tree.tokens.items(.tag), 0..) |tag, i| {
        if (tag != .builtin) continue;
        const token: Ast.TokenIndex = @intCast(i);
        const name = tree.tokenSlice(token);
        const row = for (builtins) |row| {
            if (std.mem.eql(u8, row.name, name)) break row;
        } else continue;
        // No list of builtins in the std read: none is said gone.
        if (!(try goneHere(world, row) orelse return)) continue;
        try out.append(arena, .{
            .offset = tree.tokenStart(token),
            .kind = .removed,
            .message = try arena.print("{s} was removed in {s}, use {s}", .{ name, row.gone.release, row.gone.use }),
            .item = name,
            .replacement = row.gone.use,
            .confidence = .exact,
            .left = .removed,
        });
    }
}

/// Appends a `removed` finding for each `void{}` in `tree`: it still
/// parses, as any `T{}` does, and no longer compiles. None when the Zig
/// judged against is known to be older than the one that removed it.
pub fn checkVoid(arena: Allocator, tree: *const Ast, world: *const World, out: *std.ArrayList(Finding)) Allocator.Error!void {
    if (world.judgedVersion()) |zig| {
        if (zig.order(std.SemanticVersion.parse(Syntax.void_init.gone().release) catch unreachable) == .lt) return;
    }
    var buffer: [2]Ast.Node.Index = undefined;
    for (0..tree.nodes.len) |n| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(n));
        const init = tree.fullStructInit(&buffer, node) orelse continue;
        if (init.ast.fields.len != 0) continue;
        const type_expr = init.ast.type_expr.unwrap() orelse continue;
        if (tree.nodeTag(type_expr) != .identifier or !std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(type_expr)), "void")) continue;
        const gone_ = Syntax.void_init.gone();
        try out.append(arena, .{
            .offset = tree.tokenStart(tree.nodeMainToken(type_expr)),
            .kind = .removed,
            .message = try arena.print("void{{}} was removed in {s}, use {s}", .{ gone_.release, gone_.use }),
            .item = "void{}",
            .replacement = gone_.use,
            .confidence = .exact,
            .left = .removed,
        });
    }
}

/// The syntax gone from the language that `parse_error` in `tree` is
/// about, judged from the tokens around it. Null when it is no such one.
pub fn syntaxAt(tree: *const Ast, parse_error: Ast.Error) ?Syntax {
    const tags = tree.tokens.items(.tag);
    const at = parse_error.token;
    const from = at -| 2;
    const to = @min(at + 2, @as(Ast.TokenIndex, @intCast(tags.len - 1)));
    var i = from;
    while (i <= to) : (i += 1) {
        if (syntaxOf(tree, i)) |syntax| return syntax;
    }
    return null;
}

/// The gone syntax the token at `i` starts, if it starts one.
fn syntaxOf(tree: *const Ast, i: Ast.TokenIndex) ?Syntax {
    const tags = tree.tokens.items(.tag);
    const next: Token.Tag = if (i + 1 < tags.len) tags[i + 1] else .eof;
    switch (tags[i]) {
        // Two `*` that touch: `**`, which is no token now.
        .asterisk => if (next == .asterisk and tree.tokenStart(i) + 1 == tree.tokenStart(i + 1)) return .array_multiplication,
        .keyword_errdefer => if (next == .pipe) return .errdefer_capture,
        .identifier => {
            const name = tree.tokenSlice(i);
            if (std.mem.eql(u8, name, "usingnamespace")) return .usingnamespace;
            if ((std.mem.eql(u8, name, "async") or std.mem.eql(u8, name, "await")) and (next == .identifier or next == .builtin)) return .async_await;
        },
        else => {},
    }
    return null;
}

fn expectSyntax(source: [:0]const u8, expected: ?Syntax) !void {
    var tree = try Ast.parse(std.testing.allocator, source, .{});
    defer tree.deinit(std.testing.allocator);
    try std.testing.expect(tree.errors.len > 0);
    try std.testing.expectEqual(expected, syntaxAt(&tree, tree.errors[0]));
}

test "syntaxAt: the gone syntax a parse error is about" {
    try expectSyntax("const a = [_]u8{0} ** 4;\n", .array_multiplication);
    try expectSyntax("pub usingnamespace @import(\"x.zig\");\n", .usingnamespace);
    try expectSyntax("fn f() !void {\n    errdefer |err| g(err);\n}\n", .errdefer_capture);
    try expectSyntax("fn f() void {\n    var frame = async g();\n}\n", .async_await);
    // A parse error about something else.
    try expectSyntax("fn f( {}\n", null);
}

test "every row names the release note of the release it says" {
    var buffer: [128]u8 = undefined;
    for (builtins) |row| try std.testing.expect(std.mem.startsWith(u8, row.gone.url, try std.mem.print(&buffer, "{s}{s}/release-notes.html#", .{ notes, row.gone.release })));
    for (std.enums.values(Syntax)) |syntax| {
        const gone_ = syntax.gone();
        try std.testing.expect(std.mem.startsWith(u8, gone_.url, try std.mem.print(&buffer, "{s}{s}/release-notes.html#", .{ notes, gone_.release })));
    }
}
