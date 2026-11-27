//! Wire protocol shared with `packages/core/src/io/helper`.
//!
//! Bump `protocol` only for incompatible changes. Additive ops do not need a
//! bump; core declares the range it accepts and falls back to shell commands
//! when the running helper is older.

pub const version = "0.1.0";

pub const protocol: u32 = 1;

/// Request body limit. `writeText` sends the file content inside JSON.
pub const max_body_bytes: usize = 16 * 1024 * 1024;

/// Request head limit (request line + headers).
pub const max_head_bytes: usize = 8 * 1024;

/// Response body limit. Directory listings are the largest response.
pub const max_response_bytes: usize = 4 * 1024 * 1024;

/// Socket read timeout for a single client connection, in seconds.
pub const client_timeout_s = 10;
