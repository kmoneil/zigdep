//! `std.mem.copyForwards(T, dest, source)` and `copyBackwards` as
//! `@memmove`, which both their doc comments say to use (t70).
//!
//! Each copies all of source to the start of dest, which may be longer.
//! `@memmove` takes two as long, and copies right whichever way they
//! overlap, as each of the two does for the overlap it allows. So a call
//! becomes `@memmove(dest, source)` where the two are shown to be as long,
//! and `@memmove(dest[0..n], source)`, with `n` source's length, where they
//! are not. The second reads source twice, so it is made only where
//! reading source reads nothing else (`steady`).
//!
//! Two are shown to be as long when source is steady, and their lengths, as
//! sums of what they are written with, are the same sum: `x[a..b]` is
//! `b - a` long, `x[a..]` is `x.len - a`, and anything else `e` is
//! `e.len`. So `all[i .. all.len - 1]` and `all[i + 1 ..]` are as long,
//! and `buf[0..text.len]` and `text`.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

/// What the call `call`, of `copyForwards` or `copyBackwards` with its
/// three arguments, becomes: `@memmove(...)`. Null when it reads source
/// twice and reading source may do more.
pub fn rewrite(arena: Allocator, tree: *const Ast, call: Ast.full.Call) Allocator.Error!?[]const u8 {
    const dest = call.ast.params[1];
    const source = call.ast.params[2];
    if (try asLong(arena, tree, dest, source)) {
        return try arena.print("@memmove({s}, {s})", .{ tree.getNodeSource(dest), tree.getNodeSource(source) });
    }
    if (!steady(tree, source)) return null;
    const length = try lengthText(arena, tree, source);
    const space = if (length.binary) " " else "";
    return try arena.print("@memmove({f}[0{s}..{s}{s}], {s})", .{ postfix(tree, dest), space, space, length.text, tree.getNodeSource(source) });
}

/// Whether reading `node` does nothing but read it, so reading it twice
/// gives one value: names, literals, fields, `.*`, `.?`, `&`, indexes and
/// slices of those, and `+`, `-` and `*` between them. No call.
pub fn steady(tree: *const Ast, node: Node.Index) bool {
    return switch (tree.nodeTag(node)) {
        .identifier, .number_literal, .char_literal, .string_literal => true,
        .field_access, .unwrap_optional, .grouped_expression => steady(tree, tree.nodeData(node).node_and_token[0]),
        .deref, .address_of => steady(tree, tree.nodeData(node).node),
        .array_access, .add, .sub, .mul, .add_wrap, .sub_wrap, .mul_wrap => {
            const lhs, const rhs = tree.nodeData(node).node_and_node;
            return steady(tree, lhs) and steady(tree, rhs);
        },
        .slice_open, .slice, .slice_sentinel => {
            const slice = tree.fullSlice(node).?;
            if (!steady(tree, slice.ast.sliced) or !steady(tree, slice.ast.start)) return false;
            if (slice.ast.end.unwrap()) |end| if (!steady(tree, end)) return false;
            if (slice.ast.sentinel.unwrap()) |sentinel| if (!steady(tree, sentinel)) return false;
            return true;
        },
        else => false,
    };
}

