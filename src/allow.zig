//! The allow comment, `// zigdep: allow <rule> <reason>`, suppresses a report
//! of `rule` on the line after it. It may sit anywhere in the run of `//`
//! comment lines directly above the reported line, so a reason can wrap.
//! The reason is required: an allow comment without one suppresses nothing,
//! so every exception says why it is there.
//!
//! Every allow comment is accounted for. One that suppresses nothing, because
//! nothing on the line below breaks its rule any more, or because it names no
//! rule zigdep has, gives no reason, or sits at the end of a line of code, is
//! reported itself: an allow that outlived the use it excused would
//! otherwise excuse whatever deprecated name is written there next.

const std = @import("std");
const Allocator = std.mem.Allocator;

const report = @import("report.zig");
const Finding = report.Finding;
const Rule = report.Rule;

/// An allow comment, by where its `//` is and what it says.
pub const Comment = struct {
    start: usize,
    meaning: Meaning,
};

/// What an allow comment says, as `scan` reads it.
pub const Meaning = union(enum) {
    /// Well formed: suppresses a report of the rule on the line below.
    allows: Rule,
    unknown_rule: []const u8,
    no_rule,
    no_reason,
    /// At the end of a line of code, where it applies to nothing.
    trailing,
};

/// Every allow comment in `source`, in order: each `//` comment, doc
/// comments aside, whose text starts `zigdep: allow`.
pub fn scan(arena: Allocator, source: []const u8) Allocator.Error![]Comment {
    var comments: std.ArrayList(Comment) = .empty;
    var line_start: usize = 0;
    while (line_start < source.len) {
        const line_end = std.mem.findScalarPos(u8, source, line_start, '\n') orelse source.len;
        const from = line_start + bomAt(source, line_start);
        const line = source[from..line_end];
        if (commentStart(line)) |at| {
            if (parse(line[at..])) |meaning| {
                const after_code = std.mem.trim(u8, line[0..at], " \t").len > 0;
                try comments.append(arena, .{ .start = from + at, .meaning = if (after_code) .trailing else meaning });
            }
        }
        line_start = line_end + 1;
    }
    return comments.items;
}

/// The `//` of the allow comment that suppresses a report of `rule` on the
/// line that starts at byte `line_start` of `source`, if there is one in
/// the comment lines directly above it.
pub fn covering(source: []const u8, line_start: usize, rule: Rule) ?usize {
    var end = line_start;
    while (end > 0) {
        // `end` is just past a '\n'; the line above runs up to that '\n'.
        const start = if (std.mem.findScalarLast(u8, source[0 .. end - 1], '\n')) |i| i + 1 else 0;
        const from = start + bomAt(source, start);
        const raw = source[from .. end - 1];
        const line = std.mem.trimStart(u8, raw, " \t");
        if (!std.mem.startsWith(u8, line, "//")) return null;
        if (allowsRule(line, rule)) return from + (raw.len - line.len);
        end = start;
    }
    return null;
}

/// How many bytes of a UTF-8 byte order mark start the line at
/// `line_start`: zig reads past one at the start of a file, so they are
/// no code before a comment there.
fn bomAt(source: []const u8, line_start: usize) usize {
    return if (line_start == 0 and std.mem.startsWith(u8, source, "\xEF\xBB\xBF")) 3 else 0;
}

/// Where the line an allow comment at byte `start` of `source` excuses
/// starts: the first after the comment's own that is not a `//` comment
/// line. Null when there is none.
pub fn excused(source: []const u8, start: usize) ?usize {
    var at = (std.mem.findScalarPos(u8, source, start, '\n') orelse return null) + 1;
    while (at < source.len) {
        const end = std.mem.findScalarPos(u8, source, at, '\n') orelse source.len;
        if (!std.mem.startsWith(u8, std.mem.trimStart(u8, source[at..end], " \t"), "//")) return at;
        at = end + 1;
    }
    return null;
}

test "excused: the line under the comment lines, or none" {
    const source = "    // zigdep: allow deprecated why\n    // and more\n    f(); // zigdep: allow x\ng();\n// last\n";
    try std.testing.expectEqual(std.mem.find(u8, source, "    f").?, excused(source, 4).?);
    try std.testing.expectEqual(std.mem.find(u8, source, "g();").?, excused(source, std.mem.find(u8, source, "// zigdep: allow x").?).?);
    try std.testing.expectEqual(null, excused(source, std.mem.find(u8, source, "// last").?));
    try std.testing.expectEqual(null, excused("// zigdep: allow deprecated why", 0));
}

