//! The root the case corpus is compiled under (src/cases.zig): it refers to
//! every pub declaration of the case, so the compiler analyses each of the
//! case's functions, and a name the case uses that is gone is an error on
//! the line that uses it.

/// What the build runner declares in its root, with no package in it: a
/// case that is a build script asks std.Build for a dependency, and
/// std.Build looks it up here.
pub const dependencies = struct {
    pub const packages = struct {};
    pub const root_deps: []const struct { []const u8, []const u8 } = &.{};
};

comptime {
    const case = @import("case");
    for (@typeInfo(case).@"struct".decl_names) |name| _ = &@field(case, name);
}