/// A sum of what a length is written with, each with how many times it
/// is added (taken away when below 0), and a number.
const Sum = struct {
    terms: std.ArrayList(Term) = .empty,
    number: i128 = 0,

    const Term = struct { text: []const u8, times: i64 };

    fn add(sum: *Sum, arena: Allocator, text: []const u8, times: i64) Allocator.Error!void {
        for (sum.terms.items) |*term| {
            if (std.mem.eql(u8, term.text, text)) {
                term.times += times;
                return;
            }
        }
        try sum.terms.append(arena, .{ .text = text, .times = times });
    }

    /// `node`, `times` times over: what it adds up, or false when it is
    /// not steady.
    fn addNode(sum: *Sum, arena: Allocator, tree: *const Ast, node: Node.Index, times: i64) Allocator.Error!bool {
        switch (tree.nodeTag(node)) {
            .grouped_expression => return sum.addNode(arena, tree, tree.nodeData(node).node_and_token[0], times),
            .add, .sub => {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                const sign: i64 = if (tree.nodeTag(node) == .sub) -1 else 1;
                return try sum.addNode(arena, tree, lhs, times) and try sum.addNode(arena, tree, rhs, sign * times);
            },
            .number_literal => if (std.fmt.parseInt(u64, tree.getNodeSource(node), 0)) |value| {
                sum.number += @as(i128, value) * times;
                return true;
            } else |_| {},
            else => {},
        }
        if (!steady(tree, node)) return false;
        try sum.add(arena, try tokensOf(arena, tree, node, ""), times);
        return true;
    }

    /// Whether `a` and `b` add up to the same, whatever their names hold.
    fn same(a: *const Sum, b: *const Sum) bool {
        if (a.number != b.number) return false;
        return a.within(b) and b.within(a);
    }

    fn within(a: *const Sum, b: *const Sum) bool {
        outer: for (a.terms.items) |term| {
            if (term.times == 0) continue;
            for (b.terms.items) |other| {
                if (std.mem.eql(u8, term.text, other.text)) {
                    if (term.times != other.times) return false;
                    continue :outer;
                }
            }
            return false;
        }
        return true;
    }
};

/// `node`'s tokens with nothing between them, then `then`: the same text
/// however it is spaced or broken over lines.
fn tokensOf(arena: Allocator, tree: *const Ast, node: Node.Index, then: []const u8) Allocator.Error![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (tree.firstToken(node)..tree.lastToken(node) + 1) |token| try text.appendSlice(arena, tree.tokenSlice(@intCast(token)));
    try text.appendSlice(arena, then);
    return text.items;
}

/// The length of `node`, steady, as a sum. Null when it is not steady.
fn lengthOf(arena: Allocator, tree: *const Ast, node: Node.Index) Allocator.Error!?Sum {
    var sum: Sum = .{};
    switch (tree.nodeTag(node)) {
        .grouped_expression => return lengthOf(arena, tree, tree.nodeData(node).node_and_token[0]),
        .slice_open, .slice, .slice_sentinel => {
            const slice = tree.fullSlice(node).?;
            if (slice.ast.end.unwrap()) |end| {
                if (!try sum.addNode(arena, tree, end, 1)) return null;
            } else {
                if (!steady(tree, slice.ast.sliced)) return null;
                try sum.add(arena, try tokensOf(arena, tree, slice.ast.sliced, ".len"), 1);
            }
            if (!try sum.addNode(arena, tree, slice.ast.start, -1)) return null;
            return sum;
        },
        else => {
            if (!steady(tree, node)) return null;
            try sum.add(arena, try tokensOf(arena, tree, lenOf(tree, node), ".len"), 1);
            return sum;
        },
    }
}

/// Whether `dest` and `source` are shown to be as long: see the top.
/// Source is read after dest, between dest's bounds and its own, so all
/// of it is steady; of dest, what its length is read from.
fn asLong(arena: Allocator, tree: *const Ast, dest: Node.Index, source: Node.Index) Allocator.Error!bool {
    if (!steady(tree, source)) return false;
    const dest_length = try lengthOf(arena, tree, dest) orelse return false;
    const source_length = try lengthOf(arena, tree, source) orelse return false;
    return dest_length.same(&source_length);
}

/// What `.len` follows for `node`'s length: an array named by its
/// address, `&buf`, is `buf`, whose `.len` is the same.
fn lenOf(tree: *const Ast, node: Node.Index) Node.Index {
    if (tree.nodeTag(node) != .address_of) return node;
    const taken = tree.nodeData(node).node;
    return if (bindsAsPostfix(tree, taken)) taken else node;
}

