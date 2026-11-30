/// Flags that name an optimize mode by the declarations std.lang.Optimize
/// deprecates with fromString, which reads them: std.Build for
/// -Doptimize=, the compiler for -O.
pub const argv = [_][]const u8{ "zig", "build-exe", "-OReleaseSafe", "m.zig" };
pub const flag = "-Doptimize=ReleaseFast";
pub const small = "-OReleaseSmall";
pub const debug = "-Doptimize=Debug";

/// Not reported: the modes' own names, a name with nothing around it, a
/// flag with more after it, and names that are no mode.
pub const fine = [_][]const u8{ "-Osafe", "-Doptimize=fast", "ReleaseSafe", "-O", "-OReleaseSafe ", "-ODebug2", "-Drelease=ReleaseSafe" };

// error
//
// :4:53: error: deprecated: std.lang.Optimize.ReleaseSafe in "-OReleaseSafe", use "-Osafe"
// :5:18: error: deprecated: std.lang.Optimize.ReleaseFast in "-Doptimize=ReleaseFast", use "-Doptimize=fast"
// :6:19: error: deprecated: std.lang.Optimize.ReleaseSmall in "-OReleaseSmall", use "-Osmall"
// :7:19: error: deprecated: std.lang.Optimize.Debug in "-Doptimize=Debug", use "-Doptimize=debug"
