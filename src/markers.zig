//! Which doc comments mean a declaration is deprecated. Zig has no builtin
//! for it: std says so in prose, in a handful of phrasings, and uses the
//! same word for other things. What is read here is held, declaration by
//! declaration, in the golden list under `test/golden/`, so a new phrasing
//! in a new Zig shows up in a diff a person reads.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// What a marker says a name is.
pub const Class = enum {
    /// The declaration is deprecated: a use of it is reported.
    deprecated,
    /// `pub const x = @compileError("...")`, the message saying where it
    /// went: a use does not compile.
    tombstone,
    /// A way of using the declaration is deprecated, not the declaration:
    /// "Default initialization of this struct is deprecated".
    usage,
    /// The word is there about something else: a flag a file format
    /// deprecated, a record kept to read old files. Never reported.
    foreign,
};

/// When std says a name goes.
pub const Removal = struct {
    when: When,
    /// `0.18.0`, as written.
    version: []const u8,

    /// In that release, or after it.
    pub const When = enum { after, in };
};

/// What a marker says: its class, what to use, and when it goes.
pub const Marker = struct {
    class: Class,
    /// The one name the deprecating sentence gives in backticks, as it is
    /// written there: `findScalar`, `std.Io.Dir.path`, `@typeInfo`.
    replacement: ?[]const u8 = null,
    /// What the sentence says besides, when it names no single
    /// replacement: a reason, or advice.
    reason: ?[]const u8 = null,
    removal: ?Removal = null,
};

const word = "deprecated";

/// What `doc`, a declaration's doc comment with a line of text per `///`
/// line, says of deprecation. Null if it does not have the word.
/// Allocated with `arena`.
pub fn read(arena: Allocator, doc: []const u8) Allocator.Error!?Marker {
    if (std.ascii.findIgnoreCase(doc, word) == null) return null;
    if (aboutUse(doc)) return .{ .class = .usage };

    const said = try sentence(arena, doc) orelse return .{ .class = .foreign };
    // "Deprecated, but still needed to read old bitcode files."
    if (std.mem.startsWith(u8, said.paragraph, "but ")) return .{ .class = .foreign };
    var marker = described(.deprecated, said.paragraph);
    // "Deprecated; use `lang`.", and in a paragraph of its own "To be
    // removed after Zig 0.17.0."
    if (marker.removal == null) {
        if (removal(said.rest)) |found| marker.removal = found.removal;
    }
    return marker;
}

/// "Default initialization of this struct is deprecated; use `.init`
/// instead.", "Default initialization is deprecated; use .empty instead."
fn aboutUse(doc: []const u8) bool {
    var lines = std.mem.splitScalar(u8, doc, '\n');
    while (lines.next()) |line| {
        const start = std.ascii.findIgnoreCase(line, "initialization") orelse continue;
        if (std.mem.find(u8, line[start..], "is deprecated") != null) return true;
    }
    return false;
}

/// What the message of a `@compileError` declaration says, if it says
/// the name is gone.
pub fn readTombstone(message: []const u8) ?Marker {
    for ([_][]const u8{ word, "moved to", "renamed", "removed" }) |sign| {
        if (std.ascii.findIgnoreCase(message, sign) != null) break;
    } else return null;
    var marker = described(.tombstone, message);
    // The message is the advice, whole.
    if (marker.replacement == null) marker.reason = message;
    return marker;
}

/// A marker of `class` whose sentence, after the word, is `said`.
fn described(class: Class, said: []const u8) Marker {
    const named = onlyBackticked(said);
    const found = removal(said);
    // When it goes is said apart, in the hint.
    const besides = if (found) |f| withoutClause(said, f) else said;
    return .{
        .class = class,
        .replacement = named,
        .reason = if (named == null and besides.len > 0) besides else null,
        .removal = if (found) |f| f.removal else null,
    };
}

/// `said` without the clause that says when the name goes, when the
/// clause starts or ends it.
fn withoutClause(said: []const u8, found: FoundRemoval) []const u8 {
    const before = std.mem.trim(u8, said[0..found.start], " .,;:");
    const after = std.mem.trim(u8, said[found.end..], " .,;:");
    if (before.len == 0) return after;
    if (after.len == 0 or std.mem.eql(u8, after, "is tagged")) return before;
    return said;
}

