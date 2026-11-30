//! The capture of `errdefer` no longer parses.

pub fn f() !void {
    errdefer |err| g(err);
}

pub fn g(err: anyerror) void {
    _ = err;
}

// error
//
// :4:14: error: expected block or expression, found '|'
//     hint: the capture of errdefer, |err|, was removed in 0.17.0: write a function whose error is caught with catch |err|
