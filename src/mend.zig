//! Older Zig, made to parse: a std file of an earlier release rewritten so
//! that this Zig's parser takes it, keeping every declaration, its doc
//! comment and its line. For the history, which reads every release's std
//! with the parser zigdep is built with, and is used only on a file that
//! does not parse as it is.
//!
//! What changed in the language that std's own files used:
//!
//! - Array repetition, `a ** n`, is no longer an operator, and `**` is two
//!   `*`. It is only ever in an expression, so it becomes `a *  n`, which
//!   parses.
//! - `usingnamespace` is gone. `pub usingnamespace X;` re-exported X's
//!   declarations, so it becomes `pub const @"usingnamespace" = X;`: the
//!   history sees that the container had one, and does not call what came
//!   through it absent.
//! - `async f(x)` and `await f` are gone: the words become spaces. As a
//!   name (`.async`, `io.async(...)`, an enum's `async`, a call
//!   `await(x)` with the `(` touching, as std writes since 0.16) they stay.
//! - An inline assembly's clobbers were strings, `: "cc", "memory"`; they
//!   become `.{}`.
//! - A tab, once allowed in a comment, is an invalid token: it becomes a
//!   space.
//!
//! And what a newer Zig's std writes that this parser does not take, so
//! that `--zig-lib-dir` can point at a std newer than the build:
//!
//! - `bitpack struct` and `bitpack union`, as 0.18.0-dev writes `packed`,
//!   become `packed struct` and `packed union`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Token = std.zig.Token;

/// The name a mended `usingnamespace` declares.
pub const using_name = "usingnamespace";

/// Bytes `start` up to `end` become `text`.
const Edit = struct { start: usize, end: usize, text: []const u8 };

/// What a mend may change.
pub const Mode = enum {
    /// All of the above: for the history, which records a mended
    /// `usingnamespace` as a re-export and calls nothing that came
    /// through one absent.
    all,
    /// Only what leaves every name the file declares where a lookup finds
    /// it: for a std read as it is checked against. The names a
    /// `usingnamespace` brought in are in no declaration of the mended
    /// file, and a check would call them gone, so a file with one is not
    /// mended.
    keeping_names,
};

/// `source` rewritten as above. Null when `mode` is `keeping_names` and
/// the file has a `usingnamespace`. Allocated with `arena`.
pub fn mend(arena: Allocator, source: [:0]const u8, mode: Mode) Allocator.Error!?[:0]const u8 {
    // Tabs first: the tokenizer stops at an invalid token.
    const text = try arena.dupeSentinel(u8, source, 0);
    std.mem.replaceScalar(u8, text, '\t', ' ');

    var tokens: std.ArrayList(Token) = .empty;
    var tokenizer: std.zig.Tokenizer = .init(text);
    while (true) {
        const token = tokenizer.next();
        if (token.tag == .eof) break;
        if (mode == .keeping_names and token.tag == .identifier and std.mem.eql(u8, text[token.loc.start..token.loc.end], "usingnamespace") and
            (tokens.items.len == 0 or tokens.items[tokens.items.len - 1].tag != .period)) return null;
        try tokens.append(arena, token);
    }
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    var i: usize = 0;
    while (i < tokens.items.len) : (i += 1) {
        const edit = try editAt(arena, text, tokens.items, &i) orelse continue;
        try out.appendSlice(arena, text[at..edit.start]);
        try out.appendSlice(arena, edit.text);
        at = edit.end;
    }
    try out.appendSlice(arena, text[at..]);
    return try out.toOwnedSliceSentinel(arena, 0);
}

/// The edit the token at `i.*` starts, if it starts one. Moves `i` to the
/// last token the edit covers.
fn editAt(arena: Allocator, text: []const u8, tokens: []const Token, i: *usize) Allocator.Error!?Edit {
    const token = tokens[i.*];
    return switch (token.tag) {
        .asterisk => if (repeats(tokens, i.*)) .{ .start = token.loc.start, .end = token.loc.end, .text = " " } else null,
        .identifier => wordAt(text, tokens, i.*),
        .string_literal => if (isClobber(tokens, i.*)) try clobbers(arena, text, tokens, i) else null,
        else => null,
    };
}

/// The tag of the token `offset` from `tokens[i]`: `.invalid` before the
/// first, `.eof` past the last.
fn tagAt(tokens: []const Token, i: usize, offset: enum { before, after }) Token.Tag {
    return switch (offset) {
        .before => if (i > 0) tokens[i - 1].tag else .invalid,
        .after => if (i + 1 < tokens.len) tokens[i + 1].tag else .eof,
    };
}

