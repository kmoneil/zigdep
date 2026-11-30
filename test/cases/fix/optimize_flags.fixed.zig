/// Flags that name an optimize mode by the declarations std.lang.Optimize
/// deprecates with fromString, which reads them: std.Build for
/// -Doptimize=, the compiler for -O.
pub const argv = [_][]const u8{ "zig", "build-exe", "-Osafe", "m.zig" };
pub const flag = "-Doptimize=fast";
pub const small = "-Osmall";
pub const debug = "-Doptimize=debug";

/// Not reported: the modes' own names, a name with nothing around it, a
/// flag with more after it, and names that are no mode.
pub const fine = [_][]const u8{ "-Osafe", "-Doptimize=fast", "ReleaseSafe", "-O", "-OReleaseSafe ", "-ODebug2", "-Drelease=ReleaseSafe" };

// compile
