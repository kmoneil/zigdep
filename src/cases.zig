//! The case corpus under `test/cases/`, in the form of the Zig compiler's
//! own `test/cases/`. A case ends with what zigdep must report, in order:
//!
//!     // error
//!     //
//!     // :14:12: error: deprecated: std.mem.indexOf, use std.mem.find
//!
//! or with `// compile`, for code it must report nothing in.
//!
//! The compiler is asked about every case, and what it must say depends on
//! the directory the case is in:
//!
//! - `deprecated/`: the case compiles. A deprecated name still works; when
//!   a later Zig removes it the case stops compiling here, which is the
//!   signal to move it to `removed/`.
//! - `fix/`: pairs for `--fix`, `x.zig` and the `x.fixed.zig` it becomes.
//!   Both compile, and each ends with what is reported in it.
//! - `removed/`: the case does not compile, and the compiler has an error
//!   on each line a `removed` finding is expected on. That is what shows
//!   the name is gone, and not misspelled in the case. Under
//!   `removed/syntax/`, syntax that is gone: a case that does not parse,
//!   whose parse error has a hint saying what it was.
//!
//! A case is compiled under `test/case_root.zig`, which refers to each of
//! its pub declarations, so every function at a case's top level has to be
//! pub: the compiler says nothing of code it never analyses.
//!
//! Run by `zig build test`, which supplies the compiler's path and runs
//! from the repository root.

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const test_options = @import("test_options");
const check = @import("check.zig");
const Index = @import("index.zig").Index;
const report = @import("report.zig");
const slash = @import("slash.zig");
const World = @import("world.zig").World;
const zig_env = @import("zig_env.zig");

const cases_dir = "test/cases";
const root_path = "test/case_root.zig";

/// What the compiler must make of a case, by the directory it is in.
const Kind = enum {
    deprecated,
    removed,
    /// Pairs for `--fix`: `x.zig`, and `x.fixed.zig` that it becomes. Both
    /// compile.
    fix,

    fn of(path: []const u8) ?Kind {
        const end = std.mem.findScalar(u8, path, '/') orelse return null;
        return std.meta.stringToEnum(Kind, path[0..end]);
    }
};

test "every case under test/cases" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var dir = try Io.Dir.cwd().openDir(io, cases_dir, .{ .iterate = true });
    defer dir.close(io);
    var paths: std.ArrayList([]const u8) = .empty;
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        try paths.append(arena, try slash.dupe(arena, entry.path));
    }
    std.mem.sort([]const u8, paths.items, {}, lessThan);
    try std.testing.expect(paths.items.len > 0);

    // The std of the Zig that compiles the cases.
    const found = try zig_env.find(std.testing.allocator, arena, io, .{ .zig_exe = test_options.zig_exe });
    var std_dir = try Io.Dir.cwd().openDir(io, found.std_dir, .{});
    defer std_dir.close(io);
    var index: Index = .init(std.testing.allocator, .{ .dir = .{ .io = io, .dir = std_dir } });
    defer index.deinit();
    var world = (try World.init(arena, &index, .{ .gpa = std.testing.allocator, .io = io, .zig_exe = test_options.zig_exe })).?;

    var failed: usize = 0;
    const compiles = try arena.alloc(Compile, paths.items.len);
    for (paths.items, compiles) |path, *compile| {
        const source = try dir.readFileAllocOptions(io, path, arena, .limited(1 << 20), .of(u8), 0);
        compile.* = .{ .path = try slash.join(arena, &.{ cases_dir, path }) };
        const expected = try reportsAsExpected(arena, path, source, &world) orelse {
            failed += 1;
            continue;
        };
        compile.judged = .{ .kind = Kind.of(path).?, .expected = expected };
    }

    // All at once: the test runner's Io caps it at the CPU count.
    var group: Io.Group = .init;
    for (compiles) |*compile| group.async(io, Compile.run, .{ compile, io });
    try group.await(io);
    // Every one's, whichever returns first.
    defer for (compiles) |compile| if (compile.stderr) |stderr| std.testing.allocator.free(stderr);
    for (compiles) |compile| {
        if (compile.failure) |err| return err;
        const judged = compile.judged orelse continue;
        const problem = try compilerDisagrees(arena, judged.kind, judged.expected, compile.path, compile.compiled, compile.stderr orelse "") orelse continue;
        std.debug.print("{s}: {s}\n", .{ compile.path, problem });
        failed += 1;
    }
    if (failed > 0) {
        std.debug.print("{d} check(s) failed over {d} cases\n", .{ failed, paths.items.len });
        return error.TestUnexpectedResult;
    }
}

