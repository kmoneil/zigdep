//! Checks one file: parse it, run the rules, print what they find.

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const allow = @import("allow.zig");
const baseline_zig = @import("baseline.zig");
const builtins = @import("builtins.zig");
const deprecated = @import("deprecated.zig");
const diff = @import("diff.zig");
const fix_zig = @import("fix.zig");
const language = @import("language.zig");
const Index = @import("index.zig").Index;
const markers = @import("markers.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const World = @import("world.zig").World;

/// What checking a file can fail with.
pub const Error = Index.Error || Writer.Error;

/// What a run is narrowed to, for working through a large tree a part at
/// a time, or through a change. A finding the run is narrowed away from is
/// not written and does not count. An allow comment that suppresses
/// nothing is written whatever the names narrowed to, and with `changed`
/// when its line or the line it excuses is one.
pub const Only = struct {
    /// `std.mem`: that name and every name under it.
    prefix: ?[]const u8 = null,
    /// What std says is gone by this Zig.
    removed_by: ?std.SemanticVersion = null,
    /// The baseline, when the run has one: what it holds of a file's
    /// findings is passed over, after the narrowing above.
    baseline: ?*baseline_zig.Run = null,
    /// With `--diff`, the bytes of the file's lines the change touched: a
    /// finding is taken only on one of them, after the baseline has had
    /// the file whole. Null for every line.
    changed: ?[]const diff.Span = null,

    /// Whether `finding`, in `source`, is on a line `changed` holds.
    fn onChanged(only: Only, source: []const u8, finding: Finding) bool {
        const changed = only.changed orelse return true;
        if (diff.touches(changed, source, finding.offset)) return true;
        if (finding.kind != .allow) return false;
        // An allow comment left over a line the change fixed.
        const excused = allow.excused(source, finding.offset) orelse return false;
        return diff.touches(changed, source, excused);
    }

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
        for (tree.errors) |parse_error| {
            const syntax = language.syntaxAt(&tree, parse_error);
            try out.parseError(gpa, path, tree, parse_error, if (syntax) |gone| gone.hint() else null);
        }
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
    const kept = try narrow(arena, path, source, only, taken.items);
    // In source order, so each line is counted once.
    var locator: report.Locator = .{ .source = source };
    for (kept) |finding| try out.finding(path, locator.at(finding.offset), finding);
    return kept.len;
}

/// Of `taken`, the findings of the file at `path` the names narrowed to,
/// what to report: what the baseline does not hold of the file whole,
/// and of that what is on a changed line. Allocated with `arena`.
fn narrow(arena: Allocator, path: []const u8, source: []const u8, only: Only, taken: []const Finding) Allocator.Error![]const Finding {
    const baseline = only.baseline orelse return onChanged(arena, source, only, taken);
    const from = baseline.over.items.len;
    const kept = try onChanged(arena, source, only, try baseline.take(path, taken));
    if (only.changed != null) baseline.keepOver(from, kept);
    return kept;
}

/// Those of `all` on a line `only.changed` holds. Allocated with `arena`.
fn onChanged(arena: Allocator, source: []const u8, only: Only, all: []const Finding) Allocator.Error![]const Finding {
    if (only.changed == null) return all;
    var kept: std.ArrayList(Finding) = .empty;
    for (all) |finding| {
        if (only.onChanged(source, finding)) try kept.append(arena, finding);
    }
    return kept.items;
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
    /// With `source`, where the changed lines are in it: as `Only.changed`
    /// was, moved by the rewrites.
    changed: ?[]const diff.Span = null,
};

/// How many times a file's rewrites are made over: a rewrite inside
/// another (a renamed argument of a call that is itself rewritten) is
/// made in what the outer one gives, the next time round.
const max_passes = 6;

/// What `fixSource` can fail with.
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
    // What each pass takes: with `--diff`, the changed lines as they are
    // in its text.
    var pass_only = only;
    var text = source;
    for (0..max_passes) |pass| {
        const fixes = try fixesIn(gpa, arena, text, world, pass_only, &fixed.left) orelse {
            // A file that does not parse is the check's to report; a
            // rewrite that does not is no rewrite.
            return if (pass == 0) fixed else error.FixDidNotHold;
        };
        if (fixes.len == 0) {
            if (pass > 0) fixed.source = text;
            fixed.changed = pass_only.changed;
            return fixed;
        }
        const made = try fix_zig.chosen(arena, fixes);
        if (pass_only.changed) |changed| pass_only.changed = try diff.mapSpans(arena, changed, made);
        text, const count = try fix_zig.apply(arena, text, made);
        fixed.rewritten += count;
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
        if (!only.takes(finding) or !only.onChanged(text, finding)) continue;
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
    try language.check(arena, tree, world, &all);
    try language.checkVoid(arena, tree, world, &all);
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
    return allow.covering(source, report.lineStart(source, finding.offset), rule);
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

test "--diff: a finding on a changed line, an allow comment on its own or the one it excuses, a parse error wherever it is" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Line 4, and line 8, which the allow comment on line 7 excuses.
    const changed = try diff.spans(arena, narrowed, .{ .changed = &.{ .{ .first = 4, .last = 4 }, .{ .first = 8, .last = 8 } } });
    try expectOnly(.{ .changed = changed }, "a.zig", narrowed, 2,
        \\a.zig:4:13: deprecated: std.mem.old
        \\    hint: to be removed in 0.18.0
        \\a.zig:7:5: allow: suppresses nothing: no deprecated finding on the line below it
        \\    hint: delete it, or move it directly above the line it excuses
        \\
    );
    try expectOnly(.{ .changed = &.{} }, "a.zig", narrowed, 0, "");
    try expectOnly(.{ .changed = &.{} }, "src/bad.zig", "const a = 1;\nfn f( {}\n", 1, "src/bad.zig:2:7: error: expected type expression, found '{'\n");
}

test "parseVersion: three parts, or two" {
    try std.testing.expectEqual(std.SemanticVersion{ .major = 0, .minor = 18, .patch = 0 }, parseVersion("0.18").?);
    try std.testing.expectEqual(std.SemanticVersion{ .major = 0, .minor = 17, .patch = 1 }, parseVersion("0.17.1").?);
    try std.testing.expectEqual(null, parseVersion("next"));
    try std.testing.expectEqual(null, parseVersion("18"));
    try std.testing.expectEqual(null, parseVersion(""));
}

/// `checkSource`'s output for `source` against a small std and a made-up
/// history of two releases, judged against release `target` of it, or,
/// with none, as a std newer than both.
fn expectJudged(target: ?u8, source: [:0]const u8, expected: []const u8) !void {
    const history_zig = @import("history.zig");
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var index: Index = .init(gpa, .{ .memory = &.{.{ .path = "std.zig", .text =
        \\/// Deprecated in favor of `find`.
        \\pub const indexOf = find;
        \\pub fn find() void {}
        \\pub fn took() void {}
        \\
    }} });
    defer index.deinit();
    const S = struct {
        // Deprecated in 0.1.0, taken back in 0.2.0.
        const took = [_]history_zig.Span{.{ .first = 0, .last = 1, .since = 0, .ended = 1, .replacement = "std.find" }};
        const both = [_]history_zig.Span{.{ .first = 0, .last = 1 }};
        const new = [_]history_zig.Span{.{ .first = 1, .last = 1 }};
        const index_of = [_]history_zig.Span{.{ .first = 0, .last = 1, .since = 1, .class = .deprecated, .replacement = "std.find" }};
        const old = [_]history_zig.Span{.{ .first = 0, .last = 0, .since = 0, .class = .deprecated, .replacement = "std.find" }};
    };
    const table: history_zig.Table = .{ .releases = &.{ "0.1.0", "0.2.0" }, .entries = &.{
        .{ .path = "std.find", .spans = &S.new },
        .{ .path = "std.gone", .spans = &S.both },
        .{ .path = "std.indexOf", .spans = &S.index_of },
        .{ .path = "std.old", .spans = &S.old },
        .{ .path = "std.took", .spans = &S.took },
    } };
    var world = (try World.init(arena_state.allocator(), &index, null)).?;
    if (target) |release| world.judgeAgainst(table, release) else world.past = .{ .found = .{ .table = table, .release = 2 } };
    var buffer: Writer.Allocating = .init(gpa);
    defer buffer.deinit();
    var out: report.Out = .init(&buffer.writer, .text);
    _ = try checkSource(gpa, "a.zig", source, &world, .{}, &out);
    try std.testing.expectEqualStrings(expected, buffer.written());
}

test "--zig: what a release of the history has, read with another std" {
    const source =
        \\const std = @import("std");
        \\fn f() void {
        \\    std.indexOf();
        \\    std.old();
        \\    std.find();
        \\    std.took();
        \\}
        \\
    ;
    // 0.1.0 had indexOf unmarked and old deprecated; find is younger, and
    // is said of as this std has it. took was deprecated in 0.1.0 only.
    try expectJudged(0, source,
        \\a.zig:4:9: deprecated: std.old, use std.find
        \\a.zig:6:9: deprecated: std.took, use std.find
        \\
    );
    try expectJudged(1, source,
        \\a.zig:3:9: deprecated: std.indexOf, use std.find
        \\a.zig:4:9: removed: std.old was removed in 0.2.0 (deprecated since 0.1.0), use std.find
        \\
    );
}

/// `fixSource` over `source`, every allocation from `gpa`, for
/// `checkAllAllocationFailures`: two uses rewritten, then the pass that
/// finds none left.
fn fixAll(gpa: Allocator, source: [:0]const u8) !void {
    var index: Index = .init(gpa, .{ .memory = &.{.{ .path = "std.zig", .text =
        \\/// Deprecated in favor of `find`.
        \\pub const indexOf = find;
        \\pub fn find() void {}
        \\
    }} });
    defer index.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var world = try World.init(arena_state.allocator(), &index, null) orelse return error.TestUnexpectedResult;
    const fixed = try fixSource(gpa, arena_state.allocator(), source, &world, .{});
    if (fixed.rewritten != 2) return error.TestUnexpectedResult;
}

test "fixSource: no allocation that fails leaves memory behind" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, fixAll, .{"const std = @import(\"std\");\nconst a = std.indexOf;\nconst b = std.indexOf;\n"});
}

