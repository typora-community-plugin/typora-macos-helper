const std = @import("std");
const builtin = @import("builtin");
const jsonw = @import("jsonw.zig");
const ops = @import("ops.zig");
const sys = @import("sys.zig");

fn parseArgs(alloc: std.mem.Allocator, body: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, alloc, body, .{});
}

test "stat, list and writeText through dispatch" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;

    sys.init(std.testing.io);

    const alloc = std.testing.allocator;
    const base = "zig-out/ops-test-tree";

    sys.removeTree(alloc, base) catch {};
    defer sys.removeTree(alloc, base) catch {};
    try sys.makePath(base);

    var response_storage: [4096]u8 = undefined;
    var response: jsonw.Buf = .{ .buf = &response_storage };

    // writeText
    {
        const parsed = try parseArgs(alloc,
            \\{"path":"zig-out/ops-test-tree/greeting.txt","text":"hi"}
        );
        defer parsed.deinit();

        const result = ops.dispatch(alloc, "writeText", parsed.value.object, &response);
        try std.testing.expect(!result.shutdown);
        try std.testing.expect(!response.overflow);
    }

    // stat
    {
        const parsed = try parseArgs(alloc,
            \\{"path":"zig-out/ops-test-tree/greeting.txt"}
        );
        defer parsed.deinit();

        _ = ops.dispatch(alloc, "stat", parsed.value.object, &response);
        try std.testing.expect(std.mem.indexOf(u8, response.slice(), "\"exists\":true") != null);
        try std.testing.expect(std.mem.indexOf(u8, response.slice(), "\"isFile\":true") != null);
    }

    // list
    {
        const parsed = try parseArgs(alloc,
            \\{"path":"zig-out/ops-test-tree"}
        );
        defer parsed.deinit();

        _ = ops.dispatch(alloc, "list", parsed.value.object, &response);
        try std.testing.expect(std.mem.indexOf(u8, response.slice(), "\"greeting.txt\"") != null);
    }

    // remove
    {
        const parsed = try parseArgs(alloc,
            \\{"path":"zig-out/ops-test-tree/greeting.txt"}
        );
        defer parsed.deinit();

        _ = ops.dispatch(alloc, "remove", parsed.value.object, &response);
        try std.testing.expect(!(try sys.stat("zig-out/ops-test-tree/greeting.txt")).exists);
    }
}

test "unknown op and missing arguments are reported, not crashed" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    var response_storage: [1024]u8 = undefined;
    var response: jsonw.Buf = .{ .buf = &response_storage };

    {
        const parsed = try parseArgs(alloc, "{}");
        defer parsed.deinit();

        _ = ops.dispatch(alloc, "explode", parsed.value.object, &response);
        try std.testing.expect(std.mem.indexOf(u8, response.slice(), "\"unsupported\"") != null);
    }

    {
        const parsed = try parseArgs(alloc, "{}");
        defer parsed.deinit();

        _ = ops.dispatch(alloc, "writeText", parsed.value.object, &response);
        try std.testing.expect(std.mem.indexOf(u8, response.slice(), "\"bad_request\"") != null);
    }
}

test "shutdown is flagged" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    var response_storage: [256]u8 = undefined;
    var response: jsonw.Buf = .{ .buf = &response_storage };

    const parsed = try parseArgs(alloc, "{}");
    defer parsed.deinit();

    const result = ops.dispatch(alloc, "shutdown", parsed.value.object, &response);
    try std.testing.expect(result.shutdown);
}
