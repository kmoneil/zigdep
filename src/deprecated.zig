//! The rule `deprecated`: a use of a name std marks deprecated, found where
//! syntax alone says exactly what the name is.
//!
//! That is a path that starts at a module: `std.mem.indexOf`, with `std`
//! bound by `const std = @import("std");`, or through names bound to parts
//! of it, `const mem = std.mem;` and then `mem.indexOf`. Each name in the
//! path is looked up in the index of the std in use, so nothing is matched
//! by name: `allocator.dupe` is not `std.Build.dupe`, because `allocator`
//! is a value and the path stops there.
//!
//! A name is bound by a `const` with an initializer, at the top of a
//! container or in a block. Zig lets no name hide another that is in
//! scope, so a name used in a file is declared at most once among the
//! scopes around it, and a parameter, a capture or a `var` of that name
//! means no such `const` is: those need no tracking, the name is simply
//! not found.
//!
//! One finding for a path, however many deprecated names it passes
//! through, at the first of them. A name bound to a deprecated declaration
//! is reported once, where it is bound, not at each use.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const children = @import("children.zig");
const index_zig = @import("index.zig");
const Index = index_zig.Index;
const ContainerId = index_zig.ContainerId;
const DeclId = index_zig.DeclId;
const report = @import("report.zig");
const Finding = report.Finding;
const World = @import("world.zig").World;

/// Appends a finding to `out` for each path in `tree` that uses a
/// deprecated name. Allocated with `arena`.
pub fn check(arena: Allocator, tree: *const Ast, world: *World, out: *std.ArrayList(Finding)) Index.Error!void {
    var walker: Walker = .{ .arena = arena, .tree = tree, .world = world, .out = out };
    try walker.visit(.root, false);
}

/// A path as far as it resolves: the module it starts at and the
/// declaration each name after that is.
const Path = struct {
    /// The module's name, as `@import` takes it.
    root: []const u8,
    decls: []const DeclId = &.{},
    /// How many of `decls` came with the name the path starts at, bound
    /// elsewhere in the file: those were reported where it was bound.
    bound: usize = 0,
    /// The token of each name written here: `decls[bound..]`.
    tokens: []const Ast.TokenIndex = &.{},
    /// What the last name leads to, where a next name would be looked up.
    container: ?ContainerId,
};

