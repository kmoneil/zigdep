//! `--diff <ref>`: the lines a change since a commit added or changed, so
//! that a run reports only what is on them.
//!
//! The change is from the commit to the work tree, uncommitted edits
//! included, as `git diff --text <ref>` shows it, so a file git takes for
//! binary is read too, with renames found: a file
//! that moved has only the lines it changed. For `<ref>...` the commit is
//! where HEAD left `<ref>`, as git's three dots mean. A file git does not
//! track, and does not ignore, is new: every line of it is changed. One
//! git ignores has none.
//!
//! An allow comment the change deleted leaves the line it excused as it
//! was, and what is on that line is now reported: so that line is changed
//! too, as is the line under any comment lines that follow it.
//!
//! A file is known by its path from the top of the work tree, which git
//! gives from where zigdep runs, so a path with `..` in it is matched. The
//! git plumbing is gnarl's (github.com/kmoneil/gnarl, src/diff.zig).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const path = std.Io.Dir.path;

const allow = @import("allow.zig");
const Fix = @import("report.zig").Finding.Fix;

/// Lines from 1, `first` through `last`.
pub const Range = struct { first: usize, last: usize };

/// What a change did to one file.
pub const Lines = union(enum) {
    /// The file is new to git: every line of it is changed.
    all,
    some: Some,

    /// The lines a change touched, in a file it did not add whole.
    pub const Some = struct {
        /// The lines added or changed, in order.
        changed: []const Range = &.{},
        /// The line after each place an allow comment was deleted.
        after_allow: []const usize = &.{},
    };
};

/// What changed since a commit, file by file.
pub const Changes = struct {
    /// The top of the work tree, as its real path: for a path given whole.
    top: []const u8,
    /// Where the current directory is under the top, with `/`: empty, or
    /// ending in one.
    prefix: []const u8,
    /// By path from the top, with `/`. A file with no line changed is not
    /// here.
    files: std.StringHashMapUnmanaged(Lines) = .empty,

    /// What changed in the file zigdep names `name`, relative to the
    /// current directory or whole. Null when nothing did.
    pub fn of(changes: *const Changes, arena: Allocator, io: Io, name: []const u8) !?Lines {
        const key = try changes.keyOf(arena, io, name) orelse return null;
        return changes.files.get(key);
    }

    /// `name` as git knows it: from the top, with `/`. Null when it is not
    /// under the top.
    fn keyOf(changes: *const Changes, arena: Allocator, io: Io, name: []const u8) !?[]const u8 {
        if (path.isAbsolute(name)) {
            // A link in a path given whole (/tmp on macOS) is not in the
            // top git gives.
            const real = Io.Dir.cwd().realPathFileAlloc(io, name, arena) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |e| return e,
                else => return null,
            };
            var rest = std.mem.cutPrefix(u8, real, changes.top) orelse return null;
            if (!path.isSep(changes.top[changes.top.len - 1])) {
                if (rest.len == 0 or !path.isSep(rest[0])) return null;
                rest = rest[1..];
            }
            return try slashed(arena, rest);
        }
        const key = try path.resolveAllocPosix(arena, &.{ changes.prefix, try slashed(arena, name) });
        if (std.mem.eql(u8, key, "..") or std.mem.startsWith(u8, key, "../")) return null;
        return key;
    }
};

/// `name` with `/` between its parts, as git writes a path.
fn slashed(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    const out = try arena.dupe(u8, name);
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, out, '\\', '/');
    return out;
}

