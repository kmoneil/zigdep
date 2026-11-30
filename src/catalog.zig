//! The catalog: every declaration the index reaches from its roots, by the
//! path a user writes for it, and for each one std marks, what the marker
//! says and what replaces it.
//!
//! A container's path is the shortest one of pub names that leads to it,
//! and one through no deprecated name where there is one: `fs/path.zig` is
//! `std.Io.Dir.path`, though `std.fs.path`, deprecated, is shorter.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const index_zig = @import("index.zig");
const Index = index_zig.Index;
const ContainerId = index_zig.ContainerId;
const DeclId = index_zig.DeclId;
const markers = @import("markers.zig");
const Marker = markers.Marker;

/// A module the catalog walks from, by the name `@import` takes.
pub const Root = struct { name: []const u8, container: ContainerId };

/// What the marker on `id` says, if it has one. Allocated with `arena`,
/// but for a tombstone's reason, which is a slice of the index's source
/// and lives as long as it.
pub fn markerOf(arena: Allocator, index: *const Index, id: DeclId) Allocator.Error!?Marker {
    if (index.tombstone(id)) |message| {
        if (markers.readTombstone(message)) |marker| return marker;
    }
    if (!index.docHas(id, "deprecated")) return null;
    const doc = try index.doc(arena, id);
    // A project marks its own as std does, or as it likes to, and uses
    // the word as an adjective as std does not.
    const file = index.fileOf(id);
    if (file.in_project or file.borrowed) return markers.readProject(arena, doc);
    return markers.read(arena, doc);
}

/// Whether a use of `id` is one to report: deprecated, or gone.
fn marked(arena: Allocator, index: *const Index, id: DeclId) Allocator.Error!bool {
    const marker = try markerOf(arena, index, id) orelse return false;
    return marker.class == .deprecated or marker.class == .tombstone;
}

/// Every container's path from the roots: the shortest pub one.
pub const Reach = struct {
    paths: std.AutoHashMapUnmanaged(ContainerId, []const u8) = .empty,
    /// The containers, in the order reached: nearest the roots first.
    order: std.ArrayList(ContainerId) = .empty,

    /// Walks every container a pub name leads to from `roots`. Reads every
    /// file that takes. Allocated with `arena`.
    pub fn build(arena: Allocator, index: *Index, roots: []const Root) Index.Error!Reach {
        var reach: Reach = .{};
        for (roots) |root| try reach.grow(arena, index, root);
        return reach;
    }

    /// Walks on from one more root, a module read after the others: what
    /// was reached before keeps its path.
    pub fn grow(reach: *Reach, arena: Allocator, index: *Index, root: Root) Index.Error!void {
        if (reach.paths.contains(root.container)) return;
        var next = reach.order.items.len;
        try reach.add(arena, root.container, root.name);
        // What a marked name leads to is reached last, so that another
        // name for the same container, if there is one, names it.
        var later: std.ArrayList(DeclId) = .empty;
        try reach.spread(arena, index, &next, &later);
        for (later.items) |id| {
            const to = try index.leadsTo(id) orelse continue;
            if (reach.paths.contains(to)) continue;
            try reach.add(arena, to, (try reach.pathOf(arena, index, id)).?);
            try reach.spread(arena, index, &next, null);
        }
    }

    fn add(reach: *Reach, arena: Allocator, id: ContainerId, path: []const u8) Allocator.Error!void {
        try reach.paths.put(arena, id, path);
        try reach.order.append(arena, id);
    }

    /// Reaches on from the containers in `order` from `next`, leaving what
    /// a marked name leads to for `later` when there is one.
    fn spread(reach: *Reach, arena: Allocator, index: *Index, next: *usize, later: ?*std.ArrayList(DeclId)) Index.Error!void {
        while (next.* < reach.order.items.len) : (next.* += 1) {
            try reach.from(arena, index, reach.order.items[next.*], later);
        }
    }

    /// Adds the containers the pub names of `at` lead to, by their path
    /// through it. With `later`, a marked name is put there instead, to be
    /// followed once the rest are.
    fn from(reach: *Reach, arena: Allocator, index: *Index, at: ContainerId, later: ?*std.ArrayList(DeclId)) Index.Error!void {
        const prefix = reach.paths.get(at).?;
        for (index.container(at).order) |id| {
            const d = index.decl(id);
            if (!d.is_pub or d.kind == .field) continue;
            if (later != null and try marked(arena, index, id)) {
                try later.?.append(arena, id);
                continue;
            }
            const to = try index.leadsTo(id) orelse continue;
            if (reach.paths.contains(to)) continue;
            try reach.add(arena, to, try arena.print("{s}.{s}", .{ prefix, d.name }));
        }
    }

    /// The path to write for `id`: its container's, and its name. Null if
    /// no pub path leads to its container.
    pub fn pathOf(reach: *const Reach, arena: Allocator, index: *const Index, id: DeclId) Allocator.Error!?[]const u8 {
        const d = index.decl(id);
        const prefix = reach.paths.get(d.container) orelse return null;
        return try arena.print("{s}.{s}", .{ prefix, d.name });
    }
};