/// The paragraph that deprecates the declaration, after the word and the
/// punctuation that follows it, on one line. A paragraph counts when it
/// starts a doc line with `Deprecated`, capital first, or says the thing
/// itself "is deprecated". Null if no paragraph does.
fn sentence(arena: Allocator, doc: []const u8) Allocator.Error!?Said {
    var at: usize = 0;
    var lines = std.mem.splitScalar(u8, doc, '\n');
    while (lines.next()) |line| : (at += line.len + 1) {
        const after = if (std.mem.startsWith(u8, line, "Deprecated"))
            "Deprecated".len
        else if (itself(line)) |end|
            end
        else
            continue;
        const rest = doc[at + after ..];
        const paragraph = rest[0 .. std.mem.find(u8, rest, "\n\n") orelse rest.len];
        const joined = try arena.dupe(u8, paragraph);
        std.mem.replaceScalar(u8, joined, '\n', ' ');
        return .{ .paragraph = std.mem.trim(u8, joined, " .,;:"), .rest = rest };
    }
    return null;
}

const Said = struct {
    paragraph: []const u8,
    /// The doc from the word on, later paragraphs too.
    rest: []const u8,
};

/// Where "This function is deprecated" ends in `line`, for the nouns that
/// mean the declaration, where it starts a sentence: one that quotes it,
/// as this comment does, is about it. "This flag is deprecated" is about a
/// file format.
fn itself(line: []const u8) ?usize {
    inline for (.{ "function", "type", "struct", "declaration", "namespace", "method", "constant" }) |noun| {
        const phrase = "This " ++ noun ++ " is deprecated";
        if (std.mem.find(u8, line, phrase)) |start| {
            const before = std.mem.trimEnd(u8, line[0..start], " ");
            if (before.len == 0 or std.mem.endsWith(u8, before, ".")) return start + phrase.len;
        }
    }
    return null;
}

/// The text between backticks in `said`, if exactly one such text is
/// there and the sentence does not only point at it: two are
/// alternatives, or a name and an argument, and the sentence around them
/// is what says which.
fn onlyBackticked(said: []const u8) ?[]const u8 {
    const open = std.mem.findScalar(u8, said, '`') orelse return null;
    const close = std.mem.findScalarPos(u8, said, open + 1, '`') orelse return null;
    if (std.mem.findScalarPos(u8, said, close + 1, '`') != null) return null;
    if (close == open + 1) return null;
    if (pointsAt(said[0..open])) return null;
    return said[open + 1 .. close];
}

/// Whether `before`, a sentence up to a name, says where to read about
/// the name or calls it deprecated too, rather than naming what to use:
/// "see doc comment on `setColor`", "only supported by the deprecated
/// `setColor` API".
fn pointsAt(before: []const u8) bool {
    const words = std.mem.trimEnd(u8, before, " ");
    for ([_][]const u8{ "comment on", word }) |end| {
        if (std.ascii.endsWithIgnoreCase(words, end)) return true;
    }
    return false;
}

/// "to be removed after 0.18.0", "to be removed in 0.18.0", "To be
/// removed after Zig 0.17.0.", "Will be removed in 0.18.0."
fn removal(said: []const u8) ?FoundRemoval {
    const start, const clause_len = for ([_][]const u8{ "to be removed ", "will be removed " }) |clause| {
        if (std.ascii.findIgnoreCase(said, clause)) |at| break .{ at, clause.len };
    } else return null;
    var rest = said[start + clause_len ..];
    const when: Removal.When = if (std.mem.cutPrefix(u8, rest, "after ")) |cut| when: {
        rest = cut;
        break :when .after;
    } else if (std.mem.cutPrefix(u8, rest, "in ")) |cut| when: {
        rest = cut;
        break :when .in;
    } else return null;
    rest = std.mem.cutPrefix(u8, rest, "Zig ") orelse rest;
    var end: usize = 0;
    while (end < rest.len and (std.ascii.isDigit(rest[end]) or rest[end] == '.')) end += 1;
    const version = std.mem.trimEnd(u8, rest[0..end], ".");
    if (version.len == 0 or !std.ascii.isDigit(version[0])) return null;
    const version_start = said.len - rest.len;
    return .{ .removal = .{ .when = when, .version = version }, .start = start, .end = version_start + version.len };
}