/// Checks the case at `path` against what zigdep reports for it, and
/// prints why when they differ. Returns what the case expects, or null if
/// the check failed.
fn reportsAsExpected(arena: Allocator, path: []const u8, source: [:0]const u8, world: *World) !?[]const u8 {
    if (Kind.of(path) == null) {
        std.debug.print("{s}: a case is in deprecated/, fix/ or removed/, which says what the compiler must make of it\n", .{path});
        return null;
    }
    const expected = expectations(arena, source) catch {
        std.debug.print("{s}: no `// error` or `// compile` line at the end\n", .{path});
        return null;
    };
    var tree = try Ast.parse(arena, source, .{});
    if (try unanalysed(arena, &tree)) |name| {
        std.debug.print("{s}: the function `{s}` is not pub, so the compiler never analyses it and cannot say whether it compiles\n", .{ path, name });
        return null;
    }
    var out: Io.Writer.Allocating = .init(arena);
    if (tree.errors.len > 0) {
        // An empty path gives the case form, `:line:col: error: ...`.
        for (tree.errors) |parse_error| {
            const syntax = @import("language.zig").syntaxAt(&tree, parse_error);
            try report.writeParseError(&out.writer, "", tree, parse_error, if (syntax) |gone| gone.hint() else null);
        }
    } else for (try check.findings(arena, &tree, world)) |finding| {
        const loc = report.location(source, finding.offset);
        try out.writer.print(":{d}:{d}: error: {t}: {s}\n", .{ loc.line + 1, loc.column + 1, finding.kind, finding.message });
    }
    if (std.mem.eql(u8, expected, out.written())) return expected;
    // `-Dupdate`: only a case whose findings moved or changed their words,
    // not one that gained or lost them all.
    if (test_options.update and expected.len > 0 and out.written().len > 0) {
        const full_path = try slash.join(arena, &.{ cases_dir, path });
        try Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = full_path, .data = try rewriteCase(arena, source, out.written()) });
        std.debug.print("{s}: -Dupdate rewrote the expected findings to:\n{s}\n", .{ full_path, out.written() });
        return out.written();
    }
    std.debug.print("{s}: expected\n{s}found\n{s}\n", .{ path, expected, out.written() });
    return null;
}

/// A case without what it expects: up to its last `// error` or
/// `// compile` line.
fn bodyOf(source: []const u8) []const u8 {
    var end = source.len;
    var start: usize = 0;
    while (start < source.len) {
        const line_end = std.mem.findScalarPos(u8, source, start, '\n') orelse source.len;
        const line = std.mem.trimEnd(u8, source[start..line_end], "\r");
        if (std.mem.eql(u8, line, "// error") or std.mem.eql(u8, line, "// compile")) end = start;
        start = line_end + 1;
    }
    return source[0..end];
}