/// Source's length as it is written in `dest[0..n]`: `n` of `x[0..n]`,
/// `b - a` of `x[a..b]`, `x.len - a` of `x[a..]`, or else `source.len`.
/// `binary` when it is a sum, around which zig fmt spaces the `..`.
fn lengthText(arena: Allocator, tree: *const Ast, source: Node.Index) Allocator.Error!struct { text: []const u8, binary: bool } {
    if (tree.fullSlice(source)) |slice| {
        const start = slice.ast.start;
        const from_zero = tree.nodeTag(start) == .number_literal and std.mem.eql(u8, tree.getNodeSource(start), "0");
        if (slice.ast.end.unwrap()) |end| {
            if (from_zero) return .{ .text = tree.getNodeSource(end), .binary = binary(tree, end) };
            return .{ .text = try arena.print("{s} - {f}", .{ tree.getNodeSource(end), operand(tree, start) }), .binary = true };
        }
        if (bindsAsPostfix(tree, slice.ast.sliced)) {
            if (from_zero) return .{ .text = try arena.print("{s}.len", .{tree.getNodeSource(slice.ast.sliced)}), .binary = false };
            return .{ .text = try arena.print("{s}.len - {f}", .{ tree.getNodeSource(slice.ast.sliced), operand(tree, start) }), .binary = true };
        }
    }
    return .{ .text = try arena.print("{f}.len", .{postfix(tree, source)}), .binary = false };
}

/// Whether zig fmt spaces the `..` of a slice with `node` for a bound.
fn binary(tree: *const Ast, node: Node.Index) bool {
    return switch (tree.nodeTag(node)) {
        .add, .sub, .mul, .add_wrap, .sub_wrap, .mul_wrap => true,
        else => false,
    };
}

/// `node` written after `-`: in parentheses when it is a sum, which the
/// `-` would split.
fn operand(tree: *const Ast, node: Node.Index) Written {
    return .{ .text = tree.getNodeSource(node), .wrap = binary(tree, node) };
}

/// `node` as it is written, to be followed by `[...]` or `.len`: an
/// address taken (`&buf`) as what it is taken of, since `buf[0..n]` is
/// `(&buf)[0..n]` for an array; and in parentheses when `[` would bind to
/// less of it.
fn postfix(tree: *const Ast, node: Node.Index) Written {
    const inner = lenOf(tree, node);
    return .{ .text = tree.getNodeSource(inner), .wrap = !bindsAsPostfix(tree, inner) };
}

/// Text to write, in parentheses or not.
const Written = struct {
    text: []const u8,
    wrap: bool,

    pub fn format(written: Written, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (written.wrap) return writer.print("({s})", .{written.text});
        try writer.writeAll(written.text);
    }
};

/// Whether `node` binds as tightly as a `[` or `.` that follows it.
fn bindsAsPostfix(tree: *const Ast, node: Node.Index) bool {
    return switch (tree.nodeTag(node)) {
        .identifier, .string_literal, .grouped_expression, .field_access, .unwrap_optional, .deref, .array_access => true,
        .slice_open, .slice, .slice_sentinel => true,
        .call, .call_comma, .call_one, .call_one_comma => true,
        .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => true,
        else => false,
    };
}

/// What `rewrite` makes of `const x = <call>;`, or null.
fn rewritten(arena: Allocator, call_text: []const u8) !?[]const u8 {
    const source = try arena.dupeSentinel(u8, try arena.print("const x = {s};\n", .{call_text}), 0);
    var tree = try Ast.parse(arena, source, .{});
    try std.testing.expectEqual(0, tree.errors.len);
    const declaration = tree.fullVarDecl(tree.rootDecls()[0]).?;
    var buffer: [1]Node.Index = undefined;
    return rewrite(arena, &tree, tree.fullCall(&buffer, declaration.ast.init_node.unwrap().?).?);
}

