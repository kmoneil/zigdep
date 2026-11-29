//! Checks one file: parse it, run the rules, print what they find.

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const allow = @import("allow.zig");
const baseline_zig = @import("baseline.zig");
const builtins = @import("builtins.zig");
const deprecated = @import("deprecated.zig");
const fix_zig = @import("fix.zig");
const Index = @import("index.zig").Index;
const markers = @import("markers.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const World = @import("world.zig").World;

pub const Error = Index.Error || Writer.Error;

/// What a run is narrowed to, for working through a large tree a part at
/// a time. A finding the run is narrowed away from is not written and does
/// not count; an allow comment that suppresses nothing is always written.
pub const Only = struct {
    /// `std.mem`: that name and every name under it.
    prefix: ?[]const u8 = null,
    /// What std says is gone by this Zig.
    removed_by: ?std.SemanticVersion = null,
    /// The baseline, when the run has one: what it holds of a file's
    /// findings is passed over, after the narrowing above.
    baseline: ?*baseline_zig.Run = null,

    fn takes(only: Only, finding: Finding) bool {
        if (finding.rule() == null) return true;
        if (only.prefix) |prefix| {
            const rest = std.mem.cutPrefix(u8, finding.item orelse return false, prefix) orelse return false;
            if (rest.len > 0 and rest[0] != '.') return false;
        }
        if (only.removed_by) |version| {
            if (!goneBy(finding.removal orelse return false, version)) return false;
        }
        return true;
    }
};

/// Whether a name with `removal` is gone in Zig `version`: "in 0.18.0" is
/// gone in 0.18.0, and "after 0.18.0" is still there in it and in every
/// 0.18.x, since a patch release removes nothing.
fn goneBy(removal: markers.Removal, version: std.SemanticVersion) bool {
    const at = parseVersion(removal.version) orelse return false;
    return switch (removal.when) {
        .in => at.order(version) != .gt,
        .after => version.major > at.major or (version.major == at.major and version.minor > at.minor),
    };
}

/// `0.18.0`, or `0.18` for the same.
pub fn parseVersion(text: []const u8) ?std.SemanticVersion {
    if (std.SemanticVersion.parse(text)) |version| return version else |_| {}
    if (std.mem.countScalar(u8, text, '.') != 1) return null;
    var buffer: [32]u8 = undefined;
    if (text.len + 2 > buffer.len) return null;
    @memcpy(buffer[0..text.len], text);
    @memcpy(buffer[text.len..][0..2], ".0");
    const parsed = std.SemanticVersion.parse(buffer[0 .. text.len + 2]) catch return null;
    // No pre-release or build part to point into `buffer`.
    return .{ .major = parsed.major, .minor = parsed.minor, .patch = parsed.patch };
}

/// Writes `source`'s parse errors or, if it parses, its findings among
/// what `only` takes to `out`, naming the file `path`. Returns how many it
/// wrote.
pub fn checkSource(gpa: Allocator, path: []const u8, source: [:0]const u8, world: *World, only: Only, out: *report.Out) Error!usize {
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);

    if (tree.errors.len > 0) {
        for (tree.errors) |parse_error| try out.parseError(gpa, path, tree, parse_error);
        return tree.errors.len;
    }

    // The rules' working memory and their findings live until the file is
    // written out.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    var taken: std.ArrayList(Finding) = .empty;
    for (try findings(arena, &tree, world)) |finding| {
        if (only.takes(finding)) try taken.append(arena, finding);
    }
    const kept: []const Finding = if (only.baseline) |baseline| try baseline.take(path, taken.items) else taken.items;
    for (kept) |finding| try out.finding(path, report.location(source, finding.offset), finding);
    return kept.len;
}

/// What `--fix` makes of one file.
pub const Fixed = struct {
    /// The file's text with the rewrites made. Null when there is none to
    /// make.
    source: ?[:0]const u8 = null,
    /// How many uses were rewritten.
    rewritten: usize = 0,
    /// How many uses are left as they are, by why.
    left: std.EnumArray(Finding.Left, usize) = .initFill(0),
};

/// How many times a file's rewrites are made over: a rewrite inside
/// another (a renamed argument of a call that is itself rewritten) is
/// made in what the outer one gives, the next time round.
const max_passes = 6;

pub const FixError = Index.Error || error{
    /// The text with the rewrites made does not parse, or there is still
    /// a use to rewrite however often they are made: a rewrite went
    /// wrong, and the file is best left alone.
    FixDidNotHold,
};