test "every case under test/cases/fix becomes its .fixed twin, which --fix then leaves alone" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const found = try zig_env.find(gpa, arena, io, .{ .zig_exe = test_options.zig_exe });
    var std_dir = try Io.Dir.cwd().openDir(io, found.std_dir, .{});
    defer std_dir.close(io);
    var index: Index = .init(gpa, .{ .dir = .{ .io = io, .dir = std_dir } });
    defer index.deinit();
    var world = (try World.init(arena, &index, .{ .gpa = gpa, .io = io, .zig_exe = test_options.zig_exe })).?;

    var dir = try Io.Dir.cwd().openDir(io, cases_dir ++ "/fix", .{ .iterate = true });
    defer dir.close(io);
    var pairs: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".zig") or std.mem.endsWith(u8, entry.name, ".fixed.zig")) continue;
        pairs += 1;
        const before = try dir.readFileAllocOptions(io, entry.name, arena, .limited(1 << 20), .of(u8), 0);
        const twin = try arena.print("{s}.fixed.zig", .{entry.name[0 .. entry.name.len - ".zig".len]});
        const after = dir.readFileAllocOptions(io, twin, arena, .limited(1 << 20), .of(u8), 0) catch |err| {
            std.debug.print("{s}/fix/{s}: {t}: every fix case has a twin that it becomes\n", .{ cases_dir, twin, err });
            return err;
        };
        const fixed = try check.fixSource(gpa, arena, before, &world, .{});
        try std.testing.expectEqualStrings(bodyOf(after), bodyOf(fixed.source orelse before));
        // Nothing more to rewrite in what it became.
        try std.testing.expectEqual(null, (try check.fixSource(gpa, arena, after, &world, .{})).source);
    }
    try std.testing.expect(pairs > 0);
}

test "bodyOf: a case up to what it expects" {
    try std.testing.expectEqualStrings("fn f() void {}\n\n", bodyOf("fn f() void {}\n\n// error\n//\n// :1:1: error: deprecated: x\n"));
    try std.testing.expectEqualStrings("// error is no line of its own here\n", bodyOf("// error is no line of its own here\n// compile\n"));
    try std.testing.expectEqualStrings("fn f() void {}\n", bodyOf("fn f() void {}\n"));
}

/// The name of the first function at the top of `tree` that
/// `test/case_root.zig` does not reach: one that is not pub. A `const`
/// that is not pub is analysed when a function uses it.
fn unanalysed(arena: Allocator, tree: *const Ast) Allocator.Error!?[]const u8 {
    for (tree.rootDecls()) |node| {
        var buffer: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, node) orelse continue;
        if (proto.visib_token != null or proto.extern_export_inline_token != null) continue;
        return try arena.dupe(u8, tree.tokenSlice(proto.name_token orelse continue));
    }
    return null;
}

/// Why what the compiler made of a case is not what its kind asks, or
/// null when it is. `expected` is the case's report lines, `stderr` what
/// the compiler printed, and `path` the case as the compiler was given it,
/// with `/`.
fn compilerDisagrees(arena: Allocator, kind: Kind, expected: []const u8, path: []const u8, compiled: bool, stderr: []const u8) Allocator.Error!?[]const u8 {
    switch (kind) {
        .deprecated, .fix => {
            if (compiled) return null;
            return try arena.print("the Zig compiler rejects it. A deprecated name still compiles: if this Zig removed the name, the case belongs in removed/.\n{s}", .{stderr});
        },
        .removed => {
            if (compiled) return "the Zig compiler accepts it, so nothing it uses is gone: it is no removed/ case";
            // On Windows the compiler writes the path with `\`.
            const said = try slash.dupe(arena, stderr);
            var lines = std.mem.splitScalar(u8, expected, '\n');
            var any = false;
            while (lines.next()) |line| {
                if (std.mem.find(u8, line, ": error: removed: ") == null) continue;
                any = true;
                // `:14:12: error: ...`: the compiler's error for it starts `path:14:`.
                const line_end = std.mem.findScalarPos(u8, line, 1, ':').?;
                const at = try arena.print("{s}{s}:", .{ path, line[0..line_end] });
                if (std.mem.find(u8, said, at) != null) continue;
                return try arena.print("the Zig compiler has no error on line {s}, where a removed name is expected: it says\n{s}", .{ line[1..line_end], stderr });
            }
            // Syntax that is gone does not parse, and its hint says what it
            // was: that is what is gone.
            if (!any and std.mem.find(u8, expected, "\n    hint: ") == null) return "it expects no `removed` finding, so nothing says which name is gone";
            return null;
        },
    }
}