/// Whether `line` is a well-formed allow comment on a line of its own:
/// one that suppresses a report on the line it excuses. What a change
/// deleted can have left a line to report only if it was one.
pub fn allows(line: []const u8) bool {
    const at = commentStart(line) orelse return false;
    if (std.mem.trim(u8, line[0..at], " \t").len > 0) return false;
    const meaning = parse(line[at..]) orelse return false;
    return meaning == .allows;
}

test "allows: only a well-formed allow comment on its own line" {
    try std.testing.expect(allows("    // zigdep: allow deprecated kept for 0.16\r"));
    try std.testing.expect(!allows("const label = \"zigdep: allow deprecated why\";"));
    try std.testing.expect(!allows("f(); // zigdep: allow deprecated why"));
    try std.testing.expect(!allows("// zigdep: allow deprecated"));
    try std.testing.expect(!allows("// zigdep: unrelated text"));
    try std.testing.expect(!allows("/// zigdep: allow deprecated why"));
}

/// The report for an allow comment that suppressed nothing. Allocated
/// with `arena`.
pub fn unused(arena: Allocator, comment: Comment) Allocator.Error!Finding {
    const form = "write it as `// zigdep: allow <rule> <reason>`";
    const message: []const u8, const hint: []const u8 = switch (comment.meaning) {
        .allows => |rule| .{
            try arena.print("suppresses nothing: no {t} finding on the line below it", .{rule}),
            "delete it, or move it directly above the line it excuses",
        },
        .unknown_rule => |name| .{ try arena.print("no rule named '{s}' (rules: {s})", .{ name, report.rule_names }), form },
        .no_rule => .{ "names no rule, so it suppresses nothing", form },
        .no_reason => .{ "gives no reason, so it suppresses nothing", "after the rule's name, say why the use stays" },
        .trailing => .{ "applies to the line below it, not its own line", "move it onto its own line, directly above the line it excuses" },
    };
    return .{ .offset = comment.start, .kind = .allow, .message = message, .hint = hint };
}

/// What `comment`, from its `//`, says as an allow comment; null if it is
/// not one. Doc comments (`///`, `//!`) are not: the `/` or `!` after `//`
/// stops the `zigdep:` match.
fn parse(comment: []const u8) ?Meaning {
    const body = std.mem.trimStart(u8, comment[2..], " \t");
    const rest = std.mem.cutPrefix(u8, body, "zigdep:") orelse return null;
    var words = std.mem.tokenizeAny(u8, rest, " \t\r");
    const verb = words.next() orelse return null;
    if (!std.mem.eql(u8, verb, "allow")) return null;
    const name = words.next() orelse return .no_rule;
    const rule = std.meta.stringToEnum(Rule, name) orelse return .{ .unknown_rule = name };
    if (words.next() == null) return .no_reason;
    return .{ .allows = rule };
}

/// Where the `//` comment on `line` starts, if it has one. A string or
/// character literal cannot span lines in Zig, and `\\` starts a multiline
/// string line that runs to the end of the line, so the line alone says.
fn commentStart(line: []const u8) ?usize {
    var i: usize = 0;
    while (i < line.len) : (i += 1) switch (line[i]) {
        '"', '\'' => |quote| i = closing(line, i, quote),
        '/' => if (std.mem.startsWith(u8, line[i..], "//")) return i,
        '\\' => if (std.mem.startsWith(u8, line[i..], "\\\\")) return null,
        else => {},
    };
    return null;
}

/// Where the literal that `quote` opens at `open` of `line` closes, past
/// its escapes: the line's end when it does not.
fn closing(line: []const u8, open: usize, quote: u8) usize {
    var i = open + 1;
    while (i < line.len and line[i] != quote) : (i += 1) {
        if (line[i] == '\\') i += 1;
    }
    return i;
}

/// Whether the `//` comment `line` is an allow comment for `rule`.
fn allowsRule(line: []const u8, rule: Rule) bool {
    const meaning = parse(line) orelse return false;
    return meaning == .allows and meaning.allows == rule;
}

/// The byte offset where line `n` (0-based) of `source` starts. For tests.
fn lineStart(source: []const u8, n: usize) usize {
    var start: usize = 0;
    for (0..n) |_| start = std.mem.findScalarPos(u8, source, start, '\n').? + 1;
    return start;
}

fn expectAllows(expected: bool, source: []const u8, line: usize) !void {
    try std.testing.expectEqual(expected, covering(source, lineStart(source, line), .deprecated) != null);
}

