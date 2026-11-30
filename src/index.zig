//! Every declaration reachable from a root file, such as `std/std.zig`,
//! found from syntax alone: its name, what kind it is, its doc comment, and
//! what it leads to. `resolve` answers the question the rules ask: given
//! `std.mem.indexOf`, which declaration is each name?
//!
//! A file is read and parsed the first time a path reaches it, and a
//! container's members are listed the first time it is asked for one, so a
//! run pays for the part of std its paths touch.
//!
//! What a declaration leads to is read from its initializer:
//!
//! - `@import("x.zig")`: that file, a struct.
//! - `struct { ... }`, `union`, `enum`, `opaque`: that container.
//! - a name or a path (`find`, `array_list.Aligned`): what that leads to.
//!   Such a declaration is an alias.
//! - a function that returns `type`: the container it returns, so
//!   `ArrayList(u8)`'s members are found through `ArrayList`.
//!
//! Anything else (an `if`, a `switch`, a call of an ordinary function)
//! leads nowhere, and a path stops resolving there: unknown, never guessed.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const mend = @import("mend.zig");

/// A file of the index, by the order it was read in.
pub const FileId = enum(u32) { _ };
/// A container of the index: a file's root, or one written in it.
pub const ContainerId = enum(u32) { _ };
/// A declaration of the index: a member of one of its containers.
pub const DeclId = enum(u32) { _ };

/// `Ast` offsets are 32-bit.
const max_source_bytes = std.math.maxInt(u32);

/// How far an alias is followed to another: `a = b`, `b = c` and so on.
/// std's longest chain is a handful; a cycle stops here.
const max_depth = 32;

/// Where the files come from.
pub const Source = union(enum) {
    /// Paths are relative to this directory.
    dir: struct { io: Io, dir: Io.Dir },
    /// For tests: the files, by path.
    memory: []const MemoryFile,

    /// A file of a memory source: its path and its text.
    pub const MemoryFile = struct { path: []const u8, text: [:0]const u8 };
};

/// What a declaration declares.
pub const Kind = enum {
    constant,
    variable,
    function,
    /// A struct or union field, or an enum tag.
    field,
};

/// A declaration, as its container lists it.
pub const Decl = struct {
    /// Without `@"..."` around it.
    name: []const u8,
    kind: Kind,
    /// A field is as visible as its container.
    is_pub: bool,
    container: ContainerId,
    /// The variable declaration, function declaration or prototype, or
    /// container field.
    node: Node.Index,
    name_token: Ast.TokenIndex,
    first_token: Ast.TokenIndex,
};

/// A struct, union, enum or opaque, or a file's root, and its members.
pub const Container = struct {
    file: FileId,
    /// `.root` for a file.
    node: Node.Index,
    /// The container this one is written inside, in the same file: where a
    /// name not declared here is looked for next.
    parent: ?ContainerId,
    members: std.StringHashMapUnmanaged(DeclId),
    /// In source order.
    order: []const DeclId,
};

/// A file read into the index, and its tree.
pub const File = struct {
    /// As asked for: relative to the source's directory.
    path: []const u8,
    tree: Ast,
    root: ContainerId,
    /// A file being checked, not one of the source's: its tree is the
    /// caller's, and the files it imports are not read.
    borrowed: bool = false,
    /// A file of the project: read from `Index.project`, its path from
    /// there, and the files it imports by path read from there too.
    in_project: bool = false,
};

const NodeKey = struct { file: FileId, node: Node.Index };