/// What changed from the commit `ref` to the work tree, in the `.zig` files
/// and in the others of `named`, the files the run checks. Null, having
/// said why on stderr, when git cannot say: there is no git, the current
/// directory is not in a work tree, or `ref` is not a commit.
pub fn since(arena: Allocator, io: Io, ref: []const u8, named: []const []const u8) !?Changes {
    if (!try inWorkTree(arena, io)) return null;
    // The commit's hash from here on: a ref that starts with `-` is not
    // read as an option.
    const hash = try startOf(arena, io, ref) orelse return null;

    const where = try ask(arena, io, "rev-parse", &.{ "git", "rev-parse", "--show-toplevel", "--show-prefix" }) orelse return null;
    var lines = std.mem.splitScalar(u8, where, '\n');
    const top = std.mem.trimEnd(u8, lines.next().?, "\r");
    const prefix = std.mem.trimEnd(u8, lines.next() orelse "", "\r");
    var changes: Changes = .{
        .top = Io.Dir.cwd().realPathFileAlloc(io, top, arena) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => top,
        },
        .prefix = prefix,
    };

    // From the top, so each path is from there, whatever `diff.relative`
    // says, and the files git does not track are those of the whole tree.
    // The options hold the patch to one form whatever git's settings.
    // `--text`: a file git takes for binary, one with a NUL byte or marked
    // `-diff` in .gitattributes, would have no lines, only "Binary files
    // differ", and drop out of the run. So that no other binary is written
    // out whole, only the `.zig` files are asked for, and any other file
    // the run checks.
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        "git",         "-C",                     top,               "-c",              "core.quotePath=false",
        "diff",        "--no-color",             "--no-ext-diff",   "--no-textconv",   "--find-renames",
        "--unified=0", "--inter-hunk-context=0", "--src-prefix=a/", "--dst-prefix=b/", "--submodule=short",
        "--text",      hash,                     "--",              "*.zig",
    });
    for (named) |name| {
        if (std.mem.endsWith(u8, name, ".zig")) continue;
        const key = try changes.keyOf(arena, io, name) orelse continue;
        try argv.append(arena, try arena.print(":(literal){s}", .{key}));
    }
    const patch = try ask(arena, io, "diff", argv.items) orelse return null;
    parsePatch(arena, patch, &changes.files) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.NotAPatch => return fail("--diff", "git diff printed what this zigdep cannot read as a patch"),
    };
    const untracked = try ask(arena, io, "ls-files", &.{ "git", "-C", top, "ls-files", "--others", "--exclude-standard", "-z" }) orelse return null;
    var new = std.mem.splitScalar(u8, untracked, 0);
    while (new.next()) |name| if (name.len > 0) try changes.files.put(arena, name, .all);
    return changes;
}

/// Whether the current directory is in a git work tree. False, having
/// said why, when it is not, or there is no git.
fn inWorkTree(arena: Allocator, io: Io) !bool {
    const inside = try git(arena, io, &.{ "git", "rev-parse", "--is-inside-work-tree" }) orelse {
        _ = fail("--diff", "git is not there to ask what changed");
        return false;
    };
    // In a repository's .git, git says false.
    if (inside.ok and std.mem.eql(u8, std.mem.trimEnd(u8, inside.stdout, "\r\n"), "true")) return true;
    _ = fail("--diff", "the current directory is not in a git work tree");
    return false;
}

/// The hash of the commit the change is from: `ref`'s, or for
/// `origin/main...`, where HEAD left it, as git's three dots are. Null,
/// having said why, when there is none.
fn startOf(arena: Allocator, io: Io, ref: []const u8) !?[]const u8 {
    const from_base = std.mem.endsWith(u8, ref, "...");
    const hash = try commitOf(arena, io, ref, if (from_base) ref[0 .. ref.len - 3] else ref) orelse return null;
    if (!from_base) return hash;
    const base = try git(arena, io, &.{ "git", "merge-base", hash, "HEAD" }) orelse {
        _ = fail("--diff", "git is not there to ask what changed");
        return null;
    };
    if (base.ok) return std.mem.trimEnd(u8, base.stdout, "\r\n");
    std.debug.print("zigdep: --diff {s}: it and HEAD have no commit in common\n", .{ref});
    return null;
}

/// The hash of the commit `name` names, `ref` being what the command
/// line gave. Null, having said so, when git knows no such commit.
fn commitOf(arena: Allocator, io: Io, ref: []const u8, name: []const u8) !?[]const u8 {
    const commit = try git(arena, io, &.{ "git", "rev-parse", "--verify", "--quiet", try arena.print("{s}^{{commit}}", .{name}) }) orelse {
        _ = fail("--diff", "git is not there to ask what changed");
        return null;
    };
    if (commit.ok) return std.mem.trimEnd(u8, commit.stdout, "\r\n");
    std.debug.print("zigdep: --diff {s}: not a commit git knows here\n", .{ref});
    return null;
}

fn fail(what: []const u8, why: []const u8) ?Changes {
    std.debug.print("zigdep: {s}: {s}\n", .{ what, why });
    return null;
}

const Git = struct { ok: bool, stdout: []const u8, stderr: []const u8 };

