const std = @import("std");
const builtin = @import("builtin");
const daemon = @import("daemon.zig");
const protocol = @import("protocol.zig");
const runtime = @import("runtime.zig");
const server = @import("server.zig");
const sys = @import("sys.zig");

const usage =
    \\typora-helper — local filesystem helper for typora-community-plugin
    \\
    \\Usage:
    \\  typora-helper serve --data-dir <dir> [options]
    \\  typora-helper --version
    \\
    \\serve options:
    \\  --data-dir <dir>      Directory for runtime.json (required)
    \\  --port <port>         Listen port, 0 for an ephemeral port (default: 0)
    \\  --idle-timeout <sec>  Exit after this many idle seconds, 0 to never (default: 120)
    \\  --daemon              Detach and return once the helper is ready
    \\
;

pub const Config = struct {
    data_dir: []const u8 = "",
    port: u16 = 0,
    idle_timeout_s: u64 = 120,
    daemon: bool = false,
};

pub fn main(init: std.process.Init) !void {
    sys.init(init.io);

    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);

    if (args.len < 2) {
        log("{s}", .{usage});
        std.process.exit(2);
    }

    const command = args[1];

    if (std.mem.eql(u8, command, "--version") or std.mem.eql(u8, command, "-v")) {
        print("typora-helper {s} protocol {d}\n", .{ protocol.version, protocol.protocol });
        return;
    }

    if (std.mem.eql(u8, command, "--help") or std.mem.eql(u8, command, "-h")) {
        print("{s}", .{usage});
        return;
    }

    if (!std.mem.eql(u8, command, "serve")) {
        log("unknown command: {s}\n\n{s}", .{ command, usage });
        std.process.exit(2);
    }

    const config = parseServeArgs(args[2..]) orelse {
        log("invalid arguments\n\n{s}", .{usage});
        std.process.exit(2);
    };

    try serve(alloc, config);
}

fn parseServeArgs(args: []const [:0]const u8) ?Config {
    var config: Config = .{};

    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];

        if (std.mem.eql(u8, arg, "--daemon")) {
            config.daemon = true;
            continue;
        }

        if (index + 1 >= args.len) return null;
        const value = args[index + 1];
        index += 1;

        if (std.mem.eql(u8, arg, "--data-dir")) {
            config.data_dir = value;
        } else if (std.mem.eql(u8, arg, "--port")) {
            config.port = std.fmt.parseInt(u16, value, 10) catch return null;
        } else if (std.mem.eql(u8, arg, "--idle-timeout")) {
            config.idle_timeout_s = std.fmt.parseInt(u64, value, 10) catch return null;
        } else {
            return null;
        }
    }

    if (config.data_dir.len == 0) return null;
    return config;
}

fn serve(alloc: std.mem.Allocator, config: Config) !void {
    const io = sys.io();

    // Validate the path before detaching: the parent must be able to report a
    // failure, because after this point it exits.
    try sys.makePath(config.data_dir);

    if (config.daemon) {
        // Never returns: the parent waits for readiness, then exits.
        try daemon.spawn(alloc, config.data_dir, config.idle_timeout_s);
    }

    sys.restrictToOwner(config.data_dir);

    var lock = runtime.acquireLock(alloc, config.data_dir) orelse return;
    defer lock.close(io);

    var token_buffer: [64]u8 = undefined;
    const token = makeToken(&token_buffer);

    var listener = try server.listen(config.port);
    defer listener.close();

    const port = listener.port();
    const started_ms = sys.nowMs();

    try runtime.write(alloc, config.data_dir, .{
        .port = port,
        .pid = sys.pid(),
        .token = token,
        .started_ms = started_ms,
    });
    defer runtime.remove(alloc, config.data_dir);

    var ctx: server.Context = .{
        .alloc = alloc,
        .token = token,
        .port = port,
        .started_ms = started_ms,
        .body = undefined,
        .response = undefined,
    };

    ctx.body = try alloc.alloc(u8, protocol.max_body_bytes);
    ctx.response = .{ .buf = try alloc.alloc(u8, protocol.max_response_bytes) };

    if (config.idle_timeout_s > 0) {
        if (std.Thread.spawn(.{}, idleWatchdog, .{ config.data_dir, config.idle_timeout_s }) catch null) |thread| {
            thread.detach();
        }
    }

    try server.serve(&ctx, &listener);
}

/// Exits the process once no request has arrived for `idle_timeout_s`.
///
/// Runs on its own thread: the server blocks in `accept`, and `poll` on the
/// listening socket does not report readiness on macOS.
fn idleWatchdog(data_dir: []const u8, idle_timeout_s: u64) void {
    const io = sys.io();
    const timeout_ms: i64 = @intCast(idle_timeout_s * 1000);

    while (true) {
        std.Io.sleep(io, .fromMilliseconds(2_000), .awake) catch {};

        if (server.idleMs() >= timeout_ms) {
            runtime.remove(std.heap.page_allocator, data_dir);
            std.process.exit(0);
        }
    }
}

fn makeToken(out: *[64]u8) []const u8 {
    var bytes: [32]u8 = undefined;
    std.Io.random(sys.io(), &bytes);

    const digits = "0123456789abcdef";
    for (bytes, 0..) |byte, index| {
        out[index * 2] = digits[byte >> 4];
        out[index * 2 + 1] = digits[byte & 0x0f];
    }

    return out[0..64];
}

fn log(comptime format: []const u8, args: anytype) void {
    var buffer: [2048]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, format, args) catch return;
    std.Io.File.stderr().writeStreamingAll(sys.io(), text) catch {};
}

fn print(comptime format: []const u8, args: anytype) void {
    var buffer: [2048]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, format, args) catch return;
    std.Io.File.stdout().writeStreamingAll(sys.io(), text) catch {};
}
