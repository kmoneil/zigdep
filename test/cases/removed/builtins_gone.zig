//! Builtin functions the language no longer has: each still parses as a
//! call, and is reported as `removed` with what the release notes say to
//! write, when the std in use does not list it.

pub const Byte = @Type(.{ .int = .{ .signedness = .unsigned, .bits = 8 } });

pub fn rarely() void {
    @setCold(true);
}

pub fn barrier() void {
    @fence(.seq_cst);
}

pub fn aligned() void {
    @setAlignStack(16);
}

// error
//
// :5:18: error: removed: @Type was removed in 0.16.0, use @Int, @Struct, @Union, @Enum, @Pointer, @Fn, @Tuple or @EnumLiteral
// :8:5: error: removed: @setCold was removed in 0.14.0, use @branchHint(.cold)
// :12:5: error: removed: @fence was removed in 0.14.0, use an atomic operation with a stronger ordering
// :16:5: error: removed: @setAlignStack was removed in 0.14.0, use the stack alignment of the function's calling convention