/// Runs git in the current directory. Null when there is no git to run.
fn git(arena: Allocator, io: Io, argv: []const []const u8) !?Git {
    const r = std.process.run(arena, io, .{ .argv = argv }) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return null,
    };
    const ok = switch (r.term) {
        .exited => |code| code == 0,
        else => false,
    };
    return .{ .ok = ok, .stdout = r.stdout, .stderr = r.stderr };
}

/// What git prints for `argv`. Null, having said what git said, when it
/// fails; `command` names it.
fn ask(arena: Allocator, io: Io, command: []const u8, argv: []const []const u8) !?[]const u8 {
    const r = try git(arena, io, argv) orelse {
        std.debug.print("zigdep: --diff: git is not there to ask what changed\n", .{});
        return null;
    };
    if (r.ok) return r.stdout;
    std.debug.print("zigdep: --diff: git {s}: {s}\n", .{ command, std.mem.trim(u8, r.stderr, " \r\n") });
    return null;
}

/// Reads `git diff --unified=0` into `files`: for each file it shows with
/// a line added or changed, or an allow comment deleted, which lines.
fn parsePatch(arena: Allocator, patch: []const u8, files: *std.StringHashMapUnmanaged(Lines)) (Allocator.Error || error{NotAPatch})!void {
    var lines = std.mem.splitScalar(u8, patch, '\n');
    // The file whose hunks follow: null for one the change removed.
    var file: ?[]const u8 = null;
    var some: Gathered = .{};
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "diff --git ")) {
            try some.keep(arena, files, file);
            file = null;
        } else if (std.mem.cutPrefix(u8, line, "+++ ")) |name| {
            file = try nameOf(arena, name);
        } else if (std.mem.startsWith(u8, line, "@@ ")) {
            try some.hunk(arena, try Hunk.parse(line), &lines);
        }
    }
    try some.keep(arena, files, file);
}

/// One file's lines, as its hunks are read.
const Gathered = struct {
    changed: std.ArrayList(Range) = .empty,
    after_allow: std.ArrayList(usize) = .empty,

    /// Reads the lines of `h`, which `lines` is at, and takes in what it
    /// changed. A hunk is as many lines as its header counts, and the
    /// notes of a missing line break, so a line in it that looks like a
    /// header is only ever its text. A context line, which `--unified=0`
    /// leaves out, is counted on both sides and is not changed.
    fn hunk(g: *Gathered, arena: Allocator, h: Hunk, lines: *std.mem.SplitIterator(u8, .scalar)) (Allocator.Error || error{NotAPatch})!void {
        var read: Reading = .{
            .old_left = h.old_count,
            .new_left = h.new_count,
            // A hunk that adds nothing names the line before where it
            // removed.
            .at = if (h.new_count == 0) h.new_start + 1 else h.new_start,
        };
        while (read.old_left > 0 or read.new_left > 0) {
            try read.line(g, arena, lines.next() orelse return error.NotAPatch);
        }
        if (read.deleted_allow) try g.after_allow.append(arena, read.at);
    }

    /// Takes in line `n` as added, to the range before it if it is the
    /// next.
    fn add(g: *Gathered, arena: Allocator, n: usize) Allocator.Error!void {
        if (g.changed.items.len > 0) {
            const last = &g.changed.items[g.changed.items.len - 1];
            if (last.last + 1 == n) {
                last.last = n;
                return;
            }
        }
        try g.changed.append(arena, .{ .first = n, .last = n });
    }

    /// Puts what was gathered under `file` in `files`, if there is any,
    /// and starts again.
    fn keep(g: *Gathered, arena: Allocator, files: *std.StringHashMapUnmanaged(Lines), file: ?[]const u8) Allocator.Error!void {
        defer g.* = .{};
        const name = file orelse return;
        if (g.changed.items.len == 0 and g.after_allow.items.len == 0) return;
        try files.put(arena, name, .{ .some = .{ .changed = g.changed.items, .after_allow = g.after_allow.items } });
    }
};