/// Every declaration the roots reach, read as asked about. Not threadsafe.
pub const Index = struct {
    /// Everything the index holds, until `deinit`.
    arena_state: std.heap.ArenaAllocator,
    source: Source,
    /// Each file, container and declaration is allocated once and never
    /// moves, so a pointer to one, or to a file's tree, stays good while
    /// more are read.
    files: std.ArrayList(*File) = .empty,
    /// A path that could not be read or parsed is here as null.
    by_path: std.StringHashMapUnmanaged(?FileId) = .empty,
    containers: std.ArrayList(*Container) = .empty,
    by_node: std.AutoHashMapUnmanaged(NodeKey, ContainerId) = .empty,
    decls: std.ArrayList(*Decl) = .empty,
    /// What each declaration asked about leads to.
    leads: std.AutoHashMapUnmanaged(DeclId, ?ContainerId) = .empty,
    /// The type of each declaration asked about.
    types: std.AutoHashMapUnmanaged(DeclId, ?ContainerId) = .empty,
    /// The modules a file can import by name: `std`, `builtin`.
    modules: std.StringHashMapUnmanaged(ContainerId) = .empty,
    /// Files that are in no directory, by the path they are given: the
    /// `builtin` module's source, which the compiler writes.
    given: std.StringHashMapUnmanaged([:0]const u8) = .empty,
    /// The std's files that were there and did not parse, mended or not:
    /// what is declared in them is not known. A project's are reported
    /// where they are checked.
    unparsed: usize = 0,
    /// Mend a std file that does not parse as it is with all `mend.zig`
    /// knows, `usingnamespace` too: for the history, which reads every
    /// release's std. Without it, only with what keeps every name.
    tolerant: bool = false,
    /// Where a project's files are read from, by the paths they are checked
    /// by: what a checked file imports by path is read from here. Null
    /// when none is: a checked file's imports are then not followed.
    project: ?struct { io: Io, dir: Io.Dir } = null,
    /// How many std files parsed only once mended, and, with `tolerant`,
    /// the paths of those that did not parse even then.
    mended: usize = 0,
    unreadable: std.ArrayList([]const u8) = .empty,

    /// What reading into the index can fail with.
    pub const Error = Allocator.Error || Io.Cancelable;

    /// An index over `source`, with nothing read yet.
    pub fn init(gpa: Allocator, source: Source) Index {
        return .{ .arena_state = .init(gpa), .source = source };
    }

    /// Frees every file read and all that was learned of them.
    pub fn deinit(index: *Index) void {
        const gpa = index.arena_state.child_allocator;
        for (index.files.items) |f| {
            if (!f.borrowed) f.tree.deinit(gpa);
        }
        index.arena_state.deinit();
        index.* = undefined;
    }

    /// Takes in a file that is being checked, so that what it declares can
    /// be asked about as std's is: its names lead to the modules it
    /// imports, and its own containers have members. `tree` must have no
    /// parse errors, and must stay as it is until `close`. The files it
    /// imports by path are not read: only modules.
    pub fn open(index: *Index, tree: *const Ast) Error!ContainerId {
        const arena = index.arena_state.allocator();
        const id: FileId = @fromBackingInt(@intCast(index.files.items.len));
        const made = try arena.create(File);
        made.* = .{ .path = "<checked>", .tree = tree.*, .root = undefined, .borrowed = true };
        try index.files.append(arena, made);
        made.root = try index.containerAt(id, .root, null);
        return made.root;
    }

    /// `open`, for a file of the project at `path`: what it imports by path
    /// is read from `project`, beside it.
    pub fn openAt(index: *Index, tree: *const Ast, path: []const u8) Error!ContainerId {
        const root = try index.open(tree);
        const made = index.files.items[@backingInt(index.container(root).file)];
        made.path = try index.arena_state.allocator().dupe(u8, path);
        made.in_project = index.project != null;
        return root;
    }

    /// Ends `open`: nothing of the file whose root is `root` may be asked
    /// about after. Its file, containers and declarations stay for the run,
    /// but their names are the tree's and are not to be read: the caller
    /// frees the tree.
    pub fn close(index: *Index, root: ContainerId) void {
        const f = index.files.items[@backingInt(index.container(root).file)];
        std.debug.assert(f.borrowed);
        f.tree = undefined;
    }

    /// The container declared at `node`, written inside `parent`.
    pub fn nested(index: *Index, parent: ContainerId, node: Node.Index) Error!ContainerId {
        return index.containerAt(index.container(parent).file, node, parent);
    }

    /// The text of the file at `path`, read and parsed as any file of the
    /// index is. Null if it is not there, or does not parse.
    pub fn sourceText(index: *Index, path: []const u8) Error!?[]const u8 {
        const id = try index.file(path) orelse return null;
        return index.files.items[@backingInt(id)].tree.source;
    }

    /// Whether `a` and `b` are written in the same file.
    pub fn sameFile(index: *const Index, a: ContainerId, b: ContainerId) bool {
        return index.container(a).file == index.container(b).file;
    }

    /// Makes the file at `path` the module `name`, what `@import(name)`
    /// gives in any file of the index. Null if the file cannot be read or
    /// does not parse.
    pub fn addModule(index: *Index, name: []const u8, path: []const u8) Error!?ContainerId {
        const id = try index.file(path) orelse return null;
        const root = index.files.items[@backingInt(id)].root;
        // Kept, as `@import` will ask by it whatever the caller does with
        // its own.
        const arena = index.arena_state.allocator();
        try index.modules.put(arena, try arena.dupe(u8, name), root);
        return root;
    }

    /// Makes `text` the module `name`, a file in no directory, named
    /// `<name>` where a path is asked for. `text` must outlive the index.
    /// Null if it does not parse.
    pub fn addModuleText(index: *Index, name: []const u8, text: [:0]const u8) Error!?ContainerId {
        const arena = index.arena_state.allocator();
        const path = try arena.print("<{s}>", .{name});
        try index.given.put(arena, path, text);
        return index.addModule(name, path);
    }

    /// Whether `id` is declared in a file that is in no directory.
    pub fn isGiven(index: *const Index, id: DeclId) bool {
        return index.given.contains(index.fileOf(id).path);
    }

    /// The module `@import(name)` gives in any file of the index.
    pub fn module(index: *const Index, name: []const u8) ?ContainerId {
        return index.modules.get(name);
    }

    /// The declaration `id` is.
    pub fn decl(index: *const Index, id: DeclId) *const Decl {
        return index.decls.items[@backingInt(id)];
    }

    /// What kind of container `id` is, as `@typeInfo` names it: `struct`
    /// for a file. Null for an opaque, which has no fields.
    pub fn kindOf(index: *const Index, id: ContainerId) ?[]const u8 {
        const c = index.container(id);
        if (c.node == .root) return "struct";
        const tree = index.treeOf(id);
        var buffer: [2]Node.Index = undefined;
        const full = tree.fullContainerDecl(&buffer, c.node) orelse return null;
        return switch (tree.tokenTag(full.ast.main_token)) {
            .keyword_struct => "struct",
            .keyword_enum => "enum",
            .keyword_union => "union",
            else => null,
        };
    }

    /// The container `id` is.
    pub fn container(index: *const Index, id: ContainerId) *const Container {
        return index.containers.items[@backingInt(id)];
    }

    /// The file `id` is declared in.
    pub fn fileOf(index: *const Index, id: DeclId) *const File {
        return index.files.items[@backingInt(index.container(index.decl(id).container).file)];
    }

    fn treeOf(index: *const Index, id: ContainerId) *const Ast {
        return &index.files.items[@backingInt(index.container(id).file)].tree;
    }

    /// The declaration `name` in `in`, pub or not.
    pub fn member(index: *const Index, in: ContainerId, name: []const u8) ?DeclId {
        return index.container(in).members.get(name);
    }

    /// The declaration `name` as code written in `scope` sees it: declared
    /// there, or in a container around it.
    pub fn lookup(index: *const Index, scope: ContainerId, name: []const u8) ?DeclId {
        var at: ?ContainerId = scope;
        while (at) |c| : (at = index.container(c).parent) {
            if (index.member(c, name)) |found| return found;
        }
        return null;
    }

    /// The declarations `names` name in turn, starting from a member of
    /// `start`, into `out`: as many as resolve. A name resolves when the
    /// one before it leads to a container that declares it, as `pub` when
    /// `pub_only`, which is what code outside the file can reach.
    pub fn resolve(index: *Index, start: ContainerId, names: []const []const u8, pub_only: bool, out: []DeclId) Error!usize {
        std.debug.assert(out.len >= names.len);
        var at = start;
        for (names, 0..) |name, i| {
            const found = index.member(at, name) orelse return i;
            if (pub_only and !index.decl(found).is_pub) return i;
            out[i] = found;
            if (i + 1 == names.len) break;
            at = try index.leadsTo(found) orelse return i + 1;
        }
        return names.len;
    }

    /// The container `id` leads to: the file it imports, the container it
    /// declares or is an alias of, or the one the function returns.
    pub fn leadsTo(index: *Index, id: DeclId) Error!?ContainerId {
        return index.leadsToDepth(id, 0);
    }

    fn leadsToDepth(index: *Index, id: DeclId, depth: usize) Error!?ContainerId {
        if (index.leads.get(id)) |known| return known;
        if (depth > max_depth) return null;
        const arena = index.arena_state.allocator();
        // Null while it is worked out, so a cycle ends.
        try index.leads.put(arena, id, null);
        const d = index.decl(id).*;
        const tree = index.treeOf(d.container);
        const found: ?ContainerId = switch (d.kind) {
            .field => null,
            .constant, .variable => found: {
                const init_node = tree.fullVarDecl(d.node).?.ast.init_node.unwrap() orelse break :found null;
                break :found try index.valueContainer(d.container, init_node, depth + 1);
            },
            .function => try index.returnedContainer(d, depth + 1),
        };
        try index.leads.put(arena, id, found);
        return found;
    }

    /// The container that is the type of `id`, pointers, optionals and
    /// error unions aside, read from the type written for it: a field's
    /// type, a `const`'s or `var`'s annotation, and for a function the type
    /// a call of it returns. Null when none is written, or it is not a
    /// container the index can find: a slice, an `anytype`, a parameter.
    pub fn typeOf(index: *Index, id: DeclId) Error!?ContainerId {
        if (index.types.get(id)) |known| return known;
        // Null while it is worked out, so an alias of itself ends.
        try index.types.put(index.arena_state.allocator(), id, null);
        const found = try index.typeAlong(id);
        try index.types.put(index.arena_state.allocator(), id, found);
        return found;
    }

    /// `typeOf` `id`, along the aliases from it, `pub const mode =
    /// optimize;` being the type of the value it names: as far as
    /// `max_depth` of them, as `leadsTo` goes, so that a generated chain
    /// cannot run the stack out.
    fn typeAlong(index: *Index, id: DeclId) Error!?ContainerId {
        var at = id;
        for (0..max_depth) |_| {
            const d = index.decl(at).*;
            if (writtenType(index.treeOf(d.container), d)) |type_node| return index.typeAt(d.container, type_node);
            const target = try index.aliasOf(at) orelse return null;
            switch (index.decl(target).kind) {
                .constant, .variable => {},
                .function, .field => return null,
            }
            // Known, or being worked out: a cycle.
            if (index.types.get(target)) |known| return known;
            at = target;
        }
        return null;
    }

    /// The container the type expression `node`, written in `scope`, is,
    /// pointers, optionals and error unions aside.
    pub fn typeAt(index: *Index, scope: ContainerId, node: Node.Index) Error!?ContainerId {
        const inner = peel(index.treeOf(scope), node) orelse return null;
        return index.valueContainer(scope, inner, 0);
    }

    /// What a function that only passes its parameters on passes them
    /// to: its body is one `return` of a call whose arguments are its
    /// parameters, each once and in their order. Calling what it calls,
    /// with the same arguments, is calling it.
    pub fn forwardsTo(index: *Index, id: DeclId) Error!?Forward {
        const d = index.decl(id).*;
        if (d.kind != .function) return null;
        const tree = index.treeOf(d.container);
        const passed = passedOn(tree, d.node) orelse return null;
        const callee = passed.callee;
        // `return first.method(second, third);`
        if (passed.skipped == 1) {
            const type_node = passed.first_type orelse return null;
            // A method of the type written, or of what a pointer to it
            // points at: an optional or a slice has none.
            const inner = if (tree.fullPtrType(type_node)) |pointer|
                (if (pointer.size == .one) pointer.ast.child_type else return null)
            else
                type_node;
            const receiver = try index.valueContainer(d.container, inner, 0) orelse return null;
            return .{ .method = .{ .name = identifier(tree, tree.nodeData(callee).node_and_token[1]), .in = receiver } };
        }
        const target = try index.valueDecl(d.container, callee, 0) orelse return null;
        if (target == id) return null;
        return .{ .function = target };
    }

    /// What a function that only passes its parameters on passes them to.
    pub const Forward = union(enum) {
        /// `return other(a, b);`
        function: DeclId,
        /// `return a.method(b);`: the method's name, and the container
        /// of the type `a` is, where it is declared.
        method: struct { name: []const u8, in: ContainerId },
    };

    /// The declaration `id` is another name for, when its initializer is a
    /// name or a path that resolves: `pub const indexOf = find;`.
    pub fn aliasOf(index: *Index, id: DeclId) Error!?DeclId {
        const d = index.decl(id).*;
        if (d.kind != .constant) return null;
        const tree = index.treeOf(d.container);
        const init_node = tree.fullVarDecl(d.node).?.ast.init_node.unwrap() orelse return null;
        return index.valueDecl(d.container, init_node, 1);
    }

    /// The message of `pub const x = @compileError("...");`, as written
    /// between the quotes.
    pub fn tombstone(index: *const Index, id: DeclId) ?[]const u8 {
        const d = index.decl(id);
        if (d.kind != .constant) return null;
        const tree = index.treeOf(d.container);
        const init_node = tree.fullVarDecl(d.node).?.ast.init_node.unwrap() orelse return null;
        var buffer: [2]Node.Index = undefined;
        const params = tree.builtinCallParams(&buffer, init_node) orelse return null;
        if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(init_node)), "@compileError")) return null;
        if (params.len != 1 or tree.nodeTag(params[0]) != .string_literal) return null;
        const literal = tree.tokenSlice(tree.nodeMainToken(params[0]));
        return literal[1 .. literal.len - 1];
    }

    /// The doc comment above `id`, a line of text for each `///` line,
    /// without the slashes and the space after them. Allocated with `gpa`.
    pub fn doc(index: *const Index, gpa: Allocator, id: DeclId) Allocator.Error![]u8 {
        const d = index.decl(id);
        const tree = index.treeOf(d.container);
        const tags = tree.tokens.items(.tag);
        var first = d.first_token;
        while (first > 0 and tags[first - 1] == .doc_comment) first -= 1;
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(gpa);
        for (first..d.first_token) |token| {
            const comment = tree.tokenSlice(@intCast(token))[3..];
            if (text.items.len > 0) try text.append(gpa, '\n');
            try text.appendSlice(gpa, std.mem.trim(u8, comment, " \t\r"));
        }
        return text.toOwnedSlice(gpa);
    }

    /// Whether the doc comment above `id` has `needle`, in any case.
    pub fn docHas(index: *const Index, id: DeclId, needle: []const u8) bool {
        const d = index.decl(id);
        const tree = index.treeOf(d.container);
        const tags = tree.tokens.items(.tag);
        var token = d.first_token;
        while (token > 0 and tags[token - 1] == .doc_comment) {
            token -= 1;
            if (std.ascii.findIgnoreCase(tree.tokenSlice(token), needle) != null) return true;
        }
        return false;
    }

    /// The line `id` is declared on, from 1.
    pub fn line(index: *const Index, id: DeclId) usize {
        const d = index.decl(id);
        return index.treeOf(d.container).tokenLocation(0, d.name_token).line + 1;
    }

    /// The container the expression `node`, written in `scope`, is.
    fn valueContainer(index: *Index, scope: ContainerId, node: Node.Index, depth: usize) Error!?ContainerId {
        if (depth > max_depth) return null;
        const tree = index.treeOf(scope);
        switch (tree.nodeTag(node)) {
            .identifier, .field_access => {
                const named = try index.valueDecl(scope, node, depth) orelse return null;
                return index.leadsToDepth(named, depth + 1);
            },
            .grouped_expression => return index.valueContainer(scope, tree.nodeData(node).node_and_token[0], depth + 1),
            .call, .call_comma, .call_one, .call_one_comma => {
                var buffer: [1]Node.Index = undefined;
                const call = tree.fullCall(&buffer, node).?;
                // A function's container is the one it returns.
                return index.valueContainer(scope, call.ast.fn_expr, depth + 1);
            },
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
                const name = tree.tokenSlice(tree.nodeMainToken(node));
                if (std.mem.eql(u8, name, "@This")) return scope;
                if (!std.mem.eql(u8, name, "@import")) return null;
                var buffer: [2]Node.Index = undefined;
                const params = tree.builtinCallParams(&buffer, node).?;
                if (params.len != 1 or tree.nodeTag(params[0]) != .string_literal) return null;
                const literal = tree.tokenSlice(tree.nodeMainToken(params[0]));
                return index.imported(scope, literal[1 .. literal.len - 1]);
            },
            else => {
                var buffer: [2]Node.Index = undefined;
                if (tree.fullContainerDecl(&buffer, node) == null) return null;
                return try index.containerAt(index.container(scope).file, node, scope);
            },
        }
    }

    /// The declaration the expression `node`, written in `scope`, names:
    /// an identifier, or a path whose every name resolves.
    fn valueDecl(index: *Index, scope: ContainerId, node: Node.Index, depth: usize) Error!?DeclId {
        if (depth > max_depth) return null;
        const tree = index.treeOf(scope);
        switch (tree.nodeTag(node)) {
            .identifier => return index.lookup(scope, identifier(tree, tree.nodeMainToken(node))),
            .field_access => {
                const lhs, const name_token = tree.nodeData(node).node_and_token;
                const in = try index.valueContainer(scope, lhs, depth + 1) orelse return null;
                return index.member(in, identifier(tree, name_token));
            },
            .grouped_expression => return index.valueDecl(scope, tree.nodeData(node).node_and_token[0], depth + 1),
            else => return null,
        }
    }

    /// What `@import(name)` in the file of `scope` gives: a module, or a
    /// file beside it.
    pub fn imported(index: *Index, scope: ContainerId, name: []const u8) Error!?ContainerId {
        if (index.modules.get(name)) |root| return root;
        if (!std.mem.endsWith(u8, name, ".zig")) return null;
        const in = index.files.items[@backingInt(index.container(scope).file)];
        // Its path is not one of the source's, to read a file beside.
        if (in.borrowed and !in.in_project) return null;
        const arena = index.arena_state.allocator();
        const from = in.path;
        const path = try Io.Dir.path.resolveAlloc(arena, &.{ Io.Dir.path.dirname(from) orelse ".", name });
        const id = (if (in.in_project) try index.projectFile(path) else try index.file(path)) orelse return null;
        return index.files.items[@backingInt(id)].root;
    }

    /// The container a function declared `type` returns: the first
    /// `return` in its body whose value is one. A value named by a `const`
    /// declared in the body is read through that.
    fn returnedContainer(index: *Index, d: Decl, depth: usize) Error!?ContainerId {
        const tree = index.treeOf(d.container);
        const body = typeFunctionBody(tree, d.node) orelse return null;
        var block_buffer: [2]Node.Index = undefined;
        const statements = tree.blockStatements(&block_buffer, body) orelse return null;
        for (statements) |statement| {
            if (tree.nodeTag(statement) != .@"return") continue;
            const value = tree.nodeData(statement).opt_node.unwrap() orelse continue;
            if (try index.valueContainer(d.container, value, depth)) |found| return found;
            // `const Self = struct { ... }; return Self;`
            const init_node = localInit(tree, statements, value) orelse continue;
            if (try index.valueContainer(d.container, init_node, depth)) |found| return found;
        }
        return null;
    }

    /// The file at `path`, read and parsed the first time it is asked for.
    /// Null if it cannot be read or does not parse.
    fn file(index: *Index, path: []const u8) Error!?FileId {
        if (index.by_path.get(path)) |known| return known;
        const arena = index.arena_state.allocator();
        const key = try arena.dupe(u8, path);
        try index.by_path.put(arena, key, null);
        const text: [:0]const u8 = if (index.given.get(path)) |given| given else switch (index.source) {
            .memory => |files| for (files) |f| {
                if (std.mem.eql(u8, f.path, path)) break f.text;
            } else return null,
            .dir => |d| try readFrom(arena, d.io, d.dir, path) orelse return null,
        };
        return index.add(key, key, text, false);
    }

    /// The file of the project at `path`, read from `project` and parsed
    /// the first time it is asked for. Null if there is no project, or it
    /// cannot be read or does not parse.
    fn projectFile(index: *Index, path: []const u8) Error!?FileId {
        const project = index.project orelse return null;
        const arena = index.arena_state.allocator();
        // Kept apart from the source's paths: a project may have a std.zig.
        const key = try arena.print("\x00{s}", .{path});
        if (index.by_path.get(key)) |known| return known;
        try index.by_path.put(arena, key, null);
        const text = try readFrom(arena, project.io, project.dir, path) orelse return null;
        return index.add(key, key[1..], text, true);
    }

    fn readFrom(arena: Allocator, io: Io, dir: Io.Dir, path: []const u8) Error!?[:0]const u8 {
        return dir.readFileAllocOptions(io, path, arena, .limited(max_source_bytes), .of(u8), 0) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.Canceled => |e| return e,
            else => return null,
        };
    }

    /// Parses `text`, the file `key` names in `by_path`, and takes it in.
    /// Null if it does not parse.
    fn add(index: *Index, key: []const u8, path: []const u8, text: [:0]const u8, in_project: bool) Error!?FileId {
        const arena = index.arena_state.allocator();
        const gpa = index.arena_state.child_allocator;
        var tree = try Ast.parse(gpa, text, .{});
        // A std of another Zig than the parser's: mended (mend.zig). A
        // project's file is as its author wrote it.
        if (tree.errors.len > 0 and !in_project) {
            const mended_text = mend.mend(arena, text, if (index.tolerant) .all else .keeping_names) catch |err| {
                tree.deinit(gpa);
                return err;
            };
            if (mended_text) |mended| {
                tree.deinit(gpa);
                tree = try Ast.parse(gpa, mended, .{});
                if (tree.errors.len == 0) index.mended += 1;
            }
        }
        if (tree.errors.len > 0) {
            tree.deinit(gpa);
            if (!in_project) index.unparsed += 1;
            if (index.tolerant) try index.unreadable.append(arena, path);
            return null;
        }
        const id: FileId = @fromBackingInt(@intCast(index.files.items.len));
        {
            errdefer tree.deinit(gpa);
            const made = try arena.create(File);
            made.* = .{ .path = path, .tree = tree, .root = undefined, .in_project = in_project };
            try index.files.append(arena, made);
        }
        const root = try index.containerAt(id, .root, null);
        index.files.items[@backingInt(id)].root = root;
        try index.by_path.put(arena, key, id);
        return id;
    }

    /// The container declared at `node` of `in`, its members listed the
    /// first time it is asked for.
    fn containerAt(index: *Index, in: FileId, node: Node.Index, parent: ?ContainerId) Error!ContainerId {
        const key: NodeKey = .{ .file = in, .node = node };
        if (index.by_node.get(key)) |known| return known;
        const arena = index.arena_state.allocator();
        const id: ContainerId = @fromBackingInt(@intCast(index.containers.items.len));
        const made = try arena.create(Container);
        made.* = .{ .file = in, .node = node, .parent = parent, .members = .empty, .order = &.{} };
        try index.containers.append(arena, made);
        try index.by_node.put(arena, key, id);

        const tree = &index.files.items[@backingInt(in)].tree;
        var buffer: [2]Node.Index = undefined;
        const full = tree.fullContainerDecl(&buffer, node).?;
        // An enum's tags and a union's bare fields parse as a tuple's types.
        const named_fields = node != .root and tree.tokenTag(full.ast.main_token) != .keyword_struct;
        var members: std.StringHashMapUnmanaged(DeclId) = .empty;
        var order: std.ArrayList(DeclId) = .empty;
        for (full.ast.members) |member_node| {
            const d = declAt(tree, id, member_node, named_fields) orelse continue;
            const decl_id: DeclId = @fromBackingInt(@intCast(index.decls.items.len));
            const entry = try members.getOrPut(arena, d.name);
            // The first of two with one name: the compiler rejects the file.
            if (entry.found_existing) continue;
            entry.value_ptr.* = decl_id;
            const kept = try arena.create(Decl);
            kept.* = d;
            try index.decls.append(arena, kept);
            try order.append(arena, decl_id);
        }
        made.members = members;
        made.order = order.items;
        return id;
    }
};

