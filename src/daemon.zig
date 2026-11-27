//! Starts the helper as a detached background process.
//!
//! `controller.runCommand` resolves only when the spawned process closes its
//! stdout/stderr, so the daemon cannot simply be backgrounded with `&`: it is
//! spawned with all three streams pointed at `/dev/null` and put into its own
//! process group, then the parent waits until `runtime.json` is published and
//! exits.

const std = @import("std");
const runtime = @import("runtime.zig");
const sys = @import("sys.zig");

pub const ready_timeout_ms: u64 = 3_000;
const poll_interval_ms: u64 = 25;

/// Spawns a detached helper. Never returns: the parent exits with 0 once the
/// helper is serving, or with 1 when it did not become ready in time.
pub fn spawn(alloc: std.mem.Allocator, data_dir: []const u8, idle_timeout_s: u64) !void {
    const io = sys.io();
    const executable = try std.process.executablePathAlloc(io, alloc);

    var idle_buffer: [24]u8 = undefined;
    const idle_text = try std.fmt.bufPrint(&idle_buffer, "{d}", .{idle_timeout_s});

    const argv = [_][]const u8{
        executable,
        "serve",
        "--data-dir",
        data_dir,
        "--idle-timeout",
        idle_text,
    };

    const started_before = sys.nowMs();

    _ = std.process.spawn(io, .{
        .argv = &argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        // New process group: Typora killing the command's group must not take
        // the helper down with it.
        .pgid = 0,
    }) catch return error.SpawnFailed;

    if (!waitForReady(alloc, data_dir, started_before)) std.process.exit(1);
    std.process.exit(0);
}

fn waitForReady(alloc: std.mem.Allocator, data_dir: []const u8, not_before_ms: i64) bool {
    const attempts = ready_timeout_ms / poll_interval_ms;

    var attempt: u64 = 0;
    while (attempt < attempts) : (attempt += 1) {
        if (runtime.read(alloc, data_dir)) |info| {
            // Ignore a stale runtime.json left by a crashed helper.
            if (info.started_ms >= not_before_ms) return true;
        }
        sleepMs(poll_interval_ms);
    }

    return false;
}

fn sleepMs(milliseconds: u64) void {
    const duration: std.Io.Duration = .fromMilliseconds(@intCast(milliseconds));
    std.Io.sleep(sys.io(), duration, .awake) catch {};
}
