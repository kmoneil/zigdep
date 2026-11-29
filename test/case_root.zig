//! The root the case corpus is compiled under (src/cases.zig): it refers to
//! every pub declaration of the case, so the compiler analyses each of the
//! case's functions, and a name the case uses that is gone is an error on
//! the line that uses it.

comptime {
    const case = @import("case");
    for (@typeInfo(case).@"struct".decl_names) |name| _ = &@field(case, name);
}
