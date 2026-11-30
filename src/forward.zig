//! `--fix` for a deprecated method that does nothing but call another
//! method of the value it is called on with its other parameters, some
//! of them as the fields of a struct literal. std.Build.Step.Run has
//! thirteen in Zig 0.17.1:
//!
//!     pub fn addPrefixedArtifactArg(run: *Run, prefix: []const u8, artifact: *Step.Compile) void {
//!         run.addArtifactArg2(artifact, .{ .prefix = prefix });
//!     }
//!
//! so `run.addPrefixedArtifactArg("--bin=", exe)` is
//! `run.addArtifactArg2(exe, .{ .prefix = "--bin=" })`: the body, each
//! parameter's name replaced by what the call passes for it. The shape
//! is read here. That each argument lands where a value of its
//! parameter's type is taken is for the index to say (deprecated.zig).

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const identifier = @import("index.zig").identifier;
const steady = @import("memmove.zig").steady;

/// What the body of a method that passes its parameters on does with
/// them.
pub const Shape = struct {
    /// The method it calls on its first parameter, as named and as
    /// written (`@"..."` kept).
    method: Name,
    /// The type written for each parameter after the first.
    types: []const Node.Index,
    /// What the call passes, in order.
    args: []const Arg,
};

/// A name as the index holds it, and as the source writes it.
pub const Name = struct { name: []const u8, written: []const u8 };

/// An argument of the call a body makes: a parameter as it is, by its
/// place after the first, or a struct literal of them.
pub const Arg = union(enum) {
    param: usize,
    literal: []const Field,
};

/// A field of a struct literal, set to a parameter.
pub const Field = struct { name: Name, param: usize };

/// The shape of the function declared at `decl` in `tree`, when its body
/// is one statement, a call (returned or not) of a method of its first
/// parameter, whose arguments are its other parameters, as they are or
/// as the fields of `.{ ... }` literals, each once.
pub fn shapeOf(arena: Allocator, tree: *const Ast, decl: Node.Index) Allocator.Error!?Shape {
    const proto_node, const value = soleCall(tree, decl) orelse return null;
    var call_buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&call_buffer, value).?;
    if (tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
    const receiver, const method_token = tree.nodeData(call.ast.fn_expr).node_and_token;
    const params = try paramsOf(arena, tree, proto_node, receiver) orelse return null;
    var uses: Uses = .{ .tree = tree, .names = params.names, .used = try arena.alloc(bool, params.names.len) };
    @memset(uses.used, false);
    const args = try arena.alloc(Arg, call.ast.params.len);
    for (call.ast.params, args) |passed, *arg| arg.* = try uses.argOf(arena, passed) orelse return null;
    for (uses.used) |was| if (!was) return null;
    return .{ .method = nameOf(tree, method_token), .types = params.types, .args = args };
}

/// The prototype of the function declared at `decl` and the call its body
/// is, returned or not, when that is all its body is.
fn soleCall(tree: *const Ast, decl: Node.Index) ?struct { Node.Index, Node.Index } {
    if (tree.nodeTag(decl) != .fn_decl) return null;
    const proto_node, const body = tree.nodeData(decl).node_and_node;
    var block_buffer: [2]Node.Index = undefined;
    const statements = tree.blockStatements(&block_buffer, body) orelse return null;
    if (statements.len != 1) return null;
    const value = if (tree.nodeTag(statements[0]) == .@"return")
        tree.nodeData(statements[0]).opt_node.unwrap() orelse return null
    else
        statements[0];
    var call_buffer: [1]Node.Index = undefined;
    _ = tree.fullCall(&call_buffer, value) orelse return null;
    return .{ proto_node, value };
}

/// The names and types of the parameters after the first, when the first
/// is `receiver`, what the body's call is on.
fn paramsOf(arena: Allocator, tree: *const Ast, proto_node: Node.Index, receiver: Node.Index) Allocator.Error!?struct { names: []const []const u8, types: []const Node.Index } {
    var proto_buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&proto_buffer, proto_node).?;
    var params = proto.iterate(tree);
    const first = params.next() orelse return null;
    if (!isName(tree, receiver, identifier(tree, first.name_token orelse return null))) return null;
    var names: std.ArrayList([]const u8) = .empty;
    var types: std.ArrayList(Node.Index) = .empty;
    while (params.next()) |param| {
        try names.append(arena, identifier(tree, param.name_token orelse return null));
        try types.append(arena, param.type_expr orelse return null);
    }
    return .{ .names = names.items, .types = types.items };
}

