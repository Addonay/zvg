//! Port of resvg/crates/svgtypes/src/error.rs.
//!
//! Rust carries the byte offset in `UnexpectedData` and `InvalidNumber`.
//! Zig error sets carry no payload, so the offset is dropped here.

/// A parsing error.
pub const Error = error{
    /// The text ends too early.
    UnexpectedEnd,
    /// Unexpected data at some byte offset.
    UnexpectedData,
    /// An invalid number at some byte offset.
    InvalidNumber,
    /// An invalid value.
    InvalidValue,
};