const FoundRemoval = struct {
    removal: Removal,
    /// The clause, from "to be removed" to the version's end, in the text.
    start: usize,
    end: usize,
};

/// `read`'s answer for `doc`, written `class replacement|reason|removal`,
/// a `-` for what is not there.
fn expectRead(doc: []const u8, expected: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const got = if (try read(arena, doc)) |m| try arena.print("{t} {s}|{s}|{s}{s}{s}", .{
        m.class,
        m.replacement orelse "-",
        m.reason orelse "-",
        if (m.removal) |r| @tagName(r.when) else "-",
        if (m.removal != null) " " else "",
        if (m.removal) |r| r.version else "",
    }) else "none";
    try std.testing.expectEqualStrings(expected, got);
}

test "read: the leading phrasings, each with its one replacement" {
    try expectRead("Deprecated in favor of `findScalar`.", "deprecated findScalar|-|-");
    try expectRead("Deprecated; use `lang`.\n\nTo be removed after Zig 0.17.0.", "deprecated lang|-|after 0.17.0");
    try expectRead("Deprecated, call `Graph.dupeString` instead.", "deprecated Graph.dupeString|-|-");
    try expectRead("Deprecated: use `byteSwap` instead.", "deprecated byteSwap|-|-");
    try expectRead("Deprecated, use `std.Io.Dir.path`.", "deprecated std.Io.Dir.path|-|-");
    try expectRead("Deprecated, use `@intFromEnum(std.elf.SHT.NULL)`", "deprecated @intFromEnum(std.elf.SHT.NULL)|-|-");
    try expectRead("Deprecated in favor of `last`", "deprecated last|-|-");
    try expectRead("Deprecated; see `WindowsPath2`", "deprecated WindowsPath2|-|-");
}

test "read: a name the sentence only points at is no replacement" {
    try expectRead(
        "Deprecated; see doc comment on `setColor`.\n\nTo be deleted before Zig 0.19.0 alongside `setColor`.",
        "deprecated -|see doc comment on `setColor`|-",
    );
    try expectRead(
        "Deprecated, and only supported by the deprecated `setColor` API.\n\nWindows 10 RS1 introduced support for ANSI escape codes.",
        "deprecated -|and only supported by the deprecated `setColor` API|-",
    );
}

test "read: a removal version, in the same paragraph" {
    try expectRead("Deprecated, to be removed after 0.18.0", "deprecated -|-|after 0.18.0");
    try expectRead("Deprecated; to be removed in 0.18.0. Check for relevant tags instead.", "deprecated -|Check for relevant tags instead|in 0.18.0");
    try expectRead("Deprecated; to be removed in 0.18.0. Use `isAarch64` instead.", "deprecated isAarch64|-|in 0.18.0");
    try expectRead("Deprecated in favor of `@typeInfo`.  To be removed after 0.17.0 is tagged.", "deprecated @typeInfo|-|after 0.17.0");
    try expectRead("Deprecated; use readAllocAll. to be removed after 0.17.", "deprecated -|use readAllocAll|after 0.17");
    try expectRead("Deprecated; use `zigTriple` instead. Will be removed in 0.18.0.", "deprecated zigTriple|-|in 0.18.0");
    try expectRead("Deprecated; will be removed in 0.19.0. Use `.n32`.", "deprecated .n32|-|in 0.19.0");
    try expectRead("Deprecated; use `lang`.\nTo be removed after Zig 0.17.0.", "deprecated lang|-|after 0.17.0");
    try expectRead(
        "Deprecated in favor of `std.lang.Optimize.runtimeSafety`, to be removed after 0.18.0\n\nReturns whether the standard library has safety checks enabled, found via `x`.",
        "deprecated std.lang.Optimize.runtimeSafety|-|after 0.18.0",
    );
}

