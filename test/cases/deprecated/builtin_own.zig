//! A project's own `builtin` is not the compiler's module.

pub const Info = struct {
    os: u8,
    mode: u8,
};

/// A parameter of that name.
pub fn os(builtin: Info) u8 {
    return builtin.os;
}

pub const Target = struct {
    /// A field of that name.
    builtin: Info,

    pub fn mode(target: Target) u8 {
        return target.builtin.mode;
    }
};

// compile
