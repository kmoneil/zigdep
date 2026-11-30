//! `void{}` still parses, as any `T{}` does, and no longer compiles: `{}`
//! is the void value.

pub const nothing = void{};

// error
//
// :4:21: error: removed: void{} was removed in 0.17.0, use {}