/// The call a function that only passes its parameters on makes.
const PassedOn = struct {
    /// What is called.
    callee: Node.Index,
    /// How many of the parameters are not arguments: 0, or 1 when the
    /// first is what a method is called on.
    skipped: usize,
    /// The first parameter's type, if one is written.
    first_type: ?Node.Index,
};

/// The call the function declared at `node` makes, if making it is all
/// the function does: `return callee(a, b);` or `return a.callee(b);`,
/// `a` and `b` its parameters in their order.
/// Whether `args` are the parameters `params` has left, each once and in
/// their order.
fn passesInOrder(tree: *const Ast, params: *Ast.full.FnProto.Iterator, args: []const Node.Index) bool {
    var at: usize = 0;
    while (params.next()) |param| : (at += 1) {
        const name = identifier(tree, param.name_token orelse return false);
        if (at >= args.len or !isName(tree, args[at], name)) return false;
    }
    return at == args.len;
}

fn passedOn(tree: *const Ast, node: Node.Index) ?PassedOn {
    const proto_node, const value = soleReturn(tree, node) orelse return null;
    var call_buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&call_buffer, value) orelse return null;
    const callee = call.ast.fn_expr;

    var proto_buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&proto_buffer, proto_node).?;
    var params = proto.iterate(tree);
    const first = params.next() orelse return null;
    const first_name = identifier(tree, first.name_token orelse return null);
    // Whether the first parameter is what the method is called on.
    const on_first = tree.nodeTag(callee) == .field_access and isName(tree, tree.nodeData(callee).node_and_token[0], first_name);
    var passed = proto.iterate(tree);
    if (on_first) _ = passed.next();
    if (!passesInOrder(tree, &passed, call.ast.params)) return null;
    return .{ .callee = callee, .skipped = @intFromBool(on_first), .first_type = first.type_expr };
}

