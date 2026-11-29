pub const Color = enum(u8) { red, green };

/// The three builtin functions the language reference marks deprecated.
pub fn old(color: Color, number: u8, ratio: f32) u32 {
    const tag: u8 = @intFromEnum(color);
    const back: Color = @enumFromInt(number & 1);
    const whole: u32 = @intFromFloat(ratio);
    return tag + @intFromEnum(back) + whole;
}

/// What they became, and a builtin that is not one of them.
pub fn new(color: Color, number: u8, ratio: f32) u32 {
    const tag: u8 = @backingInt(color);
    const back: Color = @fromBackingInt(@intCast(number & 1));
    const whole: u32 = @trunc(ratio);
    return tag + @backingInt(back) + whole + @as(u32, @intCast(number));
}

// error
//
// :5:21: error: deprecated: @intFromEnum, use @backingInt or @bitCast
// :6:25: error: deprecated: @enumFromInt, use @fromBackingInt or @bitCast
// :7:24: error: deprecated: @intFromFloat, use @trunc
// :8:18: error: deprecated: @intFromEnum, use @backingInt or @bitCast