/// The rewrites `--fix` makes in `source`, among what `only` takes, and
/// the text they give, checked to parse and to need none of them again.
/// Allocated with `arena`; `gpa` holds the trees while they are read.
pub fn fixSource(gpa: Allocator, arena: Allocator, source: [:0]const u8, world: *World, only: Only) FixError!Fixed {
    var fixed: Fixed = .{};
    var text = source;
    for (0..max_passes) |pass| {
        const fixes = try fixesIn(gpa, arena, text, world, only, &fixed.left) orelse {
            // A file that does not parse is the check's to report; a
            // rewrite that does not is no rewrite.
            return if (pass == 0) fixed else error.FixDidNotHold;
        };
        if (fixes.len == 0) {
            if (pass > 0) fixed.source = text;
            return fixed;
        }
        text, const made = try fix_zig.apply(arena, text, fixes);
        fixed.rewritten += made;
    }
    return error.FixDidNotHold;
}

/// The rewrites to make in `text` among what `only` takes, and into
/// `left` how many uses have none, by why. Null if `text` does not parse.
fn fixesIn(gpa: Allocator, arena: Allocator, text: [:0]const u8, world: *World, only: Only, left: *std.EnumArray(Finding.Left, usize)) Index.Error!?[]const Finding.Fix {
    var tree = try Ast.parse(gpa, text, .{});
    defer tree.deinit(gpa);
    if (tree.errors.len > 0) return null;
    var fixes: std.ArrayList(Finding.Fix) = .empty;
    // What is left is what is left when there is no more to rewrite.
    left.* = .initFill(0);
    for (try findings(arena, &tree, world)) |finding| {
        if (!only.takes(finding)) continue;
        if (finding.fix) |fix| {
            try fixes.append(arena, fix);
        } else if (finding.left) |why| left.getPtr(why).* += 1;
    }
    return fixes.items;
}

/// Runs every rule over `tree` and returns the findings no allow comment
/// covers, and a report for each allow comment that covers none, in source
/// order. Allocated with `arena`.
pub fn findings(arena: Allocator, tree: *const Ast, world: *World) Index.Error![]Finding {
    var all: std.ArrayList(Finding) = .empty;
    try deprecated.check(arena, tree, world, &all);
    try builtins.check(arena, tree, world, &all);
    return keep(arena, tree.source, all.items);
}

/// Drops the findings an allow comment covers, adds a report for each allow
/// comment that covers none, and sorts the lot into source order.
fn keep(arena: Allocator, source: []const u8, all: []const Finding) Allocator.Error![]Finding {
    const comments = try allow.scan(arena, source);
    const used = try arena.alloc(bool, comments.len);
    @memset(used, false);
    var kept: std.ArrayList(Finding) = .empty;
    for (all) |finding| {
        const start = covered(source, finding) orelse {
            try kept.append(arena, finding);
            continue;
        };
        for (comments, used) |comment, *u| {
            if (comment.start == start) u.* = true;
        }
    }
    for (comments, used) |comment, u| {
        if (!u) try kept.append(arena, try allow.unused(arena, comment));
    }
    std.mem.sort(Finding, kept.items, {}, before);
    return kept.items;
}

/// The `//` of the allow comment that covers `finding`, if one does.
fn covered(source: []const u8, finding: Finding) ?usize {
    const rule = finding.rule() orelse return null;
    return allow.covering(source, report.location(source, finding.offset).line_start, rule);
}

fn before(_: void, a: Finding, b: Finding) bool {
    return a.offset < b.offset;
}

/// `checkSource`'s output for `source`, against a small std, for tests.
fn expectChecked(path: []const u8, source: [:0]const u8, count: usize, expected: []const u8) !void {
    return expectOnly(.{}, path, source, count, expected);
}