/// `source`, a case that ends with `// error` and its findings, ending with
/// `found`'s instead, one `// ` line each.
fn rewriteCase(arena: Allocator, source: []const u8, found: []const u8) Allocator.Error![]const u8 {
    var header: usize = 0;
    var start: usize = 0;
    while (start < source.len) {
        const end = std.mem.findScalarPos(u8, source, start, '\n') orelse source.len;
        if (std.mem.eql(u8, std.mem.trimEnd(u8, source[start..end], "\r"), "// error")) header = start;
        start = end + 1;
    }
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, source[0..header]);
    try out.appendSlice(arena, "// error\n//\n");
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, found, "\n"), '\n');
    while (lines.next()) |line| try out.print(arena, "// {s}\n", .{line});
    return out.items;
}

/// The expected report lines, `// ` removed, one per line: everything
/// after the last `// error` line that starts `// :`, and a parse error's
/// `//     hint: ` line. Nothing for `// compile`.
fn expectations(arena: Allocator, source: []const u8) error{ OutOfMemory, NoHeader }![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |line| try lines.append(arena, std.mem.trimEnd(u8, line, "\r"));

    var i = lines.items.len;
    while (i > 0) {
        i -= 1;
        const line = lines.items[i];
        if (std.mem.eql(u8, line, "// compile")) return "";
        if (!std.mem.eql(u8, line, "// error")) continue;
        var expected: std.ArrayList(u8) = .empty;
        for (lines.items[i + 1 ..]) |after| {
            const body = std.mem.cutPrefix(u8, after, "// ") orelse continue;
            // A parse error's hint, about syntax that is gone, is its next line.
            if (!std.mem.startsWith(u8, body, ":") and !std.mem.startsWith(u8, body, "    hint: ")) continue;
            try expected.appendSlice(arena, body);
            try expected.append(arena, '\n');
        }
        return expected.items;
    }
    return error.NoHeader;
}

/// One run of the compiler over one case. Run on a thread of its own, so
/// it allocates with std.testing.allocator, which may be shared between
/// threads, rather than the test's arena.
const Compile = struct {
    path: []const u8,
    /// Set when the case passed its own check: what to hold the compiler's
    /// answer to.
    judged: ?struct { kind: Kind, expected: []const u8 } = null,
    compiled: bool = false,
    /// What the compiler printed when it rejected the case.
    stderr: ?[]u8 = null,
    /// Why the compiler could not be run, or null.
    failure: ?std.process.RunError = null,

    fn run(compile: *Compile, io: Io) void {
        if (compile.judged == null) return;
        const gpa = std.testing.allocator;
        const case_module = gpa.print("-Mcase={s}", .{compile.path}) catch |err| {
            compile.failure = err;
            return;
        };
        defer gpa.free(case_module);
        const result = std.process.run(gpa, io, .{
            .argv = &.{ test_options.zig_exe, "build-obj", "-fno-emit-bin", "--dep", "case", "-Mroot=" ++ root_path, case_module },
        }) catch |err| {
            compile.failure = err;
            return;
        };
        gpa.free(result.stdout);
        compile.compiled = result.term.success();
        if (compile.compiled) gpa.free(result.stderr) else compile.stderr = result.stderr;
    }
};

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

test "rewriteCase: the findings after the last `// error`, replaced" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const rewritten = try rewriteCase(arena_state.allocator(),
        \\fn f() void {}
        \\
        \\// error
        \\//
        \\// :1:1: error: deprecated: old
        \\
    , ":1:4: error: deprecated: new\n:2:1: error: removed: also\n");
    try std.testing.expectEqualStrings(
        \\fn f() void {}
        \\
        \\// error
        \\//
        \\// :1:4: error: deprecated: new
        \\// :2:1: error: removed: also
        \\
    , rewritten);
}