const Walker = struct {
    arena: Allocator,
    tree: *const Ast,
    world: *World,
    out: *std.ArrayList(Finding),
    /// The `const`s with an initializer in each scope around the node
    /// being visited, innermost last, each name with its declaration.
    scopes: std.ArrayList(std.StringHashMapUnmanaged(Node.Index)) = .empty,
    /// What each `const` asked about is bound to. Null while it is worked
    /// out, so one bound to itself ends.
    bindings: std.AutoHashMapUnmanaged(Node.Index, ?Path) = .empty,

    /// `in_path` when `node` is the left of a field access or what a call
    /// calls: part of a path that was looked at whole from above.
    fn visit(w: *Walker, node: Node.Index, in_path: bool) Index.Error!void {
        const tree = w.tree;
        var buffer: [2]Node.Index = undefined;
        if (tree.fullContainerDecl(&buffer, node)) |container| {
            var scope: std.StringHashMapUnmanaged(Node.Index) = .empty;
            for (container.ast.members) |member| try w.bind(&scope, member);
            try w.scopes.append(w.arena, scope);
            defer _ = w.scopes.pop();
            return w.visitChildren(node);
        }
        if (tree.blockStatements(&buffer, node)) |statements| {
            try w.scopes.append(w.arena, .empty);
            defer _ = w.scopes.pop();
            for (statements) |statement| {
                try w.visit(statement, false);
                // In scope from the next statement on.
                try w.bind(&w.scopes.items[w.scopes.items.len - 1], statement);
            }
            return;
        }
        switch (tree.nodeTag(node)) {
            .identifier, .field_access, .call, .call_comma, .call_one, .call_one_comma => {
                if (!in_path) try w.report(node);
                var list: std.ArrayList(Node.Index) = .empty;
                try children.append(w.arena, tree, node, &list);
                // The first child is the left of the access, or what is called.
                for (list.items, 0..) |child, i| try w.visit(child, i == 0);
            },
            else => try w.visitChildren(node),
        }
    }

    fn visitChildren(w: *Walker, node: Node.Index) Index.Error!void {
        var list: std.ArrayList(Node.Index) = .empty;
        try children.append(w.arena, w.tree, node, &list);
        for (list.items) |child| try w.visit(child, false);
    }

    /// Adds `node` to `scope` if it is a `const` with an initializer.
    fn bind(w: *Walker, scope: *std.StringHashMapUnmanaged(Node.Index), node: Node.Index) Allocator.Error!void {
        const var_decl = w.tree.fullVarDecl(node) orelse return;
        if (w.tree.tokenTag(var_decl.ast.mut_token) != .keyword_const) return;
        if (var_decl.ast.init_node == .none) return;
        try scope.put(w.arena, index_zig.identifier(w.tree, var_decl.ast.mut_token + 1), node);
    }

    /// The `const` named `name` in a scope around the node being visited.
    fn lookup(w: *const Walker, name: []const u8) ?Node.Index {
        var i = w.scopes.items.len;
        while (i > 0) {
            i -= 1;
            if (w.scopes.items[i].get(name)) |found| return found;
        }
        return null;
    }

    /// The path the expression `node` is, if every name in it resolves.
    fn pathOf(w: *Walker, node: Node.Index) Index.Error!?Path {
        const tree = w.tree;
        switch (tree.nodeTag(node)) {
            .identifier => {
                const declared = w.lookup(index_zig.identifier(tree, tree.nodeMainToken(node))) orelse return null;
                return w.boundTo(declared);
            },
            .field_access => {
                const lhs, const name_token = tree.nodeData(node).node_and_token;
                const base = try w.pathOf(lhs) orelse return null;
                const in = base.container orelse return null;
                const found = w.world.index.member(in, index_zig.identifier(tree, name_token)) orelse return null;
                if (!w.world.index.decl(found).is_pub) return null;
                return .{
                    .root = base.root,
                    .decls = try std.mem.concat(w.arena, DeclId, &.{ base.decls, &.{found} }),
                    .bound = base.bound,
                    .tokens = try std.mem.concat(w.arena, Ast.TokenIndex, &.{ base.tokens, &.{name_token} }),
                    .container = try w.world.index.leadsTo(found),
                };
            },
            .grouped_expression => return w.pathOf(tree.nodeData(node).node_and_token[0]),
            .call, .call_comma, .call_one, .call_one_comma => {
                var buffer: [1]Node.Index = undefined;
                // `std.ArrayList(u8)`: the container the function returns.
                return w.pathOf(tree.fullCall(&buffer, node).?.ast.fn_expr);
            },
            .builtin_call_two, .builtin_call_two_comma => {
                if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@import")) return null;
                var buffer: [2]Node.Index = undefined;
                const params = tree.builtinCallParams(&buffer, node).?;
                if (params.len != 1 or tree.nodeTag(params[0]) != .string_literal) return null;
                const literal = tree.tokenSlice(tree.nodeMainToken(params[0]));
                const name = literal[1 .. literal.len - 1];
                return .{ .root = name, .container = try w.world.root(name) orelse return null };
            },
            else => return null,
        }
    }

    /// What the `const` declared at `declared` is bound to: its
    /// initializer's path, every name of it bound.
    fn boundTo(w: *Walker, declared: Node.Index) Index.Error!?Path {
        if (w.bindings.get(declared)) |known| return known;
        try w.bindings.put(w.arena, declared, null);
        const init_node = w.tree.fullVarDecl(declared).?.ast.init_node.unwrap().?;
        var bound = try w.pathOf(init_node);
        if (bound) |*path| {
            path.bound = path.decls.len;
            path.tokens = &.{};
        }
        try w.bindings.put(w.arena, declared, bound);
        return bound;
    }

    /// As much of the path `node` is as resolves: `std.mem.indexOf` of
    /// `std.mem.indexOf(u8, a, b).?`, or of `std.mem.indexOf.nonsense`.
    fn resolved(w: *Walker, node: Node.Index) Index.Error!?Path {
        var at = node;
        while (true) {
            if (try w.pathOf(at)) |path| return path;
            at = switch (w.tree.nodeTag(at)) {
                .field_access, .grouped_expression => w.tree.nodeData(at).node_and_token[0],
                .call, .call_comma, .call_one, .call_one_comma => callee: {
                    var buffer: [1]Node.Index = undefined;
                    break :callee w.tree.fullCall(&buffer, at).?.ast.fn_expr;
                },
                else => return null,
            };
        }
    }

    /// A finding for the path `node` is, if a name written in it is
    /// deprecated.
    fn report(w: *Walker, node: Node.Index) Index.Error!void {
        const path = try w.resolved(node) orelse return;
        // The first deprecated name is where the finding points. What it
        // says is of the last one that has a replacement, since that
        // replacement is a whole path: `std.builtin.OptimizeMode` is
        // `std.lang.Optimize`, whatever `std.builtin` became.
        var first: ?usize = null;
        var chosen: ?usize = null;
        var chosen_replaced = false;
        for (path.decls[path.bound..], path.bound..) |id, i| {
            const deprecation = try w.world.deprecation(id) orelse continue;
            if (first == null) first = i;
            if (deprecation.replacement != null) {
                chosen = i;
                chosen_replaced = true;
            } else if (!chosen_replaced) chosen = i;
        }
        const at = first orelse return;
        const said = chosen.?;
        const deprecation = (try w.world.deprecation(path.decls[said])).?;

        var written: std.ArrayList(u8) = .empty;
        try written.appendSlice(w.arena, path.root);
        for (path.decls[0 .. said + 1]) |id| try written.print(w.arena, ".{s}", .{w.world.index.decl(id).name});
        const message = if (deprecation.replacement) |replacement|
            try w.arena.print("{s}, use {s}", .{ written.items, replacement.text })
        else if (deprecation.marker.reason) |reason|
            try w.arena.print("{s}: {s}", .{ written.items, reason })
        else
            written.items;
        try w.out.append(w.arena, .{
            .offset = w.tree.tokenStart(path.tokens[at - path.bound]),
            .rule = .deprecated,
            .message = message,
            .hint = if (deprecation.marker.removal) |removal|
                try w.arena.print("to be removed {t} {s}", .{ removal.when, removal.version })
            else
                null,
        });
    }
};
