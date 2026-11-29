//! What zigdep reports, and how it writes it. The text form is
//! `path:line:col: <rule>: <message>`, then the hint, when there is one, on
//! its own line. A parse error has `error` in the rule's place.

const std = @import("std");
const Ast = std.zig.Ast;
const Writer = std.Io.Writer;

/// Every rule, by the one lowercase word that names it in reports.
pub const Rule = enum {
    /// A use of a name the Zig in use marks deprecated: it still compiles.
    deprecated,
    /// A use of a name the Zig in use no longer has: it does not compile.
    removed,
};

pub const Finding = struct {
    /// The byte in the source the report points at.
    offset: usize,
    rule: Rule,
    /// What is used and what to use in its place.
    message: []const u8,
    /// One more line: when the name goes, or what the rewrite takes.
    hint: ?[]const u8 = null,
};

/// Where byte `offset` of `source` is, counted as `Ast.tokenLocation`
/// counts: lines and columns from 0, a column a byte.
pub fn location(source: []const u8, offset: usize) Ast.Location {
    const line_start = if (std.mem.findScalarLast(u8, source[0..offset], '\n')) |i| i + 1 else 0;
    return .{
        .line = std.mem.count(u8, source[0..line_start], "\n"),
        .column = offset - line_start,
        .line_start = line_start,
        .line_end = std.mem.findScalarPos(u8, source, offset, '\n') orelse source.len,
    };
}

/// `loc` is where `finding.offset` is, from `location`.
pub fn write(w: *Writer, path: []const u8, loc: Ast.Location, finding: Finding) Writer.Error!void {
    try w.print("{s}:{d}:{d}: {t}: {s}\n", .{ path, loc.line + 1, loc.column + 1, finding.rule, finding.message });
    if (finding.hint) |hint| try w.print("    hint: {s}\n", .{hint});
}

/// The location and message `zig ast-check` gives for the same error.
pub fn writeParseError(w: *Writer, path: []const u8, tree: Ast, parse_error: Ast.Error) Writer.Error!void {
    const loc = tree.tokenLocation(0, parse_error.token);
    const column = loc.column + tree.errorOffset(parse_error);
    try w.print("{s}:{d}:{d}: error: ", .{ path, loc.line + 1, column + 1 });
    try tree.renderError(parse_error, w);
    try w.writeByte('\n');
}

/// Writes every report of a run, and counts them.
pub const Out = struct {
    w: *Writer,
    findings: std.EnumArray(Rule, usize) = .initFill(0),
    parse_errors: usize = 0,

    pub fn init(w: *Writer) Out {
        return .{ .w = w };
    }

    /// `loc` is where `f.offset` is, from `location`.
    pub fn finding(out: *Out, path: []const u8, loc: Ast.Location, f: Finding) Writer.Error!void {
        out.findings.getPtr(f.rule).* += 1;
        return write(out.w, path, loc, f);
    }

    pub fn parseError(out: *Out, path: []const u8, tree: Ast, parse_error: Ast.Error) Writer.Error!void {
        out.parse_errors += 1;
        return writeParseError(out.w, path, tree, parse_error);
    }
};

test "write: a finding with a hint, and one without" {
    const source = "const std = @import(\"std\");\nconst i = std.mem.indexOf(u8, a, b);\n";
    const at = std.mem.find(u8, source, "indexOf").?;
    var buffer: Writer.Allocating = .init(std.testing.allocator);
    defer buffer.deinit();
    var out: Out = .init(&buffer.writer);
    try out.finding("src/a.zig", location(source, at), .{
        .offset = at,
        .rule = .deprecated,
        .message = "std.mem.indexOf, use std.mem.find",
    });
    try out.finding("src/a.zig", location(source, at), .{
        .offset = at,
        .rule = .deprecated,
        .message = "std.lang.OptimizeMode, use std.lang.Optimize",
        .hint = "to be removed after 0.18.0",
    });
    try std.testing.expectEqualStrings(
        \\src/a.zig:2:19: deprecated: std.mem.indexOf, use std.mem.find
        \\src/a.zig:2:19: deprecated: std.lang.OptimizeMode, use std.lang.Optimize
        \\    hint: to be removed after 0.18.0
        \\
    , buffer.written());
    try std.testing.expectEqual(2, out.findings.get(.deprecated));
    try std.testing.expectEqual(0, out.findings.get(.removed));
}

test "writeParseError: where and what zig ast-check says" {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, "fn f( {}\n", .{});
    defer tree.deinit(gpa);
    var buffer: Writer.Allocating = .init(gpa);
    defer buffer.deinit();
    var out: Out = .init(&buffer.writer);
    for (tree.errors) |parse_error| try out.parseError("src/bad.zig", tree, parse_error);
    try std.testing.expectEqualStrings("src/bad.zig:1:7: error: expected type expression, found '{'\n", buffer.written());
    try std.testing.expectEqual(1, out.parse_errors);
}

test "location: counted as Ast.tokenLocation counts" {
    const source = "fn f() []const u8 {\n\treturn &.{g()};\n}\n";
    var tree = try Ast.parse(std.testing.allocator, source, .{});
    defer tree.deinit(std.testing.allocator);
    for (0..tree.tokens.len) |i| {
        const token: Ast.TokenIndex = @intCast(i);
        try std.testing.expectEqual(tree.tokenLocation(0, token), location(source, tree.tokenStart(token)));
    }
}