/// The prototype of the function declared at `node` and the value it
/// returns, if returning it is all its body does.
fn soleReturn(tree: *const Ast, node: Node.Index) ?struct { Node.Index, Node.Index } {
    if (tree.nodeTag(node) != .fn_decl) return null;
    const proto_node, const body = tree.nodeData(node).node_and_node;
    var block_buffer: [2]Node.Index = undefined;
    const statements = tree.blockStatements(&block_buffer, body) orelse return null;
    if (statements.len != 1 or tree.nodeTag(statements[0]) != .@"return") return null;
    return .{ proto_node, tree.nodeData(statements[0]).opt_node.unwrap() orelse return null };
}

/// Whether `node` is the identifier `name`.
fn isName(tree: *const Ast, node: Node.Index, name: []const u8) bool {
    return tree.nodeTag(node) == .identifier and std.mem.eql(u8, identifier(tree, tree.nodeMainToken(node)), name);
}

/// The type expression written for `d`: a field's type, an annotation, a
/// function's return type.
fn writtenType(tree: *const Ast, d: Decl) ?Node.Index {
    switch (d.kind) {
        .field => {
            var field = tree.fullContainerField(d.node).?;
            // An enum's tag: what parses as its type is its name.
            if (field.ast.tuple_like) field.convertToNonTupleLike(tree);
            return field.ast.type_expr.unwrap();
        },
        .constant, .variable => return tree.fullVarDecl(d.node).?.ast.type_node.unwrap(),
        .function => {
            var buffer: [1]Node.Index = undefined;
            return tree.fullFnProto(&buffer, d.node).?.ast.return_type.unwrap();
        },
    }
}

/// The type expression `node` without the `*`, `?` and `E!` around it: what
/// `.*`, `.?`, `try` and a method call see through. Null for a slice, a
/// many-item pointer and anything else that is not one value of the type.
pub fn peel(tree: *const Ast, node: Node.Index) ?Node.Index {
    var at = node;
    while (true) switch (tree.nodeTag(at)) {
        .optional_type => at = tree.nodeData(at).node,
        .error_union => at = tree.nodeData(at).node_and_node[1],
        .grouped_expression => at = tree.nodeData(at).node_and_token[0],
        .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => {
            const pointer = tree.fullPtrType(at).?;
            if (pointer.size != .one) return null;
            at = pointer.ast.child_type;
        },
        else => return at,
    };
}

