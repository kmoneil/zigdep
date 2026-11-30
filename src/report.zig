//! What zigdep reports, and how it writes it. The text form is
//! `path:line:col: <rule>: <message>`, then the hint, when there is one, on
//! its own line. An allow comment that suppresses nothing has `allow` in
//! the rule's place, and a parse error `error`. For CI and for programs the
//! same reports can be written as GitHub Actions workflow commands or as
//! JSON, whose fields `docs/output.md` lists.

const std = @import("std");
const Ast = std.zig.Ast;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const markers = @import("markers.zig");

/// Every rule, by the one lowercase word that names it in reports and in
/// allow comments.
pub const Rule = enum {
    /// A use of a name the Zig in use marks deprecated: it still compiles.
    deprecated,
    /// A use of a name the Zig in use no longer has: it does not compile.
    removed,
};

/// Every rule's name, for a message that lists them.
pub const rule_names = names: {
    var names: []const u8 = "";
    for (std.enums.values(Rule)) |r| names = names ++ (if (names.len > 0) ", " else "") ++ @tagName(r);
    break :names names;
};

/// How a finding knows what the name it reports is.
pub const Confidence = enum {
    /// Every name in the path was looked up in the std in use.
    exact,
    /// The type of a value the name is reached through was worked out from
    /// what the file says of it.
    inferred,
};

/// One report: of a rule, or of an allow comment that suppresses nothing.
pub const Finding = struct {
    /// The byte in the source the report points at.
    offset: usize,
    kind: Kind,
    /// What is used and what to use in its place.
    message: []const u8,
    /// One more line: when the name goes, or what to do about it.
    hint: ?[]const u8 = null,
    /// The name used, as a path from its module: `std.mem.indexOf`. Null
    /// for a report about an allow comment.
    item: ?[]const u8 = null,
    /// What to write in its place, when std says: a path, or its words.
    replacement: ?[]const u8 = null,
    /// When std says the name goes.
    removal: ?markers.Removal = null,
    /// The first release the history has marking it deprecated.
    since: ?[]const u8 = null,
    confidence: ?Confidence = null,
    /// The rewrite `--fix` makes, when it makes one.
    fix: ?Fix = null,
    /// Why `--fix` makes none. Null for a report about an allow comment.
    left: ?Left = null,

    /// What a report is of: a rule broken, or an allow comment that
    /// suppresses nothing.
    pub const Kind = enum { deprecated, removed, allow };

    /// Bytes `start` up to `end` of the source become `text`.
    pub const Fix = struct { start: usize, end: usize, text: []const u8 };

    /// Why a use is left for a person: a rewrite is made only where it
    /// cannot change what the code means.
    pub const Left = enum {
        /// The type of the value it is reached through was worked out,
        /// not looked up.
        inferred,
        /// `zig fmt` rewrites it: `@intFromEnum`, `@enumFromInt`.
        builtin,
        /// std names nothing to write in its place.
        no_replacement,
        /// What replaces it is another declaration, not this one under a
        /// new name: its arguments or its result may differ.
        not_a_rename,
        /// The new name is in another part of std, and the file has no
        /// name in scope to write it from.
        no_name_in_scope,
        /// The name is gone from this Zig: the history says what replaced
        /// it, and what replaced it is seldom the same declaration.
        removed,
        /// The name is not in the standard library read: `--zig` judged
        /// it against a release that has it.
        not_read,
        /// What replaces it depends on the kind of type it is given, which
        /// the file does not say: `std.meta.fieldNames(T)`.
        kind_unknown,
        /// The rewrite would take out a use of a name local to the
        /// function, and with its last use Zig rejects the file.
        local_name,
        /// The rewrite would read an argument twice, and reading it may
        /// do more: `std.mem.copyForwards(T, dest, f())` to `@memmove`.
        read_twice,
        /// The rewrite would read the arguments in another order, and more
        /// than one does more than be read: `run.addPrefixedArtifactArg(p(),
        /// a())` to `run.addArtifactArg2(a(), .{ .prefix = p() })`.
        reordered,

        /// Why, as `--fix`'s line on stderr says it.
        pub fn text(left: Left) []const u8 {
            return switch (left) {
                .inferred => "reached through a value",
                .builtin => "a builtin function",
                .no_replacement => "no replacement named",
                .not_a_rename => "not a rename",
                .no_name_in_scope => "no name in scope for the new path",
                .removed => "gone from this Zig",
                .not_read => "not in the standard library read",
                .kind_unknown => "the kind of type not known",
                .local_name => "a local name it would leave unused",
                .read_twice => "an argument it would read twice",
                .reordered => "arguments it would read in another order",
            };
        }
    };

    /// The rule an allow comment would name to suppress it. None for a
    /// report about an allow comment, which nothing can suppress.
    pub fn rule(finding: Finding) ?Rule {
        return switch (finding.kind) {
            .deprecated => .deprecated,
            .removed => .removed,
            .allow => null,
        };
    }
};

