//! Full test suite (macOS hosts: `zig build test`).

test {
    _ = @import("jsonw.zig");
    _ = @import("http.zig");
    _ = @import("server.zig");
    _ = @import("sys_tests.zig");
    _ = @import("ops_tests.zig");
}