/// Where the reading of a hunk is.
const Reading = struct {
    /// How many of its lines on each side are still to come.
    old_left: usize,
    new_left: usize,
    /// The line of the new text the next one is.
    at: usize,
    /// Whether an allow comment was removed since the last line kept.
    deleted_allow: bool = false,

    /// Takes in one line of the hunk, `body`, into `g`.
    fn line(r: *Reading, g: *Gathered, arena: Allocator, body: []const u8) (Allocator.Error || error{NotAPatch})!void {
        // A blank context line may have lost its space.
        switch (if (body.len == 0) ' ' else body[0]) {
            '\\' => {},
            '-' => {
                try r.take(.old);
                if (allow.allows(body[1..])) r.deleted_allow = true;
            },
            '+' => {
                try r.take(.new);
                try g.add(arena, r.at);
                r.at += 1;
            },
            ' ' => {
                try r.take(.both);
                // What a deleted allow comment excused starts after the
                // lines that took its place.
                if (r.deleted_allow) try g.after_allow.append(arena, r.at);
                r.deleted_allow = false;
                r.at += 1;
            },
            else => return error.NotAPatch,
        }
    }

    /// Counts a line on `side`: more than the header said is no patch.
    fn take(r: *Reading, side: enum { old, new, both }) error{NotAPatch}!void {
        if (side != .new) r.old_left = std.math.sub(usize, r.old_left, 1) catch return error.NotAPatch;
        if (side != .old) r.new_left = std.math.sub(usize, r.new_left, 1) catch return error.NotAPatch;
    }
};

/// A hunk's header, `@@ -a,b +c,d @@`: a count left out is one.
const Hunk = struct {
    old_count: usize,
    new_start: usize,
    new_count: usize,

    fn parse(line: []const u8) error{NotAPatch}!Hunk {
        var words = std.mem.tokenizeScalar(u8, line["@@ ".len..], ' ');
        const old = startCount(std.mem.cutPrefix(u8, words.next() orelse "", "-") orelse return error.NotAPatch) orelse return error.NotAPatch;
        const new = startCount(std.mem.cutPrefix(u8, words.next() orelse "", "+") orelse return error.NotAPatch) orelse return error.NotAPatch;
        return .{ .old_count = old[1], .new_start = new[0], .new_count = new[1] };
    }
};

/// `start,count`, or `start` for a count of one.
fn startCount(text: []const u8) ?[2]usize {
    var parts = std.mem.splitScalar(u8, text, ',');
    const start = std.fmt.parseInt(usize, parts.next().?, 10) catch return null;
    const count = if (parts.next()) |n| std.fmt.parseInt(usize, n, 10) catch return null else 1;
    if (parts.next() != null) return null;
    return .{ start, count };
}

/// The path a `+++ ` line names, from the top: null for `/dev/null`, a
/// file the change removed.
fn nameOf(arena: Allocator, name: []const u8) (Allocator.Error || error{NotAPatch})!?[]const u8 {
    // A name with a space has a tab after it; one with a tab is quoted.
    const whole = if (std.mem.startsWith(u8, name, "\"")) try unquote(arena, name) orelse return error.NotAPatch else std.mem.trimEnd(u8, name, "\t");
    if (std.mem.eql(u8, whole, "/dev/null")) return null;
    return std.mem.cutPrefix(u8, whole, "b/") orelse return error.NotAPatch;
}

/// A name git wrote in quotes, with C's escapes, as it is. Null when it
/// is not one.
fn unquote(arena: Allocator, quoted: []const u8) Allocator.Error!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i < quoted.len) : (i += 1) {
        const c = quoted[i];
        if (c == '"') return out.items;
        if (c != '\\') {
            try out.append(arena, c);
            continue;
        }
        i += 1;
        if (i == quoted.len) return null;
        if (escaped(quoted[i])) |byte| {
            try out.append(arena, byte);
            continue;
        }
        // Three octal digits, a byte.
        if (i + 3 > quoted.len) return null;
        try out.append(arena, std.fmt.parseInt(u8, quoted[i..][0..3], 8) catch return null);
        i += 2;
    }
    return null;
}

/// The byte C's one-letter escape `\c` stands for. Null for another.
fn escaped(c: u8) ?u8 {
    return switch (c) {
        'a' => 0x07,
        'b' => 0x08,
        't' => '\t',
        'n' => '\n',
        'v' => 0x0b,
        'f' => 0x0c,
        'r' => '\r',
        '"', '\\' => c,
        else => null,
    };
}

/// Bytes `start` up to `end` of a file's text.
pub const Span = struct { start: usize, end: usize };

