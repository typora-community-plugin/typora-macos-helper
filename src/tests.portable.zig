//! Tests that run on any host (Windows/Linux/macOS) and do not touch POSIX
//! sockets, so `zig build test` still works while developing outside macOS.

test {
    _ = @import("jsonw.zig");
    _ = @import("http.zig");
}