/// How much of a replacement, as a doc comment writes it, is a path the
/// index knows.
pub const Resolved = enum {
    /// Every name: the text is the full path.
    whole,
    /// Its first names: the text is their full path and the rest as
    /// written (`builtin.target.os`, `target` being a value).
    part,
    /// None of it, or it is no path (`@typeInfo`): the text is as written.
    none,
};

/// What to write in place of a deprecated name.
pub const Replacement = struct {
    text: []const u8,
    resolved: Resolved,
    /// The text is the path of the very declaration the marked name is an
    /// alias of, or of a name for the very container it is a name for:
    /// writing it in the name's place changes nothing but the name. So is
    /// the path of the function a marked function passes its parameters
    /// on to, all of them and in their order.
    renames: bool = false,
    /// For a function that passes its parameters on to a method of its
    /// first, `return gpa.print(fmt, args);`: the method's name. A call of
    /// it is a call of that method on its first argument.
    method: ?[]const u8 = null,
};

/// The replacement `written` in the doc comment of `id`, as a user would
/// write it: `find` in mem.zig is `std.mem.find`, `Allocator.print` in
/// fmt.zig is `std.mem.Allocator.print`, `.protocol` is the field beside
/// `id`. Allocated with `arena`.
pub fn replacement(arena: Allocator, index: *Index, reach: *const Reach, id: DeclId, written: []const u8) Index.Error!Replacement {
    const as_written: Replacement = .{ .text = written, .resolved = .none };
    const beside = std.mem.startsWith(u8, written, ".");
    const text = if (beside) written[1..] else written;
    if (!isPath(text)) return as_written;

    var names = std.mem.splitScalar(u8, text, '.');
    var at = firstNamed(index, index.decl(id).container, beside, &names) orelse return as_written;
    var rest: []const u8 = names.rest();
    while (names.next()) |name| {
        const in = try index.leadsTo(at) orelse break;
        at = index.member(in, name) orelse break;
        rest = names.rest();
    }
    at = try publicName(index, at) orelse return as_written;
    const path = try reach.pathOf(arena, index, at) orelse return as_written;
    if (rest.len == 0) return .{ .text = path, .resolved = .whole, .renames = try sameContainer(index, id, at) };
    return .{ .text = try arena.print("{s}.{s}", .{ path, rest }), .resolved = .part, .renames = setFrom(index, at, rest, id) };
}

/// Whether `field` of the value `holder` is declared, is set from `id`
/// itself: `pub const target: std.Target = .{ .os = os, ... };` beside
/// `pub const os`, so `target.os` is `os` and writing one for the other
/// changes nothing but the name.
fn setFrom(index: *const Index, holder: DeclId, field: []const u8, id: DeclId) bool {
    const h = index.decl(holder);
    if (h.kind != .constant or h.container != index.decl(id).container) return false;
    const tree = &index.fileOf(holder).tree;
    const init_node = (tree.fullVarDecl(h.node) orelse return false).ast.init_node.unwrap() orelse return false;
    var buffer: [2]std.zig.Ast.Node.Index = undefined;
    const init = tree.fullStructInit(&buffer, init_node) orelse return false;
    for (init.ast.fields) |value| {
        // `.name = value`: the name is two tokens before the value.
        if (!std.mem.eql(u8, tree.tokenSlice(tree.firstToken(value) - 2), field)) continue;
        return tree.nodeTag(value) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(value)), index.decl(id).name);
    }
    return false;
}