/// The body of the function declared at `node`, if it is declared to
/// return `type`.
fn typeFunctionBody(tree: *const Ast, node: Node.Index) ?Node.Index {
    if (tree.nodeTag(node) != .fn_decl) return null;
    const proto_node, const body = tree.nodeData(node).node_and_node;
    var buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, proto_node).?;
    const return_type = proto.ast.return_type.unwrap() orelse return null;
    if (tree.nodeTag(return_type) != .identifier) return null;
    if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(return_type)), "type")) return null;
    return body;
}

/// The initializer of the `const` among `statements` that the identifier
/// `value` names.
fn localInit(tree: *const Ast, statements: []const Node.Index, value: Node.Index) ?Node.Index {
    if (tree.nodeTag(value) != .identifier) return null;
    const name = tree.tokenSlice(tree.nodeMainToken(value));
    for (statements) |local| {
        const var_decl = tree.fullVarDecl(local) orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(var_decl.ast.mut_token + 1), name)) continue;
        return var_decl.ast.init_node.unwrap() orelse continue;
    }
    return null;
}

/// The declaration a container's member `node` makes, if it makes one: a
/// test, a `comptime` block and a tuple's field make none.
fn declAt(tree: *const Ast, in: ContainerId, node: Node.Index, named_fields: bool) ?Decl {
    if (tree.fullVarDecl(node)) |var_decl| {
        const name_token = var_decl.ast.mut_token + 1;
        return .{
            .name = identifier(tree, name_token),
            .kind = if (tree.tokenTag(var_decl.ast.mut_token) == .keyword_const) .constant else .variable,
            .is_pub = var_decl.visib_token != null,
            .container = in,
            .node = node,
            .name_token = name_token,
            .first_token = var_decl.firstToken(),
        };
    }
    var buffer: [1]Node.Index = undefined;
    if (tree.fullFnProto(&buffer, node)) |proto| {
        const name_token = proto.name_token orelse return null;
        return .{
            .name = identifier(tree, name_token),
            .kind = .function,
            .is_pub = proto.visib_token != null,
            .container = in,
            .node = node,
            .name_token = name_token,
            .first_token = proto.firstToken(),
        };
    }
    if (tree.fullContainerField(node)) |full_field| {
        var field = full_field;
        if (named_fields) field.convertToNonTupleLike(tree);
        if (field.ast.tuple_like) return null;
        return .{
            .name = identifier(tree, field.ast.main_token),
            .kind = .field,
            .is_pub = true,
            .container = in,
            .node = node,
            .name_token = field.ast.main_token,
            .first_token = field.firstToken(),
        };
    }
    return null;
}

/// The name an identifier token gives, `@"a b"` as `a b`.
pub fn identifier(tree: *const Ast, token: Ast.TokenIndex) []const u8 {
    const text = tree.tokenSlice(token);
    if (std.mem.startsWith(u8, text, "@\"") and text.len >= 3) return text[2 .. text.len - 1];
    return text;
}

/// A small std, in the shapes the real one uses.
const fixture = [_]Source.MemoryFile{
    .{ .path = "std.zig", .text =
    \\pub const mem = @import("mem.zig");
    \\pub const fs = @import("fs.zig");
    \\pub const Io = @import("Io.zig");
    \\pub const array_list = @import("array_list.zig");
    \\pub const lang = @import("lang.zig");
    \\/// Deprecated; use `lang`.
    \\///
    \\/// To be removed after Zig 0.17.0.
    \\pub const builtin = lang;
    \\pub fn ArrayList(comptime T: type) type {
    \\    return array_list.Aligned(T, null);
    \\}
    \\/// Deprecated; use `ArrayList`.
    \\pub const ArrayListUnmanaged = ArrayList;
    \\pub const meta = struct {
    \\    pub const fields = @compileError("deprecated in favor of @typeInfo");
    \\    const hidden = 1;
    \\};
    \\pub const os = if (true) @import("mem.zig") else @import("fs.zig");
    \\pub const loop = loop2;
    \\const loop2 = loop;
    \\pub const missing = @import("nowhere.zig");
    \\pub const broken = @import("broken.zig");
    \\test "a test is no declaration" {}
    \\
    },
    .{ .path = "mem.zig", .text =
    \\const std = @import("std.zig");
    \\pub const Allocator = @import("mem/Allocator.zig");
    \\/// Deprecated in favor of `find`.
    \\pub const indexOf = find;
    \\pub fn find(comptime T: type, haystack: []const T, needle: []const T) ?usize {
    \\    _ = haystack;
    \\    _ = needle;
    \\    return null;
    \\}
    \\
    },
    .{ .path = "mem/Allocator.zig", .text =
    \\ptr: *anyopaque,
    \\pub fn print(a: @This()) void {
    \\    _ = a;
    \\}
    \\pub const Error = error{OutOfMemory};
    \\
    },
    .{ .path = "fs.zig", .text =
    \\/// Deprecated, use `std.Io.Dir.path`.
    \\pub const path = @import("fs/path.zig");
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
    \\    handle: i32,
    \\};
    \\
    },
    .{ .path = "array_list.zig", .text =
    \\pub fn Aligned(comptime T: type, comptime alignment: ?u8) type {
    \\    _ = alignment;
    \\    return struct {
    \\        const Self = @This();
    \\        items: []T,
    \\        pub const empty: Self = .{ .items = &.{} };
    \\        pub fn last(self: Self) ?T {
    \\            _ = self;
    \\            return null;
    \\        }
    \\        /// Deprecated in favor of `last`
    \\        pub const getLastOrNull = last;
    \\    };
    \\}
    \\pub fn Named(comptime T: type) type {
    \\    const Inner = struct {
    \\        pub fn get() T {}
    \\    };
    \\    return Inner;
    \\}
    \\pub fn notAType() u8 {
    \\    return 0;
    \\}
    \\
    },
    .{ .path = "lang.zig", .text =
    \\pub const Optimize = enum {
    \\    debug,
    \\    safe,
    \\    /// Deprecated, to be removed after 0.18.0
    \\    pub const Debug: @This() = .debug;
    \\};
    \\/// Deprecated, to be removed after 0.18.0
    \\pub const OptimizeMode = Optimize;
    \\pub const Tagged = union(enum) {
    \\    none,
    \\    some: u8,
    \\};
    \\pub const Pair = struct { u8, u8 };
    \\
    },
    .{ .path = "broken.zig", .text = "pub const x = ;\n" },
};

/// The fixture as an index, `std` its module.
fn testIndex() !struct { Index, ContainerId } {
    var index: Index = .init(std.testing.allocator, .{ .memory = &fixture });
    errdefer index.deinit();
    const root = (try index.addModule("std", "std.zig")).?;
    return .{ index, root };
}

/// The names of what `path`, split at its dots, resolves to from `root`,
/// each with the file it is declared in: `mem@std.zig indexOf@mem.zig`.
fn expectResolves(index: *Index, root: ContainerId, path: []const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(gpa);
    var it = std.mem.splitScalar(u8, path, '.');
    while (it.next()) |name| try names.append(gpa, name);
    const found = try gpa.alloc(DeclId, names.items.len);
    defer gpa.free(found);
    const n = try index.resolve(root, names.items, true, found);
    var text: Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    for (found[0..n], 0..) |id, i| {
        if (i > 0) try text.writer.writeByte(' ');
        try text.writer.print("{s}@{s}", .{ index.decl(id).name, index.fileOf(id).path });
    }
    try std.testing.expectEqualStrings(expected, text.written());
}

test "resolve: through an import, to an alias" {
    var index, const root = try testIndex();
    defer index.deinit();
    try expectResolves(&index, root, "mem.indexOf", "mem@std.zig indexOf@mem.zig");
    try expectResolves(&index, root, "mem.find", "mem@std.zig find@mem.zig");
    // A file that is a struct, and a member of it.
    try expectResolves(&index, root, "mem.Allocator.print", "mem@std.zig Allocator@mem.zig print@mem" ++ Io.Dir.path.sep_str ++ "Allocator.zig");
    try expectResolves(&index, root, "mem.Allocator.ptr", "mem@std.zig Allocator@mem.zig ptr@mem" ++ Io.Dir.path.sep_str ++ "Allocator.zig");
}