/// The bytes of `source` on the lines `some` says the change touched,
/// each line with its line break. Allocated with `arena`.
pub fn spans(arena: Allocator, source: []const u8, some: Lines.Some) Allocator.Error![]const Span {
    var starts: std.ArrayList(usize) = .empty;
    var at: usize = 0;
    while (at < source.len) {
        try starts.append(arena, at);
        at = if (std.mem.findScalarPos(u8, source, at, '\n')) |nl| nl + 1 else source.len;
    }
    const lines: Numbered = .{ .source = source, .starts = starts.items };
    var out: std.ArrayList(Span) = .empty;
    for (some.changed) |range| {
        // Past the end when the file changed after git read it.
        if (range.first == 0 or range.first > lines.count()) continue;
        try out.append(arena, .{ .start = lines.start(range.first), .end = lines.end(@min(range.last, lines.count())) });
    }
    for (some.after_allow) |first| {
        // What a deleted allow comment excused: the line under the comment
        // lines left after it.
        var n = first;
        while (n <= lines.count() and isComment(source[lines.start(n)..lines.end(n)])) n += 1;
        if (n >= 1 and n <= lines.count()) try out.append(arena, .{ .start = lines.start(n), .end = lines.end(n) });
    }
    return out.items;
}

/// A file's lines, from 1.
const Numbered = struct {
    source: []const u8,
    starts: []const usize,

    fn count(l: Numbered) usize {
        return l.starts.len;
    }

    fn start(l: Numbered, n: usize) usize {
        return l.starts[n - 1];
    }

    /// Just past line `n`'s line break.
    fn end(l: Numbered, n: usize) usize {
        return if (n < l.starts.len) l.starts[n] else l.source.len;
    }
};

/// Whether `line` is a `//` comment and nothing else.
fn isComment(line: []const u8) bool {
    return std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), "//");
}

/// Whether the line of `source` that byte `offset` is on has a byte in
/// one of `changed`.
pub fn touches(changed: []const Span, source: []const u8, offset: usize) bool {
    const start = if (std.mem.findScalarLast(u8, source[0..offset], '\n')) |nl| nl + 1 else 0;
    const end = if (std.mem.findScalarPos(u8, source, offset, '\n')) |nl| nl + 1 else source.len;
    for (changed) |span| {
        if (span.start < end and span.end > start) return true;
    }
    return false;
}

/// Where `changed` is in the text `fixes` make of the text it is in. A
/// span is moved by what is rewritten before it, and one a rewrite
/// crosses takes in all it was rewritten to. `fixes` are as `fix.chosen`
/// gives them: in order, none inside another. Allocated with `arena`.
pub fn mapSpans(arena: Allocator, changed: []const Span, fixes: []const Fix) Allocator.Error![]const Span {
    const out = try arena.alloc(Span, changed.len);
    for (changed, out) |span, *moved| moved.* = .{ .start = mapped(fixes, span.start, .start), .end = mapped(fixes, span.end, .end) };
    return out;
}

/// Where byte `at` is after `fixes`: inside one, its new text's start or
/// end, as `at` starts or ends a span.
fn mapped(fixes: []const Fix, at: usize, side: enum { start, end }) usize {
    // What the fixes before `at` added, less what they took out.
    var grown: usize = 0;
    var shrunk: usize = 0;
    for (fixes) |fix| {
        if (fix.start >= at) break;
        if (fix.end > at) {
            const new_start = fix.start + grown - shrunk;
            return if (side == .start) new_start else new_start + fix.text.len;
        }
        grown += fix.text.len;
        shrunk += fix.end - fix.start;
    }
    return at + grown - shrunk;
}

/// `parsePatch` over `patch`, every allocation from `gpa`, for
/// `checkAllAllocationFailures`.
fn readPatch(gpa: Allocator, patch: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var files: std.StringHashMapUnmanaged(Lines) = .empty;
    try parsePatch(arena_state.allocator(), patch, &files);
    if (files.count() != 2) return error.TestUnexpectedResult;
}

test "parsePatch: no allocation that fails leaves memory behind" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, readPatch, .{
        \\diff --git a/a.zig b/a.zig
        \\--- a/a.zig
        \\+++ b/a.zig
        \\@@ -3 +3 @@
        \\-    // zigdep: allow deprecated kept for 0.16
        \\+    x();
        \\@@ -10,0 +11,2 @@
        \\+one
        \\+two
        \\diff --git a/b c.zig b/b c.zig
        \\--- a/b c.zig
        \\+++ b/b c.zig
        \\@@ -1 +1 @@
        \\-a
        \\+b
        \\
    });
}

