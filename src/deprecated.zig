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
//!
//! The other way to a deprecated name is through a value:
//! `b.lazyDependency(...)`, where `b` is a `*std.Build`. There the name is
//! looked up in the container that is the value's type, and the type is
//! read from what the file writes, each step one the index can check:
//!
//! - a parameter's type, and a `const`'s or `var`'s annotation;
//! - an initializer that says its type: `T{ ... }`, `@as(T, ...)`, and a
//!   call of a function whose return type is written, `T.init(...)` and
//!   `b.addRunArtifact(exe)` alike;
//! - a field's type, in std or in a struct of the file's own;
//! - through `.*`, `.?`, `try`, `catch`, `orelse` and `&`, and into the
//!   payload an `if` or a `while` captures, since `*T`, `?T` and `E!T` are
//!   all read as `T`: code that compiles has taken them off wherever a
//!   member of `T` is asked for.
//!
//! Anything else has no type here and is silent: an `anytype`, what a
//! `for` or a `switch` captures, a type from another file of the project,
//! the value of an `if` or a block. Such a finding is `inferred` in the
//! JSON form, and says what it took the value for.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const catalog = @import("catalog.zig");
const children = @import("children.zig");
const forward = @import("forward.zig");
const index_zig = @import("index.zig");
const Index = index_zig.Index;
const ContainerId = index_zig.ContainerId;
const DeclId = index_zig.DeclId;
const history = @import("history.zig");
const markers = @import("markers.zig");
const memmove = @import("memmove.zig");
const overlay = @import("overlay.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const Confidence = report.Confidence;
const World = @import("world.zig").World;

/// Appends a finding to `out` for each path in `tree` that uses a
/// deprecated name. Allocated with `arena`.
pub fn check(arena: Allocator, tree: *const Ast, world: *World, out: *std.ArrayList(Finding)) Index.Error!void {
    // The file's own containers are asked about as std's are, and what it
    // imports by path is read when it has a path.
    const root = if (world.checked_path) |path| try world.index.openAt(tree, path) else try world.index.open(tree);
    defer world.index.close(root);
    var walker: Walker = .{ .arena = arena, .tree = tree, .world = world, .out = out, .file = root };
    try walker.visit(.root, false);
}

/// A name in scope that says something of what it is.
const Binding = union(enum) {
    /// A `const` or `var` declaration.
    declared: Node.Index,
    /// A parameter, by the type written for it.
    parameter: Node.Index,
    /// The payload an `if` or a `while` captures, by its condition: the
    /// condition's type with the `?` or the `E!` off.
    captured: Node.Index,
};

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
    /// The file being checked, as the index holds it.
    file: ContainerId,
    /// The containers around the node being visited, innermost last.
    inside: std.ArrayList(ContainerId) = .empty,
    /// The declarations and parameters in each scope around the node being
    /// visited, innermost last, by name.
    scopes: std.ArrayList(Scope) = .empty,
    /// What each `const` asked about is bound to. Null while it is worked
    /// out, so one bound to itself ends.
    bindings: std.AutoHashMapUnmanaged(Node.Index, ?Path) = .empty,
    /// The type of each expression asked about. Null while it is worked
    /// out.
    types: std.AutoHashMapUnmanaged(Node.Index, ?ContainerId) = .empty,
    /// Whether the node being visited is in a declaration that is itself
    /// deprecated: what it uses that is deprecated goes with it, and is not
    /// reported, as std's own aliases use each other.
    in_deprecated: bool = false,
    /// How many names deep `typeOf` and `boundTo` are, each following a
    /// name to what it is bound to: held to `max_names`.
    depth: usize = 0,
    /// The call last visited and what it calls, so that a method found
    /// deprecated in what it calls has the call to rewrite.
    called: ?struct { callee: Node.Index, call: Node.Index } = null,

    const Scope = std.StringHashMapUnmanaged(Binding);

    /// How deep `depth` goes: far past what code is written with, short
    /// of what runs the stack out on a generated chain of 50,000 names.
    const max_names = 256;

    /// `in_path` when `node` is the left of a field access or what a call
    /// calls: part of a path that was looked at whole from above.
    fn visit(w: *Walker, node: Node.Index, in_path: bool) Index.Error!void {
        const tree = w.tree;
        const was = w.in_deprecated;
        defer w.in_deprecated = was;
        if (try w.declaresDeprecated(node)) w.in_deprecated = true;
        try w.checkResults(node);
        if (try w.visitScope(node)) return;
        const tag = tree.nodeTag(node);
        switch (tag) {
            .identifier, .field_access, .call, .call_comma, .call_one, .call_one_comma => {
                if (!in_path) try w.report(node);
                if (tag == .field_access) try w.reportMember(node);
                var list: std.ArrayList(Node.Index) = .empty;
                try children.append(w.arena, tree, node, &list);
                if (tag != .identifier and tag != .field_access) w.called = .{ .callee = list.items[0], .call = node };
                // The first child is the left of the access, or what is called.
                for (list.items, 0..) |child, i| try w.visit(child, i == 0);
            },
            .string_literal => try w.reportFlag(node),
            else => try w.visitChildren(node),
        }
    }

    /// Visits `node` if it is one that puts names in scope, and says
    /// whether it was.
    fn visitScope(w: *Walker, node: Node.Index) Index.Error!bool {
        const tree = w.tree;
        var buffer: [2]Node.Index = undefined;
        if (tree.fullContainerDecl(&buffer, node)) |container| {
            try w.visitContainer(node, container.ast.members);
        } else if (tree.blockStatements(&buffer, node)) |statements| {
            try w.visitBlock(statements);
        } else if (tree.nodeTag(node) == .fn_decl) {
            try w.visitFunction(node);
        } else if (tree.fullIf(node)) |full| {
            const payload = full.payload_token orelse return false;
            try w.visitCapture(full.ast.cond_expr, payload, &.{full.ast.then_expr}, full.ast.else_expr.unwrap());
        } else if (tree.fullWhile(node)) |full| {
            const payload = full.payload_token orelse return false;
            const captured: []const Node.Index = if (full.ast.cont_expr.unwrap()) |cont| &.{ cont, full.ast.then_expr } else &.{full.ast.then_expr};
            try w.visitCapture(full.ast.cond_expr, payload, captured, full.ast.else_expr.unwrap());
        } else return false;
        return true;
    }

    /// An `if` or a `while` that captures its condition's payload at
    /// `payload`, in scope in `captured` and not in `otherwise`.
    fn visitCapture(w: *Walker, condition: Node.Index, payload: Ast.TokenIndex, captured: []const Node.Index, otherwise: ?Node.Index) Index.Error!void {
        const tree = w.tree;
        try w.visit(condition, false);
        {
            // `|*name|` captures a pointer to the same.
            const name_token = if (tree.tokenTag(payload) == .asterisk) payload + 1 else payload;
            var scope: Scope = .empty;
            try scope.put(w.arena, index_zig.identifier(tree, name_token), .{ .captured = condition });
            try w.scopes.append(w.arena, scope);
            defer _ = w.scopes.pop();
            for (captured) |node| try w.visit(node, false);
        }
        if (otherwise) |node| try w.visit(node, false);
    }

    fn visitChildren(w: *Walker, node: Node.Index) Index.Error!void {
        var list: std.ArrayList(Node.Index) = .empty;
        try children.append(w.arena, w.tree, node, &list);
        for (list.items) |child| try w.visit(child, false);
    }

    fn visitContainer(w: *Walker, node: Node.Index, members: []const Node.Index) Index.Error!void {
        const id = if (node == .root) w.file else try w.world.index.nested(w.here(), node);
        try w.inside.append(w.arena, id);
        defer _ = w.inside.pop();
        // A container's declarations are in scope whatever their order.
        var scope: Scope = .empty;
        for (members) |member| try w.bind(&scope, member);
        try w.scopes.append(w.arena, scope);
        defer _ = w.scopes.pop();
        try w.visitChildren(node);
    }

    /// The container the node being visited is written in.
    fn here(w: *const Walker) ContainerId {
        return w.inside.items[w.inside.items.len - 1];
    }

    fn visitBlock(w: *Walker, statements: []const Node.Index) Index.Error!void {
        try w.scopes.append(w.arena, .empty);
        defer _ = w.scopes.pop();
        for (statements) |statement| {
            try w.visit(statement, false);
            // In scope from the next statement on.
            try w.bind(&w.scopes.items[w.scopes.items.len - 1], statement);
        }
    }

    /// A function with a body: its parameters are in scope in it.
    fn visitFunction(w: *Walker, node: Node.Index) Index.Error!void {
        const tree = w.tree;
        var scope: Scope = .empty;
        var buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, node).?;
        var params = proto.iterate(tree);
        while (params.next()) |param| {
            const name_token = param.name_token orelse continue;
            // None for `anytype`.
            const type_node = param.type_expr orelse continue;
            try scope.put(w.arena, index_zig.identifier(tree, name_token), .{ .parameter = type_node });
        }
        try w.scopes.append(w.arena, scope);
        defer _ = w.scopes.pop();
        try w.visitChildren(node);
    }

    /// Adds `node` to `scope` if it is a `const` or a `var`.
    fn bind(w: *Walker, scope: *Scope, node: Node.Index) Allocator.Error!void {
        const var_decl = w.tree.fullVarDecl(node) orelse return;
        try scope.put(w.arena, index_zig.identifier(w.tree, var_decl.ast.mut_token + 1), .{ .declared = node });
    }

    /// What `name` is in a scope around the node being visited.
    fn lookup(w: *const Walker, name: []const u8) ?Binding {
        var i = w.scopes.items.len;
        while (i > 0) {
            i -= 1;
            if (w.scopes.items[i].get(name)) |found| return found;
        }
        return null;
    }

    /// The `const` with an initializer named `name` in a scope around the
    /// node being visited: a name for what it is initialized to.
    fn constant(w: *const Walker, name: []const u8) ?Node.Index {
        const node = switch (w.lookup(name) orelse return null) {
            .declared => |node| node,
            .parameter, .captured => return null,
        };
        const var_decl = w.tree.fullVarDecl(node).?;
        if (w.tree.tokenTag(var_decl.ast.mut_token) != .keyword_const) return null;
        if (var_decl.ast.init_node == .none) return null;
        return node;
    }

    /// The path the expression `node` is, if every name in it resolves.
    fn pathOf(w: *Walker, node: Node.Index) Index.Error!?Path {
        const tree = w.tree;
        switch (tree.nodeTag(node)) {
            .identifier => {
                const declared = w.constant(index_zig.identifier(tree, tree.nodeMainToken(node))) orelse return null;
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
            .builtin_call_two, .builtin_call_two_comma => return w.importOf(node),
            else => return null,
        }
    }

    /// The path `@import("name")` at `node` starts: a module, or a file of
    /// the project beside this one. Null for another builtin call.
    fn importOf(w: *Walker, node: Node.Index) Index.Error!?Path {
        const tree = w.tree;
        if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@import")) return null;
        var buffer: [2]Node.Index = undefined;
        const params = tree.builtinCallParams(&buffer, node).?;
        if (params.len != 1 or tree.nodeTag(params[0]) != .string_literal) return null;
        const literal = tree.tokenSlice(tree.nodeMainToken(params[0]));
        const name = literal[1 .. literal.len - 1];
        if (std.mem.endsWith(u8, name, ".zig")) return .{ .root = name, .container = try w.world.index.imported(w.file, name) orelse return null };
        return .{ .root = name, .container = try w.world.root(name) orelse return null };
    }

    /// What the `const` declared at `declared` is bound to: its
    /// initializer's path, every name of it bound.
    fn boundTo(w: *Walker, declared: Node.Index) Index.Error!?Path {
        if (w.bindings.get(declared)) |known| return known;
        if (w.depth == max_names) return null;
        w.depth += 1;
        defer w.depth -= 1;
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
        var site: Node.Index = undefined;
        return w.resolvedAt(node, &site);
    }

    /// `resolved`, and into `site` the part of `node` that is the path: a
    /// call when the path is of what it calls.
    fn resolvedAt(w: *Walker, node: Node.Index, site: *Node.Index) Index.Error!?Path {
        var at = node;
        while (true) {
            site.* = at;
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
        const base = w.baseOf(node);
        if (w.tree.nodeTag(base) == .identifier and try w.reportOwn(base)) return;
        var site: Node.Index = undefined;
        const path = try w.resolvedAt(node, &site) orelse return;
        if (try w.reportRemoved(node, site, path)) return;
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

        const item = try w.writtenTo(path, said + 1);
        try w.add(path.tokens[at - path.bound], item, item, deprecation, .exact, try w.rewrite(path, said, site, deprecation));
    }

    /// A finding for `node`, a name declared in this file, when it is
    /// marked deprecated: a project's own, used in the file that declares
    /// it. Says whether there was one.
    fn reportOwn(w: *Walker, node: Node.Index) Index.Error!bool {
        const tree = w.tree;
        const token = tree.nodeMainToken(node);
        const name = index_zig.identifier(tree, token);
        // A parameter or a capture of that name is no declaration.
        if (w.lookup(name)) |binding| if (binding != .declared) return false;
        const found = w.world.index.lookup(w.here(), name) orelse return false;
        const deprecation = try w.world.deprecation(found) orelse return false;
        try w.add(token, name, name, deprecation, .exact, .{ .left = .not_a_rename });
        return true;
    }

    /// The name a path or a call starts at: `oldName` of `oldName()`, `a`
    /// of `a.b.c`.
    fn baseOf(w: *const Walker, node: Node.Index) Node.Index {
        const tree = w.tree;
        var at = node;
        while (true) {
            at = switch (tree.nodeTag(at)) {
                .field_access, .grouped_expression => tree.nodeData(at).node_and_token[0],
                .call, .call_comma, .call_one, .call_one_comma => callee: {
                    var buffer: [1]Node.Index = undefined;
                    break :callee tree.fullCall(&buffer, at).?.ast.fn_expr;
                },
                else => return at,
            };
        }
    }

    /// Whether `node` declares a member of the container around it that
    /// is marked deprecated.
    fn declaresDeprecated(w: *Walker, node: Node.Index) Index.Error!bool {
        const tree = w.tree;
        var buffer: [1]Node.Index = undefined;
        const name_token = if (tree.fullVarDecl(node)) |var_decl|
            var_decl.ast.mut_token + 1
        else if (tree.nodeTag(node) == .fn_decl)
            tree.fullFnProto(&buffer, node).?.name_token orelse return false
        else
            return false;
        if (w.inside.items.len == 0) return false;
        const index = w.world.index;
        const found = index.member(w.here(), index_zig.identifier(tree, name_token)) orelse return false;
        if (index.decl(found).node != node) return false;
        return try w.world.deprecation(found) != null;
    }

    /// A `removed` finding for the path `node` is, if it uses a name this
    /// Zig no longer has: one that resolves to a `@compileError` left in
    /// its place, or the name after what resolves, when the history has it
    /// gone by the release this std is. A name the history never had is a
    /// typo or the file's own, and is not reported. Says whether there was
    /// one.
    fn reportRemoved(w: *Walker, node: Node.Index, site: Node.Index, path: Path) Index.Error!bool {
        return try w.reportGoneAtTarget(path) or try w.reportTombstone(path) or try w.reportGoneByHistory(node, site, path);
    }

    /// With `--zig`, a finding at the first name of `path` that this std
    /// has and the release judged against does not. Says whether there was
    /// one.
    fn reportGoneAtTarget(w: *Walker, path: Path) Index.Error!bool {
        for (path.decls[path.bound..], path.bound..) |id, i| {
            const gone = try w.world.goneAt(id) orelse continue;
            try w.addGone(path.tokens[i - path.bound], try w.writtenTo(path, i + 1), gone, (try w.world.history()).?.table);
            return true;
        }
        return false;
    }

    /// A finding at the first name of `path` that is a `@compileError`
    /// left in its place. Says whether there was one.
    fn reportTombstone(w: *Walker, path: Path) Index.Error!bool {
        for (path.decls[path.bound..], path.bound..) |id, i| {
            const marker = try w.world.tombstone(id) orelse continue;
            const item = try w.writtenTo(path, i + 1);
            try w.addRemoved(path.tokens[i - path.bound], item, try w.tombstoneMessage(item, marker), marker.replacement);
            return true;
        }
        return false;
    }

    /// What a `removed` finding says of `item`, a compile error left in its
    /// place: what `marker` says to use, or why it went.
    fn tombstoneMessage(w: *Walker, item: []const u8, marker: markers.Marker) Allocator.Error![]const u8 {
        if (marker.replacement) |use| return w.arena.print("{s}, use {s}", .{ item, use });
        if (marker.reason) |reason| return w.arena.print("{s}: {s}", .{ item, reason });
        return item;
    }

    /// A finding for the names after what of `path` resolves, up to `node`
    /// from `site`, which this std does not have. They are judged as a path
    /// that resolves is: with `--zig`, as far as the release judged against
    /// has them, a name it keeps as a compile error; then a name after
    /// those that the history has gone; then, with `--zig`, a name it marks
    /// deprecated, as `report` reports one. Says whether there was one.
    fn reportGoneByHistory(w: *Walker, node: Node.Index, site: Node.Index, path: Path) Index.Error!bool {
        const in = path.container orelse return false;
        const names = try w.namesAfter(node, site);
        if (names.len == 0) return false;
        // There, and not reached by a pub path: not the history's to say.
        if (w.world.index.member(in, index_zig.identifier(w.tree, names[0])) != null) return false;
        const past = try w.world.history() orelse return false;
        // Each path up to each name: `std.io`, `std.io.getStdOut`.
        const items = try w.arena.alloc([]const u8, names.len);
        for (items, 1..) |*item, length| item.* = try w.joined(try w.writtenTo(path, path.decls.len), names[0..length]);
        // As far as the release judged against has them, none without
        // `--zig`: up to the longest it holds. The history does not hold a
        // path every release had unmarked (`std.mem`), so one above that is
        // taken to be there too.
        var had = names.len;
        while (had > 0 and w.world.pathAtTarget(items[had - 1]) == null) had -= 1;
        if (try w.reportTombstoneAtTarget(names[0..had], items[0..had])) return true;
        // The longest that the history has gone: `std.io.getStdOut` before
        // `std.io`.
        var length = names.len;
        while (length > had) : (length -= 1) {
            const gone = history.goneBy(past.table, items[length - 1], past.release) orelse continue;
            // At the first name that went: `io` of `std.io.getStdOut`, and
            // `split` of `std.mem.split`, `std.mem` being there still.
            var went = had;
            while (went + 1 < length and history.goneBy(past.table, items[went], past.release) == null) went += 1;
            try w.addGone(names[went], items[length - 1], gone, past.table);
            return true;
        }
        return w.reportDeprecatedAtTarget(names[0..had], items[0..had]);
    }

    /// `base` and the names at `tokens` after it, joined by dots.
    fn joined(w: *Walker, base: []const u8, tokens: []const Ast.TokenIndex) Allocator.Error![]const u8 {
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(w.arena, base);
        for (tokens) |token| try text.print(w.arena, ".{s}", .{index_zig.identifier(w.tree, token)});
        return text.items;
    }

    /// With `--zig`, a finding at the first of `names`, each the last name
    /// of the path in `items` beside it, that the release judged against
    /// keeps as a compile error. Says whether there was one.
    fn reportTombstoneAtTarget(w: *Walker, names: []const Ast.TokenIndex, items: []const []const u8) Allocator.Error!bool {
        for (names, items) |token, item| {
            const marker = w.world.markerAt(w.world.pathAtTarget(item) orelse continue, .tombstone) orelse continue;
            try w.addRemoved(token, item, try w.tombstoneMessage(item, marker), marker.replacement);
            return true;
        }
        return false;
    }

    /// With `--zig`, the finding `report` makes for a path, for `items`,
    /// each up to the name of `names` beside it, which the release judged
    /// against has: at the first it marks deprecated, saying what the last
    /// of them that names a replacement says. Says whether there was one.
    fn reportDeprecatedAtTarget(w: *Walker, names: []const Ast.TokenIndex, items: []const []const u8) Allocator.Error!bool {
        var first: ?usize = null;
        var chosen: ?markers.Marker = null;
        var chosen_at: usize = 0;
        for (items, 0..) |item, i| {
            const marker = w.world.markerAt(w.world.pathAtTarget(item) orelse continue, .deprecated) orelse continue;
            if (first == null) first = i;
            // A replacement is a whole path: the last that names one.
            const replaced = if (chosen) |c| c.replacement != null else false;
            if (marker.replacement != null or !replaced) {
                chosen = marker;
                chosen_at = i;
            }
        }
        const at = first orelse return false;
        const marker = chosen.?;
        const deprecation: World.Deprecation = .{
            .marker = marker,
            .replacement = if (marker.replacement) |text| .{ .text = text, .resolved = .none } else null,
        };
        try w.add(names[at], items[chosen_at], items[chosen_at], deprecation, .exact, .{ .left = .not_read });
        return true;
    }

    /// The names of the field accesses that go on from the path at `site`
    /// to `node`, as far as no call is between: `io` and `getStdOut` of
    /// `std.io.getStdOut().writer()` when `std` is what resolves.
    fn namesAfter(w: *Walker, node: Node.Index, site: Node.Index) Allocator.Error![]const Ast.TokenIndex {
        const tree = w.tree;
        var names: std.ArrayList(Ast.TokenIndex) = .empty;
        var at = node;
        while (at != site) {
            switch (tree.nodeTag(at)) {
                .field_access => {
                    const lhs, const name = tree.nodeData(at).node_and_token;
                    try names.append(w.arena, name);
                    at = lhs;
                },
                .grouped_expression => at = tree.nodeData(at).node_and_token[0],
                .call, .call_comma, .call_one, .call_one_comma => {
                    // What comes after a call is a member of what it returns.
                    names.clearRetainingCapacity();
                    var buffer: [1]Node.Index = undefined;
                    at = tree.fullCall(&buffer, at).?.ast.fn_expr;
                },
                else => return &.{},
            }
        }
        std.mem.reverse(Ast.TokenIndex, names.items);
        return names.items;
    }

    /// The path as written up to its `count`th declaration: `std.mem` of
    /// `std.mem.indexOf` for 1.
    fn writtenTo(w: *Walker, path: Path, count: usize) Allocator.Error![]const u8 {
        var text: std.ArrayList(u8) = .empty;
        // A file of the project: its names, and which file.
        const in_file = std.mem.endsWith(u8, path.root, ".zig");
        if (!in_file) try text.appendSlice(w.arena, path.root);
        for (path.decls[0..count], 0..) |id, i| try text.print(w.arena, "{s}{s}", .{ if (in_file and i == 0) "" else ".", w.world.index.decl(id).name });
        if (in_file and count > 0) try text.print(w.arena, " ({s})", .{w.world.index.fileOf(path.decls[0]).path});
        return text.items;
    }

    /// Appends the `removed` finding for `item`, which the history has
    /// gone as `gone` says, at `token`.
    fn addGone(w: *Walker, token: Ast.TokenIndex, item: []const u8, gone: history.Gone, table: history.Table) Index.Error!void {
        var message: std.ArrayList(u8) = .empty;
        if (gone.release == table.releases.len) {
            // A std newer than the history: it went after the newest.
            try message.print(w.arena, "{s} was removed after {s}", .{ item, table.releases[table.releases.len - 1] });
        } else try message.print(w.arena, "{s} was removed in {s}", .{ item, table.releases[gone.release] });
        if (gone.since) |since| try message.print(w.arena, " (deprecated since {s})", .{table.releases[since]});
        const use: ?[]const u8 = if (gone.use) |u| try w.followed(try w.arena.print("{s}{s}", .{ u, gone.use_rest }), table) else null;
        if (use) |u| {
            try message.print(w.arena, ", use {s}", .{u});
        } else if (gone.reason) |reason| try message.print(w.arena, ": {s}", .{reason});
        try w.addRemoved(token, item, message.items, use);
    }

    /// What to write in place of a name the history says to use `use`
    /// for: `use`, or what took its place in turn, when the history has
    /// it gone too or this std marks it deprecated, a few times over.
    fn followed(w: *Walker, use: []const u8, table: history.Table) Index.Error![]const u8 {
        const past = (try w.world.history()).?;
        var now = use;
        for (0..3) |_| {
            if (!std.mem.startsWith(u8, now, "std.")) return now;
            if (history.goneBy(table, now, past.release)) |gone| {
                now = try w.arena.print("{s}{s}", .{ gone.use orelse return now, gone.use_rest });
                continue;
            }
            const id = try w.resolveText(now) orelse return now;
            const deprecation = try w.world.deprecation(id) orelse return now;
            now = (deprecation.replacement orelse return now).text;
        }
        return now;
    }

    /// The declaration the std path `text` names in this std, if every
    /// name of it resolves.
    fn resolveText(w: *Walker, text: []const u8) Index.Error!?DeclId {
        const root = try w.world.root("std") orelse return null;
        var names: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, text["std.".len..], '.');
        while (it.next()) |name| try names.append(w.arena, name);
        const out = try w.arena.alloc(DeclId, names.items.len);
        if (try w.world.index.resolve(root, names.items, true, out) != names.items.len) return null;
        return out[out.len - 1];
    }

    fn addRemoved(w: *Walker, token: Ast.TokenIndex, item: []const u8, message: []const u8, use: ?[]const u8) Allocator.Error!void {
        try w.out.append(w.arena, .{
            .offset = w.tree.tokenStart(token),
            .kind = .removed,
            .message = message,
            .item = item,
            .replacement = use,
            .confidence = .exact,
            .left = .removed,
        });
    }

    /// The first release the history has marking `item` deprecated, of
    /// the span that reaches the release this std is.
    fn sinceOf(w: *Walker, item: []const u8) Allocator.Error!?[]const u8 {
        const past = try w.world.history() orelse return null;
        const entry = past.table.find(item) orelse return null;
        // A std newer than the history is as its newest release, here.
        const release = @min(past.release, past.table.releases.len - 1);
        for (entry.spans) |span| {
            if (span.first > release or span.last < release) continue;
            // Taken back by this release: not deprecated, so since none.
            if (span.ended) |ended| if (ended <= release) return null;
            return past.table.releases[span.since orelse return null];
        }
        return null;
    }

    /// The second line of a deprecated finding: when std says it goes, and
    /// the overlay's hint where std names no replacement and gives no
    /// reason.
    fn hintOf(w: *Walker, item: []const u8, deprecation: World.Deprecation) Allocator.Error!?[]const u8 {
        // Never beside a rename, which says it all: the overlay holds none
        // there (overlay.zig's tests see to that).
        const said: ?[]const u8 = w.world.hint(item);
        const removal = deprecation.marker.removal orelse return said;
        if (said) |hint| return try w.arena.print("{s}; to be removed {t} {s}", .{ hint, removal.when, removal.version });
        return try w.arena.print("to be removed {t} {s}", .{ removal.when, removal.version });
    }

    /// A finding for the name of the field access `node`, if what is left
    /// of it is a value whose type has that name as a deprecated member.
    fn reportMember(w: *Walker, node: Node.Index) Index.Error!void {
        const tree = w.tree;
        const index = w.world.index;
        const lhs, const name_token = tree.nodeData(node).node_and_token;
        const receiver = try w.typeOf(lhs) orelse return;
        // What the file declares is not std's to mark.
        if (index.sameFile(receiver, w.file)) return;
        const member = w.memberOf(receiver, index_zig.identifier(tree, name_token)) orelse return;
        const deprecation = try w.world.deprecation(member) orelse return;
        const type_path = (try w.world.paths()).paths.get(receiver) orelse return;
        const item = try w.arena.print("{s}.{s}", .{ type_path, index.decl(member).name });
        const said = try w.arena.print("{s} ({s} is a {s})", .{ item, w.sourceOf(lhs), type_path });
        const renamed: Rewrite = if (try w.renamedOn(receiver, member, deprecation)) |name|
            .{ .fix = .{ .start = tree.tokenStart(name_token), .end = tree.tokenStart(name_token) + tree.tokenSlice(name_token).len, .text = name } }
        else
            try w.passedOn(node, member) orelse .{ .left = .inferred };
        try w.add(name_token, item, said, deprecation, .inferred, renamed);
    }

    /// The rewrite of the call of `member` that `node` is what it calls,
    /// when `member` does nothing but call another method of its type with
    /// its parameters (forward.zig), and each argument lands where a value
    /// of its parameter's type is taken: `run.addPrefixedArtifactArg(p, a)`
    /// to `run.addArtifactArg2(a, .{ .prefix = p })`. Left where that
    /// reads the arguments in another order and more than one does more
    /// than be read; null where `member` is no such method.
    fn passedOn(w: *Walker, node: Node.Index, member: DeclId) Index.Error!?Rewrite {
        const called = w.called orelse return null;
        if (called.callee != node) return null;
        const index = w.world.index;
        const d = index.decl(member).*;
        if (d.kind != .function) return null;
        const shape = try forward.shapeOf(w.arena, &index.fileOf(member).tree, d.node) orelse return null;
        const target = index.member(d.container, shape.method.name) orelse return null;
        const t = index.decl(target);
        if (t.kind != .function or !t.is_pub or try w.world.deprecation(target) != null) return null;
        if (!try w.takenAlike(member, target, shape)) return null;
        var buffer: [1]Node.Index = undefined;
        const call = w.tree.fullCall(&buffer, called.call).?;
        const text = switch (try forward.text(w.arena, shape, w.tree, call.ast.params) orelse return null) {
            .text => |written| written,
            .reordered => return .{ .left = .reordered },
        };
        const name_token = w.tree.nodeData(node).node_and_token[1];
        return .{ .fix = .{ .start = w.tree.tokenStart(name_token), .end = w.tree.tokenStart(w.tree.lastToken(called.call)) + 1, .text = text } };
    }

    /// Whether each argument `member` passes on, as `shape` says, lands
    /// where `target` takes a value of the type `member` took it as,
    /// written alike in the same file: a parameter of `target`, or a field
    /// of the struct one of its parameters is. Then the call's argument
    /// coerces there as it did.
    fn takenAlike(w: *Walker, member: DeclId, target: DeclId, shape: forward.Shape) Index.Error!bool {
        const index = w.world.index;
        const t = index.decl(target).*;
        if (!index.sameFile(index.decl(member).container, t.container)) return false;
        const tree = &index.fileOf(target).tree;
        var buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, t.node) orelse return false;
        var params = proto.iterate(tree);
        // What it is called on.
        _ = params.next() orelse return false;
        for (shape.args) |arg| {
            const param = params.next() orelse return false;
            const taken = param.type_expr orelse return false;
            const alike = switch (arg) {
                .param => |at| forward.sameText(tree, taken, shape.types[at]),
                .literal => |fields| try w.fieldsAlike(t.container, taken, fields, shape),
            };
            if (!alike) return false;
        }
        // Every parameter given: one left would want a value of its own.
        return params.next() == null;
    }

    /// Whether each of `fields`, set in a literal of the struct the type
    /// `taken` written in `scope` is, is of the type `shape` says its
    /// parameter was, written alike in that file.
    fn fieldsAlike(w: *Walker, scope: ContainerId, taken: Node.Index, fields: []const forward.Field, shape: forward.Shape) Index.Error!bool {
        const index = w.world.index;
        const options = try index.typeAt(scope, taken) orelse return false;
        if (!index.sameFile(options, scope)) return false;
        for (fields) |field| {
            const found = index.member(options, field.name.name) orelse return false;
            const f = index.decl(found);
            if (f.kind != .field) return false;
            const tree = &index.fileOf(found).tree;
            const field_type = tree.fullContainerField(f.node).?.ast.type_expr.unwrap() orelse return false;
            if (!forward.sameText(tree, field_type, shape.types[field.param])) return false;
        }
        return true;
    }

    /// The name to write for `member` of `receiver`, deprecated as
    /// `deprecation` says, when it is another name for a member of the same
    /// type, `pub const readAlloc = readAllocAll;`, which is not marked: on
    /// a value of that type, the one is the other.
    fn renamedOn(w: *Walker, receiver: ContainerId, member: DeclId, deprecation: World.Deprecation) Index.Error!?[]const u8 {
        const replacement = deprecation.replacement orelse return null;
        if (!replacement.renames) return null;
        const index = w.world.index;
        const target = try index.aliasOf(member) orelse return null;
        const d = index.decl(target);
        if (d.container != receiver or !d.is_pub or try w.world.deprecation(target) != null) return null;
        return d.name;
    }

    /// `node` as the file writes it, without parentheses around it, when
    /// that is short enough to say.
    fn sourceOf(w: *const Walker, node: Node.Index) []const u8 {
        var inner = node;
        while (w.tree.nodeTag(inner) == .grouped_expression) inner = w.tree.nodeData(inner).node_and_token[0];
        const source = w.tree.getNodeSource(inner);
        if (source.len > 40 or std.mem.findScalar(u8, source, '\n') != null) return "it";
        return source;
    }

    /// Appends the finding for `item`, deprecated as `deprecation` says, at
    /// `token`. `said` is `item` as the message names it.
    fn add(w: *Walker, token: Ast.TokenIndex, item: []const u8, said: []const u8, deprecation: World.Deprecation, confidence: Confidence, rewritten: Rewrite) Allocator.Error!void {
        if (w.in_deprecated) return;
        const message = if (deprecation.replacement) |replacement|
            try w.arena.print("{s}, use {s}", .{ said, replacement.text })
        else if (deprecation.marker.reason) |reason|
            try w.arena.print("{s}: {s}", .{ said, reason })
        else
            said;
        try w.out.append(w.arena, .{
            .offset = w.tree.tokenStart(token),
            .kind = .deprecated,
            .message = message,
            .hint = try w.hintOf(item, deprecation),
            .item = item,
            .replacement = if (deprecation.replacement) |replacement| replacement.text else null,
            .removal = deprecation.marker.removal,
            .since = try w.sinceOf(item),
            .confidence = confidence,
            .fix = switch (rewritten) {
                .fix => |fix| fix,
                .left => null,
            },
            .left = switch (rewritten) {
                .fix => null,
                .left => |left| left,
            },
        });
    }

    /// What `--fix` does with a use, or why it does nothing.
    const Rewrite = union(enum) { fix: Finding.Fix, left: Finding.Left };

    /// The rewrite of `path` up to `path.decls[said]`, deprecated as
    /// `deprecation` says, written here. One is made only for a name that
    /// is another declaration's alias: the same value under the new name.
    ///
    /// As much of what the file wrote as is on the way to the new name is
    /// kept: `mem.indexOf` becomes `mem.find` whatever `mem` is a name
    /// for, and `std.fs.path.join` becomes `std.Io.Dir.path.join` from its
    /// `std` on. Where nothing written leads there (`fs.path`, with `fs`
    /// a name for `std.fs`), the whole new path is written if the module's
    /// own name is in scope.
    fn rewrite(w: *Walker, path: Path, said: usize, site: Node.Index, deprecation: World.Deprecation) Index.Error!Rewrite {
        const tree = w.tree;
        const replacement = deprecation.replacement orelse return w.rewriteUnnamed(path, said, site);
        if (!replacement.renames) return w.rewriteOther(path, said, site, replacement);
        const target = replacement.text;
        const said_token = path.tokens[said - path.bound];
        const end = tree.tokenStart(said_token) + tree.tokenSlice(said_token).len;

        // The path each name written leads to, from the last before the
        // deprecated one back to the name the path starts with.
        var written = said - path.bound;
        while (true) {
            const token = if (written > 0) path.tokens[written - 1] else rootToken(tree, path.tokens[0]) orelse importEnd(tree, path) orelse break;
            const full = try w.fullPath(path, path.bound + written);
            if (leads(full, target) and plain(tree, token, said_token)) {
                // The name alone where only the name changes: what is
                // between it and the name before, a line break say, stays.
                if (token + 2 == said_token and target.len > full.len) {
                    return .{ .fix = .{ .start = tree.tokenStart(said_token), .end = end, .text = target[full.len + 1 ..] } };
                }
                return .{ .fix = .{ .start = tree.tokenStart(token) + tree.tokenSlice(token).len, .end = end, .text = target[full.len..] } };
            }
            if (written == 0) break;
            written -= 1;
        }
        return w.unlessLocal(site, try w.rewriteWhole(path, said_token, target) orelse return .{ .left = .no_name_in_scope });
    }

    /// The rewrite of a use whose replacement is another declaration: one
    /// is made only where the call means the same, written another way.
    fn rewriteOther(w: *Walker, path: Path, said: usize, site: Node.Index, replacement: catalog.Replacement) Index.Error!Rewrite {
        // What its own body reads, by the kind of type it is given.
        if (std.mem.eql(u8, try w.fullPath(path, said + 1), "std.meta.fieldNames")) {
            return w.unlessLocal(site, try w.rewriteFieldNames(site) orelse return .{ .left = .kind_unknown });
        }
        const method = replacement.method orelse return .{ .left = .not_a_rename };
        return w.unlessLocal(site, try w.rewriteCall(path, said, site, method) orelse return .{ .left = .not_a_rename });
    }

    /// The rewrite of a use whose doc says what to write but names no
    /// declaration: a call of `std.mem.copyForwards` or `copyBackwards`,
    /// "use @memmove instead", as memmove.zig writes it.
    fn rewriteUnnamed(w: *Walker, path: Path, said: usize, site: Node.Index) Index.Error!Rewrite {
        const full = try w.fullPath(path, said + 1);
        const copies = std.mem.eql(u8, full, "std.mem.copyForwards") or std.mem.eql(u8, full, "std.mem.copyBackwards");
        if (!copies or said + 1 != path.decls.len) return .{ .left = .no_replacement };
        var buffer: [1]Node.Index = undefined;
        const call = w.tree.fullCall(&buffer, site) orelse return .{ .left = .no_replacement };
        if (call.ast.params.len != 3) return .{ .left = .no_replacement };
        const text = try memmove.rewrite(w.arena, w.tree, call) orelse return .{ .left = .read_twice };
        return w.unlessLocal(site, .{
            .start = w.tree.tokenStart(w.tree.firstToken(call.ast.fn_expr)),
            .end = w.tree.tokenStart(w.tree.lastToken(site)) + 1,
            .text = text,
        });
    }

    /// `fix`, which takes out the name `site` starts at, unless that name
    /// is local to the function: a block's `const`, a parameter, a
    /// capture. The use taken out may be its last, and Zig rejects a local
    /// constant nothing uses. One of a container may go unused.
    fn unlessLocal(w: *const Walker, site: Node.Index, fix: Finding.Fix) Rewrite {
        const token = w.tree.firstToken(site);
        if (w.tree.tokenTag(token) != .identifier) return .{ .fix = fix };
        const name = index_zig.identifier(w.tree, token);
        if (w.lookup(name) != null and w.world.index.lookup(w.here(), name) == null) return .{ .left = .local_name };
        return .{ .fix = fix };
    }

    /// The rewrite of `std.meta.fieldNames(T)`, the call at `site`, as what
    /// its own body reads for T's kind: `@typeInfo(T).@"enum".field_names`.
    /// Null when the file does not say what kind T is: a parameter, an
    /// error set, a type from elsewhere.
    fn rewriteFieldNames(w: *Walker, site: Node.Index) Index.Error!?Finding.Fix {
        const tree = w.tree;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, site) orelse return null;
        if (call.ast.params.len != 1) return null;
        const argument = call.ast.params[0];
        const kind = w.world.index.kindOf(try w.typeAt(argument) orelse return null) orelse return null;
        return .{
            .start = tree.tokenStart(tree.firstToken(call.ast.fn_expr)),
            .end = tree.tokenStart(tree.lastToken(site)) + 1,
            .text = try w.arena.print("@typeInfo({s}).@\"{s}\".field_names", .{ tree.getNodeSource(argument), kind }),
        };
    }

    /// The rewrite of all of a path up to `said_token` as `target`, a
    /// path from its module: one to make if this file has the module in
    /// scope under its own name, and the path starts with a name.
    fn rewriteWhole(w: *Walker, path: Path, said_token: Ast.TokenIndex, target: []const u8) Index.Error!?Finding.Fix {
        const tree = w.tree;
        const root_token = rootToken(tree, path.tokens[0]) orelse return null;
        if (!plain(tree, root_token, said_token)) return null;
        const module = target[0 .. std.mem.findScalar(u8, target, '.') orelse target.len];
        const bound = try w.boundTo(w.constant(module) orelse return null) orelse return null;
        if (bound.decls.len != 0 or !std.mem.eql(u8, bound.root, module)) return null;
        return .{
            .start = tree.tokenStart(root_token),
            .end = tree.tokenStart(said_token) + tree.tokenSlice(said_token).len,
            .text = target,
        };
    }

    /// The rewrite of the call at `site` of a function that passes its
    /// parameters on to the method `method` of its first:
    /// `std.fmt.allocPrint(gpa, f, args)` to `gpa.print(f, args)`. Made
    /// only for a call of the function by the path `path`, whose first
    /// argument can have a method called on it as it is written, with no
    /// parentheses to add: a name, a field, a call, what `.*` or `.?`
    /// gives. It is evaluated once and first either way. What the call
    /// is made of after that argument stays as it is written.
    fn rewriteCall(w: *Walker, path: Path, said: usize, site: Node.Index, method: []const u8) Index.Error!?Finding.Fix {
        const tree = w.tree;
        if (said + 1 != path.decls.len) return null;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, site) orelse return null;
        if (call.ast.params.len == 0) return null;
        const first = call.ast.params[0];
        // A rewrite inside it is made the next time round, in what this
        // one gives.
        if (!takesMethod(tree, first)) return null;
        const start = tree.tokenStart(tree.firstToken(call.ast.fn_expr));
        const text = try w.arena.print("{s}.{s}(", .{ tree.getNodeSource(first), method });
        if (call.ast.params.len == 1) return .{ .start = start, .end = tree.tokenStart(tree.lastToken(site)), .text = text };
        const comma = tree.lastToken(first) + 1;
        if (tree.tokenTag(comma) != .comma) return null;
        // Up to the next argument where it is on the same line.
        var end = tree.tokenStart(comma) + 1;
        while (end < tree.source.len and (tree.source[end] == ' ' or tree.source[end] == '\t')) end += 1;
        return .{ .start = start, .end = end, .text = text };
    }

    /// `path` written out from its module through its first `count`
    /// names.
    fn fullPath(w: *Walker, path: Path, count: usize) Allocator.Error![]const u8 {
        var full: std.ArrayList(u8) = .empty;
        try full.appendSlice(w.arena, path.root);
        for (path.decls[0..count]) |id| try full.print(w.arena, ".{s}", .{w.world.index.decl(id).name});
        return full.items;
    }

    /// The identifier a path starts with, when its first name after that,
    /// `first`, follows it directly: `std` of `std.mem`.
    fn rootToken(tree: *const Ast, first: Ast.TokenIndex) ?Ast.TokenIndex {
        if (first < 2) return null;
        if (tree.tokenTag(first - 1) != .period or tree.tokenTag(first - 2) != .identifier) return null;
        return first - 2;
    }

    /// For a path that starts at `@import(...)` itself, `@import("builtin").os`,
    /// the `)` that ends it: the names after are the path, and the call
    /// stays as written.
    fn importEnd(tree: *const Ast, path: Path) ?Ast.TokenIndex {
        if (path.bound != 0) return null;
        const first = path.tokens[0];
        if (first < 2 or tree.tokenTag(first - 1) != .period or tree.tokenTag(first - 2) != .r_paren) return null;
        return first - 2;
    }

    /// Whether a method can be called on `node` as it is written: it binds
    /// as tightly as the `.` that would follow it.
    fn takesMethod(tree: *const Ast, node: Node.Index) bool {
        var at = node;
        while (true) switch (tree.nodeTag(at)) {
            .identifier, .grouped_expression => return true,
            .field_access, .unwrap_optional => at = tree.nodeData(at).node_and_token[0],
            .deref => at = tree.nodeData(at).node,
            .call, .call_comma, .call_one, .call_one_comma => {
                var buffer: [1]Node.Index = undefined;
                at = tree.fullCall(&buffer, at).?.ast.fn_expr;
            },
            else => return false,
        };
    }

    /// Whether `prefix`, a path, is `path` or what `path` goes through.
    fn leads(prefix: []const u8, path: []const u8) bool {
        if (!std.mem.startsWith(u8, path, prefix)) return false;
        return path.len == prefix.len or path[prefix.len] == '.';
    }

    /// Whether the tokens after `from` up to `to` are names joined by dots
    /// and nothing else: no call's arguments, no parenthesis, that a rewrite
    /// of the span would drop.
    fn plain(tree: *const Ast, from: Ast.TokenIndex, to: Ast.TokenIndex) bool {
        if (to < from or (to - from) % 2 != 0) return false;
        var token = from + 1;
        while (token <= to) : (token += 2) {
            if (tree.tokenTag(token) != .period or tree.tokenTag(token + 1) != .identifier) return false;
        }
        return true;
    }

    /// Checks what in `node` has a result type `node` gives it, the way a
    /// field, an enum tag or a decl literal is written with no path: the
    /// initializer of a declaration with a type, the default of a
    /// container's field with one, the fields of `T{ ... }`,
    /// the elements of `[_]T{ ... }`, the arguments of a call of a function
    /// the index has, the other side of `==` and `!=`, and what is assigned
    /// to a value whose type is known.
    fn checkResults(w: *Walker, node: Node.Index) Index.Error!void {
        const tree = w.tree;
        var call_buffer: [1]Node.Index = undefined;
        if (try w.checkTyped(node)) return;
        if (try w.checkInit(node)) return;
        if (tree.fullCall(&call_buffer, node)) |call| return w.checkArguments(call);
        switch (tree.nodeTag(node)) {
            .equal_equal, .bang_equal => {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                if (try w.typeOf(lhs)) |expected| try w.checkCompared(rhs, expected);
                if (try w.typeOf(rhs)) |expected| try w.checkCompared(lhs, expected);
            },
            // `run.stdio = .zig_test;`
            .assign => {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                if (try w.typeOf(lhs)) |expected| try w.checkResult(rhs, expected, .inferred);
            },
            else => {},
        }
    }

    /// Checks `node` if it is a declaration or a container's field: where
    /// its type is written, its initializer or its default as that type
    /// says (`names: std.StringHashMapUnmanaged(u32) = .{},`). Says whether
    /// it was one.
    fn checkTyped(w: *Walker, node: Node.Index) Index.Error!bool {
        const tree = w.tree;
        // The type, then the value.
        const written: [2]Node.OptionalIndex = if (tree.fullVarDecl(node)) |decl|
            .{ decl.ast.type_node, decl.ast.init_node }
        else if (tree.fullContainerField(node)) |field|
            .{ field.ast.type_expr, field.ast.value_expr }
        else
            return false;
        const expected = try w.typeAt(written[0].unwrap() orelse return true) orelse return true;
        try w.checkResult(written[1].unwrap() orelse return true, expected, .exact);
        return true;
    }

    /// Checks `node` if it is `T{ ... }` or `[_]T{ ... }`, the fields of the
    /// one and the elements of the other as T says. Says whether it was one.
    fn checkInit(w: *Walker, node: Node.Index) Index.Error!bool {
        const tree = w.tree;
        var buffer: [2]Node.Index = undefined;
        if (tree.fullStructInit(&buffer, node)) |init| {
            const expected = try w.typeAt(init.ast.type_expr.unwrap() orelse return true) orelse return true;
            if (init.ast.fields.len == 0) try w.checkDefault(node, expected, .exact);
            try w.checkFields(init.ast.fields, expected, .exact);
            return true;
        }
        const init = tree.fullArrayInit(&buffer, node) orelse return false;
        const array_type = tree.fullArrayType(init.ast.type_expr.unwrap() orelse return true) orelse return true;
        const expected = try w.typeAt(array_type.ast.elem_type) orelse return true;
        for (init.ast.elements) |element| try w.checkResult(element, expected, .exact);
        return true;
    }

    /// Checks `node`, whose result type is `expected`, if it is written
    /// with no type of its own: an enum literal, or `.{ ... }`.
    fn checkResult(w: *Walker, node: Node.Index, expected: ContainerId, confidence: Confidence) Index.Error!void {
        const tree = w.tree;
        // Not std's to mark.
        if (w.world.index.sameFile(expected, w.file)) return;
        var buffer: [2]Node.Index = undefined;
        if (tree.nodeTag(node) == .enum_literal) return w.reportNamed(tree.nodeMainToken(node), expected, confidence, .literal);
        const init = tree.fullStructInit(&buffer, node) orelse return;
        // `T{ ... }` is checked as its own type says.
        if (init.ast.type_expr != .none) return;
        if (init.ast.fields.len == 0) try w.checkDefault(node, expected, confidence);
        try w.checkFields(init.ast.fields, expected, confidence);
    }

    /// A finding for `node`, `T{}` or `.{}` of type `expected`, when the
    /// overlay says default initialization of it is deprecated.
    fn checkDefault(w: *Walker, node: Node.Index, expected: ContainerId, confidence: Confidence) Index.Error!void {
        if (w.in_deprecated) return;
        const usage = try w.world.usageOf(expected) orelse return;
        try w.out.append(w.arena, .{
            .offset = w.tree.tokenStart(w.tree.firstToken(node)),
            .kind = .deprecated,
            .message = try w.arena.print("{s}: default initialization is deprecated, use {s}", .{ usage.path, usage.use }),
            .item = usage.path,
            .replacement = usage.use,
            .confidence = confidence,
            .left = .not_a_rename,
        });
    }

    /// Checks `node`, compared with a value of type `expected`, if it is an
    /// enum literal. There it has to be a tag: a declaration std marks
    /// deprecated, the old name of one (`.Debug` of `std.lang.Optimize`),
    /// does not compile.
    fn checkCompared(w: *Walker, node: Node.Index, expected: ContainerId) Index.Error!void {
        const tree = w.tree;
        const index = w.world.index;
        if (tree.nodeTag(node) != .enum_literal or index.sameFile(expected, w.file)) return;
        const token = tree.nodeMainToken(node);
        const name = index_zig.identifier(tree, token);
        const member = w.memberOf(expected, name) orelse return;
        if (index.decl(member).kind == .field) return w.reportNamed(token, expected, .inferred, .literal);
        _ = try w.world.deprecation(member) orelse return;
        const type_path = (try w.world.paths()).paths.get(expected) orelse return;
        const item = try w.arena.print("{s}.{s}", .{ type_path, name });
        const literal = try w.literalOf(member);
        const message = if (literal) |tag|
            try w.arena.print("{s} is a declaration, and a comparison takes a tag: use {s}", .{ item, tag })
        else
            try w.arena.print("{s} is a declaration, and a comparison takes a tag", .{item});
        try w.addRemoved(token, item, message, literal);
    }

    /// Checks the field names of a struct initializer of type `expected`,
    /// and each value as that field's type says.
    fn checkFields(w: *Walker, fields: []const Node.Index, expected: ContainerId, confidence: Confidence) Index.Error!void {
        const tree = w.tree;
        const index = w.world.index;
        if (index.sameFile(expected, w.file)) return;
        for (fields) |value| {
            // `.name = value`: the name is two tokens before the value.
            const name_token = tree.firstToken(value) - 2;
            try w.reportNamed(name_token, expected, confidence, .field);
            const member = w.memberOf(expected, index_zig.identifier(tree, name_token)) orelse continue;
            if (index.decl(member).kind != .field) continue;
            try w.checkResult(value, try index.typeOf(member) orelse continue, confidence);
        }
    }

    /// Checks the arguments of `call` as the parameters of what it calls
    /// say, when the index has the function: `b.addExecutable(.{ ... })`
    /// reaches `ExecutableOptions`. A parameter that is `anytype` says
    /// nothing.
    fn checkArguments(w: *Walker, call: Ast.full.Call) Index.Error!void {
        const index = w.world.index;
        const function = try w.callee(call.ast.fn_expr) orelse return;
        const decl = index.decl(function);
        const tree = &index.fileOf(function).tree;
        var buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, decl.node) orelse return;
        // A method called on a value: the value is the first parameter.
        var skip: usize = @intFromBool(w.tree.nodeTag(call.ast.fn_expr) == .field_access and
            try w.typeOf(w.tree.nodeData(call.ast.fn_expr).node_and_token[0]) != null);
        var params = proto.iterate(tree);
        var at: usize = 0;
        while (params.next()) |param| {
            if (skip > 0) {
                skip -= 1;
                continue;
            }
            if (at == call.ast.params.len) break;
            const arg = call.ast.params[at];
            at += 1;
            const expected = try index.typeAt(decl.container, param.type_expr orelse continue) orelse continue;
            try w.checkResult(arg, expected, .inferred);
        }
    }

    /// A finding for the name at `token`, a member of `expected` written
    /// with no path, as a literal or a field name, if it is deprecated.
    fn reportNamed(w: *Walker, token: Ast.TokenIndex, expected: ContainerId, confidence: Confidence, how: enum { literal, field }) Index.Error!void {
        const index = w.world.index;
        const name = index_zig.identifier(w.tree, token);
        const member = w.memberOf(expected, name) orelse return;
        // A field name names a field; a literal, a tag or a declaration.
        if (how == .field and index.decl(member).kind != .field) return;
        var deprecation = try w.world.deprecation(member) orelse return;
        const type_path = (try w.world.paths()).paths.get(expected) orelse return;
        const item = try w.arena.print("{s}.{s}", .{ type_path, name });
        // `pub const ReleaseSafe: @This() = .safe;`: what it is, written as
        // it is to be.
        const literal = try w.literalOf(member);
        if (deprecation.replacement == null) {
            if (literal) |text| deprecation.replacement = .{ .text = text, .resolved = .none };
        }
        // A field name is no literal: written as it is.
        const rewritten: Rewrite = if (how == .literal) w.literalRewrite(token, literal) else .{ .left = .inferred };
        try w.add(token, item, item, deprecation, confidence, rewritten);
    }

    /// The flags whose value std.Build and the compiler read as an
    /// optimize mode, with std.lang.Optimize.fromString.
    const optimize_flags = [_][]const u8{ "-Doptimize=", "-O" };

    /// A finding for the string literal `node` when all it holds is a flag
    /// naming an optimize mode by a declaration std marks deprecated:
    /// `"-OReleaseSafe"`, `"-Doptimize=ReleaseFast"`. fromString, which
    /// reads those names, is deprecated with them. The literal alone: a
    /// name with nothing around it, `"ReleaseSafe"`, could be anything.
    fn reportFlag(w: *Walker, node: Node.Index) Index.Error!void {
        const token = w.tree.nodeMainToken(node);
        const literal = w.tree.tokenSlice(token);
        if (literal.len < 2 or literal[0] != '"') return;
        const content = literal[1 .. literal.len - 1];
        const flag = for (optimize_flags) |flag| {
            if (std.mem.startsWith(u8, content, flag)) break flag;
        } else return;
        const name = content[flag.len..];
        if (name.len == 0) return;
        for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return;
        const item = try w.arena.print("std.lang.Optimize.{s}", .{name});
        const member = try overlay.resolve(w.world, item) orelse return;
        var deprecation = try w.world.deprecation(member) orelse return;
        // `pub const ReleaseSafe: @This() = .safe;`: the mode's own name.
        const tag = (try w.literalOf(member) orelse return)[1..];
        deprecation.replacement = .{ .text = try w.arena.print("\"{s}{s}\"", .{ flag, tag }), .resolved = .none };
        const said = try w.arena.print("{s} in {s}", .{ item, literal });
        const start = w.tree.tokenStart(token) + 1 + flag.len;
        try w.add(token, item, said, deprecation, .exact, .{ .fix = .{ .start = start, .end = start + name.len, .text = tag } });
    }

    /// The rewrite of the name at `token`, written as a literal, to the
    /// enum literal its declaration is initialized to: `.ReleaseSafe` to
    /// `.safe`. Where it compiles, the result is of the declaration's own
    /// type, so the tag is the same value.
    fn literalRewrite(w: *const Walker, token: Ast.TokenIndex, literal: ?[]const u8) Rewrite {
        const text = literal orelse return .{ .left = .inferred };
        const start = w.tree.tokenStart(token);
        return .{ .fix = .{ .start = start, .end = start + w.tree.tokenSlice(token).len, .text = text[1..] } };
    }

    /// The enum literal a declaration is initialized to, as written:
    /// `.safe`. Null for another initializer.
    fn literalOf(w: *Walker, id: DeclId) Allocator.Error!?[]const u8 {
        const index = w.world.index;
        const decl = index.decl(id);
        if (decl.kind != .constant) return null;
        const tree = &index.fileOf(id).tree;
        const init_node = (tree.fullVarDecl(decl.node) orelse return null).ast.init_node.unwrap() orelse return null;
        if (tree.nodeTag(init_node) != .enum_literal) return null;
        return try w.arena.print(".{s}", .{tree.tokenSlice(tree.nodeMainToken(init_node))});
    }

    /// The member `name` of `in` that code in the file being checked can
    /// use: a pub one, or any of the file's own.
    fn memberOf(w: *const Walker, in: ContainerId, name: []const u8) ?DeclId {
        const index = w.world.index;
        const member = index.member(in, name) orelse return null;
        if (!index.decl(member).is_pub and !index.sameFile(in, w.file)) return null;
        return member;
    }

    /// The container that is the type of the value the expression `node`
    /// is, pointers, optionals and error unions aside. Null when the file
    /// does not say.
    fn typeOf(w: *Walker, node: Node.Index) Index.Error!?ContainerId {
        if (w.types.get(node)) |known| return known;
        if (w.depth == max_names) return null;
        w.depth += 1;
        defer w.depth -= 1;
        try w.types.put(w.arena, node, null);
        const read = try w.typeRead(node);
        try w.types.put(w.arena, node, read);
        return read;
    }

    fn typeRead(w: *Walker, node: Node.Index) Index.Error!?ContainerId {
        const tree = w.tree;
        var buffer: [2]Node.Index = undefined;
        if (tree.fullStructInit(&buffer, node)) |init| {
            // `T{ ... }`; `.{ ... }` says nothing.
            return w.typeAt(init.ast.type_expr.unwrap() orelse return null);
        }
        switch (tree.nodeTag(node)) {
            .identifier => return w.typeOfName(index_zig.identifier(tree, tree.nodeMainToken(node))),
            .field_access => return w.typeOfAccess(node),
            .call, .call_comma, .call_one, .call_one_comma => {
                var call_buffer: [1]Node.Index = undefined;
                const called = try w.callee(tree.fullCall(&call_buffer, node).?.ast.fn_expr) orelse return null;
                return w.world.index.typeOf(called);
            },
            .builtin_call_two, .builtin_call_two_comma => {
                if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@as")) return null;
                const params = tree.builtinCallParams(&buffer, node).?;
                if (params.len != 2) return null;
                return w.typeAt(params[0]);
            },
            // What these take off is not kept: see `index_zig.peel`.
            .deref, .@"try", .address_of => return w.typeOf(tree.nodeData(node).node),
            .unwrap_optional, .grouped_expression => return w.typeOf(tree.nodeData(node).node_and_token[0]),
            .@"catch", .@"orelse" => return w.typeOf(tree.nodeData(node).node_and_node[0]),
            else => return null,
        }
    }

    /// The type of what `name` is: a parameter's, an annotation, or the
    /// initializer's.
    fn typeOfName(w: *Walker, name: []const u8) Index.Error!?ContainerId {
        switch (w.lookup(name) orelse return null) {
            .parameter => |type_node| return w.typeAt(type_node),
            .captured => |condition| return w.typeOf(condition),
            .declared => |node| {
                const var_decl = w.tree.fullVarDecl(node).?;
                if (var_decl.ast.type_node.unwrap()) |type_node| return w.typeAt(type_node);
                return w.typeOf(var_decl.ast.init_node.unwrap() orelse return null);
            },
        }
    }

    /// The type of `value.field`, or of a value a namespace declares with
    /// its type: `std.heap.page_allocator`.
    fn typeOfAccess(w: *Walker, node: Node.Index) Index.Error!?ContainerId {
        const tree = w.tree;
        const index = w.world.index;
        const lhs, const name_token = tree.nodeData(node).node_and_token;
        if (try w.typeOf(lhs)) |receiver| {
            const member = w.memberOf(receiver, index_zig.identifier(tree, name_token)) orelse return null;
            if (index.decl(member).kind != .field) return null;
            return index.typeOf(member);
        }
        const path = try w.pathOf(node) orelse return null;
        if (path.decls.len == 0) return null;
        const last = path.decls[path.decls.len - 1];
        return switch (index.decl(last).kind) {
            .constant, .variable => index.typeOf(last),
            .function, .field => null,
        };
    }

    /// The container the type expression `node` is, pointers, optionals
    /// and error unions aside.
    fn typeAt(w: *Walker, node: Node.Index) Index.Error!?ContainerId {
        const inner = index_zig.peel(w.tree, node) orelse return null;
        // A path from a module, through the names in scope here.
        if (try w.pathOf(inner)) |path| return path.container;
        // `Self`, `@This()`, a struct of the file's own.
        return w.world.index.typeAt(w.here(), inner);
    }

    /// The function the expression `node`, what a call calls, is: a method
    /// of a value, a path from a module, or a function of the file's own.
    fn callee(w: *Walker, node: Node.Index) Index.Error!?DeclId {
        const index = w.world.index;
        var at = try w.calledName(node) orelse return null;
        // `pub const indexOf = find;`
        for (0..8) |_| {
            if (index.decl(at).kind == .function) return at;
            at = try index.aliasOf(at) orelse return null;
        }
        return null;
    }

    /// The declaration the expression `node`, what a call calls, names.
    fn calledName(w: *Walker, node: Node.Index) Index.Error!?DeclId {
        const tree = w.tree;
        if (tree.nodeTag(node) == .field_access) {
            const lhs, const name_token = tree.nodeData(node).node_and_token;
            if (try w.typeOf(lhs)) |receiver| return w.memberOf(receiver, index_zig.identifier(tree, name_token));
        }
        if (try w.pathOf(node)) |path| {
            if (path.decls.len == 0) return null;
            return path.decls[path.decls.len - 1];
        }
        if (tree.nodeTag(node) != .identifier) return null;
        return w.world.index.lookup(w.here(), index_zig.identifier(tree, tree.nodeMainToken(node)));
    }
};