test "resolve: each name is the declaration written, not what an alias leads to" {
    var index, const root = try testIndex();
    defer index.deinit();
    // `fs.path` is declared in fs.zig, and deprecated there.
    try expectResolves(&index, root, "fs.path.resolve", "fs@std.zig path@fs.zig resolve@fs" ++ Io.Dir.path.sep_str ++ "path.zig");
    // `Io.Dir.path` is an alias of it, declared in Io.zig, and is not.
    try expectResolves(&index, root, "Io.Dir.path.resolve", "Io@std.zig Dir@Io.zig path@Io.zig resolve@fs" ++ Io.Dir.path.sep_str ++ "path.zig");
    // Two aliases in a row.
    try expectResolves(&index, root, "builtin.OptimizeMode.safe", "builtin@std.zig OptimizeMode@lang.zig safe@lang.zig");
}

test "resolve: a function that returns a type leads to the container it returns" {
    var index, const root = try testIndex();
    defer index.deinit();
    try expectResolves(&index, root, "ArrayList.getLastOrNull", "ArrayList@std.zig getLastOrNull@array_list.zig");
    try expectResolves(&index, root, "ArrayListUnmanaged.empty", "ArrayListUnmanaged@std.zig empty@array_list.zig");
    try expectResolves(&index, root, "array_list.Aligned.items", "array_list@std.zig Aligned@array_list.zig items@array_list.zig");
    // Returned by the name of a `const` in the body.
    try expectResolves(&index, root, "array_list.Named.get", "array_list@std.zig Named@array_list.zig get@array_list.zig");
    try expectResolves(&index, root, "array_list.notAType.x", "array_list@std.zig notAType@array_list.zig");
}

test "resolve: enum tags and union fields are members, a tuple's types are not" {
    var index, const root = try testIndex();
    defer index.deinit();
    try expectResolves(&index, root, "lang.Optimize.debug", "lang@std.zig Optimize@lang.zig debug@lang.zig");
    try expectResolves(&index, root, "lang.Optimize.Debug", "lang@std.zig Optimize@lang.zig Debug@lang.zig");
    try expectResolves(&index, root, "lang.Tagged.none", "lang@std.zig Tagged@lang.zig none@lang.zig");
    try expectResolves(&index, root, "lang.Tagged.some", "lang@std.zig Tagged@lang.zig some@lang.zig");
    try expectResolves(&index, root, "lang.Pair.u8", "lang@std.zig Pair@lang.zig");
}

test "resolve: stops at what it cannot read, and never guesses" {
    var index, const root = try testIndex();
    defer index.deinit();
    try expectResolves(&index, root, "nope.find", "");
    try expectResolves(&index, root, "mem.nope", "mem@std.zig");
    // Not pub.
    try expectResolves(&index, root, "meta.hidden", "meta@std.zig");
    try expectResolves(&index, root, "mem.std", "mem@std.zig");
    // An `if` could be either.
    try expectResolves(&index, root, "os.find", "os@std.zig");
    // Aliases of each other.
    try expectResolves(&index, root, "loop.x", "loop@std.zig");
    // A file that is not there, and one that does not parse.
    try expectResolves(&index, root, "missing.x", "missing@std.zig");
    try expectResolves(&index, root, "broken.x", "broken@std.zig");
    try std.testing.expectEqual(1, index.unparsed);
    // A function's member, or a field's.
    try expectResolves(&index, root, "mem.find.x", "mem@std.zig find@mem.zig");
    try expectResolves(&index, root, "Io.Dir.handle.x", "Io@std.zig Dir@Io.zig handle@Io.zig");
}

test "aliasOf, tombstone, doc and line" {
    const gpa = std.testing.allocator;
    var index, const root = try testIndex();
    defer index.deinit();
    var found: [2]DeclId = undefined;

    try std.testing.expectEqual(2, try index.resolve(root, &.{ "mem", "indexOf" }, true, &found));
    const index_of = found[1];
    const find = (try index.aliasOf(index_of)).?;
    try std.testing.expectEqualStrings("find", index.decl(find).name);
    try std.testing.expectEqual(null, try index.aliasOf(find));
    try std.testing.expectEqual(4, index.line(index_of));
    const index_of_doc = try index.doc(gpa, index_of);
    defer gpa.free(index_of_doc);
    try std.testing.expectEqualStrings("Deprecated in favor of `find`.", index_of_doc);
    const find_doc = try index.doc(gpa, find);
    defer gpa.free(find_doc);
    try std.testing.expectEqualStrings("", find_doc);

    // An alias through a path, into another file.
    try std.testing.expectEqual(1, try index.resolve(root, &.{"builtin"}, true, &found));
    try std.testing.expectEqualStrings("lang", index.decl((try index.aliasOf(found[0])).?).name);
    const builtin_doc = try index.doc(gpa, found[0]);
    defer gpa.free(builtin_doc);
    try std.testing.expectEqualStrings("Deprecated; use `lang`.\n\nTo be removed after Zig 0.17.0.", builtin_doc);
    try std.testing.expectEqual(null, index.tombstone(found[0]));

    try std.testing.expectEqual(2, try index.resolve(root, &.{ "meta", "fields" }, true, &found));
    try std.testing.expectEqualStrings("deprecated in favor of @typeInfo", index.tombstone(found[1]).?);

    // A declaration inside a container, with its own doc comment.
    var three: [3]DeclId = undefined;
    try std.testing.expectEqual(3, try index.resolve(root, &.{ "lang", "Optimize", "Debug" }, true, &three));
    const debug_doc = try index.doc(gpa, three[2]);
    defer gpa.free(debug_doc);
    try std.testing.expectEqualStrings("Deprecated, to be removed after 0.18.0", debug_doc);
}

test "lookup: a name is found in the container around the one it is used in" {
    var index, const root = try testIndex();
    defer index.deinit();
    var found: [2]DeclId = undefined;
    try std.testing.expectEqual(2, try index.resolve(root, &.{ "Io", "Dir" }, true, &found));
    const dir = (try index.leadsTo(found[1])).?;
    // `std` is declared in Io.zig, outside `Dir`.
    try std.testing.expectEqualStrings("std", index.decl(index.lookup(dir, "std").?).name);
    try std.testing.expectEqual(null, index.lookup(dir, "mem"));
    try std.testing.expectEqual(dir, index.decl(index.lookup(dir, "handle").?).container);
}

/// An index of the std of the Zig that built the tests.
fn realStd(arena: Allocator) !struct { Index, ContainerId, Io.Dir } {
    const zig_env = @import("zig_env.zig");
    const io = std.testing.io;
    const found = try zig_env.find(std.testing.allocator, arena, io, .{ .zig_exe = @import("test_options").zig_exe });
    var dir = try Io.Dir.cwd().openDir(io, found.std_dir, .{});
    errdefer dir.close(io);
    var index: Index = .init(std.testing.allocator, .{ .dir = .{ .io = io, .dir = dir } });
    errdefer index.deinit();
    const root = (try index.addModule("std", "std.zig")).?;
    return .{ index, root, dir };
}