/// Whether `a` and `b` are two names for one container: `std.fs.path` and
/// `std.Io.Dir.path`, each an import of the same file. Only names for the
/// container as it is count: `Map(u8)` and `Map(u64)` lead to one for the
/// index, which does not read a call's arguments, and are two types.
fn sameContainer(index: *Index, a: DeclId, b: DeclId) Index.Error!bool {
    if (!try namesContainer(index, a) or !try namesContainer(index, b)) return false;
    const container = try index.leadsTo(a) orelse return false;
    return container == try index.leadsTo(b);
}

/// Whether `id` is a name for a container as it is: an `@import`, a
/// container written out, or an alias of one. Not a function, nor what a
/// call gives, which hangs on what it is given.
fn namesContainer(index: *Index, id: DeclId) Index.Error!bool {
    var at = id;
    for (0..8) |_| {
        const d = index.decl(at);
        if (d.kind != .constant) return false;
        const tree = &index.fileOf(at).tree;
        const init_node = (tree.fullVarDecl(d.node) orelse return false).ast.init_node.unwrap() orelse return false;
        if (isContainer(tree, init_node)) return true;
        at = try index.aliasOf(at) orelse return false;
    }
    return false;
}

/// Whether the expression `node` is a container as it is: one written
/// out, or an `@import`.
fn isContainer(tree: *const std.zig.Ast, node: std.zig.Ast.Node.Index) bool {
    var buffer: [2]std.zig.Ast.Node.Index = undefined;
    if (tree.fullContainerDecl(&buffer, node) != null) return true;
    return switch (tree.nodeTag(node)) {
        .builtin_call_two, .builtin_call_two_comma => std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@import"),
        else => false,
    };
}

/// What to write in place of `id`, whose marker is `marker`. An alias is
/// replaced by what it is a name for, whatever its doc comment says: std's
/// `lastIndexOf` is `findLast`, and its comment says `find`. Anything else
/// by the name its comment gives, if it gives one.
pub fn replacementFor(arena: Allocator, index: *Index, reach: *const Reach, id: DeclId, marker: Marker) Index.Error!?Replacement {
    if (try renamedTo(arena, index, id)) |target| {
        if (try reach.pathOf(arena, index, target)) |path| return .{ .text = path, .resolved = .whole, .renames = true };
    }
    const forward = try forwarded(arena, index, id);
    if (forward) |to| switch (to) {
        .function => |target| if (try reach.pathOf(arena, index, target)) |path| return .{ .text = path, .resolved = .whole, .renames = true },
        .method => {},
    };
    var named = try replacement(arena, index, reach, id, marker.replacement orelse return null);
    if (forward) |to| switch (to) {
        .method => |method| named.method = method.name,
        .function => {},
    };
    return named;
}

/// What the function `id` passes its parameters on to, when that is a
/// name to write in its place: pub, and not marked itself. A method that
/// cannot be found to say so is not one.
fn forwarded(arena: Allocator, index: *Index, id: DeclId) Index.Error!?Index.Forward {
    const forward = try index.forwardsTo(id) orelse return null;
    switch (forward) {
        .method => |to| {
            const method = index.member(to.in, to.name) orelse return null;
            if (try marked(arena, index, method)) return null;
            return forward;
        },
        .function => |called| {
            const target = try publicName(index, called) orelse return null;
            if (try marked(arena, index, target)) return null;
            return .{ .function = target };
        },
    }
}

/// For an alias, the declaration it is a name for: past any alias that
/// is itself marked, or that its file keeps to itself. Null if `id` is no
/// alias, or what it names in the end is marked too, as
/// `bit_set.DynamicBitSet` names `DynamicManaged`.
fn renamedTo(arena: Allocator, index: *Index, id: DeclId) Index.Error!?DeclId {
    var at = try index.aliasOf(id) orelse return null;
    for (0..8) |_| {
        if (index.decl(at).is_pub and !try marked(arena, index, at)) return at;
        at = try index.aliasOf(at) orelse return null;
    }
    return null;
}