/// The parameters a body's call has used, each to be used once.
const Uses = struct {
    tree: *const Ast,
    names: []const []const u8,
    used: []bool,

    /// The parameter `node` is, if it is one not used before.
    fn take(uses: *Uses, node: Node.Index) ?usize {
        const at = paramOf(uses.tree, node, uses.names) orelse return null;
        if (uses.used[at]) return null;
        uses.used[at] = true;
        return at;
    }

    /// What the argument `node` passes: a parameter, or a struct literal
    /// of them.
    fn argOf(uses: *Uses, arena: Allocator, node: Node.Index) Allocator.Error!?Arg {
        if (paramOf(uses.tree, node, uses.names) != null) return .{ .param = uses.take(node) orelse return null };
        var init_buffer: [2]Node.Index = undefined;
        const init = uses.tree.fullStructInit(&init_buffer, node) orelse return null;
        if (init.ast.type_expr != .none) return null;
        const fields = try arena.alloc(Field, init.ast.fields.len);
        for (init.ast.fields, fields) |value, *field| {
            // `.name = value`: the name is two tokens before the value.
            field.* = .{ .name = nameOf(uses.tree, uses.tree.firstToken(value) - 2), .param = uses.take(value) orelse return null };
        }
        return .{ .literal = fields };
    }
};

/// What `text` gives: what to write, or that it would read the arguments
/// in another order and more than one of them does more than be read.
pub const Written = union(enum) { text: []const u8, reordered };

/// What to write for a call of the method `shape` is the body of, from
/// the method's name through the call's `)`, `passed` its arguments in
/// `tree`: `addArtifactArg2(exe, .{ .prefix = "--bin=" })`. Null when the
/// call passes another number: it is no call of that method.
pub fn text(arena: Allocator, shape: Shape, tree: *const Ast, passed: []const Node.Index) Allocator.Error!?Written {
    if (passed.len != shape.types.len) return null;
    var out: std.ArrayList(u8) = .empty;
    var order: std.ArrayList(usize) = .empty;
    try out.appendSlice(arena, shape.method.written);
    try out.append(arena, '(');
    for (shape.args, 0..) |arg, i| {
        if (i > 0) try out.appendSlice(arena, ", ");
        switch (arg) {
            .param => |at| {
                try out.appendSlice(arena, tree.getNodeSource(passed[at]));
                try order.append(arena, at);
            },
            .literal => |fields| {
                if (fields.len == 0) {
                    try out.appendSlice(arena, ".{}");
                    continue;
                }
                try out.appendSlice(arena, ".{ ");
                for (fields, 0..) |field, j| {
                    if (j > 0) try out.appendSlice(arena, ", ");
                    try out.append(arena, '.');
                    try out.appendSlice(arena, field.name.written);
                    try out.appendSlice(arena, " = ");
                    try out.appendSlice(arena, tree.getNodeSource(passed[field.param]));
                    try order.append(arena, field.param);
                }
                try out.appendSlice(arena, " }");
            },
        }
    }
    try out.append(arena, ')');
    // Read in another order, at most one may do more than be read.
    if (!std.sort.isSorted(usize, order.items, {}, std.sort.asc(usize))) {
        var busy: usize = 0;
        for (passed) |arg| busy += @intFromBool(!steady(tree, arg));
        if (busy > 1) return .reordered;
    }
    return .{ .text = out.items };
}

/// Which of `names` the expression `node` is, if it is one of them.
fn paramOf(tree: *const Ast, node: Node.Index, names: []const []const u8) ?usize {
    if (tree.nodeTag(node) != .identifier) return null;
    const name = identifier(tree, tree.nodeMainToken(node));
    for (names, 0..) |candidate, i| {
        if (std.mem.eql(u8, candidate, name)) return i;
    }
    return null;
}

/// Whether the expressions `a` and `b` of `tree` are written alike.
pub fn sameText(tree: *const Ast, a: Node.Index, b: Node.Index) bool {
    return std.mem.eql(u8, tree.getNodeSource(a), tree.getNodeSource(b));
}

fn isName(tree: *const Ast, node: Node.Index, name: []const u8) bool {
    return tree.nodeTag(node) == .identifier and std.mem.eql(u8, identifier(tree, tree.nodeMainToken(node)), name);
}

fn nameOf(tree: *const Ast, token: Ast.TokenIndex) Name {
    return .{ .name = identifier(tree, token), .written = tree.tokenSlice(token) };
}

/// The rewrite of the one call in `site`, `f(...)`, of the first function
/// declared in `std_source`: `"reordered"` where it would read the
/// arguments in another order.
fn rewritten(arena: Allocator, std_source: [:0]const u8, site: [:0]const u8) !?[]const u8 {
    var own = try Ast.parse(arena, std_source, .{});
    const decl = own.rootDecls()[0];
    const shape = try shapeOf(arena, &own, decl) orelse return null;
    var at = try Ast.parse(arena, site, .{});
    // `const x = f(...);`
    const init_node = at.fullVarDecl(at.rootDecls()[0]).?.ast.init_node.unwrap().?;
    var buffer: [1]Node.Index = undefined;
    const call = at.fullCall(&buffer, init_node).?;
    return switch (try text(arena, shape, &at, call.ast.params) orelse return null) {
        .text => |written| written,
        .reordered => "reordered",
    };
}

