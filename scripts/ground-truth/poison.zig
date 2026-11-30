//! poison <lib/std> <list>
//!
//! For t28's spike (scripts/ground-truth/ground_truth.py builds and runs
//! it), in place, on a copy of a lib dir's std. <list> has a line per deprecated declaration,
//! `path<TAB>file:line` (file relative to std). Each declaration keeps its
//! value under a twin's name, `zigdep_twin_<name>`, and its own name becomes
//! a compile error when the compiler analyses a use of it:
//!
//! - a function, or a constant that is another function of its container
//!   (`pub const indexOf = find;`): an inline function of the same
//!   parameters, `if (true) @compileError("zigdep:<path>");` and then the
//!   call of the twin, so each call is an error where it is called;
//! - any other constant: `if (true) @compileError("zigdep:<path>") else
//!   zigdep_twin_<name>`, an error where it is first referenced.
//!
//! A use rewritten to the twin's name is not an error. Prints how many it
//! poisoned, and each it could not.

const std = @import("std");
const Ast = std.zig.Ast;
const Io = std.Io;

const Edit = struct { start: usize, end: usize, text: []const u8 };
const Row = struct { path: []const u8, line: usize };

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = (try init.minimal.args.toSlice(arena))[1..];
    if (args.len != 2) {
        std.debug.print("usage: poison <std> <list>\n", .{});
        return 2;
    }
    const cwd = Io.Dir.cwd();
    var dir = try cwd.openDir(io, args[0], .{});
    defer dir.close(io);
    const list = try cwd.readFileAlloc(io, args[1], arena, .limited(1 << 24));

    var by_file: std.StringArrayHashMapUnmanaged(std.ArrayList(Row)) = .empty;
    var lines = std.mem.splitScalar(u8, list, '\n');
    while (lines.next()) |row| {
        if (row.len == 0) continue;
        var cols = std.mem.splitScalar(u8, row, '\t');
        const path = cols.next().?;
        const where = cols.next() orelse continue;
        const colon = std.mem.findScalarLast(u8, where, ':') orelse continue;
        const line = std.fmt.parseInt(usize, where[colon + 1 ..], 10) catch continue;
        const entry = try by_file.getOrPut(arena, where[0..colon]);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(arena, .{ .path = path, .line = line });
    }

    var poisoned: usize = 0;
    for (by_file.keys(), by_file.values()) |file, rows| {
        const source = try dir.readFileAllocOptions(io, file, arena, .limited(1 << 26), .of(u8), 0);
        var tree = try Ast.parse(arena, source, .{});
        if (tree.errors.len > 0) {
            std.debug.print("does not parse: {s}\n", .{file});
            continue;
        }
        var edits: std.ArrayList(Edit) = .empty;
        for (rows.items) |row| {
            if (try editsFor(arena, &tree, row, &edits)) {
                poisoned += 1;
            } else std.debug.print("not poisoned: {s} {s}:{d}\n", .{ row.path, file, row.line });
        }
        std.mem.sort(Edit, edits.items, {}, struct {
            fn later(_: void, a: Edit, b: Edit) bool {
                return a.start > b.start;
            }
        }.later);
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, source);
        for (edits.items) |edit| try out.replaceRange(arena, edit.start, edit.end - edit.start, edit.text);
        try dir.writeFile(io, .{ .sub_path = file, .data = out.items });
    }
    std.debug.print("poisoned {d}\n", .{poisoned});
    return 0;
}

fn declAt(tree: *const Ast, line: usize) ?Ast.Node.Index {
    for (0..tree.nodes.len) |n| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(n));
        switch (tree.nodeTag(node)) {
            .fn_decl, .global_var_decl, .simple_var_decl, .aligned_var_decl => {},
            else => continue,
        }
        if (tree.tokenLocation(0, tree.nodeMainToken(node)).line + 1 == line) return node;
    }
    return null;
}

/// The function `name` declared at the same indentation as `near`, the
/// nearest such: a sibling in its container, for a constant that names it.
fn siblingFn(tree: *const Ast, near: Ast.Node.Index, name: []const u8) ?Ast.Node.Index {
    const column = tree.tokenLocation(0, tree.firstToken(near)).column;
    const line = tree.tokenLocation(0, tree.firstToken(near)).line;
    var best: ?Ast.Node.Index = null;
    var distance: usize = std.math.maxInt(usize);
    for (0..tree.nodes.len) |n| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(n));
        if (tree.nodeTag(node) != .fn_decl) continue;
        var buffer: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, node).?;
        const name_token = proto.name_token orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(name_token), name)) continue;
        const loc = tree.tokenLocation(0, tree.firstToken(node));
        if (loc.column != column) continue;
        const d = if (loc.line > line) loc.line - line else line - loc.line;
        if (d < distance) {
            distance = d;
            best = node;
        }
    }
    return best;
}