/// Where byte `offset` of `source` is, counted as `Ast.tokenLocation`
/// counts: lines and columns from 0, a column a byte. It counts the lines
/// from the start: for each of a file's findings, `Locator`.
pub fn location(source: []const u8, offset: usize) Ast.Location {
    var from_start: Locator = .{ .source = source };
    return from_start.at(offset);
}

/// Where the line byte `offset` of `source` is on starts: a scan back
/// over that line alone.
pub fn lineStart(source: []const u8, offset: usize) usize {
    return if (std.mem.findScalarLast(u8, source[0..offset], '\n')) |i| i + 1 else 0;
}

/// `location` for offsets asked in order, as a file's findings are
/// written: it counts only the lines between one and the next, so they
/// cost the file once rather than once each.
pub const Locator = struct {
    source: []const u8,
    /// The last offset asked about, and its line.
    offset: usize = 0,
    line: usize = 0,

    /// Where byte `offset` is, from the last offset asked or from the start.
    pub fn at(l: *Locator, offset: usize) Ast.Location {
        // Asked out of order: from the start again.
        if (offset < l.offset) l.* = .{ .source = l.source };
        l.line += std.mem.countScalar(u8, l.source[l.offset..offset], '\n');
        l.offset = offset;
        const line_start = lineStart(l.source, offset);
        return .{
            .line = l.line,
            .column = offset - line_start,
            .line_start = line_start,
            .line_end = std.mem.findScalarPos(u8, l.source, offset, '\n') orelse l.source.len,
        };
    }
};

/// `loc` is where `finding.offset` is, from `location`.
pub fn write(w: *Writer, path: []const u8, loc: Ast.Location, finding: Finding) Writer.Error!void {
    try w.print("{s}:{d}:{d}: {t}: {s}\n", .{ path, loc.line + 1, loc.column + 1, finding.kind, finding.message });
    if (finding.hint) |hint| try w.print("    hint: {s}\n", .{hint});
}

/// The location and message `zig ast-check` gives for the same error.
/// `hint`, when there is one, is the second line: what gone syntax the
/// error is about.
pub fn writeParseError(w: *Writer, path: []const u8, tree: Ast, parse_error: Ast.Error, hint: ?[]const u8) Writer.Error!void {
    const loc = tree.tokenLocation(0, parse_error.token);
    const column = loc.column + tree.errorOffset(parse_error);
    try w.print("{s}:{d}:{d}: error: ", .{ path, loc.line + 1, column + 1 });
    try tree.renderError(parse_error, w);
    try w.writeByte('\n');
    if (hint) |text| try w.print("    hint: {s}\n", .{text});
}

/// How a run writes its reports: text, GitHub Actions workflow commands,
/// which annotate a pull request's diff, or one JSON array.
pub const Format = enum { text, github, json };

/// How many reports of each kind a run wrote, for `--summary`.
pub const Tally = struct {
    /// Each rule's findings, and the allow comments that suppress nothing.
    findings: std.EnumArray(Finding.Kind, usize) = .initFill(0),
    parse_errors: usize = 0,

    /// `no findings`, or `3 findings (deprecated 2, allow 1)`, in the
    /// order the rules are listed, then `allow`, then parse errors as
    /// `error`.
    pub fn format(t: Tally, w: *Writer) Writer.Error!void {
        var total = t.parse_errors;
        for (std.enums.values(Finding.Kind)) |kind| total += t.findings.get(kind);
        if (total == 0) return w.writeAll("no findings");
        try w.print("{d} finding{s} (", .{ total, if (total == 1) "" else "s" });
        var separator: []const u8 = "";
        for (std.enums.values(Finding.Kind)) |kind| {
            const n = t.findings.get(kind);
            if (n == 0) continue;
            try w.print("{s}{t} {d}", .{ separator, kind, n });
            separator = ", ";
        }
        if (t.parse_errors > 0) try w.print("{s}error {d}", .{ separator, t.parse_errors });
        try w.writeByte(')');
    }
};