test "the body, each parameter's name replaced by what the call passes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plain = "fn addArtifactArg(run: *Run, artifact: *Compile) void {\n    run.addArtifactArg2(artifact, .{});\n}\n";
    try std.testing.expectEqualStrings("addArtifactArg2(exe, .{})", (try rewritten(arena, plain, "const x = f(exe);")).?);
    const returned = "fn addOutputFileArg(run: *Run, sub_path: []const u8) LazyPath {\n    return run.addOutputFileArg2(sub_path, .{});\n}\n";
    try std.testing.expectEqualStrings("addOutputFileArg2(\"out.txt\", .{})", (try rewritten(arena, returned, "const x = f(\"out.txt\");")).?);
    const prefixed = "fn addPrefixedArtifactArg(run: *Run, prefix: []const u8, artifact: *Compile) void {\n    run.addArtifactArg2(artifact, .{ .prefix = prefix });\n}\n";
    try std.testing.expectEqualStrings("addArtifactArg2(exe, .{ .prefix = \"--bin=\" })", (try rewritten(arena, prefixed, "const x = f(\"--bin=\", exe);")).?);
    const decorated = "fn addDecoratedDirectoryArg(run: *Run, prefix: []const u8, dir: LazyPath, suffix: []const u8) void {\n    run.addDirectoryArg2(dir, .{ .prefix = prefix, .suffix = suffix });\n}\n";
    try std.testing.expectEqualStrings("addDirectoryArg2(b.path(\"d\"), .{ .prefix = \"-I\", .suffix = \"/\" })", (try rewritten(arena, decorated, "const x = f(\"-I\", b.path(\"d\"), \"/\");")).?);
    // A method that only passes its parameters on, in their order.
    const renamed = "fn old(self: *T, a: u8, b: u8) u8 {\n    return self.new(a, b);\n}\n";
    try std.testing.expectEqualStrings("new(next(), other())", (try rewritten(arena, renamed, "const x = f(next(), other());")).?);
    // Names written with @"...", kept as written.
    const quoted = "fn old(self: *T, @\"type\": u8) void {\n    self.@\"new\"(.{ .@\"type\" = @\"type\" });\n}\n";
    try std.testing.expectEqualStrings("@\"new\"(.{ .@\"type\" = 4 })", (try rewritten(arena, quoted, "const x = f(4);")).?);
}

test "the arguments read in another order only where one at most does more than be read" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const prefixed = "fn addPrefixedArtifactArg(run: *Run, prefix: []const u8, artifact: *Compile) void {\n    run.addArtifactArg2(artifact, .{ .prefix = prefix });\n}\n";
    try std.testing.expect(try rewritten(arena, prefixed, "const x = f(p, exe());") != null);
    try std.testing.expectEqualStrings("reordered", (try rewritten(arena, prefixed, "const x = f(p(), exe());")).?);
    // The wrong number of arguments: not this function's call.
    try std.testing.expectEqual(null, try rewritten(arena, prefixed, "const x = f(exe);"));
}

test "a body that does more than pass its parameters on has no shape" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bodies = [_][:0]const u8{
        // A parameter not passed, or passed twice.
        "fn f(self: *T, a: u8, b: u8) void {\n    self.g(a);\n}\n",
        "fn f(self: *T, a: u8) void {\n    self.g(a, a);\n}\n",
        "fn f(self: *T, a: u8) void {\n    self.g(a, .{ .x = a });\n}\n",
        // Another value than a parameter, in the call or in a field.
        "fn f(self: *T, a: u8) void {\n    self.g(a + 1);\n}\n",
        "fn f(self: *T, a: u8) void {\n    self.g(.{ .x = a, .y = true });\n}\n",
        // A typed literal, a call on another value, two statements.
        "fn f(self: *T, a: u8) void {\n    self.g(Options{ .x = a });\n}\n",
        "fn f(self: *T, other: *T, a: u8) void {\n    other.g(a);\n}\n",
        "fn f(self: *T, a: u8) void {\n    self.g(a);\n    self.h();\n}\n",
        // A function by path, which forwardsTo already reads.
        "fn f(a: u8) void {\n    g(a);\n}\n",
        // anytype: no type to hold the argument to.
        "fn f(self: *T, a: anytype) void {\n    self.g(a);\n}\n",
    };
    for (bodies) |body| {
        var tree = try Ast.parse(arena, body, .{});
        if (try shapeOf(arena, &tree, tree.rootDecls()[0]) != null) {
            std.debug.print("a shape for: {s}\n", .{body});
            return error.TestUnexpectedResult;
        }
    }
}
