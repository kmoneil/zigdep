//! Array multiplication no longer parses: the parser's error says only
//! that `*` has whitespace on one side, and the hint says what it was.

pub const zeros = [_]u8{0} ** 4;

// error
//
// :4:28: error: binary operator '*' has whitespace on one side, but not the other
//     hint: array multiplication, a ** n, was removed in 0.17.0: write @splat