test "expectations: error lines after the header, metadata and blank lines skipped" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const got = try expectations(arena_state.allocator(),
        \\fn f() void {}
        \\
        \\// error
        \\// backend=selfhosted
        \\//
        \\// :1:4: error: deprecated: one
        \\// :2:1: error: removed: two
        \\
    );
    try std.testing.expectEqualStrings(":1:4: error: deprecated: one\n:2:1: error: removed: two\n", got);
}

test "expectations: compile expects nothing, and a missing header is an error" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings("", try expectations(arena_state.allocator(), "fn f() void {}\n\n// compile\n"));
    try std.testing.expectError(error.NoHeader, expectations(arena_state.allocator(), "fn f() void {}\n"));
}

test "Kind.of: the directory a case is in" {
    try std.testing.expectEqual(.deprecated, Kind.of("deprecated/alias.zig"));
    try std.testing.expectEqual(.removed, Kind.of("removed/std/io.zig"));
    try std.testing.expectEqual(null, Kind.of("other/a.zig"));
    try std.testing.expectEqual(null, Kind.of("a.zig"));
}

test "unanalysed: a declaration that is not pub is one the compiler never sees" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { source: [:0]const u8, name: ?[]const u8 }{
        .{ .source = "const std = @import(\"std\");\npub fn f() void {}\npub const x = 1;\nexport fn g() void {}\n", .name = null },
        .{ .source = "const std = @import(\"std\");\nfn hidden() void {}\n", .name = "hidden" },
        .{ .source = "pub fn f() void {}\nconst limit = 3;\nconst mem = std.mem;\n", .name = null },
    };
    for (cases) |case| {
        var tree = try Ast.parse(gpa, case.source, .{});
        defer tree.deinit(gpa);
        const got = try unanalysed(arena, &tree);
        if (case.name) |name| try std.testing.expectEqualStrings(name, got.?) else try std.testing.expectEqual(null, got);
    }
}

test "compilerDisagrees: a deprecated case compiles, a removed one fails where it says" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = "test/cases/removed/io.zig";
    const gone = ":6:13: error: removed: std.io was removed\n";
    const stderr = "test/cases/removed/io.zig:6:13: error: root source file struct 'std' has no member named 'io'\n";

    // deprecated/: compiles, whatever it expects.
    try std.testing.expectEqual(null, try compilerDisagrees(arena, .deprecated, "", path, true, ""));
    try std.testing.expectEqual(null, try compilerDisagrees(arena, .deprecated, ":2:19: error: deprecated: x\n", path, true, ""));
    const rejected = (try compilerDisagrees(arena, .deprecated, "", path, false, stderr)).?;
    try std.testing.expect(std.mem.startsWith(u8, rejected, "the Zig compiler rejects it."));
    try std.testing.expect(std.mem.endsWith(u8, rejected, stderr));

    // removed/: fails, with an error on each line a removed name is on.
    try std.testing.expectEqual(null, try compilerDisagrees(arena, .removed, gone, path, false, stderr));
    try std.testing.expectEqual(null, try compilerDisagrees(arena, .removed, ":2:19: error: deprecated: x\n" ++ gone, path, false, stderr));
    try std.testing.expectEqualStrings(
        "the Zig compiler accepts it, so nothing it uses is gone: it is no removed/ case",
        (try compilerDisagrees(arena, .removed, gone, path, true, "")).?,
    );
    // The error is on another line: the name in the case is not the one that is gone.
    const elsewhere = (try compilerDisagrees(arena, .removed, ":9:13: error: removed: std.io was removed\n", path, false, stderr)).?;
    try std.testing.expect(std.mem.startsWith(u8, elsewhere, "the Zig compiler has no error on line 9, where a removed name is expected"));
    // Line 6 is not line 60.
    try std.testing.expect(try compilerDisagrees(arena, .removed, ":60:13: error: removed: x\n", path, false, stderr) != null);
    try std.testing.expectEqualStrings(
        "it expects no `removed` finding, so nothing says which name is gone",
        (try compilerDisagrees(arena, .removed, ":2:19: error: deprecated: x\n", path, false, stderr)).?,
    );
}