test "parsePatch: the lines each file added or changed, and what a deleted allow comment excused" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var files: std.StringHashMapUnmanaged(Lines) = .empty;
    try parsePatch(arena,
        \\diff --git a/src/a.zig b/src/a.zig
        \\index 1111111..2222222 100644
        \\--- a/src/a.zig
        \\+++ b/src/a.zig
        \\@@ -3 +3 @@ fn f() void {
        \\-    old();
        \\+    new();
        \\@@ -10,0 +11,2 @@
        \\+++ looks like a header, and is a line added
        \\+diff --git so does this
        \\@@ -20,2 +22,0 @@
        \\-    gone();
        \\-    gone();
        \\diff --git a/gone.zig b/gone.zig
        \\deleted file mode 100644
        \\--- a/gone.zig
        \\+++ /dev/null
        \\@@ -1 +0,0 @@
        \\-const a = 1;
        \\diff --git a/new.zig b/new.zig
        \\new file mode 100644
        \\--- /dev/null
        \\+++ b/new.zig
        \\@@ -0,0 +1,3 @@
        \\+a
        \\+b
        \\+c
        \\\ No newline at end of file
        \\diff --git a/old.zig b/moved.zig
        \\similarity index 100%
        \\rename from old.zig
        \\rename to moved.zig
        \\diff --git a/allow.zig b/allow.zig
        \\--- a/allow.zig
        \\+++ b/allow.zig
        \\@@ -4 +3,0 @@
        \\-    // zigdep: allow deprecated kept for 0.16
        \\@@ -9 +9 @@
        \\-// zigdep: allow deprecated old words
        \\\ No newline at end of file
        \\+// new words
        \\\ No newline at end of file
        \\diff --git a/sp ace.zig b/sp ace.zig
        \\
    ++ "--- a/sp ace.zig\t\n+++ b/sp ace.zig\t\n" ++
        \\@@ -1 +1 @@
        \\-a
        \\+b
        \\diff --git "a/t\tab\303\251.zig" "b/t\tab\303\251.zig"
        \\--- "a/t\tab\303\251.zig"
        \\+++ "b/t\tab\303\251.zig"
        \\@@ -2 +2 @@
        \\-a
        \\+b
        \\diff --git a/mode.zig b/mode.zig
        \\old mode 100644
        \\new mode 100755
        \\diff --git a/context.zig b/context.zig
        \\--- a/context.zig
        \\+++ b/context.zig
        \\@@ -2,6 +2,7 @@
        \\-old
        \\+new
        \\ same
        \\
        \\+added
        \\ same
        \\-// zigdep: allow deprecated why
        \\+// other words
        \\ kept
        \\
    , &files);
    // Were git to print context lines, as `diff.interHunkContext` would
    // have it: they are not changed, and a blank one may have no space.
    const context = files.get("context.zig").?.some;
    try std.testing.expectEqualSlices(Range, &.{ .{ .first = 2, .last = 2 }, .{ .first = 5, .last = 5 }, .{ .first = 7, .last = 7 } }, context.changed);
    try std.testing.expectEqualSlices(usize, &.{8}, context.after_allow);

    const a = files.get("src/a.zig").?.some;
    try std.testing.expectEqualSlices(Range, &.{ .{ .first = 3, .last = 3 }, .{ .first = 11, .last = 12 } }, a.changed);
    try std.testing.expectEqual(0, a.after_allow.len);
    try std.testing.expectEqualSlices(Range, &.{.{ .first = 1, .last = 3 }}, files.get("new.zig").?.some.changed);
    // Its comment deleted after line 3, and changed on line 9: what was
    // under each is changed.
    const allowed = files.get("allow.zig").?.some;
    try std.testing.expectEqualSlices(Range, &.{.{ .first = 9, .last = 9 }}, allowed.changed);
    try std.testing.expectEqualSlices(usize, &.{ 4, 10 }, allowed.after_allow);
    try std.testing.expectEqualSlices(Range, &.{.{ .first = 1, .last = 1 }}, files.get("sp ace.zig").?.some.changed);
    try std.testing.expectEqualSlices(Range, &.{.{ .first = 2, .last = 2 }}, files.get("t\tab\xc3\xa9.zig").?.some.changed);
    // Removed, moved as it was, its mode alone changed: no line.
    try std.testing.expectEqual(6, files.count());
    try std.testing.expect(files.get("moved.zig") == null);
    try std.testing.expect(files.get("mode.zig") == null);
    try std.testing.expect(files.get("gone.zig") == null);

    var cut: std.StringHashMapUnmanaged(Lines) = .empty;
    try std.testing.expectError(error.NotAPatch, parsePatch(arena, "+++ b/a.zig\n@@ -1,2 +1,2 @@\n-a\n", &cut));
    try std.testing.expectError(error.NotAPatch, parsePatch(arena, "+++ b/a.zig\n@@ -x +1 @@\n", &cut));
}