fn expectRewritten(expected: ?[]const u8, call_text: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const got = try rewritten(arena_state.allocator(), call_text);
    if (expected) |want| {
        try std.testing.expectEqualStrings(want, got orelse return error.TestExpectedRewrite);
    } else try std.testing.expectEqual(null, got);
}

test "rewrite: two shown to be as long are passed as they are" {
    try expectRewritten("@memmove(items[at..][0..n], items[at + 1 ..][0..n])", "std.mem.copyForwards(u32, items[at..][0..n], items[at + 1 ..][0..n])");
    try expectRewritten("@memmove(all[i .. all.len - 1], all[i + 1 ..])", "std.mem.copyForwards(T, all[i .. all.len - 1], all[i + 1 ..])");
    try expectRewritten("@memmove(grown[slot + 1 ..], grown[slot .. grown.len - 1])", "std.mem.copyBackwards(T, grown[slot + 1 ..], grown[slot .. grown.len - 1])");
    try expectRewritten("@memmove(buf[s - 1 .. e - 1], buf[s..e])", "std.mem.copyForwards(u8, buf[s - 1 .. e - 1], buf[s..e])");
    try expectRewritten("@memmove(self.pwd.items[0..pwd.len], pwd)", "std.mem.copyForwards(u8, self.pwd.items[0..pwd.len], pwd)");
    try expectRewritten("@memmove(buf[1 .. rest.len + 1], rest)", "std.mem.copyForwards(u8, buf[1 .. rest.len + 1], rest)");
    try expectRewritten("@memmove(&a, b[0..a.len])", "std.mem.copyForwards(u8, &a, b[0..a.len])");
    try expectRewritten("@memmove(a[0..b.len], &b)", "std.mem.copyForwards(u8, &a, &b)");
    // Spacing and line breaks are not what is written.
    try expectRewritten("@memmove(x[0..self.n], y[0..self .n])", "std.mem.copyForwards(u8, x[0..self.n], y[0..self .n])");
}

test "rewrite: dest cut to source's length, written as short as it is shown" {
    try expectRewritten("@memmove(buf[0..text.len], text)", "std.mem.copyForwards(u8, buf, text)");
    try expectRewritten("@memmove(buf[0..dot], name[0..dot])", "std.mem.copyForwards(u8, buf, name[0..dot])");
    try expectRewritten("@memmove(store[0..self.name.len], self.name)", "std.mem.copyForwards(u8, &store, self.name)");
    try expectRewritten("@memmove(raw[0..remaining][0 .. raw_len - raw_pos], raw[raw_pos..raw_len])", "std.mem.copyForwards(u8, raw[0..remaining], raw[raw_pos..raw_len])");
    try expectRewritten("@memmove(to[0 .. len - (at + 1)], items[at + 1 .. len])", "std.mem.copyForwards(u8, to, items[at + 1 .. len])");
    try expectRewritten("@memmove(to[0 .. items.len - head], items[head..])", "std.mem.copyForwards(u8, to, items[head..])");
    try expectRewritten("@memmove(to[0 .. n + 1], items[0 .. n + 1])", "std.mem.copyForwards(u8, to, items[0 .. n + 1])");
    try expectRewritten("@memmove(buf()[0..text.len], text)", "std.mem.copyForwards(u8, buf(), text)");
    try expectRewritten("@memmove((a orelse b)[0..text.len], text)", "std.mem.copyForwards(u8, a orelse b, text)");
    try expectRewritten("@memmove(store[2..][0..\"ab\".len], \"ab\")", "std.mem.copyForwards(u8, store[2..], \"ab\")");
}

test "rewrite: a source read twice that does more than be read is left" {
    try expectRewritten(null, "std.mem.copyForwards(u8, buf, next())");
    try expectRewritten(null, "std.mem.copyForwards(u8, buf, list.items[0..count()])");
    // As long, but only by reading a call twice.
    try expectRewritten(null, "std.mem.copyForwards(u8, a[0..f()], b[0..f()])");
}
