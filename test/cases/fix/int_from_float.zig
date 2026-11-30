//! `@intFromFloat` is `@trunc` itself, the language reference says: a
//! rename. Around a builtin that rounds, it goes: the rounding gives an
//! integer where the result is one.

pub fn truncated(x: f32) u32 {
    return @intFromFloat(x);
}

pub fn floored(x: f32) i32 {
    return @intFromFloat(@floor(x));
}

pub fn ceiled(x: f32) u8 {
    return @intFromFloat(@ceil(x * 2));
}

pub fn rounded(x: f64) i64 {
    return @intFromFloat(@round(x));
}

// error
//
// :6:12: error: deprecated: @intFromFloat, use @trunc
// :10:12: error: deprecated: @intFromFloat, use @trunc
// :14:12: error: deprecated: @intFromFloat, use @trunc
// :18:12: error: deprecated: @intFromFloat, use @trunc