test "unquote: C's escapes, and what is not a quoted name" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("b/a\"b\\c\nd\xc3\xa9", (try unquote(arena, "\"b/a\\\"b\\\\c\\nd\\303\\251\"")).?);
    try std.testing.expectEqualStrings("b/x", (try unquote(arena, "\"b/x\"\t")).?);
    try std.testing.expectEqual(null, try unquote(arena, "\"b/open"));
    try std.testing.expectEqual(null, try unquote(arena, "\"b/\\q\""));
    try std.testing.expectEqual(null, try unquote(arena, "\"b/\\30\""));
}

test "spans: a line's bytes with its line break, and the line under what a deleted allow comment left" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "one\ntwo\n  // reason, run on\nfour\nfive";
    const got = try spans(arena, source, .{
        .changed = &.{ .{ .first = 1, .last = 2 }, .{ .first = 5, .last = 9 }, .{ .first = 7, .last = 7 } },
        .after_allow = &.{ 3, 6 },
    });
    try std.testing.expectEqualSlices(Span, &.{
        .{ .start = 0, .end = 8 },
        // The last line has no line break, and git's lines past the end
        // are not there.
        .{ .start = 33, .end = 37 },
        // Past the comment line.
        .{ .start = 28, .end = 33 },
    }, got);

    try std.testing.expect(touches(got, source, 5));
    try std.testing.expect(!touches(got, source, 10));
    try std.testing.expect(touches(got, source, 30));
    try std.testing.expect(touches(got, source, 36));
    try std.testing.expectEqual(0, (try spans(arena, "", .{ .changed = &.{.{ .first = 1, .last = 1 }} })).len);
}

test "mapSpans: moved by what is rewritten before, and taking in a rewrite that crosses" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A chain over three lines made one, and `y` renamed.
    const source = "x\nconst j = std\n    .fs\n    .path.join;\ny\n";
    const chain = std.mem.find(u8, source, "\n    .fs").?;
    const y = std.mem.find(u8, source, "\ny").? + 1;
    const fixes = [_]Fix{
        .{ .start = chain, .end = chain + "\n    .fs\n    .path".len, .text = ".Io.Dir.path" },
        .{ .start = y, .end = y + 1, .text = "yy" },
    };
    const new, _ = try @import("fix.zig").apply(arena, source, &fixes);
    try std.testing.expectEqualStrings("x\nconst j = std.Io.Dir.path.join;\nyy\n", new);
    // Lines 1, 3, 4 and 5: before both; inside the chain; crossing its
    // end; the line renamed.
    const lines = [_]Range{ .{ .first = 1, .last = 1 }, .{ .first = 3, .last = 3 }, .{ .first = 4, .last = 4 }, .{ .first = 5, .last = 5 } };
    const got = try mapSpans(arena, try spans(arena, source, .{ .changed = &lines }), &fixes);
    const expected = [_][]const u8{ "x\n", ".Io.Dir.path", ".Io.Dir.path.join;\n", "yy\n" };
    for (expected, got) |text, span| try std.testing.expectEqualStrings(text, new[span.start..span.end]);
    // So line 2 of what it became is changed, and line 1 is not.
    try std.testing.expect(touches(got[1..2], new, std.mem.find(u8, new, "const").?));
    try std.testing.expect(!touches(got[1..], new, 0));
}

test "keyOf: a path from the current directory, as git names it from the top" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    const at_top: Changes = .{ .top = "/r", .prefix = "" };
    try std.testing.expectEqualStrings("src/a.zig", (try at_top.keyOf(arena, io, "src/a.zig")).?);
    try std.testing.expectEqual(null, try at_top.keyOf(arena, io, "../a.zig"));
    const below: Changes = .{ .top = "/r", .prefix = "sub/dir/" };
    try std.testing.expectEqualStrings("sub/dir/a.zig", (try below.keyOf(arena, io, "a.zig")).?);
    try std.testing.expectEqualStrings("sub/x/a.zig", (try below.keyOf(arena, io, "../x/a.zig")).?);
    try std.testing.expectEqual(null, try below.keyOf(arena, io, "../../../a.zig"));
}