/// The edit for the identifier `tokens[i]`, a word that is gone, if it is
/// one and is not a field's name.
fn wordAt(text: []const u8, tokens: []const Token, i: usize) ?Edit {
    if (tagAt(tokens, i, .before) == .period) return null;
    const token = tokens[i];
    const after = tagAt(tokens, i, .after);
    // `await(x)`, the `(` touching: a call of a function of that name.
    const call = after == .l_paren and tokens[i + 1].loc.start == token.loc.end;
    const instead = wordInstead(text[token.loc.start..token.loc.end], if (call) .invalid else after) orelse return null;
    return .{ .start = token.loc.start, .end = token.loc.end, .text = instead };
}

/// Whether the string literal `tokens[i]` is a clobber of an `asm`:
/// after a `:`, before a `,` or the `)` that ends it.
fn isClobber(tokens: []const Token, i: usize) bool {
    const after = tagAt(tokens, i, .after);
    return tagAt(tokens, i, .before) == .colon and (after == .comma or after == .r_paren) and inAsm(tokens, i);
}

/// What to write in place of the word `name`, a name not after a `.`,
/// when it is one of the words gone from the language. `after` is the
/// token that follows it.
fn wordInstead(name: []const u8, after: Token.Tag) ?[]const u8 {
    if (std.mem.eql(u8, name, "usingnamespace")) return "const @\"" ++ using_name ++ "\" =";
    if (std.mem.eql(u8, name, "bitpack")) return if (after == .keyword_struct or after == .keyword_union) "packed" else null;
    if (!std.mem.eql(u8, name, "async") and !std.mem.eql(u8, name, "await")) return null;
    // Before an operand it is the keyword; anywhere else, a name.
    return if (startsOperand(after)) "     " else null;
}

/// Whether the `*` at `i` is the second of a `**` between two operands.
fn repeats(tokens: []const Token, i: usize) bool {
    if (i < 2) return false;
    const first = tokens[i - 1];
    return first.tag == .asterisk and first.loc.end == tokens[i].loc.start and endsOperand(tokens[i - 2].tag);
}

/// Whether the token at `i` is directly inside an `asm (...)`: the
/// nearest `(` not closed before it is the one after `asm` or `asm
/// volatile`.
fn inAsm(tokens: []const Token, i: usize) bool {
    const at = openParen(tokens, i) orelse return false;
    return switch (tagAt(tokens, at, .before)) {
        .keyword_asm => true,
        .keyword_volatile => tagAt(tokens, at - 1, .before) == .keyword_asm,
        else => false,
    };
}

/// The `(` that `tokens[i]` is inside, back past any pair closed before
/// it. Null at top level.
fn openParen(tokens: []const Token, i: usize) ?usize {
    var depth: usize = 0;
    var at = i;
    while (at > 0) {
        at -= 1;
        switch (tokens[at].tag) {
            .r_paren => depth += 1,
            .l_paren => {
                if (depth == 0) return at;
                depth -= 1;
            },
            else => {},
        }
    }
    return null;
}

/// The edit that makes the string clobbers starting at `i.*` an empty
/// struct, with the line breaks they spanned. Moves `i` to the last.
fn clobbers(arena: Allocator, text: []const u8, tokens: []const Token, i: *usize) Allocator.Error!Edit {
    const start = tokens[i.*].loc.start;
    var last = i.*;
    while (last + 2 < tokens.len and tokens[last + 1].tag == .comma and tokens[last + 2].tag == .string_literal) last += 2;
    i.* = last;
    const end = tokens[last].loc.end;
    var instead: std.ArrayList(u8) = .empty;
    try instead.appendSlice(arena, ".{}");
    for (text[start..end]) |c| {
        if (c == '\n') try instead.append(arena, '\n');
    }
    return .{ .start = start, .end = end, .text = instead.items };
}

/// Whether a token of `tag` can start the operand `async` or `await` was
/// written before.
fn startsOperand(tag: Token.Tag) bool {
    return switch (tag) {
        .identifier, .builtin, .l_paren => true,
        else => false,
    };
}