test "read: no replacement, or more than one name: the sentence is kept" {
    try expectRead("Deprecated.", "deprecated -|-|-");
    try expectRead("Deprecated", "deprecated -|-|-");
    try expectRead(
        "Deprecated. This function has an awkward API that is too easy to use incorrectly.",
        "deprecated -|This function has an awkward API that is too easy to use incorrectly|-",
    );
    try expectRead(
        "Deprecated: use `DynamicManaged` or `Dynamic` (will need to update callsites).",
        "deprecated -|use `DynamicManaged` or `Dynamic` (will need to update callsites)|-",
    );
    try expectRead(
        "Deprecated; use `sendManyTimeout` with a timeout of `.none`.\n\nIf this function returns an error, some of `messages` may be sent.",
        "deprecated -|use `sendManyTimeout` with a timeout of `.none`|-",
    );
    try expectRead(
        "Deprecated. This functionality will be moved to an external package:\nhttps://codeberg.org/ziglang/rc\n\nEmbed a `.manifest` file.",
        "deprecated -|This functionality will be moved to an external package: https://codeberg.org/ziglang/rc|-",
    );
}

test "read: the word later in the doc, about the declaration itself" {
    try expectRead(
        "This Run step is running a zig unit test binary and will communicate\nextra metadata over the IPC protocol.\nDeprecated, use `.protocol`.",
        "deprecated .protocol|-|-",
    );
    try expectRead(
        "A bit set with runtime-known size.\n\nDeprecated in favor of `Dynamic` which accepts an `Allocator`\nas a parameter when needed instead of storing it.",
        "deprecated -|in favor of `Dynamic` which accepts an `Allocator` as a parameter when needed instead of storing it|-",
    );
    try expectRead(
        "Copy all of source into dest at position 0.\nIf the slices overlap, dest.ptr must be <= src.ptr.\nThis function is deprecated; use @memmove instead.",
        "deprecated -|use @memmove instead|-",
    );
}

test "read: a way of using it, not the declaration" {
    try expectRead("Default initialization of this struct is deprecated; use `.init` instead.", "usage -|-|-");
    try expectRead("Inner state of ArenaAllocator.\n\nDefault initialization of this struct is deprecated; use `.empty` instead.", "usage -|-|-");
    try expectRead("A map keyed by an enum.\n\nDefault initialization is deprecated; use .empty instead.", "usage -|-|-");
}

test "read: the word about something else is not ours" {
    try expectRead("COFF line numbers have been removed. This flag is deprecated and should be zero.", "foreign -|-|-");
    try expectRead("gateway^2 (deprecated)", "foreign -|-|-");
    try expectRead("deprecated QinQ VLAN [ NOT AN OFFICIALLY REGISTERED ID ]", "foreign -|-|-");
    try expectRead("deprecated, see struct io_uring_rsrc_update", "foreign -|-|-");
    try expectRead("Start of 'hold' seq; dump so_temp, deprecated", "foreign -|-|-");
    try expectRead("Set if bit0 is deprecated", "foreign -|-|-");
    try expectRead("The following right is intended for DTC's use only; it will be deprecated.", "foreign -|-|-");
    try expectRead("Deprecated, but still needed to read old bitcode files.\nDEPLIB:      [strchr x N]", "foreign -|-|-");
    try expectRead("Returns the index of the first match.", "none");
    try expectRead("", "none");
}

test "readTombstone: a compile error that says where the name went" {
    const moved = readTombstone("This function has been moved to std.Io.net.HostName.fromUri").?;
    try std.testing.expectEqual(.tombstone, moved.class);
    try std.testing.expectEqualStrings("This function has been moved to std.Io.net.HostName.fromUri", moved.reason.?);

    const in_favor = readTombstone("deprecated in favor of @typeInfo").?;
    try std.testing.expectEqualStrings("deprecated in favor of @typeInfo", in_favor.reason.?);
    try std.testing.expectEqual(null, in_favor.replacement);

    const two = readTombstone("Deprecated: choose between `CHAR` or `WCHAR` directly instead.").?;
    try std.testing.expectEqual(null, two.replacement);

    // A compile error that is not about a name that went.
    try std.testing.expectEqual(null, readTombstone("unsupported target"));
}

/// The words a project's doc line can start a deprecation with: std's,
/// and the ways a project writes it that std does not, read as std's.
const project_forms = [_][]const u8{ "Deprecated", "DEPRECATED", "@deprecated", "@Deprecated" };