test "--zig: the overlay is the judged release's, not the std read's" {
    const history_zig = @import("history.zig");
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var index: Index = .init(gpa, .{ .memory = &.{.{ .path = "std.zig", .text =
        \\pub const array_hash_map = struct {
        \\    pub fn Custom() type {
        \\        return struct {
        \\            pub const empty: @This() = .{};
        \\        };
        \\    }
        \\};
        \\
    }} });
    defer index.deinit();
    const source = "const std = @import(\"std\");\nvar m = std.array_hash_map.Custom(){};\n";
    const spans = [_]history_zig.Span{.{ .first = 0, .last = 1 }};
    const table: history_zig.Table = .{ .releases = &.{ "0.11.0", "0.17.1" }, .entries = &.{
        .{ .path = "std.array_hash_map.Custom", .spans = &spans },
    } };
    // The overlay deprecates `T{}` of it in 0.17: so in the std read, a
    // 0.17.1, and not when judged against a 0.11.0.
    for ([_]?u8{ null, 0 }) |target| {
        var world = (try World.init(arena_state.allocator(), &index, null)).?;
        world.zig_version = parseVersion("0.17.1");
        if (target) |release| world.judgeAgainst(table, release);
        var buffer: Writer.Allocating = .init(gpa);
        defer buffer.deinit();
        var out: report.Out = .init(&buffer.writer, .text);
        _ = try checkSource(gpa, "a.zig", source, &world, .{}, &out);
        try std.testing.expectEqualStrings(if (target == null)
            "a.zig:2:9: deprecated: std.array_hash_map.Custom: default initialization is deprecated, use .empty\n"
        else
            "", buffer.written());
    }
}