/// One report as the JSON form holds it. `docs/output.md` lists these
/// fields, and a test holds the two to each other.
const Entry = struct {
    path: []const u8,
    /// From 1, as is `column`, a byte.
    line: usize,
    column: usize,
    /// A rule's name, `allow`, or `error` for a parse error.
    rule: []const u8,
    item: ?[]const u8 = null,
    replacement: ?[]const u8 = null,
    removal: ?markers.Removal = null,
    /// The first release the history has marking the name deprecated:
    /// `0.16.0`, or `0.11.0` for one marked from the first it read.
    since: ?[]const u8 = null,
    confidence: ?Confidence = null,
    /// Whether `--fix` rewrites it.
    fixable: bool = false,
    message: []const u8,
    hint: ?[]const u8 = null,
    /// The Zig release the code was judged against, when known.
    zig: ?[]const u8 = null,

    /// Writes the entry as `std.json` would, but a string that is not
    /// UTF-8 as a string still: std.json writes such a slice as an array
    /// of its bytes, and a path on Linux can be any bytes but `/` and NUL.
    pub fn jsonStringify(e: Entry, jw: *std.json.Stringify) !void {
        try jw.beginObject();
        inline for (@typeInfo(Entry).@"struct".field_names) |name| {
            try jw.objectField(name);
            const value = @field(e, name);
            switch (@TypeOf(value)) {
                []const u8 => try writeText(jw, value),
                ?[]const u8 => if (value) |text| try writeText(jw, text) else try jw.write(null),
                else => try jw.write(value),
            }
        }
        try jw.endObject();
    }
};

/// `text` as a JSON string, each byte of it that is not part of a UTF-8
/// sequence written as U+FFFD.
fn writeText(jw: *std.json.Stringify, text: []const u8) !void {
    if (std.unicode.utf8ValidateSlice(text)) return jw.write(text);
    try jw.beginWriteRaw();
    const w = jw.writer;
    try w.writeByte('"');
    var rest = text;
    while (rest.len > 0) {
        const valid = utf8Prefix(rest);
        try std.json.Stringify.encodeJsonStringChars(rest[0..valid], jw.options, w);
        if (valid == rest.len) break;
        try w.writeAll(&std.unicode.replacement_character_utf8);
        rest = rest[valid + 1 ..];
    }
    try w.writeByte('"');
    jw.endWriteRaw();
}

/// How many bytes `bytes` starts with that are whole UTF-8 sequences.
fn utf8Prefix(bytes: []const u8) usize {
    var at: usize = 0;
    while (at < bytes.len) {
        const len = std.unicode.utf8ByteSequenceLength(bytes[at]) catch return at;
        if (at + len > bytes.len) return at;
        if (!std.unicode.utf8ValidateSlice(bytes[at..][0..len])) return at;
        at += len;
    }
    return at;
}

/// Writes every report of a run in one format, and counts them. Call
/// `begin` before the first and `end` after the last: JSON needs its
/// brackets.
pub const Out = struct {
    w: *Writer,
    format: Format,
    count: usize = 0,
    tally: Tally = .{},
    /// The Zig release the code is judged against, for JSON: `--zig`'s,
    /// or that of the std read, when known.
    zig: ?[]const u8 = null,

    /// Reports written to `w` in `format`.
    pub fn init(w: *Writer, format: Format) Out {
        return .{ .w = w, .format = format };
    }

    /// Before the first report: JSON's opening bracket.
    pub fn begin(out: *Out) Writer.Error!void {
        if (out.format == .json) try out.w.writeByte('[');
    }

    /// After the last report: JSON's closing bracket.
    pub fn end(out: *Out) Writer.Error!void {
        if (out.format == .json) try out.w.writeAll(if (out.count > 0) "\n]\n" else "]\n");
    }

    /// `loc` is where `f.offset` is, from `location`.
    pub fn finding(out: *Out, path: []const u8, loc: Ast.Location, f: Finding) Writer.Error!void {
        out.tally.findings.getPtr(f.kind).* += 1;
        if (out.format == .text) {
            out.count += 1;
            return write(out.w, path, loc, f);
        }
        try out.entry(.{
            .path = path,
            .line = loc.line + 1,
            .column = loc.column + 1,
            .rule = @tagName(f.kind),
            .item = f.item,
            .replacement = f.replacement,
            .removal = f.removal,
            .since = f.since,
            .confidence = f.confidence,
            .fixable = f.fix != null,
            .message = f.message,
            .hint = f.hint,
            .zig = out.zig,
        });
    }

    /// `gpa` holds the message while it is written, in the formats that
    /// escape it.
    pub fn parseError(out: *Out, gpa: Allocator, path: []const u8, tree: Ast, parse_error: Ast.Error, hint: ?[]const u8) (Allocator.Error || Writer.Error)!void {
        out.tally.parse_errors += 1;
        if (out.format == .text) {
            out.count += 1;
            return writeParseError(out.w, path, tree, parse_error, hint);
        }
        const loc = tree.tokenLocation(0, parse_error.token);
        var message: Writer.Allocating = .init(gpa);
        defer message.deinit();
        tree.renderError(parse_error, &message.writer) catch return error.OutOfMemory;
        try out.entry(.{
            .path = path,
            .line = loc.line + 1,
            .column = loc.column + tree.errorOffset(parse_error) + 1,
            .rule = "error",
            .message = message.written(),
            .hint = hint,
            .zig = out.zig,
        });
    }

    /// One report in the GitHub or JSON form.
    fn entry(out: *Out, e: Entry) Writer.Error!void {
        defer out.count += 1;
        const w = out.w;
        switch (out.format) {
            .text => unreachable,
            .github => {
                try w.writeAll("::error file=");
                try writeGithub(w, e.path, .path);
                try w.print(",line={d},col={d},title=zigdep {s}::", .{ e.line, e.column, e.rule });
                try writeGithub(w, e.message, .message);
                if (e.hint) |hint| {
                    try w.writeAll(". hint: ");
                    try writeGithub(w, hint, .message);
                }
                try w.writeByte('\n');
            },
            .json => {
                try w.writeAll(if (out.count == 0) "\n" else ",\n");
                try std.json.Stringify.value(e, .{}, w);
            },
        }
    }
};