fn expectOnly(only: Only, path: []const u8, source: [:0]const u8, count: usize, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var index: Index = .init(gpa, .{ .memory = &.{.{ .path = "std.zig", .text =
        \\/// Deprecated in favor of `find`.
        \\pub const indexOf = find;
        \\pub fn find() void {}
        \\pub const mem = struct {
        \\    /// Deprecated; to be removed in 0.18.0.
        \\    pub fn old() void {}
        \\    /// Deprecated; to be removed after 0.18.0.
        \\    pub fn older() void {}
        \\};
        \\pub const memory = struct {
        \\    /// Deprecated; to be removed after 0.17.
        \\    pub fn late() void {}
        \\};
        \\
    }} });
    defer index.deinit();
    var world = (try World.init(arena_state.allocator(), &index, null)).?;
    var buffer: Writer.Allocating = .init(gpa);
    defer buffer.deinit();
    var out: report.Out = .init(&buffer.writer, .text);
    try std.testing.expectEqual(count, try checkSource(gpa, path, source, &world, only, &out));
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

test "an allow comment suppresses the finding on the line below, and one that suppresses nothing is reported" {
    try expectChecked("a.zig",
        \\const std = @import("std");
        \\fn f() void {
        \\    // zigdep: allow deprecated kept until the minimum Zig
        \\    // is the one that has find
        \\    std.indexOf();
        \\    // zigdep: allow deprecated nothing below is
        \\    std.find();
        \\    // zigdep: allow removed the wrong rule
        \\    std.indexOf();
        \\    std.indexOf(); // zigdep: allow deprecated at the end
        \\    // zigdep: allow deprecated
        \\    // zigdep: allow gone why
        \\    std.indexOf();
        \\}
        \\
    , 8,
        \\a.zig:6:5: allow: suppresses nothing: no deprecated finding on the line below it
        \\    hint: delete it, or move it directly above the line it excuses
        \\a.zig:8:5: allow: suppresses nothing: no removed finding on the line below it
        \\    hint: delete it, or move it directly above the line it excuses
        \\a.zig:9:9: deprecated: std.indexOf, use std.find
        \\a.zig:10:9: deprecated: std.indexOf, use std.find
        \\a.zig:10:20: allow: applies to the line below it, not its own line
        \\    hint: move it onto its own line, directly above the line it excuses
        \\a.zig:11:5: allow: gives no reason, so it suppresses nothing
        \\    hint: after the rule's name, say why the use stays
        \\a.zig:12:5: allow: no rule named 'gone' (rules: deprecated, removed)
        \\    hint: write it as `// zigdep: allow <rule> <reason>`
        \\a.zig:13:9: deprecated: std.indexOf, use std.find
        \\
    );
}

const narrowed =
    \\const std = @import("std");
    \\fn f() void {
    \\    std.indexOf();
    \\    std.mem.old();
    \\    std.mem.older();
    \\    std.memory.late();
    \\    // zigdep: allow deprecated nothing below is
    \\    std.find();
    \\}
    \\
;

test "--only: a name and what is under it, and not a name that starts the same" {
    try expectOnly(.{ .prefix = "std.mem" }, "a.zig", narrowed, 3,
        \\a.zig:4:13: deprecated: std.mem.old
        \\    hint: to be removed in 0.18.0
        \\a.zig:5:13: deprecated: std.mem.older
        \\    hint: to be removed after 0.18.0
        \\a.zig:7:5: allow: suppresses nothing: no deprecated finding on the line below it
        \\    hint: delete it, or move it directly above the line it excuses
        \\
    );
    try expectOnly(.{ .prefix = "std.indexOf" }, "a.zig", "const std = @import(\"std\");\nconst a = std.indexOf;\nconst b = std.mem.old;\n", 1,
        \\a.zig:2:15: deprecated: std.indexOf, use std.find
        \\
    );
}

test "--removed-by: what std says is gone by that Zig" {
    // In 0.18.0, and after 0.17: both gone in 0.18.0. After 0.18.0: not yet.
    try expectOnly(.{ .removed_by = parseVersion("0.18.0").? }, "a.zig", narrowed, 3,
        \\a.zig:4:13: deprecated: std.mem.old
        \\    hint: to be removed in 0.18.0
        \\a.zig:6:16: deprecated: std.memory.late
        \\    hint: to be removed after 0.17
        \\a.zig:7:5: allow: suppresses nothing: no deprecated finding on the line below it
        \\    hint: delete it, or move it directly above the line it excuses
        \\
    );
    // 0.17.1 is a 0.17: what goes after 0.17 is still there.
    try expectOnly(.{ .removed_by = parseVersion("0.17.1").? }, "a.zig", "const std = @import(\"std\");\nconst a = std.memory.late;\n", 0, "");
    try expectOnly(.{ .removed_by = parseVersion("0.19.0").?, .prefix = "std.mem" }, "a.zig", "const std = @import(\"std\");\nconst a = std.memory.late;\nconst b = std.mem.older;\n", 1,
        \\a.zig:3:19: deprecated: std.mem.older
        \\    hint: to be removed after 0.18.0
        \\
    );
}

test "parseVersion: three parts, or two" {
    try std.testing.expectEqual(std.SemanticVersion{ .major = 0, .minor = 18, .patch = 0 }, parseVersion("0.18").?);
    try std.testing.expectEqual(std.SemanticVersion{ .major = 0, .minor = 17, .patch = 1 }, parseVersion("0.17.1").?);
    try std.testing.expectEqual(null, parseVersion("next"));
    try std.testing.expectEqual(null, parseVersion("18"));
    try std.testing.expectEqual(null, parseVersion(""));
}