test "--zig: a path the std read lacks, judged as one that resolves" {
    const history_zig = @import("history.zig");
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    // A std with neither `io` nor `os`; the release judged against has
    // both.
    var index: Index = .init(gpa, .{ .memory = &.{.{ .path = "std.zig", .text = "pub fn find() void {}\n" }} });
    defer index.deinit();
    const S = struct {
        const there = [_]history_zig.Span{.{ .first = 0, .last = 0 }};
        const marked_reader = [_]history_zig.Span{.{ .first = 0, .last = 0, .since = 0, .class = .deprecated, .replacement = "std.Io.Reader" }};
        const marked_os = [_]history_zig.Span{.{ .first = 0, .last = 0, .since = 0, .class = .deprecated, .replacement = "std.posix" }};
    };
    const table: history_zig.Table = .{ .releases = &.{"0.1.0"}, .entries = &.{
        .{ .path = "std.io", .spans = &S.there },
        .{ .path = "std.io.Reader", .spans = &S.marked_reader },
        .{ .path = "std.os", .spans = &S.marked_os },
        .{ .path = "std.os.read", .spans = &S.there },
    } };
    var world = (try World.init(arena_state.allocator(), &index, null)).?;
    world.judgeAgainst(table, 0);
    var buffer: Writer.Allocating = .init(gpa);
    defer buffer.deinit();
    var out: report.Out = .init(&buffer.writer, .text);
    _ = try checkSource(gpa, "a.zig", "const std = @import(\"std\");\nconst R = std.io.Reader;\nconst r = std.os.read;\n", &world, .{}, &out);
    // At the deprecated name, not the first the std read lacks; and the
    // deprecated name above one the release has unmarked.
    try std.testing.expectEqualStrings(
        \\a.zig:2:18: deprecated: std.io.Reader, use std.Io.Reader
        \\a.zig:3:15: deprecated: std.os, use std.posix
        \\
    , buffer.written());
}