/// Whether a token of `tag` can end an operand, so that a `**` after it
/// is between two.
fn endsOperand(tag: Token.Tag) bool {
    return switch (tag) {
        .identifier,
        .number_literal,
        .string_literal,
        .multiline_string_literal_line,
        .char_literal,
        .r_paren,
        .r_bracket,
        .r_brace,
        .period_asterisk,
        .question_mark,
        => true,
        else => false,
    };
}

fn expectMended(source: [:0]const u8, expected: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const mended = (try mend(arena_state.allocator(), source, .all)).?;
    try std.testing.expectEqualStrings(expected, mended);
    var tree = try std.zig.Ast.parse(std.testing.allocator, mended, .{});
    defer tree.deinit(std.testing.allocator);
    try std.testing.expectEqual(0, tree.errors.len);
}

test "mend: array repetition, and not a pointer to a pointer" {
    try expectMended(
        \\const a = [_]u8{0} ** 16;
        \\const b = "ab" ** 3 ++ "c";
        \\const P = **u8;
        \\fn f(p: **u8) void { _ = p; }
        \\
    ,
        \\const a = [_]u8{0} *  16;
        \\const b = "ab" *  3 ++ "c";
        \\const P = **u8;
        \\fn f(p: **u8) void { _ = p; }
        \\
    );
}

test "mend: usingnamespace becomes a declaration of that name; async, await and tabs go" {
    try expectMended(
        \\/// Doc.
        \\pub usingnamespace @import("x.zig");
        \\usingnamespace struct {};
        \\fn f() void {
        \\    var frame = async g();
        \\    _ = await frame;
        \\}
        \\
    ++ "//\ta tab in a comment\n",
        \\/// Doc.
        \\pub const @"usingnamespace" = @import("x.zig");
        \\const @"usingnamespace" = struct {};
        \\fn f() void {
        \\    var frame =       g();
        \\    _ =       frame;
        \\}
        \\// a tab in a comment
        \\
    );
}

test "mend: await( touching is a call of a function of that name" {
    try expectMended(
        \\fn f() void {
        \\    _ = await (frame);
        \\    await(ev, future);
        \\}
        \\
    ,
        \\fn f() void {
        \\    _ =       (frame);
        \\    await(ev, future);
        \\}
        \\
    );
}

test "mend: a newer Zig's bitpack is packed; bitpack as a name stays" {
    try expectMended(
        \\pub const Flags = bitpack struct(u8) { a: bool, _: u7 };
        \\const U = bitpack union { a: u8, b: i8 };
        \\const bitpack = 1;
        \\const x = bitpack + 1;
        \\
    ,
        \\pub const Flags = packed struct(u8) { a: bool, _: u7 };
        \\const U = packed union { a: u8, b: i8 };
        \\const bitpack = 1;
        \\const x = bitpack + 1;
        \\
    );
}

test "mend: a string or comment that says `**` or usingnamespace is left as it is" {
    try expectMended(
        \\// a ** b, usingnamespace
        \\const s = "x ** y usingnamespace";
        \\
    ,
        \\// a ** b, usingnamespace
        \\const s = "x ** y usingnamespace";
        \\
    );
}

test "mend: async as a name stays; clobbers as strings become an empty struct, lines kept" {
    try expectMended(
        \\const Tag = enum { sync, async };
        \\const t: Tag = .async;
        \\fn f(io: anytype) void {
        \\    _ = io.async(g, .{});
        \\    asm volatile ("syscall"
        \\        :
        \\        : [n] "{rax}" (&[_]usize{ 1, 2 }),
        \\        : "rcx", "r11",
        \\          "memory"
        \\    );
        \\}
        \\
    ,
        \\const Tag = enum { sync, async };
        \\const t: Tag = .async;
        \\fn f(io: anytype) void {
        \\    _ = io.async(g, .{});
        \\    asm volatile ("syscall"
        \\        :
        \\        : [n] "{rax}" (&[_]usize{ 1, 2 }),
        \\        : .{}
        \\
        \\    );
        \\}
        \\
    );
}

test "mend: keeping names, a file with a usingnamespace is not mended; one with bitpack is" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqual(null, try mend(arena, "pub usingnamespace @import(\"a.zig\");\nconst b = [_]u8{0} ** 2;\n", .keeping_names));
    try std.testing.expectEqualStrings(
        "const T = packed struct(u8) { a: u8 };\nconst u = e.usingnamespace;\n",
        (try mend(arena, "const T = bitpack struct(u8) { a: u8 };\nconst u = e.usingnamespace;\n", .keeping_names)).?,
    );
}