/// GitHub's escaping for a workflow command: `%`, CR and LF anywhere, and
/// `:` and `,` in a property, where they would end it. A path is written
/// with `/`, as GitHub names files.
fn writeGithub(w: *Writer, text: []const u8, part: enum { path, message }) Writer.Error!void {
    for (text) |c| switch (c) {
        '%' => try w.writeAll("%25"),
        '\r' => try w.writeAll("%0D"),
        '\n' => try w.writeAll("%0A"),
        ':' => try w.writeAll(if (part == .path) "%3A" else ":"),
        ',' => try w.writeAll(if (part == .path) "%2C" else ","),
        '\\' => try w.writeByte(if (part == .path) '/' else '\\'),
        else => try w.writeByte(c),
    };
}

/// The reports for `source` in `format`, as one run of one file writes
/// them: its parse errors, or a deprecated name at its `indexOf`, one with
/// every field at its `Mode`, and an allow comment at its start.
pub fn expectFormat(format: Format, path: []const u8, source: [:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var buffer: Writer.Allocating = .init(gpa);
    defer buffer.deinit();
    try writeSample(gpa, &buffer.writer, format, path, source);
    try std.testing.expectEqualStrings(expected, buffer.written());
}

/// For tests: `expectFormat`'s reports, written to `w`.
pub fn writeSample(gpa: Allocator, w: *Writer, format: Format, path: []const u8, source: [:0]const u8) !void {
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    var out: Out = .init(w, format);
    try out.begin();
    for (tree.errors) |parse_error| try out.parseError(gpa, path, tree, parse_error, null);
    if (tree.errors.len == 0) {
        const index_of = std.mem.find(u8, source, "indexOf").?;
        try out.finding(path, location(source, index_of), .{
            .offset = index_of,
            .kind = .deprecated,
            .message = "std.mem.indexOf, use std.mem.find",
            .item = "std.mem.indexOf",
            .replacement = "std.mem.find",
            .confidence = .exact,
            .fix = .{ .start = index_of, .end = index_of + "indexOf".len, .text = "find" },
        });
        const mode = std.mem.find(u8, source, "Mode").?;
        try out.finding(path, location(source, mode), .{
            .offset = mode,
            .kind = .deprecated,
            .message = "std.Mode: 100% gone, soon",
            .hint = "to be removed after 0.18.0",
            .item = "std.Mode",
            .removal = .{ .when = .after, .version = "0.18.0" },
            .confidence = .exact,
        });
        try out.finding(path, location(source, 0), .{
            .offset = 0,
            .kind = .allow,
            .message = "names no rule, so it suppresses nothing",
            .hint = "write it, then",
        });
    }
    try out.end();
}

const sample = "const i = std.mem.indexOf;\nconst m: std.Mode = 1;\n";

test "Out: text is what write and writeParseError give" {
    try expectFormat(.text, "src/a.zig", sample,
        \\src/a.zig:1:19: deprecated: std.mem.indexOf, use std.mem.find
        \\src/a.zig:2:14: deprecated: std.Mode: 100% gone, soon
        \\    hint: to be removed after 0.18.0
        \\src/a.zig:1:1: allow: names no rule, so it suppresses nothing
        \\    hint: write it, then
        \\
    );
    try expectFormat(.text, "src/bad.zig", "fn f( {}\n",
        \\src/bad.zig:1:7: error: expected type expression, found '{'
        \\
    );
}

test "Out: github workflow commands, escaped" {
    try expectFormat(.github, "src\\a,b:c.zig", sample,
        \\::error file=src/a%2Cb%3Ac.zig,line=1,col=19,title=zigdep deprecated::std.mem.indexOf, use std.mem.find
        \\::error file=src/a%2Cb%3Ac.zig,line=2,col=14,title=zigdep deprecated::std.Mode: 100%25 gone, soon. hint: to be removed after 0.18.0
        \\::error file=src/a%2Cb%3Ac.zig,line=1,col=1,title=zigdep allow::names no rule, so it suppresses nothing. hint: write it, then
        \\
    );
    try expectFormat(.github, "src/bad.zig", "fn f( {}\n",
        \\::error file=src/bad.zig,line=1,col=7,title=zigdep error::expected type expression, found '{'
        \\
    );
}

test "Out: one JSON array, an object per report" {
    try expectFormat(.json, "src/a.zig", sample,
        \\[
        \\{"path":"src/a.zig","line":1,"column":19,"rule":"deprecated","item":"std.mem.indexOf","replacement":"std.mem.find","removal":null,"since":null,"confidence":"exact","fixable":true,"message":"std.mem.indexOf, use std.mem.find","hint":null,"zig":null},
        \\{"path":"src/a.zig","line":2,"column":14,"rule":"deprecated","item":"std.Mode","replacement":null,"removal":{"when":"after","version":"0.18.0"},"since":null,"confidence":"exact","fixable":false,"message":"std.Mode: 100% gone, soon","hint":"to be removed after 0.18.0","zig":null},
        \\{"path":"src/a.zig","line":1,"column":1,"rule":"allow","item":null,"replacement":null,"removal":null,"since":null,"confidence":null,"fixable":false,"message":"names no rule, so it suppresses nothing","hint":"write it, then","zig":null}
        \\]
        \\
    );
    try expectFormat(.json, "src/bad.zig", "fn f( {}\n",
        \\[
        \\{"path":"src/bad.zig","line":1,"column":7,"rule":"error","item":null,"replacement":null,"removal":null,"since":null,"confidence":null,"fixable":false,"message":"expected type expression, found '{'","hint":null,"zig":null}
        \\]
        \\
    );
    var buffer: Writer.Allocating = .init(std.testing.allocator);
    defer buffer.deinit();
    var out: Out = .init(&buffer.writer, .json);
    try out.begin();
    try out.end();
    try std.testing.expectEqualStrings("[]\n", buffer.written());

    // A path that is not UTF-8 is a string still: each stray byte U+FFFD,
    // and what is UTF-8 around it kept.
    try expectFormat(.json, "a\xffb\xc3\xa9\xe2.zig", "fn f( {}\n",
        \\[
        \\{"path":"a�bé�.zig","line":1,"column":7,"rule":"error","item":null,"replacement":null,"removal":null,"since":null,"confidence":null,"fixable":false,"message":"expected type expression, found '{'","hint":null,"zig":null}
        \\]
        \\
    );
}

test "Tally: nothing, one, and several kinds in the rules' order" {
    var t: Tally = .{};
    try std.testing.expectFmt("no findings", "{f}", .{t});
    t.findings.set(.removed, 1);
    try std.testing.expectFmt("1 finding (removed 1)", "{f}", .{t});
    t.findings.set(.deprecated, 2);
    t.findings.set(.allow, 1);
    t.parse_errors = 1;
    try std.testing.expectFmt("5 findings (deprecated 2, removed 1, allow 1, error 1)", "{f}", .{t});
}

test "location: counted as Ast.tokenLocation counts" {
    const source = "fn f() []const u8 {\n\treturn &.{g()};\n}\n";
    var tree = try Ast.parse(std.testing.allocator, source, .{});
    defer tree.deinit(std.testing.allocator);
    for (0..tree.tokens.len) |i| {
        const token: Ast.TokenIndex = @intCast(i);
        try std.testing.expectEqual(tree.tokenLocation(0, token), location(source, tree.tokenStart(token)));
    }
    // A Locator asked in order, then out of it, says the same.
    var locator: Locator = .{ .source = source };
    for (0..tree.tokens.len) |i| {
        const token: Ast.TokenIndex = @intCast(i);
        try std.testing.expectEqual(tree.tokenLocation(0, token), locator.at(tree.tokenStart(token)));
    }
    try std.testing.expectEqual(tree.tokenLocation(0, 2), locator.at(tree.tokenStart(2)));
}