test "--zig: default initialization as each release from 0.14 marks it" {
    const history_zig = @import("history.zig");
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var index: Index = .init(gpa, .{ .memory = &.{.{ .path = "std.zig", .text =
        \\pub const hash_map = struct {
        \\    pub fn HashMapUnmanaged() type {
        \\        return struct {
        \\            pub const empty: @This() = .{};
        \\        };
        \\    }
        \\};
        \\
    }} });
    defer index.deinit();
    const source = "const std = @import(\"std\");\nvar m: std.hash_map.HashMapUnmanaged() = .{};\n";
    const spans = [_]history_zig.Span{.{ .first = 0, .last = 3 }};
    const table: history_zig.Table = .{ .releases = &.{ "0.13.0", "0.14.1", "0.15.2", "0.16.0" }, .entries = &.{
        .{ .path = "std.hash_map.HashMapUnmanaged", .spans = &spans },
    } };
    // Read with a 0.17.1, judged against each: 0.13.0 does not mark it.
    for (0..table.releases.len) |release| {
        var world = (try World.init(arena_state.allocator(), &index, null)).?;
        world.zig_version = parseVersion("0.17.1");
        world.judgeAgainst(table, @intCast(release));
        var buffer: Writer.Allocating = .init(gpa);
        defer buffer.deinit();
        var out: report.Out = .init(&buffer.writer, .text);
        _ = try checkSource(gpa, "a.zig", source, &world, .{}, &out);
        try std.testing.expectEqualStrings(if (release == 0)
            ""
        else
            "a.zig:2:42: deprecated: std.hash_map.HashMapUnmanaged: default initialization is deprecated, use .empty\n", buffer.written());
    }
}

test "--zig: the overlay's usage, not where the std read lacks what it says to use" {
    const history_zig = @import("history.zig");
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    // A std from before `.empty`, read to judge against a 0.17.1.
    var index: Index = .init(gpa, .{ .memory = &.{.{ .path = "std.zig", .text =
        \\pub const array_hash_map = struct {
        \\    pub fn Custom() type {
        \\        return struct {};
        \\    }
        \\};
        \\
    }} });
    defer index.deinit();
    const spans = [_]history_zig.Span{.{ .first = 0, .last = 0 }};
    const table: history_zig.Table = .{ .releases = &.{"0.17.1"}, .entries = &.{
        .{ .path = "std.array_hash_map.Custom", .spans = &spans },
    } };
    var world = (try World.init(arena_state.allocator(), &index, null)).?;
    world.judgeAgainst(table, 0);
    var buffer: Writer.Allocating = .init(gpa);
    defer buffer.deinit();
    var out: report.Out = .init(&buffer.writer, .text);
    _ = try checkSource(gpa, "a.zig", "const std = @import(\"std\");\nvar m = std.array_hash_map.Custom(){};\n", &world, .{}, &out);
    try std.testing.expectEqualStrings("", buffer.written());
}

test "a std newer than the history: what its newest had and this std does not went after it" {
    try expectJudged(null,
        \\const std = @import("std");
        \\fn f() void {
        \\    std.gone();
        \\}
        \\
    ,
        \\a.zig:3:9: removed: std.gone was removed after 0.2.0
        \\
    );
}