test "allow comment on the line before" {
    const source =
        \\fn f() void {
        \\    // zigdep: allow deprecated kept until the minimum Zig is 0.18
        \\    return &.{g()};
        \\}
    ;
    try expectAllows(true, source, 2);
}

test "allow comment with extra spacing and CRLF line ends" {
    try expectAllows(true, "\t//zigdep:   allow\tdeprecated  why\r\n    x;\r\n", 1);
}

test "reason may wrap onto following comment lines" {
    const source =
        \\    // zigdep: allow deprecated kept until the minimum Zig is 0.18,
        \\    // which has the new name
        \\    return &.{g()};
    ;
    try expectAllows(true, source, 2);
}

test "no reason, no suppression" {
    try expectAllows(false, "// zigdep: allow deprecated\nx;\n", 1);
    try expectAllows(false, "// zigdep: allow deprecated   \nx;\n", 1);
}

test "a different rule, verb or prefix does not suppress" {
    try expectAllows(false, "// zigdep: allow deprecateds because\nx;\n", 1);
    try expectAllows(false, "// zigdep: deny deprecated because\nx;\n", 1);
    try expectAllows(false, "// deprecated-lint: allow deprecated because\nx;\n", 1);
    try expectAllows(false, "// note zigdep: allow deprecated because\nx;\n", 1);
}

test "doc comments do not count" {
    try expectAllows(false, "/// zigdep: allow deprecated because\nx;\n", 1);
    try expectAllows(false, "//! zigdep: allow deprecated because\nx;\n", 1);
}

test "only the comment run directly above counts" {
    // A code line or a blank line ends the run.
    try expectAllows(false, "// zigdep: allow deprecated because\ny;\nx;\n", 2);
    try expectAllows(false, "// zigdep: allow deprecated because\n\nx;\n", 2);
    // A trailing comment on the line itself is not the line before.
    try expectAllows(false, "x; // zigdep: allow deprecated because\n", 0);
}

test "a multiline string line that looks like a comment does not count" {
    const source =
        \\const s =
        \\    \\// zigdep: allow deprecated because
        \\;
    ;
    try expectAllows(false, source, 2);
}

test "first line of the file has no line before" {
    try expectAllows(false, "x;\n", 0);
}

test "covering gives the allow comment's `//`" {
    const source = "f();\n    // zigdep: allow deprecated why\nx;\n";
    try std.testing.expectEqual(std.mem.find(u8, source, "//").?, covering(source, lineStart(source, 2), .deprecated).?);
}

test "scan and covering: a byte order mark before an allow comment on the first line is no code" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const source = "\xEF\xBB\xBF// zigdep: allow deprecated kept for 0.16\nconst at = std.mem.indexOf;\n";
    const comments = try scan(arena_state.allocator(), source);
    try std.testing.expectEqual(1, comments.len);
    try std.testing.expectEqual(3, comments[0].start);
    try std.testing.expectEqual(Meaning{ .allows = .deprecated }, comments[0].meaning);
    try std.testing.expectEqual(3, covering(source, lineStart(source, 1), .deprecated).?);
    // Past the first line, the same bytes are text.
    try std.testing.expectEqual(.trailing, (try scan(arena_state.allocator(), "x\n\xEF\xBB\xBF// zigdep: allow deprecated why\n"))[0].meaning);
}

test "scan: every allow comment, and what it says" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const source =
        \\// zigdep: allow deprecated why
        \\    // zigdep: allow deprecatd why
        \\// zigdep: allow deprecated
        \\// zigdep:   allow
        \\x; // zigdep: allow deprecated why
        \\/// zigdep: allow deprecated why
        \\// zigdep: deny deprecated why
        \\// see zigdep: allow deprecated why
        \\const s = "// zigdep: allow deprecated why";
        \\const c = '"'; // zigdep: allow deprecated why
        \\const m =
        \\    \\// zigdep: allow deprecated why
        \\;
    ;
    const comments = try scan(arena_state.allocator(), source);
    const expected = [_]Comment{
        .{ .start = lineStart(source, 0), .meaning = .{ .allows = .deprecated } },
        .{ .start = lineStart(source, 1) + 4, .meaning = .{ .unknown_rule = "deprecatd" } },
        .{ .start = lineStart(source, 2), .meaning = .no_reason },
        .{ .start = lineStart(source, 3), .meaning = .no_rule },
        .{ .start = lineStart(source, 4) + 3, .meaning = .trailing },
        .{ .start = lineStart(source, 9) + 15, .meaning = .trailing },
    };
    try std.testing.expectEqualDeep(@as([]const Comment, &expected), comments);
}