/// The form of `project_forms` that `line`, its spaces trimmed, starts a
/// deprecation with, if it does. A project uses the word as an adjective
/// where std does not ("Deprecated options are left out", "DEPRECATED_ENTRY
/// is the bit..."), so one rule for every form: the word must end where
/// the form does, and what follows it, past spaces, must be the line's
/// end, punctuation, or "in favor of". A tag, `@deprecated`, may also be
/// followed by words, as such tags are written: `@deprecated use next`.
fn projectForm(line: []const u8) ?[]const u8 {
    const form = for (project_forms) |form| {
        if (std.mem.startsWith(u8, line, form)) break form;
    } else return null;
    const after = line[form.len..];
    if (after.len > 0 and (std.ascii.isAlphanumeric(after[0]) or after[0] == '_')) return null;
    const rest = std.mem.trimStart(u8, after, " ");
    if (rest.len == 0 or std.mem.findScalar(u8, ".:;,!-", rest[0]) != null or std.mem.startsWith(u8, rest, "in favor of")) return form;
    return if (form[0] == '@') form else null;
}

/// `doc` with each line that starts a deprecation as a project may,
/// `DEPRECATED:` or `@deprecated`, starting as std's do. Allocated with
/// `arena`.
fn widened(arena: Allocator, doc: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, doc, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.append(arena, '\n');
        first = false;
        const trimmed = std.mem.trimStart(u8, line, " ");
        const form = projectForm(trimmed) orelse "Deprecated";
        if (std.mem.eql(u8, form, "Deprecated")) {
            try out.appendSlice(arena, line);
            continue;
        }
        try out.appendSlice(arena, "Deprecated");
        try out.appendSlice(arena, trimmed[form.len..]);
    }
    return out.items;
}

test "widened: a project's DEPRECATED and @deprecated read as std's Deprecated" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const upper = (try read(arena, try widened(arena, "Parses it.\nDEPRECATED: use `parseFast`."))).?;
    try std.testing.expectEqual(.deprecated, upper.class);
    try std.testing.expectEqualStrings("parseFast", upper.replacement.?);
    const tag = (try read(arena, try widened(arena, "@deprecated use `next`"))).?;
    try std.testing.expectEqualStrings("next", tag.replacement.?);
    // A line that only says the word is left as it is.
    try std.testing.expectEqualStrings("not deprecated here", try widened(arena, "not deprecated here"));
    // Nor is a word that runs on: it starts no deprecation.
    try std.testing.expectEqualStrings("DEPRECATED_ENTRY is the bit.", try widened(arena, "DEPRECATED_ENTRY is the bit."));
}

/// What a project's doc comment `doc` says of deprecation: marked when a
/// line says the name itself is deprecated, or starts a deprecation as
/// `projectForm` reads one.
pub fn readProject(arena: Allocator, doc: []const u8) Allocator.Error!?Marker {
    var lines = std.mem.splitScalar(u8, doc, '\n');
    var marks = false;
    while (lines.next()) |raw| {
        const line = std.mem.trimStart(u8, raw, " ");
        if (itself(line) != null or projectForm(line) != null) marks = true;
    }
    if (!marks) return if (std.ascii.findIgnoreCase(doc, word) != null) .{ .class = .foreign } else null;
    return read(arena, try widened(arena, doc));
}

test "readProject: the word as a marker, and not as an adjective" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "Deprecated: use `b`.", "Deprecated.", "Deprecated; use `b`", "Deprecated in favor of `b`.", "DEPRECATED - use `b`", "Deprecated - use `b`.", "DEPRECATED", "@deprecated use `b`", "@Deprecated", "Parses.\nThis function is deprecated; use `b`." }) |doc| {
        const marker = (try readProject(arena, doc)).?;
        try std.testing.expectEqual(.deprecated, marker.class);
    }
    // The word run on into another, and a capital adjective: one rule
    // for every form, a tag aside.
    for ([_][]const u8{ "Deprecated compact suffixes such as `u64`.", "Deprecated options are left out.", "Deprecated in C23", "The flag that marks a field deprecated.", "DEPRECATED_ENTRY is the bit the header sets on an entry that is obsolete.", "DEPRECATED options are left out of the list.", "DEPRECATEDLY", "DEPRECATED use `b`", "@deprecatedFoo is a tag." }) |doc| {
        try std.testing.expectEqual(.foreign, (try readProject(arena, doc)).?.class);
    }
}