/// The wrapper for a function whose prototype is `proto` (of `fn_node`),
/// named `name`, calling `callee`; null if a parameter has no name to
/// pass on.
fn wrapper(arena: std.mem.Allocator, tree: *const Ast, fn_node: Ast.Node.Index, name: []const u8, callee: []const u8, path: []const u8, indent: usize) !?[]const u8 {
    var buffer: [1]Ast.Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, fn_node).?;
    if (proto.extern_export_inline_token != null or proto.ast.callconv_expr != .none) return null;
    const name_token = proto.name_token orelse return null;
    const body = tree.nodeData(fn_node).node_and_node[1];
    const after_name = tree.source[tree.tokenStart(name_token + 1)..tree.tokenStart(tree.nodeMainToken(body))];
    var call_args: std.ArrayList(u8) = .empty;
    var it = proto.iterate(tree);
    var first = true;
    while (it.next()) |param| {
        const param_name = param.name_token orelse return null;
        const text = tree.tokenSlice(param_name);
        if (std.mem.eql(u8, text, "_")) return null;
        if (!first) try call_args.appendSlice(arena, ", ");
        first = false;
        try call_args.appendSlice(arena, text);
    }
    const pad = try arena.alloc(u8, indent);
    @memset(pad, ' ');
    return try arena.print("\n{s}pub inline fn {s}{s}{{ if (true) @compileError(\"zigdep:{s}\"); return {s}({s}); }}\n", .{ pad, name, after_name, path, callee, call_args.items });
}

fn editsFor(arena: std.mem.Allocator, tree: *Ast, row: Row, edits: *std.ArrayList(Edit)) !bool {
    const node = declAt(tree, row.line) orelse return false;
    const indent = tree.tokenLocation(0, tree.firstToken(node)).column;
    const after = tree.tokenStart(tree.lastToken(node) + 1) + 1; // past the `;` or `}`
    switch (tree.nodeTag(node)) {
        .fn_decl => {
            var buffer: [1]Ast.Node.Index = undefined;
            const name_token = tree.fullFnProto(&buffer, node).?.name_token orelse return false;
            const name = tree.tokenSlice(name_token);
            if (name[0] == '@') return false;
            const twin = try arena.print("zigdep_twin_{s}", .{name});
            const wrapped = try wrapper(arena, tree, node, name, twin, row.path, indent) orelse return false;
            try edits.append(arena, .{ .start = tree.tokenStart(name_token), .end = tree.tokenStart(name_token) + name.len, .text = twin });
            const end = tree.tokenStart(tree.lastToken(node)) + 1; // past the body's `}`
            try edits.append(arena, .{ .start = end, .end = end, .text = wrapped });
            return true;
        },
        else => {
            const decl = tree.fullVarDecl(node).?;
            if (!std.mem.eql(u8, tree.tokenSlice(decl.ast.mut_token), "const")) return false;
            const name_token = decl.ast.mut_token + 1;
            const name = tree.tokenSlice(name_token);
            if (name[0] == '@') return false;
            const twin = try arena.print("zigdep_twin_{s}", .{name});
            const value = decl.ast.init_node.unwrap() orelse return false;
            // `;` follows the value.
            if (tree.tokenTag(tree.lastToken(value) + 1) != .semicolon) return false;
            const end = tree.tokenStart(tree.lastToken(value) + 1) + 1;
            _ = after;
            var poisoned: ?[]const u8 = null;
            if (tree.nodeTag(value) == .identifier) {
                if (siblingFn(tree, node, tree.tokenSlice(tree.nodeMainToken(value)))) |target| {
                    poisoned = try wrapper(arena, tree, target, name, twin, row.path, indent);
                }
            }
            const pad = try arena.alloc(u8, indent);
            @memset(pad, ' ');
            const text = poisoned orelse try arena.print("\n{s}pub const {s} = if (true) @compileError(\"zigdep:{s}\") else {s};\n", .{ pad, name, row.path, twin });
            try edits.append(arena, .{ .start = tree.tokenStart(name_token), .end = tree.tokenStart(name_token) + name.len, .text = twin });
            try edits.append(arena, .{ .start = end, .end = end, .text = text });
            return true;
        },
    }
}