test "the real std: the paths the rules will ask about resolve" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var index, const root, var dir = try realStd(arena_state.allocator());
    defer dir.close(std.testing.io);
    defer index.deinit();
    const sep = Io.Dir.path.sep_str;

    try expectResolves(&index, root, "mem.indexOf", "mem@std.zig indexOf@mem.zig");
    var found: [3]DeclId = undefined;
    try std.testing.expectEqual(2, try index.resolve(root, &.{ "mem", "indexOf" }, true, &found));
    try std.testing.expectEqualStrings("find", index.decl((try index.aliasOf(found[1])).?).name);

    // Each passes through two declarations std marks deprecated.
    try expectResolves(&index, root, "fs.path.resolve", "fs@std.zig path@fs.zig resolve@fs" ++ sep ++ "path.zig");
    try expectResolves(&index, root, "builtin.OptimizeMode", "builtin@std.zig OptimizeMode@lang.zig");
    // The same file by the name that is not deprecated.
    try expectResolves(&index, root, "Io.Dir.path.resolve", "Io@std.zig Dir@Io.zig path@Io" ++ sep ++ "Dir.zig resolve@fs" ++ sep ++ "path.zig");

    // A generic container's members, through the function and its alias.
    try expectResolves(&index, root, "ArrayList.getLastOrNull", "ArrayList@std.zig getLastOrNull@array_list.zig");
    try expectResolves(&index, root, "ArrayListUnmanaged.empty", "ArrayListUnmanaged@std.zig empty@array_list.zig");
    try expectResolves(&index, root, "Build.Step.Run.addOutputFileArg", "Build@std.zig Step@Build.zig Run@Build" ++ sep ++ "Step.zig addOutputFileArg@Build" ++ sep ++ "Step" ++ sep ++ "Run.zig");
    try expectResolves(&index, root, "fmt.allocPrint", "fmt@std.zig allocPrint@fmt.zig");
    try expectResolves(&index, root, "lang.Optimize.ReleaseSafe", "lang@std.zig Optimize@lang.zig ReleaseSafe@lang.zig");
    try std.testing.expectEqual(2, try index.resolve(root, &.{ "meta", "fields" }, true, &found));
    try std.testing.expectEqualStrings("deprecated in favor of @typeInfo", index.tombstone(found[1]).?);
}

test "the real std: every container a pub name leads to can be listed" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var index, const root, var dir = try realStd(arena_state.allocator());
    defer dir.close(std.testing.io);
    defer index.deinit();
    var seen: std.AutoHashMapUnmanaged(ContainerId, void) = .empty;
    defer seen.deinit(gpa);
    var queue: std.ArrayList(ContainerId) = .empty;
    defer queue.deinit(gpa);
    try queue.append(gpa, root);
    try seen.put(gpa, root, {});
    var pub_decls: usize = 0;
    while (queue.pop()) |at| {
        for (index.container(at).order) |id| {
            if (!index.decl(id).is_pub) continue;
            pub_decls += 1;
            const next = try index.leadsTo(id) orelse continue;
            if ((try seen.getOrPut(gpa, next)).found_existing) continue;
            try queue.append(gpa, next);
        }
    }
    try std.testing.expectEqual(0, index.unparsed);
    try std.testing.expect(index.files.items.len > 300);
    try std.testing.expect(pub_decls > 20_000);
}

/// A small std with values in it: fields, annotations and return types.
const typed_fixture = [_]Source.MemoryFile{
    .{ .path = "std.zig", .text =
    \\pub const Build = @import("Build.zig");
    \\pub const mem = @import("mem.zig");
    \\
    },
    .{ .path = "Build.zig", .text =
    \\const std = @import("std");
    \\const Build = @This();
    \\pub const Step = struct {
    \\    owner: *Build,
    \\    kind: Kind,
    \\    pub const Kind = enum { run, other };
    \\    pub const Run = struct {
    \\        step: Step,
    \\        args: []const *Run,
    \\        pub fn create(owner: *Build) *Run {
    \\            return owner.addRun();
    \\        }
    \\    };
    \\};
    \\allocator: std.mem.Allocator,
    \\parent: ?*const Build,
    \\pub var first: ?*Build = null;
    \\pub const unsaid = first;
    \\pub fn addRun(b: *Build) *Step.Run {
    \\    return b.addRun();
    \\}
    \\pub fn tryRun(b: *Build) error{Bad}!?*Step.Run {
    \\    return b.addRun();
    \\}
    \\pub fn name(b: *Build) []const u8 {
    \\    return b.name();
    \\}
    \\pub fn Maker(comptime T: type) type {
    \\    return struct {
    \\        pub fn make() T {}
    \\    };
    \\}
    \\
    },
    .{ .path = "mem.zig", .text =
    \\pub const Allocator = struct {
    \\    pub fn dupe() void {}
    \\};
    \\
    },
};

/// The type of the declaration `path` names from `root`, each name a
/// member of what the one before leads to.
fn typeOfPath(index: *Index, root: ContainerId, path: []const u8) !?ContainerId {
    var at = root;
    var names = std.mem.splitScalar(u8, path, '.');
    while (names.next()) |name| {
        const found = index.member(at, name).?;
        if (names.peek() == null) return index.typeOf(found);
        at = (try index.leadsTo(found)).?;
    }
    unreachable;
}

test "typeOf: a field's type, an annotation and a return type, with `*`, `?` and `E!` off" {
    var index: Index = .init(std.testing.allocator, .{ .memory = &typed_fixture });
    defer index.deinit();
    const root = (try index.addModule("std", "std.zig")).?;
    const build = (try index.leadsTo(index.member(root, "Build").?)).?;
    const step = (try index.leadsTo(index.member(build, "Step").?)).?;
    const run = (try index.leadsTo(index.member(step, "Run").?)).?;
    const allocator = (try index.leadsTo(index.member((try index.leadsTo(index.member(root, "mem").?)).?, "Allocator").?)).?;

    try std.testing.expectEqual(allocator, (try typeOfPath(&index, root, "Build.allocator")).?);
    try std.testing.expectEqual(build, (try typeOfPath(&index, root, "Build.parent")).?);
    try std.testing.expectEqual(build, (try typeOfPath(&index, root, "Build.first")).?);
    try std.testing.expectEqual(build, (try typeOfPath(&index, root, "Build.Step.owner")).?);
    try std.testing.expectEqual(step, (try typeOfPath(&index, root, "Build.Step.Run.step")).?);
    try std.testing.expectEqual(run, (try typeOfPath(&index, root, "Build.addRun")).?);
    try std.testing.expectEqual(run, (try typeOfPath(&index, root, "Build.tryRun")).?);
    try std.testing.expectEqual(run, (try typeOfPath(&index, root, "Build.Step.Run.create")).?);
    // An enum is a container too, and its tags have no type written.
    const kind = (try typeOfPath(&index, root, "Build.Step.kind")).?;
    try std.testing.expectEqual((try index.leadsTo(index.member(step, "Kind").?)).?, kind);
    try std.testing.expectEqual(null, try index.typeOf(index.member(kind, "run").?));

    // A slice is not one value of its element's type, an initializer is
    // not read, and a generic's parameter is not followed.
    try std.testing.expectEqual(null, try typeOfPath(&index, root, "Build.name"));
    try std.testing.expectEqual(null, try typeOfPath(&index, root, "Build.Step.Run.args"));
    // Another name for a typed value has its type.
    try std.testing.expectEqual(build, try typeOfPath(&index, root, "Build.unsaid"));
    try std.testing.expectEqual(null, try typeOfPath(&index, root, "Build.Maker.make"));
    // A namespace is no value.
    try std.testing.expectEqual(null, try typeOfPath(&index, root, "Build.Step"));
}

test "typeOf: along a chain of aliases as far as max_depth, and no further" {
    // `a0 = a1; a1 = a2; ...` down to one with its type written.
    const chain = struct {
        fn source(comptime links: usize) [:0]const u8 {
            comptime {
                // A comptimePrint for each of 34 lines.
                @setEvalBranchQuota(10_000);
                var text: [:0]const u8 = "pub const S = struct { x: u8 = 0 };\n";
                for (0..links) |i| text = text ++ std.fmt.comptimePrint("pub const a{d} = a{d};\n", .{ i, i + 1 });
                return text ++ std.fmt.comptimePrint("pub const a{d}: S = .{{}};\n", .{links});
            }
        }
    };
    inline for (.{ .{ max_depth - 1, true }, .{ max_depth + 1, false } }) |case| {
        var index: Index = .init(std.testing.allocator, .{ .memory = &.{.{ .path = "std.zig", .text = comptime chain.source(case[0]) }} });
        defer index.deinit();
        const root = (try index.addModule("std", "std.zig")).?;
        const s = (try index.leadsTo(index.member(root, "S").?)).?;
        const found = try index.typeOf(index.member(root, "a0").?);
        try std.testing.expectEqual(if (case[1]) s else null, found);
    }
}

