//! `usingnamespace` no longer parses.

pub usingnamespace @import("std");

// error
//
// :3:5: error: expected function or variable declaration after pub
//     hint: usingnamespace was removed in 0.15.1: write each declaration where it is declared