/// The declaration a replacement's first name is, taking that name from
/// `names`: a field beside the marked one when `beside`, else a name code
/// in `scope` sees, else a member of a module named outright (`std.Io`
/// where the file has no `std` of its own), which takes the second too.
fn firstNamed(index: *const Index, scope: ContainerId, beside: bool, names: *std.mem.SplitIterator(u8, .scalar)) ?DeclId {
    const first = names.next().?;
    if (beside) return index.member(scope, first);
    if (index.lookup(scope, first)) |found| return found;
    const root = index.module(first) orelse return null;
    return index.member(root, names.next() orelse return null);
}

/// `id`, or what it is a name for when the file keeps it to itself
/// (`const Allocator = std.mem.Allocator;`).
fn publicName(index: *Index, id: DeclId) Index.Error!?DeclId {
    var at = id;
    for (0..8) |_| {
        if (index.decl(at).is_pub) return at;
        at = try index.aliasOf(at) orelse return null;
    }
    return null;
}

/// Whether `text` is names joined by dots, and nothing else.
pub fn isPath(text: []const u8) bool {
    if (text.len == 0) return false;
    var names = std.mem.splitScalar(u8, text, '.');
    while (names.next()) |name| {
        if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
        for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

/// A declaration the catalog lists: its path, marker and replacement.
pub const Entry = struct {
    path: []const u8,
    marker: Marker,
    /// What to write in its place, as a user would write it.
    replacement: ?Replacement,
    /// Another name for a declaration: the same value under this name.
    alias: bool,
    /// For an alias whose doc comment names something other than what it
    /// is an alias of: what the comment names.
    doc_says: ?[]const u8,
    /// For a function that only passes its parameters on: `forwards`, or
    /// `forwards to .print` when it is to a method of its first.
    forwards: ?[]const u8 = null,
    /// Where it is declared. The line is 0 for a file in no directory,
    /// whose lines are not every host's.
    file: []const u8,
    line: usize,
};

/// Every marked declaration in `reach`, sorted by path. Allocated with
/// `arena`.
pub fn entries(arena: Allocator, index: *Index, reach: *const Reach) Index.Error![]Entry {
    var all: std.ArrayList(Entry) = .empty;
    for (reach.order.items) |at| {
        for (index.container(at).order) |id| {
            if (!index.decl(id).is_pub) continue;
            const marker = try markerOf(arena, index, id) orelse continue;
            try all.append(arena, try entryOf(arena, index, reach, id, marker));
        }
    }
    std.mem.sort(Entry, all.items, {}, struct {
        fn before(_: void, a: Entry, b: Entry) bool {
            return std.mem.order(u8, a.path, b.path) == .lt;
        }
    }.before);
    return all.items;
}

/// The entry for `id`, marked as `marker` says.
fn entryOf(arena: Allocator, index: *Index, reach: *const Reach, id: DeclId, marker: Marker) Index.Error!Entry {
    var entry: Entry = .{
        .path = (try reach.pathOf(arena, index, id)).?,
        .marker = marker,
        .replacement = null,
        .alias = try index.aliasOf(id) != null,
        .doc_says = null,
        .file = index.fileOf(id).path,
        // The `builtin` module's lines are the host's: its list of CPU
        // features is as long as the CPU has features.
        .line = if (index.isGiven(id)) 0 else index.line(id),
    };
    if (marker.class != .deprecated) return entry;
    entry.replacement = try replacementFor(arena, index, reach, id, marker);
    entry.forwards = try forwardNote(arena, index, id, entry.replacement);
    const written = marker.replacement orelse return entry;
    const by_doc = try replacement(arena, index, reach, id, written);
    if (!std.mem.eql(u8, by_doc.text, entry.replacement.?.text)) entry.doc_says = by_doc.text;
    return entry;
}

/// What the golden list says of a deprecated function that only passes
/// its parameters on, and so is rewritten by `--fix`.
fn forwardNote(arena: Allocator, index: *Index, id: DeclId, instead: ?Replacement) Index.Error!?[]const u8 {
    const forward = try forwarded(arena, index, id) orelse return null;
    switch (forward) {
        .function => return if (instead != null and instead.?.renames) "forwards" else null,
        .method => |method| return try arena.print("forwards to .{s}", .{method.name}),
    }
}

/// One line of the golden list: the path, how the marker is read, what
/// replaces it and how much of that resolved, when it goes, whether it is
/// an alias, and where it is declared. A `-` for what is not there.
pub fn writeEntry(w: *Io.Writer, entry: Entry) Io.Writer.Error!void {
    try w.print("{s}\t{t}\t", .{ entry.path, entry.marker.class });
    if (entry.replacement) |r| try w.print("{s}\t{t}\t", .{ r.text, r.resolved }) else try w.writeAll("-\t-\t");
    if (entry.marker.removal) |r| try w.print("{t} {s}\t", .{ r.when, r.version }) else try w.writeAll("-\t");
    try w.writeAll(if (entry.alias) "alias" else if (entry.forwards) |forwards| forwards else "-");
    if (entry.doc_says) |doc| try w.print(", its doc says {s}", .{doc});
    try w.print("\t{s}", .{entry.file});
    if (entry.line > 0) try w.print(":{d}", .{entry.line});
    try w.writeByte('\n');
}

const fixture = [_]index_zig.Source.MemoryFile{
    .{ .path = "std.zig", .text =
    \\pub const fs = @import("fs.zig");
    \\pub const mem = @import("mem.zig");
    \\pub const fmt = @import("fmt.zig");
    \\pub const Io = @import("Io.zig");
    \\pub const lang = @import("lang.zig");
    \\/// Deprecated; use `lang`.
    \\///
    \\/// To be removed after Zig 0.17.0.
    \\pub const builtin = lang;
    \\pub const meta = struct {
    \\    pub const fields = @compileError("deprecated in favor of @typeInfo");
    \\};
    \\
    },
    .{ .path = "fs.zig", .text =
    \\/// Deprecated, use `std.Io.Dir.path`.
    \\pub const path = @import("fs/path.zig");
    \\/// Deprecated, use `std.nowhere.at_all`.
    \\pub const lost = 1;
    \\
    },
    .{ .path = "fs/path.zig", .text =
    \\/// Deprecated in favor of `resolveAlloc`.
    \\pub const resolve = resolveAlloc;
    \\pub fn resolveAlloc() void {}
    \\
    },
    .{ .path = "Io.zig", .text =
    \\const std = @import("std");
    \\pub const Dir = struct {
    \\    pub const path = std.fs.path;
    \\};
    \\
    },
    .{ .path = "mem.zig", .text =
    \\pub const Allocator = struct {
    \\    pub fn print() void {}
    \\};
    \\/// Deprecated in favor of `find`.
    \\pub const indexOf = find;
    \\pub fn find() void {}
    \\/// Copies.
    \\/// This function is deprecated; use @memmove instead.
    \\pub fn copyForwards() void {}
    \\
    },
    .{ .path = "fmt.zig", .text =
    \\const std = @import("std.zig");
    \\const Allocator = std.mem.Allocator;
    \\/// Deprecated in favor of `Allocator.print`.
    \\pub fn allocPrint() void {}
    \\/// Deprecated in favor of `Allocator.missing`.
    \\pub fn allocMissing() void {}
    \\/// Deprecated in favor of `@typeInfo`.
    \\pub fn fieldNames() void {}
    \\
    },
    .{ .path = "lang.zig", .text =
    \\pub const target: Target = .{};
    \\pub const Target = struct { os: u8 = 0 };
    \\/// Deprecated; to be removed in 0.18.0. Use `target.os` instead.
    \\pub const os = target.os;
    \\pub const StdIo = enum {
    \\    /// Runs a test.
    \\    /// Deprecated, use `.protocol`.
    \\    zig_test,
    \\    protocol,
    \\};
    \\/// The header's flags. This flag is deprecated and should be zero.
    \\pub const FLAG = 1;
    \\/// Default initialization of this struct is deprecated; use `.empty` instead.
    \\pub const Map = struct {};
    \\
    },
};

test "replacementFor: a call's type is no rename, and a marked method is no forward" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var index: Index = .init(gpa, .{ .memory = &.{.{ .path = "std.zig", .text =
        \\pub fn Map(comptime T: type) type {
        \\    return struct { x: T };
        \\}
        \\/// Deprecated; use `Wide`.
        \\pub const Narrow = Map(u8);
        \\pub const Wide = Map(u64);
        \\pub fn Aligned(comptime T: type, comptime a: ?u8) type {
        \\    _ = a;
        \\    return struct { x: T };
        \\}
        \\/// Deprecated; use `Aligned`.
        \\pub fn Plain(comptime T: type) type {
        \\    return Aligned(T, null);
        \\}
        \\pub const Gpa = struct {
        \\    /// Deprecated; use `print2`.
        \\    pub fn print(gpa: Gpa, n: usize) void {
        \\        _ = gpa;
        \\        _ = n;
        \\    }
        \\    pub fn print2(gpa: Gpa, n: usize) void {
        \\        _ = gpa;
        \\        _ = n;
        \\    }
        \\};
        \\/// Deprecated; use `Gpa.print2`.
        \\pub fn allocPrint(gpa: Gpa, n: usize) void {
        \\    return gpa.print(n);
        \\}
        \\
    }} });
    defer index.deinit();
    const root = (try index.addModule("std", "std.zig")).?;
    const reach: Reach = try .build(arena, &index, &.{.{ .name = "std", .container = root }});
    // `Map(u8)` for `Map(u64)` compiles and is another type; `Plain(u8)` for
    // `Aligned(u8)` does not compile.
    for ([_][]const u8{ "Narrow", "Plain", "allocPrint" }) |name| {
        const id = index.member(root, name).?;
        const replacement_of = (try replacementFor(arena, &index, &reach, id, (try markerOf(arena, &index, id)).?)).?;
        try std.testing.expect(!replacement_of.renames);
        // What the doc says, for a person to write.
        try std.testing.expectEqual(null, replacement_of.method);
    }
}

test "the catalog of a small std: paths, classes and replacements as a user writes them" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var index: Index = .init(gpa, .{ .memory = &fixture });
    defer index.deinit();
    const root = (try index.addModule("std", "std.zig")).?;
    const reach: Reach = try .build(arena, &index, &.{.{ .name = "std", .container = root }});

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (try entries(arena, &index, &reach)) |entry| try writeEntry(&out.writer, entry);
    const sep = Io.Dir.path.sep_str;
    try std.testing.expectEqualStrings("std.Io.Dir.path.resolve\tdeprecated\tstd.Io.Dir.path.resolveAlloc\twhole\t-\talias\tfs" ++ sep ++ "path.zig:2\n" ++
        "std.builtin\tdeprecated\tstd.lang\twhole\tafter 0.17.0\talias\tstd.zig:9\n" ++
        "std.fmt.allocMissing\tdeprecated\tstd.mem.Allocator.missing\tpart\t-\t-\tfmt.zig:6\n" ++
        "std.fmt.allocPrint\tdeprecated\tstd.mem.Allocator.print\twhole\t-\t-\tfmt.zig:4\n" ++
        "std.fmt.fieldNames\tdeprecated\t@typeInfo\tnone\t-\t-\tfmt.zig:8\n" ++
        "std.fs.lost\tdeprecated\tstd.nowhere.at_all\tnone\t-\t-\tfs.zig:4\n" ++
        "std.fs.path\tdeprecated\tstd.Io.Dir.path\twhole\t-\t-\tfs.zig:2\n" ++
        "std.lang.FLAG\tforeign\t-\t-\t-\t-\tlang.zig:12\n" ++
        "std.lang.Map\tusage\t-\t-\t-\t-\tlang.zig:14\n" ++
        "std.lang.StdIo.zig_test\tdeprecated\tstd.lang.StdIo.protocol\twhole\t-\t-\tlang.zig:8\n" ++
        "std.lang.os\tdeprecated\tstd.lang.target.os\tpart\tin 0.18.0\t-\tlang.zig:4\n" ++
        "std.mem.copyForwards\tdeprecated\t-\t-\t-\t-\tmem.zig:9\n" ++
        "std.mem.indexOf\tdeprecated\tstd.mem.find\twhole\t-\talias\tmem.zig:5\n" ++
        "std.meta.fields\ttombstone\t-\t-\t-\t-\tstd.zig:11\n", out.written());
}