test "open: a checked file's names lead into std, and the files beside it are not read" {
    const gpa = std.testing.allocator;
    var index: Index = .init(gpa, .{ .memory = &typed_fixture });
    defer index.deinit();
    const root = (try index.addModule("std", "std.zig")).?;
    const build = (try index.leadsTo(index.member(root, "Build").?)).?;

    var tree = try Ast.parse(gpa,
        \\const std = @import("std");
        \\// Not std's mem.zig, whatever this file's path is.
        \\const mem = @import("mem.zig");
        \\const Self = @This();
        \\b: *std.Build,
        \\next: ?*Self,
        \\pub const Inner = struct {
        \\    outer: *Self,
        \\    run: std.Build.Step.Run,
        \\};
        \\fn make(b: *std.Build) !*std.Build.Step.Run {
        \\    return b.addRun();
        \\}
        \\
    , .{});
    defer tree.deinit(gpa);
    const file = try index.open(&tree);
    defer index.close(file);

    try std.testing.expectEqual(root, (try index.leadsTo(index.member(file, "std").?)).?);
    try std.testing.expectEqual(null, try index.leadsTo(index.member(file, "mem").?));
    try std.testing.expectEqual(build, (try index.typeOf(index.member(file, "b").?)).?);
    try std.testing.expectEqual(file, (try index.typeOf(index.member(file, "next").?)).?);
    const inner = (try index.leadsTo(index.member(file, "Inner").?)).?;
    try std.testing.expect(index.sameFile(inner, file));
    try std.testing.expect(!index.sameFile(inner, build));
    try std.testing.expectEqual(file, (try index.typeOf(index.member(inner, "outer").?)).?);
    const run = (try index.typeOf(index.member(inner, "run").?)).?;
    try std.testing.expectEqual(run, (try index.typeOf(index.member(file, "make").?)).?);
    try std.testing.expectEqual(run, (try typeOfPath(&index, root, "Build.addRun")).?);
}

/// Reads the std `files` and asks a name of the file mended, with `gpa`,
/// for `checkAllAllocationFailures`.
fn readMended(gpa: Allocator, files: []const Source.MemoryFile) !void {
    var index: Index = .init(gpa, .{ .memory = files });
    defer index.deinit();
    const root = try index.addModule("std", "std.zig") orelse return error.TestUnexpectedResult;
    const mem = try index.leadsTo(index.member(root, "mem").?) orelse return error.TestUnexpectedResult;
    if (index.member(mem, "find") == null) return error.TestUnexpectedResult;
}

test "a file read mended: no allocation that fails leaves memory behind" {
    const gpa = std.testing.allocator;
    // Large, so that mend's copy of it is an allocation of its own, which
    // once came after the first tree and left it unfreed.
    var mem: std.ArrayList(u8) = .empty;
    defer mem.deinit(gpa);
    try mem.appendSlice(gpa, "pub const Bits = bitpack struct(u8) { a: u8 };\npub fn find() void {}\n");
    for (0..8192) |_| try mem.appendSlice(gpa, "// a line of a long file, read and copied whole\n");
    try mem.append(gpa, 0);
    const files = [_]Source.MemoryFile{
        .{ .path = "std.zig", .text = "pub const mem = @import(\"mem.zig\");\n" },
        .{ .path = "mem.zig", .text = mem.items[0 .. mem.items.len - 1 :0] },
    };
    try std.testing.checkAllAllocationFailures(gpa, readMended, .{&files});
}

test "a std file a newer Zig wrote is read mended; one with a usingnamespace is not" {
    var index: Index = .init(std.testing.allocator, .{ .memory = &.{
        .{ .path = "std.zig", .text =
        \\pub const mem = @import("mem.zig");
        \\pub const os = @import("os.zig");
        \\
        },
        .{ .path = "mem.zig", .text =
        \\pub const Bits = bitpack struct(u8) { a: u8 };
        \\pub fn find() void {}
        \\
        },
        .{ .path = "os.zig", .text =
        \\pub usingnamespace @import("mem.zig");
        \\pub const x = 1;
        \\
        },
    } });
    defer index.deinit();
    const root = (try index.addModule("std", "std.zig")).?;
    try expectResolves(&index, root, "mem.find", "mem@std.zig find@mem.zig");
    try expectResolves(&index, root, "os.x", "os@std.zig");
    try std.testing.expectEqual(1, index.mended);
    try std.testing.expectEqual(1, index.unparsed);
}

test "forwardsTo: a function that only passes its parameters on, in their order" {
    var index: Index = .init(std.testing.allocator, .{ .memory = &.{
        .{ .path = "std.zig", .text =
        \\pub const mem = @import("mem.zig");
        \\pub const Gpa = struct {
        \\    pub fn print(a: Gpa, comptime f: []const u8, args: anytype) void {
        \\        _ = .{ a, f, args };
        \\    }
        \\};
        \\pub fn bufPrint(buf: []u8, comptime f: []const u8, args: anytype) usize {
        \\    return mem.print(buf, f, args);
        \\}
        \\pub fn allocPrint(gpa: Gpa, comptime f: []const u8, args: anytype) void {
        \\    return gpa.print(f, args);
        \\}
        \\pub fn byPointer(gpa: *const Gpa, n: usize) void {
        \\    return gpa.print(n);
        \\}
        \\pub fn swapped(a: []u8, b: []const u8) usize {
        \\    return mem.print(b, a);
        \\}
        \\pub fn extra(buf: []u8) usize {
        \\    return mem.print(buf, "x", .{});
        \\}
        \\pub fn twice(buf: []u8) usize {
        \\    return mem.print(buf, buf);
        \\}
        \\pub fn dropped(buf: []u8, unused: u8) usize {
        \\    return mem.print(buf);
        \\}
        \\pub fn more(buf: []u8) usize {
        \\    _ = buf;
        \\    return mem.print(buf);
        \\}
        \\pub fn cast(buf: []u8) usize {
        \\    return @intCast(mem.print(buf));
        \\}
        \\pub fn onOptional(gpa: ?Gpa, n: usize) void {
        \\    return gpa.print(n);
        \\}
        \\pub fn onAny(gpa: anytype, n: usize) void {
        \\    return gpa.print(n);
        \\}
        \\pub fn onSlice(text: []const u8, n: usize) void {
        \\    return text.print(n);
        \\}
        \\pub fn itself(n: usize) usize {
        \\    return itself(n);
        \\}
        \\pub fn unknown(n: usize) usize {
        \\    return nowhere(n);
        \\}
        \\pub fn none() usize {
        \\    return mem.zero();
        \\}
        \\
        },
        .{ .path = "mem.zig", .text =
        \\pub fn print(buf: []u8, comptime f: []const u8, args: anytype) usize {
        \\    _ = .{ buf, f, args };
        \\    return 0;
        \\}
        \\pub fn zero() usize {
        \\    return 0;
        \\}
        \\
        },
    } });
    defer index.deinit();
    const root = (try index.addModule("std", "std.zig")).?;
    const print = index.member((try index.leadsTo(index.member(root, "mem").?)).?, "print").?;

    try std.testing.expectEqual(print, (try index.forwardsTo(index.member(root, "bufPrint").?)).?.function);
    try std.testing.expectEqualStrings("print", (try index.forwardsTo(index.member(root, "allocPrint").?)).?.method.name);
    try std.testing.expectEqualStrings("print", (try index.forwardsTo(index.member(root, "byPointer").?)).?.method.name);
    // Not the same call: another order, another argument, one twice, one
    // left out, more in the body, or the result changed.
    for ([_][]const u8{ "swapped", "extra", "twice", "dropped", "more", "cast" }) |name| {
        try std.testing.expectEqual(null, try index.forwardsTo(index.member(root, name).?));
    }
    // A method of what is not a container the index knows.
    for ([_][]const u8{ "onOptional", "onAny", "onSlice" }) |name| {
        try std.testing.expectEqual(null, try index.forwardsTo(index.member(root, name).?));
    }
    // Itself, a name that is not there, a function with no parameter,
    // and what is no function.
    for ([_][]const u8{ "itself", "unknown", "none", "mem" }) |name| {
        try std.testing.expectEqual(null, try index.forwardsTo(index.member(root, name).?));
    }
}
